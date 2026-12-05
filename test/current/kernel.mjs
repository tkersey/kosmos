import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import * as kosmos from "../../src/embedding/index.mjs";
import { inspectKernelWasm, KERNEL_EXPORT_NAMES, wasmRange } from "../../src/embedding/wasm.mjs";
import { checkRewritten } from "./runtime_host.mjs";
import { replayFiles, checkResourceReplay } from "./replay_peer.mjs";
import { join } from "node:path";
const { Kernel, encodeInput, decodeOutcome, decodeRequest, encodeResult } = kosmos;

const [kernelPath, fixtureTool, rewrites, replayer] = process.argv.slice(2);
const bytes = new Uint8Array(await readFile(kernelPath));
const expectedSha256 = createHash("sha256").update(bytes).digest("hex");
const inspection = inspectKernelWasm(bytes);
assert.equal(inspection.importCount, 0);
assert.equal(inspection.memory.shared, false);
assert.equal(inspection.memory.maximumPages, 4096);
const module = new WebAssembly.Module(bytes);
assert.deepEqual(WebAssembly.Module.exports(module).map(x => x.name).sort(), [...KERNEL_EXPORT_NAMES].sort());
// The authored evaluator carries its admitted code and ordinary machine state.
// Keep physical capacity explicit; the capacity/rollback checks below still
// lower each arena to its measured live usage or zero.
const limits = { input: 2 << 20, working: 128 << 20, output: 2 << 20 };
let identity = 1n;
async function kernel() {
  const k = await Kernel.create({ bytes, expectedSha256, instanceId: identity++ });
  k.setLimits(limits);
  return k;
}
const image = name => new Uint8Array(execFileSync(fixtureTool, ["image", name], { maxBuffer: 8 << 20 }));
const native = command => new Uint8Array(execFileSync(fixtureTool, ["invoke"], { input: command, maxBuffer: 8 << 20 }));
const integer = n => { const bytes = new Uint8Array(8); new DataView(bytes.buffer).setBigUint64(0, BigInt(n), true); return bytes; };

async function measureIdleWorking() {
  const fresh = await kernel();
  const program = image("install");
  assert.equal(fresh.usage().workingLive, 0n);
  fresh.setLimits({ ...limits, working: 1 });
  assert.throws(() => fresh.prepare(program), err => err.code === "WORLD_CAPACITY" &&
    err.details.arena === "working" && err.details.amount > 1n);
  assert.equal(fresh.usage().workingLive, 0n);
  fresh.setLimits(limits);
  const prepared = fresh.prepare(program);
  const { workingPeak, workingLive } = fresh.usage();
  fresh.releasePrepared(prepared);
  const idle = fresh.usage().workingLive;
  assert.ok(workingPeak >= workingLive && workingLive > idle && idle > 0n);
  assert.throws(() => fresh.setLimits({ ...limits, working: idle - 1n }),
    err => err.details?.diagnostic === "InvalidCapacity");
  fresh.setLimits({ ...limits, working: idle });
  assert.throws(() => fresh.prepare(program), err => err.code === "WORLD_CAPACITY" &&
    err.details.arena === "working" && err.details.amount > idle);
  assert.equal(fresh.usage().workingLive, idle);
  return idle;
}

