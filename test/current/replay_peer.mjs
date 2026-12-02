import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setImmediate } from "node:timers/promises";

const hash = bytes => createHash("sha256").update(bytes).digest("hex");
const limits = { input: 2 << 20, working: 144 << 20, output: 2 << 20 };
const allowance = 1n << 40n;
const owner = 37n;
const contract = "kosmos.certification/";
const invalidSettlement = { code: "WORLD_SETTLEMENT_INVALID" };
const mismatch = { code: "WORLD_CERTIFICATION_MISMATCH" };
const unverified = { code: "WORLD_CERTIFICATION_INCOMPLETE" };
const noPair = "0".repeat(192);

export function replayFiles(tool, kernel) {
  const scratch = mkdtempSync(join(tmpdir(), "kosmos-replay-"));
  const directory = process.env.KOSMOS_REPLAY_EVIDENCE ?? scratch;
  mkdirSync(directory, { recursive: true });
  const records = [];
  function file(name, bytes) {
    const path = join(directory, name);
    writeFileSync(path, bytes);
    return path;
  }

  function subject(name, fields) {
    const guest = name + ".bpi", kar = name + ".kar";
    const inputs = [file(guest, fields.guest), file(kar, fields.artifact)];
    const identity = { guest, guestSha256: hash(fields.guest), kar, karSha256: hash(fields.artifact) };
    function run(record, ...options) {
      return execFileSync(tool, ["replay", ...inputs, record, ...options]);
    }
    function refused(record, options, diagnostic) {
      const child = spawnSync(tool, ["replay", ...inputs, record, ...options]);
      assert.ifError(child.error);
      assert.notEqual(child.status, 0);
      assert.equal(child.stdout.length, 0);
      assert.match(child.stderr.toString(), diagnostic);
      return child.stderr.toString().trim();
    }
    function compare(label, event, wasm) {
      assert.equal(wasm.length, 130);
      assert.equal(event.guestSha256, identity.guestSha256);
      assert.equal(event.runtimeSha256, identity.karSha256);
      const record = name + "-" + label + ".record", verdict = record + ".verdict";
      const path = file(record, event.record);
      const native = run(path);
      assert.deepEqual(native, Buffer.from(wasm), record + " native/wasm verdict");
      file(verdict, wasm);
      records.push({ ...identity, record, sha256: hash(event.record), verdict, verdictSha256: hash(wasm) });
      return { path, native };
    }
    return { compare, run, refused, inputs };
  }
  return {
    subject, scratch, tool,
    mutate: (field, path) => execFileSync(tool, ["mutate", field, path], { maxBuffer: 8 << 20 }),
    finish() {
      if (process.env.KOSMOS_REPLAY_EVIDENCE) file("manifest.json", JSON.stringify({ kernel, records }, null, 2) + "\n");
      rmSync(scratch, { recursive: true, force: true });
    },
  };
}

function agreement(kosmos, event, bytes) {
  assert.equal(kosmos.recordContract(event.record), contract + "4");
  assert.equal(bytes.length, 130);
  const verdict = Buffer.from(bytes);
  assert.equal(verdict[0], 0);
  assert.equal(verdict.readBigUInt64LE(1), event.key.issuer);
  assert.equal(verdict.readBigUInt64LE(9), event.key.sequence);
  assert.ok(verdict.readBigUInt64LE(18) > 0n);
  assert.equal(verdict.subarray(34).toString("hex"), event.pair === null ? noPair : event.pair.artifact + event.pair.compiler + event.pair.code);
  return verdict.readBigUInt64LE(26);
}

function resume(peer, path, fuel, cursor, expected) {
  const suspended = peer.run(path, "--fuel", fuel, "--save", cursor);
  assert.equal(suspended.length, 130);
  assert.equal(suspended[0], 3);
  const digest = hash(readFileSync(cursor));
  peer.refused(path, ["--restore", cursor, "0".repeat(64)], /UnauthorizedCapsule/);
  const finish = () => {
    const resumed = peer.run(path, "--fuel", "1", "--restore", cursor, digest);
    assert.deepEqual(resumed, expected, "restored native verdict");
    return resumed;
  };
  return { suspended, finish };
}

