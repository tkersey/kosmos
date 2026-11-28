# Executable guest semantics

The public guest facade has two realizations of one guest semantics. The
semantic core runs `semantic/service.zig` as ordinary Horos code on
`base/session.zig`; the build emits `semantic-core.kar`, and adding a guest image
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
and `Compiler.validate` separately check the exact source, specialization
derivation, lowering evidence and recovery helper images; both call the
`validate` of the module's compiler. The execution owner must approve that
artifact and the work in which it will execute. Artifact bytes, hashes and
capsule provenance fields confer no external authority.

`Host.prepare` admits an application image and inspects its admitted program
before selecting an evaluator. `Host.prepareGuest(prepared, allocator, image)`
admits another image under the runtime artifact that `prepared` holds, and
`Host.prepareWithRuntime` under a `RuntimeArtifact` handle; both select the
`core` realization. Every preparation, resident and experiment holds its own
references, so the handles a host releases do not affect live objects made from
them.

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
sparse Patricia maps. Source updates rebuild the affected paths. The base keeps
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

Frames use one sparse map whose entry is either an ordinary guest value or a raw
scalar `(schema, bits:u64)`. The map owns key uniqueness and the tagged entry
contains exactly one representation. Define `E(n)[i] = (n / 256^i) mod 256`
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
- `clear` removes the entry; `retain` selects the live keys from this one map.
- `to_public` traverses the map in key order and materializes raw entries while
  emitting ordinary guest bindings. `valid` independently rejects malformed map
  structure, including duplicate keys. Guest admission then checks the
  reconstructed schema, width, layout, liveness and ownership.
- Continuation cloning walks frame bindings directly in key order, retaining the
  reference accumulator's prefix and repeated occurrences. Reference rebasing
  applies the existing NodeRef map once, retains raw scalar tags and all 64 bits,
  and rebuilds only changed leaves and their ancestors. Unchanged subtrees, frame
  metadata and the lexical owner sequence are reused. Nonempty mappings still
  require a full retained-binding traversal. Public projection and the independent
  clone-phase validator remain separate from these operations.

Hydration wraps each admitted ordinary binding in the ordinary-value variant, making every
admitted guest cut available to either realization. This is a rule argument
about these operations, not a universal claim inferred from benchmark samples.
`frame_tests.zig` challenges mixed writes, clears, pruning, old versions and
duplicate-key trees. The former cross-map overlap state has no representation in
a valid single map. `scalar_tests.zig` compares arithmetic to Horos's independent scalar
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

## Direct realization

A preparation's realization is `core`, `direct` or `lockstep`.
`Host.prepare(allocator, image, realization)` selects it with the builtin core;
`kosmos.default_realization` is `direct`. `Host.prepareWithRuntime` and
`Host.prepareGuest` select `core` for every artifact, including the packaged
one, and `Host.derive(prepared, realization)` makes a preparation with another
selection. `Host.preparedRealization` reads it. The retained artifact is the
core used for lockstep and fallback. Residents and `kosmos.invoke(scratch,
output, command, realization)` follow the selection. The internal
`session.Session` is always the semantic core. The `kernel-realization` build
option selects the realization of the ABI 4 kernel and the native fixture peer;
ABI 4 exports and formats do not change.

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
through Host operations on a `kosmos.RuntimeArtifact` registry handle
(`prepareWithRuntime`, `copyRuntime`, `encodeRuntime`, `runtimeManifest`, `runtimeImage`,
`approvedRootIdentity`, `validateRuntime`, `validateRuntimeAgainst`,
`deriveRecord`, `startExperiment`, `restoreExperiment` and `realize`) or by
passing artifact bytes to `Compiler.validate` and `Compiler.exportSource`,
which admit their own copy. A preparation's runtime and a running session's
`driver.selected` are internal handles, and the driver derives its artifact
identity, bridge program identity and hooks from its handle at each use rather
than keeping copies. A closure function that needs an `artifact.Admitted` receives one
rebuilt from the handle's core, never a caller's value, so qualification checks
the core a handle executes when an execution is constructed (see below) and
ancestry is judged by executed identities.
`approvedRootIdentity` fails only with `InvalidState` for a released or null
handle. A null runtime handle is unqualified.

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

