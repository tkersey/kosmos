import { RuntimeHost } from "../../src/embedding/index.mjs";

async function createHost(configuration, post) {
  const { kernel, family } = await configuration;
  return RuntimeHost.create({
    kernel, owner: 5n,
    limits: { input: 2 << 20, working: 128 << 20, output: 2 << 20 },
    approve: ({ guestSha256 }) => family.approvals[guestSha256],
    capture: () => true,
    sink(evidence) {
      post({ evidence }, [evidence.record.buffer]);
      if (evidence.record.byteLength !== 0) throw new Error("Worker retained the transferred evidence");
    },
  });
}

function serve(configuration, listen, post) {
  const ready = createHost(configuration, post);
  listen(async request => {
    try {
      const host = await ready;
      const value = await host.handle(request);
      const usage = request.op === "close" || request.op === "prepare" ? host.usage() : undefined;
      post({ value, usage });
    } catch (error) {
      post({ error: error.code ?? error.message, details: error.details });
    }
  });
}

async function browserConfiguration() {
  const family = await (await fetch("/runtime-family.json")).json();
  const bytes = new Uint8Array(await (await fetch("/kernel.wasm")).arrayBuffer());
  return { kernel: { bytes, sha256: family.kernel }, family };
}

if (typeof self === "undefined") {
  const { parentPort, workerData } = await import("node:worker_threads");
  serve(workerData, listen => parentPort.on("message", listen), parentPort.postMessage.bind(parentPort));
} else {
  serve(browserConfiguration(), listen => { self.onmessage = ({ data }) => listen(data); },
    self.postMessage.bind(self));
}
