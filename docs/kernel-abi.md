# Kosmos kernel ABI 7 and byte embedding

`src/kernel.zig` compiles one import-free wasm32 module from the stable
evaluator. The wasm core realization uses the base executor. The kernel defines unshared memory with a declared maximum (256 MiB by default)
and no start function. Programs are BPI3 data; adding an application does not
recompile the kernel. Production construction imports Horos's pure data module
only. Fixture compilation is an explicit, separate test build.

LLD links the kernel with `--compress-relocations` to remove padding from
relocated instruction operands. Installation, npm packaging and family digest
generation all use that same linked module.

## Exports and buffers

The only non-function export is memory. All pointers/statuses below use wasm i32
(pointers interpreted unsigned); identities, handles, lengths and quanta use i64
(interpreted unsigned). Every function returning status uses 0 success, 1 physical
capacity, 2 rejection. Capacity status publishes PKO3 `needs_capacity`; rejection
publishes an error name and zero output length. For a rejection from the Host
or evaluator, `world_error_ptr` and `world_error_len` expose the stable error.
`world_refusal_ptr` and `world_refusal_len` expose the non-contractual reason
when supplied.

| Export | Parameters | Result |
| --- | --- | --- |
| world_abi_version | none | i32 = 6 |
| world_initialize | instance:i64 | status |
| world_set_limits | instance, input_limit, working_limit, output_limit:i64 | status |
| world_prepare_input | instance, length:i64 | status |
| world_input_ptr | none | i32 |
| world_input_capacity | none | i64 |
| world_output_ptr | none | i32 |
| world_output_len | none | i64 |
| world_error_ptr | none | i32 |
| world_error_len | none | i64 |
| world_refusal_ptr | none | i32 |
| world_refusal_len | none | i64 |
| world_handle | none | i64 |
| world_fingerprint | none | i64 |
| world_working_live | none | i64 |
| world_working_peak | none | i64 |
| world_invoke | instance, length:i64 | status |
| world_prepare_allowance | instance, amount:i64 | status |
| world_remainder | none | i64 |
| world_work | none | i64 |
| world_prepare | instance, length:i64 | status |
| world_release_prepared | instance, prepared:i64 | status |
| world_start | instance, prepared, length:i64 | status |
| world_restore | instance, prepared, length:i64 | status |
| world_drive | instance:i64, resident:i64, control:i32, quantum_present:i32, quantum:i64, checkpoint:i32, length:i64 | status |
| world_checkpoint | instance, resident:i64 | status |
| world_take_checkpoint | instance, resident:i64 | status |
| world_close | instance, resident:i64 | status |
| world_discard | instance, resident:i64 | status |
| world_prepare_runtime | instance, length:i64 | status |
| world_runtime_info | instance:i64, kind:i32, handle:i64 | status |
| world_attach_owner | instance, issuer:i64 | status |
| world_arm | instance, resident, issuer, sequence:i64 | status |
| world_evidence | instance, resident, issuer, sequence:i64 | status |
| world_adopt | instance, resident, length:i64 | status |
| world_replay | instance, prepared, budget, measure, length:i64 | status |
| world_fence | instance, length:i64 | status |

The rows from `world_prepare` on are the operations listed in `src/kernel/abi.zig`,
exported under their snake-case names. `wire.Operations` in `src/kernel/wire.zig`
binds each name to a function whose first parameter is `*Host`.
`releasePrepared` and `close` call the corresponding Host operations, and
`discard` calls `Host.discardResident`. `drive` calls `Host.publish` with an
encoded outcome and an optional inline checkpoint. `prepare` prepares in the
kernel's selected realization in one preparation slot.
`src/kernel/wire.zig` derives each one's parameters from the native signature: a handle is i64, a
Boolean is i32 0 or 1, `?u64` is an i32 presence flag and an i64 that must be 0
when absent, a struct is its fields in order, a tagged union is an i32 leaf
number (for `Control`: 0 `none`, 1 `reply`, 2 `resume_yield`, 3 `cancel_text`,
4 `cancel_bytes`, the names `Kernel.drive` accepts), and one `[]const u8` parameter is the staged input with
its length as the last i64. The kernel supplies the allocator (working for an
operation that creates an object, output otherwise) and the realization.
`zig build generate-kernel-abi` writes the same table to
`src/embedding/abi.mjs`, with each operation's parameter roles and the numbered
control leaves derived from those signatures, from which the JS `Kernel` packs
every call and control tag; and `build.zig` takes its export list from `abi.zig`;
`check-kernel` fails when `abi.mjs` differs from the generated table.

