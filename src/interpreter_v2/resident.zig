// Copyright (c) 2026 World contributors. MIT license.
//! One mutable native resident owner. No mutation escapes a failed drive.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const heap = @import("store.zig");
const Statistics = @import("runtime_types.zig").Statistics;
const capsules = @import("../semantic/capsule.zig");
const runtime = @import("../semantic/session.zig");
const invocation = runtime.invocation;
pub const Drive = struct { quantum: ?u64 = null, checkpoint: bool = false };
pub const Error = runtime.Error || error{
    Busy,
    UnfinishedSession,
    PublicationUncertain,
    TracePublicationBlocked,
};
pub const Publish = struct {
    quantum: ?u64 = null,
    checkpoint: invocation.CheckpointMode = .none,
    /// Optional caller capacity witness. Failure rolls back the entire
    /// publication; it is an observer blockage, never a guest failure.
    trace_buffer: ?[]u8 = null,
};
pub const Destination = union(enum) {
    record: std.mem.Allocator,
    encoded: std.mem.Allocator,
    buffer: []u8,
};
pub const Published = union(enum) { record: invocation.Outcome, encoded: []u8, buffer: []const u8 };

const Identity = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),

    fn retain(self: *Identity) Error!void {
        var current = self.references.load(.monotonic);
        while (true) { // tiger: event-loop -- CAS retry under concurrent refcount updates
            std.debug.assert(current != 0);
            const next = std.math.add(usize, current, 1) catch return error.InvalidState;
            current = self.references.cmpxchgWeak(
                current,
                next,
                .monotonic,
                .monotonic,
            ) orelse return;
        }
    }
    fn release(self: *Identity) void {
        const previous = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(previous != 0);
        if (previous == 1) self.allocator.destroy(self);
    }
};

const CheckpointStorage = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    pending_digest: ?[32]u8,
    issuer: *Identity,
    generation: u64,
    outer_revision: ?u64 = null,
    transferable: bool = true,
};