async function held(host, session, executions, expected) {
  await setImmediate();
  assert.equal(executions(), expected, "a held request reached the leaf");
  await assert.rejects(host.handle({ op: "checkpoint", session }), { code: "WORLD_CAPTURE_PENDING" });
}

async function prepareHost(kosmos, kernel, fields, state, holdRequests = true) {
  let delivery = Promise.withResolvers();
  const host = await kosmos.RuntimeHost.create({
    kernel, limits, owner, approve: () => hash(fields.artifact), capture: ({ drive }) => drive.checkpoint === true,
    sink: event => delivery.resolve(event), holdRequests,
  });
  const prepared = await host.handle({ op: "prepare", ...fields });
  const session = state
    ? await host.handle({ op: "restore", prepared, state })
    : await host.handle({ op: "start", prepared });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: session })).executor, "compiled");
  function next(options, receive, target = session) {
    delivery = Promise.withResolvers();
    const result = host.handle({ op: "drive", session: target, allowance, checkpoint: true, ...options }).then(receive);
    return { result, event: delivery.promise };
  }
  return { host, prepared, session, next };
}

async function expectFenced(host, fields, live) {
  const later = await host.handle({ op: "prepare", ...fields });
  const info = await host.handle({ op: "runtimeInfo", handle: later });
  assert.deepEqual([info.executor, info.fenced], ["base", true]);
  for (const prepared of [live, later]) await host.handle({ op: "release", prepared });
}

function altered(files, peer, replay, prepared, label, event, path, mutation) {
  const record = files.mutate(mutation, path);
  return peer.compare(label + "-" + mutation, { ...event, record }, replay.replayBytes(prepared, record)).native;
}

async function exerciseRequests(kosmos, kernel, fields, files, peer, replay, prepared, packaged, leaf) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const names = ["example/resource-acquire", "example/resource-use", "example/resource-release"];
  let executions = 0, options = {}, prior, recovery, final, compiled = 0n;
  async function receive(bytes) {
    const outcome = kosmos.decodeOutcome(bytes);
    if (outcome.kind === "requested") {
      const operation = executions++;
      assert.equal((await kosmos.decodeRequest(outcome.request)).semanticIdentity, names[operation]);
      options = { control: "reply", value: await leaf(outcome.request) };
      if (operation === 0) recovery = { state: outcome.state, options };
    }
    return outcome;
  }
  for (let index = 0; index <= names.length; index++) {
    const driving = next(options, receive);
    const event = await driving.event;
    const wasm = replay.replayBytes(prepared, event.record);
    compiled += agreement(kosmos, event, wasm);
    const { path, native } = peer.compare(String(event.key.sequence), event, wasm);
    if (index === names.length) {
      const done = await driving.result;
      assert.equal(done.kind, "completed");
      assert.deepEqual(done.value, Uint8Array.of(42, 0, 0, 0, 0, 0, 0, 0));
      final = { event, path };
      break;
    }
    await held(host, session, () => executions, index);
    let release = native;
    if (index === 0) {
      await assert.rejects(host.handle({ op: "settle", key: event.key, verdict: native }), { code: "WORLD_REQUEST_INVALID" });
      for (const offset of [1, 9, 34, 66, 98]) {
        const wrong = Buffer.from(native);
        wrong[offset] ^= 1;
        assert.throws(() => host.settle(event.key, wrong), invalidSettlement);
      }
      assert.throws(() => host.settle({ ...event.key, sequence: 0n }, native), invalidSettlement);
      assert.throws(() => host.settle(event.key, native.subarray(1)));
      const wrongRuntime = execFileSync(files.tool, ["replay", peer.inputs[0], packaged, path]);
      assert.deepEqual([wrongRuntime[0], wrongRuntime[17]], [2, 4]);
      const incomplete = host.settle(event.key, wrongRuntime);
      await held(host, session, () => executions, index);
      assert.equal(incomplete, "held");
      const job = resume(peer, path, "0", join(files.scratch, "held.cursor"), native);
      assert.deepEqual(Buffer.from(replay.replayBytes(prepared, event.record, 0n)), job.suspended);
      assert.equal(host.settle(event.key, job.suspended), "held");
      await held(host, session, () => executions, index);
      release = job.finish();
    }
    if (prior) {
      assert.equal(host.settle(prior.key, prior.retry), "settled");
      await held(host, session, () => executions, index);
    }
    assert.equal(host.settle(event.key, release), "released");
    assert.equal((await driving.result).kind, "requested");
    const retry = peer.run(path);
    assert.deepEqual(retry, release);
    assert.equal(host.settle(event.key, retry), "settled");
    assert.equal(executions, index + 1, "redelivery repeated a leaf operation");
    prior = { key: event.key, retry };
  }
  assert.ok(compiled > 0n);
  assert.equal(executions, 3);
  await host.handle({ op: "close", session });
  const closed = altered(files, peer, replay, prepared, "closed", final.event, final.path, "end");
  assert.deepEqual([closed[0], closed[17]], [1, 7]);
  assert.equal(host.settle(final.event.key, closed), "orphaned");
  assert.equal(host.settle(final.event.key, closed), "settled");
  await expectFenced(host, fields, live);
  return recovery;
}

