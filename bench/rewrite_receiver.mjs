const port = typeof process === "object" && process.versions?.node
  ? (await import("node:worker_threads")).parentPort : globalThis;
const records = [];
port.addEventListener("message", ({ data }) => {
  if (data === "ready") {
    port.postMessage("ready");
  } else if (data === "collect") {
    const batch = records.splice(0);
    port.postMessage(batch, batch.map(record => record.buffer));
  } else if (data instanceof Uint8Array && data.byteLength > 0) {
    records.push(data);
    port.postMessage(records.length);
  } else {
    throw new TypeError("expected a transferred certification record");
  }
});
port.start?.();