const idleWorking = await measureIdleWorking();
{
  const k = await kernel();
  const prepared = k.prepare(image("resource"));
  let session = k.start(prepared);
  assert.equal(k.fingerprint(), 0n);
  let prior = 0n;
  let state;
  for (const [quantum, kind] of [[1, "progressed"], [null, "requested"]]) {
    const outcome = decodeOutcome(k.drive(session, { quantum, checkpoint: true }));
    assert.equal(outcome.kind, kind);
    const print = k.fingerprint();
    assert.ok(print > 0n && print < 1n << 64n);
    assert.equal(k.fingerprint(), print);
    assert.notEqual(print, prior);
    prior = print;
    assert.deepEqual(k.checkpoint(session), outcome.state);
    assert.equal(k.fingerprint(), print);
    state = k.checkpoint(session, { transfer: true });
    assert.deepEqual(state, outcome.state);
    assert.equal(k.fingerprint(), print);
    session = k.restore(prepared, state);
    assert.equal(k.fingerprint(), print);
  }
  k.runtimeInfo(session);
  assert.equal(k.fingerprint(), 0n);
  assert.equal(decodeOutcome(k.drive(session)).state, null);
  assert.equal(k.fingerprint(), 0n);
  k.checkpoint(session);
  assert.throws(() => k.restore(prepared, state.subarray(0, 1)), { code: "WORLD_KERNEL_REJECTED" });
  assert.equal(k.fingerprint(), 0n);
  k.discard(session);
  k.setLimits({ ...limits, output: 0 });
  session = k.restore(prepared, state);
  assert.equal(k.fingerprint(), prior);
  assert.throws(() => k.checkpoint(session), { code: "WORLD_CAPACITY" });
  assert.equal(k.fingerprint(), 0n);
  k.discard(session);
  k.releasePrepared(prepared);
}
const replayProgram = image("diagnostic-replay");
for (const scenario of ["matching", "mismatch"]) {
  const initialArgs = new Uint8Array(execFileSync(fixtureTool, ["replay-input", scenario]));
  const command = encodeInput({ image: replayProgram, initialArgs });
  const expected = native(command);
  const completed = decodeOutcome(expected);
  assert.equal(completed.kind, "completed");
  const report = JSON.parse(execFileSync(fixtureTool, ["replay-result"], { input: completed.value }));
  assert.equal(report.stop, scenario === "matching" ? "terminal_matched" : "payload_mismatch");
  assert.equal(report.matched, scenario === "matching" ? 1 : 0);
  assert.equal(report.boundary, scenario === "matching" ? "completed" : "parked");
  assert.equal(report.snapshot_status, report.boundary);
  assert.equal(report.observation, scenario === "matching" ? "completed" : "requested");
  if (scenario === "matching") assert.equal(report.completed_hex, "0500000000000000");
  assert.ok(report.checkpoint_bytes > 0);
  let k = await kernel();
  const prepared = k.prepare(replayProgram);
  const session = k.start(prepared, initialArgs);
  k.releasePrepared(prepared);
  const interrupted = decodeOutcome(k.drive(session, { quantum: 47, checkpoint: true }));
  assert.equal(interrupted.kind, "progressed");
  const checkpoint = k.checkpoint(session, { transfer: true });
  assert.deepEqual(checkpoint, interrupted.state);
  assert.equal(k.usage().workingLive, idleWorking);
  const continuation = encodeInput({ image: replayProgram, state: checkpoint });
  assert.deepEqual(native(continuation), expected, `replay ${scenario} native restore`);
  initialArgs.fill(255);
  k = await kernel();
  const restoredPreparation = k.prepare(replayProgram);
  const restored = k.restore(restoredPreparation, checkpoint);
  k.releasePrepared(restoredPreparation);
  assert.deepEqual(k.drive(restored), expected, `replay ${scenario} native/WASM result and captured state after fresh restore`);
  k.close(restored);
  assert.equal(k.usage().workingLive, idleWorking);
}

// A native specialization crosses only the existing canonical guest boundary.
// The shipped generic WASM image is unchanged and receives no outer capsule.
{
  const program = image("recursive");
  const command = encodeInput({ image: program, initialArgs: integer(9), quantum: 3 });
  const specialized = new Uint8Array(execFileSync(fixtureTool, ["specialized-invoke"], { input: command, maxBuffer: 8 << 20 }));
  assert.deepEqual(specialized, native(command));
  const cut = decodeOutcome(specialized);
  assert.ok(cut.state);
  const continuation = encodeInput({ image: program, state: cut.state, quantum: 10000 });
  const k = await kernel();
  const result = k.invoke(continuation);
  assert.deepEqual(result, native(continuation));
  assert.equal(decodeOutcome(result).kind, "completed");
}
async function leaf(request) {
  const decoded = await decodeRequest(request);
  const name = decoded.semanticIdentity;
  if (name === "example/resource-acquire") return encodeResult(request, integer(41));
  if (name === "component/release") {
    assert.deepEqual(decoded.payload, integer(83));
    return encodeResult(request, new Uint8Array());
  }
  if (name === "retained-scope/release") {
    assert.deepEqual(decoded.payload, integer(77));
    return encodeResult(request, new Uint8Array());
  }
  if (["example/tail-cleanup", "example/resource-use", "example/resource-release", "example/generator-release", "custody/release"].includes(name)) return encodeResult(request, new Uint8Array());
  throw new Error(`unbound fixture operation ${name}`);
}

