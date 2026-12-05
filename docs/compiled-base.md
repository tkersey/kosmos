# Compiled base executor

The compiled executor lowers the selected interpreter artifact's main image and
its projector (helper 0) to KCI, which tier T's engine runs behind
`driver.Outer`. The base (`src/base/session.zig`) is the definition it is
checked against. Each law below is the assertion of the named test or check
step; that code is its definition.

## Components

| File | Role |
|---|---|
| `src/base/ops.zig` | `ops.operate`, the dispatch of operations for the base and tier T's generic path. |
| `src/compiled/kci.zig` | KCI, the compiled image, and the rules `classify`, `consumes`, `straight` and `transfer`. |
| `src/compiled/lower.zig` | `lower.compile`: an admitted image and its liveness facts to KCI, within `lower.Limits`. |
| `src/compiled/verify.zig` | `verify.validate`: KCI checked against its admitted image; `verify.straight`. |
| `src/compiled/repr.zig` | Native layouts (`Catalog`), the reference-counted `Heap`, and the capacity decision (`decide`, `exhaust`, `Metered`). |
| `src/compiled/codec.zig` | `Codec` and `Encoder`: native values from and to canonical bytes. |
| `src/compiled/engine.zig` | `Engine`: tier T's executor over KCI, counting base transitions. |
| `src/compiled/bridge.zig` | `Exact.toState`, `Exact.toBytes` and `Exact.fromState`: a parked engine to and from the base's outer state. |
| `src/compiled/session.zig` | `Session`: the compiled outer, with transactions, deoptimization and re-optimization. |
| `src/compiled/code.zig` | `Code.create` binds validated main and projector images to the artifact and κ. `createImage` has no artifact and always fails `qualifies`. |
| `src/compiled/identity.zig` | `over` computes κ with SHA-256 over length-framed inputs in order. `digest` caches it in process. |
| `src/compiled/lockstep.zig` | `Triple`: the core, the compiled outer and the direct engine in lockstep. |
| `src/compiled/tables.zig` | The compiled-in table source `Fixed`, read at compile time. The engine's own source, `Lowered`, reads the lowered image at run time and has no size. The engine's charge, edge transfer, terminators, counter observation and function arrival are written once over either source, as T's own functions with T's function boundaries; the ahead-of-time form inlines them with its source. |
| `src/compiled/ahead.zig` | The ahead-of-time form: `Skeleton` derives each function's control at compile time from compiled-in tables and the engine's bodies; `bind` selects it for both roles, or for neither, only when every compiled-in table of both roles equals the local, validated plan. |
| `src/compiled/ahead_plan.zig` | The liveness rows the ahead-of-time form stores at its exits, derived from the validated facts by one walk that the generator builds tables with and `bind` compares tables with, without allocating. |
| `src/compiled/ahead_generate.zig` | The build-time generator: a `<sha256>.kar` root to ZON tables, which contain no code. |
| `src/compiled/ahead_lineage.zig` | `prove`, the build-time proof of a named entry: its name, its root against the build's packaged core and its carried lineage. It is outside the compiler identity, which hashes only what the generated code is made from. |
| `src/compiled/ahead_proof.zig` | The own-program proof: an entry's embedded program on T and on the ahead-of-time form, side by side, from least inputs and least replies. |
| `src/compiled/ahead_corpus.zig` | The compiled fuzz corpus: generated programs' tables for the `check-ahead-corpus` lane. |

## Laws

Tests are in `src/compiled/`.

### Selection and identity

κ hashes the contract, semantic source digest, Horos package identifier, each
listed source path and its bytes, tier, and target architecture–OS–ABI string.
Code and κ stay in process. Zig version, optimization mode, standard library,
strict-decision setting and build script are outside that identity.

- `three injected W6 compilation allocation failures leave compiled code absent` (`w6_tests.zig`)
- `a 65-operand projector product selects base and reports its block`,
  `a missing projector entry guard selects base and reports the validator location`,
  `a 65-input main selects base and reports the entry block` (`w6_tests.zig`)
- `W6 and its projector sibling select compiled only with their matching code` (`w6_tests.zig`)
- `the listed inclusions and exclusions hold and byte edits change the digest` (`identity_tests.zig`)
- Configuration fails for a compiled-path file that `parsedSource` reports
  unfollowed (`build.zig`, `Closure.derive`).

### Lowering, validation and the engine

