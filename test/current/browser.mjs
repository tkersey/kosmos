import assert from "node:assert/strict";
import { mkdir, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { createServer } from "node:http";
import { resolve, extname, join } from "node:path";
import { execFileSync } from "node:child_process";
import { nodeSessions, rewriteCases } from "./rewrite_cases.mjs";
import { typingCases, runTypingCases } from "./typing_run.mjs";
import { chromium, firefox } from "./browser-tools/node_modules/playwright-core/index.mjs";
import { Kernel, encodeInput, decodeOutcome, decodeRequest, encodeResult } from "../../src/embedding/index.mjs";
const [kernelPath, fixtureTool, rewrites, typingPath] = process.argv.slice(2);
const kernel = await readFile(kernelPath);
const { family, cases } = await rewriteCases(kernel, fixtureTool, rewrites);
const sha256 = family.kernel;
const image = cases.find(fixture => fixture.name === "resource").guest;
const meter = await Kernel.create({ bytes: kernel, expectedSha256: sha256 });
meter.releasePrepared(meter.prepare(image));
const idleWorking = String(meter.usage().workingLive);
assert.ok(BigInt(idleWorking) > 0n);
const typingRecords = await readFile(typingPath);
const typing = await runTypingCases(meter, typingCases(new Uint8Array(typingRecords)));
assert.equal(typing.mismatched, 0);
const root = resolve(import.meta.dirname, "../..");
const server = createServer(async (request, response) => {
  try {
    const path = new URL(request.url, "http://localhost").pathname;
    if (path === "/") { response.end("<!doctype html><title>Kosmos Worker conformance</title>"); return; }
    if (path === "/kernel.wasm") { response.setHeader("Content-Type", "application/wasm"); response.end(kernel); return; }
    if (path === "/runtime-family.json") { response.end(JSON.stringify(family)); return; }
    if (path === "/typing-cases.bin") { response.end(typingRecords); return; }
    const file = ["/worker.mjs", "/runtime_worker.mjs", "/rewrite_sessions.mjs", "/typing_run.mjs"].includes(path) ? resolve(import.meta.dirname, path.slice(1)) :
      /^\/src\/embedding\/[a-z-]+\.mjs$/.test(path) ? resolve(root, path.slice(1)) : null;
    if (!file) { response.writeHead(404); response.end(); return; }
    response.setHeader("Content-Type", extname(file) === ".mjs" ? "text/javascript" : "application/octet-stream");
    response.end(await readFile(file));
  } catch { response.writeHead(500); response.end(); }
});
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
const url = `http://127.0.0.1:${server.address().port}/`;
const results = [];
try {
  await nodeSessions(kernel, { family, cases: cases.map(fixture => ({ ...fixture, sessions: 1 })) });
  for (const [engine, type] of [["chromium", chromium], ["firefox", firefox]]) {
    const firefoxHome = engine === "firefox" && process.platform === "darwin" ? join(tmpdir(), "kosmos-firefox-home") : null;
    if (firefoxHome) await mkdir(firefoxHome, { recursive: true });
    let browser;
    try {
      const env = firefoxHome ? { ...process.env, CFFIXED_USER_HOME: firefoxHome } : undefined;
      browser = await type.launch({ headless: true, env });
      const page = await browser.newPage();
      await page.goto(url);
      await page.evaluate(() => {
        window.workers = new Map(); window.nextWorker = 0;
        window.workerCall = (id, payload) => new Promise((resolve, reject) => {
          const worker = window.workers.get(id);
          worker.onmessage = event => resolve(event.data);
          worker.onerror = event => reject(new Error(event.message));
          worker.postMessage(payload);
        });
      });
      const start = payload => page.evaluate(async payload => {
        const id = window.nextWorker++;
        window.workers.set(id, new Worker("/worker.mjs", { type: "module" }));
        return { id, result: await window.workerCall(id, payload) };
      }, payload);
      const terminate = id => page.evaluate(id => { window.workers.get(id).terminate(); window.workers.delete(id); }, id);
      const rewritten = {};
      for (const fixture of cases) {
        rewritten[fixture.name] = await page.evaluate(async fixture => {
          const { runSessions } = await import("/rewrite_sessions.mjs");
          return runSessions(() => new Worker("/runtime_worker.mjs", { type: "module" }), fixture);
        }, fixture);
      }
      console.error(engine, "rewritten workers", JSON.stringify(rewritten));
      const rejected = await start({ op: "start", sha256: "0".repeat(64), image: Array.from(image) });
      assert.equal(rejected.result.error, "WORLD_KERNEL_IDENTITY_INVALID");
      await terminate(rejected.id);
      const first = await start({ op: "start", sha256, image: Array.from(image), transfer: true });
      assert.equal(first.result.error, undefined);
      const requested = decodeOutcome(new Uint8Array(first.result.output));
      assert.equal((await decodeRequest(requested.request)).semanticIdentity, "example/resource-acquire");
      assert.equal(first.result.workingLive, idleWorking);
      await terminate(first.id);
      const reply = await encodeResult(requested.request, Uint8Array.of(41, 0, 0, 0, 0, 0, 0, 0));
      const command = encodeInput({ image, state: new Uint8Array(first.result.state), control: "reply", value: reply });
      const native = new Uint8Array(execFileSync(fixtureTool, ["invoke"], { input: command }));
      const used = decodeOutcome(native);
      assert.equal((await decodeRequest(used.request)).semanticIdentity, "example/resource-use");
      const second = await start({ op: "restore", sha256, image: Array.from(image), state: Array.from(used.state),
        control: "reply", value: Array.from(await encodeResult(used.request, new Uint8Array())) });
      assert.equal(second.result.error, undefined);
      const released = decodeOutcome(new Uint8Array(second.result.output));
      assert.equal((await decodeRequest(released.request)).semanticIdentity, "example/resource-release");
      const done = await page.evaluate(({ id, value }) => window.workerCall(id, { op: "drive", control: "reply", value, close: true }),
        { id: second.id, value: Array.from(await encodeResult(released.request, new Uint8Array())) });
      assert.equal(done.error, undefined);
      assert.deepEqual(decodeOutcome(new Uint8Array(done.output)).value, Uint8Array.of(42, 0, 0, 0, 0, 0, 0, 0));
      assert.equal(done.workingLive, idleWorking);
      await terminate(second.id);
      for (const name of ["retainedScope", "retainedScopeGeneral"]) {
        const program = new Uint8Array(execFileSync(fixtureTool, ["image", name]));
        const paused = await start({ op: "start", sha256, image: Array.from(program), transfer: true });
        assert.equal(paused.result.error, undefined);
        assert.equal(decodeOutcome(new Uint8Array(paused.result.output)).kind, "yielded");
        assert.equal(paused.result.workingLive, idleWorking);
        await terminate(paused.id);
        const resumed = encodeInput({ image: program,
          state: new Uint8Array(paused.result.state), control: "resume_yield" });
        const cleaning = decodeOutcome(new Uint8Array(execFileSync(fixtureTool, ["invoke"], { input: resumed })));
        assert.equal(cleaning.kind, "requested");
        const cleanup = await decodeRequest(cleaning.request);
        assert.equal(cleanup.semanticIdentity, "retained-scope/release");
        assert.deepEqual(cleanup.payload, Uint8Array.of(77, 0, 0, 0, 0, 0, 0, 0));
        const finished = await start({ op: "restore", sha256, image: Array.from(program),
          state: Array.from(cleaning.state), control: "reply",
          value: Array.from(await encodeResult(cleaning.request, new Uint8Array())), close: true });
        assert.equal(finished.result.error, undefined);
        const result = decodeOutcome(new Uint8Array(finished.result.output));
        assert.equal(result.kind, "completed");
        assert.deepEqual(result.value, Uint8Array.of(0x61, 4, 0, 0, 0, 0, 0, 0, 99, 0, 0, 0, 0, 0, 0, 0));
        assert.equal(finished.result.workingLive, idleWorking);
        await terminate(finished.id);
      }
      const replayProgram = new Uint8Array(execFileSync(fixtureTool, ["image", "diagnostic-replay"]));
      const replayInput = new Uint8Array(execFileSync(fixtureTool, ["replay-input", "matching"]));
      const expectedReplay = new Uint8Array(execFileSync(fixtureTool, ["invoke"], {
        input: encodeInput({ image: replayProgram, initialArgs: replayInput }), maxBuffer: 8 << 20,
      }));
      assert.equal(decodeOutcome(expectedReplay).kind, "completed");
      const interrupted = await start({ op: "start", sha256, image: Array.from(replayProgram),
        initialArgs: Array.from(replayInput), quantum: 47, transfer: true });
      assert.equal(interrupted.result.error, undefined);
      assert.equal(decodeOutcome(new Uint8Array(interrupted.result.output)).kind, "progressed");
      assert.equal(interrupted.result.workingLive, idleWorking);
      await terminate(interrupted.id);
      replayInput.fill(255);
      const continued = await start({ op: "restore", sha256, image: Array.from(replayProgram),
        state: interrupted.result.state, close: true });
      assert.equal(continued.result.error, undefined);
      assert.deepEqual(new Uint8Array(continued.result.output), expectedReplay);
      assert.equal(continued.result.workingLive, idleWorking);
      await terminate(continued.id);
      const typed = await start({ op: "typing", sha256 });
      assert.deepEqual(typed.result, typing);
      await terminate(typed.id);
      results.push({ engine, version: browser.version(), workersDestroyed: 14, rewritten,
        retainedScopedComputations: 2, restoredDiagnosticReplays: 1, typing });
    } finally { await browser?.close(); }
  }
} finally { await new Promise(resolve => server.close(resolve)); }
console.log(JSON.stringify({ check: "real browser Worker/native/fresh Worker transfer", kernelSha256: sha256, results }));
