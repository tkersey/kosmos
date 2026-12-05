import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { isMainThread, workerData } from "node:worker_threads";

const limits = { input: 2 << 20, working: 144 << 20, output: 2 << 20 };
const initialArgs = Uint8Array.of(30, 0, 0, 0, 0, 0, 0, 0);
const allowance = 1n << 40n;
const owner = 5n;
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
const pairBytes = pair => new Uint8Array(Buffer.from(pair.artifact + pair.compiler + pair.code, "hex"));

export async function rejectsRequestFields(host, fields, digest) {
  const forbidden = {
    approvedRoots: [digest], expectedSha256: digest, approvalDigest: digest,
    approve: digest, issuer: owner, owner, sequence: 1n, fence: new Uint8Array(96),
  };
  for (const [key, value] of Object.entries(forbidden)) {
    await assert.rejects(host.handle({ op: "prepare", ...fields, [key]: value }),
      { code: "WORLD_REQUEST_INVALID" }, `prepare must refuse request field ${key}`);
  }
}

export async function rejectsAncestor(host, fields) {
  await assert.rejects(host.handle({ op: "prepare", ...fields }), { code: "WORLD_RUNTIME_UNAPPROVED" },
    "an ancestor cannot approve this child");
}

export function requireCompiledCoverage(compiled) {
  assert.ok(compiled > 0n, `expected positive compiled coverage, got ${compiled}`);
}

export async function runRecursive(kosmos, kernel, fields, issuer, peer) {
  const runtimeSha256 = sha256(fields.artifact);
  const guestSha256 = sha256(fields.guest);
  const approve = request => {
    assert.equal(request.runtimeSha256, runtimeSha256);
    assert.equal(request.guestSha256, guestSha256);
    return runtimeSha256;
  };
  const outcomes = [];
  const meters = [];
  let compiled = 0n, records = 0, lastSequence = -1n, replay, replayPrepared;
  if (issuer !== undefined) {
    replay = await kosmos.Kernel.create({ bytes: kernel.bytes, expectedSha256: kernel.sha256 });
    replay.setLimits(limits);
    replayPrepared = replay.prepareRuntime({ ...fields, expectedSha256: runtimeSha256, approvedRoots: [runtimeSha256] });
  }
  let executing;
  function sink(event) {
    assert.equal(event.runtimeSha256, runtimeSha256);
    assert.equal(event.guestSha256, guestSha256);
    assert.equal(event.key.issuer, issuer);
    assert.ok(event.key.sequence > lastSequence);
    lastSequence = event.key.sequence;
    assert.deepEqual(event.pair, executing.pair);
    assert.ok(event.record.byteLength > 0);
    assert.equal(kosmos.recordContract(event.record), "kosmos.certification/4");
    const bytes = replay.replayBytes(replayPrepared, event.record);
    if (peer) peer.compare(String(event.key.sequence), event, bytes);
    const verdict = kosmos.decodeVerdict(bytes);
    assert.equal(verdict.verdict, "agreement");
    assert.equal(verdict.issuer, issuer);
    assert.equal(verdict.sequence, lastSequence);
    assert.ok(verdict.step > 0n);
    assert.deepEqual(verdict.pair, pairBytes(event.pair));
    compiled += verdict.compiled;
    records++;
  }
  const capture = issuer === undefined ? {} : { owner: issuer, capture: () => true, sink };
  const host = await kosmos.RuntimeHost.create({ kernel, limits, approve, ...capture });
  const prepared = await host.handle({ op: "prepare", ...fields });
  const planned = await host.handle({ op: "runtimeInfo", handle: prepared });
  const session = await host.handle({ op: "start", prepared, initialArgs, allowance });
  executing = await host.handle({ op: "runtimeInfo", handle: session });
  await host.handle({ op: "release", prepared });
  let kind;
  do {
    assert.ok(outcomes.length < 4096);
    const bytes = await host.handle({ op: "drive", session, quantum: 7, allowance, checkpoint: true });
    const meter = await host.handle({ op: "metered", session });
    assert.ok(meter.work > 0n);
    assert.equal(meter.remainder + meter.work, allowance);
    meters.push(meter.work);
    outcomes.push(bytes);
    if (issuer !== undefined) assert.equal(records, outcomes.length);
    kind = kosmos.decodeOutcome(bytes).kind;
  } while (kind === "progressed");
  assert.equal(kind, "completed");
  await host.handle({ op: "close", session });
  if (replay) replay.releasePrepared(replayPrepared);
  return { planned, executing, compiled, outcomes, meters, records };
}

