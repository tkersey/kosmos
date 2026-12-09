# Executable guest semantics

The public guest facade has two realizations of one guest semantics. The
semantic core runs `semantic/service.zig` as ordinary Horos code on the base
or its [native compiled executor](compiled-base.md). The build emits `semantic-core.kar`, and adding a guest image
does not rebuild the generic evaluator. The direct realization in `direct/` is a
native port of one pinned semantic-core artifact. It executes the same BPI3
program natively over the current storage owners and the same Horos admission and
PST3 codec. See [direct realization](#direct-realization) for selection,
qualification, the lockstep oracle and certification. The immutable, hash-pinned
Kosmos `62279bce8e916e7fe613fe4575b3bc12e530596f` archive remains a separate
qualification and benchmark reference.

The resident pump (`Host.pump`) continues every admitted outer operation after
restore: initialization, advance, observation, projection and finish. Its result
is `suspended`, `cut`, `observation`, `projection` or `closed`, a value that owns
no memory. Observation and projection preserve the guest revision. Resident reply
admission retains the actual published request identity and effect contract
under its exclusive mutation gate, including bounded submission. The driver
derives and retains the current binding from the actual request, checks every
supplied binding against it, clears it after successful advance submission, and
restores it on transaction rollback. Low-level Session replies use this same
owner. An unfinished operation rejects new controls before reading cut data,
including restoration before the first initialization cut.

## Execution boundaries

| Component | Responsibility |
| --- | --- |
| `semantic/` source builders | Guest instructions, control, handlers, resumptions, graph cloning, collection, cleanup, observation, hydration and reconstruction |
| `base/profile.zig` | Exhaustive admitted-schema, opcode, terminator and bridge restrictions |
| `base/session.zig` | First-order calls, ordinary data operations, physical storage and the selected linear service bridge |
| Horos data admission/codecs | BPI3/PST3/value validity, canonical bytes, schema and ownership facts |
| `semantic/driver.zig` | Service commands, base pumping, guest response binding and separate work counters |
| `semantic/session.zig` and `interpreter_v2/resident.zig` | Guest API behind the Host, leases, rollback, publication, local receipts and fenced switching |
| `interpreter_v2/execution.zig` | Realization selection, dispatch and fallback to the core at a guest cut |
| `direct/` | The qualified core pin, direct guest transitions, the lockstep oracle and segment certification |
| Enclosing host | Runtime approval, external grants, delivery disposition, durable publication, disclosure and distributed custody |

Admission is not runtime approval. `Host.admitRuntime` checks the content address,
canonical envelope, base inventory and recovery map shapes. `Host.validateRuntime`
and `Host.validateRuntimeAgainst` separately check the exact source, specialization
derivation, lowering evidence and recovery helper images through the `validate` of
the module's compiler. The execution owner must approve that artifact and the work
in which it will execute. Artifact bytes, hashes and capsule provenance fields
confer no external authority.

`Host.prepare` admits an application image and inspects its admitted program
before selecting an evaluator. `Host.prepareWithRuntime` admits an image under a
`RuntimeArtifact` handle and selects the `core` realization. Every preparation,
resident and experiment holds its own references, so the handles a host releases
do not affect live objects made from them.

`prepareWithRuntime`, `restoreCapsule` with an origin and `realize` validate a
runtime other than the packaged one with the Host's compiler under the caller's
`ValidationPolicy`. The Host records each acceptance as a digest of the compiler,
the artifact identity and every policy field, and reuses it while all three are
unchanged. `validateRuntime` reuses and records the same acceptance, and a
successful `validateRuntimeAgainst` records the candidate's. It records no refusal,
so a refused runtime is validated again on every request.

Acceptances live in the Host's checks. `Host.create` gives a Host private checks
that hold up to 64 acceptances. `Host.createWithChecks` shares one `kosmos.Checks`
between Hosts, so a worker Host that validates a candidate spares the execution Host
that prepares it a second validation. Shared checks also keep the checked source
export of up to four roots, keyed by the root identity, the checker's source identity
and every policy field. A miss builds the root export with the caller's scratch
allocator as on a private Host. The checks keep a compact copy of the source
bundle, schemas and root facts that later checks read. Derivation, validation and
`Compiler.exportSourceWithChecks` read a kept export instead of rebuilding it, and a
candidate whose carried root bytes hash to its lineage root uses the kept root without
admitting those bytes again. Plain validation of a root uses a kept export but never
builds one. A copy that the checks cannot allocate is not kept, and the call's result
is unchanged.

Shared checks keep the fold state, interface mapping, guest scope and step records of
a derived runtime that passes standalone validation. The key includes the runtime,
the checker and every policy field. A refused ancestry check can still keep the
candidate's checked lineage, just as a standalone check would. It records no acceptance.

When a lineage needs checking, the decoder reads its envelope once. If the root, guest and
prefix records match a kept parent, it restores the module at the end of that prefix. A match lets
the check resume the parent's fold using only the new steps. A mismatch makes it
continue the same decode to the root. It uses the bytes it already restored.
The kept lineage carries no work balance.

The evidence length must fit `work` before decoding starts. Reading the envelope
has its own allowance of `work`. Immediately afterward, a lineage longer than
`steps` is refused with `RelationLimit`, before any step is restored. The check
then decodes the steps from last to first. Restoring a step, reading its module
and reading its rule share one fresh allowance. Next, admitting the root to the
fold gets a fresh allowance, as does checking each step from first to last.
The first unit that fails determines the refusal. A cheap step gives no credit
to another step.

By default, `work` is 64,000,000 and `steps` is 256. `derive` refuses with
`RelationLimit` a rewrite that would take its lineage past `steps`, before it
builds anything. A lineage accepted under the earlier cumulative work budget still
passes, for lineages within `steps`. A cold check spends at most
`(steps + 1) × 2 × work` metered units. Its scratch grows linearly with depth
for steps of bounded size because all decoded steps stay live in one arena.

Shared checks reserve space before allocating and spend at most 64 MiB by default
on exports, lineages, their headers and temporary copy storage, including blocks
that readers still hold after eviction. The test `one byte budget bounds shared
checks while readers hold evicted exports and lineages` measures that bound above
the fixed Ledger size as writers reclaim the least recently used idle entries
across both tables or decline to keep a copy.

With enough scratch memory, checking a child through shared checks gives the same
result, or the same public error and refusal reason, as the same check on a
fresh private Host. With limited scratch, a shared check succeeds whenever the private
check succeeds. If the private check runs out of memory, a kept verdict, export or
lineage can let the shared check return the result of the private check with
enough memory. Tests compare both Hosts at scratch limits and one unit either side
of each work boundary. When the parent passes, they also compare shared ancestry
with both private ancestry and private standalone validation. When the parent fails, ancestry can report its
refusal before a standalone check reaches the child's first failing unit.

`Checks.create(.{ .plans = n })` takes its memory from the process's thread-safe general
allocator (the page allocator in a single-threaded build), which any thread may use, so no
Host allocator is ever reached from another Host's thread. The checks also keep the tier T plans of up to `n` artifacts for every
Host that shares them. The checks serialize their own lookups and insertions, release a
kept export when its last reader finishes, and may be shared by Hosts on different
threads. Two Hosts that miss
the same root together each build it once on their own scratch; the first copy kept
serves both afterwards. A Host retains its checks until it is destroyed, and
`Checks.retain` refuses with `Capacity` rather than overflow its count.

## Host algebra

The stable contract of Kosmos 10.0.0 is the Host's operations, the functions that
take no Host, the value types they take and return, and the error sets they
declare; the [host API reference](host-api.md) is generated from them. Each
operation realizes one transition or observation of this semantics on one object.
Keep an operation when it saves measured work in a supported case or its
replacement requires extra handles, allocation or a different realization.
The table gives the conditions for each recorded composition.
`kosmos.Diagnostics` and `kosmos.Programs` are outside the stable contract and
may change in any 10.x release.

**Errors.** Both public modules translate engine failures to the same 14-name
`kosmos.Error`. Registry lookup and release retain their structural errors. Every
stable error set is a subset of this vocabulary. Ordinary translation requires
a finite error set and classifies each member at compile time. The checked
backend maps an unknown
member of its open error set to `Failure`. `Diagnostics.refusal()` returns the
reason recorded by this thread's most recent boundary call, or empty. Every public
function except `Diagnostics.refusal` and the `Instrumentation.Hooks.enabled`
predicate is a boundary call. A boundary call that a callback or allocator makes
while another boundary call runs is part of that outer call: it keeps the outer
call's reason, and its own reason does not outlive the outer call. The next
recorded refusal updates the selection.
Each returned string has static lifetime. Persist the stable error name for
comparison.

| Stable error | Meaning |
|---|---|
| `InvalidHandle` | The registry refused the supplied handle |
| `Busy` | The Host is already serving an operation |
| `RegistryFull` | The destination table has no free slot |
| `OutOfMemory` | Allocation failed |
| `Capacity` | The caller's output or trace buffer is too small |
| `Limit` | A work, size, arithmetic or handle-issuance bound was reached |
| `InvalidState` | The operation requires another state, binding or realization |
| `PublicationUncertain` | Resolve the switch or discard the resident |
| `GuestCutUnavailable` | Use a capsule to preserve the outer computation |
| `UnauthorizedCapsule` | The host verifier refused the capsule |
| `InvalidInput` | The supplied input, reply binding or evidence failed validation |
| `InvalidDisclosure` | The requested disclosure is invalid |
| `Unsupported` | The build does not support the supplied form or relation |
| `Failure` | The engine or certification failed, including an internal slot lookup |

**Host.** `Host.create(allocator, capacities)` makes an empty registry with one
table per object kind; `destroy` discards every live object and ends the Host.

**Runtime artifact.** `admitRuntime(allocator, bytes, digest)` admits the canonical
bytes against their content address. `encodeRuntime` returns those bytes,
`artifactIdentity` their digest, and `approvedRootIdentity` the lineage root or the artifact's own digest.
`runtimeManifest` returns the manifest. `runtimeImage` returns the lowered program
image named by `Manifest.image`, including the block and function map for outer
capsules and views. `validateRuntime` and `validateRuntimeAgainst` check an artifact
alone or against an owner-selected ancestor. `deriveRecord` packages a proposed
module and relation steps as a candidate artifact. `copyRuntime` retains a new
handle and `releaseRuntime` releases one.

**Preparation.** `prepare(allocator, image, realization)` selects the builtin
runtime. `prepareWithRuntime(allocator, image, runtime)` selects an admitted runtime
and the core realization. `derive(prepared, realization)` selects a realization for
the same guest and artifact. `retainRuntime` returns a handle to the preparation's
artifact, and `hooksEnabled` reads its hooks. `inspect`, `inspectDetailed` and
`inspectOuter` view a checkpoint or an outer capsule with caller-selected
disclosure. `Views.schema`, `Views.detailedSchema` and `Capsule.outerViewSchema`
describe their encodings. `releasePrepared` releases the handle.

**Resident** (`Resident`), a live guest execution that holds the guest's state.
It is created by `start(prepared, allocator, arguments)`, `restore(prepared,
allocator, state)` or `restoreCapsule(prepared, allocator, capsule, verifier)`.
Its transitions are `publish(resident, destination, control, options)`, one
guest command published with an optional checkpoint receipt and trace;
`beginAdvance` and `pump`, the same command in two phases ([driving
forms](#driving-forms-and-cut-counters)); and `realize` and `resolveRealization`, a
[nonadvancing switch](#nonadvancing-switches). Its observations are
`checkpoint`, `runtimeBinding`, `runtimeObservation`, `residentRealization`,
`residentRuntime` and `publishCapsule`, which publishes a capsule and its receipt
without retiring.

`residentRuntime(resident)` returns a new handle to the artifact the resident
runs. A committed switch replaces this artifact. Reading it preserves the
resident's realization.

Kosmos never ends a resident's custody on its own. Each operation commits or
rolls back and leaves the resident live until the host explicitly retires it.

- `close` retires a terminal resident.
- `transferCheckpoint(receipt)` and `transferCapsule(receipt, kind)` retire a
  resident whose current state the host holds, as the published bytes the
  receipt's ticket names.
- `releaseResident` is that transfer with the creation ticket: the resident's
  issuer at generation 0, with no outer revision and no kind. Its receipt is the
  input the host supplied to `start`, `restore` or `restoreCapsule`, so the ticket
  names the current state only while the resident has committed nothing. Every
  `publish`, `beginAdvance`, `pump` and committed `realize` advances the generation,
  and afterwards `releaseResident` refuses with `InvalidState`, because then only
  the resident holds the state. It decides at `names(ticket, kind, state)`, the
  transfer's site.
- `takeCheckpoint(output)` hands over the current state and retires.

- `discardResident` gives up one resident and `destroy` gives up all live
  residents. Both release the guest state without allocation, including an
  uncertain switch or a [fenced resident](#direct-realization).

**Capsule**, a value. `Capsule.read` and `Capsule.readCommand` decode a capsule
and its retained command into the caller's arena. A `Capsule.Reference` is
`{ .digest = SHA-256(bytes), .bytes = bytes.len }` of the bytes it names.
`Verifier.claim(context, capsule, record, target)` receives the reference of the
capsule bytes being restored and the reference of the artifact the restored
resident will run (`artifactIdentity` and the length of `encodeRuntime`), and
refuses with `UnauthorizedCapsule`.

**Experiment** (`Experiment`), an unapproved candidate run without live guest
custody ([semantic source](#semantic-source-and-checked-construction)):
`startExperiment`, `restoreExperiment`, `beginExperiment`, `pumpExperiment`,
`experimentSegment`, `checkpointExperiment`, `experimentStatus` and
`releaseExperiment`.

**Compiler and analysis.** These functions take no Host.
`Compiler.compile` builds an artifact; `Compiler.exportSource` admits its own copy
of artifact bytes and returns its approved root digest and a `Compiler.Source`: `.lowering` for a
`kosmos.source-lower/2` root or a `kosmos.source-relation/1` descendant,
`.transport` for a `kosmos.source-lower/3` root. `Compiler.sourceReferences` returns
the source digest and reference index used by IndexedDocument/1. The ordinary
compiler binds `Compiler.horos_package` at build time. `Compiler.Policy` defaults to Kosmos's budgets (work 8,000,000, 128 keys
per function, depth 1,024), so a partial policy keeps the rest of them.
`Analysis.interpretation` builds a pure hypothetical interpreter for a guest image.

**Composition evidence.** The W6 lookup, inspection, `Views.schema` and checkpoint
comparisons used 21 interleaved macOS samples after two warm-ups, with a
2,174-byte initial state and a 276,698-byte packaged runtime. Host operations
in those comparisons reused a Host. Costs are medians. Cold preparation includes
the Host's first builtin admission. Warm preparation reuses it. Builtin
recompilation timings use `kosmos.Compiler.compile(a, null, .{})`. In
`kosmos_recovery` the same call uses the default `.scalar_field_reuse = false`.

| Operation | Composition and equivalence check | Measured cost |
|---|---|---|
| `artifactIdentity` | SHA-256 of `encodeRuntime`, same digest | 84 ns vs 11.6 ms per 100 calls |
| `copyRuntime` | Encode and re-admit with the digest, same artifact | 42 ns vs 11.8 ms packaged or 658 ms specialized (878 MB) |
| `approvedRootIdentity` | Read `runtimeManifest.lineage.root`, falling back to the artifact identity, same digest for both lineages | 1.25 vs 48.7 µs per 1,000 calls for the packaged root, 1.21 vs 47.6 µs for its derived child |
| `prepare` | With a held builtin, call `prepareWithRuntime`, select the realization with `derive` and release the intermediate preparation. Compiling and admitting the builtin supplies the handle when needed. | With the native compiled tier available, 21 ReleaseSafe samples gave medians of 17.566 ms for cold direct preparation, 6.041 µs for warm direct preparation and 6.083 µs for the held-builtin composition. |
| `derive` | For the builtin, prepare the same image and realization. For a custom runtime and a requested `core` realization, retain the runtime, call `prepareWithRuntime` with the same image and release the runtime handle. | Deriving builtin direct took 42 ns on a reused Host (15 ReleaseSafe samples). Cold and warm preparation are measured above. The custom-core composition was untimed. |
| `retainRuntime` | Copy a held handle to the same artifact. For a builtin preparation, compile and admit the packaged runtime, verified by digest. | On a reused Host in ReleaseFast, retaining took 125 ns vs 231.8 ms for ordinary compile and admission. Copying a held handle took 42 ns. |
| `hooksEnabled` | Read the hooks in the manifest of the retained runtime, same boolean | 0.92 vs 52.2 µs per 1,000 calls |
| `inspect` | Bytes 20 through `len - 9` (exclusive) of `inspectDetailed` with node disclosure, same encoded view | ReleaseSafe 13.00 vs 13.21 µs and 22.62 vs 23.04 µs. Two other ReleaseSafe cases and all four ReleaseFast cases fall within run-to-run spread. |
| `Views.schema` | Decode `Views.detailedSchema` and encode field 1 of its root product, same 54 bytes | 3.42 vs 150.8 µs |
| `Views.detailedSchema` | Decode `Capsule.outerViewSchema` and encode field 2 of its root product, same 422 bytes | 157.542 vs 312.083 µs, 21 ReleaseSafe samples |
| `residentRuntime` | Read `runtimeBinding` and copy a held handle with the returned digest. Reading the binding moves a direct resident to core, so the composition preserves the realization only on core. | 0.50 µs vs 3.05 ms measured on fresh direct residents |
| `releaseResident` | At the creation ticket, take a checkpoint and free the bytes. Inside a restored outer operation, publish an outer capsule and transfer it. Both routes retire the resident. | Direct 292 ns vs 7.3 µs, core 1.6 µs vs 9.0 ms. Outer operation 2.1 µs vs 23.1 ms for a 2.5 MB capsule and host-supplied provenance. |
| `takeCheckpoint` | Publish a zero-quantum receipt and transfer it, same checkpoint at a pending request | 15.0 vs 24.0 µs, direct |
| `discardResident` | Taking and freeing a checkpoint can retire a guest-cut candidate but allocates and can fail. Destroying a private Host also releases a fenced or uncertain candidate. | Taking a checkpoint cost 7.3 µs direct or 9.0 ms core. Destroying the private Host cost 213 µs after its 16.9 ms first preparation. Discard itself was untimed. |

`zig build bench-publication -Doptimize=safe -- membership` writes 21 samples
to `zig-out/publication.jsonl`. Each sample times first and repeated builtin
preparation, the held-runtime composition for the same direct guest, and both
routes to the detailed schema. It checks the realized evaluator, initial
checkpoint bytes and complete schema encodings.

**Composite kept by exception.** `Instrumentation.Hooks.enabled(hooks)` =
`hooks.control or hooks.storage`. `Hooks` is declared in
`src/semantic/instrumentation.zig`, a file of the semantic source closure
(`src/semantic/source_identity.zig`); removing the method changes
`manifest.source`, and with it the packaged core's identity and the direct
realization's qualification pin.

Outside the contract, `kosmos.Diagnostics` holds the registry census, statistics
counters, refusal text, and `prepare`, `derive` and `realization` for the
full realization enum with `lockstep`. `kosmos.Programs` holds Horos
programs Kosmos ships as a library: the view retention and divergence queries, the
analysis of its example guest (`exampleGuestAnalysis`).

Compiler policy `kosmos.source-lower/2` reconstructs generic and helper source
from the bound implementation. A specialized artifact carries its residual
source and finite specialization derivation. Horos reconstructs the trusted
frontend's lowering input and formal-parameter origins, then independently
checks the carried structural correspondence against the actual final image.
The evidence does not supply alternative generic source, helper source,
lowering input, or parameter bindings. Recovery-preserving lowering retains
general handler clauses when tail conversion has no checked origin transport;
source specialization and structural coalescing remain available.

## Representation and correspondence

Guest nodes and blobs live in persistent binary forests; frame bindings use
full blocks of sixteen slots indexed by occupancy bits. Source updates rebuild the
affected paths. The base keeps
ordinary aggregate children as references, so these source paths remain shared
instead of eagerly serializing the entire tree. Exported bytes are materialized
only when demanded. Stable guest IDs and canonical PST3 projection remain the
public observation.

Large encoded aggregates use a bounded cache of 256 projection ranges keyed by
the exact source blob, schema, coordinate and operation. Hits still create the
same guest values and allocations. Collection first establishes live blobs,
then drops dead cache entries and remaps surviving keys. Public projection omits
the cache and hydration starts it empty; exact outer execution retains it.
Recovery validates the cache map, source blob/schema, slot and operation coordinate,
then recomputes retained ranges in coordinate order before accepting the machine.
Validation starts with an empty private cache and adds each original entry only after
its complete range matches the source. Collection traversal can reuse an already
verified prefix; supplied unchecked ranges never seed later checks. A matching byte
bound alone does not establish a range. The original machine remains unchanged.
Admitted caches contain at most 256 entries. Temporary ordering and verified-prefix
storage have the same bound; scalar traversal retains checked width arithmetic.
On a sequence miss, traversal can resume after the greatest retained earlier
coordinate with the same blob, schema and element operation. Backward reads and
collisions preserve these exact-key checks; the search adds no retained entries.
Repeated scalar skips use checked count-times-width arithmetic. Variable-width
skips retain their order and reuse one resolved schema descriptor. Zero counts
still avoid schema access; zero-width schemas avoid descriptor access.

After `blob_length` retires a backing of at least 64 KiB from the current frame,
the authored transition runs ordinary reachability collection. A surviving direct
alias avoids that trace; captured and indirect aliases remain tracing roots.
This releases dead large input at bounded active cuts as well as public suspensions.
Canonical checkpoint size is measured separately from physical retained storage.

Reconstruction traverses the table forest in chronological order. Node conversion
is fused with that traversal, and storage validation walks one ordered sequence;
neither repeatedly looks up and rebuilds every numeric ID. Table shape, frame and
reference-bound checks still run before the reconstructed state reaches guest
admission. The base also uses the known end of an admitted product or sum when
extracting its final field, avoiding another full parse of that subtree.

Frames hold each slot as absent, an ordinary guest value or a raw scalar
`(schema, bits:u64)`, so a slot has exactly one representation. Block `i` holds
slots `16i` to `16i + 15`; bit `j` of its mask is set exactly when slot `16i + j`
is bound. The summary holds one word per group of 32 blocks with a nonzero mask, in
increasing group order and nothing else: the low 32 bits hold the group's first block
and bit `32 + (i mod 32)` is set exactly when block `i`'s mask is nonzero. Walks visit
only these words, so their cost follows the bound blocks rather than the highest
bound slot. Writes and clears update the slot and its mask bit; a mask that becomes
nonzero sets its group bit, inserting the group's word in order, and a mask that
becomes zero clears it, removing the word when the group empties. A block number of
`2^32` or more is refused, and validation compares the summary with the one the
masks determine. Define `E(n)[i] = (n / 256^i) mod 256`
and `D(b) = sum(b[i] * 256^i)`, for eight bytes. The source implementations in
`scalar.zig` satisfy `D(E(n)) = n` and `E(D(b)) = b` over their complete types:
the positional sum is at most `2^64-1`, and every encoded digit is a byte.

Both execution paths use the same raw arithmetic rule. The ordinary scalar
interface is the composition `decode -> raw rule -> encode`; faults are passed
through unchanged. Specialization removes the adjacent conversion operations.
The representation law therefore depends on the following frame operations:

- `read` packs a raw entry; `read_raw` decodes an ordinary scalar entry.
- `write` and `write_raw` replace the single entry and remove its old ownership;
  an owned ordinary value establishes its new owner. Raw scalars carry no owned
  guest resource.
- `clear` removes the entry; `drop` removes the entries a kill row lists.
- `to_public`, the blob alias search, the reference walk and reference rebasing
  visit bound slots in key order by the lowest set summary and mask bits, so their
  work follows bound slots and occupied blocks rather than the highest bound slot.
  `to_public` materializes raw entries while emitting ordinary guest bindings. A
  set bit over an absent slot is refused. `valid` independently rejects a block
  that is not sixteen slots long, more blocks than the layout allows, a mask or
  summary bit that disagrees with the bound slots, and a bound slot beyond the
  layout. Guest admission then checks the reconstructed schema, width, layout,
  liveness and ownership.
- Continuation cloning walks frame bindings directly in key order, retaining the
  reference accumulator's prefix and repeated occurrences. Reference rebasing
  applies the existing NodeRef map once, retains raw scalar tags and all 64 bits,
  and rewrites only the blocks that hold a changed reference. Frame metadata and
  the lexical owner sequence are reused. Public projection and the independent
  clone-phase validator remain separate from these operations.

Hydration wraps each admitted ordinary binding in the ordinary-value variant, making every
admitted guest cut available to either realization. This is a rule argument
about these operations, not a universal claim inferred from benchmark samples.
`frame_tests.zig` challenges mixed writes, clears, drops, old versions, block
boundaries, the empty frame and wide layouts with few bound slots.
`scalar_tests.zig` compares arithmetic to Horos's independent scalar
oracle. `semantic_specialization_tests.zig` compares actual residual execution
and canonical states and counts removed packing work on dynamic inputs.

The staged block-search leaf also passes the selected block's complete terminator
to `step.control_at`. Selection still uses the established interval coordinate,
and the descriptor is demanded only in the existing control arm. Instruction
positions, empty-search fallback and unwinding retain their existing rules.
The ordinary `control` entrance discovers the descriptor from the current machine;
the descriptor-aware entrance receives it from the immutable selected program.
Both entrances use the same control-rule emitter and the same post-transition
guest-work wrapper. There is no additional runtime worker or repeated current-node
lookup in the generic entrance.

Specialization can remove descriptor lookup and tag selection while frame slots,
handler installations, capabilities and continuation graphs remain dynamic.
The descriptor supplies coordinates and code, never a replacement runtime instance.
Recovery continues to use the authoritative machine and retained command anchors.
Exact outer checkpoints remain bound to their own realization; transfers between
realizations still use canonical guest cuts and the existing approval and custody
contracts.

Base, tier T and the direct realization share Horos's blob kernel for
`blob_span` and the `blob_slice` re-typings of Horos 9.0.0: `blobSpan` and
`blobSlice` in `src/base/ops.zig`, which all three run, call
`horos_data.blob.span` and `horos_data.blob.sliceAs`, so the window, bound,
array-length and UTF-8 decisions and their order are Horos's. Tier T keeps a
`[N]u8` value as one word per element, so `Repr.byteView` copies its bytes into
a temporary heap blob cell for the call and `Repr.endByteView` releases that
cell; a byte string is read in place.

The core's `blob_span` clause is one host `blob_span`. Its `blob_slice`
re-typing is a second definition, written as core code: `sliceChecked` in
`semantic/blob_instructions.zig` and the predicate in `semantic/utf8.zig`. The
core cannot ask the host `blob_slice` for the verdict, because a host
instruction fault ends the core rather than the guest. It decides window, bound
and array length by compares in Horos's order, then UTF-8: from text by the
code-point boundary test, and from bytes or `[N]u8` by an authored total
predicate that skips each ASCII run with one host `blob_span` and decodes the
other bytes one sequence at a time. That path costs base transitions in
proportion to the non-ASCII bytes. Tests tie this definition to Zig's standard
validator, `std.unicode.utf8ValidateSlice`: `utf8_tests.zig` compares the
predicate with it on every string of up to four bytes over a 25-byte alphabet of
UTF-8 class boundaries, and `check-typings`
compares every executor, the core included, with expected outcomes computed by
that validator in Horos's order (`src/compiled/typing_cases.zig`).

## Direct realization

A preparation's realization is `core` or `direct`, and, outside the stable
contract, `lockstep`. `kosmos.Diagnostics.prepare(host, allocator, image,
realization)` selects any of them with the builtin core in one preparation slot,
and `Host.prepare` is that operation for `core` and `direct`;
`kosmos.default_realization` is the engine's default, `direct`.
`Host.prepareWithRuntime` selects `core` for every artifact, including the
packaged one, and `Host.derive(prepared, realization)` makes a preparation with
another selection; `kosmos.Diagnostics.derive` also selects `lockstep`. The
retained artifact is the core used for lockstep and fallback. Residents follow
the selection; `Host.residentRealization` reports a lockstep resident as
`direct` until it falls back, and `kosmos.Diagnostics.realization` reports
`lockstep`. The internal `session.Session` is always the semantic core. The
`kernel-realization` build option selects the realization of the ABI 7 kernel and
the native fixture peer.

A plan is the tier T code and base literals of one (artifact, compiler) pair. A Host
keeps its plans in a table of `Host.Capacities.prepared` entries; Hosts made by
`Host.createWithChecks` share the table of their `kosmos.Checks`, which holds
`Checks.Capacities.plans` entries. A full table replaces its oldest entry, and the replaced
artifact is built again on its next use. A shared plan is built from a copy of the
artifact admitted into the checks' memory and holds nothing from any Host's allocator, so
it serves other Hosts after the Host that built it is destroyed. A Host on shared checks
builds the plan when it prepares or derives a core preparation whose root is not
authored, whatever its owner and fences, which decide only whether its own residents run
the plan. A Host with private plans compiles only for a preparation it can run: the Host
has an attached publication owner and the pair is unfenced. Preparing or deriving such a
preparation compiles the bound runtime’s five roles; otherwise its first eligible start or
restore does, and a core preparation without an owner allocates no tier T code. A
resident that starts on the base only because another thread was still building its plan
runs the plan from its first settled turn after the build, when the Host's owner and
fences then admit the pair; a resident started on the base for any other reason stays on
it. Realizing a resident onto another artifact takes that artifact's plan from the same
table. A refused translation leaves the base available.
`Diagnostics.deriveBase` selects the base reference, `Diagnostics.selection` reads the
preparation’s decision and `Diagnostics.physical` reads the resident’s executor and counters.
A finite outer pump advances within the supplied base-transition budget.

The direct engine is a native port of exactly one semantic-core artifact and is
qualified by lockstep against that artifact alone. `direct/qualification.zig`
pins its SHA-256 identity, and `check-direct` requires that pin to equal
`semantic_packaged.artifact_sha256`, the digest of the packaged
`semantic-core.kar`. Admission (`artifact.Admitted.init`, inside the semantic
source closure) is the one function that derives an artifact's identity,
content, program, helpers and encoded length from its bytes; it stores them in
the reference-counted core beside the executable prepared from those bytes, and
nothing writes them afterwards. The core, the closure's `artifact.Admitted` and
the internal `trusted.View` that reads a core are unreachable from the public
API. Inside Kosmos an artifact is `semantic/trusted.zig`'s `Artifact`, a handle
whose one field is an optional pointer to an opaque type: a host can copy a handle or build a null one, but cannot
name the core, read or write a label, or point a handle at anything but a core
that admission produced. `init` admits encoded bytes against their digest,
`clone` retains the core under a new handle, `deinit` releases the handle's
reference and leaves that handle null, and every accessor (`clone`, `identity`,
`encodedLength`, `bundle`, `guest`, `lineage`, `approvedRoot`, `program`,
`bridge`, `helpers`, `encode` and `storageBytes`) returns a value read from the
core, or `InvalidState` for the handle `deinit` released or a null handle. A
copy of a handle made before `deinit` still holds the core pointer: using or
releasing that copy after the original is released is undefined, as for any
other copied owner. The Host keeps its runtime artifacts in its registry, so a
host holding a public `RuntimeArtifact` handle cannot make such a copy.
`trusted.Retained` has the same one field. Every implementation function
that acts on an artifact takes the internal handle. Hosts reach artifacts only
through the Host operations whose positions of kind `RuntimeArtifact` the
[host API reference](host-api.md#handle-positions) lists, or by passing artifact
bytes to `Compiler.exportSource`, which admits its own copy. A preparation's runtime and a running session's
`driver.selected` are internal handles, and the driver derives its artifact
identity, bridge program identity and hooks from its handle at each use rather
than keeping copies. A closure function that needs an `artifact.Admitted` receives one
rebuilt from the handle's core, never a caller's value, so qualification checks
the core a handle executes when an execution is constructed (see below) and
ancestry is judged by executed identities. A null runtime handle is
unqualified.

Every driver path that reads the runtime artifact goes through
`driver.runtime`, which returns `InvalidState` for a released or null handle
instead of asserting: starting, submitting, pumping (including the cut check), checkpoint
and state projection, pending bindings, capsule publication, rehydration and
inspection, the resident's runtime binding, bytes and observation, and the
experiment's outer record. `Session.trace` returns null, and a session whose
handle is gone runs without its template and branch counters.

Qualification guarantees one thing at construction: `Execution.admit`, the
direct session and lockstep constructors, and every `Resident` constructor read
the `Prepared`'s runtime handle when the execution is built, so the execution
starts on the direct engine only if that handle's executing core is the pinned
core. No admission decision reads a handle again. The engines are internal: no
contract value reaches `Execution`, the direct session or `Lockstep`, so their
transactions and the direct engine's callbacks are not host operations.

An open transaction pins its execution's realization. `Execution.stageCore`
checks the engine's journals and refuses a fallback with `InvalidState` while
a transaction is open. Only a committed core access installs the fallback. An
execution's transaction settled after its execution changed realization is
refused and leaves the engine unchanged. Every engine transaction records the
owner its `begin` was called on, and `commit` and `rollback` take no owner: a
transaction settles only on its issuer. The simulator's
`transact` event opens a transaction on the subject and the oracle, attempts the
switch, and commits or rolls back both under the transaction law.
The public roots reach none of these internal types; the boundary walk of the
[ownership boundary](#ownership-boundary) decides that from the declarations,
and its test also requires that the walk visits none of `artifact.Core`,
`artifact.Admitted`, `trusted.Artifact`, `trusted.View` or the internal
sessions, residents and preparations.
A direct or lockstep realization starts or restores only for a preparation whose
runtime artifact has exactly that identity. Every other interpreter artifact,
including specialized, instrumented and recovery-derived artifacts and every
interpreter that Protean rewrites, runs only on the semantic core. A Host start
or restore with an unqualified `direct` or `lockstep` selection returns
`InvalidState` before taking a guest step.

`Execution.admit` is that admission. `Execution.start`, `Execution.restore` and
`Execution.resumeCapsule` apply it first, and every `Resident` constructor
applies it before it allocates or consumes capsule custody. The direct session
constructor also takes the `Prepared`, not the bare guest, and performs the same
check, so `Lockstep`, the kernel, the benchmarks and the direct session's
internal callers cannot skip it. A capsule carries the core's execution, so
`Host.restoreCapsule` resumes a qualified preparation on the core. An
unqualified `direct` or `lockstep` selection returns `InvalidState` and leaves
capsule custody unconsumed.

Changing the packaged core changes its identity, and the direct engine is then
unqualified for it. The artifact's manifest binds the digest of the semantic
source closure (`semantic/source_identity.zig`), so every edit to that source
produces a new packaged artifact. A Protean 9.2.0 outer capsule identifies the
Kosmos 9.3.0 artifact (`07f2541d…`) and requires that exact origin to resume.
Restoring it on the changed core fails before the verifier claims custody. The
unaffected loop guest checkpoint retains its PST3 bytes across the change.
The archived 9.3.0 core reads programs whose opcode enumeration ends at
`select` (47). Kosmos recognizes that program format by a frozen copy of those
48 tags, not by the current Horos `Opcode`, and refuses to project a guest that
uses a later opcode, such as `blob_span`, for it.

Native tests and builds with `-Dqualify-candidate=true` exercise direct and
lockstep on the candidate digest. Updating the production direct pin requires
running the lockstep qualification on the final package.

Both realizations share one canonical guest representation. The direct engine
stores the same `graph.Node` records and activation frames that PST3 names,
projects them through the same canonicalization, and admits every published cut
with `state_admission.validateAdmitted`. A one-shot capture parks the exits of
its captured running cleanups. Horos 9 rejects old cuts that also leave a
captured exit on the live chain. The Host returns `InvalidInput` on restore.
During disposal, a stopless parked tail carries an empty `disposal_return`
marker with the disposed schema. Cancellation at the first clause yield of the
two-yield regression produces exactly one yield. Restore admits the PST3 the same way, so either realization resumes the
other's checkpoints, native or WASM. Requests, pending-state digests, reply
admission order and rejection names follow the core. Guest work counts the same
logical transitions; scalar batching and the 64-bit handler-body fusion occur
only inside one quantum and never move a published boundary.

Element access over an encoded collection uses the session's `ElementOffsets`
index. Its key is the immutable backing blob, the byte offset of the encoded
container within it and the element schema, and each key holds one position list
for that live container. The views that pops and slices derive from a container
share its list, so each element position is decoded once while its blob lives
and sequential access is linear in the collection rather than quadratic.
Collection drops the entries of dead blobs and rollback clears the index; it is
physical state only and never appears in a checkpoint. Checkpoints project
encoded values with the session's admitted schema facts and never re-derive them
from the schema catalog.

The direct realization has no outer execution. A successful `beginAdvance`,
`pump`, `publishCapsule`, `runtimeBinding` or `runtimeObservation` moves the
resident to the core restored from its canonical checkpoint. A successful
lockstep fallback keeps its reference session. A refused operation preserves the
realization, and a switch installs its target on commitment. The guest state, expected
reply, generation and existing checkpoint receipts are unchanged by the fallback.
The restored core takes the guest work and guest revision of the direct
realization's last cut, which the direct session settles exactly where the core
settles a cut, so `runtimeObservation` and `runtimeBinding` report the last cut
as a core resident with the same history does; only the outer revision, which
counts the core's own exchanges, starts again at the restore, never below the
floor the direct resident was restored with.

Neither realization publishes some cuts, such as the cancellation cut of an
in-flight owned disposal. A lockstep resident can use its core reference at
such a cut.

This is a known difference between the realizations. A direct resident reaches
such a cut only through a publication without a checkpoint, and its fallback
cannot project the cut. Every core-only operation (`runtimeBinding`,
`runtimeObservation`, `realize`, `beginAdvance`, `pump` and
`publishCapsule`) then returns `InvalidState` through the Host, and the resident stays
on the direct realization with its cut unchanged, so later publications continue
it as before. A core resident at the same cut still reports its binding
and observation and drives in two phases; neither realization can
publish a capsule of that cut. The difference is unreachable for a host that
publishes every cut with a checkpoint, because that publication is refused and
rolled back before the resident reaches the cut, and for the ABI 7 kernel, which
has no core-only operation. Closing it needs either a projection per publication
without a checkpoint or a retained earlier cut, and each conflicts with a
qualified law (no projection without a checkpoint; bounded cuts reclaim dead
blobs).

The `lockstep` realization runs the core as reference and the direct engine as
candidate on every operation. At each published cut it compares rejection names,
guest work, the complete admitted canonical checkpoint, the outcome and the
pending request. A cut that both refuse to publish with the same error is
agreement, and the pair compares the outcome as the core continues. Any
difference latches the divergence kind and returns `RealizationDiverged`; the
latch survives transaction rollback and the lockstep never becomes a core
session again. A resource failure (`OutOfMemory` or `Capacity`) on either side,
or both, is returned as that failure and latches nothing. A resource failure
while advancing makes the pair refuse further work until its transaction rolls
back; a failed projection can be retried. A start or restore that fails while
comparing its first cut releases both sessions. The
lockstep returns the core's observations and is selected only by qualification
builds; production realizations never execute it. Each comparison projects the
reference's guest cut with statistics detached, and that projection can leave
store entries whose later sweeps and retirements are counted. Lockstep
`Statistics.storage` counters are therefore not comparable with a core run; every
other counter is.

A resident has one fence. A lockstep divergence or a certification mismatch sets
it. Ordinary operations, including fallback to the core, then refuse with
`RealizationDiverged` or `CertificationFenced` internally. The host can call
`discardResident` and resume the guest on the core from its last certified cut
or another checkpoint it holds.

`Resident.certify`, which the Host does not expose, takes only the segment: a start cut, controls with their
quanta including replies, an end cut and optional guest work. It replays the
segment on the guest program and interpreter artifact that the resident itself
executes, never on a `Prepared` chosen by the host, and returns the start and end
digests and the replayed work. A resident whose interpreter is not the qualified
core is refused with `RealizationUnqualified` before replay and is not fenced. A
segment that does not end at the resident's current cut returns `StaleSegment`,
and resource failures return `OutOfMemory` or `Capacity`; neither fences. Every
other replay failure (a start cut the core refuses, a rejected control, an early
terminal, a different end cut or different guest work) is a
`CertificationMismatch` and fences the resident. Kosmos chooses no certification
policy.

An armed `publish` seals its attempt's record before it commits. When the record
cannot be allocated, the publication fails like any other physical failure: the
preceding state, receipt, expected reply and open attempt stay as they were, and the
same input can be sent again. A successful armed publication hands the record over in
`Publication.evidence`, allocated by the resident's allocator and owned by the caller
like `checkpoint.state`, so nothing that can fail follows the commit. With
`Publish.evidence = .held` the resident keeps it instead.
`Diagnostics.Certification.takeRecord` returns a held record, an attempt settled by a
refusal, or the open attempt, and keeps it when its output cannot be allocated.
`Diagnostics.Certification.copyRecord` returns the same record as `takeRecord` in each
of its cases and keeps the attempt or held record in place.
`Diagnostics.Certification.drop` ends the open attempt for its key without sealing it
and reports `dropped` with the length its sealed record would have, or `unstarted` when
the attempt never started. The length is null when it cannot be measured; the attempt
ends either way. A held record or an attempt settled by a refusal is left in place and
reported as `settled`, and an attempt under another key is left armed and reported as
`key_mismatch`. `drop` takes no allocator and allocates nothing, so a host can drop an
attempt after an allocation failure. A fence on the resident does not stop it; a
released resident, a pending switch, an invalid handle and re-entry (`Busy`) refuse it
without changing the attempt.

### Slicing a recorded certification attempt

`Diagnostics.Certification.openReplay` retains a prepared base execution and its
record in a Host registry slot for the lifetime of the comparison. Supply the
number of simultaneous jobs to `Diagnostics.Certification.createHost`.
After the last step, replay compares the outer checkpoint digest while the
service driver is live. When `finish` has closed the driver, replay compares
the schema and digest of the outer's completed result. Agreement requires a
match. A failed end capture yields incomplete evidence and cannot authorize
release of a held request.
Consecutive armed attempts can reuse the preceding end's canonical checkpoint bytes
while the resident gate preserves the outer state, with all other start fields read live.
`advanceReplay` returns a cumulative transition count and an optional verdict.
A positive budget admits one trial when a step remains. Each additional trial
in that advance must fit the remaining budget. Zero-work steps each
consume one unit of the budget. The maximum base transitions in one
advance is the larger of its budget and `nextReplayWork`. A budget of one admits
at most one trial. Replay rebuilds each step's bound exactly: a pump step runs
its recorded slice and any other step the Kosmos call bound of the restored
state at that step. If the estimated work runs out before that bound, the job
returns to the step boundary and doubles the trial estimate. The next slice can
continue from that boundary. The cumulative work counts completed record steps.
The slice transition count includes interrupted trials. CPU time for decoding,
hashing, allocation, restoration and individual transitions varies with the input.

Replay can return what it measured. `advanceReplay` takes optional caller storage
for `Measured` records and `replay` takes an optional allocator. Each completed
non-physical step writes one record before Kosmos compares it, and the comparison
reads that record, so a mismatch at step k returns exactly the operand that
disagreed. A record holds the step index, the slice of a pump step, the measured
base work, the result digests and, for a publication, the outcome kind read from the
head of the bytes whose digest is the outcome. Refusal names are static error
names and outlive the job. Captured physical steps and abandoned trials give no
record. A call stops at a step boundary when its storage is full; storage of at
least `steps - next` from `replayPosition` never ends a call early, so measuring
with that room leaves the verdict, work, slicing and cursor unchanged. Every
result carries the binding (capture digest and attempt key), the measured end
once `finish` reads it, and `next`, the position after the call; the ranges of
successive calls tile the capture. One-shot replay allocates one exact-size
array after `begin`, which the caller releases. The wasm kernel appends the
measurement after the 130-byte verdict when `measure` is 1 and refuses other
values above 0.

`saveReplay` encodes the replay resident, its metadata and the verified prefix.
`restoreReplay` checks the prepared guest, interpreter and full record identity.
Its authority callback must verify the cursor digest against the authenticated
settlement for this job before the verified prefix can be used again.
Saving leaves the original job live. Call `abandonReplay` to release its slot.
After an advance returns a verdict or an operational error, only abandonment is
permitted. To retry an operational error, restore the last settled cursor or
open the original record again.

The wasm kernel emits `kosmos.certification/5`. Its record can cross to a native
host that admits the same guest and KAR and replays on that interpreter's base
executor. Every record names the artifact digest of the interpreter that ran the
turn, and a pair, when present, must name the same artifact. Agreement retains
the producing compiler and code digests and its compiled segment count. A
disagreement on a turn that ran on base is a mismatch naming no pair, which
cannot fence. An incomplete verdict for origin means the replaying interpreter
is not the record's artifact, whether or not the turn ran compiled. Both hosts
encode the same 130-byte verdict. `kosmos.certification/4` records carried the
host's allowance for each step, `kosmos.certification/3` records named their
interpreter only through the pair, and the older `kosmos.certification/2` layout
used an optional digest for the end; all are refused. Route by the record's
leading contract string before selecting a reader.

Build the native peer with `zig build build-rewrite-tool`. Run
`rewrite-tool replay GUEST KAR RECORD` for a binary verdict on stdout. Add
`--fuel N` to bound each advance. With `--save CURSOR`, an unfinished first
advance writes the cursor and returns the exhausted verdict. Resume in a new
process with the same three inputs and `--restore CURSOR SHA256HEX`. The caller
supplies the expected digest from its authenticated cursor settlement.

## Ownership boundary

The host contract is every public declaration of `root.zig`, the stable
[host algebra](#host-algebra) and the two unstable namespaces. `root.zig` is the
root of both public modules: `kosmos` and, built over the checked compiler,
`kosmos_recovery`, whose differences the
[host API reference](host-api.md#kosmos_recovery) lists. The package also exports its shared Horos modules,
`horos` and `horos_data`.
Kosmos 10.0.x binds Horos 9.0.0 (commit `b5e28c1`) by hash. Kosmos 9.x changes the pin only when
the [Horos declarations reachable from stable positions](host-api.md#horos-declarations-in-stable-positions) stay unchanged.
The reference names every declaration with its exact type, field
defaults and errors, and `check-host-api` fails when it differs from the
declarations. Only values and handles cross. The one pointer is `*Host`:
`Host.create` returns it, and every Host operation takes it as its first
parameter.

Preparations, residents, runtime artifacts and experiments live in the Host's
registry and cross as `Prepared`, `Resident`, `RuntimeArtifact` and `Experiment`
handles: a 16-bit slot and a 48-bit serial that a process issues once.
`Host.Capacities` fixes each table; `experiment` defaults to 0. A capacity may be
zero; that kind then refuses creation with `RegistryFull` and every handle with
`InvalidHandle`.

The allocator passed to `Host.create` owns the registry and its builtin runtime.
The first successful `prepare` admits that runtime. Later preparations on the
same Host share it, even after all handles have been released. The Host drops
its reference during `destroy`. Each preparation admits its guest image with
the allocator passed to `prepare`.

The allocator of an operation that returns a handle
is retained by the object it creates, and objects made from that object (by
`derive`, `retainRuntime`, `copyRuntime`, `prepareWithRuntime`, `start`,
`restore`, `restoreCapsule`, `startExperiment` and `restoreExperiment`) may share
memory it allocated, so it must stay valid until `Host.destroy` returns, even
after that object is released. Every other allocator parameter (`output`,
`scratch`, `arena` and `Destination.encoded`) serves only that call: it must stay
valid until the call returns and the caller has released what it allocated. A
`[]u8` result is allocated with the call's allocator and released once by the
caller with it, with three exceptions: `Publication.checkpoint.state` is
allocated by the resident's retained allocator, the segment `pumpExperiment`
returns by the experiment's retained allocator, and the eight strings of a
`Manifest` are views into `Manifest.text`, which alone is released.

Other arguments are lent for the one call: slices of data and `[]u8` buffers the
caller owns, and `Capsule.Verifier` and `Capsule.SwitchOwner`, which a Host
operation takes directly and runs only inside that call. Their callbacks receive
values whose slices point into Kosmos memory and are valid only until the
callback returns: `Verifier.claim` receives two references and a `Capsule.Record`,
and `SwitchOwner.publish` receives a binding and the source and target bytes. A
host copies what it keeps.

Functions that take no Host (`Capsule.read` and `readCommand`, `Compiler.compile`
and `exportSource`, `Compiler.sourceReferences`, `Analysis.interpretation`, the `kosmos.Programs` builders and
the schema functions) reach no Kosmos object; besides bytes they may return a
decoded tree (`Capsule.Envelope`, `Capsule.Command`, `Compiler.Source`,
`Compiler.SourceReferences` or a Horos module) allocated entirely with the arena
the caller passes. The tree has no deinit, and a failed call leaves its partial
allocations in that arena. A checkpoint or capsule receipt is caller-owned bytes
and a ticket naming the state that issued it, and a transfer succeeds only for
the live state the ticket names, once. The ticket does not bind the bytes, which
stay the caller's.

`check-direct` decides this boundary from types at compile time with one walk
(`src/boundary/values.zig`) over the declarations of both roots, and its
negative controls are listed in [verification](verification.md). A function is a
Host operation when its first parameter is `*Host`, `*const Host` or `?*Host`;
`*Host` is accepted nowhere else except as the result of a function that takes no
Host. A Host operation's parameters may be values, handles, `[]const` data,
`[]u8` buffers, allocators and the two lent types; its result may hold only values,
handles and `[]u8`. A lent type is accepted only as a direct parameter of a Host
operation, never in an array, a field or a result. Its fields may hold one
`*anyopaque` context, skipped, and callbacks whose first parameter is that
context; every other field and callback parameter is walked. Callback
parameters travel from Kosmos to the host for the duration of the call: they may
hold values, `[]const u8` and constant slices of types the contract names, and
never an allocator, a mutable slice, a pointer or a slice of an unnamed Kosmos
type. Results of functions that take no Host may also be the listed decoded
trees or the static text returned by `Diagnostics.refusal`. The walk visits the declarations (methods,
constants and nested types) of every type the contract names, of the lent types
and of the decoded trees, and the fields of every type it reaches; its test
requires every Kosmos type it reaches without a name to have no declarations, so
no Kosmos method escapes the walk, and it visits no engine, session, resident or
preparation.

Every call resolves its handle in every build, with one bounds check, one load
and one compare. A stale, released, forged, cross-type or foreign handle is
refused with `InvalidHandle` and changes no object; a call made while another
call on the same Host runs, such as one from a callback or an allocator, is
refused with `Busy`; a full table refuses with `RegistryFull`. A failed creation
takes no slot or serial. A consuming operation retires its object on success.

`Host.destroy` ends the Host's lifetime. It enters the registry like every other
operation, so a `destroy` made from a callback or an allocator inside another
call returns `Busy` and destroys nothing. While `destroy` discards the live
objects the registry stays entered, so every call their callbacks or allocators
make returns `Busy`. Using a Host after `destroy` returns is a host contract
violation, like using any value after its `deinit`; Kosmos does not detect it.

Some results are narrower than the operations behind them.
`prepareWithRuntime` selects the `core` realization. `pump` returns `cut` with
the cut's status, guest work and trace; `observation` and `projection` report a
completed outer operation without its payload. `restoreExperiment` takes the
bytes `checkpointExperiment` returned. `kosmos.Diagnostics.statistics` returns
zeros until `observeStatistics` starts counting, and the counters end with the
resident, so read them before a retiring operation.

What remains the host's contract: one thread at a time per Host; no use of a Host
after `destroy` returns; the allocator rule above; each caller-owned result
released once, with the allocator that allocated it. A handle is not a secret: a
guessed value equal to a live handle of the right type acts on that object.

## Driving forms and cut counters

A host drives a resident either by one `publish(c, q)` or in two phases:
`beginAdvance(c, q)`, `pump` to the cut and `publish(.none, 0)`. Both forms
publish the same outcome, checkpoint, pending digest, request and guest work, and
report the same artifact and observation. Two counters that `runtimeBinding` and
`runtimeObservation` report are form-dependent metadata of how the host split its
publication into service advance commands:

- The guest revision counts advance commands that changed the guest. Two-phase
  driving submits one `advance{c, q}`. Publication submits a reply,
  `resume_yield` or cancellation at quantum zero and runs the quantum as a second
  advance, so such a publication whose run performs guest work counts two
  revisions where two-phase driving counts one.
- `RuntimeObservation.guest_work` is the guest work of the last advance command.
  `publish(.none, 0)` submits none and republishes the current cut with its work,
  which is how two-phase driving publishes the cut it pumped to and how a
  terminal cut is republished. At a terminal cut, `beginAdvance(.none, 0)`
  followed by `pump` re-runs the source observer. The cut carries its fresh trace
  and zero guest work. The guest revision and checkpoint bytes stay unchanged.
  Successful submission and pumping advance the generation and invalidate the
  preceding receipt.
  Other controls and positive quanta refuse with `InvalidState` at a terminal cut.

The generation counts the resident's own mutations and the outer revision counts
the core's exchanges; both depend on the form and on pumping. `restoreFloored`
restores a checkpoint with an outer revision floor F. The resident starts at the
larger of F and the outer revision `restore` gives it, so every later binding and
capsule it produces carries an outer revision of at least F. A host that restarts
a turn from its checkpoint passes one more than the outer revision of the turn's
last capsule, so outer revisions increase across the drivers of the turn. The
guest revision is not floored, and `restore` is `restoreFloored` with F = 0.
`residentRevision` reads a resident's current outer revision without moving it.
A direct resident reports the revision its move to the core gives it: the larger
of its floor and the revision of a core restored from a checkpoint. Direct pumps
do not advance it, so a capsule taken at that move carries the same revision. The direct
realization settles its cut where core publication does. No consumer compares
these counters across forms. Kosmos compares a guest revision only with one taken
from the same resident at the same cut (`realize` and its capsules, a trace and
its binding), and capsule and experiment restores take the recorded counters
without recomputing them. Protean 9.2.0 and its direct-driving branch persist
guest revisions only in capsules and traces taken at one cut, compare them only
with each other, and persist the guest work of a publication or of the cut event
of the same advance. A host that compares these counters between two runs must
drive both in one form. The driving-mode matrix pins both forms' counters.

No Host call takes a base-transition allowance. Kosmos bounds every call on an
authored root that cannot pause at `authoredCallLimit(bytes)`, 2^22 + 1024 × bytes
base transitions. `bytes` is the length of the call's input for start, restore and
restoreCapsule, and the canonical length of the resident's outer state when the
call begins for every other call; replay derives the same bound from the same
state. Bookkeeping grows with that state (realize, the costliest, measured about
58 base transitions per outer byte), so the bound scales with it and still stops
a looping helper. Kosmos measures that length only when a call reaches 2^22 base
transitions, so a call that stays below 2^22 never serializes its state. A call
that has already written its outer state when it reaches 2^22 fails internally,
keeps its predecessor and runs once more from that predecessor under the full
bound; it is charged the work of that single run. A call that reaches its bound
fails with `Limit`. A failed transactional call retains its predecessor and
charges the base transitions already executed. Internal steps of one call share
its bound. Packaged and built roots are unbounded. `pump` and `pumpExperiment` run exactly the host's slice,
never refuse for budget and resume on the next call, so pumped guest work is
never bounded. A one-shot `publish` with a nonzero quantum runs its guest steps
inside the call, so its guest work counts against the bound.
`Diagnostics.statistics` reports `call_transitions` and `peak_call_transitions`,
the sum and largest base work of the resident's Host calls, outside the stable
contract.

## Two checkpoint levels

`Host.beginAdvance` selects one guest command; `Host.pump` bounds base
work. A suspended pump is not a guest outcome. Only the actual published service
continuation exposes a guest cut. Recovery anchors retained during an unfinished
operation are validated but are not reported as its completed guest result.
The published service continuation carries one committed state. The preceding
command input remains available during the transition and publication handoff,
then retires when the new state becomes the service continuation. Native
publication transactions retain their own rollback custody until commit.
The service returns its retained state when finishing a terminal guest. This keeps
the recovery parameter live through its last ordinary base return, including
bounded cuts after the terminal-status check. The driver reports `closed` only
after that return; it does not serialize or expose the private return value.
The capsule regression transfers every bounded finish cut for completed, failed
and cancelled guests under both generic and specialized realizations, retiring
the source owner before each exact-custody restore.

`Capsule.Kind.guest_cut` carries canonical guest state and permits checked
hydration into an independently approved realization. `outer_execution` carries
the exact base checkpoint, initialization input while initialization is unfinished,
selected command, command disposition and realization identity. It restores only
the same artifact.
Both retain guest/outer revisions, exact dependencies and host provenance.
Initialization input is released after its first committed cut; rollback retains
it until that commit. Later capsules use the committed evaluator state and omit
the dead input. Older capsules that carry it are admitted without retaining it.

Raw guest state travels with its authenticated `ProducingRoot`. A build family
binds the producing source and Horos package. Authored families bind the source
record under the authored-root policy. Both authored capsule kinds use
`kosmos.runtime-capsule/2` and carry ordered artifact, guest and producing-root
references. Build capsules keep the two-reference v1 encoding. For a guest
capsule restored on a variant, the owner supplies its exact origin and a prepared
target from the same family. Reconstruction precedes the single custody claim.

Restore checks canonical content, identities, command shape, guest admission and
the available mapped source phases before calling the trusted custody verifier.
The verifier authenticates the exact capsule and target, current owner scope and
one-time import. Candidate construction finishes before that custody claim; no
fallible allocation follows it. This verifier is an environmental obligation,
not a cryptographic protocol supplied by Kosmos.

## Nonadvancing switches

`runtimeBinding` returns the current artifact, guest revision, outer revision and
resident generation. `realize` checks that complete binding under the resident
gate, reconstructs the source, hydrates a private candidate and compares canonical
guest bytes. It allocates source and target capsules before calling `SwitchOwner`.
No runnable candidate handle escapes.

The host callback must approve the target and bind the operation to its actual
work, pending-control disposition and publication authority. It returns:

- `rejected`: discard the candidate and preserve the source.
- `committed`: install the candidate without further fallible work, retire the
  source, preserve the guest revision and invalidate prior local receipts.
- `uncertain`: retain both private states and fence ordinary resident operations.
  `resolveRealization` presents the same bytes to the durable owner; it must
  resolve or replay the same publication. The host can also call
  `discardResident` and restore whichever capsule its durable store committed.

The expected environmental request identity is preserved because the guest
checkpoint is unchanged. Kosmos cannot determine whether a host has dispatched
that request; checking active/unknown delivery belongs to the enclosing owner.

## Semantic source and checked construction

`Compiler.exportSource(arena, runtime_bytes, digest)` admits its own copy of
the artifact, then reconstructs and checks an ordinary `kosmos.source-lower/2`
root or a `kosmos.source-relation/1` descendant. It returns `Compiler.ExportedSource` with the approved root in `approved_root` and
the whole source bundle in `source.lowering`. The bundle includes the emitter,
the selected module, guest scope, recovery interfaces and four helper images.
An ordinary root's direct lowering proof is `evidence.recovery`. A descendant
also carries its checked relation steps and final lowering proof in
`construction` and its lineage in `lineage`.

In the optional `kosmos_recovery` module, one function decides from the
artifact's compiler policy which compiler reads it, for `validateRuntime`,
`validateRuntimeAgainst` and `exportSource` alike, so export accepts exactly what
validation accepts. A `kosmos.source-lower/3` root exports as
`Compiler.Source.transport`: the selected module and every interface the
`.lowering` bundle has, with the complete transport proof as its canonical bytes in
`evidence.transport` (Horos recovery's `recovery_optimization.decode` reads them);
every other artifact exports as `.lowering`, exactly as in the ordinary module.
The proof's rule identifies structural fallback or scalar field reuse. For scalar
field reuse, the witnesses describe the field-to-move substitutions and the
correspondence maps their result through final coalescing. Both arms expose the
checked specialization in `evidence.derivation` when one was used. The benchmark records Horos's lowering decision as
`producer_outcome` alongside the rule from the checked proof.

A recovery derivation binds the recovery compiler's identity as its core. That
identity hashes the `kosmos.source-lower/3` policy, the ordinary core's source
digest, both Horos package identities and every Kosmos source that the recovery
emitter and validator import outside the ordinary closure, by path and content.
The build derives that set from the import graph: it follows every `@import` of a
`.zig` file from `semantic/recovery_compiler.zig`, including imports made by
ordinary closure files, whose content the core digest already binds, and hands
the remaining files to the recovery module. An import of the `runtime_sources.zig`
aggregator, which the recovery module shares with the ordinary module, binds the
aggregator itself and follows only the members the importing file names through
it; any other use of the aggregator follows every member. At this revision the set
is thirteen files: the six recovery sources, `runtime_sources.zig`,
`runtime_compiler.zig`, `trusted.zig`, `source_references.zig`,
`semantic_packaged.zig` and the interpreter's `prepared.zig` and `frame_layouts.zig`.
An added import or aggregator member joins the hashed set without editing a list.
`check-recovery-specialization` changes one byte of each hashed source and
requires the identity to change.

When validating a checked root, Kosmos checks its canonical bytes against the
retained digest and binds the main image and four helper images to the prepared
executables used by the driver. For a separately owned ancestor,
`validateAgainst` also compares the two bundles and checks the ancestor's
executables. Source export admits its own copy under the same 1 GiB limit so
the exported artifact can outlive the input.

`Compiler.compileRoot` emits a `kosmos.source-root/1` artifact from the declared
source, entries, helpers, roles and hook sites. The operator supplies exact root
artifact digests in `Compiler.ValidationPolicy.approved_roots` when validating,
exporting, deriving or preparing authored code. `admitRuntime` checks the digest
of the supplied bytes. The validation policy defaults to an empty approval list
and 64 million work units. Specialization has its own 8-million-unit default.

The checked compiler gives Horos specialization a 1 GiB live allocation
budget. Horos releases its construction scratch before validating the
derivation and releases its checker scratch before admitting the residual.
Kosmos independently validates the resulting specialization before returning
the artifact. `Compiler.compile` reports `Limit` when this budget is exhausted.

The producer's work is bounded too. Horos `specializeWithWork` charges source
admission, partial evaluation, the specialization identity and producer-side
validation to one caller allowance, including the record comparisons in the
derivation envelope and in each proof. Kosmos sets that allowance to three
source-work limits, one for each mandatory pass: admission, derivation and
self-validation. The passes draw on the shared allowance in order, so no single
pass is capped at one limit. Exhausting it returns `Limit` from
`Compiler.compile`. Kosmos then validates the result
under its own source-work limit, and compilation fails if that check exceeds
the limit.

The selected source is ordinary editable Horos data. Horos
`source.slice.extract` admits the complete module, extracts a selected
function's dependency closure and can require an effect-free slice.

`Host.deriveRecord(ancestor, output, guest_image, proposal)` accepts an ordinary
`kosmos.source-lower/2` root or a previously derived `kosmos.source-relation/1`
descendant of that root. It packages a proposed module and finite relation
steps as an admitted candidate. `Host.validateRuntimeAgainst` separately checks it against
the owner-selected ancestor. Derived artifacts use the `kosmos.semantic-artifact/3`
envelope and the `kosmos.source-relation/1` policy. Historical `/2` artifacts
retain their original decoding and verification rules. The enclosing owner
selects the approved root independently of the candidate.

The Horos relation checker reconstructs scalar simplifications, closed pure
inlining, private product coordinate permutations, catalog relocation and
existing specialization steps. It compares complete successor modules and
rejects unsupported changes. Kosmos then derives recovery mappings and checks
the final runtime and helper images against that source. Intermediate evidence
uses reconstructible canonical byte deltas; every reconstructed step remains
subject to the same checker. Resource exhaustion is not approval.

Evidence decoding retains each reconstructed byte buffer with its decoded source
module in the validation arena. Ordinary relation fields reuse their decoded
storage; encoded specialization proofs still use the Horos record decoder.
This avoids copying an already decoded source module for every ordinary relation
step. Decoding and independent relation validation retain their existing work
budgets, canonical-delta checks and complete source comparisons.

The internal `transformation.scalar` and `transformation.layout` construct
ordinary Horos producer programs; they are not public. Their inputs contain source records and selected objectives; their
outputs contain candidate source and relation records. Native compilation and
validation consume those outputs without choosing replacement code. Producer
execution, candidate admission, validation and retained-state realization are
separate operations.

An `Experiment` (`Host.startExperiment`, `restoreExperiment`, `beginExperiment`,
`pumpExperiment`, `experimentSegment`, `checkpointExperiment`, `experimentStatus`,
`releaseExperiment`) runs an unapproved candidate without live guest custody.
Its bounded pumps retain initialization, execution, observation and projection
progress. The enclosing owner must independently execute its approved reference,
admit and compare complete guest state, observation and work, and publish only
the reference successor. Finite agreement does not authorize an ordinary
realization switch. Real guest cancellation remains the reference owner's duty.

## Views and isolated interpretations

Guest views default to metadata (`Host.inspect`, described by `Views.schema`). `Host.inspectDetailed` accepts explicit
node, field and blob-range disclosure, reports value coverage, and includes the
schema information needed to interpret authorized values. Borrowed PST3 decoding
avoids copying an entire payload merely to inspect metadata; returned projections
own their disclosed data. Outer-capsule inspection exposes the selected
runtime's private execution state under a separate binding; it is not a
committed guest cut.

Complete guest snapshots require explicit `snapshot` disclosure together with
all graph nodes and all node values. The returned optional state owns its data
and reconstructs the exact canonical checkpoint under the same binding. Partial
scopes, bounded blob slices and outer-capsule snapshot requests are rejected.
The default path carries no snapshot and makes no full-payload copy. Disclosing
this state supplies analysis data; it grants no restore, execution or custody right.

`Analysis.interpretation(arena, guest_image, snapshot)` builds an ordinary pure
driver with an explicit
sequence of assumed replies, request history, guest-work allowance and stopping
disposition. It can start from admitted arguments or an admitted snapshot.
Unavailable replies remain unavailable; partial execution returns state for a
later hypothetical continuation. Generated source may instead compose disclosed
pure functions into its own interpretation. Neither source admission nor an
analysis result grants guest acquisition, settlement or custody.

The internal `analysis.hypotheticalReply` builder stops before applying a reply when its
guest-work allowance is exhausted. The multi-reply interpretation applies supplied
replies at pending requests without consuming guest work, including a retained
request with zero allowance; further guest steps still require remaining allowance.

## Consumer-aware program construction

The internal `transformation.consumer` authors a pure Horos program whose
`ConsumerInput` contains an immutable source module and selected consumer site.
It emits `Compiler.RecordProposal`: a candidate plus one finite
`inline_call` step per distinct producer/consumer call ID. Shared call records
still execute at each dynamic use. Horos's independent source relation checks
the actual records, fresh bindings, strict argument evaluation and complete successor.
The producer supplies no trusted purity or consumer-identity flags. This path
constructs a new guest program; it grants no live checkpoint or realization
transport for the original guest.

Successful proposal generation does not certify consumer-boundary eligibility.
`source.consumer.inspect` describes that boundary; independent relation validation
establishes each rewrite. The producer copies the selected closed term graph,
including bindings, conditionals, calls, failures, yields and product/sum
destructuring. Recursive calls retain their original targets. One fresh mapping
per inline step preserves shared records and lexical shadowing, while explicit
parameter bindings retain strict argument order and evaluation.

The shared product-to-Boolean example executes the producer itself on Kosmos,
decodes its proposal, independently validates it, and executes both callers on
dynamic inputs. Structural lowering removes two call entries from the selected
route (three to one), while total transitions increase from eleven to thirteen
because strict finite bindings remain. The other caller stays at three calls
and eleven transitions. The existing semantic compiler already optimizes both
versions; no additional backend speedup is claimed. In this sample, proposal
construction uses 6,643 or 6,469 base transitions, with 1,299 input bytes and
4,818 output bytes.

Horos's logical-context examples also run through the ordinary Session owner.
They retain explicit Reader values across yield and fresh-instance restore,
restore the outer scope, isolate branch annotations, and give cleanup the
snapshot retained at protection establishment. For counts zero, four and
twelve, replacing the current frame keeps checkpoint size at 109 bytes;
retaining snapshots produces 109, 209 and 410 bytes. Graph/control and requested
allocator bytes are reported separately. These finite observations establish
neither constant physical memory nor persistent sharing.

## Evidence and physical limits

The internal [request-checked replay](diagnostic-replay.md) adds a distinct
operation; it is reachable through the in-repository example, not the public module. It checks exact effect/payload bytes before response admission,
preserves yielded starts, and selects observation/snapshot capture at construction.
Its runnable example composes existing views, isolated experiments and publication
retry without adding live dispatch or runtime approval authority.

The pure hypothetical-reply example admits argument and reply bytes against the
embedded guest schemas before using them. Malformed values fail the analysis;
valid assumptions remain explicitly hypothetical and confer no live authority.
Its value parser is ordinary Horos code, checked against Horos's independent
native admission rules, and does not add a native service to the example.

The source package also retains `src/semantic-core.kar` for authenticated
downstream consumers. `src/semantic_packaged.zig` checks its exact source,
compiler-package, Zig-version and content bindings before emitting those bytes.
This avoids recompiling the unchanged host generator for each consumer. The
fingerprints select previously checked content; they are not translation proof.
Ordinary runtime builds use the retained core by default.
`check-semantic-driver` compares the retained bytes with a freshly compiled,
admitted and independently validated result.

After changing the semantic source, run `zig build semantic-artifact
-Doptimize=safe`, copy `zig-out/semantic-core.kar` to `src/semantic-core.kar`,
update the source/content/compiler bindings in `semantic_packaged.zig`, and run
`zig build check-semantic-driver -Doptimize=safe`. The downstream emitter fails
closed on stale bindings and prints the current digests to aid that update.
Changing a fingerprint without rebuilding cannot pass the byte comparison.

`check-native` runs the behavioral and lifecycle regressions on the public
semantic runtime, plus differential comparisons with the immutable native oracle;
`check-semantic-driver` covers artifact admission, recovery, capsule custody and
resident switching. `check-publication` retains the historical public byte,
large-state and allocator-failure obligations. `check-kernel` compares ABI 7 native
and WASM boundaries and includes native-specialized to generic-WASM continuation.

The shipped WASM default and qualification harness allow 128 MiB of working
allocation. The kernel initially reserves at most 1 MiB of working backing and
grows physical memory as needed; the allowance does not eagerly reserve 128 MiB.
The previous 8 MiB harness budget did not cover the complete qualification
workload. This is a physical cost increase; guest semantics and ABI3
formats do not change. Capacity-failure checks still lower arenas to zero or to
measured live usage. Native allocation counters are not RSS measurements.

[Semantic economy measurements](semantic-economy.md) report matched native,
bootstrap, generic, specialized and instrumented runs, including construction,
validation, publication, restore, memory and amortization costs.

These mechanisms do not by themselves establish Protean workspace integration,
bilateral mobility, all platform qualification, useful end-to-end specialization
economics or observed model effectiveness. Those require their owning integration
tests and measurements; the local capsule verifier tests use an in-memory owner.
