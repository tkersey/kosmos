// Copyright (c) 2026 World contributors. MIT license.
//! One mutable native resident owner. No mutation escapes a failed drive.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const protocol = data.invocation;
const heap = @import("store.zig");
const Statistics = @import("runtime_types.zig").Statistics;
const capsules = @import("../semantic/capsule.zig");
const runtime = @import("../semantic/session.zig");
const drivers = @import("../semantic/driver.zig");
const serials = @import("../boundary/serials.zig");
const lineage_root = @import("../semantic/lineage_root.zig");
const Fuel = lineage_root.Fuel;
const Execution = @import("execution.zig").Execution;
const invocation = runtime.invocation;
pub const Drive = struct { quantum: ?u64 = null, checkpoint: bool = false };
const certification = @import("../direct/certification.zig");
const attempts = @import("../semantic/certification.zig");
pub const Key = attempts.Key;
pub const Pair = attempts.Pair;
const code_types = @import("../compiled/code.zig");
pub const Executor = code_types.Executor;
pub const Segment = certification.Segment;
pub const Certificate = certification.Certificate;
pub const Refusal = error{
    InvalidState,
    RealizationDiverged,
    CertificationFenced,
    PublicationUncertain,
};
pub const Error = certification.Error || serials.Error || Refusal || error{
    StaleSegment,
    UnfinishedSession,
    TracePublicationBlocked,
    OutputBufferTooSmall,
};
pub const Publish = struct {
    quantum: ?u64 = null,
    checkpoint: invocation.CheckpointMode = .none,
    /// Optional caller capacity witness. Failure rolls back the entire
    /// publication; it is an observer blockage, never a guest failure.
    trace_buffer: ?[]u8 = null,
    evidence: Custody = .handed,
};
pub const Custody = enum { handed, held };
pub const Destination = union(enum) {
    record: std.mem.Allocator,
    encoded: std.mem.Allocator,
    buffer: []u8,
};
pub const Published = union(enum) { record: invocation.Outcome, encoded: []u8, buffer: []const u8 };

pub const Ticket = struct {
    issuer: u64,
    generation: u64,
    outer_revision: ?u64,
    kind: ?capsules.Kind,
};

pub const Checkpoint = struct {
    allocator: std.mem.Allocator,
    state: []u8,
    producer: runtime.Root,
    pending_digest: ?[32]u8,
    ticket: Ticket,

    pub fn bytes(self: Checkpoint) []const u8 {
        return self.state;
    }
    pub fn pendingStateDigest(self: Checkpoint) ?[32]u8 {
        return self.pending_digest;
    }
    pub fn deinit(self: Checkpoint) void {
        self.allocator.free(self.state);
    }
};

pub const CapsuleReceipt = struct {
    allocator: std.mem.Allocator,
    capsule: []u8,
    ticket: Ticket,

    pub fn bytes(self: CapsuleReceipt) []const u8 {
        return self.capsule;
    }
    pub fn kind(self: CapsuleReceipt) ?capsules.Kind {
        return self.ticket.kind;
    }
    pub fn deinit(self: CapsuleReceipt) void {
        self.allocator.free(self.capsule);
    }
};

pub const Evidence = struct {
    allocator: std.mem.Allocator,
    key: Key,
    record: []u8,

    pub fn deinit(self: Evidence) void {
        self.allocator.free(self.record);
    }
};