async function checkMutation(kosmos, kernel, fields, files, peer, replay, prepared, packaged, recovery, mutation) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields, recovery.state);
  let executions = 0;
  const driving = next(recovery.options, () => executions++);
  const event = await driving.event;
  const wasm = replay.replayBytes(prepared, event.record);
  agreement(kosmos, event, wasm);
  const { path } = peer.compare("before-" + mutation, event, wasm);
  const record = files.mutate(mutation, path);
  assert.equal(kosmos.recordContract(record), contract + "4");
  const altered = replay.replayBytes(prepared, record);
  const { native } = peer.compare(mutation, { ...event, record }, altered);
  assert.equal(native[0], 1);
  assert.equal(native[17], { end: 7, outcome: 2, reply: 2 }[mutation], mutation + " mismatch field");
  await held(host, session, () => executions, 0);
  const rejected = assert.rejects(driving.result, mismatch);
  assert.equal(host.settle(event.key, native), "discarded");
  await rejected;
  assert.equal(host.settle(event.key, native), "settled");
  assert.equal(executions, 0);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: session }), { code: "WORLD_HANDLE_INVALID" });
  const later = await host.handle({ op: "prepare", ...fields });
  const info = await host.handle({ op: "runtimeInfo", handle: later });
  assert.deepEqual([info.executor, info.fenced], ["base", true]);
  const restored = await host.handle({ op: "restore", prepared: later, state: recovery.state });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: restored })).executor, "base");
  const base = next(recovery.options, () => executions++, restored);
  const baseEvent = await base.event;
  assert.equal(baseEvent.pair, null);
  const baseWasm = replay.replayBytes(prepared, baseEvent.record);
  assert.equal(agreement(kosmos, baseEvent, baseWasm), 0n);
  const { path: basePath } = peer.compare("base-before-" + mutation, baseEvent, baseWasm);
  const baseRecord = files.mutate(mutation, basePath);
  const baseAltered = replay.replayBytes(prepared, baseRecord);
  const { native: baseNative } = peer.compare("base-" + mutation, { ...baseEvent, record: baseRecord }, baseAltered);
  assert.deepEqual([baseNative[0], baseNative[17]], [1, native[17]], mutation + " base mismatch field");
  assert.equal(baseNative.subarray(34).toString("hex"), noPair);
  await held(host, restored, () => executions, 0);
  const wrongRuntime = execFileSync(files.tool, ["replay", peer.inputs[0], packaged, basePath]);
  assert.deepEqual([wrongRuntime[0], wrongRuntime[17]], [2, 4]);
  assert.equal(host.settle(baseEvent.key, wrongRuntime), "held");
  await held(host, restored, () => executions, 0);
  const baseRejected = assert.rejects(base.result, mismatch);
  assert.equal(host.settle(baseEvent.key, baseNative), "discarded");
  await baseRejected;
  assert.equal(executions, 0);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: restored }), { code: "WORLD_HANDLE_INVALID" });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: later })).fenced, true);
  for (const prepared of [live, later]) await host.handle({ op: "release", prepared });
}