- `the packaged main and four helpers lower to nonempty op arrays` (`engine_tests.zig`)
- `validation accepts the five packaged images and 256 generated programs` (`verify_tests.zig`)
- `applied and rejected mutation counts match in each seeded class` (`verify_tests.zig`)
- `consuming the forwarded scrutinee in the pinned fixture reports a released read` (`verify_tests.zig`)
- `straightness agrees for four registers and up to three nonduplicating moves` (`verify_tests.zig`)
- `validation refuses misencoded blob_span and blob_slice re-typings` (`verify_tests.zig`)
- `countdown from 300 completes with zero and the base transition count` (`engine_tests.zig`)
- `4096 differential seeds cover the permitted opcodes, terminators and schema tags`
  (`fuzz_tests.zig`). The reference runs `blob_slice` for all 25 source and target
  pairs. Slices faulted for all 25 pairs and completed for 16 in these seeds.
  The test counts both outcomes per pair. The differential generator enables
  `blob_span` and `blob_slice` re-typings with `generate.Settings.blob_kernel`.
  The original session seeds keep their programs. A separate test enables the
  blob kernel for seeds 0 through 4095 and 11 more seeds that reach rare pairs.
  All 25 pairs fault in those sessions, and 24 complete. The missing completion
  is bounded bytes to `[2]u8`.
- `1024 differential seeds agree with instruction classes forced generic` (`fuzz_tests.zig`)
- `4096 differential seeds agree with straight edge transfers disabled` (`fuzz_tests.zig`)
- `sampled scalar results and errors agree with the Horos oracle` (`engine_tests.zig`)
- `sequence payload selection agrees with base across eligibility and fuel boundaries` (`engine_tests.zig`)

Sequence payload pairs (`kci.Site`, `Engine.sequencePayload`): a `sequence_get`
whose option is read only by the next `variant_payload` in its block selecting tag
1, and is dead after it, executes both records without building the option. Both
records stay in the KCI for metering, validation and the payload's failure and
refund. The pair has no option-cell allocation; a refusal inside the pair leaves
the state before the get and is reported at the get.

Refusal cuts (`fuzz.zig`, `refusal_check.zig`, `refusal_sweep.zig`):

- At a fuel, depth or allocation refusal the three differential tests above advance
  the base to the candidate's transition count and require the same function, block
  and instruction, the block-entry fuel charge, and a heap whose live cells are exactly
  those reachable from live registers and spills with matching reference counts; a
  refused instruction changes no cell or reference count.
- Each test replays every segment at every result-cell allocation ordinal of the
  original run, crossed with fuel 1, each block-entry offset of the base prefix, the
  completed prefix and the original budget. Decoding and scratch, frame and register
  requests are outside the ordinal sweep.
- `refused sequence pops preserve every input cell through every result allocation`
  (`repr_tests.zig`) and `generic and classified sequence pops agree with base at every
  result cell and block budget` and `sequence reads and aggregate ownership agree with
  base and exhaust at each result cell` (`engine_tests.zig`) apply the same law to
  sequence reads and pops under classified and forced-generic dispatch.
- The update tests in `engine_tests.zig` cross allocation ordinals and fuel
  budgets with unique, aliased and borrowed sequence inputs. The integer
  conversion matrix in `typing_sweep_tests.zig` checks all 64 pairs at their
  source and target limits. The replay test in `ahead_bench.zig` requires
  all six update and conversion handlers to execute on each packaged and
  rewritten agent-turn and short-turn drive.

### Values and bridge state

- `generated values round-trip and match base accessors across the admitted schema tags` (`repr_tests.zig`)
- `malformed value fixtures return their expected errors and leave zero live cells` (`repr_tests.zig`)
- `overflowing the sum of two blob lengths propagates OutOfMemory through decide` (`repr_tests.zig`)
- `generated requests round-trip outer checkpoints and reject the sampled corruptions` (`bridge_tests.zig`)
- `generated requests with nonzero custody round-trip the outer checkpoint` (`bridge_tests.zig`)
- `W6 paired bridges agree on outer bytes and transitions and round-trip the outer bytes` (`w6_tests.zig`)

### Session

- `1024 session seeds exercise refusal, capacity, rollback and reoptimization` (`fuzz_tests.zig`), with the pinned seeds listed there.
  A completed run outside a transaction must leave the compiled heap empty
  (`fuzz.Law.balance`); the differential checks the same after every completion