await assert.rejects(Kernel.create({ bytes, expectedSha256: "0".repeat(64) }), { code: "WORLD_KERNEL_IDENTITY_INVALID" });
const wrongProfile = bytes.slice();
const needle = new TextEncoder().encode("world_abi_version");
const offset = Buffer.from(wrongProfile).indexOf(needle);
assert.ok(offset >= 0);
wrongProfile[offset + 6] = "x".charCodeAt(0);
await assert.rejects(Kernel.create({ bytes: wrongProfile, expectedSha256: createHash("sha256").update(wrongProfile).digest("hex") }));

let boundaries = 0, transfers = 0;
const terminal = [];
for (const [name, args] of [["retainedScope", []], ["retainedScopeGeneral", []], ["branchingTailProtected", [1]], ["branchingTail", [1]], ["install", []], ["deep", []], ["recursive", integer(100)], ["resource", []], ["custody", []], ["reentrant", []], ["generator", []], ["shallow", [0]], ["scalarContracts", [0]], ["components", []], ["componentsDouble", []], ["componentsRecursive", integer(100)]]) {
  const program = image(name);
  const quantum = name.startsWith("branchingTail") || name.startsWith("retainedScope") ? 1 : 23;
  let k = await kernel();
  const prepared = k.prepare(program);
  let session = k.start(prepared, new Uint8Array(args));
  k.releasePrepared(prepared); // Active session retains the admitted owner.
  assert.throws(() => k.start(prepared), { code: "WORLD_HANDLE_INVALID" });
  let state = k.checkpoint(session), control = "none", value = new Uint8Array();
  let yields = 0, releases = 0;
  for (let round = 0; ; round++) {
    assert.ok(round < 512, `${name} failed to finish`);
    const command = encodeInput({ image: program, state, control, value, quantum });
    const expected = native(command);
    assert.deepEqual(k.invoke(command), expected, `${name} fresh guest boundary ${round}`);
    const actual = k.drive(session, { control, value, quantum, checkpoint: true });
    assert.deepEqual(actual, expected, `${name} boundary ${round}`);
    const outcome = decodeOutcome(actual);
    boundaries++;
    if (["completed", "failed", "cancelled"].includes(outcome.kind)) {
      if (name === "components" || name === "componentsDouble" || name.startsWith("retainedScope")) {
        assert.equal(yields, 1);
        assert.equal(releases, 1);
      }
      terminal.push({ name, kind: outcome.kind, value: Buffer.from(outcome.value ?? []).toString("hex") });
      k.close(session);
      assert.equal(k.usage().workingLive, idleWorking);
      assert.throws(() => k.drive(session), { code: "WORLD_HANDLE_INVALID" });
      break;
    }
    state = outcome.state;
    assert.ok(state);
    if (outcome.kind === "requested") {
      if (["component/release", "retained-scope/release"].includes((await decodeRequest(outcome.request)).semanticIdentity)) releases++;
      control = "reply"; value = await leaf(outcome.request);
    }
    else { control = outcome.kind === "yielded" ? "resume_yield" : "none"; value = new Uint8Array(); }
    if (outcome.kind === "yielded") yields++;
    if (round === 0 || outcome.kind === "requested") {
      const checkpoint = k.checkpoint(session, { transfer: true });
      assert.deepEqual(checkpoint, state);
      assert.equal(k.usage().workingLive, idleWorking);
      const old = k;
      k = await kernel();
      assert.throws(() => k.drive(session), { code: "WORLD_HANDLE_INVALID" });
      assert.throws(() => old.checkpoint(session), { code: "WORLD_HANDLE_INVALID" });
      const preparation = k.prepare(program);
      session = k.restore(preparation, checkpoint);
      k.releasePrepared(preparation);
      transfers++;
    }
  }
}
assert.equal(terminal.find(x => x.name === "branchingTail").value, "3c00000000000000");
assert.equal(terminal.find(x => x.name === "branchingTailProtected").value, "3c00000000000000");
for (const name of ["retainedScope", "retainedScopeGeneral"])
  assert.equal(terminal.find(x => x.name === name).value, "61040000000000006300000000000000");
