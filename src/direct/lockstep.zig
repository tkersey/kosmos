// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const g = data.graph;
const protocol = data.invocation;
const Fuel = @import("../semantic/lineage_root.zig").Fuel;
const core = @import("../semantic/session.zig");
const direct = @import("session.zig");
const qualification = @import("qualification.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const Observation = runtime_types.Observation;
const ExpectedReply = runtime_types.ExpectedReply;
const Statistics = runtime_types.Statistics;

pub const Divergence = enum { rejection, work, outcome, request, checkpoint };
pub const Error = core.Error || direct.Error || runtime_types.ResourceError ||
    error{RealizationDiverged};

pub const Lockstep = struct {
    pub const ExecutionError = Error;
    allocator: std.mem.Allocator,
    reference: core.Session,
    candidate: direct.Session,
    divergence: ?Divergence = null,
    rejected: ?anyerror = null,
    poisoned: bool = false,
    compared_cuts: u64 = 0,

    pub const Transaction = struct {
        issuer: *Lockstep,
        reference: core.Session.Transaction,
        candidate: direct.Session.Transaction,
        poisoned: bool,

        pub fn commit(self: *Transaction) void {
            self.reference.commit();
            self.candidate.commit();
            self.* = undefined;
        }
        pub fn rollback(self: *Transaction) void {
            self.reference.rollback();
            self.candidate.rollback();
            self.issuer.poisoned = self.poisoned;
            self.* = undefined;
        }
    };

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
    ) Error!Lockstep {
        var fuel: Fuel = .unbounded;
        return startWithFuel(allocator, prepared, arguments, &fuel);
    }

    pub fn startWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
        fuel: *Fuel,
    ) Error!Lockstep {
        try qualification.check(prepared);
        return pair(
            allocator,
            core.Session.startWithFuel(allocator, &prepared.baseReference(), arguments, fuel),
            direct.Session.start(allocator, prepared, arguments),
            fuel,
        );
    }

    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Lockstep {
        var fuel: Fuel = .unbounded;
        return restoreWithFuel(
            allocator,
            prepared,
            checkpoint_bytes,
            @import("../semantic/lineage_root.zig").packaged(),
            &fuel,
        );
    }

    pub fn restoreWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        checkpoint_bytes: []const u8,
        root: core.Root,
        fuel: *Fuel,
    ) Error!Lockstep {
        try qualification.check(prepared);
        return pair(
            allocator,
            core.Session.restoreWithFuel(
                allocator,
                &prepared.baseReference(),
                checkpoint_bytes,
                root,
                fuel,
            ),
            direct.Session.restore(allocator, prepared, checkpoint_bytes),
            fuel,
        );
    }

    fn pair(
        allocator: std.mem.Allocator,
        reference_result: core.Error!core.Session,
        candidate_result: direct.Error!direct.Session,
        fuel: *Fuel,
    ) Error!Lockstep {
        var result = try own(allocator, reference_result, candidate_result);
        errdefer result.deinit();
        try result.compareCut(fuel);
        return result;
    }

    fn own(
        allocator: std.mem.Allocator,
        reference_result: core.Error!core.Session,
        candidate_result: direct.Error!direct.Session,
    ) Error!Lockstep {
        var candidate = candidate_result catch |candidate_error| {
            var reference = reference_result catch |reference_error| {
                try resourceFailure(reference_error);
                try resourceFailure(candidate_error);
                if (sameError(reference_error, candidate_error)) return reference_error;
                return error.RealizationDiverged;
            };
            reference.deinit();
            try resourceFailure(candidate_error);
            return error.RealizationDiverged;
        };
        const reference = reference_result catch |reference_error| {
            candidate.deinit();
            try resourceFailure(reference_error);
            return error.RealizationDiverged;
        };
        return .{
            .allocator = allocator,
            .reference = reference,
            .candidate = candidate,
        };
    }

    pub fn deinit(self: *Lockstep) void {
        self.candidate.deinit();
        self.reference.deinit();
        self.* = undefined;
    }

    pub fn intoReference(self: *Lockstep) core.Session {
        self.candidate.deinit();
        const reference = self.reference;
        self.* = undefined;
        return reference;
    }

    pub fn begin(self: *Lockstep) Error!Transaction {
        var reference = try self.reference.begin();
        errdefer reference.rollback();
        return .{
            .issuer = self,
            .reference = reference,
            .candidate = try self.candidate.begin(),
            .poisoned = self.poisoned,
        };
    }

    pub fn transitions(self: *Lockstep) u64 {
        return self.reference.transitions;
    }

    pub fn statistics(self: *Lockstep) ?*Statistics {
        return self.reference.statistics;
    }

    pub fn setStatistics(self: *Lockstep, selected: ?*Statistics) void {
        self.reference.setStatistics(selected);
    }

    pub fn isTerminal(self: *const Lockstep) bool {
        return self.reference.isTerminal();
    }

    pub fn observe(self: *Lockstep) Error!Observation {
        var fuel: Fuel = .unbounded;
        return self.observeWithFuel(&fuel);
    }

    pub fn observeWithFuel(
        self: *Lockstep,
        fuel: *Fuel,
    ) Error!Observation {
        try self.usable();
        return self.reference.observeWithFuel(fuel);
    }

    pub fn bytes(self: *Lockstep, value: *const g.Value) Error![]const u8 {
        return self.reference.bytes(value);
    }

    pub fn terminalExit(self: *Lockstep) Error!g.Exit {
        var fuel: Fuel = .unbounded;
        return self.terminalExitWithFuel(&fuel);
    }

    pub fn terminalExitWithFuel(
        self: *Lockstep,
        fuel: *Fuel,
    ) Error!g.Exit {
        try self.usable();
        return self.reference.terminalExitWithFuel(fuel);
    }

    pub fn run(self: *Lockstep, quantum: ?u64) Error!Observation {
        var fuel: Fuel = .unbounded;
        return self.runWithFuel(quantum, &fuel);
    }

    pub fn runWithFuel(
        self: *Lockstep,
        quantum: ?u64,
        fuel: *Fuel,
    ) Error!Observation {
        try self.usable();
        var transaction: ?Transaction = if (fuel.bounded() and
            !self.reference.driver.transaction_active) try self.begin() else null;
        errdefer if (transaction) |*active| active.rollback();
        const observed = try self.advanced(self.runPaired(quantum, fuel));
        if (transaction) |*active| active.commit();
        return observed;
    }

    fn runPaired(self: *Lockstep, quantum: ?u64, fuel: *Fuel) Error!Observation {
        const before = self.work();
        const reference = self.reference.runWithFuel(quantum, fuel);
        if (reference) |_| {} else |err| if (err == error.BaseAllowanceExhausted) return err;
        const candidate = self.candidate.run(quantum);
        try self.agree(reference, candidate);
        const after = self.work();
        if (after.reference -% before.reference != after.candidate -% before.candidate)
            return self.fail(.work, null);
        try self.compareCut(fuel);
        return self.reference.observeWithFuel(fuel);
    }

    pub fn step(self: *Lockstep) Error!void {
        _ = try self.run(1);
    }

    pub fn resumeYield(self: *Lockstep) Error!void {
        var fuel: Fuel = .unbounded;
        return self.resumeYieldWithFuel(&fuel);
    }

    pub fn resumeYieldWithFuel(
        self: *Lockstep,
        fuel: *Fuel,
    ) Error!void {
        try self.usable();
        const reference = self.reference.resumeYieldWithFuel(fuel);
        if (reference) |_| {} else |err| if (err == error.BaseAllowanceExhausted) return err;
        return self.advanced(self.agree(reference, self.candidate.resumeYield()));
    }

    pub fn cancel(self: *Lockstep, reason: protocol.Reason) Error!void {
        var fuel: Fuel = .unbounded;
        return self.cancelWithFuel(reason, &fuel);
    }

    pub fn cancelWithFuel(
        self: *Lockstep,
        reason: protocol.Reason,
        fuel: *Fuel,
    ) Error!void {
        try self.usable();
        const reference = self.reference.cancelWithFuel(reason, fuel);
        if (reference) |_| {} else |err| if (err == error.BaseAllowanceExhausted) return err;
        return self.advanced(self.agree(reference, self.candidate.cancel(reason)));
    }

    pub fn answer(self: *Lockstep, input: []const u8) Error!void {
        var fuel: Fuel = .unbounded;
        return self.answerWithFuel(input, &fuel);
    }

    pub fn answerWithFuel(
        self: *Lockstep,
        input: []const u8,
        fuel: *Fuel,
    ) Error!void {
        try self.usable();
        const reference = self.reference.answerWithFuel(input, fuel);
        if (reference) |_| {} else |err| if (err == error.BaseAllowanceExhausted) return err;
        return self.advanced(self.agree(reference, self.candidate.answer(input)));
    }

    pub fn answerExpected(self: *Lockstep, input: []const u8, expected: ExpectedReply) Error!void {
        var fuel: Fuel = .unbounded;
        return self.answerExpectedWithFuel(input, expected, &fuel);
    }

    pub fn answerExpectedWithFuel(
        self: *Lockstep,
        input: []const u8,
        expected: ExpectedReply,
        fuel: *Fuel,
    ) Error!void {
        try self.usable();
        const reference = self.reference.answerExpectedWithFuel(input, expected, fuel);
        if (reference) |_| {} else |err| if (err == error.BaseAllowanceExhausted) return err;
        return self.advanced(self.agree(reference, self.candidate.answerExpected(input, expected)));
    }

    pub fn pendingRequest(self: *Lockstep, allocator: std.mem.Allocator) Error!core.Pending {
        return self.pendingBinding(allocator, true);
    }

    pub fn pendingBinding(
        self: *Lockstep,
        allocator: std.mem.Allocator,
        materialize: bool,
    ) Error!core.Pending {
        var fuel: Fuel = .unbounded;
        return self.pendingBindingWithFuel(allocator, materialize, &fuel);
    }

    pub fn pendingBindingWithFuel(
        self: *Lockstep,
        allocator: std.mem.Allocator,
        materialize: bool,
        fuel: *Fuel,
    ) Error!core.Pending {
        try self.usable();
        var reference_result = self.reference.pendingBindingWithFuel(allocator, materialize, fuel);
        errdefer if (reference_result) |*owned| owned.deinit() else |_| {};
        var candidate_result = self.candidate.pendingBinding(allocator, materialize);
        defer if (candidate_result) |*owned| owned.deinit() else |_| {};
        try self.agree(reference_result, candidate_result);
        const reference = try reference_result;
        const candidate = try candidate_result;
        if (!std.mem.eql(u8, reference.state, candidate.state) or
            !try sameRequest(allocator, reference.request, candidate.request))
            return self.fail(.request, null);
        return reference;
    }

    pub fn checkpoint(self: *Lockstep, allocator: std.mem.Allocator) Error![]u8 {
        var fuel: Fuel = .unbounded;
        return self.checkpointWithFuel(allocator, &fuel);
    }

    pub fn checkpointWithFuel(
        self: *Lockstep,
        allocator: std.mem.Allocator,
        fuel: *Fuel,
    ) Error![]u8 {
        try self.usable();
        const reference_result = self.reference.checkpointWithFuel(allocator, fuel);
        errdefer if (reference_result) |owned| allocator.free(owned) else |_| {};
        const candidate_result = self.candidate.checkpoint(allocator);
        defer if (candidate_result) |owned| allocator.free(owned) else |_| {};
        try self.agree(reference_result, candidate_result);
        const reference = try reference_result;
        if (!std.mem.eql(u8, reference, try candidate_result)) return self.fail(.checkpoint, null);
        return reference;
    }

    const Work = struct { reference: u64, candidate: u64 };

    fn work(self: *const Lockstep) Work {
        return .{
            .reference = self.reference.transitions,
            .candidate = self.candidate.transitions,
        };
    }

    pub fn usable(self: *const Lockstep) Error!void {
        if (self.divergence != null) return error.RealizationDiverged;
        if (self.poisoned) return error.InvalidState;
    }

    pub fn diverged(self: *Lockstep) bool {
        return self.divergence != null;
    }

    fn advanced(self: *Lockstep, result: anytype) @TypeOf(result) {
        if (result) |_| {} else |failure| {
            if (runtime_types.resourceFailure(failure) != null) self.poisoned = true;
        }
        return result;
    }

    fn fail(self: *Lockstep, divergence: Divergence, rejected: ?anyerror) Error {
        if (self.divergence == null) {
            self.divergence = divergence;
            self.rejected = rejected;
        }
        return error.RealizationDiverged;
    }

    fn agree(self: *Lockstep, reference: anytype, candidate: anytype) Error!void {
        const reference_error: ?anyerror = if (reference) |_| null else |err| err;
        const candidate_error: ?anyerror = if (candidate) |_| null else |err| err;
        if (reference_error) |failure| try resourceFailure(failure);
        if (candidate_error) |failure| try resourceFailure(failure);
        if (reference_error == null and candidate_error == null) return;
        if (reference_error != null and candidate_error != null and
            sameError(reference_error.?, candidate_error.?))
        {
            _ = try reference;
            unreachable;
        }
        return self.fail(.rejection, candidate_error);
    }

    fn compareCut(self: *Lockstep, fuel: *Fuel) Error!void {
        const reference = &self.reference;
        if (reference.driver.operation != null) return;
        const counted = reference.statistics;
        reference.setStatistics(null);
        defer reference.setStatistics(counted);
        try self.usable();
        if (self.checkpointWithFuel(self.allocator, fuel)) |saved| {
            self.allocator.free(saved);
        } else |err| switch (err) {
            error.RealizationDiverged,
            error.OutOfMemory,
            error.Capacity,
            error.BaseAllowanceExhausted,
            => return err,
            else => {},
        }
        try self.compareOutcome(fuel);
        self.compared_cuts +|= 1;
    }

    fn compareOutcome(self: *Lockstep, fuel: *Fuel) Error!void {
        const reference_result = self.reference.observeWithFuel(fuel);
        const candidate_result = self.candidate.observe();
        try self.agree(reference_result, candidate_result);
        const reference = try reference_result;
        const candidate = try candidate_result;
        if (std.meta.activeTag(reference) != std.meta.activeTag(candidate))
            return self.fail(.outcome, null);
        const same = switch (reference) {
            .progressed, .yielded => true,
            .requested => |request| request.effect == candidate.requested.effect and
                try self.sameValue(&request.payload, &candidate.requested.payload),
            .completed => |*value| try self.sameValue(value, &candidate.completed),
            .failed => |*value| try self.sameValue(value, &candidate.failed),
            .cancelled => |reason| sameReason(reason, candidate.cancelled),
        };
        if (!same) return self.fail(.outcome, null);
        if (reference == .requested) {
            var pending = try self.pendingBindingWithFuel(self.allocator, false, fuel);
            pending.deinit();
        }
    }

    fn sameValue(self: *Lockstep, reference: *const g.Value, candidate: *const g.Value) Error!bool {
        const reference_bytes = self.reference.bytes(reference);
        const candidate_bytes = self.candidate.bytes(candidate);
        try self.agree(reference_bytes, candidate_bytes);
        return std.mem.eql(u8, try reference_bytes, try candidate_bytes);
    }
};

const ResourceError = runtime_types.ResourceError || error{BaseAllowanceExhausted};

fn resourceFailure(failure: anyerror) ResourceError!void {
    if (failure == error.BaseAllowanceExhausted) return error.BaseAllowanceExhausted;
    if (runtime_types.resourceFailure(failure)) |resource| return resource;
}

fn sameError(left: anyerror, right: anyerror) bool {
    return std.mem.eql(u8, @errorName(left), @errorName(right));
}

fn sameReason(left: protocol.Reason, right: protocol.Reason) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .text => |text| std.mem.eql(u8, text, right.text),
        .bytes => |content| std.mem.eql(u8, content, right.bytes),
    };
}

fn sameRequest(
    allocator: std.mem.Allocator,
    left: protocol.Request,
    right: protocol.Request,
) Error!bool {
    const left_bytes = try protocol.encodeOwned(protocol.Request, allocator, left);
    defer allocator.free(left_bytes);
    const right_bytes = try protocol.encodeOwned(protocol.Request, allocator, right);
    defer allocator.free(right_bytes);
    return std.mem.eql(u8, left_bytes, right_bytes);
}
