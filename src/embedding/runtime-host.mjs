import { Kernel } from "./kernel.mjs";
import { decodeOutcome, decodeVerdict } from "./codec.mjs";
import { kosmosError } from "./errors.mjs";
import { copyBytes, hex, u64 } from "./wire.mjs";

const operations = {
  prepare: [["guest", "artifact"], []],
  start: [["prepared"], ["initialArgs", "allowance"]],
  restore: [["prepared", "state"], ["allowance"]],
  drive: [["session"], ["control", "value", "quantum", "checkpoint", "allowance"]],
  checkpoint: [["session"], ["transfer", "allowance"]],
  close: [["session"], []],
  discard: [["session"], []],
  release: [["prepared"], []],
  runtimeInfo: [["handle"], []],
  metered: [["session"], []],
  replay: [["prepared", "record"], ["budget"]],
};

function invalidRequest() {
  return kosmosError("WORLD_REQUEST_INVALID", "Expected the fields of a runtime host operation");
}

function readRequest(request) {
  if (request === null || typeof request !== "object") throw invalidRequest();
  const prototype = Object.getPrototypeOf(request);
  if (prototype !== Object.prototype && prototype !== null) throw invalidRequest();
  const fields = Object.getOwnPropertyDescriptors(request);
  const op = Object.hasOwn(fields, "op") && fields.op.value;
  if (typeof op !== "string" || !Object.hasOwn(operations, op)) throw invalidRequest();
  const [required, optional] = operations[op];
  if (!required.every(name => Object.hasOwn(fields, name))) throw invalidRequest();
  const input = Object.create(null);
  for (const name of Reflect.ownKeys(fields)) {
    if (name !== "op" && !required.includes(name) && !optional.includes(name)) throw invalidRequest();
    if (!Object.hasOwn(fields[name], "value")) throw invalidRequest();
    input[name] = fields[name].value;
  }
  return input;
}

async function sha256(bytes) {
  return hex(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)));
}

const origin = 4;

function pairText(pair) {
  return pair === null ? null : pair.artifact + pair.compiler + pair.code;
}

