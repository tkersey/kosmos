import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const reference = await readFile(process.argv[2]);
const { instance } = await WebAssembly.instantiate(reference);
assert.equal(instance.exports.check_identity(), 1);
assert.equal(instance.exports.check_width(), 1);
const kernel = await readFile(process.argv[3]);
for (const path of process.argv.slice(4)) {
  const source = await readFile(path);
  assert(reference.includes(source), path);
  assert(!kernel.includes(source), path);
}
