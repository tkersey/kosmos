import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { parentPort, workerData } from "node:worker_threads";

async function verify({ root, expected, smoke }) {
  const moduleURL = name => pathToFileURL(join(root, "runtime/src/node", name)).href;
  const { verifyBundle } = await import(moduleURL("runtime-bundle.mjs"));
  const result = await verifyBundle(root, expected);
  if (smoke) {
    const { runSmoke } = await import(moduleURL("runtime-smoke.mjs"));
    await runSmoke(root, result.kernelSha256);
  }
  return { ...result, smoke };
}

if (import.meta.main && parentPort) {
  try {
    parentPort.postMessage({ result: await verify(workerData) });
  } catch (error) {
    parentPort.postMessage({ error: { message: error.message, code: error.code } });
  }
}
