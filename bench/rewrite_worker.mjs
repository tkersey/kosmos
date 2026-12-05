import { Kernel, decodeOutcome, decodeRequest } from "../src/embedding/index.mjs";
import { Reader, UTF8, same } from "../src/embedding/wire.mjs";
import { prepareRuntime } from "./rewrite_prepare.mjs";

const threads = typeof process === "object" && process.versions?.node
  ? await import("node:worker_threads") : null;
const port = threads?.parentPort ?? globalThis;
const WorkerClass = threads?.Worker ?? globalThis.Worker;
const elapsed = start => Math.round((performance.now() - start) * 1e6);

function receiver() {
  const worker = new WorkerClass(new URL("./rewrite_receiver.mjs", import.meta.url), { type: "module" });
  let waiting;
  let failure;
  const received = value => waiting.resolve(value);
  const failed = error => {
    failure = error;
    waiting?.reject(error);
  };
  if (threads) {
    worker.on("message", received);
    worker.on("error", failed);
    worker.on("exit", code => failed(new Error(`receiver exited with code ${code}`)));
  } else {
    worker.onmessage = event => received(event.data);
    worker.onerror = event => failed(new Error(event.message));
  }
  return {
    request(value, transfers = []) {
      if (failure) throw failure;
      return new Promise((resolve, reject) => {
        waiting = { resolve, reject };
        worker.postMessage(value, transfers);
      });
    },
    close() { return worker.terminate(); },
  };
}

function compiled(kernel, handle, digest) {
  const info = kernel.runtimeInfo(handle);
  if (info.executor !== "compiled" || !info.owner || info.fenced || info.artifact !== digest)
    throw new Error(`wrong executor or KAR: ${JSON.stringify(info)}`);
  return info.executor;
}

function initialCheckpoint(kernel, prepared, input) {
  if (input.restore) return input.initial;
  const session = kernel.start(prepared, input.initial);
  try { return kernel.checkpoint(session); }
  finally { kernel.discard(session); }
}

async function drive(kernel, prepared, digest, input, count, capture) {
  const outputs = [];
  let replyIndex = 0;
  let control = "none";
  let value;
  const started = performance.now();
  const session = input.restore
    ? kernel.restore(prepared, input.initial) : kernel.start(prepared, input.initial);
  let terminal = false;
  try {
    for (let index = 0; index < count; index++) {
      const key = { issuer: input.issuer, sequence: index + 1 };
      if (capture) kernel.arm(session, key);
      const bytes = kernel.drive(session, { quantum: input.quantum, checkpoint: true, control, value });
      outputs.push(bytes);
      if (capture) {
        const record = kernel.evidence(session, key);
        if (!record) throw new Error(`missing evidence at cut ${index}`);
        await capture(record, index);
      }
      const outcome = decodeOutcome(bytes);
      terminal = outcome.kind === "completed";
      if (terminal !== (index + 1 === input.cuts.length)) throw new Error(`unexpected completion at cut ${index}`);
      if (outcome.kind === "requested") {
        if (replyIndex >= input.replies.length) throw new Error(`missing reply at cut ${index}`);
        value = new Uint8Array(input.replies[replyIndex++]);
        value.set((await decodeRequest(outcome.request)).requestIdentity, 20);
        control = "reply";
      } else if (["progressed", "yielded", "completed"].includes(outcome.kind)) {
        value = undefined;
        control = outcome.kind === "yielded" ? "resume_yield" : "none";
      } else throw new Error(`unexpected ${outcome.kind} at cut ${index}`);
    }
    const ns = elapsed(started);
    const executor = compiled(kernel, session, digest);
    if (terminal && replyIndex !== input.replies.length) throw new Error("unused recorded replies");
    return { ns, executor, outputs };
  } finally {
    if (terminal) kernel.close(session);
    else kernel.discard(session);
  }
}

function matchOutputs(actual, expected) {
  if (actual.length !== expected.length || !actual.every((bytes, i) => same(bytes, expected[i])))
    throw new Error("published cut differs between matched runs");
}

