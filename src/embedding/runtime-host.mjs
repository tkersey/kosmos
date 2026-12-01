import { Kernel } from "./kernel.mjs";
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

async function create({ kernel: { bytes, sha256: expectedSha256 }, approve, owner, limits, capture, sink }) {
  if (typeof approve !== "function") throw new TypeError("expected a runtime approval policy");
  const issuer = owner == null ? null : u64(owner);
  if ((capture !== undefined || sink !== undefined) &&
      (issuer === null || typeof capture !== "function" || typeof sink !== "function")) {
    throw new TypeError("capture requires an owner, a capture policy and an evidence sink");
  }
  const kernel = await Kernel.create({ bytes, expectedSha256 });
  if (limits !== undefined) kernel.setLimits(limits);
  if (issuer !== null) kernel.attachOwner(issuer);
  const handles = new Map();
  let sequence = 0n;

  function retain(token, identity) {
    const id = crypto.randomUUID();
    handles.set(id, { token, identity, busy: false, pending: null });
    return id;
  }

  function lookup(id, kind) {
    const entry = handles.get(id);
    if (!entry || (kind && entry.token.kind !== kind)) {
      throw kosmosError("WORLD_HANDLE_INVALID", "Unknown or retired runtime host handle");
    }
    return entry;
  }

  async function prepare(request) {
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

  async function deliver(entry) {
    const turn = entry.pending;
    if (turn.record === undefined) turn.record = kernel.evidence(entry.token, turn.key);
    if (turn.record !== null) {
      await sink({ ...entry.identity, key: turn.key, pair: turn.pair, record: turn.record.slice() });
    } else if (!turn.error) {
      throw kosmosError("WORLD_CAPTURE_MISSING", "Armed drive produced no evidence");
    }
    entry.pending = null;
    if (turn.error) throw turn.error;
    return turn.output;
  }

  async function drive(entry, request) {
    if (!capture) return kernel.drive(entry.token, request);
    if (request.value !== undefined && typeof request.value !== "string") request.value = copyBytes(request.value);
    entry.busy = true;
    try {
      const selected = await capture({ ...entry.identity, drive: Object.freeze(request) });
      if (!selected) return kernel.drive(entry.token, request);
      const info = kernel.runtimeInfo(entry.token);
      const key = Object.freeze({ issuer, sequence: ++sequence });
      kernel.arm(entry.token, key);
      const turn = { key, pair: info.fenced ? null : info.pair };
      entry.pending = turn;
      try {
        turn.output = kernel.drive(entry.token, request);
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
      case "start":
      case "restore": {
        const { token, identity } = lookup(request.prepared, "prepared");
        const session = request.op === "start"
          ? kernel.start(token, request.initialArgs, request)
          : kernel.restore(token, request.state, request);
        return retain(session, identity);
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
        return drive(entry, request);
      case "checkpoint": {
        const state = kernel.checkpoint(entry.token, request);
        if (request.transfer) handles.delete(request.session);
        return state;
      }
      case "close":
      case "discard":
        kernel[request.op](entry.token);
        handles.delete(request.session);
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

  return Object.freeze({ handle, fence: pair => kernel.fence(pair), retryCapture });
}

export const RuntimeHost = Object.freeze({ create });
