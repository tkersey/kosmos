import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { Kernel, decodeOutcome, encodeInput } from "../../src/embedding/index.mjs";

const limits = { input: 2 << 20, working: 144 << 20, output: 2 << 20 };
const initialArgs = Uint8Array.of(30, 0, 0, 0, 0, 0, 0, 0);
const drive = { quantum: 7, checkpoint: true };
const key = { issuer: 7n, sequence: 1n };
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");

function expectCapacity(operation, arena, budget, exact) {
  assert.throws(operation, error => {
    assert.equal(error.code, "WORLD_CAPACITY");
    assert.equal(error.details.arena, arena);
    assert.ok(error.details.amount > BigInt(budget));
    if (exact !== undefined) assert.equal(error.details.amount, BigInt(exact));
    return true;
  });
}

function checkPreparation(kernel, fields, expected) {
  const inputBytes = fields.guest.length + fields.artifact.length + 56 + 32 * fields.approvedRoots.length;
  const prepare = () => kernel.prepareRuntime(fields);
  const handles = [];
  for (const arena of ["input", "working"]) {
    const live = kernel.usage().workingLive;
    const budget = arena === "input" ? inputBytes - 1 : Number(live);
    kernel.setLimits({ ...limits, [arena]: budget });
    expectCapacity(prepare, arena, budget, arena === "input" ? inputBytes : undefined);
    assert.equal(kernel.usage().workingLive, live);
    kernel.setLimits(limits);
    const prepared = prepare();
    handles.push(prepared);
    const session = kernel.start(prepared, initialArgs);
    assert.equal(kernel.runtimeInfo(session).executor, "compiled");
    assert.deepEqual(kernel.drive(session, drive), expected);
    kernel.discard(session);
  }
  while (handles.length < 16) handles.push(prepare());
  for (const handle of handles.slice(1)) kernel.releasePrepared(handle);
  return handles[0];
}

function checkDrive(kernel, prepared, expected) {
  const session = kernel.start(prepared, initialArgs);
  const before = kernel.checkpoint(session);
  const info = kernel.runtimeInfo(session);
  assert.equal(info.executor, "compiled");
  kernel.setLimits({ ...limits, output: expected.length - 1 });
  const publish = () => kernel.drive(session, drive);
  expectCapacity(publish, "output", expected.length - 1, expected.length);
  assert.deepEqual(kernel.checkpoint(session), before);
  kernel.setLimits(limits);
  assert.deepEqual(kernel.runtimeInfo(session), info);
  assert.deepEqual(publish(), expected);
  const cost = kernel.metered().work;
  kernel.discard(session);

  const limited = kernel.start(prepared, initialArgs);
  assert.deepEqual(kernel.checkpoint(limited), before);
  assert.ok(cost > 1n);
  const metered = allowance => kernel.drive(limited, { ...drive, allowance });
  assert.throws(() => metered(cost - 1n),
    error => error.code === "WORLD_KERNEL_REJECTED" && error.details.diagnostic === "Limit");
  assert.deepEqual(kernel.checkpoint(limited), before);
  assert.deepEqual(kernel.runtimeInfo(limited), info);
  assert.deepEqual(metered(cost), expected);
  assert.deepEqual(kernel.metered(), { remainder: 0n, work: cost });
  kernel.discard(limited);
  return cost;
}

function checkEvidence(kernel, prepared, expected) {
  let reference;
  for (const retry of [false, true]) {
    const session = kernel.start(prepared, initialArgs);
    kernel.arm(session, key);
    assert.deepEqual(kernel.drive(session, drive), expected);
    const committed = kernel.checkpoint(session);
    const retrieve = () => kernel.evidence(session, key);
    if (retry) {
      kernel.setLimits({ ...limits, output: reference.length - 1 });
      expectCapacity(retrieve, "output", reference.length - 1, reference.length);
      assert.deepEqual(kernel.checkpoint(session), committed);
      kernel.setLimits(limits);
    }
    const record = retrieve();
    if (retry) assert.deepEqual(record, reference);
    else reference = record;
    assert.equal(kernel.replay(prepared, record).verdict, "agreement");
    assert.equal(retrieve(), null);
    assert.deepEqual(kernel.checkpoint(session), committed);
    kernel.discard(session);
  }
  return reference.length;
}

