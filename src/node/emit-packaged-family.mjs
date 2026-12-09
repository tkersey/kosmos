import { createHash } from "node:crypto";
import { readFile } from "node:fs/promises";
import { Reader, UTF8 } from "../embedding/wire.mjs";

const [kernel, artifact] = await Promise.all(process.argv.slice(2).map(path => readFile(path)));
const manifest = new Reader(artifact);
if (UTF8.decode(manifest.field()) !== "kosmos.semantic-artifact/2")
  throw new Error("expected a packaged build root");
manifest.take(32);
const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
console.log(JSON.stringify({
  kernel: sha256(kernel),
  artifact: sha256(artifact),
  source: Buffer.from(manifest.take(32)).toString("hex"),
}));
