# Kosmos kernel ABI 5 and byte embedding

`src/kernel.zig` compiles one import-free wasm32 module from the stable
evaluator. The wasm core realization uses the base executor. The kernel defines unshared memory with a declared maximum (256 MiB by default)
and no start function. Programs are BPI3 data; adding an application does not
recompile the kernel. Production construction imports Horos's pure data module
only. Fixture compilation is an explicit, separate test build.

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
| world_abi_version | none | i32 = 5 |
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
| world_working_live | none | i64 |
| world_working_peak | none | i64 |
| world_invoke | instance, length:i64 | status |
| world_prepare | instance, length:i64 | status |
| world_release_prepared | instance, prepared:i64 | status |
| world_start | instance, prepared, length:i64 | status |
| world_restore | instance, prepared, length:i64 | status |
| world_drive | instance:i64, resident:i64, control:i32, quantum_present:i32, quantum:i64, checkpoint:i32, length:i64 | status |
| world_checkpoint | instance, resident:i64 | status |
| world_take_checkpoint | instance, resident:i64 | status |
| world_close | instance, resident:i64 | status |
| world_discard | instance, resident:i64 | status |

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

ABI 5 runs the packaged interpreter. For both `world_restore` and a PKI3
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
with `world_discard` and adds the two refusal accessors.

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

The wrapper's prepared/session tokens belong to the actual Kernel object through
a private WeakMap; copied, released and cross-instance tokens reject.
`checkpoint(token, { transfer: true })` calls take_checkpoint and `discard(token)`
calls `world_discard`. `Kernel.refusal()` reads the diagnostic text.
Returned bytes are detached copies. Shared mutable input buffers and forged
Uint8Array brands reject. Invocation codecs retain the schema-directed value rules, including
zero-size cardinality, bounds and UTF-8. Environmental tool semantics and checkpoint
persistence remain the caller's responsibility.

## Build and verification

`zig build build-kernel` builds the generic ABI 5 kernel without constructing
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
With Zig 0.17.1 the stripped ReleaseSafe kernel is about 1.4 MB; a ReleaseSmall build of
the same source is about 0.9 MB.

See [verification boundaries](verification.md) for the native, independent source
and optional JavaScript checks and browser setup. Current qualification runs the
same Worker/native transfer cases in Chromium and Firefox. Exact subjects and
executed results belong to the current PR.

The installation fixture checks initial working-capacity rejection and successful
unchanged-input retry with an explicitly larger budget. It does not claim that
all applications fit the initial budget. The CLI writes PKO3 to stdout and keeps
filesystem loading in its Node-only adapter.