/// Owning and non-copyable by contract. Only Resident can mint transfer
/// authorization. Bytes survive transfer and may outlive the issuing Resident.
pub const Checkpoint = opaque {
    fn owner(self: *const Checkpoint) *CheckpointStorage {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn bytes(self: *const Checkpoint) []const u8 {
        return self.owner().bytes;
    }
    pub fn pendingStateDigest(self: *const Checkpoint) ?[32]u8 {
        return self.owner().pending_digest;
    }
    pub fn deinit(self: *Checkpoint) void {
        const storage = self.owner();
        const allocator = storage.allocator;
        storage.issuer.release();
        allocator.free(storage.bytes);
        allocator.destroy(storage);
    }
};

const CapsuleStorage = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,
    kind: capsules.Kind,
    issuer: *Identity,
    generation: u64,
    outer_revision: u64,
    transferable: bool = true,
};
pub const CapsuleReceipt = opaque {
    fn owner(self: *const CapsuleReceipt) *CapsuleStorage {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    pub fn bytes(self: *const CapsuleReceipt) []const u8 {
        return self.owner().bytes;
    }
    pub fn kind(self: *const CapsuleReceipt) capsules.Kind {
        return self.owner().kind;
    }
    pub fn deinit(self: *CapsuleReceipt) void {
        const storage = self.owner();
        const allocator = storage.allocator;
        storage.issuer.release();
        allocator.free(storage.bytes);
        allocator.destroy(storage);
    }
};

pub const Publication = struct {
    outcome: Published,
    checkpoint: ?*Checkpoint = null,
    allocator: ?std.mem.Allocator,
    trace: ?@import("../semantic/instrumentation.zig").Output = null,
    guest_work: u64 = 0,

    pub fn takeCheckpoint(self: *Publication) ?*Checkpoint {
        const receipt = self.checkpoint;
        self.checkpoint = null;
        return receipt;
    }
    pub fn deinit(self: *Publication) void {
        if (self.checkpoint) |receipt| receipt.deinit();
        switch (self.outcome) {
            .record => |*record| record.deinit(),
            .encoded => |bytes| self.allocator.?.free(bytes),
            .buffer => {},
        }
        self.* = undefined;
    }
};

pub const RuntimeObservation = struct {
    allocator: std.mem.Allocator,
    observation: []u8,
    guest_work: u64,
    binding: capsules.Binding,

    pub fn deinit(self: *RuntimeObservation) void {
        self.allocator.free(self.observation);
        self.* = undefined;
    }
};

const State = struct {
    session: runtime.Session,
    expected: ?runtime.ExpectedReply = null,
    identity: *Identity,
    generation: u64 = 0,
    switching: ?*SwitchStorage = null,
};
const SwitchStorage = struct {
    allocator: std.mem.Allocator,
    candidate: runtime.Session,
    binding: capsules.Binding,
    source: []u8,
    target: []u8,
    generation: u64,
    fn deinit(self: *SwitchStorage) void {
        self.candidate.deinit();
        self.allocator.free(self.source);
        self.allocator.free(self.target);
        self.allocator.destroy(self);
    }
};

/// Read-only, non-contractual diagnostics. No mutable engine reference escapes.
pub const Diagnostics = struct {
    level: enum { guest, outer } = .guest,
    frames: usize,
    nodes: usize,
    transitions: usize,
    collection_cursors: usize,
    pending_blob_collection: bool,
    imported_backing: bool,
    slots: @import("activation_slots.zig").ActivationSlots.Statistics,
    custody: @import("custody.zig").Nodes.Statistics,
    transactions: @import("activation_frames.zig").Frames.Statistics,
};

/// Owning, non-copyable by contract. Caller keeps this handle at a stable address
/// while operations are in flight; the gate rejects concurrent/reentrant calls.
pub const Resident = struct {
    // Inline private representation preserves the existing allocation domain.
    // Only owner() interprets these bytes; native low-level mutation belongs to
    // the separate Session API, which always recomputes expected bindings.
    storage: [@sizeOf(State)]u8 align(@alignOf(State)) = undefined,
    live: bool = false,
    gate: std.atomic.Value(bool) = .init(false),

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        arguments: []const u8,
    ) Error!Resident {
        var result: Resident = .{};
        var session = try runtime.Session.start(allocator, prepared, arguments);
        errdefer session.deinit();
        const identity = try allocator.create(Identity);
        identity.* = .{ .allocator = allocator };
        result.owner().* = .{ .session = session, .identity = identity };
        result.live = true;
        return result;
    }
    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Resident {
        var result: Resident = .{};
        var session = try runtime.Session.restore(allocator, prepared, checkpoint_bytes);
        errdefer session.deinit();
        const identity = try allocator.create(Identity);
        identity.* = .{ .allocator = allocator };
        result.owner().* = .{ .session = session, .identity = identity };
        result.live = true;
        return result;
    }
    pub fn restoreCapsule(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        bytes: []const u8,
        verifier: capsules.Verifier,
    ) !Resident {
        return restoreCapsuleSelected(allocator, prepared, &prepared.runtime, bytes, verifier);
    }
    pub fn restoreCapsuleSelected(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        origin: *const @import("../semantic/artifact.zig").Admitted,
        bytes: []const u8,
        verifier: capsules.Verifier,
    ) !Resident {
        const identity = try allocator.create(Identity);
        errdefer allocator.destroy(identity);
        identity.* = .{ .allocator = allocator };
        const restored = try capsules.restoreSelected(
            allocator,
            &prepared.guest,
            origin,
            &prepared.runtime,
            bytes,
            verifier,
        );
        // No fallible work follows successful custody consumption.
        var result: Resident = .{};
        result.owner().* = .{
            .session = runtime.Session.fromDriver(restored),
            .identity = identity,
        };
        result.live = true;
        return result;
    }
    fn owner(self: *Resident) *State {
        return @ptrCast(&self.storage);
    }
    fn enter(self: *Resident) Error!*State {
        if (self.gate.cmpxchgStrong(
            false,
            true,
            .acquire,
            .monotonic,
        ) != null) return error.Busy;
        if (self.live) {
            if (self.owner().switching == null) return self.owner();
            self.gate.store(false, .release);
            return error.PublicationUncertain;
        }
        self.gate.store(false, .release);
        return error.InvalidState;
    }
    fn leave(self: *Resident) void {
        // No mutable engine borrow escapes this closed owner. Its next drive
        // need not protect pointers whose entire operation has already ended.
        if (self.live) {
            if (@hasField(runtime.Session, "driver")) {
                self.owner().session.driver.outer.frames.endMutableBorrows();
            } else self.owner().session.frames.endMutableBorrows();
        }
        std.debug.assert(self.gate.load(.monotonic));
        self.gate.store(false, .release);
    }

    /// Every publication route shares one commit fence, including allocation of
    /// encoded output. No encoder/capacity failure may follow that fence.
    pub fn publish(
        self: *Resident,
        destination: Destination,
        control: protocol.Control,
        options: Publish,
    ) Error!Publication {
        const state = try self.enter();
        defer self.leave();
        const session = &state.session;
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        var input = std.heap.ArenaAllocator.init(session.allocator);
        defer input.deinit();
        const owned = try heap.duplicate(protocol.Control, input.allocator(), control);
        // Restoration starts without private metadata. Establish it from the
        // admitted parked state once; a rejected reply may keep this exact fact.
        if (owned == .reply) try establishExpected(state);
        const expected = state.expected;
        errdefer state.expected = expected;
        var transaction = try session.begin();
        errdefer transaction.rollback(session);
        const transitions_before = session.transitions;
        if (owned == .reply) {
            if (session.statistics) |statistics| statistics.reused_expected_bindings +|= 1;
            try session.answerExpected(owned.reply, state.expected.?);
            state.expected = null;
            _ = try session.run(options.quantum);
        } else {
            if (owned != .none) state.expected = null;
            _ = try invocation.advance(session, owned, options.quantum);
        }
        const staging_allocator = switch (destination) {
            .record => |allocator| allocator,
            .encoded, .buffer => session.allocator,
        };
        var finished = try invocation.finishPublication(
            staging_allocator,
            session,
            options.checkpoint,
            &state.expected,
        );
        errdefer finished.outcome.deinit();
        errdefer if (finished.checkpoint) |bytes| session.allocator.free(bytes);
        const receipt = try makeReceipt(state, &finished, generation);
        errdefer if (receipt) |checkpoint_receipt| checkpoint_receipt.deinit();
        const trace = if (@hasDecl(runtime.Session, "trace")) session.trace() else null;
        if (trace) |observation| if (options.trace_buffer) |buffer| {
            _ = @import("../semantic/projection.zig").encodeInto(
                @TypeOf(observation),
                buffer,
                observation,
            ) catch return error.TracePublicationBlocked;
        };
        const published = try encodePublication(destination, session.allocator, finished.outcome);
        if (destination != .record) finished.outcome.deinit();
        // Commit fence: generation advances only after encoding and receipt creation succeed.
        assertCommitFence(state, generation, options.checkpoint, receipt);
        state.generation = generation;
        transaction.commit(session);
        compactCommitted(session);
        return .{
            .outcome = published,
            .checkpoint = receipt,
            .allocator = if (destination == .encoded) destination.encoded else null,
            .trace = trace,
            .guest_work = @intCast(session.transitions -% transitions_before),
        };
    }

    fn assertCommitFence(
        state: *const State,
        generation: u64,
        checkpoint_mode: invocation.CheckpointMode,
        receipt: ?*const Checkpoint,
    ) void {
        std.debug.assert(generation == state.generation + 1);
        std.debug.assert((checkpoint_mode == .receipt) == (receipt != null));
        if (receipt) |checkpoint_receipt| {
            const storage = checkpoint_receipt.owner();
            std.debug.assert(storage.transferable);
            std.debug.assert(storage.issuer == state.identity);
            std.debug.assert(storage.generation == generation);
        }
    }

    fn compactCommitted(session: *runtime.Session) void {
        const committed_store = if (@hasField(runtime.Session, "driver"))
            &session.driver.outer.store
        else
            &session.store;
        committed_store.compactImported() catch |err| switch (err) {
            error.OutOfMemory => {},
            else => std.debug.panic("invalid committed storage: {s}", .{@errorName(err)}),
        };
    }

    fn encodePublication(
        destination: Destination,
        scratch: std.mem.Allocator,
        outcome: invocation.Outcome,
    ) Error!Published {
        const published: Published = switch (destination) {
            .record => .{ .record = outcome },
            .encoded => |allocator| .{ .encoded = try protocol.encodeOwned(
                protocol.Outcome,
                allocator,
                outcome.record,
            ) },
            .buffer => |buffer| .{ .buffer = try protocol.encode(
                protocol.Outcome,
                scratch,
                outcome.record,
                buffer,
            ) },
        };
        std.debug.assert(switch (destination) {
            .record => published == .record,
            .encoded => published == .encoded,
            .buffer => published == .buffer,
        });
        if (destination == .buffer) {
            std.debug.assert(published.buffer.len <= destination.buffer.len);
            std.debug.assert(
                published.buffer.len == 0 or published.buffer.ptr == destination.buffer.ptr,
            );
        }
        return published;
    }

    fn makeReceipt(
        state: *State,
        finished: *invocation.Finished,
        generation: u64,
    ) Error!?*Checkpoint {
        std.debug.assert(generation == state.generation + 1);
        const session = &state.session;
        var receipt: ?*Checkpoint = null;
        if (finished.checkpoint) |bytes| {
            const storage = try session.allocator.create(CheckpointStorage);
            errdefer session.allocator.destroy(storage);
            try state.identity.retain();
            storage.* = .{
                .allocator = session.allocator,
                .bytes = bytes,
                .pending_digest = finished.pending_digest,
                .issuer = state.identity,
                .generation = generation,
                .outer_revision = if (@hasField(
                    runtime.Session,
                    "driver",
                )) session.driver.revision else null,
            };
            std.debug.assert(storage.transferable and storage.issuer == state.identity);
            receipt = @ptrCast(storage);
            finished.checkpoint = null;
        }
        std.debug.assert(finished.checkpoint == null);
        return receipt;
    }

    pub fn drive(
        self: *Resident,
        output: std.mem.Allocator,
        control: protocol.Control,
        options: Drive,
    ) Error!invocation.Outcome {
        return (try self.publish(.{ .record = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
        })).outcome.record;
    }
    pub fn driveEncoded(
        self: *Resident,
        output: std.mem.Allocator,
        control: protocol.Control,
        options: Drive,
    ) Error![]u8 {
        return (try self.publish(.{ .encoded = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
        })).outcome.encoded;
    }
    pub fn driveInto(
        self: *Resident,
        control: protocol.Control,
        options: Drive,
        output: []u8,
    ) Error![]const u8 {
        return (try self.publish(.{ .buffer = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
        })).outcome.buffer;
    }

    pub fn checkpoint(self: *Resident, output: std.mem.Allocator) Error![]u8 {
        const state = try self.enter();
        defer self.leave();
        return state.session.checkpoint(output);
    }
    fn binding(state: *State) capsules.Binding {
        const selected = state.session.driver.selected;
        return .{
            .artifact = .{
                .digest = selected.identity,
                .bytes = selected.encoded_length,
            },
            .guest_revision = state.session.driver.guest_revision,
            .outer_revision = state.session.driver.revision,
            .generation = state.generation,
        };
    }
    pub fn runtimeBinding(self: *Resident) Error!capsules.Binding {
        const state = try self.enter();
        defer self.leave();
        return binding(state);
    }
    pub fn runtimeBytes(self: *Resident, a: std.mem.Allocator) ![]u8 {
        const state = try self.enter();
        defer self.leave();
        return @import("../semantic/artifact.zig").encode(
            a,
            state.session.driver.selected.content.value,
        );
    }
    pub fn runtimeObservation(self: *Resident, a: std.mem.Allocator) !RuntimeObservation {
        const state = try self.enter();
        defer self.leave();
        const uncached = state.session.driver.operation == null and state.session.view == null and
            if (state.session.driver.last_cut) |cut|
                cut.status != .active and cut.status != .unwinding
            else
                false;
        var transaction: ?runtime.Session.Transaction = if (uncached)
            try state.session.begin()
        else
            null;
        errdefer if (transaction) |*active| active.rollback(&state.session);
        _ = try state.session.observe();
        const observation: @import("../semantic/observe.zig").Observation =
            if (state.session.view) |view| view.event.value.observation else .progressed;
        const bytes = try @import("../semantic/projection.zig").encode(
            @TypeOf(observation),
            a,
            observation,
        );
        if (transaction) |*active| active.commit(&state.session);
        return .{
            .allocator = a,
            .observation = bytes,
            .guest_work = state.session.driver.last_cut.?.guest_work,
            .binding = binding(state),
        };
    }
    pub fn realize(
        self: *Resident,
        expected: capsules.Binding,
        target: *const @import("../semantic/artifact.zig").Admitted,
        provenance: capsules.Provenance,
        publisher: capsules.SwitchOwner,
    ) !capsules.SwitchDecision {
        const state = try self.enter();
        defer self.leave();
        if (!std.meta.eql(expected, binding(state))) return error.StaleRuntimeBinding;
        const generation = try std.math.add(u64, state.generation, 1);
        const a = state.session.allocator;
        var candidate = runtime.Session.fromDriver(
            try capsules.rehydrate(a, &state.session.driver, target),
        );
        errdefer candidate.deinit();
        const source = try capsules.publish(a, &state.session.driver, .guest_cut, provenance);
        errdefer a.free(source);
        const next = try capsules.publish(a, &candidate.driver, .guest_cut, provenance);
        errdefer a.free(next);
        const pending = try a.create(SwitchStorage);
        pending.* = .{
            .allocator = a,
            .candidate = candidate,
            .binding = expected,
            .source = source,
            .target = next,
            .generation = generation,
        };
        state.switching = pending;
        // All construction and allocation precede durable publication.
        return settleSwitch(state, publisher);
    }
    pub fn resolveRealization(
        self: *Resident,
        publisher: capsules.SwitchOwner,
    ) Error!capsules.SwitchDecision {
        if (self.gate.cmpxchgStrong(
            false,
            true,
            .acquire,
            .monotonic,
        ) != null) return error.Busy;
        defer self.leave();
        if (!self.live or self.owner().switching == null) return error.InvalidState;
        return settleSwitch(self.owner(), publisher);
    }
    fn settleSwitch(state: *State, publisher: capsules.SwitchOwner) capsules.SwitchDecision {
        const pending = state.switching.?;
        const decision = publisher.publish(
            publisher.context,
            pending.binding,
            pending.source,
            pending.target,
        );
        switch (decision) {
            .uncertain => {},
            .rejected => {
                state.switching = null;
                pending.deinit();
                std.debug.assert(state.switching == null);
            },
            .committed => {
                // Swapping leaves the old session in pending for disposal.
                // The stable identity survives; every old receipt is stale.
                std.debug.assert(pending.generation == state.generation + 1);
                std.mem.swap(runtime.Session, &state.session, &pending.candidate);
                state.session.setStatistics(pending.candidate.statistics);
                state.session.transitions = pending.candidate.transitions;
                state.generation = pending.generation;
                state.switching = null;
                pending.deinit();
                std.debug.assert(state.switching == null);
            },
        }
        return decision;
    }
    fn establishExpected(state: *State) Error!void {
        if (state.expected != null) return;
        var pending = try state.session.pendingBinding(state.session.allocator, false);
        defer pending.deinit();
        state.expected = runtime.ExpectedReply.fromRequest(pending.request);
    }
    pub fn beginAdvance(self: *Resident, control: protocol.Control, guest_quantum: u64) Error!void {
        const state = try self.enter();
        defer self.leave();
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        if (control == .reply) try establishExpected(state);
        var transaction = try state.session.begin();
        errdefer transaction.rollback(&state.session);
        if (control == .reply) if (state.session.statistics) |statistics| {
            statistics.reused_expected_bindings +|= 1;
        };
        try state.session.submitAdvance(control, guest_quantum, state.expected);
        std.debug.assert(generation == state.generation + 1);
        transaction.commit(&state.session);
        state.expected = null;
        state.generation = generation;
    }
    pub fn pump(self: *Resident, base_quantum: u64) Error!runtime.Session.Pump {
        const state = try self.enter();
        defer self.leave();
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        var transaction = try state.session.begin();
        errdefer transaction.rollback(&state.session);
        const result = try state.session.pump(base_quantum);
        std.debug.assert(generation == state.generation + 1);
        transaction.commit(&state.session);
        state.generation = generation;
        return result;
    }
    pub fn publishCapsule(
        self: *Resident,
        output: std.mem.Allocator,
        kind: capsules.Kind,
        provenance: capsules.Provenance,
    ) !*CapsuleReceipt {
        const state = try self.enter();
        defer self.leave();
        const bytes = try capsules.publish(output, &state.session.driver, kind, provenance);
        errdefer output.free(bytes);
        const storage = try output.create(CapsuleStorage);
        errdefer output.destroy(storage);
        try state.identity.retain();
        storage.* = .{
            .allocator = output,
            .bytes = bytes,
            .kind = kind,
            .issuer = state.identity,
            .generation = state.generation,
            .outer_revision = state.session.driver.revision,
        };
        std.debug.assert(storage.transferable and storage.issuer == state.identity);
        return @ptrCast(storage);
    }
    pub fn transferCapsule(
        self: *Resident,
        receipt: *CapsuleReceipt,
        expected_kind: capsules.Kind,
    ) Error!void {
        const state = try self.enter();
        defer self.leave();
        const saved = receipt.owner();
        if (!saved.transferable or
            saved.kind != expected_kind or
            saved.issuer != state.identity or
            saved.generation != state.generation or
            saved.outer_revision != state.session.driver.revision) return error.InvalidState;
        saved.transferable = false;
        state.session.deinit();
        state.identity.release();
        state.expected = null;
        self.live = false;
        std.debug.assert(!saved.transferable and !self.live);
    }
    pub fn takeCheckpoint(self: *Resident, output: std.mem.Allocator) Error![]u8 {
        const state = try self.enter();
        defer self.leave();
        const bytes = try state.session.checkpoint(output);
        state.session.deinit();
        state.identity.release();
        state.expected = null;
        self.live = false;
        return bytes;
    }
    /// Consume only the transfer authorization; the caller still owns the
    /// receipt and its immutable bytes. No allocation follows these checks.
    pub fn transferCheckpoint(self: *Resident, receipt: *Checkpoint) Error!void {
        const state = try self.enter();
        defer self.leave();
        const checkpoint_owner = receipt.owner();
        if (!checkpoint_owner.transferable or
            checkpoint_owner.issuer != state.identity or
            checkpoint_owner.generation != state.generation)
            return error.InvalidState;
        if (@hasField(
            runtime.Session,
            "driver",
        )) if (checkpoint_owner.outer_revision) |revision| {
            if (revision != state.session.driver.revision) return error.InvalidState;
        };
        checkpoint_owner.transferable = false;
        state.session.deinit();
        state.identity.release();
        state.expected = null;
        self.live = false;
        std.debug.assert(!checkpoint_owner.transferable and !self.live);
    }
    /// Physical release is permitted only after terminal observation. Unfinished
    /// execution must complete cancellation/cleanup or transfer a checkpoint.
    pub fn close(self: *Resident) Error!void {
        const state = try self.enter();
        defer self.leave();
        const terminal = if (@hasField(runtime.Session, "driver"))
            state.session.isTerminal()
        else
            state.session.terminal != null;
        if (!terminal) return error.UnfinishedSession;
        state.session.deinit();
        state.identity.release();
        state.expected = null;
        self.live = false;
    }

    /// Counters are caller-owned and must outlive their attachment to this handle.
    pub fn setStatistics(self: *Resident, statistics: ?*Statistics) Error!void {
        const state = try self.enter();
        defer self.leave();
        if (@hasDecl(
            runtime.Session,
            "setStatistics",
        )) state.session.setStatistics(statistics) else {
            state.session.statistics = statistics;
            state.session.store.statistics = if (statistics) |s| &s.storage else null;
        }
    }
    pub fn diagnostics(self: *Resident) Error!Diagnostics {
        const state = try self.enter();
        defer self.leave();
        const session = &state.session;
        if (@hasField(runtime.Session, "driver")) {
            const outer = &session.driver.outer;
            return .{
                .level = .outer,
                .frames = outer.frames.entries.count(),
                .nodes = outer.store.nodes.items.len,
                .transitions = outer.transitions,
                .collection_cursors = 0,
                .pending_blob_collection = false,
                .imported_backing = outer.store.imported != null,
                .slots = outer.frames.slots.statistics,
                .custody = outer.frames.custody.nodes.statistics,
                .transactions = outer.frames.statistics,
            };
        }
        return .{
            .frames = session.frames.entries.count(),
            .nodes = session.store.nodes.items.len,
            .transitions = session.transitions,
            .collection_cursors = session.collection_cursors,
            .pending_blob_collection = session.pending_blob_collection,
            .imported_backing = session.store.imported != null,
            .slots = session.frames.slots.statistics,
            .custody = session.frames.custody.nodes.statistics,
            .transactions = session.frames.statistics,
        };
    }
};

test "publication generation cannot wrap and its last receipt remains transferable" {
    const a = std.testing.allocator;
    var image: [52]u8 = undefined;
    _ = try std.fmt.hexToBytes(
        &image,
        "41424c5f4250493303000000200000000000000001000001020a000000010000" ++
            "0100010000020000070100000000000000000000",
    );
    var prepared = try runtime.Prepared.init(a, &image);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, &.{0});
    defer if (resident.live) {
        const bytes = resident.takeCheckpoint(a) catch |err|
            std.debug.panic("{s}", .{@errorName(err)});
        a.free(bytes);
    };
    resident.owner().generation = std.math.maxInt(u64) - 1;
    var final = try resident.publish(.{ .record = a }, .none, .{ .checkpoint = .receipt });
    defer final.deinit();
    try std.testing.expectError(error.InvalidState, resident.publish(
        .{ .record = a },
        .none,
        .{ .checkpoint = .receipt },
    ));
    try resident.transferCheckpoint(final.checkpoint.?);
}
