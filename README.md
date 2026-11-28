# Kosmos 9

Formerly World; see the [rename notes](docs/rename.md).

Kosmos executes complete Horos programs, native or as import-free wasm32. Its
reference realization is a Horos-authored semantic core on a first-order base;
the default direct realization executes the same programs natively with the same
canonical checkpoints, outcomes, requests and guest work, and qualification runs
both in lockstep. The direct realization is pinned to the packaged core it was
qualified against; every other interpreter artifact, including one Protean
rewrites, runs on the semantic core. Computations, handlers, retained control
and cleanup are program data. The environment supplies typed external results. See
[executable semantics](docs/executable-semantics.md) for realization selection,
the runtime artifacts, specialization, reconstruction, and trusted boundaries.

The in-repository [request-checked replay](docs/diagnostic-replay.md) example runs
supplied transcripts as offline ordinary programs and composes scoped views with
finite runtime comparisons; its program builder is internal.

Kosmos `9.4.0` requires exact Zig `0.17.1`; source builds use published Horos 8.1.0.
It consumes BPI3 programs and PST3 states through ABI 4. See the
[ABI contract](docs/kernel-abi.md) and [verification boundaries](docs/verification.md).
Current source/package identities are selected by the consuming lock; published
release bytes remain unchanged.

## JavaScript and browser Workers

The package root is an environment-neutral byte API:

```js
import { Kernel, encodeInput, decodeOutcome, decodeRequest, encodeResult } from "@tkersey/kosmos";
const kernel = await Kernel.create({ bytes: kernelBytes, expectedSha256 });
const outcome = decodeOutcome(kernel.invoke(encodeInput({ image, initialArgs })));
if (outcome.kind === "requested") {
  const request = await decodeRequest(outcome.request);
  // Resolve the declared operation using the environment's permitted adapter.
  const value = await encodeResult(outcome.request, typedReplyBytes);
  const next = decodeOutcome(kernel.invoke(encodeInput({ image, state: outcome.state, control: "reply", value })));
}
```

Supply expected kernel identity from the consuming application's trusted binding.
The same entry point loads directly in a real browser Worker without Node imports
or a bundler. Inputs and returned buffers have explicit ownership; old image,
checkpoint and envelope families reject.

`prepare`, `start`/`restore`, `drive`, `checkpoint`, `close`, `abandon` and
`releasePrepared` expose prepared/resident execution through the same evaluator;
one kernel instance holds many preparations and residents. Resident checkpoints
are explicit; `checkpoint(session, { transfer: true })` exports and releases only
after successful output publication. `close` requires terminal control, and
`abandon` releases only a resident that lockstep fenced; like the lockstep
realization, `abandon` is outside the stable contract. Cancellation and cleanup
are executable operations, not physical handle destruction. Use `setLimits` to
select input, working and output budgets.

