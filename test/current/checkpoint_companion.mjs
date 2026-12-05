import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { createHash, createPrivateKey, sign } from "node:crypto";
import { chmod, mkdir, readFile, stat, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { promisify } from "node:util";

const execute = promisify(execFile);

export async function checkCompanion({ root, scratch, fixtures, kernelPath, expectedSha256, kosmos }) {
  const home = join(scratch, "home");
  const unavailable = join(scratch, "readonly-home");
  await mkdir(home);
  await mkdir(unavailable, { mode: 0o500 });
  const companion = join(scratch, "checkpoint.proof");
  const image = execFileSync(fixtures, ["image", "recursive"]);
  const args = Buffer.alloc(8);
  args.writeBigUInt64LE(9n);
  const command = (state, quantum) => kosmos.encodeInput({
    image, ...(state ? { state } : { initialArgs: args }), quantum,
  });
  const reference = input => execFileSync(fixtures, ["invoke"], { input });
  async function run(input, path, options, settings = {}) {
    const inputPath = join(scratch, path);
    await writeFile(inputPath, input);
    const cliArgs = [join(root, "bin/kosmos.mjs"), "invoke", "--kernel", settings.kernel ?? kernelPath,
      "--sha256", settings.digest ?? expectedSha256, "--input", inputPath, ...options];
    try {
      return { status: 0, ...await execute(process.execPath, cliArgs, {
        env: { ...process.env, HOME: settings.home ?? home }, encoding: "buffer",
      }) };
    } catch (error) { return { status: error.code, stdout: error.stdout, stderr: error.stderr }; }
  }
  function refused(result, why) {
    assert.notEqual(result.status, 0);
    assert.equal(result.stdout.length, 0);
    if (why) assert.match(result.stderr.toString(), why);
  }
  const inputs = [command(null, 1), command(null, 3)];
  const outputs = inputs.map(reference);
  assert.notDeepEqual(outputs[0], outputs[1]);
  const plain = await run(inputs[0], "plain.pki", [], { home: unavailable });
  assert.equal(plain.status, 0, plain.stderr.toString());
  assert.deepEqual(plain.stdout, outputs[0]);
  assert.match(plain.stderr.toString(), /cannot be resumed/);
  const results = await Promise.all(inputs.map((input, i) => run(input, `race-${i}.pki`, ["--checkpoint-out", companion])));
  const winner = results.findIndex(result => result.status === 0);
  assert.notEqual(winner, -1, results.map(result => result.stderr.toString()).join(" / "));
  assert.deepEqual(results[winner].stdout, outputs[winner]);
  refused(results[1 - winner], /EEXIST/);
  assert.equal((await stat(companion)).mode & 0o777, 0o600);
  const original = await readFile(companion);
  const state = kosmos.decodeOutcome(outputs[winner]).state;
  const restore = command(state, 10000);
  const resumed = await run(restore, "resume.pki", ["--checkpoint-in", companion]);
  assert.equal(resumed.status, 0, resumed.stderr.toString());
  assert.deepEqual(resumed.stdout, reference(restore));
  const terminal = join(scratch, "terminal.proof");
  refused(await run(restore, "terminal.pki", ["--checkpoint-in", companion, "--checkpoint-out", terminal]),
    /requires an outcome with a reusable cut/);
  await assert.rejects(stat(terminal), { code: "ENOENT" });
  refused(await run(inputs[winner], "original.pki", ["--checkpoint-out", companion]), /EEXIST/);
  assert.deepEqual(await readFile(companion), original);
  refused(await run(restore, "bare.pki", []), /requires --checkpoint-in/);
  refused(await run(restore, "lost.pki", ["--checkpoint-in", companion], { home: unavailable }));
  const foreign = kosmos.encodeInput({ image: execFileSync(fixtures, ["image", "install"]), state });
  refused(await run(foreign, "guest.pki", ["--checkpoint-in", companion]), /checkpoint proof/);
  const otherState = kosmos.decodeOutcome(outputs[1 - winner]).state;
  refused(await run(command(otherState, 10000), "other.pki", ["--checkpoint-in", companion]), /checkpoint proof/);
  const damaged = join(scratch, "partial.proof");
  await writeFile(damaged, original.subarray(0, original.length / 2));
  refused(await run(restore, "partial.pki", ["--checkpoint-in", damaged]));
  refused(await run(inputs[0], "occupied.pki", ["--checkpoint-out", damaged]), /EEXIST/);
  const signed = JSON.parse(original);
  signed.record.source = "0".repeat(64);
  await writeFile(damaged, JSON.stringify(signed));
  refused(await run(restore, "tamper.pki", ["--checkpoint-in", damaged]), /checkpoint proof/);
  const key = createPrivateKey({ key: await readFile(join(home, ".kosmos-checkpoint-issuer", "checkpoint-issuer.pk8")),
    format: "der", type: "pkcs8" });
  signed.signature = sign(null, Buffer.from(JSON.stringify(signed.record)), key).toString("hex");
  await writeFile(damaged, JSON.stringify(signed));
  refused(await run(restore, "family.pki", ["--checkpoint-in", damaged]), /checkpoint proof/);
  const altered = Buffer.concat([await readFile(kernelPath), Buffer.from([0, 2, 1, 120])]);
  const otherKernel = join(scratch, "other.wasm");
  await writeFile(otherKernel, altered);
  refused(await run(inputs[0], "caller-hash.pki", ["--checkpoint-out", damaged], {
    kernel: otherKernel, digest: createHash("sha256").update(altered).digest("hex"),
  }), /installed checkpoint family/);
  await chmod(unavailable, 0o700);
}
