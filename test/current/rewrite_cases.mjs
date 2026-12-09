import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { Worker } from "node:worker_threads";
import { decodeOutcome, decodeRequest, encodeInput, encodeResult } from "../../src/embedding/index.mjs";
import { runSessions } from "./rewrite_sessions.mjs";

const digest = bytes => createHash("sha256").update(bytes).digest("hex");
const integer = n => Uint8Array.of(n, 0, 0, 0, 0, 0, 0, 0);

async function nativeTurns(tool, image, initialArgs, effects) {
  const turns = [];
  let instance = { initialArgs }, command = { checkpoint: true };
  for (let index = 0; index <= effects.length; index++) {
    const input = encodeInput({ image, ...instance, ...command });
    const expected = new Uint8Array(execFileSync(tool, ["invoke"], { input }));
    turns.push({ command, expected });
    const outcome = decodeOutcome(expected);
    if (index === effects.length) {
      assert.equal(outcome.kind, "completed");
      break;
    }
    assert.equal(outcome.kind, "requested");
    assert.equal((await decodeRequest(outcome.request)).semanticIdentity, effects[index]);
    instance = { state: outcome.state };
    const reply = index === 0 ? integer(41) : new Uint8Array();
    command = { control: "reply", value: await encodeResult(outcome.request, reply), checkpoint: true };
  }
  return turns;
}

export async function rewriteCases(kernelBytes, tool, rewrites) {
  const cases = [];
  for (const [name, example, initialArgs, effects, sessions] of [
    ["c1", "recursive", integer(30), [], 12],
    ["resource", "resource", new Uint8Array(),
      ["example/resource-acquire", "example/resource-use", "example/resource-release"], 1],
  ]) {
    const guest = new Uint8Array(execFileSync(tool, ["image", example]));
    const artifact = new Uint8Array(await readFile(join(rewrites, name + ".kar")));
    const turns = await nativeTurns(tool, guest, initialArgs, effects);
    cases.push({ name, guest, artifact, digest: digest(artifact), initialArgs, turns, sessions });
  }
  const family = { kernel: digest(kernelBytes), approvals: Object.fromEntries(
    cases.map(({ guest, digest: approved }) => [digest(guest), approved])) };
  return { family, cases };
}

export async function nodeSessions(bytes, { family, cases }) {
  const workerData = { kernel: { bytes, sha256: family.kernel }, family };
  function openWorker() {
    const worker = new Worker(new URL("./runtime_worker.mjs", import.meta.url), { workerData });
    worker.on("message", data => worker.onmessage({ data }));
    worker.on("error", error => worker.onerror({ error }));
    return worker;
  }
  const reports = {};
  for (const fixture of cases) reports[fixture.name] = await runSessions(openWorker, fixture);
  return reports;
}
