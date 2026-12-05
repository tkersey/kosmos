// Environment-neutral byte embedding: no filesystem, Node imports, or policy callbacks.
import { compileKernelWasm, KERNEL_ABI_VERSION, wasmRange } from "./wasm.mjs";
import { KERNEL_CONTROLS, KERNEL_ROLES } from "./abi.mjs";
import { copyBytes, u64, UTF8 } from "./wire.mjs";
import { decodeMeasurement, decodeOutcome, decodeVerdict } from "./codec.mjs";
import { kosmosError } from "./errors.mjs";
const authority = Symbol("admitted kernel");
const empty = new Uint8Array();

export class Kernel {
  #guest; #module; #identity; #tokens = new WeakMap(); #meter = null;
  static async create({ bytes, expectedSha256, instanceId }) {
    const module = await compileKernelWasm(bytes, expectedSha256);
    const instance = await WebAssembly.instantiate(module, {});
    if (instanceId === undefined) {
      const words = crypto.getRandomValues(new Uint32Array(2));
      instanceId = (BigInt(words[0]) << 32n) | BigInt(words[1]);
      if (instanceId === 0n) instanceId = 1n;
    }
    return new Kernel(authority, module, instance.exports, u64(instanceId));
  }
  constructor(token, module, guest, identity) {
    if (token !== authority) throw new TypeError("use Kernel.create");
    this.#module = module; // Keep the admitted code alive only with its Kernel.
    this.#guest = guest; this.#identity = identity;
    if (guest.world_abi_version() !== KERNEL_ABI_VERSION) throw kosmosError("WORLD_KERNEL_ABI_INVALID", `Kernel ABI is not version ${KERNEL_ABI_VERSION}`);
    this.#status(guest.world_initialize(identity));
  }
  #bytes() { return new Uint8Array(wasmRange(this.#guest.memory, this.#guest.world_output_ptr(), this.#guest.world_output_len(), "output")); }
  #status(status) {
    if (status === 0) return;
    if (status === 1) {
      const capacity = decodeOutcome(this.#bytes());
      if (capacity.kind !== "needs_capacity") throw kosmosError("WORLD_KERNEL_PROTOCOL_INVALID", "Capacity status lacks a capacity outcome");
      const bound = capacity[capacity.arena === "memory" ? "memoryPages" : capacity.arena];
      throw kosmosError("WORLD_CAPACITY", "Kernel requires more physical capacity", { arena: capacity.arena, amount: bound.bytes, provenance: bound.provenance });
    }
    const diagnostic = UTF8.decode(wasmRange(this.#guest.memory, this.#guest.world_error_ptr(), this.#guest.world_error_len(), "diagnostic"));
    throw kosmosError("WORLD_KERNEL_REJECTED", "Kernel rejected the operation", {
      diagnostic: /^[A-Za-z][A-Za-z0-9]{0,127}$/.test(diagnostic) ? diagnostic : "UnknownKernelError",
    });
  }
  #stage(bytes) {
    this.#meter = null;
    const owned = copyBytes(bytes);
    this.#status(this.#guest.world_prepare_input(this.#identity, BigInt(owned.length)));
    wasmRange(this.#guest.memory, this.#guest.world_input_ptr(), BigInt(owned.length), "input").set(owned);
    return BigInt(owned.length);
  }
  #token(kind, issued) {
    const handle = BigInt.asUintN(64, issued);
    if (handle === 0n) throw kosmosError("WORLD_KERNEL_HANDLE_INVALID", "Kernel returned an invalid handle");
    const token = Object.freeze({ kind });
    this.#tokens.set(token, { kind, handle, live: true });
    return token;
  }
  #handle(token, kind) {
    const entry = this.#tokens.get(token);
    if (!entry || !entry.live || entry.kind !== kind) throw kosmosError("WORLD_HANDLE_INVALID", "Handle is released or belongs to another kernel");
    return entry;
  }
  #allow(allowance) {
    this.#meter = null;
    if (allowance === null || allowance === undefined) return;
    this.#status(this.#guest.world_prepare_allowance(this.#identity, u64(allowance)));
  }
  #metering(call) {
    this.#meter = null;
    try {
      return call();
    } finally {
      this.#meter = Object.freeze({ remainder: this.#guest.world_remainder(), work: this.#guest.world_work() });
    }
  }
  #call(name, values) {
    const roles = KERNEL_ROLES[name];
    if (roles.length !== Object.keys(values).length || !roles.every(role => Object.hasOwn(values, role))) throw new TypeError(`${name} roles differ from the ABI table`);
    this.#status(this.#metering(() => this.#guest[name](...roles.map(role => values[role]))));
  }
  setLimits({ input, working, output }) {
    this.#status(this.#guest.world_set_limits(this.#identity, u64(input), u64(working), u64(output)));
  }
  invoke(command) {
    const length = this.#stage(command);
    this.#status(this.#metering(() => this.#guest.world_invoke(this.#identity, length)));
    return this.#bytes();
  }
  prepare(image) {
    const length = this.#stage(image);
    this.#call("world_prepare", { instance: this.#identity, input: length });
    return this.#token("prepared", this.#guest.world_handle());
  }
  releasePrepared(token) {
    const entry = this.#handle(token, "prepared");
    this.#call("world_release_prepared", { instance: this.#identity, prepared: entry.handle });
    entry.live = false;
  }
  start(token, args = empty, { allowance = null } = {}) {
    const entry = this.#handle(token, "prepared"), length = this.#stage(args);
    this.#allow(allowance);
    this.#call("world_start", { instance: this.#identity, prepared: entry.handle, input: length });
    return this.#token("session", this.#guest.world_handle());
  }
  restore(token, state, { allowance = null } = {}) {
    const entry = this.#handle(token, "prepared"), length = this.#stage(state);
    this.#allow(allowance);
    this.#call("world_restore", { instance: this.#identity, prepared: entry.handle, input: length });
    return this.#token("session", this.#guest.world_handle());
  }
  prepareRuntime({ guest, artifact, expectedSha256, approvedRoots = [] }) {
    if (typeof expectedSha256 !== "string" || !/^[0-9a-f]{64}$/.test(expectedSha256)) throw new TypeError("expected runtime SHA-256 is required");
    const roots = approvedRoots.map(root => { if (typeof root !== "string" || !/^[0-9a-f]{64}$/.test(root)) throw new TypeError("approved roots are SHA-256 digests"); return root; });
    const ownedGuest = copyBytes(guest), ownedArtifact = copyBytes(artifact);
    const record = new Uint8Array(8 + ownedGuest.length + 8 + ownedArtifact.length + 32 + 8 + 32 * roots.length);
    const view = new DataView(record.buffer);
    let at = 0;
    const field = bytes => { view.setBigUint64(at, BigInt(bytes.length), true); record.set(bytes, at + 8); at += 8 + bytes.length; };
    const digest = text => { for (let i = 0; i < 32; i++) record[at + i] = parseInt(text.slice(2 * i, 2 * i + 2), 16); at += 32; };
    field(ownedGuest); field(ownedArtifact); digest(expectedSha256);
    view.setBigUint64(at, BigInt(roots.length), true); at += 8;
    roots.forEach(digest);
    const length = this.#stage(record);
    this.#call("world_prepare_runtime", { instance: this.#identity, input: length });
    return this.#token("prepared", this.#guest.world_handle());
  }
  runtimeInfo(token) {
    const entry = this.#tokens.get(token);
    if (!entry || !entry.live) throw kosmosError("WORLD_HANDLE_INVALID", "Handle is released or belongs to another kernel");
    this.#call("world_runtime_info", { instance: this.#identity, kind: entry.kind === "prepared" ? 0 : 1, handle: entry.handle });
    const bytes = this.#bytes();
    if (bytes.length !== 132 || bytes[0] !== 1 || bytes[2] > 3) throw kosmosError("WORLD_KERNEL_PROTOCOL_INVALID", "Runtime information has an unknown shape");
    const hex = (from) => Array.from(bytes.subarray(from, from + 32), byte => byte.toString(16).padStart(2, "0")).join("");
    return Object.freeze({
      executor: ["base", "compiled", "direct", "pending", "ahead", "generated"][bytes[2]],
      artifact: hex(4),
      pair: bytes[3] & 1 ? Object.freeze({ artifact: hex(36), compiler: hex(68), code: hex(100) }) : null,
      fenced: Boolean(bytes[3] & 2),
      owner: Boolean(bytes[3] & 4),
    });
  }
  attachOwner(issuer) {
    this.#call("world_attach_owner", { instance: this.#identity, issuer: u64(issuer) });
  }
  arm(token, { issuer, sequence }) {
    const entry = this.#handle(token, "session");
    this.#call("world_arm", { instance: this.#identity, resident: entry.handle, issuer: u64(issuer), sequence: u64(sequence) });
  }
  evidence(token, { issuer, sequence }) {
    const entry = this.#handle(token, "session");
    this.#call("world_evidence", { instance: this.#identity, resident: entry.handle, issuer: u64(issuer), sequence: u64(sequence) });
    const bytes = this.#bytes();
    return bytes.length === 0 ? null : bytes;
  }
  adopt(token, record) {
    const entry = this.#handle(token, "session"), length = this.#stage(record);
    this.#call("world_adopt", { instance: this.#identity, resident: entry.handle, input: length });
  }
  replayBytes(token, record, budget = (1n << 64n) - 1n, measure = false) {
    if (typeof measure !== "boolean") throw new TypeError("measure is a boolean");
    const entry = this.#handle(token, "prepared"), length = this.#stage(record);
    this.#call("world_replay", { instance: this.#identity, prepared: entry.handle, budget: u64(budget), measure: measure ? 1n : 0n, input: length });
    return this.#bytes();
  }
  replay(token, record, budget, measure = false) {
    const bytes = this.replayBytes(token, record, budget, measure);
    if (!measure) return decodeVerdict(bytes);
    return Object.freeze({ ...decodeVerdict(bytes.subarray(0, 130)), measurement: decodeMeasurement(bytes.subarray(130)) });
  }
  fence(pair) {
    const owned = copyBytes(pair);
    if (owned.length !== 96) throw new TypeError("a fence names its 96-byte pair");
    const length = this.#stage(owned);
    this.#call("world_fence", { instance: this.#identity, input: length });
  }
  metered() {
    return this.#meter;
  }
  fingerprint() {
    return BigInt.asUintN(64, this.#guest.world_fingerprint());
  }
  drive(token, { control = "none", value = empty, quantum = null, checkpoint = false, allowance = null } = {}) {
    const entry = this.#handle(token, "session");
    const tag = KERNEL_CONTROLS.findIndex(([name]) => name === control);
    if (typeof control !== "string" || tag < 0 || typeof checkpoint !== "boolean") throw new TypeError("invalid drive options");
    const bytes = typeof value === "string" ? new TextEncoder().encode(value) : copyBytes(value);
    if (!KERNEL_CONTROLS[tag][1] && bytes.length) throw new TypeError("control takes no payload");
    const limit = quantum === null ? 0n : u64(quantum);
    const length = this.#stage(bytes);
    this.#allow(allowance);
    this.#call("world_drive", { instance: this.#identity, resident: entry.handle, control: tag, "quantum.present": quantum === null ? 0 : 1, quantum: limit, checkpoint: checkpoint ? 1 : 0, input: length });
    return this.#bytes();
  }
  checkpoint(token, { transfer = false, allowance = null } = {}) {
    if (typeof transfer !== "boolean") throw new TypeError("transfer must be Boolean");
    const entry = this.#handle(token, "session");
    this.#allow(allowance);
    this.#call(transfer ? "world_take_checkpoint" : "world_checkpoint", { instance: this.#identity, resident: entry.handle });
    const bytes = this.#bytes();
    if (transfer) entry.live = false;
    return bytes;
  }
  close(token) {
    const entry = this.#handle(token, "session");
    this.#call("world_close", { instance: this.#identity, resident: entry.handle });
    entry.live = false;
  }
  discard(token) {
    const entry = this.#handle(token, "session");
    this.#call("world_discard", { instance: this.#identity, resident: entry.handle });
    entry.live = false;
  }
  refusal() {
    return UTF8.decode(wasmRange(this.#guest.memory, this.#guest.world_refusal_ptr(), this.#guest.world_refusal_len(), "refusal"));
  }
  usage() {
    return Object.freeze({ workingLive: this.#guest.world_working_live(), workingPeak: this.#guest.world_working_peak(), memoryBytes: this.#guest.memory.buffer.byteLength });
  }
}