Native consumers create a `kosmos.Host` with fixed capacities and call its
operations with `Prepared`, `Resident`, `RuntimeArtifact` and `Experiment`
handles; `Capacities.experiment` defaults to 0. Every call resolves its handle,
so a stale, released, forged or foreign handle is refused with `InvalidHandle`.
Results are values or bytes in the caller's allocator. The allocator of an
operation that creates an object stays valid until `Host.destroy` returns; any
other allocator serves only its call; using a Host after `destroy` is a contract
violation. The [host algebra](docs/executable-semantics.md#host-algebra) states
what each operation means and the
[ownership boundary](docs/executable-semantics.md#ownership-boundary) the rest,
and the generated [host API reference](docs/host-api.md) names every operation
and value. The stable contract is the Host, its handles and value types, and
functions that take and return values; `kosmos.Diagnostics` and `kosmos.Programs`
are public but outside it and may change in any 9.x release.
Execution admits ordinary bytes through Horos's data module.
Build-time artifact generation uses Horos authoring and specialization.

`host.publish(resident, destination, control, options)` is the native publication
transaction. Destinations select encoded bytes in the caller's allocator or a
caller buffer, whose written length the publication returns.
Checkpoint mode `.none` streams the pending-state digest without allocating
checkpoint output; `.inline_state` preserves existing PKO3 state fields;
`.receipt` returns a separate `Checkpoint`, including terminal states.
The outcome and receipt are produced before the same commit fence.

A publication's `checkpoint` is the receipt. A receipt is caller-owned bytes and a ticket naming the state and
committed generation that issued it. `host.transferCheckpoint(resident, receipt)`
transfers only when the ticket names that resident's live state, then retires the
resident without another serialization, so a transfer happens once. Successful
drives stale earlier receipts; failed drives preserve them. Ordinary checkpoint
inspection does not change generation. `takeCheckpoint` remains the
fresh-snapshot fallback, `close` remains terminal-only, and `releaseResident`
releases a resident that has committed nothing since it was created. Receipt
bytes are allocated with the resident's allocator and released by the caller
with it; an outcome allocator serves only its publication. The ticket does not
bind the bytes. A receipt establishes local custody only, not durable
storage commit or exclusive execution of copied snapshots.

## Build, package and command line

```sh
zig build build-kernel build-runtime
node zig-out/runtime/bin/kosmos.mjs --help
node zig-out/runtime/bin/kosmos.mjs invoke --kernel zig-out/runtime/kosmos-kernel.wasm --sha256 EXPECTED_SHA256 --input command.pki3 > outcome.pko3
```

The CLI reads regular files, rejects observed changes, and writes canonical PKO3
bytes to stdout. The input is a complete PKI3 command, including image, initial
arguments or checkpoint, reply/cancellation/yield control, and optional quantum.
`build-runtime` creates a standalone package under `zig-out/runtime` without
constructing Horos's authoring compiler. It does not publish a package.

```sh
zig build check
```

Native consumers use the public `kosmos` module and the package selected by
`build.zig.zon`. An explicit `-Dhoros-source=/absolute/source` override is
captured by Zig and admitted against the selected package hash; the native build
uses `tar` to unpack that authenticated snapshot for compilation. No interpreter,
JS/WASM archive or script-generated metadata is a native prerequisite.
The ordinary `kosmos` module, `check-storage`, and `build-runtime` require only
the original Horos package. Add the public module to the application's root
module in the consuming build.

```zig
app.root_module.addImport("kosmos", dependency.module("kosmos"));
```

To include the checked recovery compiler, select its sibling under the same
local import name.

```zig
app.root_module.addImport("kosmos", dependency.module("kosmos_recovery"));
```

`kosmos_recovery` declares exactly the names of `kosmos` with the same types,
except that `Compiler.Options` adds `scalar_field_reuse` and some operations
may return more errors; it does not compile otherwise, and the generated
reference lists the declarations that differ. Its `Host` and `Compiler` are built
over the checked compiler, which decides from the artifact's compiler policy, in
one function, which compiler validates or exports it: `Compiler.exportSource`
returns `Compiler.Source.transport` for a `kosmos.source-lower/3` artifact and
`.lowering`, as the ordinary module does, for every other one. Select one of the
two modules in a compilation.
The recovery module authenticates the `horos_recovery` pin in `build.zig.zon`.
For an offline checked build, run `zig build prefetch-recovery -p /path/to/packages`
from the Kosmos source directory while online. This populates the directory with
both authenticated Horos packages for `zig build --system /path/to/packages`.
Zig's `--fetch=all` covers ordinary manifest dependencies. The optional
recovery compiler has its own pin. After the first fetch, builds re-authenticate
the copy in Zig's global package cache against that hash without network access.
If `-Dhoros-source` supplies the ordinary compiler outside that directory, you
can supply the checked compiler with `-Dhoros-recovery-source=/absolute/source`.
The compiler defaults to ordinary lowering and its original package identity.
Set `scalar_field_reuse` to select checked lowering for one compilation. The
checked compiler records its authenticated recovery package identity. An explicit
`horos_package` value supplies the ordinary compiler label on the legacy path.

```zig
const bytes = try kosmos.Compiler.compile(a, null, .{
    .scalar_field_reuse = true,
});
defer a.free(bytes);
```

`check-native` and `check-storage` use shared native build roots. `check-source`
compares 44 source examples with the independent higher-order oracle and actual
native/WASM execution. The optional JS checks cover canonical bytes, handles,
capacity/retry behavior, package/CLI consumption and real Chromium and Firefox Workers.
Repeated measurement/transfer campaigns and the Python/Wasmtime dependency are
retired. The old `runtime prepare` producer is replaced by the ordinary Zig
package build and existing qualification roots.

## State and effects

BPI3 contains the closed executable Program; PST3 contains complete portable
execution. Fresh and resident operations publish only after admission and output
encoding succeed. Physical failures leave the prior authoritative input reusable.
Quanta bound internal transitions without changing authored results or effect order.
An unbounded invocation may diverge if the authored program diverges.

A cancelled pending cleanup retains its control and receives a newly bound request.
The environment may re-encode an already acquired typed result against that request;
Kosmos does not provide external rollback or global exactly-once effects.

Stable delivery and its compatibility limits are described in
[runtime bundles](docs/runtime-bundles.md). Protean applications retain their own
migration and qualification requirements.

See [verification](docs/verification.md) for the current coverage and the
remaining migration boundaries.

Every tracked Zig file follows [TigerStyle for Kosmos](https://github.com/tkersey/kosmos/blob/main/docs/tiger-style.md).
Run its full-source gate alongside the affected qualification roots.

Source builds and existing v1 authenticated acquisition/verification are documented in [runtime bundles](docs/runtime-bundles.md).