assert.equal(terminal.find(x => x.name === "install").value, "2008000000000000");
assert.equal(terminal.find(x => x.name === "resource").value, "2a00000000000000");
assert.equal(terminal.find(x => x.name === "reentrant").value, "7100000000000000");
assert.equal(terminal.find(x => x.name === "generator").value, "2a000000000000002b00000000000000");
assert.equal(terminal.find(x => x.name === "components").value, "5300000000000000");
assert.equal(terminal.find(x => x.name === "componentsDouble").value, "a600000000000000");
assert.equal(terminal.find(x => x.name === "componentsRecursive").value, "01");

// Physical failures cannot consume the parked response or transfer custody.
const k = await kernel(), program = image("resource"), p = k.prepare(program), s = k.start(p);
k.releasePrepared(p);
const initial = k.checkpoint(s);
let controlCoercions = 0;
const coercedControl = { toString() { controlCoercions++; return "none"; } };
for (const control of ["toString", "constructor", "__proto__", "hasOwnProperty", "unknown", null, 0, coercedControl]) {
  assert.throws(() => k.drive(s, { control, quantum: 1 }), TypeError);
  assert.deepEqual(k.checkpoint(s), initial, "invalid controls must not advance the session");
  assert.throws(() => encodeInput({ image: program, initialArgs: new Uint8Array(), control }), TypeError);
}
assert.equal(controlCoercions, 0, "control admission must not invoke caller coercion hooks");
assert.throws(() => k.close(s), error => error.details?.diagnostic === "InvalidState");
assert.equal(k.refusal(), "UnfinishedSession");
const pending = decodeOutcome(k.drive(s, { checkpoint: true }));
assert.equal(k.refusal(), "");
const response = await leaf(pending.request);
k.setLimits({ ...limits, output: 0 });
assert.throws(() => k.drive(s, { control: "reply", value: response, checkpoint: true }), error => error.code === "WORLD_CAPACITY" && error.details.arena === "output");
assert.throws(() => k.checkpoint(s, { transfer: true }), { code: "WORLD_CAPACITY" });
k.setLimits(limits);
assert.deepEqual(k.checkpoint(s), pending.state);
const used = decodeOutcome(k.drive(s, { control: "reply", value: response, checkpoint: true }));
assert.equal((await decodeRequest(used.request)).semanticIdentity, "example/resource-use");
const acquired = await leaf(used.request);
k.setLimits({ ...limits, working: k.usage().workingLive });
assert.throws(() => k.drive(s, { control: "reply", value: acquired }), error => error.code === "WORLD_CAPACITY" && error.details.arena === "working");
k.setLimits(limits);
assert.deepEqual(k.checkpoint(s), used.state);
const released = decodeOutcome(k.drive(s, { control: "reply", value: acquired }));
assert.equal(released.state, null);
const final = decodeOutcome(k.drive(s, { control: "reply", value: await leaf(released.request) }));
assert.equal(final.kind, "completed");
k.close(s);
assert.equal(k.usage().workingLive, idleWorking);

// Reuse one preparation across terminal Sessions without accumulating live or
// reserved memory. The explicit allocator must reuse out-of-order frees.
const reusable = await kernel(), reusableImage = image("install");
const obsolete = reusableImage.slice(); obsolete[7] = 50;
assert.throws(() => reusable.prepare(obsolete), error => error.details?.diagnostic === "InvalidInput");
assert.equal(reusable.refusal(), "InvalidFamily");
assert.throws(() => reusable.invoke(reusableImage),
  error => error.details?.diagnostic === "InvalidInput");
assert.equal(reusable.refusal(), "InvalidFamily");
const reusablePrepared = reusable.prepare(reusableImage);
const discarded = reusable.start(reusablePrepared);
reusable.discard(discarded);
assert.throws(() => reusable.discard(discarded));
let steady;
for (let i = 0; i < 12; i++) {
  const active = reusable.start(reusablePrepared);
  assert.equal(decodeOutcome(reusable.drive(active)).kind, "completed");
  reusable.close(active);
  const usage = reusable.usage();
  if (steady) {
    assert.equal(usage.workingLive, steady.workingLive);
    assert.equal(usage.memoryBytes, steady.memoryBytes);
  } else steady = usage;
}
reusable.releasePrepared(reusablePrepared);
assert.equal(reusable.usage().workingLive, idleWorking);

