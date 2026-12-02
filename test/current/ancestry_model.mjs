import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { setImmediate } from "node:timers/promises";

const hostUrl = new URL("../../src/embedding/runtime-host.mjs", import.meta.url).href;
const kernelUrl = new URL("./ancestry_kernel.mjs", import.meta.url).href;
registerHooks({
  resolve(specifier, context, next) {
    if (specifier === "./kernel.mjs" && context.parentURL === hostUrl) return { url: kernelUrl, shortCircuit: true };
    return next(specifier, context);
  },
});
const { RuntimeHost } = await import(hostUrl);
const { control } = await import(kernelUrl);
const { decodeOutcome } = await import(new URL("../../src/embedding/codec.mjs", import.meta.url).href);

const issuer = 7n;
const pair = Buffer.from("aa".repeat(32) + "bb".repeat(32) + "cc".repeat(32), "hex");
const hexOf = bytes => Buffer.from(bytes).toString("hex");
const kinds = { agreement: 0, mismatch: 1, incomplete: 2, suspended: 3 };

function verdict(kind, sequence) {
  const bytes = Buffer.alloc(130);
  bytes[0] = kinds[kind === "origin" ? "incomplete" : kind];
  bytes.writeBigUInt64LE(issuer, 1);
  bytes.writeBigUInt64LE(sequence, 9);
  bytes[17] = kind === "origin" ? 4 : kind === "incomplete" ? 2 : 0;
  if (kind !== "incomplete" && kind !== "origin") pair.copy(bytes, 34);
  return bytes;
}

async function flush() {
  for (let i = 0; i < 4; i++) await setImmediate();
}

function reset(random) {
  Object.assign(control, { random, fenceThrows: false, discardThrows: false, fences: 0, repeat: 0.2, requestRate: 0.4 });
}

async function host(capture = ({ drive }) => drive.checkpoint === true) {
  const events = [];
  const created = await RuntimeHost.create({
    kernel: { bytes: new Uint8Array(), sha256: "" }, approve: ({ runtimeSha256 }) => runtimeSha256, owner: issuer,
    capture, sink: event => { events.push(event); }, holdRequests: true,
  });
  const prepared = await created.handle({ op: "prepare", guest: Uint8Array.of(1), artifact: Uint8Array.of(2) });
  return { host: created, events, prepared };
}

async function drive(env, session, request) {
  control.requestRate = request ? 1 : 0;
  control.repeat = 0;
  const result = { state: "pending", value: null, error: null };
  env.host.handle({ op: "drive", session, checkpoint: true })
    .then(value => Object.assign(result, { state: "resolved", value }), error => Object.assign(result, { state: "rejected", error }));
  await flush();
  result.key = env.events.at(-1).key;
  return result;
}

async function refused(env, state) {
  try {
    await env.host.handle({ op: "restore", prepared: env.prepared, state });
  } catch (error) {
    return error.code;
  }
  return null;
}

async function alive(env, session) {
  try {
    await env.host.handle({ op: "runtimeInfo", handle: session });
    return true;
  } catch (error) {
    assert.equal(error.code, "WORLD_HANDLE_INVALID");
    return false;
  }
}

async function mismatchAfterIncomplete() {
  reset(Math.random);
  const env = await host();
  const session = await env.host.handle({ op: "start", prepared: env.prepared });
  const held = await drive(env, session, true);
  assert.equal(env.host.settle(held.key, verdict("incomplete", held.key.sequence)), "discarded");
  const fences = control.fences;
  assert.equal(env.host.settle(held.key, verdict("mismatch", held.key.sequence)), "orphaned");
  assert.equal(control.fences, fences + 1);
  assert.equal(env.host.settle(held.key, verdict("mismatch", held.key.sequence)), "settled");
  assert.equal(env.host.settle(held.key, verdict("incomplete", held.key.sequence)), "settled");
  assert.equal(control.fences, fences + 1);
  await flush();
  assert.equal(held.state, "rejected");
  assert.equal(held.error.code, "WORLD_CERTIFICATION_INCOMPLETE");
}