function checkCompiled(run) {
  requireCompiledCoverage(run.compiled);
  assert.equal(run.planned.executor, "compiled");
  assert.equal(run.executing.executor, "compiled");
  assert.deepEqual(run.planned.pair, run.executing.pair);
  assert.equal(run.records, run.outcomes.length);
}

async function allPreparationSlots(prepare, release) {
  const handles = [];
  for (let index = 0; index < 16; index++) handles.push(await prepare());
  assert.equal(new Set(handles).size, handles.length);
  for (const handle of handles) await release(handle);
}

function rawRefusal(raw, fields, digest, roots, refusal) {
  const approvals = roots === undefined ? {} : { approvedRoots: roots };
  assert.throws(() => raw.prepareRuntime({ ...fields, expectedSha256: digest, ...approvals }),
    error => error.code === "WORLD_KERNEL_REJECTED" && error.details?.diagnostic === "InvalidInput");
  assert.equal(raw.refusal(), refusal);
}

async function checkRefusals(kosmos, kernel, c1, c2, resource, rootDigest) {
  const first = sha256(c1.artifact), second = sha256(c2.artifact);
  assert.equal(new Set([first, second, rootDigest]).size, 3);
  let approved, lookups = 0;
  const host = await kosmos.RuntimeHost.create({
    kernel, limits, approve: async () => {
      lookups++;
      if (approved instanceof Error) throw approved;
      return approved;
    },
  });
  await rejectsRequestFields(host, c1, first);
  for (const request of [
    { op: "attachOwner", issuer: owner }, { op: "arm", session: "x", issuer: owner, sequence: 1n },
    { op: "fence", pair: new Uint8Array(96) },
  ]) {
    await assert.rejects(host.handle(request), { code: "WORLD_REQUEST_INVALID" });
  }
  assert.equal(lookups, 0);
  await assert.rejects(host.handle({ op: "prepare", ...c1 }), { code: "WORLD_RUNTIME_UNAPPROVED" });
  approved = new Error("approval lookup unavailable");
  await assert.rejects(host.handle({ op: "prepare", ...c1 }), { code: "WORLD_RUNTIME_UNAPPROVED" });
  const altered = { ...c1, artifact: new Uint8Array(c1.artifact) };
  altered.artifact[altered.artifact.length - 1] ^= 1;
  approved = first;
  await assert.rejects(host.handle({ op: "prepare", ...altered }), { code: "WORLD_RUNTIME_UNAPPROVED" });
  const wrong = { guest: resource, artifact: c1.artifact };
  await assert.rejects(host.handle({ op: "prepare", ...wrong }), error =>
    error.code === "WORLD_KERNEL_REJECTED" && error.details?.diagnostic === "InvalidInput" &&
    error.details.refusal === "GuestIdentityMismatch");
  for (approved of [first, rootDigest]) await rejectsAncestor(host, c2);
  approved = first;
  await allPreparationSlots(() => host.handle({ op: "prepare", ...c1 }),
    prepared => host.handle({ op: "release", prepared }));
  const staged = [];
  const prepareRuntime = kosmos.Kernel.prototype.prepareRuntime;
  kosmos.Kernel.prototype.prepareRuntime = function (request) {
    staged.push({ expectedSha256: request.expectedSha256, approvedRoots: [...request.approvedRoots] });
    return prepareRuntime.call(this, request);
  };
  try {
    await host.handle({ op: "release", prepared: await host.handle({ op: "prepare", ...c1 }) });
  } finally {
    kosmos.Kernel.prototype.prepareRuntime = prepareRuntime;
  }
  assert.deepEqual(staged, [{ expectedSha256: first, approvedRoots: [first] }]);

  const raw = await kosmos.Kernel.create({ bytes: kernel.bytes, expectedSha256: kernel.sha256 });
  raw.setLimits(limits);
  rawRefusal(raw, altered, first, [first], "ArtifactIdentityMismatch");
  rawRefusal(raw, c1, first, undefined, "UnapprovedRoot");
  for (const ancestor of [first, rootDigest]) rawRefusal(raw, c2, second, [ancestor], "UnapprovedRoot");
  rawRefusal(raw, wrong, first, [first], "GuestIdentityMismatch");
  await allPreparationSlots(() => raw.prepareRuntime({ ...c1, expectedSha256: first, approvedRoots: [first] }),
    prepared => raw.releasePrepared(prepared));
}