// This identity seeds the serial floor at 2^47 - 1, so the first handle sets bit 63.
{
  const high = await Kernel.create({ bytes, expectedSha256, instanceId: 3677624007626059569n });
  high.setLimits(limits);
  const prepared = high.prepare(reusableImage);
  const session = high.start(prepared);
  assert.equal(decodeOutcome(high.drive(session)).kind, "completed");
  high.close(session);
  high.releasePrepared(prepared);
  assert.equal(high.usage().workingLive, idleWorking);
  const raw = new WebAssembly.Instance(module, {}).exports;
  assert.equal(raw.world_initialize(3677624007626059569n), 0);
  assert.equal(raw.world_set_limits(3677624007626059569n, BigInt(limits.input), BigInt(limits.working), BigInt(limits.output)), 0);
  assert.equal(raw.world_prepare_input(3677624007626059569n, BigInt(reusableImage.length)), 0);
  wasmRange(raw.memory, raw.world_input_ptr(), BigInt(reusableImage.length), "input").set(reusableImage);
  assert.equal(raw.world_prepare(3677624007626059569n, BigInt(reusableImage.length)), 0);
  assert.equal(BigInt.asUintN(64, raw.world_handle()), 1n << 63n);
}

// One instance holds many objects; misuse is refused with InvalidHandle and changes no object.
{
  const [e, other] = [new WebAssembly.Instance(module, {}).exports, new WebAssembly.Instance(module, {}).exports];
  const words = [BigInt(limits.input), BigInt(limits.working), BigInt(limits.output)];
  for (const [x, id] of [[e, 11n], [other, 12n]]) {
    assert.equal(x.world_initialize(id), 0);
    assert.equal(x.world_set_limits(id, ...words), 0);
  }
  const stage = (x, id, bytes) => {
    assert.equal(x.world_prepare_input(id, BigInt(bytes.length)), 0);
    wasmRange(x.memory, x.world_input_ptr(), BigInt(bytes.length), "input").set(bytes);
    return BigInt(bytes.length);
  };
  const out = x => new Uint8Array(wasmRange(x.memory, x.world_output_ptr(), x.world_output_len(), "output"));
  const created = (x, status) => {
    assert.equal(status, 0);
    const handle = BigInt.asUintN(64, x.world_handle());
    assert.ok(handle >= 1n << 16n);
    return handle;
  };
  const diagnostic = x => new TextDecoder().decode(wasmRange(x.memory, x.world_error_ptr(), x.world_error_len(), "diagnostic"));
  const refused = (x, status, name = "InvalidHandle") => {
    assert.equal(status, 2);
    assert.equal(diagnostic(x), name);
    assert.equal(x.world_handle(), 0n);
    assert.equal(x.world_fingerprint(), 0n);
  };
  const none = x => stage(x, x === e ? 11n : 12n, new Uint8Array());
  const program = image("install");
  const prepared = [0, 1].map(() => created(e, e.world_prepare(11n, stage(e, 11n, program))));
  const sessions = prepared.flatMap(p => [0, 1].map(() => created(e, e.world_start(11n, p, none(e)))));
  assert.equal(new Set([...prepared, ...sessions]).size, 6);
  const foreign = created(other, other.world_prepare(12n, stage(other, 12n, program)));
  refused(other, other.world_start(13n, foreign, 0n), "InvalidInstance");
  assert.notEqual(foreign >> 16n, prepared[0] >> 16n);
  const states = sessions.map(s => { assert.equal(e.world_checkpoint(11n, s), 0); return out(e); });
  assert.notEqual(e.world_fingerprint(), 0n);
  refused(e, e.world_initialize(11n), "InvalidInstance");
  const live = e.world_working_live();
  refused(e, e.world_start(11n, foreign, none(e)));
  refused(other, other.world_start(12n, prepared[0], none(other)));
  refused(e, e.world_start(11n, sessions[0], none(e)));
  refused(e, e.world_checkpoint(11n, prepared[0]));
  refused(e, e.world_release_prepared(11n, sessions[1]));
  for (const forged of [sessions[0] ^ 1n, sessions[0] + (1n << 16n), sessions[0] & 0xffffn, 0n, (1n << 64n) - 1n])
    refused(e, e.world_checkpoint(11n, forged));
  assert.equal(e.world_working_live(), live);
  sessions.forEach((s, index) => { assert.equal(e.world_checkpoint(11n, s), 0); assert.deepEqual(out(e), states[index]); });
  assert.equal(e.world_release_prepared(11n, prepared[0]), 0);
  refused(e, e.world_release_prepared(11n, prepared[0]));
  refused(e, e.world_start(11n, prepared[0], none(e)));
  assert.equal(e.world_take_checkpoint(11n, sessions[0]), 0);
  const taken = out(e);
  refused(e, e.world_checkpoint(11n, sessions[0]));
  refused(e, e.world_take_checkpoint(11n, sessions[0]));
  refused(e, e.world_close(11n, sessions[1]), "InvalidState");
  assert.equal(new TextDecoder().decode(wasmRange(e.memory, e.world_refusal_ptr(), e.world_refusal_len(), "refusal")), "UnfinishedSession");
  refused(e, e.world_close(12n, sessions[1]), "InvalidInstance");
  assert.equal(e.world_refusal_len(), 0n);
  assert.equal(e.world_discard(11n, sessions[1]), 0);
  refused(e, e.world_discard(11n, sessions[1]));
  const moved = created(other, other.world_restore(12n, foreign, stage(other, 12n, taken)));
  for (const [x, id, s] of [[other, 12n, moved], ...sessions.slice(2).map(s => [e, 11n, s])]) {
    assert.equal(x.world_drive(id, s, 0, 0, 0n, 0, none(x)), 0);
    assert.equal(decodeOutcome(out(x)).kind, "completed");
    assert.equal(x.world_close(id, s), 0);
    refused(x, x.world_close(id, s));
  }
  for (const [x, id, p] of [[e, 11n, prepared[1]], [other, 12n, foreign]]) {
    assert.equal(x.world_release_prepared(id, p), 0);
    assert.equal(x.world_working_live(), idleWorking);
  }
  const held = Array.from({ length: 16 }, () => created(e, e.world_prepare(11n, stage(e, 11n, program))));
  refused(e, e.world_prepare(11n, stage(e, 11n, program)), "RegistryFull");
  held.forEach(p => assert.equal(e.world_release_prepared(11n, p), 0));
}