Initialize once with a nonzero host-selected instance namespace. Every subsequent
command checks it. One instance holds up to 16 preparations and 64 residents in
the Host's registry and no runtime artifacts or experiments. A handle is a 16-bit slot and a
48-bit serial; serials are never reused within an instance. Initialization raises
the instance's serial counter to a floor scattered from its identity over 2^47
values. Instances with distinct identities therefore issue disjoint serials unless
their issued ranges meet, which after n issues per instance happens with
probability below 2n/2^47 when the two identities are drawn independently and
uniformly, as the JS `Kernel` draws them; for identities the host chooses,
whether two ranges meet is a fixed fact of those identities. Instances given the
same identity issue the same
serials and accept each other's handles. The JS `Kernel` draws a random identity
when the host supplies none. Every call resolves its handle in every build: a
stale, released, forged, cross-type or foreign handle rejects with
`InvalidHandle` and changes no object, although the call has consumed its staged
input. `world_handle` returns the handle that the last status-returning export
issued, read as an unsigned 64-bit value, and 0 when that export created no
object. Every status-returning export (`world_initialize`, `world_set_limits`,
`world_prepare_input`, `world_invoke` and the Host operations) resets it on entry
and on every rejection, including one refused before it entered. Accessors
preserve it. A full table rejects with `RegistryFull`. A resident retains its
preparation after `world_release_prepared`. Handles do not enter Program, State
or application values and are not global uniqueness or distributed ownership
claims.

`world_fingerprint` returns an unsigned 64-bit fingerprint of the PST3 published
by the last `world_checkpoint` or `world_take_checkpoint`, included in a
`world_drive` outcome, or consumed by `world_restore`. Every status-returning
call clears the previous checkpoint on entry. The result is zero after any
other command, a drive without a checkpoint, a rejection or a capacity result.
The accessor hashes the kernel's input or output slice on demand with XXH64,
seed zero, and maps a zero hash to one. Read it before changing the buffer or
issuing another command. Accessors preserve it.

Call prepare_input, then reacquire memory.buffer and input_ptr before copying bytes.
The consuming call must use exactly the prepared length. There are no arbitrary
caller-supplied memory pointers. Memory growth can invalidate old host views;
reacquire output pointer/length afterward and detach output before the next command.
Set_limits invalidates staged input. Each command may invalidate prior output.
An operation decodes its staged input and controls before it resolves its
handle, so a rejected call has consumed its staged input.

Invoke consumes PKI3 and publishes PKO3. Prepare consumes BPI3 and issues a
preparation handle. Start consumes typed initial-argument bytes; restore consumes
PST3. Both issue a resident handle. Drive payloads follow the leaf numbers
above; the empty leaves take an empty payload. Quantum-present/checkpoint are
exactly 0 or 1; absent quantum requires a zero quantum argument. Resident drive
publishes PKO3 with optional checkpoints.

The kernel runs the packaged interpreter. For both `world_restore` and a PKI3
restore through `world_invoke`, the caller must authenticate that the raw PST3
came from this kernel's build family, identified by its semantic source and
Horos package. The kernel supplies that family as the producing root.
A raw PST3 omits the producer, so the caller must refuse unknown or mismatched
origins before staging it. Preserve the family alongside checkpoint bytes when
transferring them between instances or to native execution.

Quanta count evaluator work units. On 64-bit native storage, a final reusable,
capture-free callable construction and its immediate handler installation may
execute together when
both units fit the remaining quantum and the callable has no other use or
retained edge alias. Explicit single-step keeps the intermediate boundary. Both
units count toward collection cadence; argument/state evaluation, external
operations and cleanup keep their source order. Published boundaries remain
checkpointable and portable. WASM retains ordinary execution with the same work
accounting and logical boundaries.
Checkpoint publishes PST3. Take_checkpoint publishes it and retires the resident,
only after successful output allocation. Close releases only a terminal resident
and rejects an unfinished one with `InvalidState`. Discard releases a live
resident in any state, even after lockstep divergence. It allocates no output and executes no guest cleanup. To recover,
the host restores a checkpoint it holds. Wrong instance, malformed controls and
reentry reject without advancing State.