async function create({ kernel: { bytes, sha256: expectedSha256 }, approve, owner, limits, capture, sink, holdRequests = false }) {
  if (typeof approve !== "function") throw new TypeError("expected a runtime approval policy");
  const issuer = owner == null ? null : u64(owner);
  if ((capture !== undefined || sink !== undefined) &&
      (issuer === null || typeof capture !== "function" || typeof sink !== "function")) {
    throw new TypeError("capture requires an owner, a capture policy and an evidence sink");
  }
  if (typeof holdRequests !== "boolean" || (holdRequests && capture === undefined)) {
    throw new TypeError("holding requests requires capture");
  }
  const kernel = await Kernel.create({ bytes, expectedSha256 });
  if (limits !== undefined) kernel.setLimits(limits);
  if (issuer !== null) kernel.attachOwner(issuer);
  const handles = new Map();
  const attempts = new Map();
  let sequence = 0n;
  let admitting = Promise.resolve();

  function retain(token, identity, meter = null) {
    const id = crypto.randomUUID();
    handles.set(id, { token, identity, meter, busy: false, pending: null, attempts: new Set(), hold: null, failure: null });
    return id;
  }

  function retire(id, entry) {
    handles.delete(id);
    for (const attempt of entry.attempts) attempts.delete(attempt);
  }

  function lookup(id, kind) {
    const entry = handles.get(id);
    if (!entry || (kind && entry.token.kind !== kind)) {
      throw kosmosError("WORLD_HANDLE_INVALID", "Unknown or retired runtime host handle");
    }
    return entry;
  }

  function charged(entry, operation) {
    try {
      return operation();
    } finally {
      entry.meter = kernel.metered();
    }
  }

  async function admit(request) {
    const guest = copyBytes(request.guest);
    const artifact = copyBytes(request.artifact);
    const [runtimeSha256, guestSha256] = await Promise.all([sha256(artifact), sha256(guest)]);
    const identity = Object.freeze({ runtimeSha256, guestSha256 });
    let approved;
    try {
      approved = await approve(identity);
    } catch {
      approved = undefined;
    }
    if (approved !== runtimeSha256) {
      throw kosmosError("WORLD_RUNTIME_UNAPPROVED", "Policy did not approve this runtime");
    }
    try {
      const token = kernel.prepareRuntime({ guest, artifact, expectedSha256: approved, approvedRoots: [approved] });
      return retain(token, identity);
    } catch (error) {
      if (error.code !== "WORLD_KERNEL_REJECTED") throw error;
      throw kosmosError(error.code, error.message, { ...error.details, refusal: kernel.refusal() });
    }
  }

  function prepare(request) {
    const admitted = admitting.then(() => admit(request));
    admitting = admitted.catch(() => undefined);
    return admitted;
  }

  function hold(entry, turn) {
    const gate = Promise.withResolvers();
    gate.promise.catch(() => undefined);
    entry.hold = { attempt: turn.key.sequence, gate };
    return gate.promise;
  }

  function settle(key, verdictBytes) {
    const attempt = u64(key.sequence);
    const verdict = decodeVerdict(verdictBytes);
    const named = verdict.verdict === "suspended" || (verdict.issuer === issuer && verdict.sequence === attempt);
    if (issuer === null || u64(key.issuer) !== issuer || attempt === 0n || attempt > sequence || !named) {
      throw kosmosError("WORLD_SETTLEMENT_INVALID", "Verdict does not name an attempt of this host");
    }
    const issued = attempts.get(attempt);
    if (!issued) return "settled";
    if (verdict.verdict === "suspended" || (verdict.verdict === "incomplete" && verdict.detail === origin)) return "held";
    if (verdict.verdict !== "incomplete" && (verdict.pair && hex(verdict.pair)) !== issued.pair) {
      throw kosmosError("WORLD_SETTLEMENT_INVALID", "Verdict names another executing pair");
    }
    const { session, entry } = issued;
    const held = entry.hold?.attempt === attempt ? entry.hold : null;
    if (verdict.verdict === "agreement" || (verdict.verdict === "incomplete" && held === null)) {
      attempts.delete(attempt);
      entry.attempts.delete(attempt);
      if (held === null) return "settled";
      entry.hold = null;
      held.gate.resolve();
      return "released";
    }
    if (verdict.pair) kernel.fence(verdict.pair);
    kernel.discard(entry.token);
    entry.failure = verdict.verdict === "mismatch"
      ? kosmosError("WORLD_CERTIFICATION_MISMATCH", "Replay disagreed; restore from a retained checkpoint")
      : kosmosError("WORLD_CERTIFICATION_INCOMPLETE", "Replay cannot verify this turn; restore from a retained checkpoint");
    retire(session, entry);
    entry.hold?.gate.reject(entry.failure);
    return "discarded";
  }

  async function sinkDelivery(event) {
    try {
      await sink(event);
    } catch {
      throw kosmosError("WORLD_CAPTURE_UNDELIVERED", "The embedder has not accepted this turn's evidence");
    }
  }

  async function deliver(entry) {
    const turn = entry.pending;
    if (turn.record === undefined) turn.record = kernel.evidence(entry.token, turn.key);
    if (turn.record !== null) {
      const event = { ...entry.identity, key: turn.key, pair: turn.pair, record: turn.record.slice() };
      if (holdRequests && turn.output !== undefined && decodeOutcome(turn.output).kind === "requested") {
        turn.settlement ??= hold(entry, turn);
        await Promise.all([turn.settlement, sinkDelivery(event)]);
      } else {
        await sinkDelivery(event);
      }
      if (entry.failure) throw entry.failure;
    } else if (!turn.error) {
      throw kosmosError("WORLD_CAPTURE_MISSING", "Armed drive produced no evidence");
    }
    entry.pending = null;
    if (turn.error) throw turn.error;
    return turn.output;
  }

  async function drive(session, entry, request) {
    if (!capture) return charged(entry, () => kernel.drive(entry.token, request));
    if (request.value !== undefined && typeof request.value !== "string") request.value = copyBytes(request.value);
    entry.busy = true;
    try {
      const value = request.value === undefined || typeof request.value === "string" ? request.value : copyBytes(request.value);
      const selected = await capture({ ...entry.identity, drive: Object.freeze({ ...request, value }) });
      if (entry.failure) throw entry.failure;
      if (!selected) return charged(entry, () => kernel.drive(entry.token, request));
      const info = kernel.runtimeInfo(entry.token);
      const key = Object.freeze({ issuer, sequence: ++sequence });
      kernel.arm(entry.token, key);
      const turn = { key, pair: info.fenced ? null : info.pair };
      attempts.set(key.sequence, { session, entry, pair: pairText(turn.pair) });
      entry.attempts.add(key.sequence);
      entry.pending = turn;
      try {
        turn.output = charged(entry, () => kernel.drive(entry.token, request));
      } catch (error) {
        turn.error = error;
      }
      return await deliver(entry);
    } finally {
      entry.busy = false;
    }
  }

  async function handle(message) {
    const request = readRequest(message);
    switch (request.op) {
      case "prepare":
        return prepare(request);
      case "runtimeInfo":
        return kernel.runtimeInfo(lookup(request.handle).token);
      case "metered":
        return lookup(request.session, "session").meter;
      case "replay":
        return kernel.replayBytes(lookup(request.prepared, "prepared").token, request.record, request.budget);
      case "start":
      case "restore": {
        const { token, identity } = lookup(request.prepared, "prepared");
        const session = request.op === "start"
          ? kernel.start(token, request.initialArgs, request)
          : kernel.restore(token, request.state, request);
        return retain(session, identity, kernel.metered());
      }
      case "release":
        kernel.releasePrepared(lookup(request.prepared, "prepared").token);
        handles.delete(request.prepared);
        return;
    }
    const entry = lookup(request.session, "session");
    if (entry.busy || entry.pending) throw kosmosError("WORLD_CAPTURE_PENDING", "Session has a capture in progress");
    switch (request.op) {
      case "drive":
        return drive(request.session, entry, request);
      case "checkpoint": {
        const state = charged(entry, () => kernel.checkpoint(entry.token, request));
        if (request.transfer) retire(request.session, entry);
        return state;
      }
      case "close":
      case "discard":
        kernel[request.op](entry.token);
        retire(request.session, entry);
        return;
    }
    throw invalidRequest();
  }

  async function retryCapture(session, limits) {
    const entry = lookup(session, "session");
    if (entry.busy || !entry.pending) throw kosmosError("WORLD_CAPTURE_UNAVAILABLE", "No failed capture to retry");
    entry.busy = true;
    try {
      if (limits !== undefined) kernel.setLimits(limits);
      return await deliver(entry);
    } finally {
      entry.busy = false;
    }
  }

  return Object.freeze({
    handle,
    fence: pair => kernel.fence(pair),
    retryCapture,
    settle,
    usage: () => kernel.usage(),
  });
}

export const RuntimeHost = Object.freeze({ create });
