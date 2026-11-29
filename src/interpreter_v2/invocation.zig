// Copyright (c) 2026 World contributors. MIT license.
//! Fresh current-format invocation through the same stable Session evaluator.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const heap = @import("store.zig");
const runtime = @import("../semantic/session.zig");
const execution = @import("execution.zig");
const runtime_types = @import("runtime_types.zig");
const Fuel = @import("../semantic/lineage_root.zig").Fuel;
const Execution = execution.Execution;
pub const Realization = runtime_types.Realization;
pub const Error = execution.Error;
pub const Outcome = struct {
    arena: std.heap.ArenaAllocator,
    record: protocol.Outcome,
    pub fn deinit(self: *Outcome) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Own all mutable caller bytes before trust checks or execution.
pub fn invoke(allocator: std.mem.Allocator, input: protocol.Input) Error!Outcome {
    return invokeSelected(allocator, input, runtime_types.default_realization);
}

pub fn invokeSelected(
    allocator: std.mem.Allocator,
    input: protocol.Input,
    realization: Realization,
) Error!Outcome {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const owned = try heap.duplicate(protocol.Input, arena.allocator(), input);
    return execute(allocator, owned, realization);
}

fn execute(
    allocator: std.mem.Allocator,
    input: protocol.Input,
    realization: Realization,
) Error!Outcome {
    try protocol.validate(protocol.Input, allocator, input);
    var prepared = try runtime.Prepared.initRealization(allocator, input.image, realization);
    defer prepared.deinit();
    return invokePrepared(allocator, &prepared, input.instance, input.control, input.quantum);
}

/// Run one fresh invocation of an instance on a preparation the caller keeps.
pub fn invokePrepared(
    allocator: std.mem.Allocator,
    prepared: *const runtime.Prepared,
    instance: protocol.Instance,
    control: protocol.Control,
    quantum: ?u64,
) Error!Outcome {
    return invokeObserved(allocator, prepared, instance, control, quantum, {});
}

fn invokeObserved(
    allocator: std.mem.Allocator,
    prepared: *const runtime.Prepared,
    instance: protocol.Instance,
    control: protocol.Control,
    quantum: ?u64,
    probe: anytype,
) Error!Outcome {
    var session = switch (instance) {
        .initial_args => |args| try Execution.start(allocator, prepared, args),
        .state => |state| try Execution.restore(allocator, prepared, state),
    };
    defer session.deinit();
    if (@TypeOf(probe) != void) try probe.started(&session, prepared);
    _ = try advance(&session, control, quantum);
    if (@TypeOf(probe) != void) probe.advanced(&session);
    return finish(allocator, &session, true);
}

pub fn advance(
    session: anytype,
    control: protocol.Control,
    quantum: ?u64,
) Error!runtime.Observation {
    var fuel: Fuel = .unbounded;
    return advanceWithFuel(session, control, quantum, &fuel);
}

pub fn advanceWithFuel(
    session: anytype,
    control: protocol.Control,
    quantum: ?u64,
    fuel: *Fuel,
) Error!runtime.Observation {
    var transaction = try session.beginFueled(fuel);
    errdefer if (transaction) |*active| active.rollback();
    switch (control) {
        .none => {},
        .reply => |bytes| try session.answerWithFuel(bytes, fuel),
        .resume_yield => try session.resumeYieldWithFuel(fuel),
        .cancel => |reason| try session.cancelWithFuel(reason, fuel),
    }
    const observed = try session.runWithFuel(quantum, fuel);
    if (transaction) |*active| active.commit();
    return observed;
}

pub fn finish(
    allocator: std.mem.Allocator,
    session: anytype,
    checkpoint: bool,
) Error!Outcome {
    return finishObserved(allocator, session, checkpoint, null);
}

/// Observe the identity already constructed for publication. This exports no
/// validation authority and does not retain any output/checkpoint backing.
pub fn finishObserved(
    allocator: std.mem.Allocator,
    session: anytype,
    checkpoint: bool,
    binding: ?*?runtime.ExpectedReply,
) Error!Outcome {
    return (try finishPublication(
        allocator,
        session,
        if (checkpoint) .inline_state else .none,
        binding,
    )).outcome;
}

pub const CheckpointMode = enum { none, inline_state, receipt };
pub const Finished = struct {
    outcome: Outcome,
    checkpoint: ?[]u8 = null,
    pending_digest: ?[32]u8 = null,
};

/// Sidecar bytes use the Session allocator, independently of the output arena.
/// The caller must admit both before committing its resident transaction.
pub fn finishPublication(
    allocator: std.mem.Allocator,
    session: anytype,
    mode: CheckpointMode,
    binding: ?*?runtime.ExpectedReply,
) Error!Finished {
    var fuel: Fuel = .unbounded;
    return finishPublicationWithFuel(allocator, session, mode, binding, &fuel);
}

pub fn finishPublicationWithFuel(
    allocator: std.mem.Allocator,
    session: anytype,
    mode: CheckpointMode,
    binding: ?*?runtime.ExpectedReply,
    fuel: *Fuel,
) Error!Finished {
    var transaction = try session.beginFueled(fuel);
    errdefer if (transaction) |*active| active.rollback();
    const finished = try publication(allocator, session, mode, binding, fuel);
    if (transaction) |*active| active.commit();
    return finished;
}

fn publication(
    allocator: std.mem.Allocator,
    session: anytype,
    mode: CheckpointMode,
    binding: ?*?runtime.ExpectedReply,
    fuel: *Fuel,
) Error!Finished {
    const observation = try session.observeWithFuel(fuel);
    if (binding) |output| output.* = null;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var sidecar: ?[]u8 = null;
    errdefer if (sidecar) |bytes| session.allocator.free(bytes);
    var pending_digest: ?[32]u8 = null;
    if (mode == .receipt and observation != .requested) sidecar = try session.checkpointWithFuel(
        session.allocator,
        fuel,
    );
    const inline_state = mode == .inline_state;
    const result: protocol.Outcome = switch (observation) {
        .progressed => .{
            .progressed = if (inline_state) try session.checkpointWithFuel(a, fuel) else null,
        },
        .yielded => .{
            .yielded = if (inline_state) try session.checkpointWithFuel(a, fuel) else null,
        },
        .requested => blk: {
            const pending_allocator = if (mode == .inline_state) a else session.allocator;
            var pending = try session.pendingBindingWithFuel(
                pending_allocator,
                mode != .none,
                fuel,
            );
            defer pending.deinit();
            if (binding) |output| output.* = runtime.ExpectedReply.fromRequest(pending.request);
            pending_digest = pending.request.binding.pending_state_digest;
            const request = try protocol.encodeOwned(protocol.Request, a, pending.request);
            const state: ?[]const u8 = if (mode == .inline_state) pending.state else null;
            if (mode == .receipt) sidecar = pending.state;
            if (mode != .none) pending.state = &.{}; // ownership moved to arena/sidecar
            break :blk .{ .requested = .{ .state = state, .request = request } };
        },
        .completed => |value| .{ .completed = try a.dupe(u8, try session.bytes(&value)) },
        .failed => |value| .{ .failed = .{
            .value = try a.dupe(u8, try session.bytes(&value)),
            .cleanup_failures = try failures(a, session, fuel),
            .cancellation = if ((try session.terminalExitWithFuel(fuel)).cancellation) |reason|
                try heap.duplicate(protocol.Reason, a, reason)
            else
                null,
        } },
        .cancelled => |reason| .{ .cancelled = .{
            .reason = try heap.duplicate(protocol.Reason, a, reason),
            .cleanup_failures = try failures(a, session, fuel),
        } },
    };
    return .{
        .outcome = .{ .arena = arena, .record = result },
        .checkpoint = sidecar,
        .pending_digest = pending_digest,
    };
}

fn failures(allocator: std.mem.Allocator, session: anytype, fuel: *Fuel) Error![]const u8 {
    const values = (try session.terminalExitWithFuel(fuel)).cleanup_failures;
    var measure: data.wire.Writer = .{};
    try measure.natural(values.len);
    for (values) |value| try measure.bytes(try session.bytes(&value));
    const bytes = try allocator.alloc(u8, measure.position);
    errdefer allocator.free(bytes);
    var writer: data.wire.Writer = .{ .output = bytes };
    try writer.natural(values.len);
    for (values) |value| try writer.bytes(try session.bytes(&value));
    return bytes;
}

/// No output is returned on operational failure; the original input is reusable.
pub fn invokeBytes(allocator: std.mem.Allocator, input: []const u8) Error![]u8 {
    return invokeBytesWith(allocator, allocator, input);
}

pub fn invokeBytesWith(
    allocator: std.mem.Allocator,
    output: std.mem.Allocator,
    input: []const u8,
) Error![]u8 {
    return invokeBytesSelected(allocator, output, input, runtime_types.default_realization);
}

pub fn invokeBytesSelected(
    allocator: std.mem.Allocator,
    output: std.mem.Allocator,
    input: []const u8,
    realization: Realization,
) Error![]u8 {
    var decoded = try protocol.decode(protocol.Input, allocator, input);
    defer decoded.deinit();
    var result = try execute(allocator, decoded.value, realization);
    defer result.deinit();
    return protocol.encodeOwned(protocol.Outcome, output, result.record);
}

pub fn invokePackaged(
    allocator: std.mem.Allocator,
    output: std.mem.Allocator,
    input: []const u8,
    selected: Realization,
    probe: anytype,
) Error![]u8 {
    var decoded = try protocol.decode(protocol.Input, allocator, input);
    defer decoded.deinit();
    const command = decoded.value;
    try protocol.validate(protocol.Input, allocator, command);
    var prepared = try runtime.Prepared.initRealization(allocator, command.image, .core);
    defer prepared.deinit();
    const base = packagedReference(&prepared, selected);
    var result = try invokeObserved(
        allocator,
        &base,
        command.instance,
        command.control,
        command.quantum,
        probe,
    );
    defer result.deinit();
    return protocol.encodeOwned(protocol.Outcome, output, result.record);
}

pub fn packagedReference(
    prepared: *const runtime.Prepared,
    selected: Realization,
) runtime.Prepared {
    const qualification = @import("../direct/qualification.zig");
    var reference = prepared.baseReference();
    reference.realization = .core;
    if (selected == .core) return reference;
    qualification.check(prepared) catch return reference;
    reference.realization = selected;
    return reference;
}

/// The completed invocation is private until all output checks pass. Input and
/// output may overlap because decode owns the complete command before execution.
pub fn invokeInto(allocator: std.mem.Allocator, input: []const u8, output: []u8) Error![]const u8 {
    var decoded = try protocol.decode(protocol.Input, allocator, input);
    defer decoded.deinit();
    var result = try execute(allocator, decoded.value, runtime_types.default_realization);
    defer result.deinit();
    return protocol.encode(protocol.Outcome, allocator, result.record, output);
}