pub const Publication = struct {
    outcome: Published,
    producer: runtime.Root,
    checkpoint: ?Checkpoint = null,
    allocator: ?std.mem.Allocator,
    trace: ?@import("../semantic/instrumentation.zig").Output = null,
    guest_work: u64 = 0,
    evidence: ?Evidence = null,

    pub fn takeCheckpoint(self: *Publication) ?Checkpoint {
        const receipt = self.checkpoint;
        self.checkpoint = null;
        return receipt;
    }
    pub fn takeEvidence(self: *Publication) ?Evidence {
        const sealed = self.evidence;
        self.evidence = null;
        return sealed;
    }
    pub fn deinit(self: *Publication) void {
        if (self.checkpoint) |receipt| receipt.deinit();
        if (self.evidence) |sealed| sealed.deinit();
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
    session: Execution,
    expected: ?runtime.ExpectedReply = null,
    issuer: u64,
    generation: u64 = 0,
    switching: ?*SwitchStorage = null,
    fence: ?Fence = null,
    attempt: ?*attempts.Attempt = null,
    evidence: ?Settled = null,
    boundary: ?[]u8 = null,
    reuse_disabled: if (builtin.is_test) bool else void = if (builtin.is_test) false else {},

    fn takeBoundary(state: *State) ?[]u8 {
        const bytes = state.boundary;
        state.boundary = null;
        return bytes;
    }
    fn dropBoundary(state: *State) void {
        if (state.takeBoundary()) |bytes| state.session.allocator.free(bytes);
    }
};
const Settled = union(enum) {
    attempt: *attempts.Attempt,
    sealed: Evidence,

    fn key(self: Settled) Key {
        return switch (self) {
            .attempt => |attempt| attempt.key,
            .sealed => |sealed| sealed.key,
        };
    }

    fn destroy(self: Settled) void {
        switch (self) {
            .attempt => |attempt| attempt.destroy(),
            .sealed => |sealed| sealed.deinit(),
        }
    }
};
const Armed = struct {
    attempt: *attempts.Attempt,
    work: u64,
    segments: u64,
    sealing: bool = false,
    end: ?attempts.End = null,
};
pub const ReplayState = struct {
    outer: []const u8,
    closed: bool,
    transitions: u64,
    generation: u64,
    expected: ?runtime.ExpectedReply,
    reply: ?runtime.ExpectedReply,
    view: ?[]const u8,
};

const Fence = enum {
    diverged,
    mismatched,

    fn refusal(self: Fence) Refusal {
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
        self.release();
    }
    fn release(self: *SwitchStorage) void {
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
    transitions: u64,
    collection_cursors: usize,
    pending_blob_collection: bool,
    imported_backing: bool,
    slots: @import("activation_slots.zig").ActivationSlots.Statistics,
    custody: @import("custody.zig").Nodes.Statistics,
    transactions: @import("activation_frames.zig").Frames.Statistics,
};

pub const simulation = if (builtin.is_test) struct {
    pub fn execution(resident: *Resident) *Execution {
        return &resident.entryState(.ordinary).session;
    }
    pub fn disableBoundaryReuse(resident: *Resident) void {
        resident.entryState(.ordinary).reuse_disabled = true;
    }
    pub fn boundaryLength(resident: *Resident) usize {
        std.debug.assert(resident.live);
        return if (resident.owner().boundary) |bytes| bytes.len else 0;
    }
    pub fn generation(resident: *Resident) u64 {
        std.debug.assert(resident.live);
        return resident.owner().generation;
    }
} else struct {};

/// Owning, non-copyable by contract. Caller keeps this handle at a stable address
/// while operations are in flight.
pub const Resident = struct {
    // Inline private representation preserves the existing allocation domain.
    // Only owner() interprets these bytes; native low-level mutation belongs to
    // the separate Session API, which always recomputes expected bindings.
    storage: [@sizeOf(State)]u8 align(@alignOf(State)) = undefined,
    live: bool = false,

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        arguments: []const u8,
    ) !Resident {
        var fuel: Fuel = .unbounded;
        return startWithFuel(allocator, prepared, arguments, &fuel);
    }
    pub fn startWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        arguments: []const u8,
        fuel: *Fuel,
    ) !Resident {
        return construct(allocator, prepared, Execution.startWithFuel, .{ arguments, fuel }, 0);
    }
    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        checkpoint_bytes: []const u8,
    ) !Resident {
        var fuel: Fuel = .unbounded;
        const producer = lineage_root.packaged();
        return restoreWithFuel(allocator, prepared, checkpoint_bytes, producer, &fuel);
    }
    pub fn restoreWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        checkpoint_bytes: []const u8,
        root: runtime.Root,
        fuel: *Fuel,
    ) !Resident {
        return restoreFlooredWithFuel(allocator, prepared, checkpoint_bytes, root, 0, fuel);
    }
    pub fn restoreFlooredWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        checkpoint_bytes: []const u8,
        root: runtime.Root,
        revision_floor: u64,
        fuel: *Fuel,
    ) !Resident {
        const args = .{ checkpoint_bytes, root, fuel };
        return construct(allocator, prepared, Execution.restoreWithFuel, args, revision_floor);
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
        var fuel: Fuel = .unbounded;
        return restoreCapsuleSelectedWithFuel(allocator, prepared, origin, bytes, verifier, &fuel);
    }
    pub fn restoreCapsuleWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        bytes: []const u8,
        verifier: capsules.Verifier,
        fuel: *Fuel,
    ) !Resident {
        const origin = &prepared.runtime;
        return restoreCapsuleSelectedWithFuel(allocator, prepared, origin, bytes, verifier, fuel);
    }
    pub fn restoreCapsuleSelectedWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        origin: *const @import("../semantic/trusted.zig").Artifact,
        bytes: []const u8,
        verifier: capsules.Verifier,
        fuel: *Fuel,
    ) !Resident {
        const capsule: Execution.Capsule = .{
            .origin = origin,
            .bytes = bytes,
            .verifier = verifier,
        };
        const args = .{ capsule, fuel };
        return construct(allocator, prepared, Execution.resumeCapsuleWithFuel, args, 0);
    }
    pub fn restoreOuter(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        parts: capsules.Outer,
        transitions: u64,
    ) !Resident {
        return construct(allocator, prepared, Execution.resumeOuter, .{ parts, transitions }, 0);
    }
    fn construct(
        allocator: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        comptime entrance: anytype,
        input: anytype,
        revision_floor: u64,
    ) !Resident {
        _ = try Execution.admit(prepared);
        const issuer = try serials.reserve();
        errdefer issuer.cancel();
        const session = try @call(.auto, entrance, .{ allocator, prepared } ++ input);
        // No fallible work follows successful custody consumption.
        var result: Resident = .{};
        result.owner().* = .{ .session = session, .issuer = issuer.issue() };
        if (revision_floor != 0) result.owner().session.floorRevision(revision_floor);
        result.live = true;
        return result;
    }
    fn owner(self: *Resident) *State {
        const state: *State = @ptrCast(&self.storage);
        return state;
    }
    const Entry = enum {
        ordinary,
        opening,
        arm,
        evidence,
        executing_pair,
        reselect,
        artifact,
        physical,
    };

    fn entryState(self: *Resident, comptime entry: Entry) *State {
        std.debug.assert(self.live);
        const state = self.owner();
        switch (entry) {
            .ordinary => state.dropBoundary(),
            .opening, .arm, .evidence, .executing_pair, .reselect, .artifact, .physical => {},
        }
        return state;
    }
    fn enter(self: *Resident) Refusal!*State {
        return self.enterFor(.ordinary);
    }
    fn enterFor(self: *Resident, comptime entry: Entry) Refusal!*State {
        if (!self.live) return error.InvalidState;
        const state = self.entryState(entry);
        if (state.fence) |fence| return fence.refusal();
        if (state.switching != null) return error.PublicationUncertain;
        return state;
    }
    fn enterUnfenced(self: *Resident) Refusal!*State {
        if (!self.live) return error.InvalidState;
        const state = self.entryState(.evidence);
        if (state.switching != null) return error.PublicationUncertain;
        return state;
    }
    fn leave(self: *Resident) void {
        // No mutable engine borrow escapes this closed owner. Its next drive
        // need not protect pointers whose entire operation has already ended.
        if (self.live) {
            const state = self.owner();
            if (state.fence == null and state.session.diverged()) state.fence = .diverged;
            endMutableBorrows(&state.session);
        }
    }

    /// Every publication route shares one commit fence, including allocation of
    /// encoded output. No encoder/capacity failure may follow that fence.
    pub fn publish(
        self: *Resident,
        destination: Destination,
        control: protocol.Control,
        options: Publish,
    ) !Publication {
        var fuel: Fuel = .unbounded;
        return self.publishWithFuel(destination, control, options, &fuel);
    }
    pub fn publishWithFuel(
        self: *Resident,
        destination: Destination,
        control: protocol.Control,
        options: Publish,
        fuel: *Fuel,
    ) !Publication {
        const state = try self.opened();
        defer self.leave();
        const active = state.attempt orelse
            return publishEntered(state, destination, control, options, fuel, null);
        const expected = state.expected;
        var armed: Armed = .{
            .attempt = active,
            .work = fuel.work,
            .segments = compiledSegments(state),
        };
        const result = publishEntered(state, destination, control, options, fuel, &armed);
        var publication = result catch |err| {
            if (attempts.physical(err)) state.expected = expected;
            if (armed.sealing or fuel.lost()) return err;
            active.compiled +|= compiledSegments(state) -% armed.segments;
            const a = active.allocator();
            const input: anyerror!attempts.Input = if (attempts.copyControl(a, control)) |copy| .{
                .publish = .{
                    .control = copy,
                    .quantum = options.quantum,
                    .checkpoint = options.checkpoint,
                },
            } else |copy_error| copy_error;
            noted(active, input, fuel.work -% armed.work, attempts.failure(a, err));
            if (!attempts.physical(err)) settle(state, active);
            return err;
        };
        state.attempt = null;
        active.destroy();
        dropEvidence(state);
        if (options.evidence == .held) state.evidence = .{ .sealed = publication.takeEvidence().? };
        return publication;
    }

    fn publishEntered(
        state: *State,
        destination: Destination,
        control: protocol.Control,
        options: Publish,
        fuel: *Fuel,
        armed: ?*Armed,
    ) !Publication {
        const session = &state.session;
        const producer = try session.producingRoot();
        try fuel.admit(producer);
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        var input = std.heap.ArenaAllocator.init(session.allocator);
        defer input.deinit();
        const owned = try heap.duplicate(protocol.Control, input.allocator(), control);
        const entered = state.expected;
        errdefer if (fuel.lost()) {
            state.expected = entered;
        };
        // Restoration starts without private metadata. Establish it from the
        // admitted parked state once; a rejected reply may keep this exact fact.
        if (owned == .reply) try establishExpected(state, fuel);
        const expected = state.expected;
        errdefer state.expected = expected;
        var transaction = try session.begin();
        errdefer transaction.rollback();
        const transitions_before = session.transitions();
        try advancePublished(state, owned, options.quantum, fuel);
        const staging_allocator = switch (destination) {
            .record => |allocator| allocator,
            .encoded, .buffer => session.allocator,
        };
        var finished = try invocation.finishPublicationWithFuel(
            staging_allocator,
            session,
            options.checkpoint,
            &state.expected,
            fuel,
        );
        var staged = true;
        errdefer if (staged) finished.outcome.deinit();
        errdefer if (finished.checkpoint) |bytes| session.allocator.free(bytes);
        const receipt = makeReceipt(state, &finished, generation, producer);
        errdefer if (receipt) |checkpoint_receipt| checkpoint_receipt.deinit();
        const trace = if (session.currentCore()) |selected| selected.trace() else null;
        try writeTrace(trace, options.trace_buffer);
        const published = try encodePublication(destination, session.allocator, finished.outcome);
        errdefer if (destination == .encoded) destination.encoded.free(published.encoded);
        if (destination != .record) {
            finished.outcome.deinit();
            staged = false;
        }
        var publication: Publication = .{
            .outcome = published,
            .producer = producer,
            .checkpoint = receipt,
            .allocator = if (destination == .encoded) destination.encoded else null,
            .trace = trace,
            .guest_work = session.transitions() -% transitions_before,
        };
        if (armed) |active|
            publication.evidence = try seal(state, active, &publication, owned, options, fuel.work);
        state.generation = generation;
        transaction.commit();
        compactCommitted(session);
        if (builtin.is_test) if (armed) |active| committedEnd(state, active.end);
        return publication;
    }

    fn advancePublished(
        state: *State,
        control: protocol.Control,
        quantum: ?u64,
        fuel: *Fuel,
    ) !void {
        const session = &state.session;
        if (control == .reply) {
            if (session.statistics()) |statistics| statistics.reused_expected_bindings +|= 1;
            try session.answerExpectedWithFuel(control.reply, state.expected.?, fuel);
            state.expected = null;
            _ = try session.runWithFuel(quantum, fuel);
        } else {
            if (control != .none) state.expected = null;
            _ = try invocation.advanceWithFuel(session, control, quantum, fuel);
        }
    }

    fn seal(
        state: *State,
        armed: *Armed,
        publication: *const Publication,
        control: protocol.Control,
        options: Publish,
        work: u64,
    ) !Evidence {
        armed.sealing = true;
        const attempt = armed.attempt;
        const steps = attempt.steps.items.len;
        const lost = attempt.lost;
        const compiled = attempt.compiled;
        const allocator = state.session.allocator;
        attempt.compiled +|= compiledSegments(state) -% armed.segments;
        if (attempts.published(allocator, publication)) |result| {
            if (attempt.steps.ensureUnusedCapacity(attempt.allocator(), 1)) {
                attempt.steps.appendAssumeCapacity(.{
                    .input = .{ .publish = .{
                        .control = control,
                        .quantum = options.quantum,
                        .checkpoint = options.checkpoint,
                    } },
                    .work = work -% armed.work,
                    .result = result,
                });
            } else |_| attempt.lost = true;
        } else |_| attempt.lost = true;
        bindAttempt(state, attempt);
        std.debug.assert(attempt.end == null);
        const retain = !builtin.is_test or !state.reuse_disabled;
        attempt.end = observeEnd(state, retain) catch missing: {
            attempt.lost = true;
            break :missing null;
        };
        const record = attempt.seal(allocator, false) catch |err| {
            attempt.steps.shrinkRetainingCapacity(steps);
            attempt.lost = lost;
            attempt.compiled = compiled;
            attempt.end = null;
            state.dropBoundary();
            return err;
        };
        armed.end = attempt.end;
        return .{ .allocator = allocator, .key = attempt.key, .record = record };
    }

    fn committedEnd(state: *State, sealed: ?attempts.End) void {
        const end = sealed orelse return;
        if (end != .checkpoint) return;
        const session = state.session.currentCore() orelse unreachable;
        const committed = session.driver.outer.checkpointEnd(null) catch |err| {
            if (attempts.physical(err)) return;
            std.debug.panic("unobservable committed end: {s}", .{@errorName(err)});
        };
        if (!std.mem.eql(u8, &end.checkpoint, &committed.digest)) @panic("sealed end is stale");
    }

    fn writeTrace(
        trace: ?@import("../semantic/instrumentation.zig").Output,
        trace_buffer: ?[]u8,
    ) !void {
        if (trace) |observation| if (trace_buffer) |buffer| {
            _ = @import("../semantic/projection.zig").encodeInto(
                @TypeOf(observation),
                buffer,
                observation,
            ) catch |err| return switch (err) {
                error.Capacity => error.TracePublicationBlocked,
                else => err,
            };
        };
    }

    fn compactCommitted(execution: *Execution) void {
        switch (execution.realized) {
            .core => |*core| if (core.driver.outer.committedStore()) |store| compactStore(store),
            .direct => |*direct| compactStore(&direct.store),
            .lockstep => |pair| {
                if (pair.reference.driver.outer.committedStore()) |store| compactStore(store);
                compactStore(&pair.candidate.store);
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
        switch (execution.realized) {
            .core => |*core| core.driver.outer.endMutableBorrows(),
            .direct => |*direct| direct.frames.endMutableBorrows(),
            .lockstep => |pair| {
                pair.reference.driver.outer.endMutableBorrows();
                pair.candidate.frames.endMutableBorrows();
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
    ) !Published {
        return switch (destination) {
            .record => .{ .record = outcome },
            .encoded, .buffer => blk: {
                break :blk switch (destination) {
                    .encoded => |allocator| .{ .encoded = try protocol.encodeOwned(
                        protocol.Outcome,
                        allocator,
                        outcome.record,
                    ) },
                    .buffer => |buffer| .{ .buffer = protocol.encode(
                        protocol.Outcome,
                        scratch,
                        outcome.record,
                        buffer,
                    ) catch |err| return switch (err) {
                        error.Capacity => error.OutputBufferTooSmall,
                        else => err,
                    } },
                    else => unreachable,
                };
            },
        };
    }

    fn makeReceipt(
        state: *State,
        finished: *invocation.Finished,
        generation: u64,
        producer: runtime.Root,
    ) ?Checkpoint {
        const bytes = finished.checkpoint orelse return null;
        finished.checkpoint = null;
        return .{
            .allocator = state.session.allocator,
            .state = bytes,
            .producer = producer,
            .pending_digest = finished.pending_digest,
            .ticket = .{
                .issuer = state.issuer,
                .generation = generation,
                .outer_revision = outerRevision(&state.session),
                .kind = null,
            },
        };
    }

    fn issued(state: *State, kind: ?capsules.Kind) Ticket {
        return .{
            .issuer = state.issuer,
            .generation = state.generation,
            .outer_revision = outerRevision(&state.session),
            .kind = kind,
        };
    }

    fn created(state: *State) Ticket {
        return .{ .issuer = state.issuer, .generation = 0, .outer_revision = null, .kind = null };
    }

    fn names(ticket: Ticket, kind: ?capsules.Kind, state: *State) bool {
        const current = outerRevision(&state.session);
        return ticket.issuer == state.issuer and ticket.generation == state.generation and
            ticket.kind == kind and (ticket.outer_revision orelse current) == current;
    }

    pub fn drive(
        self: *Resident,
        output: std.mem.Allocator,
        control: protocol.Control,
        options: Drive,
    ) !invocation.Outcome {
        return (try self.publish(.{ .record = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
            .evidence = .held,
        })).outcome.record;
    }
    pub fn driveEncoded(
        self: *Resident,
        output: std.mem.Allocator,
        control: protocol.Control,
        options: Drive,
    ) ![]u8 {
        return (try self.publish(.{ .encoded = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
            .evidence = .held,
        })).outcome.encoded;
    }
    pub fn driveInto(
        self: *Resident,
        control: protocol.Control,
        options: Drive,
        output: []u8,
    ) ![]const u8 {
        return (try self.publish(.{ .buffer = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
            .evidence = .held,
        })).outcome.buffer;
    }

    pub fn checkpoint(self: *Resident, output: std.mem.Allocator) ![]u8 {
        var fuel: Fuel = .unbounded;
        return self.checkpointWithFuel(output, &fuel);
    }
    pub fn checkpointWithFuel(
        self: *Resident,
        output: std.mem.Allocator,
        fuel: *Fuel,
    ) ![]u8 {
        const state = try self.enter();
        defer self.leave();
        return state.session.checkpointWithFuel(output, fuel);
    }
    fn binding(session: *runtime.Session, generation: u64) !capsules.Binding {
        const driver = &session.driver;
        const selected = try drivers.runtime(driver);
        return .{
            .artifact = .{
                .digest = selected.identity(),
                .bytes = selected.encodedLength(),
            },
            .guest_revision = driver.guest_revision,
            .outer_revision = driver.revision,
            .generation = generation,
        };
    }
    pub fn producingRoot(self: *Resident) !runtime.Root {
        const state = try self.enter();
        defer self.leave();
        return state.session.producingRoot();
    }
    pub fn callFuel(self: *Resident) !Fuel {
        const state = try self.enterFor(.artifact);
        defer self.leave();
        const core = state.session.currentCore() orelse return .unbounded;
        return core.driver.callFuel();
    }
    pub fn realization(self: *Resident) Refusal!@import("execution.zig").Realization {
        const state = try self.enter();
        defer self.leave();
        return state.session.realization();
    }
    pub fn revision(self: *Resident) Refusal!u64 {
        const state = try self.enterFor(.artifact);
        defer self.leave();
        return state.session.revision();
    }
    pub const Physical = struct {
        executor: enum { base, compiled, direct },
        segments: u64 = 0,
        projections: u64 = 0,
        discarded_transitions: u64 = 0,
        conversion_bytes: u64 = 0,
        deopts: @import("../compiled/session.zig").Deopts = .{},
    };

    pub fn physical(self: *Resident) Refusal!Physical {
        const state = try self.enterFor(.physical);
        defer self.leave();
        const outer = switch (state.session.realized) {
            .core => |*core| &core.driver.outer,
            .lockstep => |pair| &pair.reference.driver.outer,
            .direct => return .{ .executor = .direct },
        };
        return switch (outer.*) {
            .base => .{ .executor = .base },
            .compiled => |*compiled| if (@TypeOf(compiled.*) != noreturn) .{
                .executor = if (compiled.fallbackSession() == null) .compiled else .base,
                .segments = compiled.segments,
                .projections = compiled.cuts,
                .discarded_transitions = compiled.discarded_transitions,
                .conversion_bytes = compiled.conversion_bytes,
                .deopts = compiled.deopts,
            } else unreachable,
        };
    }

    pub fn retainRuntime(self: *Resident) !@import("../semantic/trusted.zig").Artifact {
        const state = try self.enter();
        defer self.leave();
        return (try state.session.runtime()).clone();
    }
    pub fn runtimeBinding(self: *Resident) !capsules.Binding {
        var fuel: Fuel = .unbounded;
        return self.runtimeBindingWithFuel(&fuel);
    }
    pub fn runtimeBindingWithFuel(
        self: *Resident,
        fuel: *Fuel,
    ) !capsules.Binding {
        const state = try self.enter();
        defer self.leave();
        var access = try state.session.stageCoreWithFuel(fuel);
        errdefer access.cancel();
        const result = try binding(access.session(), state.generation);
        access.commit();
        return result;
    }
    pub fn runtimeBytes(self: *Resident, a: std.mem.Allocator) ![]u8 {
        const state = try self.enter();
        defer self.leave();
        var access = try state.session.stageCore();
        errdefer access.cancel();
        const bytes = try (try drivers.runtime(&access.session().driver)).encode(a);
        access.commit();
        return bytes;
    }
    pub fn runtimeObservation(self: *Resident, a: std.mem.Allocator) !RuntimeObservation {
        var fuel: Fuel = .unbounded;
        return self.runtimeObservationWithFuel(a, &fuel);
    }
    pub fn runtimeObservationWithFuel(
        self: *Resident,
        a: std.mem.Allocator,
        fuel: *Fuel,
    ) !RuntimeObservation {
        const state = try self.enter();
        defer self.leave();
        var access = try state.session.stageCoreWithFuel(fuel);
        errdefer access.cancel();
        const session = access.session();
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
        _ = try session.observeWithFuel(fuel);
        const observation: @import("../semantic/observe.zig").Observation =
            if (session.view) |view| view.event.value.observation else .progressed;
        const bound = try binding(session, state.generation);
        const work = session.driver.last_cut.?.guest_work;
        const bytes = try @import("../semantic/projection.zig").encode(
            @TypeOf(observation),
            a,
            observation,
        );
        if (transaction) |*active| active.commit();
        access.commit();
        return .{
            .allocator = a,
            .observation = bytes,
            .guest_work = work,
            .binding = bound,
        };
    }
    pub fn realize(
        self: *Resident,
        expected: capsules.Binding,
        target: *const @import("../semantic/trusted.zig").Artifact,
        provenance: capsules.Provenance,
        publisher: capsules.SwitchOwner,
    ) !capsules.SwitchDecision {
        var fuel: Fuel = .unbounded;
        return self.realizeWithFuel(expected, target, provenance, publisher, .{}, null, &fuel);
    }
    pub fn realizeWithFuel(
        self: *Resident,
        expected: capsules.Binding,
        target: *const @import("../semantic/trusted.zig").Artifact,
        provenance: capsules.Provenance,
        publisher: capsules.SwitchOwner,
        permits: code_types.Permits,
        plans: ?*runtime.Plans,
        fuel: *Fuel,
    ) !capsules.SwitchDecision {
        const state = try self.enter();
        defer self.leave();
        var access = try state.session.stageCoreWithFuel(fuel);
        defer access.cancel();
        const current = access.session();
        if (!std.meta.eql(expected, try binding(current, state.generation)))
            return error.StaleRuntimeBinding;
        const generation = try std.math.add(u64, state.generation, 1);
        const a = state.session.allocator;
        var candidate = try current.rehydrateWithFuel(target, permits, plans, fuel);
        errdefer candidate.deinit();
        const source = try capsules.publishWithFuel(
            a,
            &current.driver,
            .guest_cut,
            provenance,
            fuel,
        );
        errdefer a.free(source);
        const next = try capsules.publishWithFuel(
            a,
            &candidate.driver,
            .guest_cut,
            provenance,
            fuel,
        );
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
    ) error{InvalidState}!capsules.SwitchDecision {
        defer self.leave();
        if (!self.live) return error.InvalidState;
        const state = self.entryState(.ordinary);
        if (state.switching == null) return error.InvalidState;
        return settleSwitch(state, publisher);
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
                pending.candidate.setStatistics(state.session.statistics());
                pending.candidate.transitions = state.session.transitions();
                const allocator = state.session.allocator;
                state.session.deinit();
                state.session = .{
                    .allocator = allocator,
                    .realized = .{ .core = pending.candidate },
                };
                state.generation = pending.generation;
                state.switching = null;
                pending.release();
            },
        }
        return decision;
    }
    fn establishExpected(state: *State, fuel: *Fuel) !void {
        if (state.expected != null) return;
        const allocator = state.session.allocator;
        var pending = try state.session.pendingBindingWithFuel(allocator, false, fuel);
        defer pending.deinit();
        state.expected = runtime.ExpectedReply.fromRequest(pending.request);
    }
    pub fn beginAdvance(self: *Resident, control: protocol.Control, guest_quantum: u64) !void {
        var fuel: Fuel = .unbounded;
        return self.beginAdvanceWithFuel(control, guest_quantum, &fuel);
    }
    pub fn beginAdvanceWithFuel(
        self: *Resident,
        control: protocol.Control,
        guest_quantum: u64,
        fuel: *Fuel,
    ) !void {
        const state = try self.opened();
        defer self.leave();
        const attempt = state.attempt;
        const work = fuel.work;
        const segments = compiledSegments(state);
        const result = beginEntered(state, control, guest_quantum, fuel);
        const active = attempt orelse return result;
        active.compiled +|= compiledSegments(state) -% segments;
        const a = active.allocator();
        const input: anyerror!attempts.Input = if (attempts.copyControl(a, control)) |copy| .{
            .begin = .{ .control = copy, .quantum = guest_quantum },
        } else |err| err;
        result catch |err| {
            noted(active, input, fuel.work -% work, attempts.failure(a, err));
            if (!attempts.physical(err)) settle(state, active);
            return err;
        };
        noted(active, input, fuel.work -% work, .begun);
    }

    fn beginEntered(
        state: *State,
        control: protocol.Control,
        guest_quantum: u64,
        fuel: *Fuel,
    ) !void {
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        var access = try state.session.stageCoreWithFuel(fuel);
        errdefer access.cancel();
        const session = access.session();
        if (control == .reply) try establishExpected(state, fuel);
        var transaction = try session.begin();
        errdefer transaction.rollback();
        if (control == .reply) if (session.statistics) |statistics| {
            statistics.reused_expected_bindings +|= 1;
        };
        try session.submitAdvanceWithFuel(control, guest_quantum, state.expected, fuel);
        transaction.commit();
        access.commit();
        state.expected = null;
        state.generation = generation;
    }
    pub fn pump(self: *Resident, base_quantum: u64) !runtime.Session.Pump {
        var fuel = Fuel.init(base_quantum);
        return self.pumpWithFuel(&fuel);
    }
    pub fn pumpWithFuel(self: *Resident, fuel: *Fuel) !runtime.Session.Pump {
        const slice = fuel.remaining.?;
        const state = try self.opened();
        defer self.leave();
        const attempt = state.attempt;
        const work = fuel.work;
        const segments = compiledSegments(state);
        const result = pumpEntered(state, fuel);
        const active = attempt orelse return result;
        active.compiled +|= compiledSegments(state) -% segments;
        const a = active.allocator();
        const progress = result catch |err| {
            noted(active, .{ .pump = slice }, fuel.work -% work, attempts.failure(a, err));
            return err;
        };
        const observed = attempts.pumped(state.session.allocator, &progress);
        noted(active, .{ .pump = slice }, fuel.work -% work, observed);
        return progress;
    }

    fn pumpEntered(state: *State, fuel: *Fuel) !runtime.Session.Pump {
        const generation = std.math.add(u64, state.generation, 1) catch return error.InvalidState;
        var access = try state.session.stageCoreFor(.pump, fuel);
        errdefer access.cancel();
        const session = access.session();
        var transaction = try session.begin();
        errdefer transaction.rollback();
        const result = try session.pumpWithFuel(fuel);
        transaction.commit();
        access.commit();
        state.generation = generation;
        return result;
    }
    pub fn publishCapsule(
        self: *Resident,
        output: std.mem.Allocator,
        kind: capsules.Kind,
        provenance: capsules.Provenance,
    ) !CapsuleReceipt {
        var fuel: Fuel = .unbounded;
        return self.publishCapsuleWithFuel(output, kind, provenance, &fuel);
    }
    pub fn publishCapsuleWithFuel(
        self: *Resident,
        output: std.mem.Allocator,
        kind: capsules.Kind,
        provenance: capsules.Provenance,
        fuel: *Fuel,
    ) !CapsuleReceipt {
        const state = try self.enter();
        defer self.leave();
        var access = try state.session.stageCoreWithFuel(fuel);
        errdefer access.cancel();
        const bytes = try capsules.publishWithFuel(
            output,
            &access.session().driver,
            kind,
            provenance,
            fuel,
        );
        access.commit();
        return .{ .allocator = output, .capsule = bytes, .ticket = issued(state, kind) };
    }
    pub fn transferCapsule(
        self: *Resident,
        receipt: CapsuleReceipt,
        expected_kind: capsules.Kind,
    ) Refusal!void {
        return self.transfer(receipt.ticket, expected_kind);
    }
    pub fn takeCheckpoint(self: *Resident, output: std.mem.Allocator) ![]u8 {
        var fuel: Fuel = .unbounded;
        return self.takeCheckpointWithFuel(output, &fuel);
    }
    pub fn takeCheckpointWithFuel(
        self: *Resident,
        output: std.mem.Allocator,
        fuel: *Fuel,
    ) ![]u8 {
        const state = try self.enter();
        defer self.leave();
        const bytes = try state.session.checkpointWithFuel(output, fuel);
        self.retire();
        return bytes;
    }
    pub fn transferCheckpoint(self: *Resident, receipt: Checkpoint) Refusal!void {
        return self.transferRooted(receipt.ticket, receipt.producer);
    }
    pub fn transferRooted(self: *Resident, ticket: Ticket, producer: runtime.Root) Refusal!void {
        const state = try self.enter();
        defer self.leave();
        if (!std.meta.eql(producer, try state.session.producingRoot())) return error.InvalidState;
        if (!names(ticket, null, state)) return error.InvalidState;
        self.retire();
    }
    pub fn transfer(self: *Resident, ticket: ?Ticket, kind: ?capsules.Kind) Refusal!void {
        const state = try self.enter();
        defer self.leave();
        if (!names(ticket orelse created(state), kind, state)) return error.InvalidState;
        self.retire();
    }
    pub fn arm(self: *Resident, key: Key) !void {
        const state = try self.enterFor(.arm);
        defer self.leave();
        if (state.session.currentCore() == null) return error.RealizationUnsupported;
        if (state.attempt != null) return error.InvalidState;
        state.attempt = try attempts.Attempt.create(state.session.allocator, key);
    }

    pub fn adoptAttempt(self: *Resident, record: []const u8) !void {
        const state = try self.enter();
        defer self.leave();
        if (state.session.currentCore() == null) return error.RealizationUnsupported;
        if (state.attempt != null) return error.InvalidState;
        const adopted = try attempts.Attempt.adopt(state.session.allocator, record);
        bindAttempt(state, adopted);
        state.attempt = adopted;
    }

    pub fn takeRecord(self: *Resident, output: std.mem.Allocator, key: Key) !?[]u8 {
        const state = try self.enterFor(.evidence);
        defer self.leave();
        if (state.evidence) |settled| if (std.meta.eql(settled.key(), key)) {
            const bytes = switch (settled) {
                .attempt => |attempt| try attempt.seal(output, false),
                .sealed => |sealed| try output.dupe(u8, sealed.record),
            };
            dropEvidence(state);
            return bytes;
        };
        const attempt = state.attempt orelse return null;
        if (!std.meta.eql(attempt.key, key)) return null;
        if (!attempt.started) {
            state.attempt = null;
            attempt.destroy();
            return null;
        }
        const bytes = try attempt.seal(output, true);
        state.attempt = null;
        attempt.destroy();
        return bytes;
    }

    pub fn copyRecord(self: *Resident, output: std.mem.Allocator, key: Key) !?[]u8 {
        const state = try self.enterFor(.evidence);
        defer self.leave();
        if (state.evidence) |settled| if (std.meta.eql(settled.key(), key)) {
            return switch (settled) {
                .attempt => |attempt| try attempt.seal(output, false),
                .sealed => |sealed| try output.dupe(u8, sealed.record),
            };
        };
        const attempt = state.attempt orelse return null;
        if (!std.meta.eql(attempt.key, key) or !attempt.started) return null;
        return try attempt.seal(output, true);
    }

    pub fn dropRecord(self: *Resident, key: Key) Refusal!attempts.Dropped {
        const state = try self.enterUnfenced();
        defer self.leave();
        if (state.evidence) |settled| if (std.meta.eql(settled.key(), key)) return .settled;
        const attempt = state.attempt orelse return .key_mismatch;
        if (!std.meta.eql(attempt.key, key)) return .key_mismatch;
        const started = attempt.started;
        const bytes: ?u64 = if (started) attempt.measure(true) catch null else null;
        state.attempt = null;
        attempt.destroy();
        return if (started) .{ .dropped = bytes } else .unstarted;
    }

    pub fn installStart(
        self: *Resident,
        expected: ?runtime.ExpectedReply,
        reply: ?runtime.ExpectedReply,
        view: bool,
    ) !void {
        const state = try self.enter();
        defer self.leave();
        const session = state.session.currentCore() orelse return error.InvalidState;
        state.expected = expected;
        session.driver.expected_reply = reply;
        if (!view or session.view != null) return;
        var fuel = Fuel.init(std.math.maxInt(u64));
        _ = try session.observeWithFuel(&fuel);
    }

    pub fn replayState(self: *Resident, arena: std.mem.Allocator) !ReplayState {
        const state = try self.enter();
        defer self.leave();
        const session = state.session.currentCore() orelse return error.InvalidState;
        return .{
            .outer = try captureOuter(session, arena, null),
            .closed = session.driver.closed,
            .transitions = session.transitions,
            .generation = state.generation,
            .expected = state.expected,
            .reply = session.driver.expected_reply,
            .view = if (session.view) |view|
                try @import("../semantic/projection.zig").encode(
                    @import("../semantic/service.zig").Event,
                    arena,
                    view.event.value,
                )
            else
                null,
        };
    }

    pub fn restoreReplayState(
        a: std.mem.Allocator,
        prepared: *const runtime.Prepared,
        saved: ReplayState,
    ) !Resident {
        const projection = @import("../semantic/projection.zig");
        var parts = try projection.decode(capsules.Outer, a, saved.outer);
        defer parts.deinit();
        var resident = try restoreOuter(a, prepared, parts.value, saved.transitions);
        errdefer resident.discard();
        const state = resident.owner();
        const session = state.session.currentCore() orelse return error.InvalidState;
        state.generation = saved.generation;
        session.driver.closed = saved.closed;
        state.expected = saved.expected;
        session.driver.expected_reply = saved.reply;
        if (saved.view) |bytes| try session.restoreView(bytes);
        return resident;
    }

    pub fn certificationEnd(self: *Resident) !attempts.End {
        const state = try self.enter();
        defer self.leave();
        return observeEnd(state, false);
    }

    fn observeEnd(state: *State, retain: bool) !attempts.End {
        const session = state.session.currentCore() orelse return error.InvalidState;
        const driver = &session.driver;
        const outer = &driver.outer;
        if (!driver.closed) {
            const end = try outer.checkpointEnd(if (retain) state.session.allocator else null);
            std.debug.assert(state.boundary == null);
            state.boundary = end.bytes;
            return .{ .checkpoint = end.digest };
        }
        const result = try outer.observe();
        if (result != .completed) return error.InvalidState;
        return .{ .terminal = .{
            .schema = result.completed.schema,
            .result = attempts.digest(try outer.bytes(&result.completed)),
        } };
    }

    pub fn executingPair(self: *Resident) Refusal!?Pair {
        const state = try self.enterFor(.executing_pair);
        defer self.leave();
        const session = state.session.currentCore() orelse return null;
        return pairOf(&session.driver.outer);
    }

    pub fn executing(self: *Resident) Refusal!Executor {
        const state = try self.enterFor(.executing_pair);
        defer self.leave();
        return switch (state.session.realized) {
            .core => |*core| core.driver.outer.executing(),
            .lockstep, .direct => .direct,
        };
    }

    pub fn artifactIdentity(self: *Resident) ![32]u8 {
        const state = try self.enterFor(.artifact);
        defer self.leave();
        return (try state.session.runtime()).identity();
    }

    pub fn reselect(self: *Resident, permits: code_types.Permits) !void {
        const state = try self.enterFor(.reselect);
        defer self.leave();
        const session = state.session.currentCore() orelse return;
        if (state.switching == null) if (try session.adopt(permits)) |adopted| {
            session.deinit();
            session.* = adopted;
            state.dropBoundary();
        };
        const outer = &session.driver.outer;
        const code = outer.code() orelse return;
        const before = outer.executing();
        if (code_types.decide(code, permits).runner()) |runner| {
            if (runner == .compiled) outer.select(.compiled);
        } else try outer.retire();
        if (!std.meta.eql(before, outer.executing())) state.dropBoundary();
    }

    pub fn pairOf(outer: *const drivers.Outer) ?Pair {
        return outer.executing().pair();
    }

    fn bindAttempt(state: *State, attempt: *attempts.Attempt) void {
        const session = state.session.currentCore() orelse return;
        if (!std.meta.eql(attempt.pair, pairOf(&session.driver.outer))) attempt.lost = true;
    }

    fn compiledSegments(state: *State) u64 {
        const session = state.session.currentCore() orelse return 0;
        return switch (session.driver.outer) {
            .base => 0,
            .compiled => |*compiled| compiled.segments,
        };
    }

    fn opened(self: *Resident) !*State {
        const state = try self.enterFor(.opening);
        errdefer self.leave();
        const boundary = state.takeBoundary();
        defer if (boundary) |bytes| state.session.allocator.free(bytes);
        const attempt = state.attempt orelse return state;
        if (attempt.started) {
            bindAttempt(state, attempt);
            return state;
        }
        const session = state.session.currentCore() orelse return error.InvalidState;
        const keeper = attempt.startAllocator();
        attempt.start = capture(session, keeper, boundary) catch |err| start: {
            if (attempts.physical(err)) return err;
            break :start null;
        };
        attempt.artifact = try session.driver.selected.identity();
        attempt.transitions = session.transitions;
        attempt.expected = state.expected;
        attempt.reply = session.driver.expected_reply;
        attempt.view = session.view != null;
        attempt.pair = pairOf(&session.driver.outer);
        attempt.started = true;
        return state;
    }

    fn capture(
        session: *runtime.Session,
        a: std.mem.Allocator,
        boundary: ?[]const u8,
    ) ![]u8 {
        if (session.driver.closed) return error.InvalidState;
        const bytes = try captureOuter(session, a, boundary);
        if (session.statistics) |stats| {
            if (boundary != null) {
                stats.reused_start_captures +|= 1;
            } else stats.fresh_start_captures +|= 1;
        }
        return bytes;
    }

    fn captureOuter(
        session: *runtime.Session,
        a: std.mem.Allocator,
        boundary: ?[]const u8,
    ) ![]u8 {
        const driver = &session.driver;
        const scratch = session.allocator;
        if (driver.transaction_active) return error.InvalidState;
        const outer = boundary orelse try driver.outer.checkpoint(scratch);
        defer if (boundary == null) scratch.free(outer);
        if (builtin.is_test and boundary != null) {
            const fresh = try driver.outer.checkpoint(scratch);
            defer scratch.free(fresh);
            if (!std.mem.eql(u8, outer, fresh)) @panic("stale certification boundary");
        }
        return @import("../semantic/projection.zig").encode(capsules.Outer, a, .{
            .checkpoint = outer,
            .initial = driver.initial,
            .command = driver.command,
            .operation = driver.operation,
            .last_cut = driver.last_cut,
            .outer_revision = driver.revision,
            .guest_revision = driver.guest_revision,
        });
    }

    fn noted(
        attempt: *attempts.Attempt,
        input: anyerror!attempts.Input,
        work: u64,
        result: anyerror!attempts.Result,
    ) void {
        attempt.note(.{
            .input = input catch {
                attempt.lost = true;
                return;
            },
            .work = work,
            .result = result catch {
                attempt.lost = true;
                return;
            },
        });
    }

    fn settle(state: *State, attempt: *attempts.Attempt) void {
        bindAttempt(state, attempt);
        state.attempt = null;
        const retain = !builtin.is_test or !state.reuse_disabled;
        attempt.end = observeEnd(state, retain) catch missing: {
            attempt.lost = true;
            break :missing null;
        };
        dropEvidence(state);
        state.evidence = .{ .attempt = attempt };
    }

    fn dropEvidence(state: *State) void {
        const settled = state.evidence orelse return;
        settled.destroy();
        state.evidence = null;
    }

    pub fn certify(self: *Resident, segment: Segment) Error!Certificate {
        const state = try self.enter();
        defer self.leave();
        try @import("../direct/qualification.zig").checkRuntime(try state.session.runtime());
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
    pub fn close(self: *Resident) !void {
        const state = try self.enter();
        defer self.leave();
        if (!state.session.isTerminal()) return error.UnfinishedSession;
        self.retire();
    }

    pub fn release(self: *Resident) Refusal!void {
        return self.transfer(null, null);
    }

    pub fn discard(self: *Resident) void {
        const state = self.entryState(.ordinary);
        if (state.switching) |pending| {
            state.switching = null;
            pending.deinit();
        }
        self.retire();
    }
    fn retire(self: *Resident) void {
        std.debug.assert(self.live);
        const state = self.owner();
        if (state.attempt) |attempt| attempt.destroy();
        state.attempt = null;
        dropEvidence(state);
        state.dropBoundary();
        state.session.deinit();
        state.expected = null;
        self.live = false;
    }

    /// Counters are caller-owned and must outlive their attachment to this handle.
    pub fn observeCensus(self: *Resident) !void {
        const state = try self.enter();
        defer self.leave();
        try state.session.observeCensus();
    }
    pub fn encodeCensus(self: *Resident, allocator: std.mem.Allocator) ![]u8 {
        const state = try self.enter();
        defer self.leave();
        return state.session.encodeCensus(allocator);
    }
    pub fn setStatistics(self: *Resident, statistics: ?*Statistics) !void {
        const state = try self.enter();
        defer self.leave();
        state.session.setStatistics(statistics);
    }
    pub fn diagnostics(self: *Resident) Error!Diagnostics {
        const state = try self.enter();
        defer self.leave();
        const session = &state.session;
        return switch (session.realized) {
            .core => |*core| try core.driver.outer.diagnose(Diagnostics, outerDiagnostics),
            .lockstep => |pair| try pair.reference.driver.outer
                .diagnose(Diagnostics, outerDiagnostics),
            .direct => |*direct| directDiagnostics(direct),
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

test "a diverged lockstep resident is fenced until it is discarded" {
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
    resident.discard();
    try std.testing.expect(!resident.live);
}