- `seven argument defects each have a matching start refusal in 64 seeds` (`fuzz_tests.zig`)
- `start allocation refusals leave fallback checkpoints equal to the base start` (`session_tests.zig`)
- `768 paired session drives agree and exercise all three deopt causes and reoptimization` (`session_tests.zig`)
- `nested begin preserves checkpoint and live bytes in three tested phases` (`session_tests.zig`)
- `W6 begin increments sampled spill counts and commit and rollback restore them` (`w6_tests.zig`)
- `nested W6 begin and inspection of a poisoned compiled outer return InvalidState` (`w6_tests.zig`)
- Guest cuts: `W6 cuts reject another guest and reject a changed parked program field`,
  `a poisoned W6 base checkpoint reports GuestCutUnavailable after a failed submit`,
  `clearing the parked W6 base pending request makes guestCut return InvalidState`,
  `changing the verified W6 guest returns InvalidState and leaves the cut count unchanged`,
  `W6 cuts match base bytes through the allocation sweep and count native successes` (`w6_tests.zig`)

### Physical capacity (O2')

`Drive.fail` and `Stage.mismatch` report the seed and `fuzz.Law` clause.
Errors propagated by `fuzz.sessions` through `try` can reach the caller directly.

- `synthetic trips classify matching capacity errors in the four sampled error sets` (`engine_tests.zig`)
- `an inner allocation trip leaves the outer error unwitnessed until the outer trips` (`engine_tests.zig`)
- `extent, blob, cell and allocator refusals are witnessed as allocation` (`repr_tests.zig`)
- `decision entry points propagate the injected ordinary errors` (`session_tests.zig`)
- `compiled-path token scans pass and find the expected capacity owners and sites`,
  with `capacity token fixtures outside their permitted owners are rejected`,
  `the listed allocator spellings are rejected in session functions` and
  `the listed indirect allocation and computed field spellings pass the scan` (`source_tests.zig`)
- `countdown reports depth at eight frames and fuel at half the base count` (`engine_tests.zig`)
- `building a three-element sequence with three heap words reports allocation` (`engine_tests.zig`)
- `six reply sweeps reach deoptimization, refusal and rollback with matching retries` (`session_tests.zig`)
- `sampled post-deopt allocation failures leave observe, checkpoint, begin and run invalid` (`session_tests.zig`)
- `a trailing reply byte returns NonCanonical and poisons without a deopt` (`session_tests.zig`)
- `W6 close leaves zero resident bytes and drive makes zero code allocator requests` (`w6_tests.zig`)
- `W6 retries cover the recorded clean allocation sites and reproduce the publication sequence` (`w6_tests.zig`)
- Re-optimization: `swept reoptimization needs meet the depth, dead and held bounds`,
  `six depth-16 allocation sweeps preserve checkpoint bytes after a refused begin or rollback`,
  `a 64-deep chain one frame or register short blocks without another allocation request`,
  `a 64-deep product chain with two heap words stays on fallback at the same live bytes` (`session_tests.zig`)

### Lockstep

- `three-way economy drives complete with the scheduled checkpoint restores` (`lockstep_tests.zig`)
- `three-way drives complete for 256 seeds and encounter requests and rejections` (`lockstep_tests.zig`)
- `multi-shot and W6 resident publication bytes agree across the three realizations` (`lockstep_tests.zig`)
- `base and direct scalar outcomes agree on the sampled operand boundaries` (`lockstep_tests.zig`)

### Ahead-of-time form