An open transaction pins its execution's realization. `coreSession` is the one
operation that replaces an execution's engine (the direct fallback, or a
lockstep moving to its reference session); it derives from the engine's own
journals whether a transaction is open and, if one is, refuses with
`InvalidState` and leaves the engine and the transaction as they were. An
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
A
direct or lockstep realization starts or restores only for a preparation whose
runtime artifact has exactly that identity. Every other interpreter artifact,
including specialized, instrumented and recovery-derived artifacts and every
interpreter that Protean rewrites, runs only on the semantic core. Selecting
`direct` or `lockstep` for one fails with `RealizationUnqualified` before the
start or restore allocates or takes any guest step.

`Execution.admit` is that admission. `Execution.start`, `Execution.restore` and
`Execution.resumeCapsule` apply it first, and every `Resident` constructor
applies it before it allocates or consumes capsule custody. The direct session
constructor also takes the `Prepared`, not the bare guest, and performs the same
check, so `Lockstep`, the kernel, the benchmarks and the direct session's
internal callers cannot skip it. A capsule carries the core's execution, so
`Host.restoreCapsule` always resumes on the core:
an unqualified `direct` or `lockstep` selection is refused with
`RealizationUnqualified` and the capsule's custody stays unconsumed, and a
qualified one resumes on the core, as the direct realization's own capsule
operations fall back to it.

Changing the packaged core changes its identity, and the direct engine is then
unqualified for it. The artifact's manifest binds the digest of the semantic
source closure (`semantic/source_identity.zig`), so every edit to that source
produces a new packaged artifact. The packaged core keeps the Kosmos 9.3.0
closure and artifact (`07f2541d…`) byte for byte, so legacy outer-execution
capsules, which restore only on their exact origin artifact, still restore.
Re-qualification requires the lockstep roots (`check-direct` and
`check-lockstep`) to pass against the new core and the pin to be updated to its
digest; `check-direct` fails while the pin differs from the builtin artifact's
admitted identity or the packaged digest.

Both realizations share one canonical guest representation. The direct engine
stores the same `graph.Node` records and activation frames that PST3 names,
projects them through the same canonicalization, and admits every published cut
with `state_admission.validateAdmitted`, exactly as the core's guest cut does.
A cut that the core refuses to publish, such as the cancellation cut of an
in-flight owned disposal, is refused by the direct realization with the same
error. Restore admits the PST3 the same way, so either realization resumes the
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

The direct realization has no outer execution. `beginAdvance`, `pump`, capsules,
`runtimeBinding`, `runtimeBytes`, `runtimeObservation` and `realize` first fall
back to the core at the current guest cut: the core is restored from the direct
realization's canonical checkpoint and the resident continues on the core. An
unfenced lockstep resident drops its direct candidate. The guest state, expected
reply, generation and existing checkpoint receipts are unchanged by the fallback.
The restored core takes the guest work and guest revision of the direct
realization's last cut, which the direct session settles exactly where the core
settles a cut, so `runtimeObservation` and `runtimeBinding` report the last cut
as a core resident with the same history does; only the outer revision, which
counts the core's own exchanges, starts again at the restore.

Neither realization publishes some cuts, such as the cancellation cut of an
in-flight owned disposal (`InvalidScope`). A lockstep resident at such a cut
falls back by dropping its candidate, as at any other cut.

This is a known difference between the realizations. A direct resident reaches
such a cut only through a publication without a checkpoint, and its fallback
cannot project the cut. Every core-only operation (`runtimeBinding`,
`runtimeObservation`, `runtimeBytes`, `realize`, `beginAdvance`, `pump` and
`publishCapsule`) is then refused with `UnprojectableCut`, and the resident stays
on the direct realization with its cut unchanged, so later publications continue
it as before. A core resident at the same cut still reports its binding,
observation and artifact bytes and drives in two phases; neither realization can
publish a capsule of that cut. The difference is unreachable for a host that
publishes every cut with a checkpoint, because that publication is refused and
rolled back before the resident reaches the cut, and for the ABI 4 kernel, which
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
it, and from then on every operation, including those that would fall back to
the core, is refused with `RealizationDiverged` or `CertificationFenced`
respectively. `Host.abandon` is the only operation that releases a fenced
resident; the host then resumes the guest on the core from its last certified
cut or another checkpoint it holds.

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