ABI 4 replaced the singleton handles with `world_handle` and the checkpoint
transfer flag with `world_take_checkpoint`. ABI 5 replaces `world_abandon`
with `world_discard` and adds the two refusal accessors. Profile 6 is the
released 9.4.0 profile. Profile 7, released with 10.0.0, adds `measure` to
`world_replay`. Both are numbered above every development profile and have no
revision export. A loader accepts exactly the profile 7 export set and version.

## Profile 6 work, runtimes and the publication owner

`world_prepare_allowance` stages a finite base-transition allowance for the next
operation. The operation consumes it whether or not it succeeds. Without a staged
allowance the call is unmetered. After every operation `world_work` reads the
semantic work it charged and `world_remainder` reads the allowance it left,
including after a refusal or physical capacity; a refusal before execution
returns the whole allowance. Start, restore, drive, checkpoint and
take_checkpoint charge base-equivalent work. Replay reports its own verification
work. Allowance exhaustion rejects with `Limit`.

`world_prepare_runtime` stages one record: a little-endian u64 length and the
BPI3 guest, a u64 length and the runtime artifact, its expected 32-byte SHA-256,
and a u64 count of approved artifact digests followed by those digests. Unknown
lengths, short fields and trailing bytes reject with `InvalidInput` before
admission. The kernel checks the digest and admits the artifact only when it is
the packaged pin or one of the approved digests; the owner validates an artifact
before approving it, and the kernel runs no source validator. The kernel then
lowers and validates T locally and installs only the Prepared; no runtime slot
is used.
`world_runtime_info` copies a 132-byte record for a prepared (kind 0) or
resident (kind 1) handle: version 1, kind, executor (0 base, 1 compiled,
2 direct, 3 pending), flags (bit 0 a compiled pair is present, bit 1 the pair is
fenced, bit 2 an owner is attached), then the artifact digest and the pair's
artifact, compiler and code digests. A prepared handle reports the executor its
next start selects, so it reports base without an owner or after a fence of its
pair; a resident reports its actual one. It runs no code.

Rewritten execution requires an attached publication owner. Without one, every
preparation runs on base. `world_attach_owner` installs the owner's nonzero
issuer once. `world_arm` binds an attempt key to the resident's next executing
turn, which captures its live start, binding caches and ordered steps.
`world_evidence` copies and releases the settled attempt record for its key,
or the open turn when it has not settled, and returns empty output when nothing
is retained. `world_adopt` resumes an open turn record on a receiving resident.
`world_replay` replays a record on base from its captured start within `budget`
base transitions and returns a 130-byte verdict: kind (0 agreement, 1 mismatch,
2 incomplete, 3 budget exhausted), issuer, sequence, the mismatch field or
incomplete reason (0 open, 1 start, 2 capture, 3 restore, 4 origin), the step,
the T segments it covered and the pair, zero when the record names none. An
exhausted budget restarts from the record. `measure` 1 appends the measurement
after the verdict: the 32-byte capture digest, issuer, sequence, the end (tag 0
none, 1 checkpoint, 2 terminal; schema; digest), `next` and a u32 record count,
then one 136-byte record per measured step followed by its refusal name. A record
holds the step, grant, work, guest work, result tag, outcome or pump kind, flags
(grant, checkpoint and trace present), the name length and three digests. Other
values above 1 are refused. `world_fence` imports an
owner-authenticated 96-byte pair. A fenced pair stops rewritten selection for
later preparations and moves each live resident of that pair to base at its next
executing call. Committed output and reply handling are unaffected.

## Capacity and publication

Initial input/working/output budgets are 64 KiB / 128 MiB / 64 KiB. The initial
working backing is 1 MiB. A coalescing allocator reuses freed storage and grows
within the module's declared maximum. Live-byte budgets are separate from reserved
linear memory, allocator metadata, the fixed registry tables and the emergency
capacity envelope. Working includes the builtin runtime admitted
by the first successful preparation, guest preparations, execution storage and
temporary analysis and transaction work. After all handles retire, the builtin
remains charged to the working budget for the life of the instance. Failed
first preparation restores the empty working baseline. Input and final output
buffers have distinct budgets. The working counters measure requested live and
peak bytes.