async function checkLost(kosmos, kernel, fields, files, peer, replay, prepared, recovery) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields, recovery.state);
  let executions = 0;
  const driving = next(recovery.options, () => executions++);
  const event = await driving.event;
  const wasm = replay.replayBytes(prepared, event.record);
  agreement(kosmos, event, wasm);
  const { path } = peer.compare("before-lost", event, wasm);
  const record = files.mutate("lost", path);
  const { native } = peer.compare("lost", { ...event, record }, replay.replayBytes(prepared, record));
  assert.deepEqual([native[0], native[17]], [2, 2]);
  await held(host, session, () => executions, 0);
  const rejected = assert.rejects(driving.result, unverified);
  assert.equal(host.settle(event.key, native), "discarded");
  await rejected;
  assert.equal(host.settle(event.key, native), "settled");
  assert.equal(executions, 0);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: session }), { code: "WORLD_HANDLE_INVALID" });
  const later = await host.handle({ op: "prepare", ...fields });
  const info = await host.handle({ op: "runtimeInfo", handle: later });
  assert.deepEqual([info.executor, info.fenced], ["compiled", false]);
  await host.handle({ op: "release", prepared: later });
  const end = altered(files, peer, replay, prepared, "lost", event, path, "end");
  assert.deepEqual([end[0], end[17]], [1, 7]);
  assert.equal(host.settle(event.key, end), "orphaned");
  assert.equal(host.settle(event.key, end), "settled");
  assert.equal(host.settle(event.key, native), "settled");
  await expectFenced(host, fields, live);
}

async function checkEarlierTurns(kosmos, kernel, fields, files, peer, replay, prepared, failing) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const label = "earlier-" + (failing ?? "open");
  const first = next({ quantum: 1 }, bytes => kosmos.decodeOutcome(bytes).kind);
  const earlier = await first.event;
  assert.equal(await first.result, "progressed");
  const { path } = peer.compare(label, earlier, replay.replayBytes(prepared, earlier.record));
  const lost = altered(files, peer, replay, prepared, label, earlier, path, "lost");
  const end = altered(files, peer, replay, prepared, label, earlier, path, "end");
  assert.deepEqual([lost[0], lost[17], end[0], end[17]], [2, 2, 1, 7]);
  const other = failing === null ? null : await host.handle({ op: "start", prepared: live });
  let second = null;
  if (other !== null) {
    const turn = next({ quantum: 1 }, bytes => kosmos.decodeOutcome(bytes).kind, other);
    const event = await turn.event;
    assert.equal(await turn.result, "progressed");
    const { path } = peer.compare(label + "-other", event, replay.replayBytes(prepared, event.record));
    second = { key: event.key, end: altered(files, peer, replay, prepared, label + "-other", event, path, "end") };
  }
  let executions = 0;
  const driving = next({}, () => executions++);
  const event = await driving.event;
  const { native } = peer.compare(label + "-held", event, replay.replayBytes(prepared, event.record));
  assert.equal(native[0], 0);
  await held(host, session, () => executions, 0);
  const rejected = assert.rejects(driving.result, mismatch);
  let settled = "pending";
  driving.result.then(() => { settled = "resolved"; }, () => { settled = "rejected"; });
  if (failing === null) {
    assert.equal(host.settle(earlier.key, lost), "held");
    await held(host, session, () => executions, 0);
    assert.equal(host.settle(earlier.key, end), "discarded");
  } else {
    const original = kosmos.Kernel.prototype[failing];
    kosmos.Kernel.prototype[failing] = () => { throw new Error(failing + " unavailable"); };
    try {
      assert.throws(() => host.settle(earlier.key, end), { message: failing + " unavailable" });
      assert.throws(() => host.settle(second.key, second.end), { message: failing + " unavailable" });
    } finally {
      kosmos.Kernel.prototype[failing] = original;
    }
    await setImmediate();
    assert.equal(executions, 0, "a failed " + failing + " released the held request");
    assert.equal(settled, "pending");
    assert.equal(host.settle(earlier.key, end), "discarded");
    await setImmediate();
    assert.equal(settled, "rejected", "a retried " + failing + " left its recorded failures unfinished");
    assert.equal(host.settle(event.key, native), "settled");
    await rejected;
    await assert.rejects(host.handle({ op: "runtimeInfo", handle: other }), { code: "WORLD_HANDLE_INVALID" });
    assert.equal(host.settle(second.key, second.end), "discarded");
    assert.equal(host.settle(second.key, second.end), "settled");
  }
  await rejected;
  assert.equal(host.settle(earlier.key, end), "settled");
  assert.equal(host.settle(earlier.key, lost), "settled");
  assert.equal(host.settle(event.key, native), "settled");
  assert.equal(executions, 0);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: session }), { code: "WORLD_HANDLE_INVALID" });
  await expectFenced(host, fields, live);
}