## Ownership boundary

The host contract is every public declaration of `root.zig` and
`recovery_root.zig`; Kosmos has no other public surface. The generated
[host API reference](host-api.md) names every declaration with its exact type
and errors, and `check-host-api` fails when it differs from the declarations.
Only values and handles cross. The one pointer is `*Host`: `Host.create` returns
it, and every Host operation takes it as its first parameter.

Preparations, residents, runtime artifacts and experiments live in the Host's
registry and cross as `Prepared`, `Resident`, `RuntimeArtifact` and `Experiment`
handles: a 16-bit slot and a 48-bit serial that a process issues once.
`Host.Capacities` fixes each table; `experiment` defaults to 0. A capacity may be
zero; that kind then refuses creation with `RegistryFull` and every handle with
`InvalidHandle`.

Every allocator passed to a Host operation must stay valid until `Host.destroy`
returns. Objects made from other objects (`derive`, `retainRuntime`,
`copyRuntime`, `prepareGuest`, `prepareWithRuntime`, `start`, `restore`,
`restoreCapsule`, `startExperiment` and `restoreExperiment`) may share memory
that their source allocated through its own allocator, so releasing the object an
allocator came with does not end that allocator's obligation. Each `[]u8` in a
result is allocated with the allocator passed to that call and is released once
by the caller with it; the exceptions are `Publication.checkpoint`, whose state
the resident's allocator allocates, and the segment `pumpExperiment` returns,
which the experiment's allocator allocates. `Manifest.text` owns every string of
a manifest.

Other arguments are lent for the one call: slices of data and `[]u8` buffers the
caller owns, and `Capsule.Verifier` and `Capsule.SwitchOwner`, which a Host
operation takes directly and runs only inside that call. Their callbacks receive
values whose slices point into Kosmos memory and are valid only until the
callback returns: `Verifier.claim` receives two references and a `Capsule.Record`,
and `SwitchOwner.publish` receives a binding and the source and target bytes. A
host copies what it keeps.

A Host operation's result holds no pointer, slice or allocator except `[]u8`.
Functions that take no Host (`Capsule.read` and `readCommand`, the `Compiler`
functions, the `Views` and `Analysis` builders, `Transformation.consumer`,
`invoke` and the schema functions) reach no Kosmos object; besides bytes they may
return a decoded tree (`Capsule.Envelope`, `Capsule.Command`, `Compiler.Source`,
`Compiler.SourceReferences` or a Horos module) allocated entirely with the
allocator the caller passes. Pass an arena: the tree has no deinit, and a failed
call leaves its partial allocations in that allocator. A checkpoint or capsule
receipt is caller-owned bytes and a ticket naming the state that issued it, and a
transfer succeeds only for the live state the ticket names, once. The ticket does
not bind the bytes, which stay the caller's.

`check-direct` decides this boundary from types at compile time (see
[verification](verification.md)). A function is a Host operation when its first
parameter is `*Host`, `*const Host` or `?*Host`; `*Host` is accepted nowhere
else except as the result of a function that takes no Host (`Host.create`). Lent types are accepted only as direct
parameters of Host operations. Callback parameters travel from Kosmos to the
host and may hold only constant slices, never an allocator, a mutable slice or a
pointer. Host results may hold only `[]u8`, and only the listed decoded trees may
hold other slices.

Every call resolves its handle in every build, with one bounds check, one load
and one compare. A stale, released, forged, cross-type or foreign handle is
refused with `InvalidHandle` and changes no object; a call made while another
call on the same Host runs, such as one from a callback or an allocator, is
refused with `Busy`; a full table refuses with `RegistryFull`. A failed creation
takes no slot, and a consuming operation retires its object only when it
succeeds.

`Host.destroy` ends the Host's lifetime. It enters the registry like every other
operation, so a `destroy` made from a callback or an allocator inside another
call returns `Busy` and destroys nothing. While `destroy` discards the live
objects the registry stays entered, so every call their callbacks or allocators
make returns `Busy`. Using a Host after `destroy` returns is a host contract
violation, like using any value after its `deinit`; Kosmos does not detect it.

