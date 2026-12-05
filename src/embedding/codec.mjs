import { Reader, UTF8, body, frame, frameView, field, concat, natural, copyBytes, digest, same } from "./wire.mjs";
import { decodeSchema, validateValue } from "./values.mjs";
import { kosmosError } from "./errors.mjs";
export { validateValue } from "./values.mjs";
const encoder = new TextEncoder();
const empty = new Uint8Array();
export function recordContract(record) {
  return UTF8.decode(new Reader(record).field());
}
export function decodeVerdict(input) {
  const bytes = copyBytes(input);
  if (bytes.length !== 130 || bytes[0] > 3) throw kosmosError("WORLD_KERNEL_PROTOCOL_INVALID", "Verdict has an unknown shape");
  const view = new DataView(bytes.buffer);
  const pair = bytes.subarray(34);
  return Object.freeze({
    verdict: ["agreement", "mismatch", "incomplete", "suspended"][bytes[0]],
    issuer: view.getBigUint64(1, true), sequence: view.getBigUint64(9, true),
    detail: bytes[17], step: view.getBigUint64(18, true), compiled: view.getBigUint64(26, true),
    pair: pair.some(byte => byte !== 0) ? pair : null,
  });
}
const RESULTS = ["refused", "physical", "published", "begun", "pumped"];
const KINDS = ["progressed", "requested", "yielded", "completed", "failed", "cancelled", "needs_capacity"];
const PUMPS = ["suspended", "closed", "event"];
export function decodeMeasurement(input) {
  const bytes = copyBytes(input), invalid = () => kosmosError("WORLD_KERNEL_PROTOCOL_INVALID", "Measurement has an unknown shape");
  if (bytes.length < 101 || bytes[48] > 2) throw invalid();
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const end = bytes[48] === 0 ? null : Object.freeze({ kind: bytes[48] === 1 ? "checkpoint" : "terminal", schema: view.getBigUint64(49, true), digest: bytes.slice(57, 89) });
  const steps = [], count = view.getUint32(97, true);
  let at = 101;
  for (let index = 0; index < count; index += 1) {
    if (at + 136 > bytes.length) throw invalid();
    const klass = bytes[at + 32], detail = bytes[at + 33], flags = bytes[at + 34], named = view.getUint32(at + 36, true);
    if (klass >= RESULTS.length || klass === 1 || flags > 7 || bytes[at + 35] !== 0 || at + 136 + named > bytes.length) throw invalid();
    const digest = offset => bytes.slice(at + offset, at + offset + 32);
    const result = { kind: RESULTS[klass] };
    if (klass === 0) result.name = UTF8.decode(bytes.subarray(at + 136, at + 136 + named));
    if (klass === 2) Object.assign(result, { outcome: digest(40), checkpoint: flags & 2 ? digest(72) : null, trace: flags & 4 ? digest(104) : null, guestWork: view.getBigUint64(at + 24, true) });
    if (klass === 4) {
      if (detail >= PUMPS.length) throw invalid();
      Object.assign(result, { pump: PUMPS[detail], event: detail === 2 ? digest(40) : null });
    }
    if (klass === 2 && detail >= KINDS.length) throw invalid();
    steps.push(Object.freeze({ step: view.getBigUint64(at, true), grant: flags & 1 ? view.getBigUint64(at + 8, true) : null, work: view.getBigUint64(at + 16, true), result: Object.freeze(result), kind: klass === 2 ? KINDS[detail] : null }));
    at += 136 + named;
  }
  if (at !== bytes.length) throw invalid();
  return Object.freeze({ capture: bytes.slice(0, 32), issuer: view.getBigUint64(32, true), sequence: view.getBigUint64(40, true), end, next: view.getBigUint64(89, true), steps: Object.freeze(steps) });
}
export function encodeInput({ image, initialArgs, state, control = "none", value = empty, quantum = null }) {
  image = copyBytes(image);
  body("ABL_BPI3", image);
  if ((initialArgs === undefined) === (state === undefined)) throw new TypeError("supply initialArgs or state");
  const instance = state === undefined ? concat(natural(0), field(copyBytes(initialArgs))) : concat(natural(1), field(copyBytes(state)));
  if (state !== undefined) body("ABL_PST3", state);
  const tags = { none: 0, reply: 1, resume_yield: 2, cancel_text: 3, cancel_bytes: 3 };
  if (typeof control !== "string" || !Object.hasOwn(tags, control)) throw new TypeError("unknown control");
  if (state === undefined && (control === "reply" || control === "resume_yield")) throw new Error("InvalidControl");
  value = typeof value === "string" ? encoder.encode(value) : copyBytes(value);
  if ((control === "none" || control === "resume_yield") && value.length !== 0) throw new Error("InvalidControl");
  if (control === "cancel_text") UTF8.decode(value);
  const payload = control === "none" || control === "resume_yield" ? empty : control === "reply" ? field(value) : concat(natural(control === "cancel_text" ? 0 : 1), field(value));
  return frame("ABL_PKI3", concat(field(image), instance, natural(tags[control]), payload, quantum === null ? natural(0) : concat(natural(1), natural(quantum))));
}
function reason(reader) {
  const tag = reader.natural(), bytes = reader.field();
  if (tag === 0n) return { kind: "text", value: UTF8.decode(bytes) };
  if (tag === 1n) return { kind: "bytes", value: bytes };
  throw new Error("InvalidTag");
}
function failures(bytes) {
  const reader = new Reader(bytes), count = reader.natural(), result = [];
  if (count > BigInt(reader.bytes.length - reader.position)) throw new Error("Truncated");
  for (let i = 0n; i < count; i++) result.push(reader.field());
  reader.finish(); return result;
}
export function outcomeTag(bytes) {
  const tag = frameView("ABL_PKO3", bytes)[0];
  if (!(tag <= 6)) throw new Error("InvalidTag");
  return tag;
}
export function decodeOutcome(bytes) {
  const reader = new Reader(body("ABL_PKO3", bytes));
  const tag = reader.natural();
  let result;
  const checkpoint = () => reader.optional(() => { const state = reader.field(); body("ABL_PST3", state); return state; });
  switch (tag) {
    case 0n: result = { kind: "progressed", state: checkpoint() }; break;
    case 1n: result = { kind: "requested", state: checkpoint(), request: reader.field() }; body("ABL_ERQ3", result.request); break;
    case 2n: result = { kind: "yielded", state: checkpoint() }; break;
    case 3n: result = { kind: "completed", value: reader.field() }; break;
    case 4n: result = { kind: "failed", value: reader.field(), cleanupFailures: failures(reader.field()), cancellation: reader.optional(() => reason(reader)) }; break;
    case 5n: result = { kind: "cancelled", reason: reason(reader), cleanupFailures: failures(reader.field()) }; break;
    case 6n: {
      const arenas = ["input", "working", "output", "memory"], id = reader.natural();
      if (id > 3n) throw new Error("InvalidTag");
      result = { kind: "needs_capacity", arena: arenas[Number(id)] };
      for (const key of ["input", "working", "output", "memoryPages"]) {
        const bytes = reader.natural(), provenance = reader.natural();
        if (provenance > 2n || (provenance === 0n && bytes !== 0n)) throw new Error("InvalidOutcome");
        result[key] = { bytes, provenance: ["not_observed", "exact", "lower_bound"][Number(provenance)] };
      }
      break;
    }
    default: throw new Error("InvalidTag");
  }
  reader.finish(); return result;
}
export async function decodeRequest(bytes) {
  const encoded = body("ABL_ERQ3", bytes), reader = new Reader(encoded);
  const result = { programIdentity: reader.take(32), pendingStateDigest: reader.take(32), effect: reader.natural(),
    semanticIdentityBytes: reader.field(), payloadSchema: reader.field(), resumeSchema: reader.field(), payload: reader.field() };
  const bindingLength = reader.position;
  result.requestIdentity = reader.take(32); reader.finish();
  result.semanticIdentity = UTF8.decode(result.semanticIdentityBytes);
  if (!result.semanticIdentityBytes.length) throw new Error("InvalidRequest");
  const expected = await digest(concat(encoder.encode("boundary.effect-request/v3\0"), encoded.subarray(0, bindingLength)));
  if (!same(expected, result.requestIdentity)) throw new Error("InvalidRequest");
  validateValue(result.payloadSchema, result.payload); decodeSchema(result.resumeSchema);
  return result;
}
export async function encodeResult(requestBytes, value) {
  value = copyBytes(value);
  const request = await decodeRequest(requestBytes);
  validateValue(request.resumeSchema, value);
  return frame("ABL_ERS3", concat(request.requestIdentity, field(value)));
}
