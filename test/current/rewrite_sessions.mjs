import { hex, same } from "../../src/embedding/wire.mjs";
import { decodeVerdict } from "../../src/embedding/codec.mjs";

function check(condition, message) {
  if (!condition) throw new Error(message);
}

function call(worker, request, transfer = []) {
  return new Promise((resolve, reject) => {
    const records = [];
    worker.onmessage = ({ data }) => {
      if (data.evidence) records.push(data.evidence);
      else if (data.error) reject(Object.assign(new Error(data.error), { code: data.error, details: data.details }));
      else resolve({ ...data, records });
    };
    worker.onerror = event => reject(event.error ?? new Error(event.message));
    worker.postMessage(request, transfer);
  });
}

async function replayTurn(receiver, prepared, delivery, pair, sequence) {
  const { key, record } = delivery;
  check(key.issuer === 5n && key.sequence === sequence, "Unexpected capture key");
  check(record.byteLength > 0 && record.buffer instanceof ArrayBuffer, "Expected transferable evidence");
  const replay = call(receiver, { op: "replay", prepared, record }, [record.buffer]);
  check(record.byteLength === 0, "Page retained the forwarded evidence");
  const value = decodeVerdict((await replay).value);
  check(value.verdict === "agreement" && value.sequence === sequence && value.issuer === key.issuer,
    "Fresh worker did not agree on the captured turn");
  check(hex(value.pair) === pair.artifact + pair.compiler + pair.code, "Replay identified another compiled pair");
  return value.compiled;
}

export async function runSessions(openWorker, fixture) {
  const { guest, artifact, digest, initialArgs, turns, sessions } = fixture;
  const source = openWorker(), receiver = openWorker();
  try {
    const prepare = { op: "prepare", guest, artifact };
    const refusal = await call(source, { ...prepare, approvedRoots: [digest] }).then(() => null, e => e.code);
    check(refusal === "WORLD_REQUEST_INVALID", "Worker accepted approval in a page request");
    const { value: prepared, usage } = await call(source, prepare);
    check(usage.workingLive > 0n && usage.workingLive <= BigInt(usage.memoryBytes), "Invalid prepared memory usage");
    const { value: replayPrepared } = await call(receiver, prepare);
    const { value: planned } = await call(source, { op: "runtimeInfo", handle: prepared });
    check(planned.executor === "compiled" && planned.artifact === digest, "Expected the approved compiled plan");
    let reserved, records = 0, compiled = 0n;
    for (let index = 0; index < sessions; index++) {
      const { value: session } = await call(source, { op: "start", prepared, initialArgs });
      const { value: resident } = await call(source, { op: "runtimeInfo", handle: session });
      check(resident.executor === "compiled" && resident.artifact === digest, "Expected compiled resident");
      let coverage = 0n, turn = 0n;
      for (const { command, expected } of turns) {
        const result = await call(source, { op: "drive", session, ...command });
        check(same(result.value, expected), "Drive outcome differs from native bytes");
        check(result.records.length === 1, "Expected one evidence record for the drive");
        const [event] = result.records;
        const pair = event.pair;
        check(event.runtimeSha256 === digest && pair?.artifact === resident.pair.artifact &&
          pair.compiler === resident.pair.compiler && pair.code === resident.pair.code,
          "Sink delivered evidence for another runtime or pair");
        coverage += await replayTurn(receiver, replayPrepared, event, resident.pair, BigInt(index) << 32n | ++turn);
        records += 1;
      }
      check(coverage > 0n, "Expected positive compiled coverage for the session");
      compiled += coverage;
      const { usage: closed } = await call(source, { op: "close", session });
      check(closed.workingLive === usage.workingLive,
        `Session ${index + 1} closed with ${closed.workingLive} live bytes, expected ${usage.workingLive}`);
      reserved ??= closed.memoryBytes;
      check(reserved === closed.memoryBytes, `Reserved memory changed after session ${index + 1}`);
    }
    await call(source, { op: "release", prepared });
    await call(receiver, { op: "release", prepared: replayPrepared });
    return { sessions, records, compiled: Number(compiled),
      workingLive: Number(usage.workingLive), reserved };
  } finally {
    await Promise.all([source.terminate(), receiver.terminate()]);
  }
}
