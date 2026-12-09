import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const [module, packet] = await Promise.all(process.argv.slice(2).map(path => readFile(path)));
const { instance } = await WebAssembly.instantiate(module);
const { memory, metered_publication, handoff_buffer, receive_handoff } = instance.exports;
function check(code) {
  if (code === 0n) return;
  const bytes = new Uint8Array(memory.buffer, Number(code & 0xffffffffn), Number(code >> 32n));
  assert.fail(new TextDecoder().decode(bytes));
}
check(metered_publication());
const pointer = handoff_buffer(packet.length);
assert.notEqual(pointer, 0);
new Uint8Array(memory.buffer, pointer, packet.length).set(packet);
check(receive_handoff(pointer, packet.length));
console.log("wasm32 publication parity, native-to-wasm32 handoff and authored refusal parity passed");
