import assert from "node:assert/strict";
import { createHash } from "node:crypto";

export async function checkCapture(kosmos, kernel, fields) {
  const runtimeSha256 = createHash("sha256").update(fields.artifact).digest("hex");
  const guestSha256 = createHash("sha256").update(fields.guest).digest("hex");
  const limits = { input: 2 << 20, working: 128 << 20, output: 160 };
  const approval = Promise.withResolvers();
  const lookup = Promise.withResolvers();
  const deliveries = [];
  const host = await kosmos.RuntimeHost.create({
    kernel, owner: 23n, limits,
    approve: identity => { lookup.resolve(identity); return approval.promise; },
    capture: ({ drive }) => drive.quantum === 7,
    sink: delivery => {
      deliveries.push({ ...delivery, record: delivery.record.slice() });
      structuredClone(delivery.record, { transfer: [delivery.record.buffer] });
      if (deliveries.length === 1) throw new Error("sink offline");
    },
  });
  const guest = new Uint8Array(fields.guest), artifact = new Uint8Array(fields.artifact);
  const preparing = host.handle({ op: "prepare", guest, artifact });
  assert.deepEqual(await lookup.promise, { runtimeSha256, guestSha256 });
  guest.fill(0);
  artifact.fill(0);
  approval.resolve(runtimeSha256);
  const prepared = await preparing;
  const initialArgs = Uint8Array.of(30, 0, 0, 0, 0, 0, 0, 0);
  const session = await host.handle({ op: "start", prepared, initialArgs });
  const invalid = { op: "drive", session, quantum: 7 };
  Object.defineProperty(invalid, "issuer", { get() { assert.fail("request accessor ran"); } });
  await assert.rejects(host.handle(invalid), { code: "WORLD_REQUEST_INVALID" });
  const before = await host.handle({ op: "checkpoint", session });
  await assert.rejects(host.handle({ op: "drive", session, quantum: 7 }),
    error => error.code === "WORLD_CAPACITY" && error.details.arena === "output");
  assert.equal(deliveries.length, 0);
  await assert.rejects(host.handle({ op: "drive", session, quantum: 7 }), { code: "WORLD_CAPTURE_PENDING" });
  await assert.rejects(host.retryCapture(session, { ...limits, output: 2 << 20 }), { code: "WORLD_CAPTURE_UNDELIVERED" });
  await assert.rejects(host.handle({ op: "discard", session }), { code: "WORLD_CAPTURE_PENDING" });
  const output = await host.retryCapture(session);
  assert.equal(kosmos.decodeOutcome(output).kind, "progressed");
  assert.deepEqual(deliveries[0], deliveries[1]);
  assert.deepEqual(deliveries[0].key, { issuer: 23n, sequence: 1n });
  assert.ok(deliveries[0].record.byteLength > limits.output);
  assert.notDeepEqual(await host.handle({ op: "checkpoint", session }), before);
  assert.equal(kosmos.decodeOutcome(await host.handle({ op: "drive", session, quantum: 3 })).kind, "progressed");
  assert.equal(deliveries.length, 2);
  await host.handle({ op: "discard", session });
  await host.handle({ op: "release", prepared });
  await checkPolicyBoundary(kosmos, kernel, fields, runtimeSha256);
  return deliveries[1];
}

async function checkPolicyBoundary(kosmos, kernel, fields, runtimeSha256) {
  const limits = { input: 2 << 20, working: 128 << 20, output: 2 << 20 };
  const initialArgs = Uint8Array.of(30, 0, 0, 0, 0, 0, 0, 0);
  const secret = { token: "sink-credential" };
  const deciding = [];
  const keys = [];
  const host = await kosmos.RuntimeHost.create({
    kernel, owner: 31n, limits, approve: () => runtimeSha256,
    capture: ({ drive }) => {
      const decision = Promise.withResolvers();
      deciding.push({ drive, decision });
      return decision.promise;
    },
    sink: ({ key }) => {
      keys.push(key);
      if (keys.length === 3) throw Object.assign(new Error("store refused"), secret);
    },
  });
  const prepared = await host.handle({ op: "prepare", ...fields });
  const sessions = [
    await host.handle({ op: "start", prepared, initialArgs }),
    await host.handle({ op: "start", prepared, initialArgs }),
  ];
  const payload = new Uint8Array();
  const driven = [];
  const kernelDrive = kosmos.Kernel.prototype.drive;
  const driving = host.handle({ op: "drive", session: sessions[0], quantum: 7, value: payload });
  while (deciding.length === 0) await Promise.resolve();
  const [{ drive, decision }] = deciding;
  assert.ok(Object.isFrozen(drive));
  for (const op of ["discard", "close", "checkpoint", "drive"]) {
    await assert.rejects(host.handle({ op, session: sessions[0] }), { code: "WORLD_CAPTURE_PENDING" });
  }
  kosmos.Kernel.prototype.drive = function (token, request) {
    driven.push(request.value);
    return kernelDrive.call(this, token, request);
  };
  try {
    decision.resolve(true);
    assert.equal(kosmos.decodeOutcome(await driving).kind, "progressed");
  } finally {
    kosmos.Kernel.prototype.drive = kernelDrive;
  }
  assert.equal(driven.length, 1);
  assert.equal(new Set([payload, drive.value, driven[0]]).size, 3);
  const second = host.handle({ op: "drive", session: sessions[1], quantum: 7 });
  while (deciding.length === 1) await Promise.resolve();
  deciding[1].decision.resolve(true);
  await second;
  const secondSession = (1n << 32n) + 1n;
  assert.deepEqual(keys.map(key => key.sequence), [1n, secondSession]);
  const third = host.handle({ op: "drive", session: sessions[1], quantum: 7 });
  while (deciding.length === 2) await Promise.resolve();
  deciding[2].decision.resolve(true);
  await assert.rejects(third, error => {
    assert.equal(error.code, "WORLD_CAPTURE_UNDELIVERED");
    assert.ok(!JSON.stringify({ ...error, message: error.message }).includes(secret.token));
    return true;
  });
  await host.retryCapture(sessions[1]);
  assert.deepEqual(keys.map(key => key.sequence), [1n, secondSession, secondSession + 1n, secondSession + 1n]);
  for (const session of sessions) await host.handle({ op: "discard", session });
  await host.handle({ op: "release", prepared });
}
