// Preserve independent source semantics while comparing current native/WASM bytes.
import assert from "node:assert/strict";
import { readFile as read } from "node:fs/promises";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { createHash } from "node:crypto";
import { preparedPeer } from "./prepared_peer.mjs";
import { hyperExamples, hyperAgreement } from "./hyper_agreement.mjs";
import { Kernel, encodeInput, decodeRequest, encodeResult, decodeOutcome } from "../../src/embedding/index.mjs";

const requiredExamples = ["lexical","deep","recursive","choices-all","choices-first","generator","state-local","state-shared","resource-scalar","resource-pair","answers","scoped-reader","writer-raise","scheduler","queens-dfs","queens-bfs","cell-order","nested","shallow","injection","indexed","abort-custody","unwind","reentrant","cloned","clause-abort","bounded-values","scalar-contracts","ownership","shallow-resumptions","shallow-injection","handle-operand-order","protect-operand-order","successor-state","clause-payload","yielding-cleanup","borrow-operands","cleanup-disposal","cleanup-disposal-running","cleanup-disposal-failure","cleanup-disposal-owned","product-projection","local-one-shot","local-multi-shot"];
const visitedSources = new Set(), visitedImages = new Set();
requiredExamples.push("stateful-service", "swapped-service-replies", "paired-services");
requiredExamples.push(...hyperExamples);
requiredExamples.push("integer-array-equality", "empty-integer-array-equality");
requiredExamples.push("byte-array-kinds", "byte-text-kinds");
async function readFile(file, ...options) {
  const match = String(file).match(/\/source-([^/]+)\.(json|bpi3)$/);
  if (match) (match[2] === "json" ? visitedSources : visitedImages).add(match[1]);
  return read(file, ...options);
}

const [kernelPath, nativePath, fixtures, oraclePath, group = "all"] = process.argv.slice(2);
const groups = ["first", "second", "third"];
assert(group === "all" || groups.includes(group));
const borrowCases = 53;
const groupOf = name => {
  const index = requiredExamples.indexOf(name);
  assert(index >= 0, `unaccounted source fixture: ${name}`);
  return groups[index % groups.length];
};
const inGroup = (part, name) => part === "all" || name === "borrow-operands" || groupOf(name) === part;
const caseInGroup = (part, index) => part === "all" || groups[index % groups.length] === part;
const selected = name => inGroup(group, name);
const selectedCase = index => caseInGroup(group, index);
{
  const units = part => [
    ...requiredExamples.filter(name => name !== "borrow-operands" && inGroup(part, name)),
    ...Array.from({ length: borrowCases }, (_, index) => index)
      .filter(index => caseInGroup(part, index)).map(index => `borrow-operands/${index}`),
  ];
  const partitioned = groups.flatMap(units);
  assert.equal(new Set(partitioned).size, partitioned.length, "source groups overlap");
  assert.deepEqual(partitioned.toSorted(), units("all").toSorted(), "source groups omit a fixture");
}
const selectedExamples = requiredExamples.filter(selected);
const { execute } = await import(pathToFileURL(oraclePath).href);
const { containsServiceTrace } = await import(new URL("./service_interactions.mjs", pathToFileURL(oraclePath)));
const kernel = new Uint8Array(await readFile(kernelPath));
const host = await Kernel.create({ bytes: kernel, expectedSha256: createHash("sha256").update(kernel).digest("hex") });
host.setLimits({ input: 8 << 20, working: 64 << 20, output: 8 << 20 });
const yielded = new Set();
const digest = bytes => createHash("sha256").update(bytes).digest("hex");
const peer = preparedPeer(nativePath);
let prepared, preparedImage;
let observations = 0;
const comparisonStarted = performance.now();
console.error("source agreement: native/WASM comparison started");
function prepare(image) {
  if (!preparedImage || !Buffer.from(preparedImage).equals(image)) {
    if (prepared) host.releasePrepared(prepared);
    prepared = host.prepare(image);
    preparedImage = image.slice();
  }
  return prepared;
}
async function compare(mode, input) {
  const control = input.cancel !== undefined ? "cancel_text" : input.result !== undefined ? "reply"
    : input.state && yielded.has(digest(input.state)) ? "resume_yield" : "none";
  const encoded = encodeInput({ image: input.image, initialArgs: input.initialArgs, state: input.state,
    control, value: input.cancel ?? input.result, quantum: mode === "advance" ? 1 : null });
  // The peers consume the same immutable input independently. Let the native
  // child execute while this thread evaluates WASM; compare both before the
  // next command. Every restore, checkpoint and observation remains exercised.
  const nativeResult = peer.invoke(encoded);
  let bytes;
  let session;
  try {
    // Code is immutable and admitted once per image. Mutable state is always
    // reconstructed through the public restore boundary, including when it
    // was produced by the other implementation on the preceding instruction.
    prepare(input.image);
    session = input.state ? host.restore(prepared, input.state) : host.start(prepared, input.initialArgs);
    bytes = host.drive(session, { control, value: input.cancel ?? input.result, quantum: mode === "advance" ? 1 : null, checkpoint: true });
    const result = decodeOutcome(bytes);
    if (result.state) assert.deepEqual(host.checkpoint(session, { transfer: true }), result.state);
    else host.close(session);
    session = undefined;
  }
  catch (error) {
    const reason = host.refusal();
    const native = await nativeResult;
    if (session) host.checkpoint(session, { transfer: true });
    assert.notEqual(native.status, 0);
    assert.equal(error.code, "WORLD_KERNEL_REJECTED");
    assert.ok(reason && native.stderr.toString().includes(reason), native.stderr.toString());
    throw error;
  }
  const native = await nativeResult;
  assert.equal(native.status, 0, native.stderr.toString());
  assert.deepEqual(bytes, new Uint8Array(native.stdout));
  // Alternate the actual producer whose portable State is used next.
  const selected = observations++ % 2 ? new Uint8Array(native.stdout) : bytes;
  if (observations % 2048 === 0) console.error(`source agreement: ${observations} observations in ${((performance.now() - comparisonStarted) / 1000).toFixed(1)}s`);
  const result = decodeOutcome(selected);
  if (result.kind === "yielded") yielded.add(digest(result.state));
  result.kind = result.kind[0].toUpperCase() + result.kind.slice(1);
  for (const field of ["reason", "cancellation"]) if (result[field] != null) {
    assert.equal(result[field].kind, "text");
    result[field] = result[field].value;
  }
  return { ...result, bytes: selected };
}