An operator compiles approved roots into the product with
`-Dahead=<absolute directory>` of `<sha256>.kar` files. Configuration refuses any
other name. Before it emits tables, the generator proves each entry
(`ahead_lineage.zig`): its SHA-256 equals its name, its approved root is this build's
packaged core, or the build fails with `OldCore`, and a derived entry's carried
lineage validates on its own under the policy a Host checks it with. The lineage holds
its root's bytes and every step, so no ancestor is exported, listed or compiled. A
promotion keeps its manifest beside the directory it names, so the directory holds
only entries. The build cannot run what it compiles for another target, so the
entry's own program is proven by a check instead: `check-ahead-proof` compiles the
same entries and runs each one's embedded program, or W6's for the packaged core,
on T and on the ahead-of-time form side by side (`ahead_proof.zig`). It starts the
program with the least value of each input schema and answers every request with
the least value of its result schema, up to 64 replies, and requires equal block
traces, transitions and events at every park and the ahead-of-time form bound at
each one.
Nothing loads code at run time: the registry is a compile-time list of ZON tables,
keyed by artifact identity and plan digest. The plan digest omits native
bindings, which the code digest adds: compiled-in code reaches natives through the
shared arrival as T does. `Code.create` binds after lowering and
validation, and binds both roles only if every compiled-in table of both roles, the
layouts and the exit rows equal the local plan; otherwise both roles run on T. The
comparison walks the validated facts once, with the same walk the generator builds
the tables with, visits every block and every operation in order, unreachable ones
included, and allocates nothing, so a mismatch prepares exactly as a build without
compiled-in roots. The compiled session installs both roles' forms from
one value, `Code.runners`, which the reported pair also reads. Selection is direct
on the packaged pin, then the ahead-of-time form, then T, then base. The form keeps
a function's registers in native locals and stores the validated live row to the
window at a call, perform, yield, fuel stop, fault and `fail`; it records the block
a fuel stop could not enter, and both forms record the operation a failure stopped
at, so the stored rows can be compared with T's window. Every reachable block of a
function is an entry of its switch: a call continuation, a yield destination or a
function entry loads its live row directly, and any other block loads it from the
plan's rows, so the form resumes from the block a fuel stop recorded. Its compiler identity
frames T's identity (sources, including the skeleton and generator), the tier `A`,
the Zig version and the optimize mode. A fence on T's pair also fences the
ahead-of-time pair and retires running residents from it; a fence on the
ahead-of-time pair leaves T eligible. Every compiled-session constructor takes that
decision as an argument, and a driver carries the decision of the preparation it was
built from into the sessions it builds for capsule restore and rehydration. Certification records name the pair that ran,
so a certifier can find the subjects that ran ahead-of-time code on a fenced
artifact; marking them suspect, the hold rule and probation counts belong to the
certifier, keyed by pair.

- `W6 agrees with T at every park in both roles' traces, events and stored exit rows`,
  `W6 quanta 1, 2, 3, 7, 63, 64 and 65 agree with T at every park`,
  `W6 fuel stops in both roles leave T's rows at a resumable block under small grants`
  (`ahead_tests.zig`)
- `one mutated element of any compiled-in table refuses to bind`,
  `a changed lowered element, artifact or plan digest declines both roles to T`,
  `a projector-only table mismatch runs both roles and reports the pair on T`,
  `a plan compares the faults and stops of unreachable blocks` (`ahead_tests.zig`)
- `binding allocates nothing: preparation requests equal a build without compiled-in roots`,
  `W6 on ahead-of-time code makes no code allocator request and T's resident requests` (`ahead_tests.zig`)
- `finite W6 publication and projection grants meter exactly under ahead-of-time code` (`ahead_tests.zig`)
- `the compiled fuzz corpus agrees with base under ahead-of-time code and covers each exit`,
  `every exit leaves T's validated live rows in the window under ahead-of-time code`,
  `the shipped plain form agrees with base on the compiled fuzz corpus`,
  `an ahead-of-time fuel stop at any block resumes to T's outcome and transitions`
  (`ahead_corpus_tests.zig`)
- `the shipped plain form runs an approved root in lockstep with T at every publication`
  (`ahead_plain_tests.zig`)
- `an unapproved root with compiled-in code is refused exactly as without it` (`ahead_admission_tests.zig`)
- `the ahead-of-time compiler identity frames the tier identity, Zig version and mode` (`ahead_tests.zig`)
- `no compiled-path source loads code or maps memory executable` (`ahead_tests.zig`)
- `the ahead-of-time pair differs from T's and each certifies W6 agreement on its own pair`,
  `an injected ahead-of-time discrepancy mints exactly one fence and later residents run T`,
  `a T fence fences the ahead-of-time pair and later residents run base`,
  `a T fence retires ahead-of-time code from running residents whose records name its pair`,
  `an ahead-of-time fence leaves the T pair eligible for new preparations`,
  `with only the ahead-of-time pair fenced, capsule restore and rehydration run T's pair`
  (`ahead_certification_tests.zig`)
- `every compiled-in entry is one listed file and no unlisted ancestor is compiled in`,
  `entries on this build's core pass the build-time proof with only their carried lineage`,
  `a mutated entry renamed to its new hash fails the build-time proof`,
  `an entry on an old core is refused by name`,
  `every compiled-in entry runs its own program in agreement with T at every park`,
  `a planted table mismatch fails the own-program proof` (`ahead_proof_tests.zig`)

