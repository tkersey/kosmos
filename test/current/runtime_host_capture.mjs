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
  await assert.rejects(host.retryCapture(session, { ...limits, output: 2 << 20 }), /sink offline/);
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
}
