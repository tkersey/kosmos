// Copyright (c) 2026 World contributors. MIT license.
//! One mutable native resident owner. No mutation escapes a failed drive.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const heap = @import("store.zig");
const Statistics = @import("runtime_types.zig").Statistics;
const capsules = @import("../semantic/capsule.zig");
const runtime = @import("../semantic/session.zig");
const drivers = @import("../semantic/driver.zig");
const tenure = @import("tenure.zig");
const Execution = @import("execution.zig").Execution;
const invocation = runtime.invocation;
pub const Drive = struct { quantum: ?u64 = null, checkpoint: bool = false };
const certification = @import("../direct/certification.zig");
pub const Segment = certification.Segment;
pub const Certificate = certification.Certificate;
pub const Error = certification.Error || error{
    Busy,
    CertificationFenced,
    StaleSegment,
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
        while (true) { // tiger: event-loop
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
        if (self.references.fetchSub(1, .acq_rel) == 1) self.allocator.destroy(self);
    }
};

/// Owning and non-copyable by contract. Only Resident can mint transfer
/// authorization. Bytes survive transfer and may outlive the issuing Resident.
pub const Checkpoint = opaque {
    pub const Storage = struct {
        allocator: std.mem.Allocator,
        bytes: []u8,
        pending_digest: ?[32]u8,
        issuer: *Identity,
        generation: u64,
        outer_revision: ?u64 = null,
        transferable: bool = true,
        tenure: tenure.Tenure,
    };

    fn storage(self: *const Checkpoint) *Storage {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    fn owner(self: *const Checkpoint) ?*Storage {
        return tenure.held(self.storage());
    }
    pub fn bytes(self: *const Checkpoint) []const u8 {
        return (self.owner() orelse return &.{}).bytes;
    }
    pub fn pendingStateDigest(self: *const Checkpoint) ?[32]u8 {
        return (self.owner() orelse return null).pending_digest;
    }
    pub fn deinit(self: *Checkpoint) void {
        const live = tenure.released(self.storage()) orelse return;
        const allocator = live.allocator;
        live.issuer.release();
        allocator.free(live.bytes);
        allocator.destroy(live);
    }
};

pub const CapsuleReceipt = opaque {
    pub const Storage = struct {
        allocator: std.mem.Allocator,
        bytes: []u8,
        kind: capsules.Kind,
        issuer: *Identity,
        generation: u64,
        outer_revision: u64,
        transferable: bool = true,
        tenure: tenure.Tenure,
    };

    fn storage(self: *const CapsuleReceipt) *Storage {
        return @ptrCast(@alignCast(@constCast(self)));
    }
    fn owner(self: *const CapsuleReceipt) ?*Storage {
        return tenure.held(self.storage());
    }
    pub fn bytes(self: *const CapsuleReceipt) []const u8 {
        return (self.owner() orelse return &.{}).bytes;
    }
    pub fn kind(self: *const CapsuleReceipt) ?capsules.Kind {
        return (self.owner() orelse return null).kind;
    }
    pub fn deinit(self: *CapsuleReceipt) void {
        const live = tenure.released(self.storage()) orelse return;
        const allocator = live.allocator;
        live.issuer.release();
        allocator.free(live.bytes);
        allocator.destroy(live);
    }
};

pub const Publication = struct {
    outcome: Published,
    checkpoint: ?*Checkpoint = null,
    allocator: ?std.mem.Allocator,
    trace: ?@import("../semantic/instrumentation.zig").Output = null,
    guest_work: u64 = 0,
    tenure: tenure.Result,

    pub fn takeCheckpoint(self: *Publication) ?*Checkpoint {
        if (!self.tenure.advance()) return null;
        const receipt = self.checkpoint;
        self.checkpoint = null;
        return receipt;
    }
    pub fn deinit(self: *Publication) void {
        const live = tenure.released(self) orelse return;
        if (live.checkpoint) |receipt| receipt.deinit();
        switch (live.outcome) {
            .record => |*record| record.deinit(),
            .encoded => |bytes| live.allocator.?.free(bytes),
            .buffer => {},
        }
        tenure.retire(live);
    }
};

pub const RuntimeObservation = struct {
    allocator: std.mem.Allocator,
    observation: []u8,
    guest_work: u64,
    binding: capsules.Binding,
    tenure: tenure.Result,

    pub fn deinit(self: *RuntimeObservation) void {
        const live = tenure.released(self) orelse return;
        live.allocator.free(live.observation);
        tenure.retire(live);
    }
};

const State = struct {
    session: Execution,
    expected: ?runtime.ExpectedReply = null,
    identity: *Identity,
    generation: u64 = 0,
    switching: ?*SwitchStorage = null,
    fence: ?Fence = null,
};
const Fence = enum {
    diverged,
    mismatched,

    fn refusal(self: Fence) Error {
        return switch (self) {
            .diverged => error.RealizationDiverged,
            .mismatched => error.CertificationFenced,
        };
    }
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

pub const simulation = if (@import("builtin").is_test) struct {
    pub fn execution(resident: *Resident) *Execution {
        std.debug.assert(resident.live);
        return &resident.owner().session;
    }
    pub fn discard(resident: *Resident) void {
        std.debug.assert(resident.live);
        if (!resident.tenure.release()) return;
        const state = resident.owner();
        state.session.deinit();
        state.identity.release();
        state.expected = null;
        resident.live = false;
    }
} else struct {};

/// Owning, non-copyable by contract. Caller keeps this handle at a stable address
/// while operations are in flight; the gate rejects concurrent/reentrant calls.
pub const Resident = struct {
    // Inline private representation preserves the existing allocation domain.
    // Only owner() interprets these bytes; native low-level mutation belongs to
    // the separate Session API, which always recomputes expected bindings.
    storage: [@sizeOf(State)]u8 align(@alignOf(State)) = undefined,
    live: bool = false,
    gate: std.atomic.Value(bool) = .init(false),
    tenure: tenure.Tenure,

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        arguments: []const u8,
    ) Error!Resident {
        return construct(allocator, prepared, Execution.start, arguments);
    }
    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Resident {
        return construct(allocator, prepared, Execution.restore, checkpoint_bytes);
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
        origin: *const @import("../semantic/trusted.zig").Artifact,
        bytes: []const u8,
        verifier: capsules.Verifier,
    ) !Resident {
        return construct(allocator, prepared, Execution.resumeCapsule, Execution.Capsule{
            .origin = origin,
            .bytes = bytes,
            .verifier = verifier,
        });
    }
    fn construct(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        comptime entrance: anytype,
        input: anytype,
    ) !Resident {
        _ = try Execution.admit(prepared);
        const identity = try allocator.create(Identity);
        errdefer allocator.destroy(identity);
        identity.* = .{ .allocator = allocator };
        const session = try entrance(allocator, prepared, input);
        // No fallible work follows successful custody consumption.
        var result: Resident = .{ .tenure = .issue() };
        result.owner().* = .{ .session = session, .identity = identity };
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
        if (!self.tenure.advance()) {
            self.gate.store(false, .release);
            return error.InvalidState;
        }
        if (self.live) {
            const state = self.owner();
            if (tenure.held(&state.session) != null and
                state.fence == null and state.switching == null) return state;
            self.gate.store(false, .release);
            if (tenure.held(&state.session) == null) return error.InvalidState;
            if (state.fence) |fence| return fence.refusal();
            return error.PublicationUncertain;
        }
        self.gate.store(false, .release);
        return error.InvalidState;
    }
    fn leave(self: *Resident) void {
        // No mutable engine borrow escapes this closed owner. Its next drive
        // need not protect pointers whose entire operation has already ended.
        if (self.live) {
            const state = self.owner();
            if (state.fence == null and state.session.diverged()) state.fence = .diverged;
            endMutableBorrows(&state.session);
        }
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
        errdefer transaction.rollback();
        const transitions_before = session.transitions();
        if (owned == .reply) {
            if (session.statistics()) |statistics| statistics.reused_expected_bindings +|= 1;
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
        const trace = if (session.currentCore()) |selected| selected.trace() else null;
        if (trace) |observation| if (options.trace_buffer) |buffer| {
            _ = @import("../semantic/projection.zig").encodeInto(
                @TypeOf(observation),
                buffer,
                observation,
            ) catch return error.TracePublicationBlocked;
        };
        const published = try encodePublication(destination, session.allocator, finished.outcome);
        if (destination != .record) finished.outcome.deinit();
        state.generation = generation;
        transaction.commit();
        compactCommitted(session);
        return .{
            .outcome = published,
            .checkpoint = receipt,
            .allocator = if (destination == .encoded) destination.encoded else null,
            .trace = trace,
            .guest_work = @intCast(session.transitions() -% transitions_before),
            .tenure = .issue(),
        };
    }

    fn compactCommitted(execution: *Execution) void {
        const session = tenure.held(execution) orelse return;
        switch (session.realized) {
            .core => |*core| if (tenure.held(core)) |live| compactStore(&live.driver.outer.store),
            .direct => |*direct| if (tenure.held(direct)) |live| compactStore(&live.store),
            .lockstep => |pair| if (pair.sessions()) |live| {
                compactStore(&live.reference.driver.outer.store);
                compactStore(&live.candidate.store);
            },
        }
    }

    fn compactStore(committed_store: *heap.Store) void {
        committed_store.compactImported() catch |err| switch (err) {
            error.OutOfMemory => {},
            else => std.debug.panic("invalid committed storage: {s}", .{@errorName(err)}),
        };
    }

    fn endMutableBorrows(execution: *Execution) void {
        const session = tenure.held(execution) orelse return;
        switch (session.realized) {
            .core => |*core| if (tenure.held(core)) |live|
                live.driver.outer.frames.endMutableBorrows(),
            .direct => |*direct| if (tenure.held(direct)) |live| live.frames.endMutableBorrows(),
            .lockstep => |pair| if (pair.sessions()) |live| {
                live.reference.driver.outer.frames.endMutableBorrows();
                live.candidate.frames.endMutableBorrows();
            },
        }
    }

    fn outerRevision(session: *Execution) ?u64 {
        const core = session.currentCore() orelse return null;
        return core.driver.revision;
    }

    fn encodePublication(
        destination: Destination,
        scratch: std.mem.Allocator,
        outcome: invocation.Outcome,
    ) Error!Published {
        return switch (destination) {
            .record => .{ .record = outcome },
            .encoded, .buffer => blk: {
                break :blk switch (destination) {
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
                    else => unreachable,
                };
            },
        };
    }

    fn makeReceipt(
        state: *State,
        finished: *invocation.Finished,
        generation: u64,
    ) Error!?*Checkpoint {
        const session = &state.session;
        var receipt: ?*Checkpoint = null;
        if (finished.checkpoint) |bytes| {
            const storage = try session.allocator.create(Checkpoint.Storage);
            errdefer session.allocator.destroy(storage);
            try state.identity.retain();
            storage.* = .{
                .allocator = session.allocator,
                .bytes = bytes,
                .pending_digest = finished.pending_digest,
                .issuer = state.identity,
                .generation = generation,
                .outer_revision = outerRevision(session),
                .tenure = .issue(),
            };
            receipt = @ptrCast(storage);
            finished.checkpoint = null;
        }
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
    fn binding(state: *State) Error!capsules.Binding {
        const driver = &(try state.session.coreSession()).driver;
        const selected = try drivers.runtime(driver);
        return .{
            .artifact = .{
                .digest = selected.identity(),
                .bytes = selected.encodedLength(),
            },
            .guest_revision = driver.guest_revision,
            .outer_revision = driver.revision,
            .generation = state.generation,
        };
    }
    pub fn realization(self: *Resident) Error!@import("execution.zig").Realization {
        const state = try self.enter();
        defer self.leave();
        return try state.session.realization();
    }
    pub fn runtimeBinding(self: *Resident) Error!capsules.Binding {
        const state = try self.enter();
        defer self.leave();
        return binding(state);
    }
    pub fn runtimeBytes(self: *Resident, a: std.mem.Allocator) ![]u8 {
        const state = try self.enter();
        defer self.leave();
        return (try drivers.runtime(&(try state.session.coreSession()).driver)).encode(a);
    }
    pub fn runtimeObservation(self: *Resident, a: std.mem.Allocator) !RuntimeObservation {
        const state = try self.enter();
        defer self.leave();
        const session = try state.session.coreSession();
        const uncached = session.driver.operation == null and session.view == null and
            if (session.driver.last_cut) |cut|
                cut.status != .active and cut.status != .unwinding
            else
                false;
        var transaction: ?runtime.Session.Transaction = if (uncached)
            try session.begin()
        else
            null;
        errdefer if (transaction) |*active| active.rollback();
        _ = try session.observe();
        const observation: @import("../semantic/observe.zig").Observation =
            if (session.view) |view| view.event.value.observation else .progressed;
        const bytes = try @import("../semantic/projection.zig").encode(
            @TypeOf(observation),
            a,
            observation,
        );
        if (transaction) |*active| active.commit();
        return .{
            .allocator = a,
            .observation = bytes,
            .guest_work = session.driver.last_cut.?.guest_work,
            .binding = try binding(state),
            .tenure = .issue(),
        };
    }
    pub fn realize(
        self: *Resident,
        expected: capsules.Binding,
        target: *const @import("../semantic/trusted.zig").Artifact,
        provenance: capsules.Provenance,
        publisher: capsules.SwitchOwner,
    ) !capsules.SwitchDecision {
        const state = try self.enter();
        defer self.leave();
        if (!std.meta.eql(expected, try binding(state))) return error.StaleRuntimeBinding;
        const generation = try std.math.add(u64, state.generation, 1);
        const a = state.session.allocator;
        const current = try state.session.coreSession();
        var candidate = try runtime.Session.fromDriver(
            try capsules.rehydrate(a, &current.driver, target),
        );
        errdefer candidate.deinit();
        const source = try capsules.publish(a, &current.driver, .guest_cut, provenance);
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
        if (!self.tenure.advance()) {
            self.gate.store(false, .release);
            return error.InvalidState;
        }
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
            },
            .committed => {
                // Swapping leaves the old session in pending for disposal.
                // The stable identity survives; every old receipt is stale.
                if (state.session.currentCore()) |current| {
                    std.mem.swap(runtime.Session, current, &pending.candidate);
                    current.setStatistics(pending.candidate.statistics);
                    current.transitions = pending.candidate.transitions;
                    state.generation = pending.generation;
                }
                state.switching = null;
                pending.deinit();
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
        const session = try state.session.coreSession();
        if (control == .reply) try establishExpected(state);
        var transaction = try session.begin();
        errdefer transaction.rollback();
        if (control == .reply) if (session.statistics) |statistics| {
            statistics.reused_expected_bindings +|= 1;
        };
        try session.submitAdvance(control, guest_quantum, state.expected);
        transaction.commit();
        state.expected = null;
        state.generation = generation;
    }
    pub fn pump(self: *Resident, base_quantum: u64) Error!runtime.Session.Pump {
        const state = try self.enter();
        defer self.leave();
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        const session = try state.session.coreSession();
        var transaction = try session.begin();
        errdefer transaction.rollback();
        const result = try session.pump(base_quantum);
        transaction.commit();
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
        const driver = &(try state.session.coreSession()).driver;
        const bytes = try capsules.publish(output, driver, kind, provenance);
        errdefer output.free(bytes);
        const storage = try output.create(CapsuleReceipt.Storage);
        errdefer output.destroy(storage);
        try state.identity.retain();
        storage.* = .{
            .allocator = output,
            .bytes = bytes,
            .kind = kind,
            .issuer = state.identity,
            .generation = state.generation,
            .outer_revision = driver.revision,
            .tenure = .issue(),
        };
        return @ptrCast(storage);
    }
    pub fn transferCapsule(
        self: *Resident,
        receipt: *CapsuleReceipt,
        expected_kind: capsules.Kind,
    ) Error!void {
        const state = try self.enter();
        defer self.leave();
        const saved = receipt.owner() orelse return error.InvalidState;
        if (!saved.transferable or
            saved.kind != expected_kind or
            saved.issuer != state.identity or
            saved.generation != state.generation or
            saved.outer_revision != outerRevision(&state.session)) return error.InvalidState;
        saved.transferable = false;
        self.retire();
    }
    pub fn takeCheckpoint(self: *Resident, output: std.mem.Allocator) Error![]u8 {
        const state = try self.enter();
        defer self.leave();
        const bytes = try state.session.checkpoint(output);
        self.retire();
        return bytes;
    }
    /// Consume only the transfer authorization; the caller still owns the
    /// receipt and its immutable bytes. No allocation follows these checks.
    pub fn transferCheckpoint(self: *Resident, receipt: *Checkpoint) Error!void {
        const state = try self.enter();
        defer self.leave();
        const checkpoint_owner = receipt.owner() orelse return error.InvalidState;
        if (!checkpoint_owner.transferable or
            checkpoint_owner.issuer != state.identity or
            checkpoint_owner.generation != state.generation)
            return error.InvalidState;
        if (checkpoint_owner.outer_revision) |revision| {
            if (outerRevision(&state.session) != revision) return error.InvalidState;
        }
        checkpoint_owner.transferable = false;
        self.retire();
    }
    pub fn certify(self: *Resident, segment: Segment) Error!Certificate {
        const state = try self.enter();
        defer self.leave();
        const allocator = state.session.allocator;
        const current = try state.session.checkpoint(allocator);
        defer allocator.free(current);
        if (!std.mem.eql(u8, current, segment.end)) return error.StaleSegment;
        var executed = try state.session.retainPrepared();
        defer executed.deinit();
        return certification.replay(allocator, &executed, segment) catch |err|
            switch (err) {
                error.CertificationMismatch => {
                    state.fence = .mismatched;
                    return err;
                },
                error.RealizationUnqualified,
                error.OutOfMemory,
                error.Capacity,
                => |unfenced| return unfenced,
            };
    }
    pub fn abandonFenced(self: *Resident) Error!void {
        if (self.gate.cmpxchgStrong(
            false,
            true,
            .acquire,
            .monotonic,
        ) != null) return error.Busy;
        defer self.gate.store(false, .release);
        if (!self.tenure.current()) return error.InvalidState;
        if (!self.live or self.owner().fence == null) return error.InvalidState;
        self.retire();
    }
    /// Physical release is permitted only after terminal observation. Unfinished
    /// execution must complete cancellation/cleanup or transfer a checkpoint.
    pub fn close(self: *Resident) Error!void {
        const state = try self.enter();
        defer self.leave();
        if (!state.session.isTerminal()) return error.UnfinishedSession;
        self.retire();
    }

    fn retire(self: *Resident) void {
        if (!self.tenure.release()) return;
        const state = self.owner();
        state.session.deinit();
        state.identity.release();
        state.expected = null;
        self.live = false;
    }

    /// Counters are caller-owned and must outlive their attachment to this handle.
    pub fn setStatistics(self: *Resident, statistics: ?*Statistics) Error!void {
        const state = try self.enter();
        defer self.leave();
        state.session.setStatistics(statistics);
    }
    pub fn diagnostics(self: *Resident) Error!Diagnostics {
        const state = try self.enter();
        defer self.leave();
        const session = tenure.held(&state.session) orelse return error.InvalidState;
        return switch (session.realized) {
            .core => |*core| outerDiagnostics(
                &(tenure.held(core) orelse return error.InvalidState).driver.outer,
            ),
            .lockstep => |pair| outerDiagnostics(
                &(pair.sessions() orelse return error.InvalidState).reference.driver.outer,
            ),
            .direct => |*direct| directDiagnostics(
                tenure.held(direct) orelse return error.InvalidState,
            ),
        };
    }
    fn directDiagnostics(session: anytype) Diagnostics {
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
    fn outerDiagnostics(outer: anytype) Diagnostics {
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

test "a diverged lockstep resident is fenced until it is abandoned" {
    const a = std.testing.allocator;
    const workloads = @import("../semantic_workloads.zig");
    const image = try workloads.image(a, .dynamic_loop);
    defer a.free(image);
    const first = try workloads.arguments(a, .dynamic_loop, 0);
    defer a.free(first);
    const second = try workloads.arguments(a, .dynamic_loop, 1);
    defer a.free(second);
    var prepared = try runtime.Prepared.initRealization(a, image, .lockstep);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, first);
    const pair = resident.owner().session.realized.lockstep;
    pair.candidate.deinit();
    pair.candidate = try @import("../direct/session.zig").Session.start(a, &prepared, second);
    const diverged = error.RealizationDiverged;
    try std.testing.expectError(diverged, resident.drive(a, .none, .{ .quantum = 16 }));
    try std.testing.expectError(diverged, resident.runtimeBinding());
    try std.testing.expectError(diverged, resident.publishCapsule(a, .guest_cut, .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    }));
    const cancel: protocol.Control = .{ .cancel = .{ .text = "stop" } };
    try std.testing.expectError(diverged, resident.drive(a, cancel, .{}));
    try std.testing.expectError(diverged, resident.takeCheckpoint(a));
    try std.testing.expectEqual(.lockstep, resident.owner().session.realization());
    try resident.abandonFenced();
    try std.testing.expect(!resident.live);
}