const cleanup = JSON.parse(await readFile(new URL("./cleanup-expectations.json", import.meta.url), "utf8"));
  {
    const word = value => Array.from({ length: 8 }, (_, i) => Number((BigInt(value) >> BigInt(8 * i)) & 255n));
    const command = (id, delta) => [0, ...word(id), ...word(delta)];
    for (const name of ["stateful-service", "swapped-service-replies", "paired-services"]) {
      if (!selected(name)) continue;
      const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
      const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
      const analysis = name === "paired-services" ? null : JSON.parse(await read(join(fixtures, `source-${name}.analysis.json`), "utf8"));
      for (const scenario of (name === "paired-services" ? ["requests"] : ["empty", "requests", "overflow", "cancelled"])) {
        const responses = name === "paired-services" ? [command(1, 1), [], [1], [], command(2, 1), [], [1], []] : scenario === "empty" ? [[1], []]
          : scenario === "cancelled" ? [command(1, 1), []]
          : scenario === "overflow" ? [command(1, 1), [], command(2, (1n << 64n) - 1n), []]
          : [command(1, 1), [], command(2, 1), [], [1], []];
        const oracle = execute(source, [], responses, scenario === "cancelled" ? [{ at: 1, reason: "stop" }] : []);
        const final = scenario === "empty" ? 0 : scenario === "requests" ? 2 : 1;
        const expectedReplies = scenario === "requests" ? 2 : scenario === "overflow" ? 1 : 0;
        for (const mode of ["run", "advance"]) {
          let step = await compare(mode, { image, initialArgs: new Uint8Array() });
          const trace = [];
          let requests = 0, replies = 0, releases = 0;
          while (["Progressed", "Yielded", "Requested"].includes(step.kind)) {
            let result, cancel;
            if (step.kind === "Yielded") {
              trace.push({ kind: "Yielded" });
              if (scenario === "cancelled") cancel = "stop";
            } else if (step.kind === "Requested") {
              const request = await decodeRequest(step.request);
              trace.push({ kind: "Requested", identity: request.semanticIdentity, payload: [...request.payload] });
              if (request.semanticIdentity === "example/service-reply") {
                const id = name === "swapped-service-replies" ? (replies + 1) ^ 3 : replies + 1;
                assert.deepEqual([...request.payload], [...word(id), ...word(name === "paired-services" ? 0 : replies)]);
                replies++;
              } else if (request.semanticIdentity === "example/service-finalize") {
                assert.deepEqual([...request.payload], word(name === "paired-services" ? 1 : final));
                releases++;
              } else assert.equal(request.semanticIdentity, "example/service-command");
              assert.ok(requests < responses.length, "unexpected extra service request");
              result = await encodeResult(step.request, Uint8Array.from(responses[requests++]));
            }
            step = await compare(mode, { image, state: step.state, result, cancel });
          }
          assert.equal(step.kind, oracle.kind);
          if (step.value !== undefined) assert.deepEqual([...step.value], oracle.value);
          assert.deepEqual(trace, oracle.trace);
          if (analysis) assert.ok(containsServiceTrace(analysis, trace, responses), "native/WASM trace absent from interaction abstraction");
          assert.equal(replies, expectedReplies);
          assert.equal(releases, name === "paired-services" ? 2 : 1);
          if (scenario === "cancelled") assert.equal(step.reason, "stop");
        }
      }
    }
  }
  for (const { name, expected } of cleanup.entries) {
    if (!selected(name)) continue;
    const source = await readFile(join(fixtures, `source-${name}.json`));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    assert.deepEqual(execute(JSON.parse(source), []), expected);
    const checkTerminal = (result) => {
      assert.equal(result.kind, expected.kind, name);
      assert.deepEqual(Array.from(result.value), expected.value, name);
      if (result.kind === "Failed") assert.deepEqual(result.cleanupFailures, [], name);
    };
    const states = [];
    for (const mode of ["run", "advance"]) {
      let result = await compare(mode, { image, initialArgs: new Uint8Array() });
      let yielded = 0, count = 0;
      while (result.kind === "Progressed" || result.kind === "Yielded") {
        assert.ok(count++ < 1000, `${name}: inconclusive test transition limit`);
        if (mode === "advance") states.push(result.state);
        if (result.kind === "Yielded") {
          yielded++;
          assert.equal(name, "cleanup-disposal-failure");
          let cancelled = await compare("advance", { image, state: result.state, cancel: "stop" });
          if (cancelled.kind === "Progressed" || cancelled.kind === "Yielded")
            cancelled = await compare("run", { image, state: cancelled.state, cancel: "later" });
          // Cancellation during an existing failure records its reason but keeps
          // this already-observed yield parked; PKI3 resumes it explicitly.
          if (cancelled.kind === "Yielded")
            cancelled = await compare("run", { image, state: cancelled.state });
          assert.equal(cancelled.kind, "Failed");
          assert.deepEqual(Array.from(cancelled.value), []);
          assert.deepEqual(cancelled.cleanupFailures, []);
          assert.equal(cancelled.cancellation, "stop");
        }
        result = await compare(mode, { image, state: result.state });
      }
      assert.equal(yielded, name === "cleanup-disposal-failure" ? 1 : 0);
      checkTerminal(result);
    }
    if (name === "cleanup-disposal" || name === "cleanup-disposal-owned") {
      assert.ok(states.length > 20, "disposal cancellation frontiers missing");
      for (const state of states) {
        const cancelled = await compare("run", { image, state, cancel: "stop" });
        assert.equal(cancelled.kind, "Cancelled");
        assert.equal(cancelled.reason, "stop");
        assert.deepEqual(cancelled.cleanupFailures, []);
      }
    }
  }
  if (selected("borrow-operands")) {
    const source = JSON.parse(await readFile(join(fixtures, "source-borrow-operands.json"), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, "source-borrow-operands.bpi3")));
    for (let index = 0; index < borrowCases; index++) {
      if (!selectedCase(index)) continue;
      const oracle = execute(source, [index], index >= 32 ? [[], []] : []);
      const populated = index % 2 === 1, owned = index >= 12;
      const kind = owned || !populated ? "Failed" : "Completed";
      const value = Uint8Array.of(index >= 20 ? 8 : owned ? (populated ? 8 : 9) : (populated ? 7 : 8), 0, 0, 0, 0, 0, 0, 0);
      assert.equal(oracle.kind, kind);
      assert.deepEqual(Uint8Array.from(oracle.value), value);
      for (const mode of ["advance", "run"]) {
        const trace = [];
        let step = await compare(mode, { image, initialArgs: Uint8Array.of(index) });
        let transitions = 0;
        while (["Progressed", "Yielded", "Requested"].includes(step.kind)) {
          assert.ok(transitions++ < 1024, `operand ${index}: current instruction horizon exceeded`);
          if (step.kind === "Yielded") trace.push({ kind: "Yielded" });
          let response;
          if (step.kind === "Requested") {
            const request = await decodeRequest(step.request);
            trace.push({ kind: "Requested", identity: request.semanticIdentity, payload: [...request.payload] });
            response = await encodeResult(step.request, new Uint8Array());
          }
          step = await compare(mode, { image, state: step.state, result: response });
        }
        assert.equal(step.kind, kind);
        assert.deepEqual(step.value, value);
        const expectedTrace = kind === "Failed" && index < 42 ? [{ kind: "Yielded" }] : [];
        if (index >= 32) {
          const operandFailureOrder = [
            [1, 2], [2, 1], [1, 2], [1, 2], [2, 1], [1, 2],
            [1, 2], [2, 1], [2, 1], [2, 1], [1, 2],
          ];
          const order = index >= 42 ? operandFailureOrder[index - 42]
            : index === 33 || index === 35 || index >= 36 ? [2, 1] : [1, 2];
          for (const label of order) {
            expectedTrace.push({ kind: "Requested", identity: "custody/release", payload: [label, 0, 0, 0, 0, 0, 0, 0] });
          }
        }
        assert.deepEqual(trace, expectedTrace);
        assert.deepEqual(trace, oracle.trace);
      }
    }
  }
  for (const name of ["integer-array-equality", "empty-integer-array-equality"]) {
    if (!selected(name)) continue;
    const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    const left = Uint8Array.from({ length: 24 }, (_, i) => 255 - i);
    const unequal = left.slice();
    unequal[23] ^= 128;
    const cases = name === "empty-integer-array-equality" ? [[[], 1]] : [
      [[...left, ...left], 1], [[...left, ...unequal], 0],
    ];
    for (const [input, expected] of cases) {
      assert.deepEqual(execute(source, input), { kind: "Completed", value: [expected], trace: [] });
      const initialArgs = Uint8Array.from(input);
      const afterEqual = await compare("advance", { image, initialArgs });
      assert.equal(afterEqual.kind, "Progressed");
      const afterReturn = await compare("advance", { image, state: afterEqual.state });
      assert.equal(afterReturn.kind, "Completed");
      assert.deepEqual(afterReturn.value, Uint8Array.of(expected));
      assert.deepEqual((await compare("run", { image, initialArgs })).bytes, afterReturn.bytes);
    }
  }
  {
    const word = value => Array.from({ length: 8 }, (_, i) => Number((BigInt(value) >> BigInt(8 * i)) & 255n));
    const sized = data => [data.length, ...data];
    const completed = value => ({ kind: "Completed", value, trace: [] });
    const failed = value => ({ kind: "Failed", value: [value], trace: [], cleanupFailures: [] });
    const abcd = [0x61, 0x62, 0x63, 0x64], emoji = [0xf0, 0x9f, 0x98, 0x80, 0x61];
    const kinds = [["byte-array-kinds", data => data, [
      [abcd, 0, 4, completed(abcd)],
      [emoji.slice(0, 4), 0, 4, completed(emoji.slice(0, 4))],
      [[0xc3, 0xa9, 0xe2, 0x82], 0, 4, failed(5)],
      [[0xed, 0xa0, 0x80, 0x61], 0, 4, failed(5)],
      [[0xc0, 0x80, 0x61, 0x62], 0, 4, failed(5)],
      [abcd, 0, 3, failed(1)], [abcd, 1, 4, failed(1)], [abcd, 3, 2, failed(1)], [abcd, 0, 5, failed(1)],
    ]], ["byte-text-kinds", sized, [
      [[0x61, 0xc3, 0xa9], 0, 3, completed(sized([0x61, 0xc3, 0xa9]))],
      [emoji, 0, 4, completed(sized(emoji.slice(0, 4)))],
      [emoji, 0, 5, failed(3)],
      [[], 0, 0, completed(sized([]))],
      [[0x61, 0xc3, 0xa9], 0, 2, failed(2)],
      [[0xed, 0xa0, 0x80], 0, 3, failed(2)],
      [[0xc0, 0x80], 0, 2, failed(2)],
      [[0xf4, 0x90, 0x80, 0x80], 0, 4, failed(2)],
      [[0x61], 2, 1, failed(1)], [[0x61], 0, 2, failed(1)],
    ]]];
    for (const [name, encode, cases] of kinds) {
      if (!selected(name)) continue;
      const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
      const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
      for (const [data, start, end, expected] of cases) {
        const input = [...encode(data), ...word(start), ...word(end)];
        assert.deepEqual(execute(source, input), expected, `${name} oracle ${data} ${start} ${end}`);
        const initialArgs = Uint8Array.from(input);
        const run = await compare("run", { image, initialArgs });
        assert.equal(run.kind, expected.kind, `${name} ${data} ${start} ${end}`);
        assert.deepEqual(run.value, Uint8Array.from(expected.value));
        let step = await compare("advance", { image, initialArgs });
        while (step.kind === "Progressed") step = await compare("advance", { image, state: step.state });
        assert.deepEqual(step.bytes, run.bytes);
      }
    }
  }
  if (selected("scalar-contracts")) {
    const source = JSON.parse(await readFile(join(fixtures, "source-scalar-contracts.json"), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, "source-scalar-contracts.bpi3")));
    for (let index = 0; index < 19; index++) {
      const oracle = execute(source, [index]);
      const result = await compare("run", { image, initialArgs: Uint8Array.of(index) });
      assert.equal(result.kind, oracle.kind, `scalar-contracts ${index}`);
      assert.deepEqual(result.value, Uint8Array.from(oracle.value), `scalar-contracts ${index}`);
      let step = await compare("advance", { image, initialArgs: Uint8Array.of(index) });
      while (step.kind === "Progressed") step = await compare("advance", { image, state: step.state });
      assert.deepEqual(step.bytes, result.bytes);
    }
  }
  for (const [name, initial] of [["lexical", [40, 0, 0, 0, 0, 0, 0, 0]], ["deep", []], ["recursive", [16, 39, 0, 0, 0, 0, 0, 0]], ["choices-all", []], ["choices-first", []], ["state-local", []], ["state-shared", []], ["answers", []], ["writer-raise", []], ["cell-order", []], ["nested", []], ["shallow", [0]], ["shallow", [1]], ["injection", [0]], ["injection", [1]], ["abort-custody", [1]], ["bounded-values", []], ["shallow-resumptions", []], ["shallow-injection", [0]], ["shallow-injection", [1]], ["handle-operand-order", []], ["protect-operand-order", []], ["product-projection", [0]], ["product-projection", [1]]]) {
    if (!selected(name)) continue;
    const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    const oracle = execute(source, initial);
    const result = await compare("run", { image, initialArgs: Uint8Array.from(initial) });
    assert.equal(result.kind, oracle.kind);
    assert.deepEqual(result.value, Uint8Array.from(oracle.value));
    assert.deepEqual(oracle.trace, []);
    if (name !== "recursive") {
      let step = await compare("advance", { image, initialArgs: Uint8Array.from(initial) });
      while (step.kind === "Progressed") step = await compare("advance", { image, state: step.state });
      assert.deepEqual(step.bytes, result.bytes);
    }
  }
  for (const name of ["generator", "scheduler", "reentrant", "cloned", "ownership", "successor-state", "clause-payload"]) {
    if (!selected(name)) continue;
    const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    const oracle = execute(source, [], name === "generator" ? [[]] : []);
    for (const mode of ["advance", "run"]) {
      const trace = [];
      let step = await compare(mode, { image, initialArgs: new Uint8Array() });
      while (step.kind !== "Completed") {
        let result;
        if (step.kind === "Yielded") trace.push({ kind: step.kind });
        else if (step.kind === "Requested") {
          const request = await decodeRequest(step.request);
          trace.push({ kind: step.kind, identity: request.semanticIdentity, payload: [...request.payload] });
          result = await encodeResult(step.request, new Uint8Array());
        } else assert.equal(step.kind, "Progressed");
        step = await compare(mode, { image, state: step.state, result });
      }
      assert.deepEqual(step.value, Uint8Array.from(oracle.value));
      assert.deepEqual(trace, oracle.trace);
    }
  }
  for (const name of ["resource-scalar", "resource-pair", "scoped-reader", "indexed", "abort-custody", "clause-abort"]) {
    if (!selected(name)) continue;
    const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    const responses = name === "scoped-reader" ? [[], [], []] : name === "indexed" ? [[37, 0, 0, 0, 0, 0, 0, 0], [1]] : name === "abort-custody" || name === "clause-abort" ? [[]] : [[41, 0, 0, 0, 0, 0, 0, 0], [], []];
    const initialArgs = Uint8Array.from(name === "abort-custody" ? [0] : []);
    const oracle = execute(source, [...initialArgs], responses);
    for (const mode of ["advance", "run"]) {
      const trace = [];
      let step = await compare(mode, { image, initialArgs });
      while (step.kind !== "Completed" && step.kind !== "Failed") {
        let result;
        if (step.kind === "Requested") {
          const request = await decodeRequest(step.request);
          result = await encodeResult(step.request, Uint8Array.from(responses[trace.length]));
          trace.push({ kind: step.kind, identity: request.semanticIdentity, payload: [...request.payload] });
        } else assert.equal(step.kind, "Progressed");
        step = await compare(mode, { image, state: step.state, result });
      }
      assert.equal(step.kind, oracle.kind);
      assert.deepEqual(step.value, Uint8Array.from(oracle.value));
      assert.deepEqual(trace, oracle.trace);
    }
  }
  for (const name of ["queens-dfs", "queens-bfs"]) {
    if (!selected(name)) continue;
    const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    const responses = [[201, 0, 0, 0, 0, 0, 0, 0], [], [], [202, 0, 0, 0, 0, 0, 0, 0], [], []];
    const oracle = execute(source, [], responses);
    const trace = [];
    let step = await compare("run", { image, initialArgs: new Uint8Array() });
    let requests = 0;
    while (step.kind !== "Completed") {
      let result;
      if (step.kind === "Yielded") trace.push({ kind: step.kind });
      else {
        assert.equal(step.kind, "Requested");
        const request = await decodeRequest(step.request);
        trace.push({ kind: step.kind, identity: request.semanticIdentity, payload: [...request.payload] });
        result = await encodeResult(step.request, Uint8Array.from(responses[requests++]));
      }
      // Every checkpoint crosses a fresh engine. Compare one bounded transition
      // and then the public run boundary from that exact successor in both engines.
      step = await compare("advance", { image, state: step.state, result });
      if (step.kind === "Progressed") step = await compare("run", { image, state: step.state });
    }
    assert.equal(requests, 6);
    assert.deepEqual(step.value, Uint8Array.from(oracle.value));
    assert.deepEqual(trace, oracle.trace);
  }
  for (const name of ["resource-scalar", "resource-pair"]) for (const duringCleanup of [false, true]) {
    if (!selected(name)) continue;
    const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
    const controls = duringCleanup ? [{ at: 2, reason: "stop" }, { at: 2, reason: "later" }] : [{ at: 1, reason: "stop" }, { at: 2, reason: "later" }];
    const number = [41, 0, 0, 0, 0, 0, 0, 0];
    const oracle = execute(source, [], duringCleanup ? [number, [], []] : [number, []], controls);
    const trace = [];
    const observe = async (step) => {
      assert.equal(step.kind, "Requested");
      const request = await decodeRequest(step.request);
      trace.push({ kind: "Requested", identity: request.semanticIdentity, payload: [...request.payload] });
    };
    let step = await compare("run", { image, initialArgs: new Uint8Array() });
    await observe(step);
    step = await compare("run", { image, state: step.state, result: await encodeResult(step.request, Uint8Array.from(number)) });
    await observe(step);
    step = duringCleanup
      ? await compare("run", { image, state: step.state, result: await encodeResult(step.request, new Uint8Array()) })
      : await compare("run", { image, state: step.state, cancel: "stop" });
    await observe(step);
    const obtained = await encodeResult(step.request, new Uint8Array());
    const oldRequest = await decodeRequest(step.request);
    const rebound = await compare("run", { image, state: step.state, cancel: duringCleanup ? "stop" : "later" });
    const newRequest = await decodeRequest(rebound.request);
    assert.deepEqual(newRequest.payload, oldRequest.payload);
    assert.deepEqual(newRequest.resumeSchema, oldRequest.resumeSchema);
    if (duringCleanup) {
      assert.notDeepEqual(newRequest.requestIdentity, oldRequest.requestIdentity);
      await assert.rejects(compare("run", { image, state: rebound.state, result: obtained }), error => error.details?.diagnostic === "InvalidInput");
    } else assert.deepEqual(rebound.bytes, step.bytes);
    const repeated = await compare("run", { image, state: rebound.state, cancel: "later" });
    assert.deepEqual(repeated.bytes, rebound.bytes);
    step = await compare("run", { image, state: repeated.state, result: await encodeResult(repeated.request, new Uint8Array()) });
    assert.equal(step.kind, oracle.kind);
    assert.equal(step.reason, oracle.reason);
    assert.deepEqual(step.cleanupFailures.map((bytes) => [...bytes]), oracle.cleanupFailures);
    assert.deepEqual(trace, oracle.trace);
  }
  for (const primary of [0, 1]) for (const cancel of [false, true]) {
    if (!selected("unwind")) continue;
    const source = JSON.parse(await readFile(join(fixtures, "source-unwind.json"), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, "source-unwind.bpi3")));
    const oracle = execute(source, [primary], [[], []], cancel ? [{ at: 0, reason: "stop" }, { at: 0, reason: "later" }] : []);
    const trace = [];
    let step = await compare("run", { image, initialArgs: Uint8Array.of(primary) });
    while (step.kind === "Requested") {
      const request = await decodeRequest(step.request);
      trace.push({ kind: "Requested", identity: request.semanticIdentity, payload: [...request.payload] });
      if (cancel && trace.length === 1) {
        const obtained = await encodeResult(step.request, new Uint8Array());
        step = await compare("run", { image, state: step.state, cancel: "stop" });
        await assert.rejects(compare("run", { image, state: step.state, result: obtained }), error => error.details?.diagnostic === "InvalidInput");
        const repeated = await compare("run", { image, state: step.state, cancel: "later" });
        assert.deepEqual(repeated.bytes, step.bytes);
        step = repeated;
      }
      step = await compare("run", { image, state: step.state, result: await encodeResult(step.request, new Uint8Array()) });
    }
    assert.equal(step.kind, oracle.kind);
    assert.deepEqual(step.value, Uint8Array.from(oracle.value));
    assert.deepEqual(step.cleanupFailures.map((bytes) => [...bytes]), oracle.cleanupFailures);
    assert.equal(step.cancellation, oracle.cancellation ?? null);
    assert.deepEqual(trace, oracle.trace);
  }
  for (const primary of [0, 1]) for (const cancel of [false, true]) {
    if (!selected("yielding-cleanup")) continue;
    const source = JSON.parse(await readFile(join(fixtures, "source-yielding-cleanup.json"), "utf8"));
    const image = new Uint8Array(await readFile(join(fixtures, "source-yielding-cleanup.bpi3")));
    const oracle = execute(source, [primary], [[], []], cancel ? [{ at: 0, reason: "stop" }, { at: 2, reason: "later" }] : []);
    for (const mode of ["advance", "run"]) {
      const trace = [];
      let yields = 0, requests = 0, transitions = 0;
      let step = await compare(mode, { image, initialArgs: Uint8Array.of(primary) });
      while (step.kind !== "Failed") {
        assert.ok(transitions++ < 1000, "finite cleanup fixture exceeded its test horizon");
        const input = { image, state: step.state };
        if (step.kind === "Yielded") {
          trace.push({ kind: "Yielded" });
          if (cancel) input.cancel = yields === 0 ? "stop" : "later";
          yields++;
        } else if (step.kind === "Requested") {
          const request = await decodeRequest(step.request);
          trace.push({ kind: "Requested", identity: request.semanticIdentity, payload: [...request.payload] });
          input.result = await encodeResult(step.request, new Uint8Array());
          requests++;
        } else assert.equal(step.kind, "Progressed");
        step = await compare(mode, input);
        if (input.cancel !== undefined && step.kind === "Yielded")
          step = await compare(mode, { image, state: step.state });
      }
      assert.equal(yields, 2); assert.equal(requests, 2);
      assert.equal(step.kind, oracle.kind);
      assert.deepEqual(step.value, Uint8Array.from(oracle.value));
      assert.deepEqual(step.cleanupFailures.map(bytes => [...bytes]), oracle.cleanupFailures);
      assert.equal(step.cancellation, oracle.cancellation ?? null);
      assert.deepEqual(trace, oracle.trace);
    }
  }
