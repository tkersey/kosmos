import { decodeOutcome } from "../../src/embedding/index.mjs";

export function typingCases(records) {
  const view = new DataView(records.buffer, records.byteOffset, records.byteLength);
  let offset = 0;
  const take = () => {
    const length = view.getUint32(offset, true);
    offset += 4;
    if (offset + length > records.length) throw new Error("truncated typing case");
    return records.subarray(offset, offset += length);
  };
  const cases = [];
  let image;
  while (offset < records.length) {
    const tag = records[offset++];
    if (tag === 0) { image = take(); continue; }
    if (tag !== 1 || !image) throw new Error("invalid typing case record");
    const initialArgs = take();
    const failed = records[offset++] === 1;
    cases.push({ image, initialArgs, failed, expected: take() });
  }
  return cases;
}

const equal = (left, right) => left.length === right.length && left.every((byte, index) => byte === right[index]);

export async function runTypingCases(host, cases, observe = async () => {}) {
  const counts = { typings: 0, completed: 0, failed: 0, mismatched: 0 };
  let image, prepared;
  for (const testCase of cases) {
    if (testCase.image !== image) {
      if (prepared) host.releasePrepared(prepared);
      image = testCase.image;
      prepared = host.prepare(image);
      counts.typings++;
    }
    const session = host.start(prepared, testCase.initialArgs);
    const bytes = host.drive(session);
    host.close(session);
    const outcome = decodeOutcome(bytes);
    const kind = testCase.failed ? "failed" : "completed";
    if (outcome.kind !== kind || !equal(outcome.value, testCase.expected)) counts.mismatched++;
    else counts[kind]++;
    await observe(testCase, bytes);
  }
  if (prepared) host.releasePrepared(prepared);
  return counts;
}