// Raw ABI bounds and namespace checks are independent of JS handle wrappers.
const raw = new WebAssembly.Instance(module, {}).exports;
assert.equal(raw.world_initialize(999n), 0);
assert.equal(raw.world_initialize(999n), 2);
assert.equal(raw.world_prepare_input(998n, 0n), 2);
assert.equal(raw.world_invoke(999n, 0n), 2);
assert.equal(raw.world_prepare_input(999n, 0n), 0);
assert.equal(raw.world_invoke(999n, 1n), 2);
assert.equal(raw.world_close(999n, 1n), 2);
assert.equal(raw.world_prepare_input(999n, 1n << 32n), 2);
assert.equal(raw.world_set_limits(999n, 1n, 1n << 32n, 1n), 2);
{
  const runtimeBytes = new Uint8Array(execFileSync(fixtureTool, ["runtime"], { maxBuffer: 8 << 20 }));
  const expected = createHash("sha256").update(runtimeBytes).digest("hex");
  const program = image("recursive");
  const k = await kernel();
  assert.throws(() => k.prepareRuntime({ guest: program, artifact: runtimeBytes, expectedSha256: "0".repeat(64) }),
    err => err.details?.diagnostic === "InvalidInput");
  const unowned = k.prepareRuntime({ guest: program, artifact: runtimeBytes, expectedSha256: expected });
  const before = k.runtimeInfo(unowned);
  assert.deepEqual([before.executor, before.owner, before.pair, before.artifact], ["base", false, null, expected]);
  k.releasePrepared(unowned);
  assert.throws(() => k.fence(new Uint8Array(96)), err => err.details?.diagnostic === "InvalidState");
  k.attachOwner(5n);
  assert.throws(() => k.attachOwner(6n), err => err.details?.diagnostic === "InvalidState");
  const prepared = k.prepareRuntime({ guest: program, artifact: runtimeBytes, expectedSha256: expected });
  const planned = k.runtimeInfo(prepared);
  assert.deepEqual([planned.executor, planned.owner, planned.fenced], ["compiled", true, false]);
  const packaged = k.prepare(program);
  const packagedSession = k.start(packaged, integer(30));
  for (const handle of [packaged, packagedSession]) {
    const info = k.runtimeInfo(handle);
    assert.deepEqual([info.executor, info.pair], ["direct", null]);
  }
  k.discard(packagedSession);
  k.releasePrepared(packaged);
  const grant = 1n << 40n;
  const session = k.start(prepared, integer(30), { allowance: grant });
  let meter = k.metered();
  assert.equal(meter.remainder, grant - meter.work);
  assert.equal(k.runtimeInfo(session).executor, "compiled");
  assert.deepEqual(k.runtimeInfo(session).pair, planned.pair);
  let compiled = 0n, sequence = 0n, outcome;
  do {
    sequence++;
    assert.ok(sequence < 4096n);
    const key = { issuer: 5n, sequence };
    k.arm(session, key);
    const driven = k.drive(session, { quantum: 7, allowance: grant });
    outcome = decodeOutcome(driven);
    meter = k.metered();
    assert.ok(meter.work > 0n && meter.remainder === grant - meter.work);
    const record = k.evidence(session, key);
    assert.ok(record && record.length > 0);
    assert.equal(k.evidence(session, key), null);
    const verdict = k.replay(prepared, record);
    assert.deepEqual([verdict.verdict, verdict.issuer, verdict.sequence], ["agreement", 5n, sequence]);
    const plainBytes = k.replayBytes(prepared, record);
    assert.deepEqual(k.replayBytes(prepared, record, undefined, true).subarray(0, 130), plainBytes);
    const { measurement } = k.replay(prepared, record, undefined, true);
    assert.deepEqual([measurement.issuer, measurement.sequence, measurement.next], [5n, sequence, verdict.step]);
    assert.equal(Buffer.from(measurement.capture).toString("hex"), createHash("sha256").update(record).digest("hex"));
    assert.ok(measurement.end !== null && measurement.steps.length > 0);
    const last = measurement.steps.at(-1);
    assert.deepEqual([last.result.kind, last.kind, last.step], ["published", outcome.kind, verdict.step - 1n]);
    assert.equal(Buffer.from(last.result.outcome).toString("hex"), createHash("sha256").update(driven).digest("hex"));
    compiled += verdict.compiled;
  } while (outcome.kind === "progressed");
  assert.equal(outcome.kind, "completed");
  assert.ok(compiled > 0n);
  k.close(session);
  assert.equal(k.metered().remainder, 0n);
  k.setLimits({ ...limits, input: 1 });
  assert.throws(() => k.start(prepared, integer(30), { allowance: grant }),
    error => error.code === "WORLD_CAPACITY" && error.details.arena === "input");
  assert.equal(k.metered(), null);
  k.setLimits(limits);
  const pairBytes = Uint8Array.from(Buffer.from(planned.pair.artifact + planned.pair.compiler + planned.pair.code, "hex"));
  k.fence(pairBytes);
  assert.deepEqual([k.runtimeInfo(prepared).executor, k.runtimeInfo(prepared).fenced], ["base", true]);
  const later = k.start(prepared, integer(30));
  assert.equal(k.runtimeInfo(later).executor, "base");
  k.discard(later);
  k.releasePrepared(prepared);
  if (rewrites) {
    const kernel = { bytes, sha256: expectedSha256 };
    const resource = image("resource");
    const files = replayFiles(replayer, expectedSha256);
    try {
      await checkRewritten(kosmos, kernel, rewrites, program, resource, expected, files);
      await checkResourceReplay(kosmos, kernel, {
        guest: resource, artifact: await readFile(join(rewrites, "resource.kar")),
      }, files, runtimeBytes, leaf);
    } finally {
      files.finish();
    }
  }
}

console.log(JSON.stringify({ check: "ABI 7 native/Node canonical agreement", kernelSha256: expectedSha256, boundaries, transfers, terminal, node: process.version }));
