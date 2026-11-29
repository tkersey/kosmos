#!/usr/bin/env node
import { packageVersion } from "../src/embedding/index.mjs";
import { invoke } from "../src/node/checkpoint-companion.mjs";
import runtimeProfile from "../src/node/runtime-profile.json" with { type: "json" };

async function main(args) {
  if (args[0] === "runtime") {
    const { runtimeCommand } = await import("../src/node/runtime-command.mjs");
    console.log(JSON.stringify(await runtimeCommand(args.slice(1)), null, 2));
    return;
  }
  if (args.length === 1 && args[0] === "--version") { console.log(packageVersion); return; }
  if (args.length === 1 && args[0] === "--help") {
    console.log("kosmos runtime acquire --archive FILE --archive-sha256 HEX --manifest-sha256 HEX --output NEW_BUNDLE\nkosmos runtime verify --root BUNDLE --manifest-sha256 HEX [--smoke]");
    console.log(`Usage: kosmos invoke --kernel FILE --sha256 HEX --input PKI3 [--checkpoint-in FILE] [--checkpoint-out NEW_FILE] [--input-budget N --working-budget N --output-budget N]\nWrites canonical PKO3 bytes to stdout. Budgets are bytes; defaults are ${runtimeProfile.defaults.input}/${runtimeProfile.defaults.working}/${runtimeProfile.defaults.output}.`);
    return;
  }
  if (args.shift() !== "invoke") throw new Error("expected invoke, --help or --version");
  const allowed = new Set(["--kernel", "--sha256", "--input", "--checkpoint-in", "--checkpoint-out", "--input-budget", "--working-budget", "--output-budget"]);
  const options = new Map();
  while (args.length) {
    const flag = args.shift(), value = args.shift();
    if (!allowed.has(flag) || options.has(flag) || !value || value.startsWith("--")) throw new Error(`invalid option ${flag}`);
    options.set(flag, value);
  }
  for (const required of ["--kernel", "--sha256", "--input"]) if (!options.has(required)) throw new Error(`missing ${required}`);
  const limits = Object.fromEntries(Object.entries(runtimeProfile.defaults).map(([name, value]) => [name, BigInt(value)]));
  for (const name of Object.keys(limits)) if (options.has(`--${name}-budget`)) {
    const value = options.get(`--${name}-budget`);
    if (!/^(0|[1-9][0-9]*)$/.test(value) || BigInt(value) >= 1n << 64n) throw new Error(`invalid ${name} budget`);
    limits[name] = BigInt(value);
  }
  process.stdout.write(await invoke({
    inputPath: options.get("--input"), kernelPath: options.get("--kernel"), expectedSha256: options.get("--sha256"), limits,
    checkpointIn: options.get("--checkpoint-in"), checkpointOut: options.get("--checkpoint-out"),
  }));
}
try { await main(process.argv.slice(2)); }
catch (error) {
  process.stderr.write(`${error.code ?? "WORLD_REJECTED"}: ${error.message}\n`);
  process.exitCode = 1;
}
