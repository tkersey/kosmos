// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const g = data.graph;
const protocol = data.invocation;
const core = @import("../semantic/session.zig");
const direct = @import("session.zig");
const qualification = @import("qualification.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const tenure = @import("../interpreter_v2/tenure.zig");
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
    tenure: tenure.Tenure,

    pub const Transaction = struct {
        reference: core.Session.Transaction,
        candidate: direct.Session.Transaction,
        poisoned: bool,
        tenure: tenure.Tenure,

        pub fn commit(self: *Transaction, owner: *Lockstep) void {
            const live = tenure.released(self) orelse return;
            if (!owner.tenure.advance()) return;
            live.reference.commit(&owner.reference);
            live.candidate.commit(&owner.candidate);
            tenure.retire(live);
        }
        pub fn rollback(self: *Transaction, owner: *Lockstep) void {
            const live = tenure.released(self) orelse return;
            if (!owner.tenure.advance()) return;
            live.reference.rollback(&owner.reference);
            live.candidate.rollback(&owner.candidate);
            owner.poisoned = live.poisoned;
            tenure.retire(live);
        }
    };

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
    ) Error!Lockstep {
        try qualification.check(prepared);
        return pair(
            allocator,
            core.Session.start(allocator, prepared, arguments),
            direct.Session.start(allocator, prepared, arguments),
        );
    }

    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Lockstep {
        try qualification.check(prepared);
        return pair(
            allocator,
            core.Session.restore(allocator, prepared, checkpoint_bytes),
            direct.Session.restore(allocator, prepared, checkpoint_bytes),
        );
    }

    fn pair(
        allocator: std.mem.Allocator,
        reference_result: core.Error!core.Session,
        candidate_result: direct.Error!direct.Session,
    ) Error!Lockstep {
        var result = try own(allocator, reference_result, candidate_result);
        errdefer result.deinit();
        try result.compareCut();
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
            .tenure = .issue(),
        };
    }

    pub fn deinit(self: *Lockstep) void {
        if (!self.tenure.current()) return;
        self.candidate.deinit();
        self.reference.deinit();
        self.retire();
    }

    pub fn intoReference(self: *Lockstep) Error!core.Session {
        if (!self.tenure.current()) return error.InvalidState;
        self.candidate.deinit();
        const reference = self.reference;
        self.retire();
        return reference;
    }

    fn retire(self: *Lockstep) void {
        if (!self.tenure.release()) return;
        const retired = self.tenure;
        self.* = undefined;
        self.tenure = retired;
    }

    pub fn begin(self: *Lockstep) Error!Transaction {
        if (!self.tenure.advance()) return error.InvalidState;
        var reference = try self.reference.begin();
        errdefer reference.rollback(&self.reference);
        return .{
            .reference = reference,
            .candidate = try self.candidate.begin(),
            .poisoned = self.poisoned,
            .tenure = .issue(),
        };
    }

    pub fn transitions(self: *Lockstep) usize {
        const owner = tenure.held(self) orelse return 0;
        const reference = tenure.held(&owner.reference) orelse return 0;
        return reference.transitions;
    }

    pub fn statistics(self: *Lockstep) ?*Statistics {
        const owner = tenure.held(self) orelse return null;
        const reference = tenure.held(&owner.reference) orelse return null;
        return reference.statistics;
    }

    pub fn setStatistics(self: *Lockstep, selected: ?*Statistics) void {
        if (!self.tenure.advance()) return;
        self.reference.setStatistics(selected);
    }

    pub fn isTerminal(self: *const Lockstep) bool {
        if (!self.tenure.current()) return false;
        return self.reference.isTerminal();
    }

    pub fn observe(self: *Lockstep) Error!Observation {
        try self.enter();
        return self.reference.observe();
    }

    pub fn bytes(self: *Lockstep, value: *const g.Value) Error![]const u8 {
        if (!self.tenure.advance()) return error.InvalidState;
        return self.reference.bytes(value);
    }

    pub fn terminalExit(self: *Lockstep) Error!g.Exit {
        try self.enter();
        return self.reference.terminalExit();
    }

    pub fn run(self: *Lockstep, quantum: ?u64) Error!Observation {
        try self.enter();
        return self.advanced(self.runPaired(quantum));
    }

    fn runPaired(self: *Lockstep, quantum: ?u64) Error!Observation {
        const before = try self.work();
        const reference = self.reference.run(quantum);
        const candidate = self.candidate.run(quantum);
        try self.agree(reference, candidate);
        const after = try self.work();
        if (after.reference -% before.reference != after.candidate -% before.candidate)
            return self.fail(.work, null);
        try self.compareCut();
        return self.reference.observe();
    }

    pub fn step(self: *Lockstep) Error!void {
        _ = try self.run(1);
    }

    pub fn resumeYield(self: *Lockstep) Error!void {
        try self.enter();
        return self.advanced(self.agree(
            self.reference.resumeYield(),
            self.candidate.resumeYield(),
        ));
    }

    pub fn cancel(self: *Lockstep, reason: protocol.Reason) Error!void {
        try self.enter();
        return self.advanced(self.agree(
            self.reference.cancel(reason),
            self.candidate.cancel(reason),
        ));
    }

    pub fn answer(self: *Lockstep, input: []const u8) Error!void {
        try self.enter();
        return self.advanced(self.agree(
            self.reference.answer(input),
            self.candidate.answer(input),
        ));
    }

    pub fn answerExpected(self: *Lockstep, input: []const u8, expected: ExpectedReply) Error!void {
        try self.enter();
        return self.advanced(self.agree(
            self.reference.answerExpected(input, expected),
            self.candidate.answerExpected(input, expected),
        ));
    }

    pub fn pendingRequest(self: *Lockstep, allocator: std.mem.Allocator) Error!core.Pending {
        return self.pendingBinding(allocator, true);
    }

    pub fn pendingBinding(
        self: *Lockstep,
        allocator: std.mem.Allocator,
        materialize: bool,
    ) Error!core.Pending {
        try self.enter();
        var reference_result = self.reference.pendingBinding(allocator, materialize);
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
        try self.enter();
        const reference_result = self.reference.checkpoint(allocator);
        errdefer if (reference_result) |owned| allocator.free(owned) else |_| {};
        const candidate_result = self.candidate.checkpoint(allocator);
        defer if (candidate_result) |owned| allocator.free(owned) else |_| {};
        try self.agree(reference_result, candidate_result);
        const reference = try reference_result;
        if (!std.mem.eql(u8, reference, try candidate_result)) return self.fail(.checkpoint, null);
        return reference;
    }

    const Work = struct { reference: usize, candidate: usize };

    fn work(self: *Lockstep) Error!Work {
        const reference = tenure.held(&self.reference) orelse return error.InvalidState;
        const candidate = tenure.held(&self.candidate) orelse return error.InvalidState;
        return .{ .reference = reference.transitions, .candidate = candidate.transitions };
    }

    fn enter(self: *Lockstep) Error!void {
        if (!self.tenure.advance()) return error.InvalidState;
        try self.usable();
    }

    pub fn usable(self: *const Lockstep) Error!void {
        if (!self.tenure.current()) return error.InvalidState;
        if (self.divergence != null) return error.RealizationDiverged;
        if (self.poisoned) return error.InvalidState;
    }

    pub const Sessions = struct { reference: *core.Session, candidate: *direct.Session };

    pub fn sessions(self: *Lockstep) ?Sessions {
        const owner = tenure.held(self) orelse return null;
        return .{
            .reference = tenure.held(&owner.reference) orelse return null,
            .candidate = tenure.held(&owner.candidate) orelse return null,
        };
    }

    pub fn diverged(self: *Lockstep) bool {
        const owner = tenure.held(self) orelse return false;
        return owner.divergence != null;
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

    fn compareCut(self: *Lockstep) Error!void {
        const reference = tenure.held(&self.reference) orelse return error.InvalidState;
        if (reference.driver.operation != null) return;
        const counted = reference.statistics;
        reference.setStatistics(null);
        defer reference.setStatistics(counted);
        try self.usable();
        if (self.checkpoint(self.allocator)) |saved| {
            self.allocator.free(saved);
        } else |err| switch (err) {
            error.RealizationDiverged, error.OutOfMemory, error.Capacity => return err,
            else => {},
        }
        try self.compareOutcome();
    }

    fn compareOutcome(self: *Lockstep) Error!void {
        const reference_result = self.reference.observe();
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
            var pending = try self.pendingBinding(self.allocator, false);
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

fn resourceFailure(failure: anyerror) runtime_types.ResourceError!void {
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