Limits may be raised explicitly. Working may not shrink below its current live
allocation. Capacity reports distinguish the failed budget from memory.grow
failure, with exact final-output demand or observed lower bounds as appropriate.
An invocation exceeding the decoder’s byte limit rejects with `Limit`.

Fresh and resident output allocation use separate working/output allocators.
Resident encoding allocates the final output inside its transaction; capacity
failure retains the same checkpoint, handle and pending response binding. A host
can raise capacity and resend the already obtained ERS3 without repeating the
external operation. Checkpoint transfer likewise retains custody on failure.

## Environment-neutral JavaScript

`src/embedding/kernel.mjs`, `codec.mjs` and their helpers use supplied bytes,
WebAssembly, TextEncoder/TextDecoder and Web Crypto, with no Node or filesystem
imports. `Kernel.create` requires an exact expected SHA-256, owns the bytes before
the asynchronous hash, statically verifies the export signatures/memory profile,
then instantiates. It has no authentication bypass option.
The expected digest must come from the embedding's trusted artifact metadata;
computing it from an untrusted incoming kernel would not establish authenticity.

A `Kernel` holder can approve arbitrary interpreter bytes and attach a publication
owner. Give untrusted callers only the request boundary of a `RuntimeHost`, and
only across a realm boundary: keep the host in a worker or process and route
message data to `host.handle(data)`. Code in the host's realm can reach the
kernel through shared intrinsics and is trusted. The embedder supplies the
package pin, approval store and capture callbacks.

```js
const host = await RuntimeHost.create({
  kernel: { bytes: kernelBytes, sha256: packagedFamily.kernel },
  limits: { input: 2 << 20, working: 128 << 20, output: 2 << 20 },
  approve: ({ runtimeSha256, guestSha256 }) => approvals.lookup(runtimeSha256, guestSha256),
  owner: issuer,
  capture: ({ runtimeSha256, guestSha256, drive }) => selectTurn(runtimeSha256, guestSha256, drive),
  sink: evidence => storeEvidence(evidence),
  holdRequests: true,
});
```

Use the extracted package's `src/node/packaged-family.json` for `packagedFamily`.
The optional owner is a nonzero u64 issuer fixed at creation. Omitting it selects
base. Omit both capture callbacks to drive without arming. The host hashes owned
copies of the KAR and guest, awaits the approval policy, and requires its answer to
equal the KAR's lowercase SHA-256. That answer becomes both `expectedSha256` and
the sole `approvedRoots` entry. A failed lookup or miss rejects with `WORLD_RUNTIME_UNAPPROVED`.
Preparations are admitted one at a time, so the host holds at most one copy of
an unapproved guest and KAR.
The kernel still checks admission and guest binding. A kernel admission error
includes its diagnostic and refusal in `error.details`.

`handle` returns a promise for the value shown below. Each request is a plain
data record with an `op` field. Unknown operations, extra fields, or missing
required fields reject with `WORLD_REQUEST_INVALID` before policy or kernel calls.
Handle IDs are transferable strings scoped to the issuing host.

| `op` | Required fields besides `op` | Optional fields | Result |
|---|---|---|---|
| `prepare` | guest, artifact | | prepared ID |
| `start` | prepared | initialArgs, allowance | session ID |
| `restore` | prepared, state | allowance | session ID |
| `drive` | session | control, value, quantum, checkpoint, allowance | encoded outcome |
| `checkpoint` | session | transfer, allowance | checkpoint bytes (transfer retires the session) |
| `close`, `discard` | session | | void |
| `release` | prepared | | void |
| `runtimeInfo` | handle | | executor, artifact, pair, fenced, owner |
| `metered` | session | | `{ remainder, work }` of the session's last start, restore, drive or checkpoint, or null |
| `replay` | prepared, record | budget | 130-byte base replay verdict |