function checkSealRefusal(kernel, prepared, session, attempt, before, reference) {
  kernel.setLimits(limits);
  assert.deepEqual(kernel.checkpoint(session), before);
  assert.deepEqual(kernel.drive(session, { quantum: 1 }), reference.output);
  const verdict = kernel.replay(prepared, kernel.evidence(session, attempt));
  assert.equal(verdict.verdict, "agreement");
  assert.equal(verdict.sequence, attempt.sequence);
  assert.deepEqual(kernel.checkpoint(session), reference.cut);
  kernel.discard(session);
}

function checkCaptureLoss(kernel, prepared) {
  let working = limits.working, reference, refusals = 0;
  for (let probe = 0; probe < 256; probe++) {
    const session = kernel.start(prepared, initialArgs);
    assert.equal(kernel.runtimeInfo(session).executor, "compiled");
    const attempt = { ...key, sequence: BigInt(probe + 1) };
    kernel.arm(session, attempt);
    const before = kernel.checkpoint(session);
    kernel.setLimits({ ...limits, working });
    let output;
    try {
      output = kernel.drive(session, { quantum: 1 });
    } catch (error) {
      assert.equal(error.code, "WORLD_CAPACITY");
      assert.equal(error.details.arena, "working");
      assert.ok(error.details.amount > BigInt(working));
      assert.ok(reference);
      checkSealRefusal(kernel, prepared, session, attempt, before, reference);
      refusals++;
      working -= 64;
      continue;
    }
    const peak = Number(kernel.usage().workingPeak);
    const record = kernel.evidence(session, attempt);
    kernel.setLimits(limits);
    const verdict = kernel.replay(prepared, record);
    const cut = kernel.checkpoint(session);
    const held = new Set([attempt.sequence]);
    if (verdict.verdict === "agreement" && verdict.issuer === attempt.issuer) held.delete(verdict.sequence);
    assert.equal(verdict.issuer, attempt.issuer);
    assert.equal(verdict.sequence, attempt.sequence);
    if (reference) {
      assert.deepEqual(output, reference.output);
      assert.deepEqual(cut, reference.cut);
    } else {
      assert.equal(decodeOutcome(output).kind, "progressed");
      assert.equal(verdict.verdict, "agreement");
      reference = { output, cut };
    }
    kernel.discard(session);
    if (verdict.verdict === "incomplete") {
      assert.equal(verdict.detail, 2);
      assert.equal(verdict.pair, null);
      assert.throws(() => kernel.fence(verdict.pair), TypeError);
      assert.equal(kernel.runtimeInfo(prepared).fenced, false);
      assert.ok(held.has(attempt.sequence));
      assert.ok(refusals > 0);
      return { working, refusals };
    }
    assert.equal(verdict.verdict, "agreement");
    assert.equal(held.size, 0);
    assert.ok(peak <= working);
    working = peak - 1;
  }
  assert.fail("no successful armed drive with incomplete capture");
}

export async function checkRewriteLimits(bytes, fixtureTool, rewrites) {
  const kernel = await Kernel.create({ bytes, expectedSha256: sha256(bytes) });
  kernel.setLimits(limits);
  kernel.attachOwner(key.issuer);
  const guest = new Uint8Array(execFileSync(fixtureTool, ["image", "recursive"]));
  const artifact = await readFile(join(rewrites, "c1.kar"));
  const digest = sha256(artifact);
  const fields = { guest, artifact, expectedSha256: digest, approvedRoots: [digest] };
  const expected = new Uint8Array(execFileSync(fixtureTool, ["invoke"], {
    input: encodeInput({ image: guest, initialArgs, quantum: drive.quantum }),
  }));
  const prepared = checkPreparation(kernel, fields, expected);
  const cost = checkDrive(kernel, prepared, expected);
  const evidenceBytes = checkEvidence(kernel, prepared, expected);
  const capture = checkCaptureLoss(kernel, prepared);
  kernel.releasePrepared(prepared);
  console.log(JSON.stringify({ check: "rewritten runtime limits", inputBytes: guest.length + artifact.length + 88,
    driveBytes: expected.length, evidenceBytes, turnWork: Number(cost), captureBudget: capture.working,
    sealRefusals: capture.refusals, verdict: "incomplete/capture" }));
}
