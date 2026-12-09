// Runs one part of the compiled executor test binary through Zig's test-runner protocol.
// Every part runs the binary that the whole `check-compiled` runs. Each argument after
// the part is `<part>[+<part>...]=<prefix>`: a test belongs to the argument whose prefix
// is the longest that starts its name, and an argument naming several parts deals its
// tests to them in turn, in the binary's order. Every part first derives the whole
// assignment and checks that it gives every test of the binary exactly one part.
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomInt } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const [binary, part, ...assignments] = process.argv.slice(2);
const entries = assignments.map(assignment => {
  const at = assignment.indexOf("=");
  assert(at > 0, `malformed compiled test part ${assignment}`);
  const prefix = assignment.slice(at + 1);
  assert(prefix === "" || prefix.endsWith("."), `compiled test prefix ${prefix} is no namespace`);
  return { parts: assignment.slice(0, at).split("+"), prefix, tests: [] };
});
assert.equal(new Set(entries.map(entry => entry.prefix)).size, entries.length, "a prefix repeats");
assert(entries.some(entry => entry.parts.includes(part)), `unknown compiled test part ${part}`);

// Client messages: exit 0, query_test_metadata 4, run_test 5 (body: u32 test index).
// Server messages: test_metadata 3, test_results 4; others carry nothing needed here.
const tag = { exit: 0, query: 4, run: 5, metadata: 3, results: 4 };
const seed = randomInt(2 ** 32);
const cache = mkdtempSync(join(tmpdir(), "kosmos-compiled-part-"));
const child = spawn(binary, [`--cache-dir=${cache}`, `--seed=0x${seed.toString(16)}`, "--listen=-"], {
  stdio: ["pipe", "pipe", "inherit"],
});
const exited = new Promise(resolve => child.on("close", (code, signal) => resolve({ code, signal })));
// A binary that crashes closes its input; the missing reply reports the crash below.
child.stdin.on("error", () => {});
const messages = (async function* () {
  let pending = Buffer.alloc(0);
  for await (const chunk of child.stdout) {
    pending = Buffer.concat([pending, chunk]);
    while (pending.length >= 8 && pending.length >= 8 + pending.readUInt32LE(4)) {
      const length = pending.readUInt32LE(4);
      yield { tag: pending.readUInt32LE(0), body: pending.subarray(8, 8 + length) };
      pending = pending.subarray(8 + length);
    }
  }
})();

function send(messageTag, body = Buffer.alloc(0)) {
  const header = Buffer.alloc(8);
  header.writeUInt32LE(messageTag, 0);
  header.writeUInt32LE(body.length, 4);
  child.stdin.write(Buffer.concat([header, body]));
}

async function receive(messageTag) {
  for (;;) {
    const { value, done } = await messages.next();
    if (done) return null;
    if (value.tag === messageTag) return value.body;
  }
}

send(tag.query);
const metadata = await receive(tag.metadata);
assert(metadata !== null, "the compiled test binary exited before listing its tests");
const stringsLength = metadata.readUInt32LE(0);
const count = metadata.readUInt32LE(4);
const strings = metadata.subarray(8 + 8 * count, 8 + 8 * count + stringsLength);
const names = Array.from({ length: count }, (_, index) => {
  const offset = metadata.readUInt32LE(8 + 4 * index);
  return strings.toString("utf8", offset, strings.indexOf(0, offset));
});

function assign() {
  for (const [index, name] of names.entries()) {
    const owners = entries.filter(entry => name.startsWith(entry.prefix));
    assert(owners.length !== 0, `no compiled test part owns ${name}`);
    owners.reduce((longest, entry) => entry.prefix.length > longest.prefix.length ? entry : longest)
      .tests.push(index);
  }
  const owners = new Array(count);
  for (const entry of entries) {
    assert(entry.tests.length !== 0, `compiled test prefix "${entry.prefix}" selects no test`);
    for (const [position, index] of entry.tests.entries()) {
      assert.equal(owners[index], undefined, `${names[index]} has two compiled test parts`);
      owners[index] = entry.parts[position % entry.parts.length];
    }
  }
  assert(owners.every(owner => owner !== undefined), "a compiled test has no part");
  return owners;
}

let parts;
try {
  parts = assign();
} catch (error) {
  send(tag.exit);
  child.stdin.end();
  await exited;
  rmSync(cache, { recursive: true, force: true });
  throw error;
}
const sizes = Object.fromEntries([...new Set(entries.flatMap(entry => entry.parts))]
  .map(owner => [owner, parts.filter(other => other === owner).length]));
assert.equal(Object.values(sizes).reduce((sum, size) => sum + size, 0), count);

const selected = names.flatMap((_, index) => parts[index] === part ? [index] : []);
const failures = [];
let passed = 0;
let skipped = 0;
for (const index of selected) {
  const body = Buffer.alloc(4);
  body.writeUInt32LE(index);
  send(tag.run, body);
  const results = await receive(tag.results);
  if (results === null) {
    failures.push(`${names[index]}: the test binary exited during the test`);
    break;
  }
  assert.equal(results.readUInt32LE(0), index);
  const flags = results.readBigUInt64LE(4);
  const status = ["pass", "fail", "skip"][Number(flags & 3n)];
  const logged = Number((flags >> 3n) & 0x3fffffffn);
  const leaks = Number(flags >> 33n);
  if (status === "pass") passed += 1;
  if (status === "skip") skipped += 1;
  if (status === "fail" || logged !== 0 || leaks !== 0) {
    failures.push(`${names[index]}: ${status}, ${logged} logged errors, ${leaks} leaks`);
  }
}
send(tag.exit);
child.stdin.end();
const { code, signal } = await exited;
rmSync(cache, { recursive: true, force: true });
if (failures.length === 0 && (code !== 0 || signal !== null)) {
  failures.push(`the test binary ended with ${signal ?? `status ${code}`}`);
}
for (const failure of failures) console.error(failure);
const summary = { check: "compiled test part", part, tests: selected.length, passed, skipped, binary: count, parts: sizes, seed };
if (failures.length !== 0) {
  console.error(JSON.stringify(summary));
  process.exit(1);
}
console.log(JSON.stringify(summary));
