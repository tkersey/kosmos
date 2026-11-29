import {
  createHash, createPrivateKey, createPublicKey, generateKeyPairSync, randomUUID, sign, verify,
} from "node:crypto";
import { constants } from "node:fs";
import { lstat, link, mkdir, open, unlink } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { Kernel, decodeOutcome } from "../embedding/index.mjs";
import { assertKernelByteLength } from "../embedding/wasm.mjs";
import { Reader, body } from "../embedding/wire.mjs";
import { readRegularFile } from "./file-input.mjs";

const format = "kosmos.cli-checkpoint/1";
const hash = (...parts) => parts.reduce((h, part) => h.update(part), createHash("sha256")).digest("hex");
const issuerDirectory = () => join(homedir(), ".kosmos-checkpoint-issuer");
const issuerPath = () => join(issuerDirectory(), "checkpoint-issuer.pk8");

function bounded(length) {
  if (length > 4096n) throw new Error("checkpoint record too large");
}

function inputBinding(input) {
  const reader = new Reader(body("ABL_PKI3", input));
  const guest = hash("boundary.program/v3\0", reader.field());
  switch (reader.natural()) {
    case 0n: return { guest, state: null };
    case 1n: return { guest, state: reader.field() };
    default: throw new Error("invalid invocation state tag");
  }
}

async function installedFamily(kernelBytes) {
  const url = new URL("./packaged-family.json", import.meta.url);
  const family = JSON.parse(await readRegularFile(url, bounded));
  if (family.kernel !== hash(kernelBytes) || ![family.artifact, family.source].every(
    digest => typeof digest === "string" && /^[0-9a-f]{64}$/.test(digest)))
    throw new Error("kernel does not match the installed checkpoint family");
  return family;
}

async function syncDirectory(path) {
  const directory = await open(path, constants.O_RDONLY | constants.O_DIRECTORY);
  try { await directory.sync(); } finally { await directory.close(); }
}

async function ensureIssuerDirectory(create) {
  const path = issuerDirectory();
  if (create) {
    try { await mkdir(path, { mode: 0o700 }); }
    catch (error) { if (error.code !== "EEXIST") throw error; }
  }
  const stat = await lstat(path);
  if (!stat.isDirectory() || stat.uid !== process.getuid() || (stat.mode & 0o077))
    throw new Error("checkpoint issuer directory must be private");
}

async function readIssuer() {
  const handle = await open(issuerPath(), constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const stat = await handle.stat();
    if (!stat.isFile() || stat.uid !== process.getuid() || (stat.mode & 0o077) || stat.size !== 48)
      throw new Error("invalid private checkpoint issuer");
    const key = createPrivateKey({ key: await handle.readFile(), format: "der", type: "pkcs8" });
    if (key.asymmetricKeyType !== "ed25519") throw new Error("invalid checkpoint issuer key type");
    return key;
  } finally { await handle.close(); }
}

async function issuer(create) {
  await ensureIssuerDirectory(create);
  try { return await readIssuer(); }
  catch (error) { if (!create || error.code !== "ENOENT") throw error; }
  const temporary = join(issuerDirectory(), randomUUID());
  const file = await open(temporary, "wx", 0o600);
  try {
    try {
      const { privateKey } = generateKeyPairSync("ed25519");
      await file.writeFile(privateKey.export({ format: "der", type: "pkcs8" }));
      await file.sync();
    } finally { await file.close(); }
    try { await link(temporary, issuerPath()); }
    catch (error) { if (error.code !== "EEXIST") throw error; }
  } finally { await unlink(temporary); }
  return readIssuer();
}

function keyId(key) {
  return hash(createPublicKey(key).export({ type: "spki", format: "der" }));
}

async function verifyCompanion(path, family, input) {
  const envelope = await readRegularFile(path, bounded);
  const { record, signature } = JSON.parse(envelope);
  if (typeof signature !== "string" || !/^[0-9a-f]{128}$/.test(signature) ||
    !envelope.equals(Buffer.from(JSON.stringify({ record, signature }))))
    throw new Error("invalid checkpoint proof encoding");
  const key = await issuer(false);
  if (!verify(null, Buffer.from(JSON.stringify(record)), createPublicKey(key),
    Buffer.from(signature, "hex")) || record.format !== format || record.issuer !== keyId(key) ||
    record.artifact !== family.artifact || record.source !== family.source ||
    record.guest !== input.guest || record.checkpoint !== hash(input.state) ||
    record.length !== input.state.length)
    throw new Error("checkpoint proof does not match the issuer, family, guest or checkpoint");
}

async function issueCompanion(path, family, guest, state) {
  const file = await open(path, "wx", 0o600);
  try {
    const key = await issuer(true);
    await syncDirectory(issuerDirectory());
    await syncDirectory(dirname(issuerDirectory()));
    const record = {
      format, issuer: keyId(key), occurrence: randomUUID(), kernel: family.kernel,
      artifact: family.artifact, source: family.source, guest, length: state.length, checkpoint: hash(state),
    };
    const signature = sign(null, Buffer.from(JSON.stringify(record)), key).toString("hex");
    await file.writeFile(JSON.stringify({ record, signature }));
    await file.sync();
  } finally { await file.close(); }
  await syncDirectory(dirname(path));
}

export async function invoke({ inputPath, kernelPath, expectedSha256, limits, checkpointIn, checkpointOut }) {
  const input = await readRegularFile(inputPath, length => {
    if (length > (256n << 20n)) throw new RangeError("input file exceeds 256 MiB host limit");
  });
  const binding = inputBinding(input);
  if (binding.state !== null && !checkpointIn) throw new Error("state input requires --checkpoint-in");
  if (binding.state === null && checkpointIn) throw new Error("--checkpoint-in requires state input");
  const bytes = await readRegularFile(kernelPath, assertKernelByteLength);
  const family = checkpointIn || checkpointOut ? await installedFamily(bytes) : null;
  if (checkpointIn) await verifyCompanion(checkpointIn, family, binding);
  const kernel = await Kernel.create({ bytes, expectedSha256 });
  kernel.setLimits(limits);
  const output = kernel.invoke(input), { state } = decodeOutcome(output);
  if (checkpointOut) {
    if (!state) throw new Error("--checkpoint-out requires an outcome with a reusable cut");
    await issueCompanion(checkpointOut, family, binding.guest, state);
  } else if (state) {
    process.stderr.write("This cut cannot be resumed through the CLI without a checkpoint companion.\n");
  }
  return output;
}
