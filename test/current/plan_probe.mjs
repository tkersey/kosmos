import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { KERNEL_CONTROLS, KERNEL_ROLES } from "../../src/embedding/abi.mjs";
import { decodeOutcome, decodeVerdict } from "../../src/embedding/codec.mjs";
import { rewriteCases } from "./rewrite_cases.mjs";

const [probePath, fixtureTool, rewrites] = process.argv.slice(2);
const bytes = new Uint8Array(await readFile(probePath));
const module = await WebAssembly.compile(bytes);
const { cases: [c1] } = await rewriteCases(bytes, fixtureTool, rewrites);
const roles = ["main", "projector", "storage", "clone_context", "clone_rebase"];
const alterations = { constant: [1, "immediate"], source: [2, "source"] };
const identity = 3n, owner = 9n;
const digest = source => new Uint8Array(createHash("sha256").update(source).digest());
const UTF8 = new TextDecoder();

async function fresh(role, alteration) {
  const probe = (await WebAssembly.instantiate(module, {})).exports;
  if (alteration !== undefined) assert.equal(probe.probe_alter(role, alterations[alteration][0]), 1);
  return probe;
}

function open(probe) {
  const memory = (pointer, length) => new Uint8Array(probe.memory.buffer, pointer, Number(length));
  const status = code => {
    if (code === 0) return;
    throw new Error(UTF8.decode(memory(probe.world_error_ptr(), probe.world_error_len())) || "status " + code);
  };
  const call = (name, values) => status(probe[name](...KERNEL_ROLES[name].map(role => values[role])));
  const stage = input => {
    status(probe.world_prepare_input(identity, BigInt(input.length)));
    memory(probe.world_input_ptr(), input.length).set(input);
    return BigInt(input.length);
  };
  const output = () => memory(probe.world_output_ptr(), probe.world_output_len()).slice();
  status(probe.world_initialize(identity));
  status(probe.world_set_limits(identity, 2n << 20n, 144n << 20n, 2n << 20n));
  call("world_attach_owner", { instance: identity, issuer: owner });
  return {
    prepareRuntime(guest, artifact) {
      const approved = digest(artifact);
      const record = new Uint8Array(8 + guest.length + 8 + artifact.length + 32 + 8 + 32);
      const view = new DataView(record.buffer);
      let at = 0;
      const field = part => {
        view.setBigUint64(at, BigInt(part.length), true);
        record.set(part, at + 8);
        at += 8 + part.length;
      };
      field(guest);
      field(artifact);
      record.set(approved, at);
      view.setBigUint64(at + 32, 1n, true);
      record.set(approved, at + 40);
      call("world_prepare_runtime", { instance: identity, input: stage(record) });
      return probe.world_handle();
    },
    runtimeInfo(kind, handle) {
      call("world_runtime_info", { instance: identity, kind, handle });
      const info = output();
      return { executor: ["base", "compiled", "direct", "pending"][info[2]], paired: (info[3] & 1) === 1, owner: (info[3] & 4) === 4 };
    },
    start(prepared, initialArgs) {
      call("world_start", { instance: identity, prepared, input: stage(initialArgs) });
      return probe.world_handle();
    },
    arm(resident, sequence) {
      call("world_arm", { instance: identity, resident, issuer: owner, sequence });
    },
    drive(resident, { control = "none", value = new Uint8Array(), checkpoint = false }) {
      const tag = KERNEL_CONTROLS.findIndex(([name]) => name === control);
      call("world_drive", {
        instance: identity, resident, control: tag, "quantum.present": 0, quantum: 0n,
        checkpoint: checkpoint ? 1 : 0, input: stage(value),
      });
      return output();
    },
    evidence(resident, sequence) {
      call("world_evidence", { instance: identity, resident, issuer: owner, sequence });
      return output();
    },
    replay(prepared, record) {
      call("world_replay", { instance: identity, prepared, budget: (1n << 64n) - 1n, measure: 0n, input: stage(record) });
      return decodeVerdict(output());
    },
  };
}

async function selection(role, alteration) {
  const probe = await fresh(role, alteration);
  const length = c1.guest.length + c1.artifact.length;
  const pointer = probe.probe_buffer(length);
  assert.notEqual(pointer, 0);
  const input = new Uint8Array(probe.memory.buffer, pointer, length);
  input.set(c1.guest);
  input.set(c1.artifact, c1.guest.length);
  const result = probe.probe_refusal(c1.guest.length);
  assert.notEqual(result, 0);
  const text = new Uint8Array(probe.memory.buffer, result, 1024);
  return { report: JSON.parse(UTF8.decode(text.subarray(0, text.indexOf(0)))), altered: probe.probe_altered() };
}

async function drive(role, alteration) {
  const probe = await fresh(role, alteration);
  const kernel = open(probe);
  const prepared = kernel.prepareRuntime(c1.guest, c1.artifact);
  const planned = kernel.runtimeInfo(0, prepared);
  const resident = kernel.start(prepared, c1.initialArgs);
  const executing = kernel.runtimeInfo(1, resident);
  let compiled = 0n, sequence = 0n;
  for (const { command, expected } of c1.turns) {
    kernel.arm(resident, ++sequence);
    assert.deepEqual(kernel.drive(resident, command), expected, "outcome differs from native");
    const verdict = kernel.replay(prepared, kernel.evidence(resident, sequence));
    assert.equal(verdict.verdict, "agreement");
    assert.equal(verdict.pair === null, !executing.paired);
    compiled += verdict.compiled;
  }
  assert.equal(decodeOutcome(c1.turns.at(-1).expected).kind, "completed");
  return { planned, executing, compiled, altered: probe.probe_altered() };
}

const unaltered = await drive();
assert.deepEqual(unaltered.planned, { executor: "compiled", paired: true, owner: true });
assert.deepEqual(unaltered.executing, unaltered.planned);
assert.ok(unaltered.compiled > 0n);
assert.deepEqual(Object.keys((await selection()).report.selection), ["compiled"]);
const refused = {};
for (const [index, role] of roles.entries()) {
  for (const [alteration, [, reason]] of Object.entries(alterations)) {
    const { report, altered } = await selection(index, alteration);
    assert.equal(altered, 1, role + " " + alteration + " was not altered");
    assert.equal(report.selection.refused.validation.image, role);
    assert.equal(report.selection.refused.validation.at.reason, reason);
    refused[role + "/" + alteration] = report.selection.refused.validation.at;
  }
  const based = await drive(index, "constant");
  assert.equal(based.altered, 1);
  assert.deepEqual(based.planned, { executor: "base", paired: false, owner: true });
  assert.deepEqual(based.executing, based.planned);
  assert.equal(based.compiled, 0n);
}
console.log("five altered roles refused in wasm", JSON.stringify({ probe: createHash("sha256").update(bytes).digest("hex"), refused }));
