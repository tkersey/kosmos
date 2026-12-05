# Verification boundaries

[TigerStyle](https://github.com/tkersey/kosmos/blob/main/docs/tiger-style.md) adds a concurrent development-source gate. Its native
auditor self-tests and full-source audit of the committed candidate must pass
along with all existing runtime qualification lanes. `Complete qualification` requires both results,
the `Compiled exhaustive mutation` job and every `Qualify outside the budget / ` lane.

Runtime qualification has a single workflow budget, temporarily 1,200 seconds: `Runtime
qualification budget` requires every `Qualify / ` lane to have succeeded within 1,200
seconds of the run attempt's start. A warm run takes 740 to 863 s. Each `compiled` part
compiles the same 240-test binary in about 210 to 280 s and then runs its share in 250
to 330 s, and with 31 jobs on 20 runners a part can wait about three minutes to start.
The parts already compile in parallel, so sharing one test build alone would put the
build before the runs and save runner time, not elapsed time; returning to 600 seconds
also needs shorter runs per part. While the budget is 1,200 seconds, each budgeted lane's
job limit is 26 minutes instead of 20, so that cache work cannot push a lane that fits the
budget past its job limit (below). These jobs are required but outside that budget:

| Job | Runs | Time limit |
| --- | --- | --- |
| `TigerStyle` | the source gate above | 10 minutes |
| `Compiled exhaustive mutation` | `check-compiled-exhaustive` | 30 minutes |
| `Qualify outside the budget / ahead` | `check-ahead-root` | 45 minutes |
| `Qualify outside the budget / ahead-approval` | `check-ahead-approval` | 45 minutes |
| `Qualify outside the budget / ahead-proof` | `check-ahead-proof` | 45 minutes |
| `Qualify outside the budget / compiled-executors` | `check-compiled -Dcompiled-group=executors` | 45 minutes |

The three ahead-of-time lanes are outside the budget because each is one compilation
of one root's tables, longer than the budget on a hosted runner (850 s and 790 s for the
first two in run 47114075922), which no split can shorten. The `compiled-executors` lane
runs the compiled tier's mixed-executor sweep (`src/compiled/executor_tests.zig`). Requiring them, as the exhaustive mutation job is
required, keeps every check on every run without lengthening the budget for the lanes
that fit it. They run the same
steps, compiler cache keys and cache saves as the budgeted lanes; only the budget gate
does not wait for them, and their 45-minute job limit is their only time limit. A lane
stopped by that limit has not qualified the commit, whatever stopped it: its tests did not
run. The limit was 20 minutes until `ahead` was stopped before its tests in run
47171981197 after compiling for more than 1,186 s. Its tables had not changed: the
compile time follows the runner's CPU (799 to 850 s on a Xeon 6975P-C, more than 1,186 s
on an EPYC 7763) and has varied by up to 31% on one CPU model with the same tables
(1,047 to 1,379 s on an EPYC 9V74). The limit stays at 45 minutes until the tables are
read through small copies and CI shows the new compile times.
`check-ahead-corpus` stays in the budget.

The four ahead-of-time lanes compile their tests without debug info. The ahead-of-time
form inlines every handler at every site, and its debug info is about half of the
compile: stripped, the `check-ahead-root` test binary compiled locally in 297 instead of
636 CPU seconds, with a peak of 3.9 instead of 9.4 GB. A failing stripped lane names the
test and prints its panic message, but no stack frames (`Cannot print stack trace: stack
tracing is disabled`). To see the frames, rerun the lane with its debug info, naming the
lane's step in place of `check-ahead-root`:

```sh
zig build check-ahead-root -Dahead-symbols=true -Doptimize=safe -Dpackaged-runtime=true
```

`-Dahead-symbols` changes only these four lanes; the product, `ahead-bench` and release
builds keep their debug info.

The native roots preserve the evaluator and language contracts:

- `check-compiled` checks the native compiled executor, including instruction
  refusals against base prefixes. `check-compiled-lockstep` checks the three-way
  comparison. `check-compiled-exhaustive` mutates every record field of the W6
  guest's KCI in its own CI job outside the 600-second budget. The [compiled executor checks](compiled-base.md)
  give the allocation, fuel and mutation coverage.