async function checkDiscarded(kosmos, kernel, fields, files, peer, replay, prepared) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const turn = next({ quantum: 1 }, bytes => kosmos.decodeOutcome(bytes));
  const event = await turn.event;
  const outcome = await turn.result;
  assert.equal(outcome.kind, "progressed");
  const { path } = peer.compare("discarded", event, replay.replayBytes(prepared, event.record));
  const end = altered(files, peer, replay, prepared, "discarded", event, path, "end");
  await host.handle({ op: "discard", session });
  assert.equal(host.settle(event.key, end), "orphaned");
  assert.equal(host.settle(event.key, end), "settled");
  await assert.rejects(host.handle({ op: "restore", prepared: live, state: outcome.state }), mismatch);
  await expectFenced(host, fields, live);
}

async function progressedVerdicts(kosmos, next, files, peer, replay, prepared, label) {
  const first = next({ quantum: 1 }, bytes => kosmos.decodeOutcome(bytes).kind);
  const event = await first.event;
  assert.equal(await first.result, "progressed");
  const { path, native } = peer.compare(label, event, replay.replayBytes(prepared, event.record));
  const end = altered(files, peer, replay, prepared, label, event, path, "end");
  assert.deepEqual([native[0], end[0], end[17]], [0, 1, 7]);
  return { key: event.key, native, end };
}

async function checkAgreedAfterDiscard(kosmos, kernel, fields, files, peer, replay, prepared) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields, undefined, false);
  const first = await progressedVerdicts(kosmos, next, files, peer, replay, prepared, "agreed-discard");
  assert.equal(host.settle(first.key, first.native), "settled");
  const second = next({ quantum: 1 });
  const later = await second.event;
  await second.result;
  const state = await host.handle({ op: "checkpoint", session });
  const restored = await host.handle({ op: "restore", prepared: live, state });
  await host.handle({ op: "discard", session });
  assert.equal(host.settle(first.key, first.end), "orphaned");
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: restored }), { code: "WORLD_HANDLE_INVALID" });
  const working = host.usage().workingLive;
  await assert.rejects(host.handle({ op: "restore", prepared: live, state }), mismatch);
  assert.equal(host.usage().workingLive, working, "a refused restore retained a resident");
  const agreed = replay.replayBytes(prepared, later.record);
  assert.equal(agreed[0], 0);
  assert.equal(host.settle(later.key, agreed), "settled");
  await expectFenced(host, fields, live);
}

async function checkTransferred(kosmos, kernel, fields, files, peer, replay, prepared) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const before = await host.handle({ op: "checkpoint", session });
  const turn = next({ quantum: 1 }, bytes => kosmos.decodeOutcome(bytes).kind);
  const event = await turn.event;
  assert.equal(await turn.result, "progressed");
  const { path } = peer.compare("transferred", event, replay.replayBytes(prepared, event.record));
  const end = altered(files, peer, replay, prepared, "transferred", event, path, "end");
  const after = await host.handle({ op: "checkpoint", session, transfer: true });
  const restored = await host.handle({ op: "restore", prepared: live, state: after });
  let executions = 0;
  const driving = next({}, () => executions++, restored);
  const continued = await driving.event;
  const { native } = peer.compare("transferred-held", continued, replay.replayBytes(prepared, continued.record));
  assert.equal(native[0], 0);
  await held(host, restored, () => executions, 0);
  const rejected = assert.rejects(driving.result, mismatch);
  assert.equal(host.settle(event.key, end), "orphaned");
  assert.equal(host.settle(continued.key, native), "settled");
  await rejected;
  assert.equal(host.settle(event.key, end), "settled");
  assert.equal(executions, 0);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: restored }), { code: "WORLD_HANDLE_INVALID" });
  await assert.rejects(host.handle({ op: "restore", prepared: live, state: after }), mismatch);
  const retained = await host.handle({ op: "restore", prepared: live, state: before });
  assert.equal((await host.handle({ op: "runtimeInfo", handle: retained })).executor, "base");
  await host.handle({ op: "discard", session: retained });
  await expectFenced(host, fields, live);
}

