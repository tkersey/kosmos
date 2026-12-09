import { createServer } from "node:http";
import { execFileSync } from "node:child_process";
import { mkdir, mkdtemp, readFile } from "node:fs/promises";
import { getPriority } from "node:os";
import { join } from "node:path";
import { once } from "node:events";
import { chromium, firefox } from "../test/current/browser-tools/node_modules/playwright-core/index.mjs";

function contentProcesses(engine) {
  const processes = execFileSync("ps", ["-ax", "-o", "pid=,ppid=,command="], { encoding: "utf8" })
    .split("\n").flatMap(line => {
      const match = /^\s*(\d+)\s+(\d+)\s+(.*)$/.exec(line);
      return match ? [{ pid: Number(match[1]), ppid: Number(match[2]), command: match[3] }] : [];
    });
  const parents = new Map(processes.map(p => [p.pid, p.ppid]));
  const content = engine === "chromium" ? /--type=renderer\b/ : /-isForBrowser\b|-contentproc\b.*\btab\b/;
  const pids = [];
  for (const p of processes.filter(p => content.test(p.command))) {
    let ancestor = p.ppid;
    while (ancestor > 1 && ancestor !== process.pid) ancestor = parents.get(ancestor);
    if (ancestor === process.pid) pids.push(p.pid);
  }
  if (!pids.length) throw new Error(`Cannot identify ${engine} content process`);
  return pids;
}

function contentPriority(engine, pids) {
  const priorities = new Set(pids.map(pid => getPriority(pid)));
  if (priorities.size !== 1) throw new Error(`Cannot identify ${engine} content niceness: ${[...priorities]}`);
  return [...priorities][0];
}

export async function openBrowser(engine, scratch) {
  await mkdir(scratch, { recursive: true });
  const env = { ...process.env };
  if (engine === "firefox" && process.platform === "darwin")
    env.CFFIXED_USER_HOME = await mkdtemp(join(scratch, "firefox-home-"));
  const browser = await ({ chromium, firefox })[engine].launch({ headless: true, env });
  const assets = new Map();
  const server = createServer(async (req, res) => {
    try {
      const path = new URL(req.url, "http://localhost").pathname;
      res.setHeader("Cache-Control", "no-store");
      res.setHeader("Cross-Origin-Opener-Policy", "same-origin");
      res.setHeader("Cross-Origin-Embedder-Policy", "require-corp");
      if (path === "/") return res.end("<!doctype html><title>Kosmos rewrite benchmark</title>");
      if (assets.has(path)) return res.end(assets.get(path));
      if (!/^\/(bench\/rewrite_(worker|receiver|prepare)|src\/embedding\/[a-z-]+)\.mjs$/.test(path)) {
        res.writeHead(404);
        return res.end();
      }
      res.setHeader("Content-Type", "text/javascript");
      res.end(await readFile(new URL(`..${path}`, import.meta.url)));
    } catch { res.writeHead(500); res.end(); }
  });
  try {
    server.listen(0, "127.0.0.1");
    await once(server, "listening");
    const page = await browser.newPage();
    await page.goto(`http://127.0.0.1:${server.address().port}/`);
    let received;
    let renderers;
    await page.exposeFunction("receiveRow", row =>
      received({ ...row, niceness: contentPriority(engine, renderers) }));
    return {
      version: browser.version(),
      async sample(payload, onRow) {
        received = onRow;
        renderers = contentProcesses(engine);
        assets.clear();
        const asset = (key, value) => { assets.set(key, value); return key; };
        const input = { ...payload.input };
        input.guest = asset("/guest", input.guest);
        input.initial = asset("/initial", input.initial);
        input.replies = input.replies.map((v, i) => asset(`/reply/${i}`, v));
        const args = { ...payload, kernel: asset("/kernel", payload.kernel), kar: asset("/kar", payload.kar), input };
        const encoded = await page.evaluate(async data => {
          const bytes = async path => new Uint8Array(await (await fetch(path)).arrayBuffer());
          data.kernel = await bytes(data.kernel);
          data.kar = await bytes(data.kar);
          data.input.guest = await bytes(data.input.guest);
          data.input.initial = await bytes(data.input.initial);
          data.input.replies = await Promise.all(data.input.replies.map(bytes));
          const worker = new Worker("/bench/rewrite_worker.mjs", { type: "module" });
          try {
            return await new Promise((resolve, reject) => {
              const reporting = [];
              worker.onerror = event => reject(new Error(event.message));
              worker.onmessage = ({ data: reply }) => {
                if (reply.error) return reject(new Error(reply.error));
                if (reply.row) reporting.push(window.receiveRow(reply.row).catch(reject));
                if (reply.done) {
                  Promise.all(reporting)
                    .then(() => resolve(reply.records.map(record => record.toBase64())))
                    .catch(reject);
                }
              };
              worker.postMessage(data);
            });
          } finally { worker.terminate(); }
        }, args);
        return encoded.map(s => Buffer.from(s, "base64"));
      },
      async close() { await browser.close(); await new Promise(resolve => server.close(resolve)); },
    };
  } catch (error) {
    await browser.close();
    server.close();
    throw error;
  }
}
