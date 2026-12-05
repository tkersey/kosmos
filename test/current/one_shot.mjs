import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { decodeOutcome, encodeInput } from "../../src/embedding/codec.mjs";

const [kernel, program] = process.argv.slice(2);
const image = await readFile(program);
const { instance } = await WebAssembly.instantiate(await readFile(kernel));
const guest = instance.exports;
assert.equal(guest.world_initialize(1n), 0);
assert.equal(guest.world_set_limits(1n, 2n << 20n, 128n << 20n, 2n << 20n), 0);

function invoke(command, selected, perturb = false) {
  guest.probe_select(selected, Number(perturb));
  const length = BigInt(command.length);
  assert.equal(guest.world_prepare_input(1n, length), 0);
  new Uint8Array(guest.memory.buffer, guest.world_input_ptr(), command.length).set(command);
  const status = guest.world_invoke(1n, length);
  if (perturb) {
    assert.equal(status, 2);
    const reason = new Uint8Array(guest.memory.buffer,
      guest.world_refusal_ptr(), Number(guest.world_refusal_len()));
    assert.equal(new TextDecoder().decode(reason), "RealizationDiverged");
    assert.equal(guest.world_output_len(), 0n);
  } else {
    assert.equal(status, 0);
  }
  assert.equal(guest.probe_realization(), selected);
  if (selected === 3) assert.ok(guest.probe_comparisons() >= (perturb ? 1n : 2n));
  else assert.equal(guest.probe_comparisons(), 0n);
  return new Uint8Array(guest.memory.buffer, guest.world_output_ptr(),
    Number(guest.world_output_len())).slice();
}

const initialArgs = new Uint8Array(8);
initialArgs[0] = 128;
const initial = encodeInput({ image, initialArgs, quantum: 1 });
const state = decodeOutcome(invoke(initial, 1)).state;
assert.ok(state?.length);
for (const command of [initial, encodeInput({ image, state, quantum: 1 })]) {
  const direct = invoke(command, 1);
  assert.deepEqual(invoke(command, 2), direct);
  assert.deepEqual(invoke(command, 3), direct);
  invoke(command, 3, true);
}
console.log("Packaged direct, forced base and in-kernel lockstep agree on fresh and restored cuts");