async function checkContradicted(kosmos, kernel, fields, files, peer, replay, prepared) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const first = await progressedVerdicts(kosmos, next, files, peer, replay, prepared, "contradicted");
  const after = await host.handle({ op: "checkpoint", session });
  const child = await host.handle({ op: "restore", prepared: live, state: after });
  assert.equal(host.settle(first.key, first.native), "settled");
  await host.handle({ op: "drive", session: child, quantum: 1, allowance });
  const advanced = await host.handle({ op: "checkpoint", session: child });
  assert.notDeepEqual(advanced, after);
  const grandchild = await host.handle({ op: "restore", prepared: live, state: advanced });
  let executions = 0;
  const driving = next({}, () => executions++);
  const later = await driving.event;
  const agreed = peer.compare("contradicted-held", later, replay.replayBytes(prepared, later.record)).native;
  assert.equal(agreed[0], 0);
  await held(host, session, () => executions, 0);
  const rejected = assert.rejects(driving.result, mismatch);
  assert.equal(host.settle(first.key, first.end), "discarded");
  assert.equal(host.settle(later.key, agreed), "settled");
  await rejected;
  assert.equal(host.settle(first.key, first.end), "settled");
  assert.equal(executions, 0);
  for (const handle of [session, child, grandchild]) {
    await assert.rejects(host.handle({ op: "runtimeInfo", handle }), { code: "WORLD_HANDLE_INVALID" });
  }
  for (const state of [after, advanced]) await assert.rejects(host.handle({ op: "restore", prepared: live, state }), mismatch);
  await expectFenced(host, fields, live);
}

async function checkFailureBeforeDelivery(kosmos, kernel, fields, files, peer, replay, prepared) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const first = await progressedVerdicts(kosmos, next, files, peer, replay, prepared, "before-delivery");
  assert.equal(host.settle(first.key, first.native), "settled");
  let executions = 0;
  const driving = next({}, () => executions++);
  const event = await driving.event;
  const { native } = peer.compare("before-delivery-held", event, replay.replayBytes(prepared, event.record));
  assert.equal(native[0], 0);
  await held(host, session, () => executions, 0);
  const rejected = assert.rejects(driving.result, mismatch);
  assert.equal(host.settle(event.key, native), "released");
  assert.equal(host.settle(first.key, first.end), "discarded");
  await rejected;
  assert.equal(executions, 0);
  await assert.rejects(host.handle({ op: "runtimeInfo", handle: session }), { code: "WORLD_HANDLE_INVALID" });
  assert.equal(host.settle(event.key, native), "settled");
  assert.equal(host.settle(first.key, first.end), "settled");
  await expectFenced(host, fields, live);
}

async function checkDescent(kosmos, kernel, fields, files, peer, replay, prepared) {
  const { host, session, prepared: live, next } = await prepareHost(kosmos, kernel, fields);
  const turn = next({ quantum: 1 }, bytes => kosmos.decodeOutcome(bytes).kind);
  const event = await turn.event;
  assert.equal(await turn.result, "progressed");
  const { path } = peer.compare("descent", event, replay.replayBytes(prepared, event.record));
  const end = altered(files, peer, replay, prepared, "descent", event, path, "end");
  const first = await host.handle({ op: "checkpoint", session });
  const middle = await host.handle({ op: "restore", prepared: live, state: first });
  await host.handle({ op: "drive", session: middle, allowance, quantum: 1 });
  const second = await host.handle({ op: "checkpoint", session: middle, transfer: true });
  const last = await host.handle({ op: "restore", prepared: live, state: second });
  assert.equal(host.settle(event.key, end), "discarded");
  for (const handle of [session, last]) {
    await assert.rejects(host.handle({ op: "runtimeInfo", handle }), { code: "WORLD_HANDLE_INVALID" });
  }
  assert.notDeepEqual(first, second);
  for (const state of [first, second]) await assert.rejects(host.handle({ op: "restore", prepared: live, state }), mismatch);
  await expectFenced(host, fields, live);
}