function coverage(record, input, cut) {
  const reader = new Reader(record);
  const word = () => new DataView(reader.take(8).buffer).getBigUint64(0, true);
  if (UTF8.decode(reader.field()) !== "kosmos.certification/4" ||
      word() !== BigInt(input.issuer) || word() !== BigInt(cut + 1)) throw new Error("wrong certification record");
  reader.take(32);
  if (!reader.optional(() => reader.take(96))) throw new Error("missing compiled pair");
  if (!reader.optional(() => reader.field())) throw new Error("missing certification start");
  const expectedReply = () => ({ identity: reader.take(32), effect: word() });
  reader.optional(expectedReply);
  reader.optional(expectedReply);
  reader.byte();
  word();
  if (reader.natural() !== 1n || reader.natural() !== 0n) throw new Error("expected one publish step");
  const control = reader.natural();
  if (control === 1n) reader.field();
  else if (control !== 0n && control !== 2n) throw new Error("unexpected recorded control");
  const quantum = reader.optional(word);
  const checkpointMode = new DataView(reader.take(4).buffer).getUint32(0, true);
  if (quantum !== BigInt(input.quantum) || checkpointMode !== 1) throw new Error("wrong recorded publish options");
  reader.optional(word);
  word();
  if (reader.natural() !== 2n) throw new Error("expected published result");
  const digest = () => reader.take(32);
  digest();
  reader.optional(digest);
  reader.optional(digest);
  if (word() !== BigInt(input.cuts[cut])) throw new Error(`guest work differs at cut ${cut}`);
  const end = reader.optional(() => {
    const kind = reader.natural();
    if (kind === 1n) word();
    else if (kind !== 0n) throw new Error("unknown certification end");
    return digest();
  });
  if (!end || reader.byte() !== 0 || reader.byte() !== 0) throw new Error("incomplete certification record");
  const segments = Number(word());
  reader.finish();
  if (!Number.isSafeInteger(segments)) throw new Error("compiled segment count exceeds exact range");
  return segments;
}

function report(phase, ns, executor, segments, segmentSource) {
  port.postMessage({ row: { phase, ns, executor, segments, segmentSource } });
}

async function sample({ kernel: bytes, kernelDigest, kar, digest, input }) {
  const kernel = await Kernel.create({ bytes, expectedSha256: kernelDigest });
  kernel.setLimits({ input: 8 << 20, working: 192 << 20, output: 8 << 20 });
  kernel.attachOwner(input.issuer);
  const start = performance.now();
  const prepared = prepareRuntime(kernel, input.guest, kar, digest);
  const cold = elapsed(start);
  const sink = receiver();
  try {
    const count = input.cuts.length;
    const restored = { ...input, initial: initialCheckpoint(kernel, prepared, input), restore: true };
    const rehearsal = await drive(kernel, prepared, digest, input, count);
    report("cold", cold, rehearsal.executor, 0, "preparation");
    await sink.request("ready");
    const armed = await drive(kernel, prepared, digest, input, count, async (record, index) => {
      const ack = await sink.request(record, [record.buffer]);
      if (record.byteLength !== 0 || ack !== index + 1) throw new Error("record transfer failed");
    });
    const records = await sink.request("collect");
    if (!Array.isArray(records) || records.length !== count) throw new Error("missing transferred records");
    matchOutputs(armed.outputs, rehearsal.outputs);
    const cuts = records.map((record, i) => coverage(record, input, i));
    const segments = cuts.reduce((total, n) => total + n, 0);
    if (!segments) throw new Error("no compiled segments in captured run");
    report("armed", armed.ns, armed.executor, segments, "records");
    const warm = await drive(kernel, prepared, digest, input, count);
    matchOutputs(warm.outputs, armed.outputs);
    report("warm", warm.ns, warm.executor, segments, "matched-records");
    report("armed-minus-warm", armed.ns - warm.ns, armed.executor, segments, "records");
    let firstSegments = cuts[0];
    let firstOutputs = armed.outputs.slice(0, 1);
    if (!input.restore) {
      const observed = await drive(kernel, prepared, digest, restored, 1, record => {
        firstSegments = coverage(record, restored, 0);
      });
      firstOutputs = observed.outputs;
      matchOutputs(firstOutputs, armed.outputs.slice(0, 1));
    }
    const first = await drive(kernel, prepared, digest, restored, 1);
    matchOutputs(first.outputs, firstOutputs);
    report("restore-first", first.ns, first.executor, firstSegments, "matched-records");
    port.postMessage({ done: true, records }, records.map(record => record.buffer));
  } finally {
    kernel.releasePrepared(prepared);
    await sink.close();
  }
}

port.addEventListener("message", async ({ data }) => {
  try {
    if (data.command !== "sample") throw new Error("expected sample command");
    await sample(data);
  } catch (error) {
    const detail = JSON.stringify(error.details, (_, v) => typeof v === "bigint" ? String(v) : v);
    port.postMessage({ error: `${error.stack ?? error} ${detail ?? ""}` });
  }
});
port.start?.();