## Checks

- `zig build check-compiled` runs `src/compiled/tests.zig` and `check-typings`.
- `zig build check-typings` enumerates one-instruction typings over a fixed schema
  catalog, keeps those Horos admission accepts, and runs each on base, tier T,
  direct, core over base and core over tier T (`typing_sweep_tests.zig`). A
  second test runs every admitted `blob_span` and `blob_slice` typing (25
  source/target kinds, 17 of them new in Horos 9.0.0) on crafted inputs: blob
  lengths 0, 1, 7, 8, 9, 64 and 16,384, class lengths 0, 1, 16, 31, 32 and 33,
  surrogate, overlong, out-of-range, truncated and lone-continuation UTF-8, and
  windows that are too long and invalid at once. Each result is also compared
  with the outcome `typing_cases.zig` computes in Horos's order (window, bound,
  array length, then UTF-8 by `std.unicode.utf8ValidateSlice`). A third test
  builds Horos's `byte-array-kinds` and `byte-text-kinds` fixtures from the
  pinned source (`test/v2/blob_fixtures.zig`) and runs the source oracle's cases
  on every lane. Each crafted case and fixture case runs one step at a time on
  base and the guest lanes, and at every tier T budget from zero through one
  past its uncut work. Tier T charges fuel on block entry.
- The sweep and differential fuzzer require an empty tier T heap after dropping
  a completed result or a fuel-cut state. For a faulting one-instruction typing,
  the sweep drops the failure value and the inputs before checking the heap.
  A faulting differential run has no empty-heap check: an operation can release
  an owned operand before it faults (`sequence_set` on an owned empty sequence),
  so the faulting frame's live set overstates what it holds. Failing fixtures
  and depth or allocation refusals have no empty-heap check either. Requests and yields can
  still own live values.
- `zig build check-compiled-lockstep` runs `src/compiled/lockstep_tests.zig`.
- `zig build check-natives` runs `src/compiled/natives_tests.zig`, which
  requires a fresh qualification of every native kind on its test image to
  reproduce `src/compiled/natives_manifest.zig` byte for byte. `check-compiled`
  depends on it.
- `zig build natives-manifest` rewrites `src/compiled/natives_manifest.zig` from
  that qualification.
- `zig build compiled-fuzz` installs `compiled-fuzz FIRST COUNT`, which runs
  `fuzz.differential` and `fuzz.sessions` over the seed range. Seeds divisible by
  16 also run the scratch and forced-generic differentials and one session with
  the blob kernel enabled. The JSON reports the extra program and session counts
  separately. Both `slices` and `retyping_slices` contain a count array for each
  outcome, completed or faulted, from the reference runs. Each array lists
  targets within sources, both in the order bytes, text, bounded bytes, bounded
  text, and `[2]u8`. `-Dcompiled-fuzz-strict` (default true) keeps `decide`'s
  witness checks. No CI lane runs the CLI.
- `zig build compiled-bench` installs the W6 replay and benchmark. No check
  enforces a speed limit.
- `zig build check-ahead-root` compiles the packaged root's tables in trapped form,
  which fills every dead window slot at each exit, records the rolling (block,
  transitions) trace on both tiers, and runs `src/compiled/ahead_tests.zig` and
  `src/compiled/ahead_certification_tests.zig`. `zig build check-ahead-corpus`
  compiles the fuzz corpus's tables in both forms with no root compiled in, and
  runs `src/compiled/ahead_corpus_tests.zig`. `zig build check-ahead-approval`
  compiles the Kosmos 9.3.0 core in the shipped plain form, and runs
  `src/compiled/ahead_admission_tests.zig` and `src/compiled/ahead_plain_tests.zig`.
  `zig build check-ahead-proof` compiles the `-Dahead` entries, or without the
  option the derived child in the rewrite fixtures, in trapped form and runs
  `src/compiled/ahead_proof_tests.zig`.
  Each runs in its own lane, so no lane compiles two roots' tables, and
  `zig build check-ahead` runs all four.
- `zig build ahead-bench` installs the selected root's ahead-of-time replay and
  benchmark (`screen-replay`, `screen-sample`; forms `base`, `t`, `t2`, `a`).
- The configuration check runs whenever `zig build` configures
  (`compilerOptions`).

## Open limits

