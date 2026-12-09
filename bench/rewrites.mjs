import { createHash } from "node:crypto";
import { spawn } from "node:child_process";
import { once } from "node:events";
import { appendFileSync } from "node:fs";
import { mkdir, mkdtemp, readFile, writeFile } from "node:fs/promises";
import { arch, getPriority, loadavg, release } from "node:os";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { parseArgs } from "node:util";
import { Worker } from "node:worker_threads";

const hash = bytes => createHash("sha256").update(bytes).digest("hex");

async function nativeCommand(exe, args, onRow) {
  const child = spawn(exe, args, { stdio: ["ignore", "pipe", "inherit"] });
  const status = once(child, "close").then(([code, signal]) => ({ code, signal }), error => ({ error }));
  const lines = createInterface({ input: child.stdout });
  try {
    for await (const line of lines) onRow(JSON.parse(line));
    const { code, signal, error } = await status;
    if (error) throw error;
    if (code !== 0) throw new Error(`${args[0]} failed (${signal ?? code})`);
  } finally {
    lines.close();
    if (child.exitCode === null && child.signalCode === null) child.kill();
  }
}

function openNode() {
  return {
    version: process.version,
    async sample(payload, receive) {
      const worker = new Worker(new URL("./rewrite_worker.mjs", import.meta.url));
      try {
        return await new Promise((resolve, reject) => {
          worker.on("error", reject);
          worker.on("exit", code => reject(new Error(`unexpected worker exit ${code}`)));
          worker.on("message", reply => {
            try {
              if (reply.error) reject(new Error(reply.error));
              else if (reply.row) receive({ ...reply.row, niceness: getPriority() });
              else if (reply.done) resolve(reply.records);
              else throw new Error("unknown worker response");
            } catch (error) { reject(error); }
          });
          worker.postMessage(payload);
        });
      } finally { await worker.terminate(); }
    },
    async close() {},
  };
}

async function inputs(dir, manifest, kernel) {
  const { workloads } = JSON.parse(await readFile(manifest, "utf8"));
  const kernelDigest = hash(kernel);
  return Promise.all(workloads.map(async item => {
    if (item.checkpoint !== "inline_state" || item.capture !== "every_cut" || !item.cuts.length)
      throw new Error(`unsupported input policy for ${item.name}`);
    const load = path => readFile(join(dir, path));
    const [guest, initial, kar, replies] = await Promise.all([
      load(item.guest), load(item.initial), load(item.kar), Promise.all(item.replies.map(load)),
    ]);
    const digest = hash(kar);
    if (digest !== item.sha256) throw new Error(`KAR digest mismatch for ${item.name}`);
    return { command: "sample", kernel, kernelDigest, kar, digest, input: { ...item, guest, initial, replies } };
  }));
}

const { positionals, values } = parseArgs({ allowPositionals: true, options: {
  smoke: { type: "boolean" }, engine: { type: "string" },
  native: { type: "string" }, out: { type: "string" }, samples: { type: "string", default: "12" },
} });
const exe = values.native && resolve(values.native);
const generate = exe && positionals.length === 1;
if (!generate && positionals.length !== 3) throw new Error("expected KERNEL KAR_DIRECTORY INPUT_JSON");
const [kernelPath, inputDir, inputJson] = positionals.map(p => resolve(p));
const engines = (values.engine ?? (exe ? "node,chromium,firefox" : "node")).split(",");
if (engines.some(e => !["node", "chromium", "firefox"].includes(e))) throw new Error("unknown engine");
const samples = values.smoke ? 1 : Number(values.samples);
if (!values.smoke && (!Number.isSafeInteger(samples) || samples < 12)) throw new Error("minimum 12 samples");
const out = resolve(values.out ?? inputDir ?? "rewrite-data");
await mkdir(out, { recursive: true });
const run = await mkdtemp(join(out, "rewrite-run-"));
const dir = generate ? join(run, "inputs") : inputDir;
const manifest = generate ? join(dir, "inputs.json") : inputJson;
const log = join(run, "rows.jsonl");
console.error(`Rewrite measurements: ${run}`);
if (generate) await nativeCommand(exe, ["generate", dir], () => { throw new Error("unexpected generator output"); });
const payloads = await inputs(dir, manifest, await readFile(kernelPath));
const platform = `${process.platform}-${arch()}`;
const osRelease = release();
for (const engine of engines) {
  const runner = engine === "node" ? openNode() :
    await (await import("./rewrite_browser.mjs")).openBrowser(engine, run);
  try {
    for (let index = 0; index < payloads.length; index++) {
      const payload = payloads[index];
      const { name: workload, cuts } = payload.input;
      for (let sample = -1; sample < samples; sample++) {
        let capturedSegments;
        const receive = (who, version, row) => {
          if (row.executor !== (row.phase.startsWith("replay-") ? "base" : "compiled"))
            throw new Error(`wrong executor for ${row.phase}`);
          if (![row.ns, row.segments, row.niceness].every(Number.isSafeInteger)) throw new Error("invalid row");
          if (who === engine && row.phase === "armed") capturedSegments = row.segments;
          if (row.phase === "replay-total" && row.captured_segments !== capturedSegments)
            throw new Error("native and wasm read different compiled segment counts");
          const entry = { platform, osRelease, engine: who, version, pairedEngine: engine, workload,
            sha256: payload.digest, sample, ...row, load: loadavg() };
          if (sample < 0) return;
          const line = JSON.stringify(entry) + "\n";
          appendFileSync(log, line);
          process.stdout.write(line);
        };
        const nativeRow = row => receive("native", row.version, row);
        const wasmRow = row => receive(engine, runner.version, row);
        const args = [dir, manifest, String(index)];
        const nativeSample = () => nativeCommand(exe, ["sample", ...args], nativeRow);
        const nativeFirst = sample % 2 === 0;
        if (exe && nativeFirst) await nativeSample();
        const records = await runner.sample(payload, wasmRow);
        if (records.length !== cuts.length) throw new Error("incomplete armed run");
        if (exe && !nativeFirst) await nativeSample();
        const recordsDir = join(run, engine, String(index), sample < 0 ? "warmup" : String(sample));
        await mkdir(recordsDir, { recursive: true });
        for (const [cut, record] of records.entries()) await writeFile(join(recordsDir, `${cut}.cev`), record);
        if (exe) await nativeCommand(exe, ["replay", ...args, recordsDir], nativeRow);
      }
    }
  } finally { await runner.close(); }
}
