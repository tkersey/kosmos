import { RuntimeHost } from "/src/embedding/index.mjs";

async function createHost() {
  const family = await (await fetch("/runtime-family.json")).json();
  const bytes = new Uint8Array(await (await fetch("/kernel.wasm")).arrayBuffer());
  return RuntimeHost.create({
    kernel: { bytes, sha256: family.kernel }, owner: 5n,
    limits: { input: 2 << 20, working: 128 << 20, output: 2 << 20 },
    approve: ({ guestSha256 }) => guestSha256 === family.guest ? family.runtime : undefined,
  });
}
const host = createHost();
self.onmessage = async ({ data }) => {
  try {
    self.postMessage({ value: await (await host).handle(data) });
  } catch (error) {
    self.postMessage({ error: error.code ?? error.message });
  }
};