- `verify.validate` takes its catalog and liveness facts from the lowering's
  output (`verify.Subject.of`), uses the lowering's `kci.fromOpcode`,
  `kci.terminates`, `kci.consumes`, `kci.classify`, `kci.Image.terminator`,
  `kci.returned`, `kci.EdgeDifferences.subtract`, `repr.Catalog.counted` and the
  base's `ops.isTail`. It derives the drop set and straightness for each edge. Edges
  in one function with the same nonempty drop set share a validated table range.
- `check-compiled` mutates every field of the first record it visits in each KCI
  group across the packaged images and generated programs, and samples the seeded
  mutation classes (`applied and rejected mutation counts match in each seeded class`).
- `check-compiled-exhaustive` runs `every record field and table extent in the W6
  guest KCI rejects a directed mutation`: one edit at a time to every scalar, range
  bound, table extent, source pointer and index of the W6 guest's KCI, and every
  exchange of unequal move, drop and ownership rows. Record kinds absent from W6
  are covered only by the seeded classes. The program, catalog and liveness facts
  are fixed inputs to both sweeps.
- Selection keeps the core on a lowering or validation refusal, including an
  entry, operation or call wider than `kci.operands_max`.
- The bridge relies on its caller for state admission. `Session` restores
  its own `Exact.toBytes` output through `data.state_image.decodeGraph` and
  `Exact.fromState`. Fallback promotion passes `base.Session.reachable` to
  `Exact.fromReachable`, which releases the projected node table once it has
  identified the bindings needed by the active frames.
- The deep-fixture bound accounts for node, discovery-order, hash-table,
  site and frame storage. Hash-table capacity rounds up by powers of two.
- Register and frame storage grows geometrically up to the configured limits.
  During growth the resident allocator accounts for both old and replacement storage.
- After a deoptimization the session holds no decoded guest program, so its
  guest cuts take the base's path.
- A fallback's history stays in its footprint until the compiled state is
  built, so the peak is the current footprint plus the need to leave the base.
- A state the compiled heap cannot hold is not refused before the
  re-optimization starts, so every `begin` projects and partly adopts it again.
- Sequence reads use specialized handlers for matching layouts. Sequence
  updates and integer conversions require immediate zero to specialize. An in-range
  `sequence_set` on an owned, unique sequence replaces its plain or counted
  element in place. A shared or borrowed source, or an invalid index, uses
  generic dispatch. Front `sequence_pop` specializes owned sequences and vectors with
  the admitted option-of-pair layout. It allocates the empty option or both
  result cells before touching the source. A unique source transfers its first
  element, and a shared source uses the same slice and copy as the generic path.
  Borrowed front pops, all `sequence_pop_last` operations and the remaining
  sequence updates use generic dispatch.
- `integer_convert` specializes `u8` to `u64`, `u32` to `u64` and `u64`
  to `u8` through Horos's integer decoder and checked encoder. A narrowing
  overflow takes the generic instruction fault path. Other conversion pairs,
  blob operations, moves, selects, `integer_bit_not` and `boolean_not` use
  generic dispatch. Tail calls gather arguments through scratch.
- A compiled session cannot snapshot or checkpoint a yielded state; the Driver
  treats outer yields as a runtime failure.
- An instruction fault leaves the values live in its frame and its callers on
  the executor's heap. One run can retain as many words as were live at the fault,
  up to its heap peak. All runs on that heap share `Limits.heap_words`, which
  defaults to 2²⁷ eight-byte words (1 GiB). It counts the headers and contents
  of live cells in the heap shared by the main engine and the projector.
  The separate guest-program heap, registers and unused allocator space cost extra.
- Dropping the executor releases these words. That happens at session end, on
  fallback, or when rollback restores an initial or serialized state. A rollback
  to a native request keeps the executor and marks it for compaction. The next
  `begin` normally stores the request and drops the old executor. For a tainted
  finished state, compaction drops it directly. A retry before the next
  `begin` can leave two failed runs on the same heap. If compaction runs out
  of memory and pinning succeeds, further retries can retain more failed runs
  within the same word limit. The test “failed tier T runs share the heap limit
  until compaction or executor release” checks both paths.
- The compiler roots contribute their relative `.zig` import closure. The
  runtime walk adds a file outside `src/compiled/` only if one of its own
  direct relative imports resolves under `src/compiled/`.
- `build.zig` reads a closure file before the build runner hashes it as a
  configuration input, so an edit landing between the two leaves a cached
  configuration that predates it until a declared file changes again.
