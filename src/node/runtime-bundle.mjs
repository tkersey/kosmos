import { createHash } from "node:crypto";
import { lstat, readdir, mkdtemp, mkdir, writeFile, chmod, rm } from "node:fs/promises";
import { resolve, join, dirname } from "node:path";
import { tmpdir } from "node:os";
import { readRegularFile } from "./file-input.mjs";
import { Worker } from "node:worker_threads";

export const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
export function reject(code, message) { throw Object.assign(new Error(message), { code }); }
export async function readBounded(path, limit = 64 << 20) {
  return readRegularFile(path, size => {
    if (size > BigInt(limit)) reject("WORLD_BUNDLE_INVALID", `file exceeds ${limit} bytes: ${path}`);
  });
}
// Delivery preserves executable intent, not producer umask or privileged bits.
export const bundleFileMode = mode => mode & 0o111 ? 0o755 : 0o644;

async function scanInventory(root, prefix = "", entries = [], count = { value: 0 }) {
  if (entries.length > 512) reject("WORLD_BUNDLE_INVALID", "bundle exceeds 512 files");
  for (const name of (await readdir(join(root, prefix))).sort()) {
    if (++count.value > 1024 || prefix.split("/").length > 16) reject("WORLD_BUNDLE_INVALID", "bundle structure limit exceeded");
    const path = prefix ? `${prefix}/${name}` : name;
    if (!/^[A-Za-z0-9_.\/-]+$/.test(path)) reject("WORLD_BUNDLE_INVALID", `unsafe path: ${path}`);
    const stat = await lstat(join(root, path));
    if (stat.isSymbolicLink()) reject("WORLD_BUNDLE_INVALID", `symlink: ${path}`);
    if (stat.isDirectory()) {
      await scanInventory(root, path, entries, count);
    }
    else if (stat.isFile()) {
      const bytes = await readBounded(join(root, path));
      entries.push({ path, bytes: bytes.length, sha256: sha256(bytes), mode: stat.mode & 0o777 });
    } else reject("WORLD_BUNDLE_INVALID", `not a regular file: ${path}`);
  }
  if (entries.length > 512) reject("WORLD_BUNDLE_INVALID", "bundle exceeds 512 files");
  return entries.sort((a, b) => a.path.localeCompare(b.path, "en"));
}
export async function inventory(root) {
  const files = await scanInventory(root);
  for (const file of files) file.mode = bundleFileMode(file.mode);
  return files;
}
export async function verifyInventory(root, expected) {
  if (!/^[a-f0-9]{64}$/.test(expected ?? ""))
    reject("WORLD_BUNDLE_IDENTITY_INVALID", "an external manifest SHA-256 is required");
  if (!(await lstat(root)).isDirectory()) reject("WORLD_BUNDLE_INVALID", "root must be a directory");
  const bytes = await readBounded(join(root, "manifest.json"), 1 << 20);
  if (sha256(bytes) !== expected) reject("WORLD_BUNDLE_IDENTITY_INVALID", "manifest digest mismatch");
  let manifest;
  try { manifest = JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes)); }
  catch { reject("WORLD_BUNDLE_INVALID", "malformed manifest"); }
  if (manifest.format !== "world-runtime-bundle/v1" || !Array.isArray(manifest.files) ||
      manifest.files.length > 511) reject("WORLD_BUNDLE_INVALID", "unsupported manifest structure");
  const paths = new Set();
  for (const file of manifest.files) {
    if (!file || typeof file.path !== "string" || !/^[A-Za-z0-9_.-]+(?:\/[A-Za-z0-9_.-]+)*$/.test(file.path) ||
        file.path.split("/").some(part => part === "." || part === "..") ||
        file.path === "manifest.json" || paths.has(file.path) ||
        !Number.isSafeInteger(file.bytes) || file.bytes < 0 || file.bytes > (64 << 20) ||
        !/^[a-f0-9]{64}$/.test(file.sha256) || ![0o644, 0o755].includes(file.mode))
      reject("WORLD_BUNDLE_INVALID", "invalid inventory entry");
    paths.add(file.path);
  }
  const actual = (await inventory(root)).filter(file => file.path !== "manifest.json");
  if (actual.length !== manifest.files.length) reject("WORLD_BUNDLE_CORRUPT", "missing or unexpected bundle file");
  for (let i = 0; i < actual.length; i++) {
    const a = actual[i], b = manifest.files[i];
    if (a.path !== b.path || a.bytes !== b.bytes || a.sha256 !== b.sha256 || a.mode !== b.mode)
      reject("WORLD_BUNDLE_CORRUPT", `file identity mismatch: ${a.path}`);
  }
  for (const path of ["runtime/world-kernel.wasm", "runtime/package.json", "runtime/bin/world.mjs",
    "runtime/src/node/runtime-bundle.mjs", "runtime/src/node/runtime-profile.json",
    "runtime/src/embedding/index.mjs", "qualification.json",
    "runtime/LICENSE", "smoke/pure.bpi3", "smoke/effect.bpi3"])
    if (!paths.has(path)) reject("WORLD_BUNDLE_INCOMPLETE", `required file missing: ${path}`);
  return manifest;
}