Some results are narrower than the operations behind them. `prepareGuest` and
`prepareWithRuntime` select the `core` realization. `statistics` returns zeros
until `observeStatistics` starts counting, and the counters end with the
resident, so read them before a retiring operation. `pump` returns `cut` with the
cut's status, guest work and trace; `observation` and `projection` report a
completed outer operation without its payload. `restoreExperiment` takes the
bytes `checkpointExperiment` returned.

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
  terminal cut is republished. `beginAdvance(.none, 0)` is an advance of zero
  work, so after it the reported work is zero.

The generation counts the resident's own mutations and the outer revision counts
the core's exchanges; both depend on the form and on pumping. The direct
realization settles its cut where core publication does. No consumer compares
these counters across forms. Kosmos compares a guest revision only with one taken
from the same resident at the same cut (`realize` and its capsules, a trace and
its binding), and capsule and experiment restores take the recorded counters
without recomputing them. Protean 9.2.0 and its direct-driving branch persist
guest revisions only in capsules and traces taken at one cut, compare them only
with each other, and persist the guest work of a publication or of the cut event
of the same advance. A host that compares these counters between two runs must
drive both in one form. The driving-mode matrix pins both forms' counters.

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
  resolve or replay the same publication, never start another operation.

The expected environmental request identity is preserved because the guest
checkpoint is unchanged. Kosmos cannot determine whether a host has dispatched
that request; checking active/unknown delivery belongs to the enclosing owner.

## Semantic source and checked construction

`Compiler.exportSource(arena, runtime_bytes, digest)` admits its own copy of
the artifact, then reconstructs and checks an ordinary `kosmos.source-lower/2`
root or a `kosmos.source-relation/1` descendant. It returns `Compiler.Source`,
the whole source bundle as a value in the arena: the approved root, the emitter,
the selected module, guest scope, recovery interfaces and four helper images.
An ordinary root's direct lowering proof is `evidence.recovery`. A descendant
also carries its checked relation steps and final lowering proof in
`construction` and its lineage in `lineage`.

In the optional `kosmos_recovery` module, `Compiler.exportSource` exports a
`kosmos.source-lower/3` root, and its `Compiler.Source` holds the selected module
and the complete transport proof in `evidence.recovery`. The rule identifies structural fallback or
scalar field reuse. For scalar field reuse, the witnesses describe the
field-to-move substitutions and the
correspondence maps their result through final coalescing. Both source bundle
types expose the checked specialization in `evidence.derivation` when
one was used. The benchmark records Horos's lowering decision as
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

A fixed work limit bounds validation of `kosmos.source-relation/1` lineage.
Source roots use the limits of their compiler policy. Neither limit is public.

The checked compiler gives Horos specialization a 1 GiB live allocation
budget. Horos releases its construction scratch before validating the
derivation and releases its checker scratch before admitting the residual.
Kosmos independently validates the resulting specialization before returning
the artifact. Exhausting the producer budget returns `Capacity`.

The producer's work is bounded too. Horos `specializeWithWork` charges source
admission, partial evaluation, the specialization identity and producer-side
validation to one caller allowance, including the record comparisons in the
derivation envelope and in each proof. Kosmos sets that allowance to three
source-work limits, one for each mandatory pass: admission, derivation and
self-validation. The passes draw on the shared allowance in order, so no single
pass is capped at one limit. Exhausting it returns `RelationLimit` or
`SpecializationLimit` without an output. Kosmos then validates the result
under its own source-work limit, and compilation fails if that check exceeds
the limit.

The selected source is ordinary editable Horos data. Horos
`source.slice.extract` admits the complete module, extracts a selected
function's dependency closure and can require an effect-free slice.

`Host.deriveRecord(ancestor, output, guest_image, proposal, options)` accepts an ordinary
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

Guest views default to metadata (`Host.inspect`). `Host.inspectDetailed` accepts explicit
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

The internal `hypotheticalReply` helper stops before applying a reply when its
guest-work allowance is exhausted. The multi-reply interpretation applies supplied
replies at pending requests without consuming guest work, including a retained
request with zero allowance; further guest steps still require remaining allowance.

## Consumer-aware program construction

`Transformation.consumer(arena)` authors a pure Horos program whose
`Transformation.ConsumerInput` contains an immutable source module and selected consumer site.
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
large-state and allocator-failure obligations. `check-kernel` compares ABI 4 native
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