Releasing a preparation preserves live sessions and their runtime and guest
identities. On restore the kernel decodes the checkpoint for the preparation,
then the host checks its retained records before returning the session.
Checkpoint provenance remains the embedder's responsibility. The embedder can
read working live bytes, peak bytes and reserved linear memory with
`host.usage()`, and can call `host.fence(pairBytes)` with an authenticated
96-byte pair. `runtimeInfo` returns the kernel's record unchanged: a preparation
whose next start cannot select T reports base, and a resident reports its
physical executor and moves to base at its next drive after a fence.

When capture selects a drive, the host arms the resident with its issuer and a
sequence whose high 32 bits number the session within the host and whose low 32
bits count the session's armed turns from one. A session arms at most 2^32 − 1
turns and a host numbers at most 2^32 sessions; a drive past either limit rejects
with `WORLD_CAPACITY`. The sink receives
`{ record, key, runtimeSha256, guestSha256, pair }`. The pair identifies the executing code at the start of the turn, accounting for
any imported fence. A base turn without an executing pair carries null.
`recordContract(record)` reads the leading contract string for routing.
The current replay contract is `kosmos.certification/4`. Authenticate the
record, guest, KAR and replayer verdict in the embedder.

With `holdRequests`, an armed drive that publishes an external request keeps its
output private until the sink accepts the record and the embedder calls
`host.settle(key, verdictBytes)` with that turn's agreement. Supply the 130 bytes
from replaying the record under the event's guest and runtime, natively or with
a `replay` request. Settle every armed turn, held or not. A verdict must name the
attempt's issuer and sequence, and any pair it names must be the turn's full
producing pair. Only the embedder has the settlement method. Unarmed requests
return directly, and other armed outputs return after sink acceptance. `settle`
returns one of five outcomes:

- `"held"`: an exhausted verdict, an incomplete verdict for origin (the replay ran
  an interpreter other than the record's), or any incomplete verdict on a turn
  that is not held, when the turn has neither agreed nor failed and the host still
  tracks its session (below). The attempt stays open, so a later verdict for it
  still counts.
- `"released"`: agreement on the held turn. It does not wait for verdicts on
  earlier turns.
- `"discarded"`: a mismatch on a turn whose session is live here, or any other
  incomplete verdict on the held turn, which can never agree.
- `"orphaned"`: a mismatch on a turn whose session is no longer live here because
  it was closed, discarded or transferred, including a held turn an incomplete
  verdict already failed.
- `"settled"`: nothing changed. This covers agreement on a turn that is not held,
  an incomplete or exhausted verdict on a turn that agreed or failed or whose
  session the host no longer tracks, and a repeat of a mismatch or incomplete
  verdict that already returned its outcome for the turn, so a retried delivery
  cannot publish twice.

A mismatch fences the pair it names, once per turn; one for a turn that ran on
base names none. A mismatch, or the incomplete verdict that fails a held turn, also
fails everything on this host that descends from the turn: its session if still
attached, each checkpoint it still keeps from that turn onward, whether returned
by a `checkpoint` request or in a drive outcome, each session restored here from
such a checkpoint, and their later checkpoints and restorations in turn. This
holds for every verdict order.
A mismatch for an agreed turn still fails those retained checkpoints and
descendants after the session has closed, been discarded or been transferred.
Failed sessions are discarded, and a held request or delivery pending on one
rejects with `WORLD_CERTIFICATION_MISMATCH` or `WORLD_CERTIFICATION_INCOMPLETE`.
Restoring a failed checkpoint here rejects with the same error. The requester
restores from a checkpoint taken before the turn.

The host records a failure before it fences or discards anything. If a fence or a
discard throws, `settle` throws, and the next settlement or request first
completes the recorded fences and discards, then proceeds. A failed session never
releases its request. Retrying the verdict that threw returns its outcome once,
and later repeats return `"settled"`.

The kernel computes a non-cryptographic fingerprint from the checkpoint bytes.
The host records each checkpoint it returns, including one in a drive outcome,
once the session has armed a turn or while it descends from a checkpoint the
host keeps. At restore, the new session inherits every kept record that matches
the bytes the kernel consumed. Equal bytes always match. A false match can add a
reason to refuse a restore or discard a session. Every genuine match still counts.

The host keeps a record taken after an armed turn while the session is attached
here, including while its discard is pending, or while any turn at or before
that checkpoint remains unsettled. It also keeps a record as long as any of the
parent records matched at restore is kept. A checkpoint taken before the
session's first armed turn depends entirely on those parents. Failed records
stay for the host's lifetime. A restore is refused if any matching record failed.

The embedder authenticates the record, guest, KAR and replayer verdict and
fences the pair in every other kernel instance or host with `fence(pair)`.
After `"discarded"` or `"orphaned"`, it treats as failed every checkpoint taken
after the turn that it restored or could restore on another host. After
`"orphaned"` for a turn that had agreed, it does the same here for such
checkpoints this host no longer keeps. The host refuses the ones it keeps.
The embedder discards sessions restored from a failed checkpoint and rules it
out for future restores.

A sink failure reaches the requester as `WORLD_CAPTURE_UNDELIVERED` without the
sink's error. The capture policy receives its own copy of the drive's payload.
While capture, sink delivery or settlement is pending, further session mutations
reject with `WORLD_CAPTURE_PENDING`. After an extraction or sink failure the embedder can call
`host.retryCapture(session, limits?)` to finish the same delivery and obtain
the original drive result. Updated limits allow retrying an output-capacity
failure. Keys are unique within a host. A sink can deduplicate by attempt key
within a host, or across hosts with distinct issuers.

The wrapper's prepared/session tokens belong to the actual Kernel object through
a private WeakMap; copied, released and cross-instance tokens reject.
`checkpoint(token, { transfer: true })` calls take_checkpoint and `discard(token)`
calls `world_discard`. `Kernel.metered()` reports `world_remainder` and
`world_work` of the last operation that reached the kernel, and null when the
last operation stopped before its kernel call. `Kernel.fingerprint()` reads
`world_fingerprint` as an unsigned BigInt and returns `0n` when the last
command supplied no checkpoint. `Kernel.refusal()` reads the diagnostic text.
Returned bytes are detached copies. Shared mutable input buffers and forged
Uint8Array brands reject. Invocation codecs retain the schema-directed value rules, including
zero-size cardinality, bounds and UTF-8. Environmental tool semantics and checkpoint
persistence remain the caller's responsibility.

## Build and verification

`zig build build-kernel` builds the generic ABI 7 kernel without constructing
Horos's authoring compiler. The kernel and its native fixture peer select core
when the packaged evaluator differs from the production direct pin. A matching
package uses the engine's direct default. `-Dkernel-realization` explicitly
selects `core`, `direct` or the diagnostic `lockstep` oracle.
The ordinary kernel prepares with `Host.prepare`. Only a lockstep kernel calls
`Diagnostics.prepare`. The direct and
lockstep realizations require the builtin core to be the artifact the direct
engine is pinned to and otherwise reject with `InvalidState`.
All realizations use the same exports, formats and statuses. Their physical
working-memory requirements can differ. `zig build build-runtime check-package`
builds the ordinary standalone JS package and exercises its extracted public API and CLI.
These commands do not publish a release or create a qualified-v1 bundle.

`build-profile.json` selects the kernel optimization mode, recorded as `mode` in the
installed `kernel-profile.json`. The kernel is built ReleaseSafe: bounds, overflow,
`unreachable` and assertion checks trap the failing call instead of being undefined
behavior, and the trapped instance stays busy, so later commands reject. Debug
information is stripped, so the kernel bytes do not depend on the build directory.
The kernel stores the packaged evaluator deflated and inflates it in working memory
when a preparation first admits it. With Zig 0.17.1 the stripped ReleaseSafe kernel is
about 1.8 MB with core and 2.0 MB with direct; `check-package` bounds the extracted kernel
at 2,097,152 bytes.

See [verification boundaries](verification.md) for the native, independent source
and optional JavaScript checks and browser setup. Current qualification runs the
same Worker/native transfer cases in Chromium and Firefox. Exact subjects and
executed results belong to the current PR.

The installation fixture checks initial working-capacity rejection and successful
unchanged-input retry with an explicitly larger budget. It does not claim that
all applications fit the initial budget. The CLI writes PKO3 to stdout and keeps
filesystem loading in its Node-only adapter.