for (const [name, expected, branches] of [["local-one-shot", 15, [15]], ["local-multi-shot", 32, [15, 17]]]) {
  if (!selected(name)) continue;
  const source = JSON.parse(await readFile(join(fixtures, `source-${name}.json`), "utf8"));
  const image = new Uint8Array(await readFile(join(fixtures, `source-${name}.bpi3`)));
  const scalar = n => [n, 0, 0, 0, 0, 0, 0, 0];
  const oracle = execute(source, [], [scalar(10), ...branches.map(() => [])]);
  const expectedTrace = [{ kind: "Requested", identity: "local/producer", payload: [] },
    ...branches.flatMap(n => [{ kind: "Yielded" }, { kind: "Requested", identity: "local/branch", payload: scalar(n) }])];
  assert.deepEqual(oracle, { kind: "Completed", value: scalar(expected), trace: expectedTrace });
  for (const mode of ["run", "advance"]) {
    const trace = [], frontiers = [];
    let step = await compare(mode, { image, initialArgs: new Uint8Array() });
    while (step.kind !== "Completed") {
      assert.ok(frontiers.length < 256, `${name}: inconclusive transition horizon`);
      frontiers.push(step.state);
      let response;
      if (step.kind === "Yielded") trace.push({ kind: "Yielded" });
      else if (step.kind === "Requested") {
        const request = await decodeRequest(step.request);
        trace.push({ kind: "Requested", identity: request.semanticIdentity, payload: [...request.payload] });
        response = await encodeResult(step.request, Uint8Array.from(request.semanticIdentity === "local/producer" ? scalar(10) : []));
      } else assert.equal(step.kind, "Progressed");
      step = await compare(mode, { image, state: step.state, result: response });
    }
    assert.deepEqual([...step.value], scalar(expected));
    assert.deepEqual(trace, expectedTrace);
    // Every portable frontier is restored by both runtimes before cancellation,
    // including captured tokens and each active multi-shot branch.
    for (const state of frontiers) {
      const cancelled = await compare("run", { image, state, cancel: "stop" });
      assert.equal(cancelled.kind, "Cancelled");
      assert.equal(cancelled.reason, "stop");
      assert.deepEqual(cancelled.cleanupFailures, []);
    }
  }
}
await hyperAgreement({ fixtures, readFile, selected, compare, execute, host, prepare });
assert.deepEqual([...visitedSources].sort(), selectedExamples.toSorted());
assert.deepEqual([...visitedImages].sort(), selectedExamples.toSorted());
if (prepared) host.releasePrepared(prepared);
await peer.close();
console.log(JSON.stringify({ check: "current source oracle/native/WASM agreement", group, fixtures: selectedExamples.length, observations }));