async function mismatchAfterAgreement() {
  reset(Math.random);
  const env = await host();
  const session = await env.host.handle({ op: "start", prepared: env.prepared });
  const first = await drive(env, session, false);
  assert.equal(first.state, "resolved");
  const after = await env.host.handle({ op: "checkpoint", session });
  assert.equal(env.host.settle(first.key, verdict("agreement", first.key.sequence)), "settled");
  const held = await drive(env, session, true);
  assert.equal(held.state, "pending");
  const fences = control.fences;
  assert.equal(env.host.settle(first.key, verdict("mismatch", first.key.sequence)), "discarded");
  assert.equal(control.fences, fences + 1);
  assert.equal(env.host.settle(held.key, verdict("agreement", held.key.sequence)), "settled");
  await flush();
  assert.equal(held.state, "rejected");
  assert.equal(held.error.code, "WORLD_CERTIFICATION_MISMATCH");
  assert.equal(await alive(env, session), false);
  assert.equal(await refused(env, after), "WORLD_CERTIFICATION_MISMATCH");
  assert.equal(env.host.settle(first.key, verdict("mismatch", first.key.sequence)), "settled");
}

async function retryCompletesFailures() {
  reset(Math.random);
  const env = await host();
  const session = await env.host.handle({ op: "start", prepared: env.prepared });
  const first = await drive(env, session, false);
  const held = await drive(env, session, true);
  control.fenceThrows = true;
  assert.throws(() => env.host.settle(first.key, verdict("mismatch", first.key.sequence)), { message: "fence unavailable" });
  control.fenceThrows = false;
  await flush();
  assert.equal(held.state, "pending");
  assert.equal(env.host.settle(first.key, verdict("mismatch", first.key.sequence)), "discarded");
  await flush();
  assert.equal(held.state, "rejected");
  assert.equal(held.error.code, "WORLD_CERTIFICATION_MISMATCH");
  assert.equal(control.fences, 1);
  assert.equal(env.host.settle(first.key, verdict("mismatch", first.key.sequence)), "settled");
}

async function descentAcrossRestores() {
  reset(Math.random);
  const env = await host();
  const origin = await env.host.handle({ op: "start", prepared: env.prepared });
  const turn = await drive(env, origin, false);
  const first = await env.host.handle({ op: "checkpoint", session: origin });
  const middle = await env.host.handle({ op: "restore", prepared: env.prepared, state: first });
  control.requestRate = 0;
  await env.host.handle({ op: "drive", session: middle });
  assert.equal(env.events.length, 1);
  const second = await env.host.handle({ op: "checkpoint", session: middle, transfer: true });
  const last = await env.host.handle({ op: "restore", prepared: env.prepared, state: second });
  assert.equal(env.host.settle(turn.key, verdict("mismatch", turn.key.sequence)), "discarded");
  assert.deepEqual([await alive(env, origin), await alive(env, last)], [false, false]);
  assert.equal(await refused(env, first), "WORLD_CERTIFICATION_MISMATCH");
  assert.equal(await refused(env, second), "WORLD_CERTIFICATION_MISMATCH");
  assert.notDeepEqual(first, second);
}