async function checkSlices(kosmos, fields, files, peer, replay, prepared) {
  replay.attachOwner(owner);
  const approved = hash(fields.artifact);
  const producing = replay.prepareRuntime({ ...fields, expectedSha256: approved, approvedRoots: [approved] });
  const session = replay.start(producing);
  const key = { issuer: owner, sequence: 55n };
  const info = replay.runtimeInfo(session);
  assert.equal(info.executor, "compiled");
  replay.arm(session, key);
  replay.setLimits({ ...limits, output: 0 });
  assert.throws(() => replay.drive(session, { allowance, checkpoint: true }),
    error => error.code === "WORLD_CAPACITY" && error.details.arena === "output");
  replay.setLimits(limits);
  assert.equal(kosmos.decodeOutcome(replay.drive(session, { allowance, checkpoint: true })).kind, "requested");
  const record = replay.evidence(session, key);
  const wasm = replay.replayBytes(prepared, record);
  const event = { key, pair: info.pair, record, guestSha256: hash(fields.guest), runtimeSha256: hash(fields.artifact) };
  agreement(kosmos, event, wasm);
  const { path, native } = peer.compare("two-step", event, wasm);
  assert.equal(native.readBigUInt64LE(18), 2n);
  const job = resume(peer, path, "1", join(files.scratch, "prefix.cursor"), native);
  assert.deepEqual(job.suspended, Buffer.from(replay.replayBytes(prepared, record, 0n)));
  job.finish();
  assert.deepEqual(Buffer.from(replay.replayBytes(prepared, record)), native);
  const legacy = files.mutate("v2", path);
  assert.equal(kosmos.recordContract(legacy), contract + "2");
  const legacyPath = join(files.scratch, "v2.record");
  writeFileSync(legacyPath, legacy);
  const diagnostic = peer.refused(legacyPath, [], /InvalidInput/);
  assert.throws(() => replay.replayBytes(prepared, legacy), error =>
    error.code === "WORLD_KERNEL_REJECTED" && error.details.diagnostic === "InvalidInput");
  console.log(JSON.stringify({ v2Native: diagnostic, v2Wasm: ["WORLD_KERNEL_REJECTED", "InvalidInput", replay.refusal()] }));
  replay.discard(session);
  replay.releasePrepared(producing);
}

export async function checkResourceReplay(kosmos, kernel, fields, files, runtime, leaf) {
  const peer = files.subject("resource", fields);
  const replay = await kosmos.Kernel.create({ bytes: kernel.bytes, expectedSha256: kernel.sha256 });
  replay.setLimits(limits);
  const approved = hash(fields.artifact);
  const prepared = replay.prepareRuntime({ ...fields, expectedSha256: approved, approvedRoots: [approved] });
  const packaged = join(files.scratch, "packaged.kar");
  writeFileSync(packaged, runtime);
  const recovery = await exerciseRequests(kosmos, kernel, fields, files, peer, replay, prepared, packaged, leaf);
  await checkLost(kosmos, kernel, fields, files, peer, replay, prepared, recovery);
  for (const failing of [null, "fence", "discard"])
    await checkEarlierTurns(kosmos, kernel, fields, files, peer, replay, prepared, failing);
  await checkDiscarded(kosmos, kernel, fields, files, peer, replay, prepared);
  await checkAgreedAfterDiscard(kosmos, kernel, fields, files, peer, replay, prepared);
  await checkTransferred(kosmos, kernel, fields, files, peer, replay, prepared);
  await checkContradicted(kosmos, kernel, fields, files, peer, replay, prepared);
  await checkFailureBeforeDelivery(kosmos, kernel, fields, files, peer, replay, prepared);
  await checkDescent(kosmos, kernel, fields, files, peer, replay, prepared);
  for (const field of ["end", "outcome", "reply"])
    await checkMutation(kosmos, kernel, fields, files, peer, replay, prepared, packaged, recovery, field);
  await checkSlices(kosmos, fields, files, peer, replay, prepared);
  replay.releasePrepared(prepared);
}