- `check-compiled -Dcompiled-group=<part>` runs one of five parts of `check-compiled`'s
  test binary: `first`, `second`, `third` and `fourth` in the budget and `executors`
  outside it. Every part builds the binary that `check-compiled` alone runs, and
  `test/current/compiled_part.mjs` runs the part's tests over Zig's test-runner
  protocol. The parts come from `compiled_parts` in `build.zig`: each test belongs to
  the entry with the longest prefix of its name (the empty prefix of `first` takes every
  test no other entry names), and an entry naming several parts deals its tests to them
  in turn in the binary's order, as the lineage tests are dealt to the four budgeted
  parts. Before running anything, every part lists the binary's tests, derives the
  whole assignment and fails unless each test has exactly one part and every prefix
  selects a test; it prints how many tests each part holds (97, 64, 44, 32 and 6 of the
  243 at this split). `first` also runs `check-typings`, the metered wasm publication
  and `check-natives`. Without the option, `check-compiled` runs the whole binary at
  once as before. CI runs every part; a new `CompiledGroup` member needs its own lane.
- `check-ahead-root`, `check-ahead-corpus`, `check-ahead-approval` and `check-ahead-proof`: the [ahead-of-time form](compiled-base.md#ahead-of-time-form) of the packaged root against T, of the compiled fuzz corpus against base and T, of an unapproved and an approved root in the shipped plain form, and each compiled-in entry's own program against T with the build-time proof of its name and lineage.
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
- `check-registry`: the registry and serial tests, the Host tests
  (`test/v2/host.zig` and `test/v2/publication.zig`) and the example host
  (`examples/host.zig`) in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall.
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
  fallback until `Host.discardResident`; close releasing only a terminal
  resident and discard releasing any live resident; linear decoding of encoded collection elements
  and checkpoints that do not re-derive schema facts; a lockstep restore whose
  cut comparison exhausts memory at every allocation; 256 pinned fuzz seeds; 48
  pinned resident simulation seeds and the 21 recorded traces (below); the value
  boundary over both public roots, which reaches no artifact core,
  `artifact.Admitted` or `trusted.View` (below); every engine transaction
  settling only on its issuer; a receipt ticket transferring only the live state
  that issued it, once; a running session whose runtime handle is released or null
  returning `InvalidState` from its cut check, run and checkpoint; for an interpreter
  artifact other than the pinned core, refusal of the direct and
  lockstep realizations by the direct session, lockstep, execution, resident and
  capsule entrances before any allocation or input consumption, and refusal of
  certification, while the same preparation still runs on the core; one admitted
  guest shared with the packaged evaluator publishing identical transcripts and
  receipts on the core, direct and lockstep realizations, and the same guest
  shared with a rewritten interpreter refused by the internal direct and lockstep
  constructors with `RealizationUnqualified`; that a stored
  identity label beside the executed core cannot qualify it, nor validate a
  derivation against another root; and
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
restored cut of every outcome kind followed by zero-quantum re-observation.
A step at quantum 64 followed by `publish(.none, 0)` from the multi-shot and handler cuts witnesses the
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
direct resident must refuse every internal core-only operation with `UnprojectableCut` and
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
host can reach in the internal handle's tests, by a handle literal around its
sealed pointer); a subject realization; and a preparation: from the image under
the interpreter, or from one admitted guest, released before the run, that the
oracle shares under the interpreter and the subject under the same interpreter or,
for the pinned core, the packaged evaluator. Version 1 traces, recorded
before that dimension, replay as image preparations. A core resident over the
same interpreter is the oracle, and both receive the same events: publications
of every control at drawn quanta, a publication or restore under an injected
allocation failure, restores and capsule resumptions on a drawn realization,
core-only observations, certification of recorded segments (genuine, from a
foreign start cut, or with altered guest work), for a lockstep subject a stale
direct candidate, and handle misuse against a Host the simulator keeps beside
the subject, which holds a live object of every handle kind. A misuse event
makes one invalid handle of every kind: a stale handle whose slot a new object
took, a released handle, a live handle with its slot or serial altered, another
kind's live handle, or another Host's handle. It passes each to every handle
position of that kind, generated at compile time from the Host's declarations
and listed in the [host API reference](host-api.md#handle-positions), with every
other argument valid, so recorded traces replay unchanged and no run depends on
which misuse events it drew. The handle law requires each call to be refused
with `InvalidHandle` and the Host's census, its live residents' checkpoints,
its live experiments' status and the other Host to be unchanged, checked
against the simulator's own record of which handles it created and retired. After each event executable laws check agreement with
the oracle, admission (including the realization each constructor selects),
resource failures, release (a released resident leaves no allocation behind in
the run's debug allocator), the fence, certification, fallback counters,
lockstep statistics, the `ElementOffsets` bound of one list per live container,
close and discard, handle misuse, terminal zero-quantum re-observation and compiler ancestry;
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
refuse a released handle with `InvalidState`, and the derived artifact to validate against it exactly
when it is the packaged parent.
Every run records a trace of its program images and events, and a
recorded trace replays independently of the generator.

The host contract is the `Host` and the values it takes and returns, stated once
in [executable semantics](executable-semantics.md#ownership-boundary). Each of
its laws has one deciding site, and each site has its own checks; `check-registry` runs
the registry and serial tests, the Host tests (`test/v2/host.zig` and
`test/v2/publication.zig`) and the example host in Debug, ReleaseSafe, ReleaseFast and ReleaseSmall:

| Law | Deciding site | Checks |
| --- | --- | --- |
| A handle names a live object of its type that this Host issued, or the call is refused with `InvalidHandle` and changes no object | `Registry.resolve`: one bounds check, one load, one compare, in every build | registry tests for stale, released twice, forged slot, forged serial, slot only, zero, all ones, cross-type and another registry's handle, and slot reuse under a new serial; the simulator's handle law; `check-kernel`'s raw-export misuse within one instance and across two |
| Each counter issues strictly increasing serials below 2^48 | `serials.reserve` and `Reservation.issue` | serial tests for order and exhaustion; the kernel raises each instance's counter to a floor scattered from its identity, so instances with distinct identities issue disjoint serials unless their ranges meet (probability below 2n/2^47 after n issues), and instances with the same identity share serials |
| A call made while another call on the same Host runs, including `destroy` and every call made while `destroy` discards, is refused with `Busy` | `Registry.enter`; `destroy` stays entered until it frees the Host | registry tests; the Host refusing re-entry from a switch owner, a verifier and a resident's allocator, `destroy` inside a call, and calls from allocators while `destroy` discards (`test/v2`) |
| A zero capacity refuses creation of that kind with `RegistryFull` and every handle of it with `InvalidHandle` | `Registry.create` and `Registry.resolve` over an empty table | registry and Host zero-capacity tests |
| A failed creation spends no serial and takes no slot | `Registry.register` cancels the reservation on failure and issues on success | failed construction with one serial left, allocation failure and `RegistryFull` at capacity |
| A consuming operation retires its object only when it succeeds | `Registry.consume` and `Lease.retire` | close of an unfinished resident leaves it live (registry, Host and kernel tests); a failed transfer leaves the resident live (publication tests) |
| Close requires a terminal resident. Discard releases any live resident without allocation | `Resident.close` and `Resident.discard`, used by the Host and kernel | Host tests for an advanced candidate after allocation failure and an uncertain switch, fenced direct and lockstep tests, simulator `slot` law and `check-kernel` |
| A receipt transfers only the live state that issued it, once; `releaseResident` is the transfer whose receipt is the creation ticket (the issuer at generation 0, no outer revision, no kind), so it retires only a resident that has committed nothing since its creation | `names(ticket, kind, state)`; `Resident.release` is `transfer(null, null)` and decides nothing itself | the direct test "a receipt ticket transfers only the live state that issued it, once"; publication tests; the Host test "a host releases a resident that has committed nothing since the host created it" |
| The resident's runtime is the one its realization runs: the core's selected artifact, or the preparation's artifact for a direct resident | `Execution.runtime`, which `retainPrepared` and `Host.residentRuntime` both read | the Host test "a host reads the runtime a resident runs without moving it onto the core" (a direct resident stays direct; an uncertain switch refuses with `PublicationUncertain`); the example host, which observes the previous artifact after a rejected switch and the target after a committed one |
| A preparation takes one preparation slot in every realization, so an ABI 7 kernel holds 16 in each | the private `prepareSelected` constructor shared by Host and Diagnostics; the kernel selects the public entry point for its realization | the Host test "a diagnostic preparation holds one preparation slot in every realization"; `check-kernel` fills 16 preparations and is refused the 17th |
| `kosmos.default_realization` is the engine's default | `default_realization` in `src/boundary/host.zig`, which names `runtime_types.default_realization` | the semantic test "the stable default realization is the engine's default realization" |
| Stable errors belong to the same 14-name vocabulary in both modules | The registry distinguishes lookup errors from engine refusals. The finite classifier rejects unlisted names, and the checked backend classifies its open error set at runtime | `check-host-api` checks every stable signature, `check-direct` includes the unclassified-error compile-fail control, and `check-registry` distinguishes the two origins of `InvalidHandle` |
| No contract position holds a pointer, slice, allocator or lent type outside the allowance below | `src/boundary/values.zig`, at compile time, with the policy `values.contract` | the walk over the root and the checked surface, which also requires every Kosmos type it reaches without a public name to have no declarations (`values.native` names Kosmos's source directories and top-level files, shared with the reference generator); negative controls for a returned `*const` counter, `[]const` digests and `Allocator`, a lent `?*` counter, an undeclared decoded slice, results of operations whose receiver is `*const Host` or `?*Host`, a lent type returned, passed to a Host-less function, held in a field and in an array parameter, a Host pointer as a later parameter, a callback given an allocator, a mutable slice, a slice of an unnamed type or a pointer as its first parameter, a lent type's field holding a `*const Host` or a pointer to Kosmos state, and a method of a lent type and of a decoded tree returning a pointer; the compile-fail control `test/compile_fail/receipt_identity.zig` |
| `kosmos_recovery` declares the ordinary names, and one function decides which compiler validates and exports an artifact | `src/root.zig` is both modules' root; the build option `kosmos_selection` selects the compiler, and `Compiler.Options` and its explicit policy conversion serve both compilers; `recovers` in `src/semantic/recovery_compiler.zig` | by construction; the recovery consumer validates and exports a checked artifact (`.transport`) and an ordinary one (`.lowering`) through the same module |
| The host API reference names every public declaration, its field defaults, the checked declarations that differ and every handle position | `src/host_api.zig` generates `docs/host-api.md` from the root and the checked surface | `check-host-api` |
| The public package supplies the Horos instance used by Kosmos | The `kosmos` Zig dependency exports `kosmos`, `kosmos_recovery`, `horos` and `horos_data` | The extracted-package consumer builds `examples/host.zig` and its own client with these imports, compiles an interpretation with Horos and decodes a published outcome. The example also runs under `check-registry` in every native mode. |

The value walk and the rules it decides are stated once, in
[ownership boundary](executable-semantics.md#ownership-boundary). Its policy,
`values.contract`, names the two lent types and the decoded trees
(`Capsule.Envelope`, `Capsule.Command`, `Compiler.Source`,
`Compiler.SourceReferences` and the Horos source module). It refuses a generic
function, an opaque value other than the Host, a bare function type and an atomic
anywhere, and its test requires the engines, the guest core, the admitted artifact
and its view to be unreachable.
It decides types, not provenance: that each `[]u8` result was allocated with the
caller's allocator holds by how the operations are written and by the
leak-checking allocator every test uses. Receipt bytes are the caller's and the
ticket does not bind them; Kosmos does not check them at transfer.

Two diagnostics remain for defects inside Kosmos that the registry cannot see:
the debug allocator, which every test uses and which the simulator wraps per run
to require that a released resident leaves no allocation behind, and safe-build
poison, which fills freed and undefined memory with `0xaa` so that a stale read
fails at its first use.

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
The stale pair was caught by the ownership law's session ledger, which this round
deleted; without the ledger its sweep faulted on poisoned memory or a safety panic in
87 of 790 affected seeds, and its traces are no longer pinned. Certification
bound to a host's `Prepared` was not re-injected: the current `Resident.certify`
takes no `Prepared` and cannot express it. The recorded trace of each other
catch is pinned in `test/direct/simulation`, fails on its defective version, and
replays clean in `check-direct`, together with the sweep seeds that caught a
defect. A mutation in which the direct fallback refuses a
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
(`carried-label-wrapper.ksim`); the value walk refuses such a field.

That handle still exposed its core. At `b704eac` a host could write a label
through `RuntimeArtifact.core`, build a handle around any core, share a raw core
through `Prepared.share`, and reach the core through a session's driver and the
source export results. The type rule of that time reported eight such
exposures there, and three compile-fail controls, deleted in 9.4.0 with the
pointer-based surface, compiled there as written against that API. Restored in a scratch worktree of `b704eac`, the simulator's
forged interpreter admits a copy of the rewritten interpreter and writes the
pinned identity into its core, and the label law compares every artifact's
labels with the bytes its executable runs. It caught every forged run before
the first entrance and nothing else: 7 of the 76 pinned runs (the 48 seeds,
eight defect seeds and 20 traces then pinned), all 7 forged, and 1,201 of 10,000
sweep runs (seeds 9000000 to 9009999), all 1,201 forged. At this head the
forgery cannot be written. `core-label-forgery.ksim`, a forged guest-runtime
run recorded at `3d2e9e3`, fails the label law at its first event at `b704eac`
and replays clean.

The switch under an open transaction needs no toggle: at `7632de2` the
transaction law caught it, in 10 of the then 89 pinned runs and 1,594 of 10,000
sweep seeds, each a direct or lockstep subject whose `coreSession` succeeded
with a transaction open; since then every such switch is refused with
`InvalidState` and the realization is unchanged.
`direct-switch-under-transaction.ksim` (guest runtime) and
`lockstep-switch-under-transaction.ksim` (guest) are caught by the transaction
law at `7632de2` and replay clean.

The handle law was calibrated the same way. With `Registry.resolve` restored to
accept any occupied slot whatever its serial, in a scratch copy of `f87197e`, the registry tests refuse it in three tests, and the simulator's first
affected pinned run reports the handle law ("a handle that names no live object
was accepted"); the next affected run stops at a safety panic in `resolve`. With
`resolve` intact the same runs are lawful.

The 21 traces in `test/direct/simulation` are pairwise distinct. This round
removed the 27 that pinned catches of the deleted ownership law: the 15
`copied-*` traces, the three `released-*` and three `stale-pair-*` traces,
`moved-pair-release.ksim`, `recycled-sealed-receipt.ksim`,
`reused-receipt-address.ksim`, `substituted-retained-core.ksim`,
`foreign-issuer-transaction.ksim` and `replaced-issuer-transaction.ksim`. Their
defects were copies and stale releases of tenured objects, and the ledger that
reported them is gone. It added `handle-misuse.ksim`, seed 5's image run with
one misuse of each kind appended. The 17 earliest traces are version 1 and
replay as image preparations; the four others are version 2 and cover all three
preparations. The simulator's `transact` and `misuse` events each add a tag to
version 2 without changing any earlier event's encoding. `check-direct` decodes
and re-encodes every recorded trace, requires a replayed version 2 trace to
record exactly its input, and requires decoding to refuse a guest preparation
under another interpreter, an unknown preparation or version, and a truncated
trace.

The semantic suites share setup in `src/semantic/test_support.zig`, which has
no test declarations. Each suite retains its own cases and expected results.
Behavioral, lifecycle, custody and restore regressions of the internal session and
resident in `src/semantic/stable_source_tests.zig` and
`src/interpreter_v2/resident_binding_tests.zig`, `source_regressions.zig` and the
Host's publication suite run against the semantic runtime. The internal suites
assert storage, rollback journals, collection cursors and counters that the Host
does not expose, so they drive the internal session and resident directly. In
`test/v2`, `host.zig` and `publication.zig` import only the public `kosmos` module;
`hosted.zig` and the suites built on it (`control_provenance.zig`,
`control_provenance_alias.zig`, `implicit_disposal.zig` and `native_decode.zig`) drive
a `kosmos.Host` through `src/root.zig` and `kosmos.Diagnostics`, and `native_decode.zig`
also decodes with the internal invocation codec; `source_regressions.zig` drives the
internal session, `publication_bench.zig` uses the internal allocation budget, and
`activation_storage_wasm.zig` tests the internal activation slots. Guest-state assertions inspect canonical checkpoints;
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

`check-lineage-sweeps` is a diagnostic step outside `check-compiled` and every CI
lane. It runs the slowest lineage sweeps: shared against private checks at every
sampled scratch limit, at every lineage work unit boundary, a cold shared check
against a private one at every sampled caller allocation, shared ancestry with the
parent kept and the root export evicted against private ancestry at every sampled
scratch limit, and a 257-step identity lineage accepted with `steps = 257`.
`check-compiled` keeps the cheap half of the ceiling test: the same lineage is
refused with `RelationLimit` at the default.

The build fetches the hash-pinned Kosmos `62279bce8e916e7fe613fe4575b3bc12e530596f`
archive only as the independent evaluator for differential comparisons and
benchmarks. The historical guest evaluator, its storage and lifecycle code are
immutable, and it compiles against its own pinned Horos data module
(`horos_historical` in `build.zig.zon`, Horos `d79310b`), whose opcode set ends
at 47. A newer Horos therefore never has to be patched into it. Comparisons pass
images, arguments, responses and checkpoints as bytes; the one typed value that
crosses, a cancellation reason, is rebuilt by tag in `lifecycle_tests.zig`. The build does not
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
Both fetches, the Horos admission and the baseline, run with only `PATH`, the proxy
variables (`http_proxy`, `https_proxy`, `all_proxy` and their upper-case forms) that are
set, and their own `ZIG_GLOBAL_CACHE_DIR`; the extractions run with `PATH` alone. Zig
hashes a Run step's declared environment into its output directory, so an inherited
environment, whose step and run variables change with every CI step, moved the baseline's
verified archive and extracted source on every invocation: each one repacked the archive
(about a minute) and recompiled every test that imports the baseline, once when a lane
compiled and again when it checked.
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
  compiled native/WASM execution for 74 source examples, including all 42
  historical examples, 23 typed hyperfunction fixtures and Horos's
  `byte-array-kinds` and `byte-text-kinds` re-typing fixtures, whose cases also
  equal the source oracle's hand-written expectations. Captured Need cases
  exercise distinct entry arguments, completion effects, repeated requests and
  disposal, and a completion using a cell allocated inside its task through
  resident execution and every restored quantum-one cut.
- `check-kernel`: the real JS embedding and canonical native/WASM ABI observations,
  many objects per instance with handle misuse refused, and `src/embedding/abi.mjs`
  equal to the table generated from the Host signatures. It also runs the plan
  probe, a test-mode build of the kernel in which tier T's existing test hook can
  alter one compiled role between lowering and validation. On a fresh instance
  per role, each of the five altered roles is refused by the in-WASM validator
  naming that role, the child prepares and runs on base with no pair, its
  outcomes equal the native bytes and its replay covers no compiled segment.
  The hook exists only in test builds, so the shipped kernel is unchanged.
  `typing_cases.mjs` runs every crafted `blob_slice` and `blob_span` typing case
  of `check-typings` in the kernel and in the native peer and requires both to
  equal the expected outcome byte for byte. `check-lockstep-portable` runs it
  again with the lockstep kernel and peer in its first source group.
- `check-capacity`: guest buffer bounds, physical memory growth and unchanged retry
  input; the fixed-memory case changes only the real module's memory declaration.
  Its existing large-request fixture uses Horos named functions and nested
  typed records. Independent expected payload/result bytes are unchanged and
  checked in both native and WASM execution. The production interpreter still
  imports only `horos_data`.
- `check-codecs`: JS byte/value ownership, cross-realm inputs, ABI admission,
  regular-file reads, and existing v1 bundle acquisition/verification.
- `check-browser`: actual Chromium and Firefox Worker → native → fresh Worker transfers,
  including retained scoped computations and explicit handle cleanup. One Worker
  per browser also runs every crafted `blob_slice` and `blob_span` typing case and
  must report the same counts, with no outcome differing from its expected
  bytes, as the same kernel in Node.
- `check-package`: the extracted npm consumer and small public CLI, not source imports.

`check` composes these existing roots. Node/browser dependencies stop at these
explicit checks and the optional JS consumer. Native and source-dependent checks
share a build graph; no per-feature wrapper rebuilds the authoring machinery.

The source comparison overlaps the independent native child and WASM execution
for each identical immutable command. It awaits both before the next observation,
retaining every restore, transfer checkpoint, byte comparison and source assertion.

CI distributes the aggregate `check` dependencies across session behavior,
session ownership/failure, source regression, native owners, ordinary and checked
drivers, authored root heap collection, ordinary and recovery specialization, publication, source
agreement and portable qualification. The session partitions retain all 90 named cases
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
then the same lane or its related lane across dependency-lock changes. A matrix entry may
name its related lane with `related`: the compiled parts name another part, since every
part builds the same test binary. Zig's input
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
the start of the run attempt, is the only pass/fail time limit of the budgeted lanes. Each
budgeted lane's job carries `timeout-minutes: 20` only as a backstop against a runaway
step: a lane still running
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
`unstage`, that compilation. The cache steps can push a lane past its 26-minute limit
only when the lane's other steps, that compilation included, take more than
1,560 − 245 − 91 = 1,224 s, so only in a lane that fails the 1,200-second gate without them.
Every lane that finishes compiling therefore leaves its compiles for the full rerun,
unless a cache step fails or the tree cannot be saved (no access times, an entry neither
a file nor a directory, no pairing tool, nothing used, over the ceiling): the stage and
the compile save run directly after the last compilation, whenever it ends, and take at most 21 + 70 = 91 s, so they finish
before the job limit for any compilation that ends by 1,469 s into its job, far later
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
request runs `Closed pull request caches` through `pull_request`, also without checkout
and with only `actions: write`; it deletes every cache of the pull request's merge ref.
A fork's pull request runs it with a read-only token, and its ref holds no caches to
delete. A run still in progress at the close can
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
succeeds; when that cleanup stops with a warning, times out, is cancelled or never starts
(GitHub starts no `pull_request` run for a pull request with a merge conflict) and no run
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
a separate runner, and so does the authored root's growing-heap collection over a large
quantum (`check-semantic-root-heap`, root `test_semantic_root_heap.zig`, which selects
exactly the tests of `src/semantic_root_heap_tests.zig`). That one test took 218 of the
400 seconds the driver tests ran locally, and alone it compiles in half the driver's
time, so it runs on its own runner while the ordinary driver tests run on theirs.
The ordinary driver uses the legacy compiler and compares the shipped artifact
byte for byte with the independently regenerated core. The checked recovery
driver uses the optional compiler and the authenticated packaged core to exercise
both branch paths and restore interrupted phases. The local `check-semantic-driver`
and `check-native` targets include all three suites.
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
selected test still executes. Every budgeted lane's job has a 26-minute limit, only a
backstop against a runaway step; for a lane outside the budget the same limit is its only
time limit. The runtime budget gate first lists its own run
attempt's jobs. GitHub lists a job that a rerun of only the failed jobs, or of one job,
did not run again under the new attempt's number but with its original start time,
which precedes the attempt's start. The gate therefore fails, telling the maintainer to
re-run all jobs, when any `Qualify / ` job started before its attempt or none is listed;
otherwise it checks elapsed time from the attempt's start against the budget without
waiting for TigerStyle, the exhaustive mutation job or the lanes outside the budget,
whose job names do not start with `Qualify / `. The terminal gate requires the bounded
runtime qualification and every exempt job to succeed. The budget gate is the only
pass/fail time gate of the budgeted lanes; no cache limit decides qualification. The 20 s limits
`tools/zig-cache.sh` sets on its own steps and `stop()`'s deadline end only cache work:
after either fires, no later step in that job saves a compiler cache. The one-minute
timeouts of the restore and of the compile save end only that action, not the job's
later saves: after a restore timeout `track` discards what was extracted and the job
compiles and saves as after a miss, and after a compile-save timeout `unstage` stops
the leftover `tar` and the admission and the checked save go on. The compiler cache
retention job runs outside both gates. A truly
cold run on a slow runner can exceed the budget; recover with a full rerun of the whole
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
owner resolution. Existing receipt, issuer/generation and artifact checks remain in
their original roots.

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
aggregate budget gate requires both lanes, including their cache-save steps.

The replay constructor and example are outside the explicit retained semantic
source closure. They do not change `semantic-core.kar`; the existing driver root
still compares that artifact with independent fresh source generation. BPI3,
PST3, invocation envelopes and the kernel ABI remain unchanged.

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
mechanisms. `stable_source_tests.zig` runs empty, two-request, overflow, cancellation,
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
