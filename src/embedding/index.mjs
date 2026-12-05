// Byte-only public entry point. This module also loads in a browser Worker.
export const packageVersion = "10.0.0";
export { Kernel } from "./kernel.mjs";
export { RuntimeHost } from "./runtime-host.mjs";
export { encodeInput, decodeOutcome, decodeRequest, encodeResult, validateValue, recordContract, decodeVerdict } from "./codec.mjs";
export { inspectKernelWasm } from "./wasm.mjs";
