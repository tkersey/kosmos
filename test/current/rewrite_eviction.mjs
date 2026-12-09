import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { Kernel, decodeOutcome, encodeInput } from "../../src/embedding/index.mjs";

const digest = bytes => createHash("sha256").update(bytes).digest("hex");

export async function checkEviction(kernelBytes, fixtureTool, rewrites, evictionDirectory) {
  const kernel = await Kernel.create({ bytes: kernelBytes, expectedSha256: digest(kernelBytes) });
  kernel.setLimits({ input: 2 << 20, working: 192 << 20, output: 2 << 20 });
  const issuer = 29n;
  kernel.attachOwner(issuer);
  const recursive = execFileSync(fixtureTool, ["image", "recursive"]);
  const images = ["c1", "c2", ...Array.from({ length: 15 }, (_, index) => `constant-${index}`)];
  const cases = [];
  for (const name of images) {
    const constant = name.startsWith("constant-");
    const directory = constant ? evictionDirectory : rewrites;
    const guest = constant ? await readFile(join(directory, `${name}.bpi3`)) : recursive;
    const initialArgs = constant ? new Uint8Array() : Uint8Array.of(2, 0, 0, 0, 0, 0, 0, 0);
    const artifact = await readFile(join(directory, `${name}.kar`));
    const expectedSha256 = digest(artifact);
    const expected = new Uint8Array(execFileSync(fixtureTool, ["invoke"], {
      input: encodeInput({ image: guest, initialArgs }),
    }));
    const terminal = decodeOutcome(expected);
    assert.equal(terminal.kind, "completed");
    if (constant) assert.deepEqual(terminal.value, Uint8Array.of(Number(name.slice("constant-".length))));
    cases.push({ guest, artifact, expectedSha256, approvedRoots: [expectedSha256], initialArgs, expected });
  }
  assert.equal(new Set(cases.map(test => test.expectedSha256)).size, 17);

  let sequence = 0n, compiled = 0n;
  function run(test) {
    const prepared = kernel.prepareRuntime(test);
    const session = kernel.start(prepared, test.initialArgs);
    const info = kernel.runtimeInfo(session);
    assert.equal(info.executor, "compiled");
    assert.equal(info.pair.artifact, test.expectedSha256);
    const key = { issuer, sequence: ++sequence };
    kernel.arm(session, key);
    assert.deepEqual(kernel.drive(session, { checkpoint: true }), test.expected);
    const verdict = kernel.replay(prepared, kernel.evidence(session, key));
    assert.deepEqual([verdict.verdict, verdict.issuer, verdict.sequence], ["agreement", issuer, sequence]);
    assert.equal(Buffer.from(verdict.pair).toString("hex"), info.pair.artifact + info.pair.compiler + info.pair.code);
    assert.ok(verdict.compiled > 0n);
    compiled += verdict.compiled;
    kernel.close(session);
    const live = kernel.usage().workingLive;
    kernel.releasePrepared(prepared);
    return live - kernel.usage().workingLive;
  }

  const targets = cases.slice(0, 2);
  const fillers = cases.slice(2);
  const cold = targets.map(run);
  for (const test of fillers.slice(0, -1)) run(test);
  const warm = targets.map(run);
  for (const [index, released] of warm.entries()) assert.ok(released > cold[index]);
  run(fillers.at(-1));
  assert.deepEqual(targets.map(run), cold, "both rebuilt plans retain a new artifact admission");
  const plateau = () => {
    const { workingLive, memoryBytes } = kernel.usage();
    return { workingLive: Number(workingLive), memoryBytes };
  };
  const firstLive = plateau().workingLive;
  function rotate() {
    for (const test of fillers) run(test);
    assert.deepEqual(targets.map(run), cold);
    const usage = plateau();
    assert.equal(usage.workingLive, firstLive);
    return usage;
  }
  const rotationLimit = 16;
  const stableRotations = 3;
  let steady = rotate(), unchanged = 0, rotations = 1;
  while (unchanged < stableRotations) {
    assert.ok(rotations < rotationLimit, `reserved memory still grew after ${rotations} rotations`);
    const usage = rotate();
    rotations++;
    unchanged = usage.memoryBytes === steady.memoryBytes ? unchanged + 1 : 0;
    steady = usage;
  }
  console.log("rewritten plan eviction", JSON.stringify({
    identities: cases.length, runs: Number(sequence), compiled: String(compiled), rotations,
    warmReleaseBytes: warm.map(Number), rebuiltReleaseBytes: cold.map(Number), ...steady,
  }));
}