async function checkFence(kosmos, kernel, fields) {
  const approved = sha256(fields.artifact);
  const settings = { kernel, limits, owner, approve: () => approved };
  const host = await kosmos.RuntimeHost.create(settings);
  const prepared = await host.handle({ op: "prepare", ...fields });
  let session = await host.handle({ op: "start", prepared, initialArgs });
  const original = await host.handle({ op: "checkpoint", session });
  await assert.rejects(host.handle({ op: "drive", session, issuer: owner }), { code: "WORLD_REQUEST_INVALID" });
  await assert.rejects(host.handle({ op: "drive", session, sequence: 99n }), { code: "WORLD_REQUEST_INVALID" });
  assert.deepEqual(await host.handle({ op: "checkpoint", session }), original);
  const cut = kosmos.decodeOutcome(await host.handle({ op: "drive", session, quantum: 7, checkpoint: true }));
  assert.equal(cut.kind, "progressed");
  const state = await host.handle({ op: "checkpoint", session, transfer: true });
  assert.deepEqual(state, cut.state);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: session }), { code: "WORLD_HANDLE_INVALID" });
  session = await host.handle({ op: "restore", prepared, state });
  const resident = await host.handle({ op: "runtimeInfo", handle: session });
  assert.equal(resident.executor, "compiled");
  await host.fence(pairBytes(resident.pair));
  const later = await host.handle({ op: "prepare", ...fields });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: later })).executor, "base");
  const fresh = await host.handle({ op: "start", prepared: later, initialArgs });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: fresh })).executor, "base");
  assert.equal((await host.handle({ op: "runtimeInfo", handle: session })).executor, "compiled");
  assert.equal(kosmos.decodeOutcome(await host.handle({ op: "drive", session, quantum: 7 })).kind, "progressed");
  assert.equal((await host.handle({ op: "runtimeInfo", handle: session })).executor, "base");
  for (const handle of [session, fresh]) await host.handle({ op: "discard", session: handle });
  for (const handle of [prepared, later]) await host.handle({ op: "release", prepared: handle });
  const imported = await kosmos.RuntimeHost.create(settings);
  await imported.fence(pairBytes(resident.pair));
  const cold = await imported.handle({ op: "prepare", ...fields });
  assert.equal((await imported.handle({ op: "runtimeInfo", handle: cold })).executor, "base");
  const fallback = await imported.handle({ op: "start", prepared: cold, initialArgs });
  assert.equal((await imported.handle({ op: "runtimeInfo", handle: fallback })).executor, "base");
  await imported.handle({ op: "discard", session: fallback });
  await imported.handle({ op: "release", prepared: cold });
}