async function explore(seed, steps) {
  let x = seed * 2654435761 % 4294967296 || 1;
  const rng = () => {
    x ^= x << 13; x >>>= 0; x ^= x >>> 17; x ^= x << 5; x >>>= 0;
    return x / 4294967296;
  };
  const pick = list => list[Math.floor(rng() * list.length)];
  reset(rng);
  const env = await host(() => rng() < 0.8);
  const sessions = new Map();
  const states = new Map();
  const turns = new Map();
  const failed = new Set();
  let fences = 0;
  let fencing = false;
  const log = [];
  const attached = s => s.live || s.limbo;
  const idle = () => [...sessions.entries()].filter(([, s]) => s.live && s.drive === null);
  const window = turn => turn.status === "open" || (turn.status === "agreed" && turn.session.live);
  function emit(bytes, ancestry) {
    const key = hexOf(bytes);
    const known = states.get(key) ?? new Set();
    for (const sequence of ancestry) known.add(sequence);
    states.set(key, known);
  }
  function doom(sequence) {
    failed.add(sequence);
    for (const [, s] of sessions) {
      if (s.live && s.ancestry.has(sequence)) Object.assign(s, { live: false, doomed: true, limbo: true });
    }
  }
  function finished() {
    if (fencing) fences += 1;
    fencing = false;
  }
  async function check(label) {
    await flush();
    finished();
    for (const [id, s] of sessions) {
      s.limbo = false;
      assert.equal(await alive(env, id), s.live, `${label}: liveness of ${id.slice(0, 6)} doomed=${s.doomed} log ${log.slice(-14)}`);
      if (s.drive === null) continue;
      if (s.doomed) {
        assert.equal(s.drive.state, "rejected", `${label}: a failed session's held request must reject`);
        assert.match(s.drive.error.code, /WORLD_CERTIFICATION_/, label);
        s.drive = null;
      } else if (s.drive.released) {
        assert.equal(s.drive.state, "resolved", `${label}: a released request must resolve`);
        const outcome = decodeOutcome(s.drive.value);
        if (outcome.state) emit(outcome.state, s.ancestry);
        s.drive = null;
      } else {
        assert.equal(s.drive.state, "pending", `${label}: a held request resolved without agreement`);
      }
    }
    assert.equal(control.fences, fences, `${label}: fences log ${log.slice(-14)}`);
  }
  function expect(turn, kind, heldNow) {
    if (turn.owed.has(kind)) return [turn.owed.get(kind)];
    const s = turn.session;
    if (turn.status === "failed") {
      if (kind === "mismatch" && !turn.reported.has("mismatch")) return [attached(s) ? "discarded" : "orphaned"];
      return ["settled"];
    }
    if (turn.status === "agreed") return kind === "mismatch" ? [s.live ? "discarded" : "orphaned"] : ["settled"];
    if (kind === "agreement") return [heldNow && s.live ? "released" : "settled"];
    if (kind === "mismatch" || (kind === "incomplete" && heldNow)) return [attached(s) ? "discarded" : "orphaned"];
    return s.live ? ["held"] : ["held", "settled"];
  }
  function apply(sequence, turn, kind, heldNow) {
    const failing = kind === "mismatch" || (kind === "incomplete" && heldNow && turn.status === "open");
    if (kind === "mismatch" && !turn.reported.has("mismatch")) fencing = true;
    if (failing && window(turn)) doom(sequence);
    if (failing) {
      turn.status = "failed";
      turn.reported.add(kind);
    } else if (kind === "agreement" && turn.status === "open") {
      turn.status = "agreed";
      if (heldNow && turn.session.live) turn.session.drive.released = true;
    }
  }
  for (let step = 0; step < steps; step++) {
    const roll = rng();
    const label = `seed ${seed} step ${step}`;
    if (roll < 0.08 || idle().length === 0 && ![...sessions.values()].some(s => s.drive)) {
      const id = await env.host.handle({ op: "start", prepared: env.prepared });
      sessions.set(id, { ancestry: new Set(), live: true, drive: null, doomed: false, limbo: false });
      log.push("start");
    } else if (roll < 0.40 && idle().length) {
      const [id, s] = pick(idle());
      const before = env.events.length;
      const result = { state: "pending", released: false, value: null, error: null };
      s.drive = result;
      env.host.handle({ op: "drive", session: id, checkpoint: true })
        .then(value => Object.assign(result, { state: "resolved", value }), error => Object.assign(result, { state: "rejected", error }));
      await flush();
      if (env.events.length > before) {
        const sequence = env.events.at(-1).key.sequence;
        assert.ok(!turns.has(sequence), `${label}: repeated key`);
        s.ancestry.add(sequence);
        turns.set(sequence, { session: s, status: "open", held: result.state === "pending", owed: new Map(), reported: new Set() });
      }
      if (result.state === "resolved") {
        const outcome = decodeOutcome(result.value);
        if (outcome.state) emit(outcome.state, s.ancestry);
        s.drive = null;
      } else {
        assert.equal(result.state, "pending", label);
      }
      log.push("drive");
    } else if (roll < 0.50 && idle().length) {
      const [id, s] = pick(idle());
      const transfer = rng() < 0.4;
      emit(await env.host.handle({ op: "checkpoint", session: id, transfer }), s.ancestry);
      if (transfer) s.live = false;
      log.push(transfer ? "transfer" : "checkpoint");
    } else if (roll < 0.60 && states.size) {
      const key = pick([...states.keys()]);
      const ancestry = states.get(key);
      const refusal = [...ancestry].some(sequence => failed.has(sequence));
      try {
        const id = await env.host.handle({ op: "restore", prepared: env.prepared, state: Buffer.from(key, "hex") });
        assert.ok(!refusal, `${label}: a failed checkpoint restored`);
        sessions.set(id, { ancestry: new Set(ancestry), live: true, drive: null, doomed: false, limbo: false });
      } catch (error) {
        assert.ok(refusal, `${label}: restore refused: ${error.message}`);
        assert.match(error.code, /WORLD_CERTIFICATION_/, label);
      }
      log.push("restore");
    } else if (roll < 0.66 && idle().length) {
      const [id, s] = pick(idle());
      await env.host.handle({ op: pick(["close", "discard"]), session: id });
      s.live = false;
      log.push("end");
    } else if (turns.size) {
      const sequence = pick([...turns.keys()]);
      const turn = turns.get(sequence);
      const s = turn.session;
      const heldNow = turn.held && turn.status === "open" && attached(s) && s.drive !== null && !s.drive.released;
      const kind = pick(["agreement", "agreement", "mismatch", "incomplete", "incomplete", "origin", "suspended"]);
      const expected = expect(turn, kind, heldNow);
      const effect = kind === "mismatch" ? !turn.reported.has("mismatch")
        : kind === "incomplete" && heldNow && turn.status === "open";
      const throwing = effect && rng() < 0.3 ? pick(["fenceThrows", "discardThrows"]) : null;
      let outcome = null;
      if (throwing) control[throwing] = true;
      try {
        outcome = env.host.settle({ issuer, sequence }, verdict(kind, sequence));
      } catch (error) {
        assert.ok(throwing, `${label}: settle threw ${error.message}`);
        assert.match(error.message, /unavailable/, label);
      } finally {
        control[throwing] = false;
      }
      if (outcome === null) {
        const owed = expected[0];
        apply(sequence, turn, kind, heldNow);
        turn.owed.set(kind, owed);
        if (throwing === "discardThrows") finished();
        log.push(`settle-${kind}-throws`);
        await flush();
        for (const [, other] of sessions) {
          if (other.drive && !other.doomed && !other.drive.released) {
            assert.equal(other.drive.state, "pending", `${label}: a request released while a failure is unfinished`);
          }
        }
        continue;
      }
      assert.ok(expected.includes(outcome),
        `${label}: ${kind} on ${turn.status}${heldNow ? " held" : ""} live=${s.live} got ${outcome} expected ${expected} log ${log.slice(-12)}`);
      if (turn.owed.has(kind)) turn.owed.delete(kind);
      else apply(sequence, turn, kind, heldNow);
      finished();
      log.push(`settle-${kind}`);
    } else {
      continue;
    }
    await check(label);
  }
}

await mismatchAfterIncomplete();
await mismatchAfterAgreement();
await retryCompletesFailures();
await descentAcrossRestores();
const [first, count, steps] = (process.argv.length > 2 ? process.argv.slice(2) : ["1", "200", "150"]).map(Number);
for (let seed = first; seed < first + count; seed++) await explore(seed, steps);
console.log(JSON.stringify({ ancestry: "agrees", scenarios: 4, seeds: count, steps }));
