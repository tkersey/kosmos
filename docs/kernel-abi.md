# Kosmos kernel ABI 4 and byte embedding

`src/kernel.zig` compiles one import-free wasm32 module from the stable
evaluator. It defines unshared memory with a declared maximum (256 MiB by default)
and no start function. Programs are BPI3 data; adding an application does not
recompile the kernel. Production construction imports Horos's pure data module
only. Fixture compilation is an explicit, separate test build.

## Exports and buffers

The only non-function export is memory. All pointers/statuses below use wasm i32
(pointers interpreted unsigned); identities, handles, lengths and quanta use i64
(interpreted unsigned). Every function returning status uses 0 success, 1 physical
capacity, 2 rejection. Capacity status publishes PKO3 `needs_capacity`; rejection
publishes only a bounded diagnostic name and zero output length.

| Export | Parameters | Result |
| --- | --- | --- |
| world_abi_version | none | i32 = 4 |
| world_initialize | instance:i64 | status |
| world_set_limits | instance, input_limit, working_limit, output_limit:i64 | status |
| world_prepare_input | instance, length:i64 | status |
| world_input_ptr | none | i32 |
| world_input_capacity | none | i64 |
| world_output_ptr | none | i32 |
| world_output_len | none | i64 |
| world_error_ptr | none | i32 |
| world_error_len | none | i64 |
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
| world_abandon | instance, resident:i64 | status |

The rows from `world_prepare` on are the operations listed in `src/kernel/abi.zig`,
exported under their snake-case names. `wire.Operations` in `src/kernel/wire.zig`
binds each name to a function whose first parameter is the `*Host`: the Host's own
`releasePrepared`, `start`, `restore`, `checkpoint`, `takeCheckpoint` and `close`;
`drive`, which is `Host.publish` to an encoded outcome with the checkpoint inline or
omitted; and two operations of `kosmos.Diagnostics`, which is outside the stable
contract of the [host API](host-api.md): `prepare`, which prepares in the kernel's
realization in one preparation slot, and `abandon`. `world_abandon` and the
JavaScript `abandon` are therefore outside the stable contract too; they release only
a resident that the lockstep realization fenced, and only a lockstep kernel fences.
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
and on every rejection, including one refused before it entered; the accessor
exports (`world_abi_version`, `world_input_ptr`, `world_input_capacity`,
`world_output_ptr`, `world_output_len`, `world_error_ptr`, `world_error_len`,
`world_handle`, `world_working_live` and `world_working_peak`) leave it unchanged. A full table rejects with `RegistryFull`. A resident retains its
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
and rejects an unfinished one with `UnfinishedSession`. Once the lockstep
realization has reported `RealizationDiverged`, every command on that resident
but abandon rejects; abandon releases only such a fenced resident, without
publishing State, and rejects any other with `InvalidState`. The host resumes
from a checkpoint it already holds. Wrong instance, malformed controls and
reentry reject without advancing State.

ABI 4 differs from ABI 3 in these observable ways: `world_prepared_handle` and
`world_session_handle` became `world_handle`; `world_checkpoint` lost its
transfer flag to `world_take_checkpoint`; close no longer abandons a fenced
resident, which `world_abandon` does; the `PreparedAlreadyPresent` and
`SessionAlreadyPresent` rejections no longer occur because an instance holds many
objects; handles are slot-and-serial values seeded per instance instead of 1, 2,
3 and so on; and a rejected handle consumes the staged input.

## Capacity and publication

Initial input/working/output budgets are 64 KiB / 128 MiB / 64 KiB. The initial
working backing is 1 MiB. A coalescing allocator reuses freed storage and grows
within the module's declared maximum. Live-byte budgets are separate from reserved
linear memory and allocator metadata; fixed emergency capacity/diagnostic buffers
also remain outside those dynamic budgets. Working includes immutable preparation,
execution storage and temporary analysis/transaction work; input and final output
buffers have distinct budgets. The working counters report requested live/peak
bytes, not RSS or a claim about allocator slack.

Limits may be raised explicitly. Working may not shrink below its current live
allocation. Capacity reports distinguish the failed budget from memory.grow
failure, with exact final-output demand or observed lower bounds as appropriate.
Internal decoder limits remain separate physical limits and may report unknown
required working capacity. They are not authored value bounds.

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
`checkpoint(token, { transfer: true })` calls take_checkpoint and `abandon(token)`
calls abandon. Returned bytes are detached copies. Shared mutable input buffers and forged Uint8Array
brands reject. Invocation codecs retain the schema-directed value rules, including
zero-size cardinality, bounds and UTF-8. Environmental tool semantics and checkpoint
persistence remain the caller's responsibility.

## Build and verification

`zig build build-kernel` builds the generic ABI 4 kernel without constructing
Horos's authoring compiler. The kernel executes with the default direct
realization; `-Dkernel-realization=core` selects the semantic core and
`-Dkernel-realization=lockstep` the qualification oracle. The direct and
lockstep realizations require the builtin core to be the artifact the direct
engine is pinned to and otherwise reject with `RealizationUnqualified`.
Exports, formats, statuses and rejection diagnostics are the same for every
realization; physical working-memory demand, and so a `needs_capacity` report, depends on it. `zig build build-runtime check-package` builds the
ordinary standalone JS package and exercises its extracted public API and CLI.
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