async function checkFencedCapture(kosmos, kernel, fields) {
  const approved = sha256(fields.artifact);
  const events = [];
  const host = await kosmos.RuntimeHost.create({
    kernel, limits, owner, approve: () => approved, capture: () => true, sink: event => events.push(event),
  });
  const replay = await kosmos.Kernel.create({ bytes: kernel.bytes, expectedSha256: kernel.sha256 });
  replay.setLimits(limits);
  const replayPrepared = replay.prepareRuntime({ ...fields, expectedSha256: approved, approvedRoots: [approved] });
  const prepared = await host.handle({ op: "prepare", ...fields });
  const session = await host.handle({ op: "start", prepared, initialArgs });
  const resident = await host.handle({ op: "runtimeInfo", handle: session });
  assert.equal(resident.executor, "compiled");
  await host.handle({ op: "drive", session, quantum: 7 });
  await host.fence(pairBytes(resident.pair));
  await host.handle({ op: "drive", session, quantum: 7 });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: session })).executor, "base");
  assert.deepEqual(events.map(event => event.pair), [resident.pair, null]);
  const verdicts = events.map(event => replay.replay(replayPrepared, event.record));
  assert.deepEqual(verdicts.map(verdict => verdict.verdict), ["agreement", "agreement"]);
  assert.deepEqual(verdicts[0].pair, pairBytes(resident.pair));
  assert.equal(verdicts[1].pair, null);
  assert.equal(verdicts[1].compiled, 0n);
  await host.handle({ op: "discard", session });
  await host.handle({ op: "release", prepared });
  replay.releasePrepared(replayPrepared);
}

export async function checkRewritten(kosmos, kernel, directory, guest, resource, rootDigest, files) {
  const c1 = { guest, artifact: await readFile(join(directory, "c1.kar")) };
  const c2 = { guest, artifact: await readFile(join(directory, "c2.kar")) };
  await checkRefusals(kosmos, kernel, c1, c2, resource, rootDigest);
  const peer = files.subject("c1", c1);
  const first = await runRecursive(kosmos, kernel, c1, owner, peer);
  checkCompiled(first);
  checkCompiled(await runRecursive(kosmos, kernel, c2, owner));
  const base = await runRecursive(kosmos, kernel, c1);
  assert.equal(base.planned.executor, "base");
  assert.equal(base.executing.executor, "base");
  assert.equal(base.compiled, 0n);
  assert.deepEqual(base.outcomes, first.outcomes);
  assert.deepEqual(base.meters, first.meters);
  await checkFence(kosmos, kernel, c1);
  await checkFencedCapture(kosmos, kernel, c1);
  const { checkCapture } = await import("./runtime_host_capture.mjs");
  const retried = await checkCapture(kosmos, kernel, c1);
  const replay = await kosmos.Kernel.create({ bytes: kernel.bytes, expectedSha256: kernel.sha256 });
  replay.setLimits(limits);
  const prepared = replay.prepareRuntime({ ...c1, expectedSha256: retried.runtimeSha256, approvedRoots: [retried.runtimeSha256] });
  const verdict = replay.replayBytes(prepared, retried.record);
  assert.equal(kosmos.decodeVerdict(verdict).verdict, "agreement");
  peer.compare("retry", retried, verdict);
  replay.releasePrepared(prepared);
}

if (!isMainThread && workerData?.check === "extracted runtime host") {
  const { entry, kernel, guest, artifact } = workerData;
  const kosmos = await import(entry);
  const fields = { guest, artifact };
  await assert.rejects(kosmos.RuntimeHost.create({
    kernel: { ...kernel, sha256: "0".repeat(64) }, limits, approve: () => undefined,
  }), { code: "WORLD_KERNEL_IDENTITY_INVALID" });
  const host = await kosmos.RuntimeHost.create({ kernel, limits, approve: () => undefined });
  await rejectsRequestFields(host, fields, sha256(artifact));
  await assert.rejects(host.handle({ op: "prepare", ...fields }), { code: "WORLD_RUNTIME_UNAPPROVED" });
  checkCompiled(await runRecursive(kosmos, kernel, fields, owner));
}
