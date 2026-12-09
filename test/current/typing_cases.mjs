import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { createHash } from "node:crypto";
import { preparedPeer } from "./prepared_peer.mjs";
import { typingCases, runTypingCases } from "./typing_run.mjs";
import { Kernel, encodeInput } from "../../src/embedding/index.mjs";

const [kernelPath, nativePath, casesPath] = process.argv.slice(2);
const kernel = new Uint8Array(await readFile(kernelPath));
const host = await Kernel.create({ bytes: kernel, expectedSha256: createHash("sha256").update(kernel).digest("hex") });
host.setLimits({ input: 1 << 20, working: 64 << 20, output: 1 << 20 });
const peer = preparedPeer(nativePath);
const cases = typingCases(new Uint8Array(await readFile(casesPath)));
const counts = await runTypingCases(host, cases, async (testCase, bytes) => {
  const result = await peer.invoke(encodeInput({ image: testCase.image, initialArgs: testCase.initialArgs }));
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(bytes, new Uint8Array(result.stdout));
});
await peer.close();
assert.equal(counts.mismatched, 0);
assert.ok(counts.typings > 0 && counts.completed > 0 && counts.failed > 0);
console.log(JSON.stringify({ check: "crafted blob typings agree in wasm, native and the oracle", ...counts }));
