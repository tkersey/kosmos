import { Kernel } from "./kernel.mjs";
import { decodeOutcome, decodeVerdict, outcomeCheckpoint } from "./codec.mjs";
import { kosmosError } from "./errors.mjs";
import { copyBytes, fingerprint, hex, u64 } from "./wire.mjs";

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
  const lineage = new Map();
  const fences = new Map();
  const doomed = new Set();
  let sequence = 0n;
  let admitting = Promise.resolve();

  function descent() {
    return { session: null, open: new Set(), blocked: 0, children: [], records: [], head: 0, failedAt: null, failure: null };
  }

  function retain(token, identity, meter = null, line = descent()) {
    const id = crypto.randomUUID();
    const entry = { id, token, identity, meter, busy: false, pending: null, line, hold: null, failure: null };
    line.session = entry;
    handles.set(id, entry);
    return id;
  }

  function retire(entry) {
    handles.delete(entry.id);
    entry.line.session = null;
    progress(entry.line);
  }

  function unsettled(line) {
    return line.open.size !== 0 || line.blocked !== 0;
  }

  function failed(record) {
    return record.line.failedAt !== null && record.line.failedAt <= record.mark;
  }

  function progress(line) {
    if (line.session === null && line.head === line.records.length && line.children.length === 0) {
      for (const attempt of line.open) attempts.delete(attempt.sequence);
      line.open.clear();
    }
    if (line.blocked !== 0) return;
    const floor = line.open.size === 0 ? sequence + 1n : line.open.values().next().value.sequence;
    const limit = line.failedAt !== null && line.failedAt < floor ? line.failedAt : floor;
    while (line.head < line.records.length && line.records[line.head].mark < limit) {
      forget(line.records[line.head]);
      line.records[line.head] = null;
      line.head += 1;
    }
    if (line.head * 2 > line.records.length) {
      line.records = line.records.slice(line.head);
      line.head = 0;
    }
    const released = line.children.filter(link => link.mark < limit);
    if (released.length === 0) return;
    line.children = line.children.filter(link => link.mark >= limit);
    for (const link of released) {
      link.line.blocked -= 1;
      progress(link.line);
    }
  }

  function issue(sequence, line, pair) {
    const attempt = { sequence, line, pair, failure: null, outcome: null };
    line.open.add(attempt);
    attempts.set(sequence, attempt);
  }

  function forget(record) {
    const records = lineage.get(record.print);
    records.delete(record);
    if (records.size === 0) lineage.delete(record.print);
  }

  function remember(entry, state) {
    if (state === null || !unsettled(entry.line)) return;
    const record = { line: entry.line, mark: sequence, print: fingerprint(state) };
    entry.line.records.push(record);
    const records = lineage.get(record.print) ?? new Set();
    records.add(record);
    lineage.set(record.print, records);
  }

  function published(entry, output, outcome = undefined) {
    if (unsettled(entry.line)) remember(entry, outcome === undefined ? outcomeCheckpoint(output) : outcome.state ?? null);
    return output;
  }

  function agree(attempt) {
    attempts.delete(attempt.sequence);
    attempt.line.open.delete(attempt);
    progress(attempt.line);
  }

  function doom(line, at, failure) {
    if (line.failedAt !== null && line.failedAt <= at) return;
    line.failedAt = at;
    line.failure ??= failure;
    if (line.session !== null) {
      line.session.failure ??= failure;
      doomed.add(line.session);
    }
    for (const link of line.children) {
      if (link.mark >= at) doom(link.line, 0n, failure);
    }
  }

  function fail(attempt, verdict) {
    const mismatch = verdict.verdict === "mismatch";
    attempt.failure = mismatch
      ? kosmosError("WORLD_CERTIFICATION_MISMATCH", "Replay disagreed; restore from a retained checkpoint")
      : kosmosError("WORLD_CERTIFICATION_INCOMPLETE", "Replay cannot verify this turn; restore from a retained checkpoint");
    attempt.outcome = attempt.line?.session ? "discarded" : "orphaned";
    if (mismatch && verdict.pair) fences.set(hex(verdict.pair), verdict.pair);
    attempts.set(attempt.sequence, attempt);
    if (attempt.line === null) return;
    attempt.line.open.delete(attempt);
    doom(attempt.line, attempt.sequence, attempt.failure);
    progress(attempt.line);
  }

  function finish() {
    for (const [text, pair] of fences) {
      kernel.fence(pair);
      fences.delete(text);
    }
    for (const session of doomed) {
      kernel.discard(session.token);
      doomed.delete(session);
      retire(session);
      session.hold?.gate.reject(session.failure);
    }
  }

  function reported(attempt) {
    const outcome = attempt.outcome;
    attempt.outcome = "settled";
    return outcome;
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
    finish();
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

  function restore(request) {
    const state = lineage.size === 0 ? request.state : copyBytes(request.state);
    const records = lineage.size === 0 ? undefined : lineage.get(fingerprint(state));
    const { token, identity } = lookup(request.prepared, "prepared");
    for (const record of records ?? []) {
      if (failed(record)) throw record.line.failure;
    }
    const session = kernel.restore(token, state, request);
    const line = descent();
    for (const record of records ?? []) {
      line.blocked += 1;
      record.line.children.push({ line, mark: record.mark });
    }
    return retain(session, identity, kernel.metered(), line);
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
    if (issued?.failure) {
      finish();
      return reported(issued);
    }
    const open = verdict.verdict === "suspended" || (verdict.verdict === "incomplete" && verdict.detail === origin);
    if (issued && !open && verdict.verdict !== "incomplete" && (verdict.pair && hex(verdict.pair)) !== issued.pair) {
      throw kosmosError("WORLD_SETTLEMENT_INVALID", "Verdict names another executing pair");
    }
    const holding = issued?.line?.session?.hold?.attempt === attempt;
    if (verdict.verdict === "mismatch" || (verdict.verdict === "incomplete" && !open && holding)) {
      const failing = issued ?? { sequence: attempt, line: null, pair: null, failure: null, outcome: null };
      fail(failing, verdict);
      finish();
      return reported(failing);
    }
    finish();
    const current = attempts.get(attempt);
    if (verdict.verdict !== "agreement") return current ? "held" : "settled";
    const session = current?.line.session ?? null;
    const held = session?.hold?.attempt === attempt ? session.hold : null;
    if (current) agree(current);
    if (held === null) return "settled";
    session.hold = null;
    held.gate.resolve();
    return "released";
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
      if (holdRequests && turn.output !== undefined && (turn.outcome ??= decodeOutcome(turn.output)).kind === "requested") {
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
    return published(entry, turn.output, turn.outcome);
  }

  async function drive(entry, request) {
    if (!capture) return charged(entry, () => kernel.drive(entry.token, request));
    if (request.value !== undefined && typeof request.value !== "string") request.value = copyBytes(request.value);
    entry.busy = true;
    try {
      const value = request.value === undefined || typeof request.value === "string" ? request.value : copyBytes(request.value);
      const selected = await capture({ ...entry.identity, drive: Object.freeze({ ...request, value }) });
      finish();
      if (entry.failure) throw entry.failure;
      if (!selected) return published(entry, charged(entry, () => kernel.drive(entry.token, request)));
      const info = kernel.runtimeInfo(entry.token);
      const key = Object.freeze({ issuer, sequence: ++sequence });
      kernel.arm(entry.token, key);
      const turn = { key, pair: info.fenced ? null : info.pair };
      issue(key.sequence, entry.line, pairText(turn.pair));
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
    finish();
    switch (request.op) {
      case "prepare":
        return prepare(request);
      case "runtimeInfo":
        return kernel.runtimeInfo(lookup(request.handle).token);
      case "metered":
        return lookup(request.session, "session").meter;
      case "replay":
        return kernel.replayBytes(lookup(request.prepared, "prepared").token, request.record, request.budget);
      case "start": {
        const { token, identity } = lookup(request.prepared, "prepared");
        return retain(kernel.start(token, request.initialArgs, request), identity, kernel.metered());
      }
      case "restore":
        return restore(request);
      case "release":
        kernel.releasePrepared(lookup(request.prepared, "prepared").token);
        handles.delete(request.prepared);
        return;
    }
    const entry = lookup(request.session, "session");
    if (entry.busy || entry.pending) throw kosmosError("WORLD_CAPTURE_PENDING", "Session has a capture in progress");
    switch (request.op) {
      case "drive":
        return drive(entry, request);
      case "checkpoint": {
        const state = charged(entry, () => kernel.checkpoint(entry.token, request));
        remember(entry, state);
        if (request.transfer) retire(entry);
        return state;
      }
      case "close":
      case "discard":
        kernel[request.op](entry.token);
        retire(entry);
        return;
    }
    throw invalidRequest();
  }

  async function retryCapture(session, limits) {
    finish();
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