/** Return the same bounded bytes whose identity matches the supplied inventory. */
export async function readVerifiedFile(root, manifest, path, limit = 64 << 20) {
  const entry = manifest.files.find(file => file.path === path);
  if (!entry) reject("WORLD_BUNDLE_INCOMPLETE", `required file missing: ${path}`);
  const bytes = await readBounded(join(root, path), limit);
  if (bytes.length !== entry.bytes || sha256(bytes) !== entry.sha256)
    reject("WORLD_BUNDLE_CORRUPT", `file identity mismatch: ${path}`);
  return bytes;
}

async function useInventoryCopy(root, manifest, expected, use) {
  const copy = await mkdtemp(join(tmpdir(), "kosmos verified bundle "));
  try {
    const manifestBytes = await readBounded(join(root, "manifest.json"), 1 << 20);
    if (sha256(manifestBytes) !== expected)
      reject("WORLD_BUNDLE_IDENTITY_INVALID", "manifest changed before snapshot");
    await writeFile(join(copy, "manifest.json"), manifestBytes, { flag: "wx", mode: 0o400 });
    // At most one bounded file buffer is retained during copying. The private
    // tree holds at most the already admitted file count and extents.
    for (const entry of manifest.files) {
      const stat = await lstat(join(root, entry.path));
      if (!stat.isFile()) reject("WORLD_BUNDLE_INVALID", `not a regular file: ${entry.path}`);
      if (bundleFileMode(stat.mode) !== entry.mode)
        reject("WORLD_BUNDLE_CORRUPT", `file mode changed before snapshot: ${entry.path}`);
      const mode = entry.mode & 0o111 ? 0o500 : 0o400;
      const bytes = await readVerifiedFile(root, manifest, entry.path);
      const destination = join(copy, entry.path);
      await mkdir(dirname(destination), { recursive: true, mode: 0o700 });
      await writeFile(destination, bytes, { flag: "wx", mode });
      await chmod(destination, mode);
    }
    return await use(copy, manifest);
  } finally {
    await rm(copy, { recursive: true, force: true });
  }
}

/** Callback-scoped inventory snapshot; full runtime qualification is separate. */
export async function withVerifiedInventory(root, expected, use) {
  root = resolve(root);
  return useInventoryCopy(root, await verifyInventory(root, expected), expected, use);
}

const world600VerificationFiles = [
  ["runtime/bin/world.mjs", "60344c487f9e0ba9d4fbc23231a47b6b102d298f113125c4d95ecd38207a574a"],
  ["runtime/src/embedding/codec.mjs", "0d8a633733359a52ec393defdb680c7f1e041017fd46a6dfe4605d60f5c2859d"],
  ["runtime/src/embedding/errors.mjs", "7cf79f9095beab8e41b5844fc3f4c67117d3723275655837a2ac42952c2d6b3f"],
  ["runtime/src/embedding/index.mjs", "c3ae5ede1be7e56f516cbec0f176972720299d11966ed45d520fb8f2ae46a915"],
  ["runtime/src/embedding/kernel.mjs", "7f3be362b474b49c632722d2a02ae16117ffe65c83818887589cf3c56877b13d"],
  ["runtime/src/embedding/values.mjs", "1c0faa397f829cbf804d3ef3202ee338648344626c95a5c931b1e1c62f0f5e69"],
  ["runtime/src/embedding/wasm.mjs", "ac164590e77034bbafef8112bbaf34303fa8c744d306547d5afa9e53d2ca0a18"],
  ["runtime/src/embedding/wire.mjs", "3afff4d7dd778dba8b1984c735b0a630d91664c5f53ca5a15a810cf6a8d560e2"],
  ["runtime/src/node/file-input.mjs", "e0c36b83fafebc72f6d14ecff3acf2c819856b65b4432b97b5a83ab2102a624d"],
  ["runtime/src/node/runtime-bundle.mjs", "e677c7264c45019af7550baf960881ba06d7a3933c29f5fdff5a168d4022163c"],
  ["runtime/src/node/runtime-smoke.mjs", "6cc4dcf28df071ec32ec8f0234e6b1ea6e8c15f93b6eede62b35c05515357309"],
  ["runtime/src/node/runtime-profile.json", "a507e924427fd16eb5287c3c9a1f71160b8dbe41eda8458d1f2ff0dbaec18e3c"],
];

function verifySnapshot(root, expected, smoke) {
  return new Promise((resolve, reject) => {
    const worker = new Worker(new URL("./runtime-smoke.mjs", import.meta.url), {
      workerData: { root, expected, smoke }, execArgv: [],
    });
    worker.once("error", reject);
    worker.once("message", reply => {
      if (reply.error) reject(Object.assign(new Error(reply.error.message), { code: reply.error.code }));
      else resolve(reply.result);
    });
    worker.once("exit", code => reject(new Error(`historical verifier exited without a result (${code})`)));
  });
}

export async function verifyBundle(root, expected, smoke = false) {
  root = resolve(root);
  const manifest = await verifyInventory(root, expected);
  if (manifest.kernel?.abi !== 3 || manifest.packageVersion !== "6.0.0")
    reject("WORLD_BUNDLE_INCOMPATIBLE", "unsupported ABI or package");
  const digests = new Map(manifest.files.map(file => [file.path, file.sha256]));
  for (const [path, digest] of world600VerificationFiles) {
    if (digests.get(path) !== digest)
      reject("WORLD_BUNDLE_INCOMPATIBLE", `expected World 6.0.0 verification code: ${path}`);
  }
  return useInventoryCopy(root, manifest, expected, copy => verifySnapshot(copy, expected, smoke));
}
