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
  Object.assign(control, { random, fenceThrows: false, discardThrows: false, fences: 0,
    repeat: 0.2, requestRate: 0.4, equalPrints: false });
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

async function mismatchAfterAgreement(releaseFirst = false) {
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
  if (releaseFirst) assert.equal(env.host.settle(held.key, verdict("agreement", held.key.sequence)), "released");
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

async function mismatchAfterClose() {
  reset(Math.random);
  const env = await host();
  const session = await env.host.handle({ op: "start", prepared: env.prepared });
  const first = await drive(env, session, false);
  assert.equal(first.state, "resolved");
  assert.equal(env.host.settle(first.key, verdict("agreement", first.key.sequence)), "settled");
  const second = await drive(env, session, false);
  assert.equal(second.state, "resolved");
  const state = await env.host.handle({ op: "checkpoint", session });
  const child = await env.host.handle({ op: "restore", prepared: env.prepared, state });
  await env.host.handle({ op: "close", session });
  assert.equal(env.host.settle(first.key, verdict("mismatch", first.key.sequence)), "orphaned");
  assert.equal(await alive(env, child), false, "a kept checkpoint's restored session survived a late mismatch");
  assert.equal(await refused(env, state), "WORLD_CERTIFICATION_MISMATCH");
  assert.equal(env.host.settle(second.key, verdict("agreement", second.key.sequence)), "settled");
}

async function descentAcrossRestores(agreeAtRestore = false) {
  reset(Math.random);
  const env = await host();
  const origin = await env.host.handle({ op: "start", prepared: env.prepared });
  const turn = await drive(env, origin, false);
  const first = await env.host.handle({ op: "checkpoint", session: origin });
  const middle = await env.host.handle({ op: "restore", prepared: env.prepared, state: first });
  if (agreeAtRestore) assert.equal(env.host.settle(turn.key, verdict("agreement", turn.key.sequence)), "settled");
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

async function matchingCheckpoints(equalPrints) {
  reset(Math.random);
  control.equalPrints = equalPrints;
  const env = await host();
  const start = () => env.host.handle({ op: "start", prepared: env.prepared });
  const restore = state => env.host.handle({ op: "restore", prepared: env.prepared, state });
  const healthy = await start(), failing = await start();
  const healthyState = decodeOutcome((await drive(env, healthy, false)).value).state;
  const turn = await drive(env, failing, false);
  const failingState = decodeOutcome(turn.value).state;
  assert.notDeepEqual(healthyState, failingState);
  const healthyChild = await restore(healthyState);
  const failingChild = await restore(failingState);
  assert.equal(env.host.settle(turn.key, verdict("mismatch", turn.key.sequence)), "discarded");
  assert.equal(await alive(env, healthy), true);
  assert.equal(await alive(env, failing), false);
  assert.equal(await alive(env, healthyChild), !equalPrints);
  assert.equal(await alive(env, failingChild), false);
  assert.equal(await refused(env, healthyState), equalPrints ? "WORLD_CERTIFICATION_MISMATCH" : null);
  assert.equal(await refused(env, failingState), "WORLD_CERTIFICATION_MISMATCH");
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
  const states = new Set();
  const turns = new Map();
  const emissions = [];
  let fences = 0;
  let fencing = false;
  const log = [];
  const attached = s => s.live || s.limbo;
  const idle = () => [...sessions.entries()].filter(([, s]) => s.live && s.drive === null);
  function newSession(parents) {
    return { parents, turns: [], live: true, drive: null, failure: null, limbo: false };
  }
  function kept(emission) {
    const { session, count, failure } = emission;
    return failure !== null || session.parents.some(kept) ||
      (count > 0 && attached(session)) ||
      session.turns.some((turn, index) => index < count && turn.status === "open");
  }
  function holdsSession(session) {
    return attached(session) || emissions.some(e => e.session === session && kept(e));
  }
  function emit(bytes, session) {
    const key = hexOf(bytes);
    states.add(key);
    const count = session.turns.length;
    if (count || session.parents.some(kept)) emissions.push({ key, session, count, failure: null });
  }
  function doom(origin, first, reason) {
    const failed = new Set();
    for (const session of sessions.values()) {
      if (session !== origin && !session.parents.some(parent => failed.has(parent))) continue;
      session.failure ??= reason;
      if (session.live) Object.assign(session, { live: false, limbo: true });
      for (const e of emissions) {
        if (e.session !== session || (session === origin && e.count < first) || !kept(e)) continue;
        e.failure = session.failure;
        failed.add(e);
      }
    }
  }
  function finish() {
    if (fencing) {
      if (control.fenceThrows) return "fence unavailable";
      fencing = false;
      fences++;
    }
    for (const session of sessions.values()) {
      if (!session.limbo) continue;
      if (control.discardThrows) return "discard unavailable";
      session.limbo = false;
    }
    return null;
  }
  function handle(request) {
    assert.equal(finish(), null);
    return env.host.handle(request);
  }
  async function checkDrives(label) {
    await flush();
    for (const s of sessions.values()) {
      if (s.drive === null) continue;
      if (s.failure && (!attached(s) || s.drive.released)) {
        assert.equal(s.drive.state, "rejected", `${label}: a failed session's held request must reject`);
        assert.equal(s.drive.error.code, s.failure, label);
        s.drive = null;
      } else if (s.drive.released) {
        assert.equal(s.drive.state, "resolved", `${label}: a released request must resolve`);
        const outcome = decodeOutcome(s.drive.value);
        if (outcome.state) emit(outcome.state, s);
        s.drive = null;
      } else {
        assert.equal(s.drive.state, "pending", `${label}: a held request resolved without agreement`);
      }
    }
    assert.equal(control.fences, fences, `${label}: fences log ${log.slice(-14)}`);
  }
  async function check(label) {
    assert.equal(finish(), null);
    for (const [id, s] of sessions) {
      assert.equal(await alive(env, id), s.live, `${label}: liveness of ${id.slice(0, 6)} log ${log.slice(-14)}`);
    }
    await checkDrives(label);
  }
  function settle(turn, sequence, kind, label) {
    const s = turn.session;
    const held = turn.status === "open" && s.drive === turn.drive && attached(s);
    const failing = (kind === "mismatch" && !turn.reported.has(kind)) ||
      (kind === "incomplete" && held);
    const throwing = failing && rng() < 0.3 ? pick(["fenceThrows", "discardThrows"]) : null;
    if (failing) {
      turn.owed.set(kind, attached(s) ? "discarded" : "orphaned");
      turn.reported.add(kind);
      if (kind === "mismatch") fencing = true;
      if (holdsSession(s)) {
        doom(s, turn.count, kind === "mismatch" ? "WORLD_CERTIFICATION_MISMATCH" : "WORLD_CERTIFICATION_INCOMPLETE");
      }
      turn.status = "failed";
    }
    if (throwing) control[throwing] = true;
    try {
      const predictedError = finish();
      const apply = () => env.host.settle({ issuer, sequence }, verdict(kind, sequence));
      if (predictedError !== null) {
        assert.throws(apply, { message: predictedError }, label);
        log.push(`settle-${kind}-throws`);
        return false;
      }
      let expected = "settled";
      if (turn.owed.has(kind)) {
        expected = turn.owed.get(kind);
        turn.owed.delete(kind);
      } else if (turn.status === "open" && holdsSession(s)) {
        if (kind === "agreement") {
          turn.status = "agreed";
          if (held && s.live) {
            s.drive.released = true;
            expected = "released";
          }
        } else {
          expected = "held";
        }
      }
      assert.equal(apply(), expected, `${label}: ${kind} expected ${expected} log ${log.slice(-12)}`);
      log.push(`settle-${kind}`);
      return true;
    } finally {
      if (throwing) control[throwing] = false;
    }
  }
  function settleBurst(label) {
    const sequences = [...turns.keys()];
    const count = 2 + Math.floor(rng() * 3);
    for (let i = 0; i < count; i++) {
      const sequence = pick(sequences);
      const kind = pick(["agreement", "agreement", "mismatch", "incomplete", "incomplete", "origin", "suspended"]);
      if (!settle(turns.get(sequence), sequence, kind, label)) return false;
    }
    return true;
  }
  for (let step = 0; step < steps; step++) {
    const roll = rng();
    const label = `seed ${seed} step ${step}`;
    if (roll < 0.08 || idle().length === 0 && ![...sessions.values()].some(s => s.drive)) {
      const id = await handle({ op: "start", prepared: env.prepared });
      sessions.set(id, newSession([]));
      log.push("start");
    } else if (roll < 0.40 && idle().length) {
      const [id, s] = pick(idle());
      const before = env.events.length;
      const result = { state: "pending", released: false, value: null, error: null };
      s.drive = result;
      handle({ op: "drive", session: id, checkpoint: rng() < 0.8 })
        .then(value => Object.assign(result, { state: "resolved", value }), error => Object.assign(result, { state: "rejected", error }));
      await flush();
      if (env.events.length > before) {
        const sequence = env.events.at(-1).key.sequence;
        assert.ok(!turns.has(sequence), `${label}: repeated key`);
        const turn = { session: s, count: s.turns.length + 1, status: "open", drive: result, owed: new Map(), reported: new Set() };
        s.turns.push(turn);
        turns.set(sequence, turn);
      }
      if (result.state === "resolved") {
        const outcome = decodeOutcome(result.value);
        if (outcome.state) emit(outcome.state, s);
        s.drive = null;
      } else {
        assert.equal(result.state, "pending", label);
      }
      log.push("drive");
    } else if (roll < 0.50 && idle().length) {
      const [id, s] = pick(idle());
      const transfer = rng() < 0.4;
      emit(await handle({ op: "checkpoint", session: id, transfer }), s);
      if (transfer) s.live = false;
      log.push(transfer ? "transfer" : "checkpoint");
    } else if (roll < 0.60 && states.size) {
      const key = pick([...states]);
      const restore = handle({ op: "restore", prepared: env.prepared, state: Buffer.from(key, "hex") });
      const parents = emissions.filter(e => e.key === key && kept(e));
      const failure = parents.find(e => e.failure !== null);
      if (failure) await assert.rejects(restore, { code: failure.failure }, label);
      else sessions.set(await restore, newSession(parents));
      log.push("restore");
    } else if (roll < 0.66 && idle().length) {
      const [id, s] = pick(idle());
      await handle({ op: pick(["close", "discard"]), session: id });
      s.live = false;
      log.push("end");
    } else if (turns.size) {
      if (!settleBurst(label)) {
        await checkDrives(label);
        continue;
      }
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
await mismatchAfterClose();
await mismatchAfterAgreement(true);
await descentAcrossRestores(true);
await matchingCheckpoints(false);
await matchingCheckpoints(true);
const [first, count, steps] = (process.argv.length > 2 ? process.argv.slice(2) : ["1", "200", "150"]).map(Number);
for (let seed = first; seed < first + count; seed++) await explore(seed, steps);
console.log(JSON.stringify({ ancestry: "agrees", scenarios: 9, seeds: count, steps }));
