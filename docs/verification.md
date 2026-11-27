# Verification boundaries

[TigerStyle](https://github.com/tkersey/kosmos/blob/main/docs/tiger-style.md) adds a concurrent development-source gate. Its native
auditor self-tests and full-source audit of the committed candidate must pass
along with all existing runtime qualification lanes. `Complete qualification` requires both results.
Runtime qualification retains its 600-second workflow budget; TigerStyle is
exempt from that budget and has an independent 10-minute job timeout.

The native roots preserve the evaluator and language contracts:

- `check-storage`: current base storage and allocation contracts.
- `check-native`: shared native source/session/restore checks and storage tests.
- `check-publication`: the public-module subset for predecessor large-state
  recovery, typed/encoded native invocation, explicit finite decoder budgets,
  receipt generations and issuers, and publication/restore allocation failures.
  It also rejects insufficient caller capture bounds during implicit disposal
  and restores valid failure, fault and cancellation cleanup through direct,
  nested and closure calls, injected computations, nested captured tokens and
  deep and shallow nested same-family handlers. Explicit disposal, ordinary resume and successor
  resume preserve cleanup; restored and uninterrupted terminal bytes agree.
  Owned answers returned by cleanup during explicit disposal are themselves
  disposed, including across checkpoint restoration and cancellation. Encoded
  publication accepts an exact final-byte output budget; staging uses the
  resident allocator, and insufficient output capacity preserves retry state.
- `check-zig17`: native subprocess checks of actual activation-view borrow
  invalidation, including expected assertion failures and leak-free valid paths.

The aggregate `check` includes the entire `check-native` root, including
`check-publication`.

The direct realization has its own required roots. `check-lockstep` composes
both:

- `check-direct`: the 11 economy workloads in lockstep at every cut for
  unbounded, 256 and quantum-one drives, restoring both realizations from each
  admitted cut; identical resident transcripts and receipts for the core, direct
  and lockstep realizations; certification of a direct segment on the core, a
  fenced mismatch and recovery from the last certified cut; certification bound
  to the resident's own guest and interpreter; fallback to the core at a guest
  cut; a diverged lockstep refusing every resident operation and the core
  fallback until `abandonFenced`; the kernel's close abandoning a fenced resident
  and freeing the resident slot; linear decoding of encoded collection elements
  and checkpoints that do not re-derive schema facts; a lockstep restore whose
  cut comparison exhausts memory at every allocation; 256 pinned fuzz seeds; 48
  pinned resident simulation seeds and the 47 recorded traces of re-injected
  defects (below); public declarations that reach an artifact core,
  `artifact.Admitted` or `trusted.View`, and three compile-fail controls for the
  label forgeries a host could write before the handle was sealed; the custody
  inventory rule and the host-contract surface (below); every engine transaction
  settling only on its issuer and refusing a released one under the ledger; a
  capsule receipt and a checkpoint receipt published under the ledger and
  reaching their storage through `tenure.unseal`, the capsule receipt refused
  once released; a running session whose runtime handle is released or null
  returning `InvalidState` from its cut check, run and checkpoint; for an interpreter
  artifact other than the pinned core, refusal of the direct and
  lockstep realizations by the direct session, lockstep, execution, resident and
  capsule entrances before any allocation or custody consumption, and refusal of
  certification, while the same `Prepared` still runs on the core; a
  `Prepared.Guest` shared through `Prepared.initWithGuest` publishing identical
  transcripts and receipts on the core, direct and lockstep realizations, and the
  same guest shared with a rewritten interpreter through
  `Prepared.initWithGuestAndRuntime` refused by every direct and lockstep
  entrance with `RealizationUnqualified`; that a stored
  identity label beside the executed core cannot qualify it, nor validate a
  derivation through the public `RuntimeCompiler` against another root; and
  equality of the pin with the builtin artifact's admitted identity and the
  packaged digest.
  It also witnesses publication as the core's driving form (below), and that the
  packaged core keeps the Kosmos 9.3.0 artifact identity, on which an
  outer-execution capsule written by Kosmos 9.3.0, as Protean 9.2.0 writes it,
  restores and continues to the same outcome and receipt bytes.
  `-Ddirect-group=generated` selects the 256 fuzz seeds and the resident
  simulation in `test_direct_generated.zig`, `-Ddirect-group=fixed` everything
  else; CI runs each in its own lane, and `check-direct` without the option runs
  both.
- `check-lockstep-portable`: `source_agreement.mjs` and `kernel.mjs` with the
  lockstep realization in both the native peer and the WASM kernel. Every PST3
  restore, quantum-one frontier, cancellation frontier, request, reply,
  native/WASM transfer and switch case in those roots therefore also compares
  the core and the direct engine. `-Dsource-group` partitions the source fixtures
  as for `check-source`, and CI runs each of the three groups in its own lockstep
  lane.

The lockstep realization compares, at every published cut, rejection names,
guest work, the complete admitted canonical PST3, the outcome and the pending
request, and fails with `RealizationDiverged`. The fuzz generator composes
checked arithmetic, conditionals, bounded recursion, helper calls, external
requests, yields, deep linear and multi-shot handlers, clause disposal,
protected bodies with effectful cleanup, product unpacking, distinct linear
computations held across a request, an encoded sequence of variants drained by
pops, switches and product unpacking, and failures. Its driver draws quanta
(including zero, one and unbounded), replies, malformed and misbound replies,
cancellations at progressed, yielded and requested cuts followed by quantum-one
unwinding, replies published at quantum zero and sometimes cancelled before
their continuation runs, and restores, and counts cuts that neither engine
projects. Seeds 1 through 256 are pinned.

Protean drives roots either by one `publish(c, q)` or in two phases. The
driving-mode matrix in `check-direct` restores a cut and compares four runs of
each control: two-phase core driving (`beginAdvance(c, q)`, `pump(k)` to the
cut, then `publish(.none, 0)`), core publication, direct publication and
lockstep publication. Controls are none, `resume_yield`, text and byte
cancellation, the valid reply, a reply bound to another request and a reply that
fails its result schema, at quanta 0, 1 and 256. Two-phase driving uses base
quanta 65536 and, at quanta 0 and 1, base quantum 1; a 256-transition segment
pumped one base transition at a time takes seconds per cut and is not run. The
runs must agree byte for byte on the outcome, the receipt checkpoint, its pending
digest, the request identity, the guest work (for two-phase driving, that of the
cut event) and every rejection name, and every rejected reply is retried on the
same resident. After each run the matrix reads `runtimeBinding` and
`runtimeObservation`: the artifact reference and the observation must agree
across forms, and the guest revision and last-cut guest work must equal the
counts that its driving form defines (see
[driving forms](executable-semantics.md#driving-forms-and-cut-counters)). Inputs are the cuts of six economy workloads (every fourth of
`long_cleanup`), a chain of bitwise operations that the direct engine batches,
and the captured PAREDROS W6 empty check (its PST3, at its first cut and each
of its three requests answered with the captured ERS3 replies). Cuts are
collected on the core. The same runs compare a reply at quantum zero
followed by cancellation at 256, a start followed by `publish(.none, 0)`, and a
restored cut of every outcome kind followed by `publish(.none, 0)`; terminal
cuts compare the three publishing realizations, because `beginAdvance` refuses
a terminal session that publication republishes. A step at quantum 64 followed
by `publish(.none, 0)` from the multi-shot and handler cuts witnesses the
last-cut guest work that only the published form keeps. Further witnesses transfer a
direct receipt and resume it on the direct realization before and after a
forced core fallback, with an unchanged transcript, and inject every allocation
failure into a direct reply or cancellation publication and require the cut and
its binding unchanged and the retry identical.

A direct resident's runtime observation after fallback must equal a core
resident's with the same history, and a lockstep resident must publish and
leave, through core-only operations, the cancellation cut of an in-flight owned
disposal that neither engine publishes, exactly as a core resident does, reached
from its restored predecessor and from the start without receipts. At that cut a
direct resident must refuse every core-only operation with `UnprojectableCut` and
then finish exactly as the core resident, which serves its binding, observation,
artifact bytes and two-phase driving.

Five further mutations were each caught before being reverted: a direct reply
that charged one transition (the matrix, on guest work); a direct scalar batch
that ignored the remaining quantum (the matrix at quantum one, on guest work and
the receipt); a publication that committed before `finishPublication` (the
allocation-failure witness, on the unchanged cut); a checkpoint transfer that
compared an absent outer revision (re-entry after fallback); and a changed
semantic-core emission (the 9.3.0 identity and capsule witnesses, which fail on
the artifact whose manifest bound an edited source closure).

Three deliberate direct-engine mutations were each caught by `check-direct`
before being reverted: a deep `resume_value` that skipped handler reattachment
(economy workloads and fuzzing), a reversed disposal order of a discarded
frame's owned values (fuzzing), and an off-by-one field binding in
`unpack_product` (fuzzing). The disposal-order mutation was not observable in
the earlier corpus, where discarded frames held at most one distinguishable
owned value; the generator's distinct held computations and quantum-one
unwinding make that order part of the compared canonical cuts.

The resident simulation in `src/direct/simulation.zig` drives real residents
from one seed. It draws a generated program, whose entry also drains an encoded
sequence of variants through pops, variant switches and product unpacking, or
the cleanup-disposal-owned fixture, whose drive steps to a drawn transition
count and cancels there at quantum zero; an interpreter (the pinned core, a
rewritten interpreter, or the rewritten interpreter relabelled the only way a
host can, by a handle literal around its sealed pointer); a subject realization;
and a preparation:
from the image through `Prepared.initWithRuntime`, or from one admitted
`Prepared.Guest`, released before the run, that the oracle shares through
`Prepared.initWithGuestAndRuntime` and the subject through the same constructor
or, for the pinned core, `Prepared.initWithGuest`. Version 1 traces, recorded
before that dimension, replay as image preparations. A core resident over the
same interpreter is the oracle, and both receive the same events: publications
of every control at drawn quanta, a publication or restore under an injected
allocation failure, restores and capsule resumptions on a drawn realization,
core-only observations, certification of recorded segments (genuine, from a
foreign start cut, or with altered guest work), and, for a lockstep subject, a
stale direct candidate. After each event executable laws check agreement with
the oracle, admission (including the realization each constructor selects),
resource failures, ownership (every allocation released once, and every session
used and released only through its current copy), the fence, certification,
fallback counters, lockstep statistics, the `ElementOffsets` bound of one list
per live container, kernel slot close and compiler ancestry;
each law names its source. The fallback law accepts a direct resident's
`UnprojectableCut` exactly when the core resident's projection of the same cut
also refuses, and rejects an observation served at a cut the core cannot
project. A cost law compares evaluation and checkpoint
projection allocation for the program with and without 64 unused catalog
schemas. A label law runs before the first entrance and compares the labels
every decision reads with the bytes that actually run, for each artifact the run
uses (the subject's and the oracle's runtime, a drawn root and a drawn label
artifact): the identity must be the digest of the encoded content and the encoded
length its length, and the manifest image and program identity must be those of
the program the core's executable runs, as each helper's must be its helper
executable's. The ancestry law relabels the drawn root by a handle literal and
requires both compilers' approved roots to be its executed identity and to
refuse a released handle with `InvalidState` after the ledger refuses that
handle as released, and the derived artifact to validate against it exactly
when it is the packaged parent.
Every run records a trace of its program images and events, and a
recorded trace replays independently of the generator.

Custody is a heap object or reference-counted core that a public value releases
by following a pointer it stores. In test builds every Kosmos-owned holder of
custody carries a tenure from `interpreter_v2/tenure.zig`, and the simulator's
ledger decides every use of one. A simulation installs its ledger before it
prepares its guest, its subject and oracle preparations and its residents, and
removes it only after it has retired both residents and released both
preparations, so the ledger
covers construction, every event, the final drain and retirement. The ledger
gives each new holder a serial and an epoch. Under an installed ledger a tenure
is admitted only when the ledger issued its serial and records it live at the
tenure's epoch: a retired serial, a serial the ledger never issued, a serial of
another ledger and the bytes of a freed or overwritten holder are refused as
released, and a copy whose epoch a newer copy has passed is refused as stale.
The one tenure no ledger issued, that of a holder built before any ledger was
installed (the simulator's long-lived interpreter handles), is admitted, as it
is outside the simulator, and its advance and release never write the ledger, so
it cannot make the holder the ledger issued serial 0 look stale or released. A
holder's own methods check its tenure first and
advance it when they change what it holds; every other reader obtains the
holder through one checked accessor, `tenure.held`; and every release retires
the serial first, through the holder's tenure or its release form,
`tenure.released`. A refused call returns `InvalidState` or a neutral value
before it reads, writes or frees through the holder, and the ownership law
reports the misuse at the event where it occurs. Misuse found while retiring the residents after
the last event becomes the run's ownership violation, so the report still
returns. Other builds carry an empty tenure whose checks are constant.

A sealed receipt's handle is the address of its storage and the storage holds
the receipt's tenure, so a stale handle whose storage had been given to another
holder would read that holder's bytes as its tenure and, if they read as a live
or untracked tenure, release it. A handle's provenance, its type and whether its
storage is still allocated are therefore decided from the quarantine, never
from the storage's bytes.
`Ledger.install` takes the `tenure.Quarantine` through which the subject
allocates, which keeps every freed block mapped and filled with `0xaa` until the
quarantine is released, so while it is held the quarantine never reuses one of
its addresses and reading a freed holder's tenure reads poison instead of
faulting. A quarantine cannot be released while a ledger relies on it. The
ledger's precondition is that, while it is installed, every handle used was
created through its quarantine while the quarantine was held, and the memory of
a sealed storage that the quarantine still holds live is given to no other
holder. The quarantine does not establish it: a handle created before its
ledger was installed, or through an earlier quarantine since released, whose
memory has returned to the backing allocator, may share its address with a
receipt the quarantine places, and an allocator layered over the quarantine can
hand out a block the quarantine still holds live. The simulator allocates its
subject, its oracle and every capsule receipt through its quarantine, directly
or through allocators that pass every allocation and release straight to it,
and releases the quarantine only after removing the ledger. Transactions do not
rely on the precondition: each binds its issuer's tenure identity, because a
value-typed issuer's stack slot is reused whatever the allocator.

A sealed handle's storage is allocated and released by `tenure` itself.
`tenure.create(Handle, allocator, fields)` allocates exactly one
`Handle.Storage` through `allocator`, stores `fields` in it (a
`tenure.Fields(Handle)`, which has every field of the `Storage` except
`allocator` and `tenure`), sets its `allocator` to the allocator it allocated
through and its `tenure` to a newly issued one, and returns it as a `*Handle`.
A caller therefore cannot give a receipt a copied tenure, or a release
allocator other than the one that allocated its storage. No other function
makes a sealed handle, and both receipt issuances, in `makeReceipt` and
`publishCapsule`, call it. A receipt's release reaches its storage through
`tenure.unseal` and frees it with `tenure.destroy(Handle, storage)`, which
destroys exactly one `Handle.Storage` through the storage's `allocator`. That a
handle comes from `tenure.create` as its own type, and that its storage has not
been released, is decided by `tenure` at the handle's use. The quarantine
counts its allocations, keeps the address of its newest block, and records each
address `tenure.create` sealed while its ledger was installed, live or freed,
with the handle type it was sealed as, until the quarantine is released. In test
builds under an installed ledger:

- `tenure.create` reads the quarantine's allocation count before it allocates,
  and afterwards asserts that the quarantine made exactly one allocation during
  the call, that this allocation is the storage, that it has exactly the
  `Storage`'s size and alignment and that its address is not recorded; it then
  records the address with its handle type. An allocator that passes each
  allocation straight to the quarantine, as `std.testing.FailingAllocator` and
  the simulator's `Relocating` do, passes. One that serves the storage from
  memory it already holds (a fixed buffer, an arena, a pool or a free list over
  quarantine blocks allocated as bytes, as another type or released to it by
  another holder) makes no quarantine allocation during the call, or one that
  is not the storage, and stops there, as does one that passes on a block of
  another size.
- `tenure.destroy` asserts that the release reached the quarantine, so that the
  storage's block is no longer live there. An allocator that keeps a released
  storage without passing the release on to the quarantine stops at the
  release. One that passes the release on and then gives the memory to another
  holder passes; every later use of the stale handle is refused by
  `tenure.unseal`.
- The quarantine counts a release whose length or alignment differs from the
  block's as an invalid release, so a storage released as a type of another size
  or alignment is reported.
- `tenure.unseal`, the one operation through which Kosmos turns a handle into
  its storage (every receipt accessor, both transfers and both releases),
  asserts that the handle's address is recorded with the handle's own type, and
  then, if the quarantine no longer holds that block live, refuses the handle
  as released and returns null before any byte of the storage is read. It
  returns a storage only when the quarantine records the address sealed as the
  handle's own type and live, and only then is the storage's tenure read.

A handle made any other way, by a cast in any file, a cast to an alias of its
type, an `extern union` reinterpretation, from storage outside the quarantine,
from memory allocated as bytes or as another type, from a `Storage` that is a
field of a larger allocation, or from a handle or storage sealed as another
handle type (a `*Checkpoint` made from a sealed `*CapsuleReceipt`, or the
reverse), therefore stops at its first use under the ledger, before its storage
is read. Only `tenure.create` records an address, and only that of the block the
quarantine allocated during the call, so memory another holder already holds
cannot be recorded as a handle. A stale handle whose storage was released to the
quarantine passes the assertion, since its address stays recorded with its
type, and is refused as released at every later use without its storage being
read, whatever the memory then holds: the poison, or the bytes of another holder
to which an allocator layered over the quarantine gave it. Such a handle can
therefore neither read that holder's bytes nor release them, and a zeroed
storage is never admitted as an untracked tenure. `check-direct` publishes a
capsule receipt and a checkpoint receipt under the ledger, reads and releases
both and transfers the checkpoint receipt, and the simulator publishes capsule
receipts but never a checkpoint receipt. Not covered: builds and tests without
an installed ledger, including every production build; a handle made another
way, or used after its release, on a path no test or simulation drives under
the ledger; a cast or reinterpretation (such as an `extern union`) from a handle
to any other pointer type, including its own `Storage`, which reaches the
storage without `tenure.unseal`, and which the cast check reports only when it
is a cast in the handle's own file, inside the handle's body or with a
destination that is unwritten or names the handle; a handle not created through
the quarantine while it is held (before its ledger was installed, or through an
earlier quarantine since released), whose address the quarantine may give to a
receipt of its type, which that handle then reads and releases as its own; and
an allocator that gives the memory of a sealed storage to another holder while
the quarantine still holds that block live, having never passed the storage's
release on to the quarantine (including after a release other than through
`tenure.destroy`), whose bytes the handle then reads, and releases as its own
when they read as a live or untracked tenure. The custody rule's cast check
(below) is kept as a backstop: it reports at compile time a cast written to a
handle or its `Storage` in the handle's own file, and does not decide where a
handle comes from.

The custody set is derived from what types hold, not from what they declare.
`check-direct`'s custody rule walks every public declaration reachable from
`root.zig` and `recovery_root.zig` with the exposure rule's walk (fields,
parameters, returns, pointers, optionals, arrays, error unions and function
types, into every Kosmos struct, union, enum and opaque type) and selects every
opaque type that declares a public function whose receiver is the handle,
mutable or const, whatever the function does, which is how a sealed handle such
as `Checkpoint` or `CapsuleReceipt` is used. It also selects every struct or
union that holds custody by its structure: a field that, through optionals,
arrays, error unions and by-value structs and unions (Kosmos's or the standard
library's), holds a mutable pointer or slice, which is how owned memory, an
allocator and a container appear, or any pointer to an opaque type, which is
how a counted reference appears; a tenure; or an obligation, a type a custody
holder's function returns and whose own function takes that holder back, as a
transaction is.

Each selected holder falls in exactly one of five categories, and each category
is decided by a predicate:

- Kosmos-owned: a struct carrying `tenure.Tenure`, or an opaque handle whose
  declared `Storage` carries one and whose source file, read at compile time
  with comments and string contents removed, passes two checks: the handle's
  body contains no `@ptrCast` or `@ptrFromInt`, and every `@ptrCast` and
  `@ptrFromInt` in the whole file, through any `@alignCast`, `@constCast`,
  `@volatileCast` or `@ptrCast` around it, has its destination written as the
  type of a `const` or `var` declaration or the first argument of `@as`, with
  no builtin in it, and that destination does not name the handle. No cast in
  its file is therefore written to the handle or its `Storage`. This is the
  backstop named above, not the site that decides where a handle comes from:
  a cast in another file, a cast to an alias of the handle's type, a cast
  from a handle to an unrelated type and a reinterpretation with no cast, such
  as an `extern union`, all pass it. Under the ledger `tenure.unseal` stops
  every handle `tenure.create` did not make as its own type at its first use,
  and refuses as released one whose storage the quarantine no longer holds live.
- Outside the contract: an untenured holder absent from the contract walk
  (below), so reachable only through fields of Kosmos-owned objects.
- Caller-owned result, listed by type: it holds Kosmos custody only as whole
  Kosmos-owned objects (a tenured struct or a sealed handle) or other results,
  and no parameter of its functions other than its receiver holds Kosmos
  custody except as other results. The predicate reads types, not function
  bodies: it does not check what a result's `deinit` does with the Kosmos-owned
  objects it holds.
- Borrowed input, listed by type: it holds no Kosmos custody at all and
  declares no function that takes it mutably.
- Host allocator, listed by type: it implements `std.mem.Allocator` through
  `allocator(*T)`, or is a part of a listed host allocator that does, and holds
  no Kosmos custody beyond such parts.

Every other selected holder in the contract is a Kosmos-owned holder without a
tenure, and the rule reports it. It also reports a listed holder whose
predicate fails, a listed holder that is Kosmos-owned or outside the contract,
and a listed entry no walk reaches. The selection used to be syntactic (types
declaring `deinit`, `release` or `close`) and missed every transaction, which
releases through commit and rollback; at `7632de2`, against `8588c4e`'s
reviewed list, the derived rule reports thirteen holders outside the ledger,
among them all six engine transactions. Until the `6ad1ff6` round the rule
never selected an opaque type; that round listed each handle with its storage
by hand, the `c57cec0` round read the storage each handle declares and selected
a handle by any release, the `a228af9` round selected it by any receiver and
read its body for casts, and this round reads its whole file for casts written
to it. At `c57cec0` the rule also carried unions and function-free structs that
held plain bytes, and accepted borrowed inputs and host allocators by a
free-text reason; the categories' predicates replace both.

The fixture in `src/semantic/custody_fixture.zig` is the negative control. The
rule must count as Kosmos-owned a tenured holder, a sealed handle whose body
reaches its tenured storage through `tenure.unseal`, and four tenured storages;
as caller-owned results a result holding a sealed handle, a union with a
`deinit` over it, and a union of it and bytes; as a borrowed input options of
bytes and a host context; as host allocators a pool with `allocator` and its
block; and as outside the contract the holder's field-only journal. It must
report as Kosmos-owned holders without a tenure a transaction the holder issues
and takes back, a struct holding a raw guest-core pointer and the guest core
itself, a handle whose storage has no tenure, a handle that declares a tenured
storage but casts itself to another struct, a handle made by a `@ptrCast`
written to it in a file-level function, a handle made by `@ptrFromInt` written
to it, a handle released by a const `close` that declares no storage, a handle
whose only function reads, and an unlisted result with a `deinit`; and as
failing their listed category a result whose `deinit` takes the Kosmos-owned
holder, a result holding an untenured transaction, and a borrowed input holding
the Kosmos-owned holder. Listing the tenured holder as a result or the journal
as a borrowed input is reported as misplaced, and an entry for a type that does
not exist as unreached. The same predicate counts the core session's, driver's,
outer session's, execution's, lockstep's and direct session's transactions and
the guest handle as Kosmos-owned, and both receipts as sealed handles. A test
of the cast check itself accepts a cast declared as a struct pointer and one
inside `@as` through nested wrappers, and reports a returned cast, a cast
assigned to an existing variable, casts written to a handle and to its
`Storage`, an `@ptrFromInt` written to a handle, a cast passed as an argument
after an `@as`, and a destination written with a builtin.

The surface was shrunk before the rule was applied. The public roots export
what Protean, and PAREDROS through Protean, uses, plus `package_version` (the
package identity), `default_realization` (the fixture peer's default),
`Publication` (what `Resident.publish` returns) and `Workspace` (the ABI 3
kernel's arena): 22 declarations, down from 26.
`Execution`, `DirectSession`, `Lockstep` and `Certification` are no longer
exported, `invocation.Execution` is private, and the simulator's resident
accessors are module functions, so no public declaration reaches an execution,
a direct session or a lockstep pair, their transactions, or the direct engine's
callbacks; a law requires both.

The host contract, the fields outside it and the ownership boundary are stated
once, in [executable semantics](executable-semantics.md#ownership-boundary).

`check-direct` derives the contract's types with a second walk from the same
roots that crosses every declaration, function parameter and return, and the
fields of every type except a Kosmos-owned object, so the custody rule's
outside category is derived rather than asserted;
the surface law also requires the outer session (`base.Session`) and the guest
core to be absent. The outer session is therefore not host API: a host reaches
it only through fields such as `Session.driver.outer`, or by naming their types
with `@FieldType`. It still carries a tenure (issued when it starts or restores,
advanced by `begin` and by its transaction's settle, released by `deinit`), so
engine code that releases a copy twice or settles a transaction after its
session is gone is refused under the ledger.

At this head the field walk reaches 239 types (240 at `c57cec0`, 235 at
`6ad1ff6`, 255 at `7632de2`), the contract walk 193 of them (196 at `c57cec0`,
whose result tenure brought its type, the tracked tenure and the issuer identity
into the contract), and the custody rule selects 69 (68 at `c57cec0`; the guest
core is now selected by its receiver):

| Category | Count | Holders |
| --- | --- | --- |
| Kosmos-owned | 17 | `Session` and its transaction, the `Driver` and its transaction, the outer session and its transaction, `Resident`, `RuntimeExperiment.Experiment`, `RuntimeArtifact`, `trusted.Retained`, the guest handle `Prepared.Guest`, `ExportedSource`, `ExportedRecoverySource`, and `Checkpoint` and `CapsuleReceipt` and their storage |
| Caller-owned result | 18 | `Prepared`, `Publication`, `Published`, `RuntimeObservation`, `invocation.Outcome` and `Finished`, `Pending`, `Driver.Pump`, `Experiment.Pump` and `Segment`, `OuterInspection`, `views.Detailed`, `source_references.Owned` and the five `results.Owned` instances |
| Borrowed input | 7 | `Resident.Destination` and `Publish`, `capsule.Verifier` and `SwitchOwner`, both compilers' `Options`, `Author` |
| Host allocator | 3 | `AllocationBudget`, `Workspace` and its `Block` |
| Outside the contract | 24 | the outer session's `Counter`, `Store`, `Store.Backing`, `Store.Journal`, `Frames` and `Frames.Journal`, both `Slots` instances and their readers, iterators, visits, layout nodes and layout branches, `Custody`, `Layouts`, the guest core, the session's cached observation `View`, the receipt storage's issuer `Identity`, and the frozen `compiler.SourceDefinition` an export holds |

| Custody | Holders | Reads, writes and releases | Check |
| --- | --- | --- | --- |
| Artifact core (counted) | `RuntimeArtifact` handles (`Prepared.runtime`, `Driver.selected`, the execution's fallback preparation, host copies), `trusted.Retained` (`ExportedSource.retained` and `derived`, `ExportedRecoverySource.retained`) | every handle accessor, `clone`, the compiler, capsule, experiment, qualification and `realize` entry points, `deinit`, `trusted.release` | the handle's own tenure: `trusted.view` and `trusted.kept` are `tenure.held`, `deinit` and `trusted.release` are `tenure.released`, and `clone` and `keep` issue a new one |
| Guest core (counted) | `Prepared.Guest` handles only: `Prepared.guest`, the copies the core, direct and outer sessions and the driver clone, capsule rehydration's and restoration's copies | `admitted`, `contract`, `storageBytes`, `clone`, `deinit`; inside Kosmos `prepared.live` and `prepared.frameLayouts` | the handle's tenure (`live` is `tenure.held`, `deinit` is `tenure.released`). The core itself declares only `admitted`; its count is retained and released only in `interpreter_v2/prepared.zig` |
| Engine transactions (the open store and frames journals, the driver's saved command) | the core session's, driver's, outer session's, execution's, lockstep's and direct session's transactions | `commit`, `rollback`, which take no owner | the transaction's own tenure, issued by `begin`, and its issuer, the owner `begin` was called on, with that issuer's tenure identity (ledger and serial), both recorded by `begin`: `tenure.settled` requires the transaction's tenure and an issuer whose current tenure bears that identity before it changes anything, then releases the transaction's tenure and advances the issuer's, so a transaction cannot settle on another owner, after its issuer is released, or on an owner that has since taken its issuer's address. The execution's transaction settles the same way and then requires its engine transaction's issuer to be the execution's current engine, so it is also refused when its execution changed realization |
| Outer session storage (store, frames, guest lease), internal | `base.Session` (`Driver.outer`) | `begin`, its transaction's `commit` and `rollback`, `deinit` | the outer session's tenure: `begin` and a settle advance it, `deinit` releases it |
| Execution fallback preparation (heap) and lockstep pair (heap `Lockstep`), internal | `Execution` (inside `Resident`, `invocation`) | every dispatch, `retainPrepared`, `coreSession` (which destroys the pair or the direct session, and refuses while a transaction is open), `deinit` | the execution's tenure, as before |
| Resident state (execution, issuer identity, switch storage) | `Resident` | every operation through `enter`, `resolveRealization` and `abandonFenced`; retirement by `takeCheckpoint`, `close`, both transfers, `abandonFenced` | the resident's tenure, checked by every entrance, which also requires the execution's tenure, and released by retirement |
| Checkpoint and capsule receipt storage (heap, holding an issuer reference) | receipt pointers, `Publication.checkpoint` | `bytes`, `pendingStateDigest`, `kind`, both transfers, `deinit` | a tenure in the storage each handle declares as `Storage`, since the pointer is the whole handle; `tenure.create` allocates the storage as exactly one `Storage`, issues its tenure and records the allocator it allocated through, and under the ledger requires it to be the one block the quarantine allocated during the call, of that size and alignment, whose address was never sealed before, and records the handle type it seals as; `tenure.destroy` frees it through that allocator and under the ledger requires the release to reach the quarantine; the quarantine counts a release of another length or alignment as invalid; and `tenure.unseal`, through which every accessor, transfer and release reaches the storage, requires the handle's address to be one `tenure.create` sealed as the handle's own type, so a handle made any other way, including from a receipt of the other type, stops at its first use; it also refuses as released, before reading the storage, a handle whose block the quarantine no longer holds live. As a backstop, the custody rule selects both opaque handles by their receivers and requires their declared storage to carry the tenure, their bodies to cast nothing, and no cast in `resident.zig` to be written to them |
| Caller-owned results (arenas, owned bytes, a pending request's bytes; a receipt or handles as whole Kosmos-owned objects) | `Prepared`, `Publication`, `RuntimeObservation`, `invocation.Outcome`, `base.Pending`, `Experiment.Segment`, `results.Owned` (`RuntimeCapsule.read` and `readCommand`, `RuntimeViews.capture`, `decodeReplayOutput`, the driver's events), `OuterInspection`, `views.Detailed`, `source_references.Owned` | `deinit`, `Publication.takeCheckpoint` | none of their own: plain owned values the caller releases once. A Kosmos-owned object a result holds is released through its own tenure, and the result predicate keeps every other Kosmos custody out of results |
| Driver parts (guest handle, artifact handle, outer session, command and initial bytes) | `Driver` (`Session.driver`, `Experiment.execution`, capsule restore and rehydration results) | `begin`, `submit`, `pump`, `exchange`, `checkpoint`, `pendingBinding`, `prepareProjectedReply`, `reply`, `replyExpected`, `driver.runtime`, `deinit` | the driver's tenure, advanced by every method and released by `deinit`; `driver.runtime` is `tenure.held` then `trusted.view` |
| Experiment driver and observation bytes | `RuntimeExperiment.Experiment` | `begin`, `pump`, `completedSegment`, `checkpointOuter`, `deinit` | the experiment's tenure |
| Export arena, definition and transport | `ExportedSource`, `ExportedRecoverySource` | `deinit` | the export's tenure, besides each retained core's |
| Session and pair storage | core session, and internally the direct session and `Lockstep` | every method and release | their tenures, as before |

A host that operates on a field of a Kosmos-owned object acts outside the host
contract (see
[executable semantics](executable-semantics.md#ownership-boundary)). The
`c57cec0` round gave every public decoder (`RuntimeCapsule.read` and `readCommand`,
`RuntimeViews.capture`, `decodeReplayOutput`, the driver's events) the return
type `results.Owned` so that it could carry a result tenure, because
`projection.Owned` belongs to the frozen 9.3.0 source closure, and stopped
exporting `SourceDefinition` from the compiler namespaces. Both stay: with the
tenure removed, `results.Owned` has the same `arena` and `value` fields as
`projection.Owned`, and `SourceDefinition` is reachable only through the fields
of exports, outside the contract. The tenure is the ledger's own record.

Seventeen confirmed defects of the direct realization were each restored alone
through a re-injection toggle in a scratch worktree, and the simulation's 48
pinned seeds, then a fresh sweep, run against it: an interpreter outside the
pin entering direct, and the same through a forged identity label; an
unqualified capsule resuming direct; a diverged lockstep resident that close
cannot release; an `ElementOffsets` index outgrowing its live containers; a
one-sided allocation failure reported as divergence; a divergence that a
rolled-back publication forgets; a fallback that loses the last cut's counters;
a shared projection refusal ending a lockstep publication; a refused
certification start that does not fence; direct evaluation and checkpoint
projection that each re-derive schema facts; lockstep comparison counting
reference statistics; a label that validates compiler ancestry; a kernel close
that keeps a fenced resident; a lockstep pair that releases stale session copies
after an exhausted cut comparison; and a direct resident whose core-only
operations leak the projection's `InvalidScope` at a cut no engine projects
instead of refusing with `UnprojectableCut`. A law caught each one. The last is
caught by the fallback law on the cleanup-disposal-owned fixture, at sweep seed
1000983 after the pinned seeds missed (`unprojectable-cut-propagation.ksim`).
The stale pair is caught by the ownership law's session ledger before either stale copy
is released. With its toggle, a fresh sweep of seeds 5000000 to 5009999 reported 790
catches, each the ownership law's stale-copy report, and no fault. Without the ledger the
same 790 seeds faulted 87 times (81 segmentation faults on poisoned memory and six safety
panics), were reported 14 times by the allocation checks and were missed 689 times. Two
seeds that faulted, 5000047 and 5003798, are pinned (`stale-pair-poisoned-read.ksim`,
`stale-pair-corrupt-tag.ksim`). Certification bound to a host's `Prepared` was not re-injected:
the current `Resident.certify` takes no `Prepared` and cannot express it. The
recorded trace of each catch is pinned in `test/direct/simulation`, fails on its
defective version, and replays clean in `check-direct`, together with the sweep
seeds that caught a defect. A mutation in which the direct fallback refuses a
projectable cut with `UnprojectableCut` is caught by the fallback law on pinned
seed 7; no other law reports it on pinned seeds 1 to 6. Its catch falls at the
same event of the same run as the lost fallback counters, so
`fallback-counters.ksim` records both.

Before the public handle, the entry points that trusted a `RuntimeArtifact`'s
writable fields were restored the same way, each alone: an experiment restore
that takes its guest binding, outer bridge or core identity from the label, an
approved root that falls back to the label of an artifact without a core,
`kosmos_recovery` derivation and source export over the label, and outer-capsule
inspection against the label. The label and ancestry laws caught each on pinned
seed 1, at the same event of the same run as the catalog cost and ancestry
defects, so `catalog-cost-and-ancestry.ksim` records those catches too. The guest
binding was also caught on pinned seed 3 (`guest-bound-experiment.ksim`), where a
record of the run's guest is restored under the derived artifact bound to another
guest, whose forged label binds none. The handle has no label for those defects
to read. A handle that carries its caller's raw artifact into the closure,
restored the same way, failed the earlier public-signature rule in
`check-direct` and the label law: on pinned seed 1 through recovery source
export, and at sweep seed 7000000 through its wrapper form
(`carried-label-wrapper.ksim`); the current type rule reports such a field as an
exposure of `artifact.Admitted`.

That handle still exposed its core. At `b704eac` a host could write a label
through `RuntimeArtifact.core`, build a handle around any core, share a raw core
through `Prepared.share`, and reach the core through a session's driver and the
source export results; the current type rule reports eight such exposures
there, and the three compile-fail controls above compile there as written
against that API. Restored in a scratch worktree of `b704eac`, the simulator's
forged interpreter admits a copy of the rewritten interpreter and writes the
pinned identity into its core, and the label law compares every artifact's
labels with the bytes its executable runs. It caught every forged run before
the first entrance and nothing else: 7 of the 76 pinned runs (the 48 seeds,
eight defect seeds and 20 traces then pinned), all 7 forged, and 1,201 of 10,000
sweep runs (seeds 9000000 to 9009999), all 1,201 forged. At this head the
forgery cannot be written. `core-label-forgery.ksim`, a forged guest-runtime
run recorded at `3d2e9e3`, fails the label law at its first event at `b704eac`
and replays clean.

Three session misuses were then restored, each alone, at `3d2e9e3` in a scratch
worktree: a host copy of a lockstep resident retired while the original stays
live (at a stale-candidate event), a pair deinitialized before its reference
session is moved out to the core (`Lockstep.intoReference`), and
`Execution.paired` releasing the moved-from pair. The ownership law caught each
as a released session, with no fault and with the report returned: 11, 9 and 41
of the 76 pinned runs, and 861, 1,756 and 4,419 of the same 10,000 sweep seeds.
`copied-resident-release.ksim` (image preparation), `released-reference-move.ksim`
(guest) and `moved-pair-release.ksim` (guest runtime) are pinned: each is caught
by the ownership law with its defect restored, replays clean without it, and
ends in a segmentation fault at `b704eac` with the same defect restored, the
first two at address `0xaaaaaaaaaaaaaaaa`.

Ten custody misuses were then restored, each alone, through a toggle at the
simulator's first eligible fault event in a scratch worktree of this head and of
`3d2e9e3`: a host copy of a direct resident retired while the original stays
live (the review's toggle), a copy of a direct resident's execution
deinitialized while the resident keeps it (the review's double release, as a
copy), an artifact handle copied and read after the original's release, a
host's handle substituted into an `ExportedSource` whose release the host then
repeats, a lockstep execution copied, moved to the core and released, a guest
preparation copied and read after release, a driver copied and released before
the original checkpoints, an experiment copied and released before the original
records its outer state, an export copied and released twice, and a capsule
receipt released twice. At this head the ownership law made every catch, with
no fault and every report returned: in that order, 12, 12, 40, 40, 16, 40, 40,
40, 40 and 40 of the 80 pinned runs (the 48 seeds, eight defect seeds and 24
traces then pinned), and 1,385, 1,385, 5,071, 5,071, 1,399, 5,071, 5,071,
5,060, 5,071 and 5,060 of the same 10,000 sweep seeds (11000000 to 11009999).
The misuses that do not depend on the subject's realization fire at the first
fault event of a live, unfenced subject, so they share most runs; the
experiment and receipt misuses do nothing at an event whose oracle checkpoint
or capsule publication is refused. Without a toggle the same 10,000 seeds ran
clean. At `3d2e9e3` every toggle but the lockstep copy ended the process at its first
firing: an alignment panic for the resident, execution, handle and substitution
misuses, a segmentation fault for the guest, driver, experiment and export
misuses, and a bus error at `0xaaaaaaaaaaaaaaba` for the receipt. The lockstep
copy was already caught there, by the pair's own tenure read from the
quarantined block, in the same 16 pinned runs. One trace per new family member
is pinned, each caught by the ownership law with its toggle at this head,
replayed clean without it, and ending the process with its toggle at
`3d2e9e3`: `copied-direct-resident.ksim` and `copied-direct-execution.ksim` (the
fallback, image and guest runtime), `copied-artifact-handle.ksim` (guest
runtime), `substituted-retained-core.ksim` (image), `copied-guest-lease.ksim`
(guest), `copied-driver.ksim` (guest runtime), `copied-experiment.ksim`,
`copied-export.ksim` (both image) and `released-capsule-receipt.ksim` (guest).

The round after restored the next review's misuses the same way, each alone,
through a toggle at the simulator's first eligible fault event, in a scratch
worktree of that round's fix (`8588c4e`) and of `7632de2` (the latter with the simulator's
new `transact` event and transaction law): a semantic session's transaction
copied and both copies committed, a driver's transaction copied and both
rolled back, an outer session's transaction copied and both committed, a direct
resident's execution transaction copied and both committed, a lockstep pair's
transaction copied and both committed, a direct session's transaction copied
and both committed, a guest lease released twice before the preparation's
storage is read (a raw `acquire` at `7632de2`, a cloned handle at the fix), a guest core released through a raw pointer
before its handle is released, and a tenure no ledger issued advanced. At the
fix the ownership law made every transaction and lease catch, with no fault and
every report returned: in that order 51, 51, 51, 15, 18, 43 and 51 of the 89
pinned runs (48 seeds, eight defect seeds and 33 traces), and 5,220, 5,220,
5,220, 1,491, 1,415, 3,929 and 5,220 of 10,000 sweep seeds (12000000 to
12009999). The raw-pointer release cannot be written at the fix, where the guest
core declares only `admitted`. The predating tenure's advance changed nothing at
the fix (no report in the pinned runs or the 10,000 sweep seeds); at `7632de2` it
made the ledger refuse its own serial-0 holder as stale in 16 of the 89 pinned
runs. Without a toggle the same 10,000 seeds ran clean at the fix. At
`7632de2` every transaction toggle ended the process at its first firing with
`attempt to use null value` (`store.zig:216` with no journal, and
`activation_frames.zig:184` for the driver's second rollback), the double lease
release with a segmentation fault at `0xaaaaaaaaaaaaaaaa` in
`semantic/session.zig`'s `storageBytes`, and the raw-pointer release was not
reported at all. The switch under an open transaction needs no toggle: at
`7632de2` the transaction law caught it, with no fault, in 10 of the 89 pinned
runs and 1,594 of the 10,000 sweep seeds, each a direct or lockstep subject
whose `coreSession` succeeded with a transaction open; at the fix every such
switch is refused with `InvalidState` and the realization is unchanged. Against
`7632de2` the new type laws also fail: the custody rule reports thirteen holders
outside the ledger against `8588c4e`'s reviewed list, among them all six
transactions; the surface law reports `Execution`, `DirectSession`, `Lockstep`
and `Certification` beyond the host surface, so the direct engine's unchecked
callbacks were host operations; and the guest core declares `retain`,
`release`, `admitted`, `frameLayouts`, `contract` and `storageBytes`. One trace
per new family member is pinned: `copied-session-transaction.ksim` (image),
`copied-driver-transaction.ksim` (guest), `copied-outer-transaction.ksim` (guest
runtime), `copied-execution-transaction.ksim` (image),
`copied-lockstep-transaction.ksim` (guest), `copied-direct-transaction.ksim`
(guest runtime) and `released-guest-lease-twice.ksim` (guest) are each caught by
the ownership law with their toggle at the fix, replay clean without it, and
end the process with their toggle at `7632de2`;
`direct-switch-under-transaction.ksim` (guest runtime) and
`lockstep-switch-under-transaction.ksim` (guest) are caught by the transaction
law at `7632de2` and replay clean at the fix.

The review of `8588c4e` found two misuses its ledger did not see, each the
reviewer's probe. A transaction committed against another session
(`first.begin()` then `commit(&second)`) ended the process at `8588c4e` with
`attempt to use null value` at `store.zig:216`. At `6ad1ff6` a transaction
records its issuer and `commit` and `rollback` take no owner, so the probe does
not compile (`member function expected 0 argument(s), found 1`), and a comptime
test pins the issuer field and the one-parameter settle on all six transaction
kinds. An outer session named through
`@FieldType(@FieldType(Session, "driver"), "outer")`, started on a guest handle,
run, and released through a copy and then the original ended the process at
`8588c4e` with a segmentation fault in `base/session.zig`'s `deinit`, with or
without an installed ledger. At `6ad1ff6`, under the ledger, the second release
is refused as released with no fault, and so is a transaction settled after its
outer session is released; a ledger test settles a transaction of each of the
six kinds after releasing its issuer and requires both the transaction and a
copy of it to be refused as released. Without a ledger the probe still faults:
it is outside the host contract, and outside test builds custody misuse is
undefined. A 1,000-seed sweep (14000000 to 14000999, 513 `transact` events) ran
clean at `6ad1ff6`.

The review of `6ad1ff6` found two more, again each the reviewer's probe, run
under the ledger and the simulation's quarantining allocator. A transaction was
bound to its issuer's address rather than its identity: `s.begin()`, then
`s.deinit()` and `s = try Session.start(...)` in the same variable, then
`t.commit()` settled on the new session and ended the process at `6ad1ff6` with
`attempt to use null value` at `store.zig:216`, no misuse recorded. Since
`c57cec0` `begin` also records the issuer's tenure identity and `tenure.settled` refuses as
released, before it releases or advances anything, unless the issuer's current
tenure bears it; the probe returns with the misuse recorded, and a ledger test
settles a transaction of each of the six kinds after another owner has taken its
issuer's place and requires the new owner's own transaction to settle cleanly. A
`Publication` copied and released through both copies ended the process at
`6ad1ff6` with a segmentation fault at `0xaaaaaaaaaaaaaaba` in
`ArenaAllocator.deinit` for a recorded outcome; for an encoded one the ledger
refused only the receipt's second release and the outcome bytes were freed twice
(one invalid release at the quarantining allocator). At `c57cec0`, whose results
carried a result tenure, both were refused as released before anything was
freed; the next round moved results out of the ownership law (below). A 1,000-seed
sweep (15000000 to 15000999, 528 `transact` events) ran clean at `4f01dda`.

The review of `c57cec0` found that a result tenure did not make a result's
release safe. A result's own fields hold custody no tenure covers (every
result's arena, `views.Detailed`'s Horos snapshot owner, the writable tenure
field itself), so `var o = try r.drive(...); var c = o; c.arena.deinit();
o.deinit();` recorded no misuse and then faulted at `0xaaaaaaaaaaaaaaba`. It
also found that a sealed receipt released twice was refused only because the
simulator's quarantining allocator never reuses an address, that the custody
rule still accepted untenured holders in the contract as carried or by a
free-text reason, that the sealed-handle rule trusted each handle's declared
`Storage` and selected handles by receiver shape, and that `Resident.drive`,
`driveEncoded` and `driveInto` issued a publication's result tenure and never
released it. The owner then drew the boundary stated above, and this round
builds it. No result carries a tenure: three drives under a ledger issue 6
tenures at this head against 14 at `c57cec0`, and `tenure.Result` is gone. The
reviewer's result probe is outside the ownership law and behaves as any doubly
released Zig value: at this head, as at `c57cec0`, it records no misuse and
faults at `0xaaaaaaaaaaaaaaba`. A receipt probe releases a checkpoint receipt,
publishes another and releases the first again. With the subject allocating
through an allocator that reuses a freed receipt storage's address, at
`c57cec0` the second receipt takes the first's address and the stale release
frees it with no misuse recorded (its bytes then read empty); at this head the
first receipt's issuance stops at `tenure.seal`'s assertion, because its storage
is not in the ledger's quarantine. With the subject allocating through the
quarantine, both heads refuse the stale release as released and leave the
second receipt live. The simulator had broken the precondition itself: at
`c57cec0` its oracle and its capsule receipts allocated through the backing
allocator, and with those three allocations restored at this head the pinned
simulation stops at the assertion on the oracle's first capsule publication.
Replacing `Checkpoint`'s `tenure.unseal` with a cast of its own makes the custody
rule report `Checkpoint` as a Kosmos-owned holder without a tenure and
`Publication` as failing its category, since the receipt it holds is no longer a
whole Kosmos-owned object. A 1,000-seed sweep (16000000 to 16000999, 487
`transact` events) ran clean at `37e8488`.

The review of `a228af9` found that the boundary's last sentence, that Kosmos's
own code never releases a caller-owned result twice and the simulator's laws
check it, did not hold: a second release of an arena-backed result faults on
the quarantine's poison with no report, and most result producers are never
driven by the simulator; the boundary now says what holds. It found that
`tenure.seal` asserted only that a storage is live in the quarantine, so an
allocator layered over the quarantine could hand a sealed storage to the next
receipt, and that nothing made a handle come from `tenure.seal`, since the cast
check read only the handle's body and only `@ptrCast`. A probe layers over the
quarantine an allocator that recycles a freed receipt storage, releases a
checkpoint receipt, publishes another and releases the first again: at
`a228af9` the second receipt takes the first's address and the stale release
records no misuse and releases the second receipt, whose bytes then read empty;
at `0654689` the second publication stops at `tenure.seal`'s assertion that the
address was never sealed. Writing the checkpoint receipt's issuance as a
`@ptrCast` to `*Checkpoint` in `resident.zig` makes the custody rule report
`Checkpoint` as a Kosmos-owned holder without a tenure and `Publication` as
failing its category, and returning `Resident`'s state through a cast with no
written destination makes it report both receipts and `Publication`. It also
found that the result predicate could not support the claim that a result
exposes no method releasing Kosmos-owned custody except through that custody's
tenure, and that the README and `transferCheckpoint`'s comment called a
transferred receipt caller-owned: the predicate's description now says what it
checks, and both say the caller holds the receipt. A 1,000-seed sweep (16000000
to 16000999, 487 `transact` events) ran clean at `0654689`, which differs from
`9035871` only in comments, documentation, the layout of one statement in
`trusted_tests.zig` and the five traces pinned below. A 10,000-seed sweep
(17000000 to 17009999, 4,943 `transact` events) ran clean at `f39b7d0`.

Each misuse of a Kosmos-owned object from the last four rounds was restored
alone in a scratch worktree of `f39b7d0` and of `8588c4e` and run over the 98
pinned runs. The copied `Publication` and copied result arena of the `6ad1ff6`
and `c57cec0` reviews misuse caller-owned results, outside the law, and were
not restored. A transaction settled on a non-issuer, one settled after its
issuer was replaced in the same variable, and a driver's outer session released
through a copy and the original are each reported by the ownership law in 58
of the 98 runs at `f39b7d0`; at `8588c4e` each ends the process at its first
firing, on a null value or on poisoned memory. A receipt released twice whose
storage an allocator outside the quarantine reuses, and a sealed address
recycled by an allocator layered over the quarantine, each stop at
`tenure.seal`'s assertion at `f39b7d0`. At
`8588c4e` the stale release records no misuse and releases the receipt that took
its address; the ownership law reports only when that receipt's rightful holder
releases it, and so names the holder rather than the stale release.

The review of `9035871` found that the cast check could not show that a handle
is made only by `tenure.seal`. With `makeReceipt`'s seal replaced by an
`extern union` that reads the `*Checkpoint.Storage` back as a `*Checkpoint`,
`resident.zig` makes a handle with no cast and `check-direct`'s fixed group
still passed, 97 of 97; such a handle never got `tenure.seal`'s record, so the
protection against a recycled sealed address did not apply to it. This round
decides where a handle comes from in `tenure`, at the handle's use (above), and
keeps the cast check as a backstop. With the reviewer's pun written into
`makeReceipt` at `32257f6`, the fixed group fails: the receipt test this round
adds, which publishes a capsule receipt and a checkpoint receipt under the
ledger, stops at `tenure.unseal`'s assertion in `Checkpoint.bytes`, the
receipt's first use, and the other 98 tests pass. Four mints were then
restored, each alone, behind a runtime toggle in scratch worktrees of `32257f6`
and of `9035871`: the reviewer's pun and a `@ptrCast` written in a file other
than the handle's, each at the checkpoint receipt's issuance in `makeReceipt`
and at the capsule receipt's in `publishCapsule`. Over the 103 pinned
simulation runs (48 seeds, 8 defect seeds and 47 traces) each capsule mint
makes 108 receipts in 34 runs. At `9035871` all 103 runs are lawful. At
`32257f6` each of those 34 runs stops at `tenure.unseal`'s assertion at the
receipt's first use, in `transferCapsule`, and the other 69 are lawful. The
simulator never publishes a checkpoint receipt, so the checkpoint mints make
none and all 103 runs are lawful at both heads. The receipt test's
publications and uses, run in the harness, stop at `tenure.unseal`'s
assertion for each of the four mints at `32257f6`, in `CapsuleReceipt.kind` or
`Checkpoint.bytes`, and run silently for each at `9035871`. No trace is pinned:
the simulator stops only the capsule mints, in runs that the existing seeds and
traces already make, and `check-direct` covers the checkpoint mints through the
receipt test. A 1,000-seed sweep (18000000 to 18000999) ran clean at
`32257f6`.

The review of `50ee6cf` found that the quarantine recorded only addresses, so
`tenure.unseal` let through a handle of one receipt type made from a sealed
handle of the other: a `*Checkpoint` made from a live capsule receipt in another
file passed the assertion and its storage was read as `Checkpoint.Storage`, and
was refused, as released, only because the two storages place their tenures at
different offsets. This round records each sealed address with the handle type
it was sealed as, and `tenure.unseal` requires the handle's own type. The
tenure unit test seals a handle of each of two types with identical storage and
requires that neither address is taken as the other type, live or freed; with
`tenure.unseal`'s type comparison removed, or with the per-type mark declared
without naming the handle type, so that Zig gives every handle type the same
mark, it fails. Two cross-type mints were restored, each alone, behind a runtime
toggle in scratch worktrees of `d3e85f7` and of `50ee6cf`: the capsule
receipt's storage sealed as a checkpoint receipt and handed out as a
`*CapsuleReceipt` through an `extern union`, in `publishCapsule`, and the
reverse in `makeReceipt`. Over the 103 pinned simulation runs the capsule mint
makes 108 receipts in 34 runs. At `50ee6cf` all 103 runs are lawful. At
`d3e85f7`, each run in its own process, exactly those 34 runs stop at
`tenure.unseal`'s assertion at the receipt's first use, in `transferCapsule`,
and the other 69 are lawful. The checkpoint mint makes none in the simulator,
and all 103 runs are lawful at both heads. The receipt test's publications and
uses, run in the harness, stop at `tenure.unseal`'s assertion for each mint at
`d3e85f7`, in `CapsuleReceipt.kind` or `Checkpoint.bytes`, and run silently
for each at `50ee6cf`, recording no misuse. The harness also makes the
reviewer's handles from live receipts sealed as their own type, through an
`extern union` in another file: a `*Checkpoint` from a capsule receipt and a
`*CapsuleReceipt` from a checkpoint receipt. At `d3e85f7` each stops at
`tenure.unseal`'s assertion at its first use, in `Checkpoint.bytes` or
`CapsuleReceipt.kind`; at `50ee6cf` each passes the assertion, reads its
tenure at the other storage's offset and is refused as released, and its
transfer returns `InvalidState`. The four mints of the previous round also stop
at `d3e85f7`, and the control is lawful at both heads. No trace is pinned, for
the previous round's reason. A 1,000-seed sweep (19000000 to 19000999) ran
clean at `d3e85f7`, which differs from `142e8c7` only in documentation.

The review of `142e8c7` found that `tenure.seal` recorded a handle for any live,
never-sealed quarantine allocation that starts at the storage it was given:
memory allocated as bytes or as another type and reinterpreted as a `Storage`,
and, with no cast, a `Storage` that is the first field of a larger allocation,
whose release destroyed it as a `Storage` while the quarantine, which ignored a
release's length, freed and poisoned the whole allocation, the holder's other
fields included, with no misuse and no invalid release recorded. It also found
that a handle kept after its quarantine is released can, under a later ledger,
alias a receipt at the same address, which the precondition excludes but the
quarantine does not establish, and that the not-covered list omitted a cast from
a handle to its own `Storage` outside the handle's file. This round has `tenure`
allocate every sealed storage (above): `tenure.create` replaces `tenure.seal`,
which is deleted, both issuances call it, it requires its block to be exactly
one `Storage`, and the quarantine counts a release of another length or
alignment as invalid. The tenure unit tests fail with the length or the
alignment comparison removed from the quarantine's release, or with the size and
alignment comparison removed from `tenure.create`'s precondition. The screen's
two probes, run under a ledger at `tenure` level: at `142e8c7` the bytes probe's
handle passes `tenure.unseal` and is held, and the embedded probe's release
poisons the holder's other field with no misuse and no invalid release; at
`dce2e3f` neither compiles, since `tenure` has no `seal`, and sealing through
the quarantine's `markSealed` instead does not compile at either head, since it
is private; written as casts, both stop at `tenure.unseal`'s assertion at their
first use at both heads. Twelve defects were then restored, each alone, behind a
runtime toggle in scratch worktrees of `dce2e3f` and `142e8c7`, six for each
receipt type: at the receipt's issuance, round 13's `extern union` pun and
`@ptrCast` in another file, round 14's cross-type mint (at `142e8c7` the storage
sealed as the other receipt type; at `dce2e3f`, where nothing else seals, a
receipt of the other type made by `tenure.create` and handed out through an
`extern union`) and the screen's bytes and embedded storages (sealed at
`142e8c7`, cast at `dce2e3f`); and at its release, a `destroy` of the storage as
a type 8 bytes shorter. In the receipt harness each mint stops at
`tenure.unseal`'s assertion at the receipt's first use at `dce2e3f`; at
`142e8c7` the pun, cast and cross-type mints stop there too, and the bytes and
embedded mints run silently, the embedded one poisoning the holder's other
field. The shorter release is counted as an invalid release at `dce2e3f` and is
silent at `142e8c7`. Over the 103 pinned simulation runs each capsule defect
fires in the same 34 runs, which make 108 receipts when they run to the end; at
`dce2e3f` the shorter release stops each of them at its first invalid release,
after 68 receipts in all. At `dce2e3f`, each run in its own
process, every capsule mint stops in exactly those 34 runs at `tenure.unseal`'s
assertion at the receipt's first use, and the shorter release is reported by the
ownership law as an invalid release in each of them; the other 69 runs are
lawful. At `142e8c7` the pun, cast and cross-type mints stop in the same 34
runs, and the bytes, embedded and shorter-release defects leave all 103 runs
lawful. The simulator never publishes a checkpoint receipt, so the checkpoint
defects fire in no run and all 103 runs are lawful at both heads. The screen's
handles made in the harness from live receipts of the other type, through an
`extern union` in another file, stop at `tenure.unseal`'s assertion at both
heads, and the control is lawful at both. No trace is pinned: the simulator
stops only the capsule defects, in runs that the existing seeds and traces
already make, and the tenure unit tests cover the new checks. A 1,000-seed sweep
(20000000 to 20000999) ran clean at `dce2e3f`, which differs from `c6cf7b9`
only in documentation.

The review of `c6cf7b9` found that `tenure.create` sealed whatever its caller's
allocator returned. An allocator that served the `Storage` from a quarantine
block another holder still held, such as a fixed buffer over memory allocated as
bytes or as another type of the `Storage`'s size and alignment, or a pool or
free list recycling such a block, had that block recorded as sealed; every use
of the handle passed `tenure.unseal` while the other holder overwrote the
storage, and nothing was reported. It also found that `tenure.create` took the
tenure and the release allocator from its caller's value, so a caller could give
a receipt a copied tenure, or a release allocator other than the one that
allocated it. This round has the quarantine count its allocations and keep the
address of its newest block. `tenure.create` asserts that the quarantine made
exactly one allocation during the call and that it is the storage, issues the
storage's tenure and records the allocator it allocated through, which callers
no longer pass. Both releases free the storage through `tenure.destroy`, which
asserts that the release reached the quarantine (above). The tenure unit tests
fail with the allocation-count comparison removed from `tenure.create`'s
precondition, which a fixed buffer over a block allocated as bytes then passes;
with the newest-block comparison removed, which a pool that allocates a fresh
block but returns a recycled one then passes; and with `Quarantine.freed`, the
check that a release left the quarantine's live blocks, made constant, which a
pool that keeps a released storage then passes. The screen's cases were run at
`tenure` level under a ledger, at `707a8fa` and at `c6cf7b9`: a fixed buffer
over a block allocated as bytes, a fixed buffer over a block allocated as
another type, a free list that recycles a block another holder released to it,
and a free list that keeps a released receipt's storage and gives it to a holder
that is never sealed. At `c6cf7b9` each runs silently. The first three seal the
other holder's memory and the handle reads that holder's writes, a zeroed tenure
being accepted as untracked; in the fourth the released receipt's stale handle
is accepted and reads the new holder's write. No misuse or invalid release is
recorded, and the block stays live in the quarantine. At `707a8fa` the first
three stop at `tenure.create`'s assertion and the fourth at `tenure.destroy`'s.
Three creates that choose their own tenure or allocator were also run: a copied
tenure passed as the whole storage value, a copied tenure passed as the `tenure`
field, and a release allocator other than the one allocated through. At
`c6cf7b9` the copied tenure gives two receipts one serial; once the first is
released the second is refused as released, and its storage stays live in the
quarantine, never freed.
The other allocator's release never reaches the quarantine, which keeps the
block live and records no misuse and no invalid release. At `707a8fa` none of
the three compiles, since `tenure.Fields` has no `tenure` or `allocator` field.
A harness also published a capsule receipt under the ledger through
`Resident.publishCapsule` with a free list layered over the quarantine as its
allocator. When the free list held a block of the storage's size that another
holder had released to it, at `c6cf7b9` the receipt was sealed at that block and
read the holder's zeroing (its bytes then read empty) with no misuse or invalid
release; at `707a8fa` the publication stopped at `tenure.create`'s assertion,
the quarantine having made no allocation during the call. When the free list
kept the receipt's released storage and gave it to a holder that is never
sealed, at `c6cf7b9` the stale receipt was accepted and read the holder's
zeroing; at `707a8fa` the release stopped at `tenure.destroy`'s assertion. That
harness build is optimized, so these stop sites were read from a line printed
just before each assertion in the scratch copy of `tenure.zig`. A 1,000-seed
sweep (21000000 to 21000999) ran clean at `707a8fa`, which differs from
`234d813` only in documentation.

The review of `234d813` found that a released receipt could still be used
silently under the ledger. A free list layered over the quarantine that passed a
sealed storage's release on to the quarantine, so that `tenure.destroy`'s
assertion held, but kept the block and gave it to another holder let the stale
handle pass `tenure.unseal`, since its address stayed sealed; the handle then
read the new holder's bytes, a zeroed tenure being admitted as untracked, and a
second release was accepted, with no misuse and no invalid release. That
round's not-covered list did not name the case. The review also found that no
test shows that `tenure.create` and `tenure.destroy` call their assertions:
deleting either leaves the tenure unit tests passing. This round decides from
the quarantine whether a handle's storage is still allocated: `tenure.unseal`
refuses as released, before any byte of the storage is read, a handle whose
block the quarantine no longer holds live (above). The tenure unit test this
round adds releases a handle through such a free list, which then gives the
block to a holder that zeroes it; it requires that the zeroed storage's tenure
alone would admit it, and that every later `tenure.unseal` of the handle is
refused as released, with no invalid release. With the liveness check removed
from `tenure.unseal`, that test and the stale-release test fail. Deleting
either assertion still leaves the tenure unit tests passing, so that
`tenure.create` and `tenure.destroy` call them is shown only by the re-injection
runs below, which stop at each. The screen's free list was run at `tenure` level
under a ledger, at `098b052` and at `234d813`: a handle is created through it
and released, the free list gives its block to another holder that zeroes it,
and the handle is then read, released, and released again through
`tenure.destroy`. At `234d813` the stale handle is held and reads the zeroed
value, its release is accepted, and the second `tenure.destroy` faults on the
zeroed allocator, with no misuse recorded. At `098b052` every use after the
first release is refused as released before the storage is read, and no invalid
release is recorded. A harness published a capsule receipt under the ledger
through `Resident.publishCapsule` with the screen's free list as its allocator,
released it, let the free list give its block to another holder that zeroes it,
read the receipt's kind and bytes and released it again. At `234d813` the stale
receipt reads kind `guest_cut` and empty bytes with no misuse recorded, and its
second release faults on the zeroed issuer reference. At `098b052` both
accessors are refused as released and return no kind and empty bytes, the
second release returns without touching the holder's memory, and no invalid
release is recorded. Round 16's cases, run again at both heads, at `tenure`
level and through `Resident.publishCapsule`, behave as at `707a8fa`: the fixed
buffers over a block allocated as bytes or as another type and the free lists
recycling a released block stop at `tenure.create`'s assertion, the free lists
keeping a released storage stop at `tenure.destroy`'s, and the three creates
that choose their own tenure or allocator do not compile. The receipt harness
build is optimized, so its stop sites were read, as last round, from a line
printed just before each assertion in the scratch copy of `tenure.zig`. The
screen's other probes behave alike at both heads: an arena stops at
`tenure.create`'s assertion, a failed allocation issues no serial and seals
nothing, and a handle of an earlier ledger is refused as released under a later
one. A live sealed block that an allocator hands to another holder, which
zeroes it, is still held and read silently at both heads, as the not-covered
list says. No trace is pinned: the simulator publishes capsule receipts only
through its quarantine allocator directly, and the tenure unit tests cover the
new check. A 1,000-seed sweep (22000000 to 22000999) ran clean at `098b052`,
which differs from this round's head only in documentation.

The 47 traces in `test/direct/simulation` are pairwise distinct. The five pinned
in the `f39b7d0` round are `foreign-issuer-transaction.ksim`,
`replaced-issuer-transaction.ksim`, `reused-receipt-address.ksim`,
`recycled-sealed-receipt.ksim` and `copied-outer-session.ksim`; the nine pinned in the
`8588c4e` round are named above; the round before added nine, from `copied-direct-resident.ksim`
to `released-capsule-receipt.ksim`, the round before that four,
`core-label-forgery.ksim`, `copied-resident-release.ksim`,
`released-reference-move.ksim` and `moved-pair-release.ksim`, and the round
before that three, `stale-pair-poisoned-read.ksim`, `stale-pair-corrupt-tag.ksim`
and `carried-label-wrapper.ksim`, and removed two byte-identical copies,
`forged-artifact-labels.ksim` of `catalog-cost-and-ancestry.ksim` and
`projectable-cut-refusal.ksim` of `fallback-counters.ksim`. The 20 earliest
traces are version 1 and replay as image preparations; the 27 later ones are
version 2 and cover all three preparations. The simulator's `transact` event
adds a tag to version 2 without changing any earlier event's encoding.
`check-direct` decodes and re-encodes every recorded trace, requires a replayed
version 2 trace to record exactly its input, and requires decoding to refuse a
guest preparation under another interpreter, an unknown preparation or version,
and a truncated trace.

The semantic suites share setup in `src/semantic/test_support.zig`, which has
no test declarations. Each suite retains its own cases and expected results.
Behavioral, lifecycle, custody and restore regressions in `stable_source.zig`,
`source_regressions.zig` and the public publication suite run against the new
public semantic runtime. Guest-state assertions inspect canonical checkpoints;
physical storage assertions target storage still used by the current base.
Retired native cache layouts, frame-handle identities, flow arenas and native
optimization counters are not requirements of the new evaluator.
Storage-owner and base-transaction tests exhaust native allocation sites, including
rollback and retry across complete recursive execution. Public sweeps separately
cover owned unwind and acquired reply/transaction/publication ownership. Actual
clone, shallow resume, cleanup, cancellation and reentry fixtures each fail the
final encoded publication before commit, in both checkpoint modes, then require
unchanged state and exact retry. Their algorithms execute as ordinary data
programs over the same native owners; each does not require another exhaustive
sweep of those owners through the full evaluator.
Suspension reclamation exhausts rollback/retry with an eight-element encoded
sequence, and retains the original 8192-element fixture at the final publication
fence in both checkpoint modes. The independent 131072-element fixture preserves
the live/dead backing bounds, aliases, canonical restore and continuation checks.
Full-program result, effect-order and checkpoint fixtures remain separate from
those failure sweeps; former native optimizer paths do not each require replaying
the generic evaluator's complete allocation history.

The build fetches the hash-pinned Kosmos `62279bce8e916e7fe613fe4575b3bc12e530596f`
archive only as the independent evaluator for differential comparisons and
benchmarks. Both use the selected Horos admission/codec module; the historical
guest evaluator and its storage/lifecycle code are immutable. The build does not
import the historical test root. Passing reference-engine tests would not qualify
the new engine. The table witnesses build one image for both evaluators and retain both execution
paths, all boundary inputs and restore assertions.

Qualification separates immutable preparation from mutable lifecycle checks.
The deep-session and PST3 restore allocation sweeps reuse an admitted `Prepared`
owner while exhausting every allocation of the session operation. Guest
preparation separately sweeps the full 64-field contract fixture. Artifact
admission sweeps bundle decoding, the bridge program, all four helper owners,
canonical encoding and the final shared core using small admitted programs;
the complete evaluator still has exact source/packaged-byte and differential
qualification. One full fresh-invocation sweep retains its output/input atomicity
assertions. These are complementary ownership boundaries, not cached test results.

Instruction-by-instruction lifecycle comparisons share immutable preparation
and reconstruct fresh mutable sessions at every cut. The reconstructed invocation
also supplies the restoration comparison: `advance(.none)` directly calls
`Session.run`, so a second restored execution would repeat that same transition.
The independent direct session and transactional resident remain compared at
every cut, after their input checkpoint buffer is overwritten. Source agreement likewise
keeps a native peer process and one WASM prepared handle, restores every PST3,
and alternates the actual native/WASM state producer. It retains all 47 prior examples,
every prior quantum-one observation, cancellation frontier, independent source result,
effect trace and canonical-byte assertion. The separate kernel suite still
exercises the complete fresh invocation entry point alongside resident execution.
The long recursion resource fixture retains all 10,000 calls and its node bound
at every 31-step cut. It compares framing once, then executes each remaining
slice once while retaining canonical checkpoint checks at every cut.
The indirect recursion fixture retains inputs 7, 127 and 1024, both tail and
non-tail calls, every 13-step cut and every seventh-cut restoration. Tail-space
checks still export at every cut. The intentionally growing non-tail control
exports only at those restoration points; its other exported bytes were unused.

These roots use Zig’s authenticated package cache and the ordinary `tar`
utility. The immutable baseline fetch rechecks the global package cache even
when a local build cache survives, so an evicted archive is restored before use.
An explicit Horos source override must produce the selected package
hash; modules and emitters then consume that captured package, so later edits to
the supplied directory cannot change the compiled input. They do not need Node, Python, a WASM bundle or a package producer.

Native semantic qualification rebuilds the evaluator from authored source. An extracted
native package consumer uses the shipped ordinary artifact after checking its
source, compiler and content fingerprints; it does not rebuild the host generator
or run unrelated suites. Both paths perform the same runtime artifact admission.

The native recovery test retains the exact 52-byte predecessor BPI3 and the
three original PST3 hashes in `test/v2/native_decode.zig`. Large states are
generated sequentially. The below-64-MiB checkpoint is a distinct assertion:
owned input plus expanded records exceeded the former default. Caller-selected
finite budgets still reject it. Native defaults use the caller's allocator and
representable sizes; this does not expand the JS/WASM physical input domain.

The optional foreign-environment roots have distinct consumers:

- `check-source`: the independent Horos higher-order interpreter versus actual
  compiled native/WASM execution for 70 source examples, including all 42
  historical examples and 23 typed hyperfunction fixtures. Captured Need cases
  exercise distinct entry arguments, completion effects, repeated requests and
  disposal, and a completion using a cell allocated inside its task through
  resident execution and every restored quantum-one cut.
- `check-kernel`: the real JS embedding and canonical native/WASM ABI observations.
- `check-capacity`: guest buffer bounds, physical memory growth and unchanged retry
  input; the fixed-memory case changes only the real module's memory declaration.
  Its existing large-request fixture uses Horos named functions and nested
  typed records. Independent expected payload/result bytes are unchanged and
  checked in both native and WASM execution. The production interpreter still
  imports only `horos_data`.
- `check-codecs`: JS byte/value ownership, cross-realm inputs, ABI admission,
  regular-file reads, and existing v1 bundle acquisition/verification.
- `check-browser`: actual Chromium and Firefox Worker → native → fresh Worker transfers,
  including retained scoped computations and explicit handle cleanup.
- `check-package`: the extracted npm consumer and small public CLI, not source imports.

`check` composes these existing roots. Node/browser dependencies stop at these
explicit checks and the optional JS consumer. Native and source-dependent checks
share a build graph; no per-feature wrapper rebuilds the authoring machinery.

The source comparison overlaps the independent native child and WASM execution
for each identical immutable command. It awaits both before the next observation,
retaining every restore, transfer checkpoint, byte comparison and source assertion.

CI distributes the aggregate `check` dependencies across session behavior,
session ownership/failure, source regression, native owners, ordinary and checked
drivers, ordinary and recovery specialization, publication, source agreement and
portable qualification. The session partitions retain all 90 named cases
(58 behavior, 16 ownership/failure and 16 source regressions) and the anonymous
import sentinel. Standalone test executables show each case and require the
complete selected count. The ordinary `check-sessions` target runs all 91 cases
together. `-Dsource-group` selects one of three source-agreement partitions by
fixture position modulo three, splitting the 53 borrow-operand cases the same
way; each run first checks that the three partitions are disjoint and together
cover every fixture and case. They retain every mode, instruction frontier,
cancellation and comparison, and together execute all 70 fixtures and report
their actual observation counts. One source lane runs the first partition and
another the second and third. The native semantic
group rebuilds the source artifact, while specialization and publication use the
same authenticated packaged artifact. It does not invoke `check-native` and then the
overlapping `check`. Native test run steps always execute, even when compilation
is cached. An independent native-consumer lane builds only its Horos-authored
input producer and the extracted public package, without compiling the optional
ABI fixture peer. Compiler caches may reuse content across dependency-lock changes.
Cache lookup prefers the same lane and lock, then a related lane with the same lock,
then the same lane or its related lane across dependency-lock changes. Zig's input
hashes and the dependency admission guards remain authoritative; a cache hit never
replaces test execution.
Hosted lanes build host tools, the evaluator emitter and native tests for
`-Dhost-target=x86_64-linux.5.10...7.2-gnu.2.31`: the architecture, the Linux 5.10–7.2
range, the ABI and glibc 2.31, so nothing in it comes from the runner's kernel or C
library. Every qualification build passes the same target and CPU as `-Dtarget` and
`-Dcpu` too, so public modules and `zig-out` build for them and share the host modules.
Before restoring, each lane chooses `-Dhost-cpu` with
`tools/zig-cache.sh host-cpu`, which reads the runner's `/proc/cpuinfo` flags. It
selects `x86_64_v3+sha` only when they include `sha_ni` and every feature that Zig
0.17.1's `x86_64_v3` adds to the x86-64 baseline (`pni ssse3 sse4_1 sse4_2 popcnt cx16
lahf_lm avx avx2 bmi1 bmi2 f16c fma abm movbe xsave`), and `baseline` otherwise. No
binary therefore runs on a CPU that lacks its features: a runner without them builds
for `baseline` and misses the `x86_64_v3+sha` caches instead of failing its tests. When
reading the flags fails, the lane warns and builds for `baseline`; a missing CPU model
line only warns.
SHA extensions keep artifact digests on the hardware path. Every cache key is
`kosmos-native-v6-<os>-<arch>-0.17.1-<host target>-<cpu>/<lane>/<lock>-<run id>-<attempt>-<phase>`,
where 6 is the workflow's `KOSMOS_CACHE_VERSION`, and every restore prefix names the
same host target and CPU, so host artifacts hit on
every runner model that chooses the same CPU. The consumer lane builds the extracted
package for the same target and CPU, from a fixed scratch path, with the lane's own
global cache, and `test/native_consumer/build.zig` passes `-Dhost-target` and
`-Dhost-cpu` on to its Kosmos dependency, so the dependency's packaged-artifact emitter
builds for them as well. The source lanes' nested `zig build emit-examples` runs Horos's
own `build.zig`, which builds its emitter and authoring cases for its qualification
host; on every x86_64 Linux runner that is `x86_64-linux.5.10...7.2-gnu.2.31` with the
`baseline` CPU, whatever the runner model. Horos takes no host option and rejects an
unknown one, so those tools keep `baseline`. Zig compiles its build runner (`maker`, in
the global cache) and each cache's configure script for the runner itself, so only those
vary by runner model.
Builds without either option stay native; `-Dhost-cpu` without `-Dhost-target` is
rejected, and a host target must name its architecture, OS and ABI. `-Dhost-target`
changes only host tools, emitters and native tests: `-Dtarget` still defaults to
`native`, so public modules and `zig-out` keep the native target unless `-Dtarget` is
given, and then build separately from the host modules unless both name the same target
and CPU.
Every lane compiles before it runs a check: the native lanes with their `build-*`
steps, every other lane by running its `zig build` arguments once with
`-Dcompile-only=true`, under which each requested step depends only on the compilations
it reaches (Zig still runs the steps that generate their sources), and then again
without it. A cold lane can take most of the run's 600 s budget (sessions took 548 s on
an EPYC 7763 in run 45946785256), and a run that exceeds the budget recovers by a full
rerun, so every lane saves its compilation before its checks: `tools/zig-cache.sh stage`
moves what the compilation did not use out of
`.zig-cache`, the lane saves the rest under the `compiled` phase, and `unstage` moves
everything back before the first check, so the checks still find every restored unit.
At the end of a lane in which every step succeeded, `tools/zig-cache.sh admit` prunes
all of `.zig-cache` (the build caches, the nested builds' caches `source-examples/` and
`native-consumer/`, the independent core rebuild's caches and Zig's global cache) to what
the whole job, compilation and checks, read or wrote, and the lane saves it under the
`checked` phase. A failed or cancelled
lane saves nothing at its end; its compile save, or the previous entry, stays.
Every saved tree carries `kosmos-cache-record`, which lists every other entry of the
tree, directories included, by type and path, with the size of each file, so a restored
tree that lacks even an empty output directory differs from it. Directly before `track`,
a lane that saves builds the pairing tool in its own step: `tools/zig-cache.sh tool`
compiles `tools/zig-cache-pairs.zig` for the lane's host target into
`$RUNNER_TEMP/zig-cache-pairs`, with its own local and global caches there, so the
build neither reads nor writes `.zig-cache`, depends on nothing an earlier job saved and
is equally cold in every job, and the binary exists only once this job's build finished.
Both saves archive the tree at `.zig-cache.saved`: the stage and the admission rename
`.zig-cache` to `.zig-cache.saved` as the last thing before their save, and `unstage`
renames it back. The restore therefore extracts into `.zig-cache.saved`, never into
`.zig-cache`. An extraction can outlive its restore: when the restore's one-minute
timeout stops the action, the runner stops the action's own process, which need not stop
the `tar` it started, and terminates whatever still carries the job's
`RUNNER_TRACKING_ID` only when the job ends. Such a process writes below
`.zig-cache.saved` by path, or into a file it already holds open, and a child that a
compilation, a save or a check leaves running can do the same below `.zig-cache` or
`.zig-cache.saved`. Every cache step that reads, prunes, records, seals or renames the
tree, `track`, the stage, `unstage` and the admission, therefore first stops what earlier
steps left running, with the access mark held aside: it lists every process that carries
the job's `RUNNER_TRACKING_ID` and is neither the step nor one of its ancestors, sends
each SIGKILL, and repeats the listing until it finds none left, so it waits until each
process the signal reached has exited and also stops a process one of them started after
a listing. A process whose SIGKILL fails while it is still listed (`EPERM`, for one the
job cannot signal) counts as left and is named with `(SIGKILL failed)`; a process that
exited before its signal is neither waited for nor named. The step warns with their
names when there were any, and only then touches the tree, so nothing an earlier step
started can write into it afterwards: `track` then renames `.zig-cache.saved` to
`.zig-cache.restored` and verifies it, so a file such a process held open reaches
`.zig-cache` only as part of a tree that matches its record, and the stage and the
admission list, prune, record and seal a tree nothing else writes.
When `RUNNER_TRACKING_ID` is unset or the job's processes cannot be listed, the step
warns and skips. The listing stops at a deadline 10 s (half the step's 20 s limit,
leaving the step's own work, at most 5.1 s measured, the other half; in bash's whole
`SECONDS`, so 9 to 10 s) after the first listing: when a pass at or after it still
finds a process left, the step warns
`what earlier steps left running did not exit within 10 s of SIGKILL:` with every
process it signalled or failed to signal, and skips. A step that skips for any of these
reasons has not touched the tree and gives no mark back, so no later step saves: `track`
deletes the restored tree, `.zig-cache.saved`, so the lane compiles from nothing; the
stage and the admission save nothing; `unstage` leaves the compile save's tree in
`.zig-cache.saved` and the units it set aside where they are, so the checks compile from
nothing. What that pass found is left running: a process whose SIGKILL has not taken
effect yet (one blocked in uninterruptible I/O) or failed. It runs until it exits or the job ends, and
can keep writing into the tree or a file it holds open, but nothing it writes is saved.
The deadline bounds only this cleanup, not qualification: the lane's compilation and
checks run as usual, and the 600 s gate stays their only time limit.
`track` renames the tree to `.zig-cache` only
when the restore succeeded and the tree matches its record, and deletes it otherwise, so
a partial extraction never becomes the working cache and the lane compiles from nothing.
A restore can succeed after a partial extraction: the pinned `actions/cache` 5.1.0 turns
a failed `tar` into a `Failed to restore` warning and a cache miss, leaves what it
extracted, and the step succeeds.
It then checks on the workspace filesystem that reading a file updates its access time,
marks every restored file unread, and records the change time of a file it touches,
waiting until a second touch reads a later change time, so every later write follows
the mark.
Since the pairing tool and the compile save read what they open, `unstage` marks every
file unread again from a new mark and remembers what the compilation used whenever the
stage got as far as the pairing tool: the stage writes the units the job used, from the
access and change times it listed, before it runs the tool, and `unstage` re-arms
whenever that list exists, so a tool that read manifests and then failed cannot make the
admission count them as used. A stage that stopped before the tool read no file, and
`track`'s mark stands. The stop at the start of `unstage` keeps the new mark exact: a
compile save stopped by its one-minute timeout can leave its `tar` running, and that
`tar` follows the directories it opened into `.zig-cache` once `unstage` renames the tree
back, so its reads after the mark would count units the job never used. The
target identity diagnostic reads the restored builtin modules in `.zig-cache.saved`
before `track`, so its reads count for nothing.
The admissions keep a unit (a manifest, output, configuration, ZIR file, builtin module,
package archive or extracted package) when the job read or wrote it; a file counts as
written when its change time follows the mark, which extraction cannot preserve. Zig
0.17.1 finalizes a manifest under `h/` for each step it caches and stores the step's
output in `o/F` or its configuration in `c/F`, where F is the digest
`std/Build/Cache.zig` computes from the manifest's file name and the file digests it
records (`finalDigest`); it reports a manifest hit as cached without checking that the
output exists. `tools/zig-cache-pairs.zig` computes F with Zig's own `Cache.hasher_init`
and manifest layout, and lists the inputs a manifest records under the local or global
cache (builtin modules, generated files). A manifest is kept together with its output
when the job read or wrote either, and removed with it otherwise; a kept manifest also
keeps the cache inputs it records, which a hit checks, transitively: when such an input
lies in another manifest's output, that manifest and the inputs it records are kept as
well. A manifest that names no existing output is removed from every save; for a Run
step without side effects and without outputs, which Zig 0.17.1 caches by manifest alone
(`lib/compiler/Maker/Step/Run.zig:560-605`), that step runs again next time. Zig's
build runner depends only on the Zig version and the runner (its CPU and kernel
release), and building one takes 50–100 seconds, so a tree also keeps the build runners
of its recent jobs, with their manifests and recorded builtin modules. Every saved tree
carries `kosmos-build-runners`, one line per saved job, newest first, naming the build
runners that job used; `track` sets the restored lines aside. A save writes the job's
line followed by the five newest restored lines, keeps every build runner they name, and
prunes every other build runner the job did not use. An entry therefore holds the build
runners of at most the six newest saved jobs it descends from: at most 6 per global
cache (12 for native-driver, whose core rebuild has its own), and so at most 64,069,014
bytes of build runners per global cache in the tree at the measured 10,678,169 bytes
each. A lane on a runner model and kernel among those six skips the build-runner
compilation and rebuilds only its configure scripts. Temporary directories are emptied.
A save is skipped with a warning when reads leave no access time, when the tree holds an
entry that is neither a regular file nor a directory (a symbolic link, FIFO or socket;
the warning names it), when the pairing tool is missing or fails (it is missing after a
build that failed, was stopped or skipped, and fails on any manifest it cannot open or
read), when the job used no compiled output, or when the files of the tree as saved,
`kosmos-cache-record` included, exceed 1,000,000,000 bytes, about twice the largest
measured (native-driver, 498,240,971 bytes). A missing pairing tool skips only this
job's saves: the next job builds it again from nothing, whatever this job saved.
Cache work never fails or changes the outcome of a qualification lane, and the time it
adds is bounded. The restore, the target identity diagnostic,
the pairing tool's build, `track`, the stage, both saves, `unstage` and the admission
each carry `continue-on-error: true` and `timeout-minutes: 1`, so a failure or timeout
shows as a failed step, with a `::warning::`, and the lane goes on. None of them can
leave a cache that changes what a check computes. Zig reports a manifest hit as cached
without checking its output, so a manifest present without its output would fail its
step, while a missing manifest only recompiles: the restore never writes `.zig-cache`,
`track` moves only a verified tree there, the stage sets every manifest aside before any
other unit, and
`unstage` returns every other unit before any manifest, so wherever either stops, no
manifest is present without its output. A cache-tool failure skips every later save
instead of continuing on partial data: `tools/zig-cache.sh` stops at the first failing
command, and each of its steps does its work in a limited run (below) and hands back what
later steps depend on only after that run has exited 0. Before the run, the step sets the
access mark aside; the run works from it, and only once the run has exited 0 does the
step put a mark back (`track` and a re-arming `unstage` a new one), write `save=true`
for the stage and the admission, and install the pairing tool after its build. A run
that skips gives a mark back only when it held one and skipped cleanly, not when it
could not stop what earlier steps left running. A run that fails, is stopped by its
limit or is killed hands back nothing, however far it got: after the tool's build no
later step finds the pairing tool, after any other step none finds a mark, and none
saves.
Every cache step has a time limit chosen from measured durations. In the 84 lane runs of
runs 45946785256, 45948208955, 45957239435 (both attempts) and 45976374805 (both
attempts), timed from the job logs, the restore took at most 3.9 s, `track` 4.3 s (while
it still built the pairing tool), the stage 5.1 s, the
compile save 4.8 s, `unstage` 4.9 s, the admission 1.6 s and the checked save 4.6 s; the
pairing tool's cold build, timed in the 14 lanes of run 45946785256, none of which
restored a cache, took 2.5–4.3 s. `tools/zig-cache.sh` runs the tool's build, `track`,
the stage, `unstage` and the admission each under its own `timeout`, which stops it after
20 s, about four times the longest measured, with SIGTERM and 1 s later SIGKILL. It then
warns by the limited run's exit status: 124, `timeout`'s own, as exceeding its 20 s
limit and being stopped; 137, a SIGKILL from `timeout` or from elsewhere (the kernel's OOM
killer), as exceeding its limit and being killed when 20 s had passed, and otherwise as
killed after the seconds it ran, before its limit; any other nonzero status as failed
with that status. In each case no later step saves. When `track` skips, fails or is
stopped before the restored tree is verified and in place, `tools/zig-cache.sh` deletes
it, at `.zig-cache.saved` or `.zig-cache.restored`, under a
second 20 s limit (the restore, which downloads and writes the same tree, took at most
3.9 s) and warns, without failing the step, if the deletion fails or is stopped.
The restore and both saves are actions, whose step timeout GitHub counts in whole
minutes (the runner's `StepsRunner` takes `timeout-minutes` as an integer), so they keep
`timeout-minutes: 1`, and the runner ends a timed-out step within 10 s more (SIGINT,
7.5 s, SIGTERM, 2.5 s, then a kill). With every cache step hanging until it is stopped,
the cache work before a lane's checks (the restore, the tool's build, `track` and its
deletion, the stage, the compile save and `unstage`) adds at most
70 + 21 + (21 + 21) + 21 + 70 + 21 = 245 s,
and the cache work after them (the admission and the checked save) at most 21 + 70 = 91 s,
beside GitHub's start-up of each step (under 0.1 s in these logs) and the few small files
each script step renames or writes around its limited run. The target identity
diagnostic, which `main` already ran on the native and source lanes, is not cache work
and keeps its own one-minute timeout (0.2 s measured).
No cache step reads the job's clock or skips for how far the job has got: each is
bounded only by its own limit, and `track`, the stage, the compile save, `unstage` and
the admission run whenever every earlier step succeeded or was tolerated. The only times
a cache step measures are its own: `stop()`'s 10 s deadline and how long a killed step
ran. The runtime budget gate's 600 s, measured from
the start of the run attempt, is the only pass/fail time limit. Each lane's job carries
`timeout-minutes: 20` only as a backstop against a runaway step: a lane still running
after 600 s already fails its attempt's gate, and the gate passes a later attempt only
when that attempt ran every lane itself, so the limit decides no attempt's outcome and
leaves passing attempts unchanged. Cache work counts against the gate like any other
step. Its steps take, by their limits, at most 245 s before a lane's checks and 91 s
after them, 336 s in all; measured, they took 10.2 s per lane at the median of those 84
lane runs and 16.9 s at most, when most lanes restored the pairing tool's build, and
built cold in every job that saves, the tool adds 2.5–4.3 s to each. One failure also
costs compilation: when `unstage` skips, fails or is stopped before it has returned the
whole tree, the checks compile what it did not return from nothing, at most a cold
compilation of everything the lane builds, which no limit bounds and which is shorter
than the whole cold lane (a cold sessions lane took 548 s in run 45946785256). A
restore that `track` discards adds none, since the lane then compiles as it would
without a cache.
The time cache work adds to a lane is therefore at most 336 s, plus, after such an
`unstage`, that compilation. The cache steps can push a lane past its 20-minute limit
only when the lane's other steps, that compilation included, take more than
1,200 − 245 − 91 = 864 s, so only in a lane that fails the gate without them.
Every lane that finishes compiling therefore leaves its compiles for the full rerun,
unless a cache step fails or the tree cannot be saved (no access times, an entry neither
a file nor a directory, no pairing tool, nothing used, over the ceiling): the stage and
the compile save run directly after the last compilation, whenever it ends, and take at most 21 + 70 = 91 s, so they finish
before the job limit for any compilation that ends by 1,109 s into its job, far later
than any lane
that can pass the gate (every compilation measured so far ended by 388 s: native-driver,
cold, in run 46010143728). The entry is stored whatever the lane does next; the lane's
retention job runs after a failure or cancellation too and keeps the lane's newest entry
(its checked save if the lane got that far, its compile save otherwise); and the full
rerun's restore finds it under the lane's `<lane>/<lock>-` restore key, which returns the
newest entry. A lane that succeeds also stores its checked save, however late its checks
end.
The stage, both saves, `unstage` and the admission carry no status condition, so GitHub
runs each only after every earlier step has succeeded or been tolerated, and the
admission and its save are the lane's last steps. A failed compilation saves nothing. A
compilation after a discarded restore starts from an empty cache, so the set it saves is
complete. Fork pull requests restore compiler caches, this workflow never saves theirs,
and runs on branches other than `main` save none either; neither builds the pairing
tool. A fork pull request runs its own copy of the workflow, which its author can edit
to save caches under the pull request's ref; a returning contributor's fork can run
without approval, depending on the repository's approval setting, which is the owner's.
Such saves fall outside the bound below.
`Keep one compiler cache per lane and CPU` runs after every lane of a run on `main` or a
same-repository pull request, also after a failure or cancellation. It checks out
nothing and runs on a GitHub-hosted runner with only `actions: write` and
`pull-requests: read`. For each host target, CPU and lane on the run's ref it keeps the
entry with the highest run id, attempt and phase (`checked` after `compiled`), read from
the key rather than from the creation time, so an older run that saves last never
displaces a newer run's entry; run ids, unlike run numbers, never restart. A newer run's
or attempt's `compiled` entry therefore replaces an older `checked` one, although it
holds only what compilation used and the next run compiles the checks' units again,
because the full-rerun recovery needs the newest entry, even a compile-only one, to
seed the rerun. It deletes the
others and every entry of an older key version (`kosmos-native-v<N>-` with N below the
workflow's `KOSMOS_CACHE_VERSION`, or with no version); a newer version's entries, saved
by a later workflow on the same ref, stay. If
the ref's pull request has closed, it deletes every cache of the ref. Closing a pull
request runs `Closed pull request caches` from the base branch through
`pull_request_target`, also without checkout and with only `actions: write`; it deletes
every cache of the pull request's merge ref. A run still in progress at the close can
save after that, and its own retention job then finds the pull request closed and
deletes those saves. Neither job can turn a run red. Each warns about a failed deletion
and waits up to 30 seconds for the cache list to drop deleted entries, then warns about
any still listed; a command that fails (an API error while reading the pull request or
listing caches) stops the step with a `::warning::` naming it, before any later
deletion; and the step carries `continue-on-error: true` and a four-minute timeout, so
a hang is stopped and tolerated. A retention succeeds when it finishes without a
warning. `Closed pull request caches` reports as deleted only the entries its last
listing no longer holds.
Retention never deletes a newer version's entries, so a ref's entries are counted per
cache version. A successful retention by a run of version v leaves the ref no entry of a
version below v and at most one entry per key prefix and lane of v, and leaves each newer
version as that version's own last successful retention on the ref left it. Beside the
saves no such retention has covered (counted below), a ref therefore holds of each cache
version at most the set its last successful retention of that version kept: one entry
per key prefix and lane, so C sets of 14 entries, where C is the number of key prefixes
of one version. Those are the CPU classes its runs chose,
C ≤ 2, while the workflow fixes the OS, architecture, Zig version and host target in the
prefix; changing any of them without raising `KOSMOS_CACHE_VERSION` adds prefixes to C.
A ref holds the sets of more than one version only after a run of an older version
retains after a newer version's retention on that ref: a full rerun of a run from before
a version bump, which runs that run's own workflow, or an older run that finishes last.
Such an older-version set stays only until the next successful retention of a newer
version on that ref deletes it; on `main`, every push runs the newest version. Forks
and branches other than `main` hold none. Each run attempt whose saves no successful
retention of their version or a newer one on their ref has yet covered adds at most two
entries per lane (its compile and job saves); every attempt saves under its own keys and
has its own retention job, and an attempt whose retention is still to finish, stopped
with a warning, timed out or was cancelled, keeps them until a later retention of the
same or a newer version on the same ref succeeds. A closed pull
request's ref holds none once `Closed pull request caches` or a later retention on it
succeeds; when that cleanup stops with a warning, times out or is cancelled and no run
follows, its entries stay until GitHub removes caches unused for seven days.
These counts hold for the entries of this workflow and its later versions. A full rerun
of a run from before it, possible for 30 days after that run, saves under that run's
workflow, which on `main` saves `kosmos-native-v2-` entries of up to 4 GiB per lane and
runs no retention; such entries fall outside the bound until a successful retention on
their ref deletes them as an older version.
The code enforces those counts, at most six jobs' build runners per entry, and the
1,000,000,000-byte ceiling on the files of each entry's tree, its record included (each
archive GitHub counted for this pull request was smaller than its tree). Those alone allow 1,000,000,000 bytes per
entry, which keeps `main` safe only up to nine entries, so the bound below rests on
measured sizes. S bounds a set of 14 entries including the build runners each keeps
for its history. Measured: run 45946785256 saved the largest set, 1,008,556,734 bytes
compressed for 14 entries with one build runner per global cache, and a build runner is
2,591,504 bytes compressed. The history keeps at most five more build runners in each
of a set's 15 global caches, so S = 1,008,556,734 + 75 × 2,591,504 = 1,202,919,534
bytes. With P the same-repository pull requests whose ref holds caches (every open one,
and a closed one whose cleanup has not succeeded, for up to seven days), O the
older-version sets (summed over refs, the cache versions whose retained set a ref holds
besides its newest such version) and F the run attempts whose saves no successful
retention of their version or a newer one on their ref has covered, the compiler caches
total at most ((1 + P + O) × C + 2F) × S, beside `main`'s Zig tarball saved by the setup
action (57,413,921 bytes). GitHub evicts caches only above 10 GB, so pull request caches
can cause `main`'s to be evicted only if that total plus the tarball exceeds 10 GB; at
the measured sizes the total stays below 10,000,000,000 bytes while
(1 + P + O) × C + 2F ≤ 8: with every runner choosing `x86_64_v3+sha` (C = 1, as in every
run so far), while P + O + 2F ≤ 7; with both classes (C = 2), while P + O + F ≤ 3. O is 0
while every run of this workflow carries version 6, as now. After a version bump its
worst case counts, on each ref, every older version of this workflow whose runs on that
ref can still be re-run, each only until that ref's next successful retention of a newer
version.
A run that fails the gate or is cancelled keeps, for each lane, its compile save if the
lane finished compiling and its job save if the lane succeeded; the full rerun restores
them.
The native owners, ordinary driver and checked recovery driver each compile on
a separate runner.
The ordinary driver uses the legacy compiler and compares the shipped artifact
byte for byte with the independently regenerated core. The checked recovery
driver uses the optional compiler and the authenticated packaged core to exercise
both branch paths and restore interrupted phases. The local `check-semantic-driver`
and `check-native` targets include both suites.
The ordinary specialization lane compares the legacy compiler's transitions to the
frozen native baseline. The recovery specialization lane checks compiler identity and
source export with the optional compiler. Both belong to `check-semantic-specialization`
and `check-native`. The ordinary specialization suite runs their shared runtime tests.
The Zig installation uses a stable tool-cache path because dependency extraction
includes `PATH` in its input identity; Node is set up before compilation for the same
reason. Neither cache restoration nor successful compilation substitutes for completed
tests.
The other lanes use `-Dpackaged-runtime=true` to authenticate the exact shipped
artifact whose source correspondence the native semantic lane checks. All lanes
retain full runtime artifact and guest-state admission.
Matching compiler artifacts are restored and missing inputs are rebuilt; every
selected test still executes. Every runtime lane's job has a 20-minute limit, only a
backstop against a runaway step. The runtime budget gate first lists its own run
attempt's jobs. GitHub lists a job that a rerun of only the failed jobs, or of one job,
did not run again under the new attempt's number but with its original start time,
which precedes the attempt's start. The gate therefore fails, telling the maintainer to
re-run all jobs, when any `Qualify / ` job started before its attempt or none is listed;
otherwise it checks elapsed time from the attempt's start against 600 seconds without
waiting for TigerStyle. The terminal gate requires both the bounded runtime
qualification and the exempt TigerStyle job to succeed. The 600-second gate is the
only pass/fail time gate; no cache limit decides qualification. The 20 s limits
`tools/zig-cache.sh` sets on its own steps and `stop()`'s deadline end only cache work:
after either fires, no later step in that job saves a compiler cache. The one-minute
timeouts of the restore and of the compile save end only that action, not the job's
later saves: after a restore timeout `track` discards what was extracted and the job
compiles and saves as after a miss, and after a compile-save timeout `unstage` stops
the leftover `tar` and the admission and the checked save go on. The compiler cache
retention job runs outside both gates. A truly
cold run on a slow runner can exceed 600 seconds; recover with a full rerun of the whole
workflow, since a rerun of only its failed jobs fails the gate. Before this check, such a
rerun re-ran only the failed gate whenever every lane had succeeded, and the gate measured
seconds from the new attempt's start; that let a run pass without any attempt qualifying
within 600 s, both when a lane ran past 600 s and, already on `main`, when queueing
pushed a run whose lanes each fit their limit past 600 s. The gate now refuses both.
The pinned Zig setup action uses `zigmirror.com`, selected from measured Linux
acquisition times in the integrated Protean qualification. Upstream signature and
archive-name verification remain active. An explicit mirror removes the action's
randomized selection and automatic fallback; future availability is not guaranteed.

Historical Python/Wasmtime transfer, timing, layout, replay, scalar/blob/history
measurement and duplicate platform campaigns are retired with their exclusive
emitters and locks. Sampler-only assertions are removed with their collectors.
The evaluator, memory/ownership guards, independent expectations and public JS
interface remain. Prior release results do not qualify a successor; PR summaries
record actual subjects, executed checks and remaining limits.

## Run the checks

The adaptive-authoring consolidation selects Horos 8's canonical ordinary
library surface. Deliberate cleanup fixtures now use
`horos.source.library.cleanup`; no evaluator or portable-state family changes
are needed. The session behavior suite imports Horos's ordinary package client
from the authenticated package snapshot. It executes the Search callable and
nested bounded record retained across Reader's scoped operation, then checks
the independently specified result 42. This complements Horos's exported-client
shape assertions and image-admission check with actual Kosmos execution.

The selected dependency and regenerated packaged evaluator must be qualified
together. Source overrides still have to produce the exact `build.zig.zon`
package hash. Neither a version match nor an earlier prerequisite run qualifies
the consolidation candidate. Saved tasks retain their existing program/runtime
binding; rollback restores the previous complete tuple rather than combining
the old packaged evaluator with a new dependency manifest.

The rebuilt consolidation evaluator bundle is 275,293 bytes, unchanged in size
from the qualified prerequisite. Comparing its complete bytes with that bundle
after replacing only the embedded Horos package identifier yields equality.
The current artifact digest and selected Horos package identity are recorded in
[`src/semantic_packaged.zig`](../src/semantic_packaged.zig), alongside the checked
source digest. The exact qualified revision and command outcomes are recorded in
[the consolidation PR](https://github.com/tkersey/kosmos/pull/76).
This establishes unchanged evaluator-image content for these two builds; it
does not make arbitrary saved-task bindings interchangeable. Final execution
qualification remains a separate requirement.

From a source checkout, native checks use the pinned Zig toolchain, `tar`, and
the source dependency:

```sh
zig build check-native check-zig17 -Doptimize=safe
```

For the optional JavaScript and browser checks, install their locked tooling:

```sh
npm ci --ignore-scripts --prefix test/current/browser-tools
node test/current/browser-tools/node_modules/playwright-core/cli.js install chromium firefox
zig build check -Doptimize=safe
```

CI runs the same commands on the hosted Ubuntu image, whose preinstalled
libraries satisfy both browsers, so the lane needs no package mirror.
Python/Wasmtime is not part of the current checks.

## Request-checked diagnostic replay

`check-semantics` imports focused strict replay cases alongside the unchanged
hypothetical-analysis tests. Fixed request/value bytes distinguish matching,
wrong payload/effect, out-of-range effect, reordered and repeated occurrences,
prefix exhaustion, missing/unused exchanges and complete terminal mismatches.
Canonical checkpoints and step counts are compared with the pinned independent
native evaluator. Shared admission and codecs are not independent implementations.

Cases cover malformed matched replies versus ignored malformed unmatched replies,
binding/start rejection, noncanonical input, constructor buffer ownership,
separate capture choices, zero-quantum parked replies, initial/reached yield,
ordered cleanup failures, cancelled/unwinding starts and retained multishot control.
Small pumps restore analysis checkpoints throughout execution after overwriting
caller input. Subject and analysis checkpoints cannot be swapped. Focused
allocation-failure sweeps cover construction and decoded result ownership.
Equal pending observations with distinct retained state exercise the separate
canonical-state comparison; terminal collection can erase that earlier difference.

`check-semantic-driver` runs the same implementation as the
[`diagnostic-replay` example](diagnostic-replay.md). It exercises real publication
failure/retry without redispatch, failed-attempt trace scratch, scoped retention,
default summary output, physical limits, inert action-shaped output and a separate
live owner. Isolated reference/instrumented and unapproved unequal runtime
experiments compare actual aligned observations and canonical states. An existing
uncertain realization remains fenced after successful replay until its original
owner resolution. Existing receipt, issuer/generation, custody and artifact checks
remain in their original roots.

`check-kernel` executes one exact compiled replay image and matching/mismatching
inputs through native and WASM paths, comparing complete canonical results and
captured guest state. Its minimal one-request guest returns the supplied response
directly; the richer two-request retained-blob scenario remains in the native
integration example. This keeps portable qualification focused on real execution
and transfer through the additional evaluator layer. Native execution supplies
the uninterrupted result. WASM execution starts with the same image and input,
transfers an interrupted analysis checkpoint, and finishes in a fresh instance
after caller-input mutation. Native restoration of that checkpoint must also
produce the same complete result. This combines portability and restoration
checks in one WASM execution per case. `check-browser` executes and
restores the compiled analysis through fresh Chromium and Firefox Workers using
the unchanged byte API. No authoring compiler or live adapter is added to them.
Both build steps retain `has_side_effects` so each invocation executes the checks.
They require exit zero and their completion marker through buffered stdout checks,
allowing independent processes to run without Zig's inherited-terminal lock.
CI runs the browser check in a separate required matrix lane, so browser engines
and Node kernel checks do not compete on one runner. Both lanes build from the
same commit and authenticated inputs; compilation may be duplicated. The existing
aggregate 600-second gate requires both lanes, including their cache-save steps.

The replay constructor and example are outside the explicit retained semantic
source closure. They do not change `semantic-core.kar`; the existing driver root
still compares that artifact with independent fresh source generation. BPI3,
PST3, invocation envelopes and ABI 3 remain unchanged.

These are finite witnesses. They establish neither transcript authenticity,
universal runtime equivalence nor external exactly-once execution. Diagnostic
timings use the separate optional `diagnostics` benchmark selector and impose no
CI timing gate. Runtime qualification retains its existing 600-second budget.

## Native publication measurements

`zig build bench-publication -Doptimize=safe` writes
`zig-out/publication.jsonl`. It accepts the same authenticated `-Dhoros-source`
override as the native checks. This optional diagnostic is outside `check` and
sets no timing threshold. Host optimization follows `build-profile.json` (`safe`).

The measured core is Kosmos `863af1ff776273cfa0d3e73ce72b58dceb36f3b1`
with Horos `f04359ca8b958a07d1bcc14748e35adfacd3ffed`, plus the benchmark
sources in this revision. Platform: Apple M2 Pro, macOS 27.2 (26B5101f), Zig
0.17.0. The yield fixture uses the exact 52-byte historical program. The request
fixture retains the same bytes across one external unit request. Both must
restore and finish with the original encoded argument. Every sample checks exact
receipt/snapshot equality, one publication projection, zero transfer projections,
and complete release of measured owner allocations.

Times are microseconds, medians after the first observation. Each repetition
prepares and starts fresh owners. Raw JSONL retains every observation and hash.
Input construction, output formatting, result verification and final cleanup
are outside timed regions. Transfer time includes retiring the resident.

| Fixture/payload | Repetitions | Prepare | Start | Publish with receipt | Snapshot | Transfer receipt | Restore |
|---|---:|---:|---:|---:|---:|---:|---:|
| yield/64 B | 10 | 2.4 | 0.9 | 3.0 | 0.7 | 0.4 | 2.3 |
| yield/1 MiB | 10 | 2.5 | 119.4 | 218.2 | 231.0 | 16.2 | 197.2 |
| yield/65 MiB | 4 | 12.1 | 9088.1 | 16661.2 | 16753.8 | 1568.3 | 13568.9 |
| request/64 B | 10 | 3.4 | 0.8 | 4.9 | 0.9 | 0.5 | 4.2 |
| request/1 MiB | 10 | 3.3 | 113.9 | 645.2 | 214.1 | 14.9 | 198.8 |
| request/65 MiB | 4 | 19.6 | 9117.7 | 45654.6 | 16426.0 | 1616.5 | 13595.6 |

The existing `AllocationBudget` wraps the process allocator with its representable
maximum limit; it counts requested bytes and does not support resize/remap.
Instrumentation affects these timings and allocation shapes. The following are
maximum observed live requested bytes, excluding allocator metadata, RSS, input
construction, and the separate Prepared owner. Resident and output peaks are
separate allocation domains and must not be added as a simultaneous peak.

| Fixture/payload | Checkpoint | Retained receipt | Publication resident peak | Publication output peak | Restore peak |
|---|---:|---:|---:|---:|---:|
| yield/64 B | 142 | 254 | 7436 | 22 | 4174 |
| yield/1 MiB | 1048658 | 1048770 | 3676772 | 22 | 1576212 |
| yield/65 MiB | 68157524 | 68157636 | 238557801 | 22 | 102239512 |
| request/64 B | 157 | 269 | 7317 | 3724 | 4726 |
| request/1 MiB | 1048673 | 1048785 | 3677044 | 3724 | 1576440 |
| request/65 MiB | 68157539 | 68157651 | 238558073 | 3724 | 102239738 |

Receipt storage belongs to the **resident allocator**, not the encoded-outcome
allocator. After transfer it retains the full checkpoint plus 112 bytes on this
target, including the issuer identity. That memory remains until receipt
deinitialization. Publication's live resident allocation before retirement is
also recorded in JSONL. A snapshot measurement retains the existing receipt while
creating a second byte copy; it is not the cost of a receipt-free resident.

Preparation retains 3,708 requested bytes for the yield program and 4,118 for
the request program (peaks 5,620 and 5,898). Those counts exclude live resident
and receipt owners. The 65 MiB cases have only four repeated observations and
support no tail-latency claim. Process-allocator reuse, power state and load affect
small timings. Snapshot and publication perform different work; their timings
are not a before/after comparison. These measurements establish local costs and
the serialization/memory tradeoff, not a product or provider speedup.

## Typed hyperfunction transfer

The source-agreement root consumes Horos's ordinary typed hyperfunction images
through the existing native and WASM evaluators. Its 23 fixtures cover ignored
peers and successor states, retained definitions, lazy data, nested nominal Need
families, task acquisition, repeated and adaptive requests, requester disposal,
captured step and completion values, task-local cells, and three distinct
composition endpoints. All 256 byte inputs check the
heterogeneous composition result; inputs 0, 7 and 255 also restore each instruction.

Task fixtures compare an uninterrupted resident with the independent source
oracle and native/WASM execution restored from portable states. Quantum-one cuts
include the first external request before successor demand and counterpart
returns with non-tail work still pending. Successful, overflowing and cancelled
executions retain exact effect, result, failure and cleanup observations.
Acquiring a task produces no task effects. Two adaptive reply sequences select
different numbers of counterpart requests. These finite observations establish
the exercised demand and transfer behavior, not termination of arbitrary
recursive programs.

The migration's coalescing images were also measured on an Apple M2 Pro with
Zig 0.17.0, native `safe`, WASM `small`, and Node 26.12.1. Baseline images came
from Horos `ae8ace5feecfda2e194b8ecad6fbe3a86ff91108`. The candidate snapshot's
source matches Horos `5bea02f41e6ca5cbc41f91ad7497f48742004557` except for its
package-version string. The image identities and authoring costs are recorded
in that candidate's `docs/recursive-interaction.md`.

| Fixture | Quantum-one invocations, baseline → candidate | WASM drive ms | Native invocation ms |
|---|---:|---:|---:|
| duplicate | 56 → 57 | 45.953 → 47.008 | 17.614 → 17.752 |
| configured | 58 → 59 | 49.090 → 48.279 | 18.510 → 18.749 |
| lazy | 26 → 27 | 19.221 → 20.899 | 8.346 → 9.057 |

All 283 quantum-one observations compared native/WASM bytes, alternating the
checkpoint producer. Inputs `(2,3)` produced `(12,13)`, `(12,14)` and `(2,3)`
respectively, matching the independent source oracle. Timing medians use twelve
batch means of sixteen executions after twenty-four warmups per image/backend;
baseline/candidate order alternates and every result is checked. WASM timing
excludes preparation, start and close. Native timing includes fresh sessions,
codecs, framing, IPC and Node scheduling. Concurrent qualification was running;
these local observations impose no timing gate or claim of isolated VM cost.

The measured WASM SHA-256 is
`91107599c58c85b115db4bed8b5181b4ace156887406f69629c55a793acc443f`;
the native fixture SHA-256 is
`92c4de2046dbb542b655d51284f9d75b774fbc855a8f58cf9ee67f7e0929a72b`.
Both use the source/compiler/content bindings in `src/semantic_packaged.zig`.

## Stateful service composition

The Horos paper witness uses the existing generator and protected region/cell
mechanisms. `stable_source.zig` runs empty, two-request, overflow, cancellation,
swapped-reply and two-instance scenarios both uninterrupted and restored at
yields. It checks request ids, prior counter values, final counters, finalizer
multiplicity and that a next command cannot enter before the prior reply. Two
equal-typed service instances exist concurrently and each returns prior zero.

A one-step native witness also checks the control positions used by Horos's
interaction projection: local perform enters its clause atomically, and yield
installs its successor before suspending. Restored checkpoints cancel successfully
at both positions. This distinguishes actual runtime prefixes from extra paths
introduced by a conservative analysis.

`source_agreement.mjs` compares actual native/WASM execution and canonical state
transfer with the independent authored-source oracle. For the single-service
fixtures it additionally checks that projected native traces belong to Horos's
implementation-checked finite interaction graph. The graph is optional test
output, never runtime admission or a new state format. Existing source fixtures
continue to discriminate shared aliases from distinct owners; existing publication
checks retain issuer/generation/consumed-receipt and allocation-failure guarantees.

These checks establish the exercised finite traces. Fair scheduling, arrival of
external outcomes and sufficient resources remain premises of completion. Legal
multi-shot continuations do not authorize duplicate external settlement.
