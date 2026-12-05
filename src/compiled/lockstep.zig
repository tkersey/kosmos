// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const g = data.graph;
const protocol = data.invocation;
const core = @import("../semantic/session.zig");
const direct = @import("../direct/session.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const Observation = runtime_types.Observation;

pub const Native = struct {
    segments: u64 = 0,
    deopts: u64 = 0,

    pub fn add(self: *Native, other: Native) void {
        self.segments += other.segments;
        self.deopts += other.deopts;
    }

    pub fn complete(self: Native) bool {
        return self.segments != 0 and self.deopts == 0;
    }
};

pub const Divergence = enum { rejection, work, outer, outcome, request, checkpoint };

pub const Prepared = struct {
    reference: *const core.Prepared,
    compiled: *const core.Prepared,
};

pub const Triple = struct {
    allocator: std.mem.Allocator,
    reference: core.Session,
    candidate: core.Session,
    oracle: direct.Session,
    divergence: ?Divergence = null,

    poisoned: bool = false,

    pub const Transaction = struct {
        issuer: *Triple,
        reference: core.Session.Transaction,
        candidate: core.Session.Transaction,
        oracle: direct.Session.Transaction,

        pub fn commit(self: *Transaction) void {
            self.oracle.commit();
            self.candidate.commit();
            self.reference.commit();
            self.* = undefined;
        }

        pub fn rollback(self: *Transaction) void {
            self.oracle.rollback();
            self.candidate.rollback();
            self.reference.rollback();
            self.issuer.poisoned = false;
            self.* = undefined;
        }
    };

    pub fn begin(self: *Triple) !Transaction {
        try self.usable();
        var reference = try self.reference.begin();
        errdefer reference.rollback();
        var candidate = try self.candidate.begin();
        errdefer candidate.rollback();
        return .{
            .issuer = self,
            .reference = reference,
            .candidate = candidate,
            .oracle = try self.oracle.begin(),
        };
    }

    pub fn start(a: std.mem.Allocator, prepared: Prepared, arguments: []const u8) !Triple {
        return acquire(a, prepared, arguments, .start);
    }

    pub fn restore(a: std.mem.Allocator, prepared: Prepared, checkpoint_bytes: []const u8) !Triple {
        return acquire(a, prepared, checkpoint_bytes, .restore);
    }

    fn acquire(
        a: std.mem.Allocator,
        prepared: Prepared,
        bytes: []const u8,
        comptime entrance: enum { start, restore },
    ) !Triple {
        const open = @field(core.Session, @tagName(entrance));
        const base = prepared.reference.baseReference();
        var result = try own(
            a,
            open(a, &base, bytes),
            open(a, prepared.compiled, bytes),
            @field(direct.Session, @tagName(entrance))(a, prepared.reference, bytes),
        );
        errdefer result.deinit();
        try result.compareCut();
        return result;
    }

    fn own(
        a: std.mem.Allocator,
        left: core.Error!core.Session,
        right: core.Error!core.Session,
        independent: direct.Error!direct.Session,
    ) !Triple {
        var reference = left;
        errdefer if (reference) |*owned| owned.deinit() else |_| {};
        var candidate = right;
        errdefer if (candidate) |*owned| owned.deinit() else |_| {};
        var oracle = independent;
        errdefer if (oracle) |*owned| owned.deinit() else |_| {};
        try agreement(reference, candidate, oracle);
        return .{
            .allocator = a,
            .reference = try reference,
            .candidate = try candidate,
            .oracle = try oracle,
        };
    }

    pub fn native(self: *const Triple) Native {
        return switch (self.candidate.driver.outer) {
            .base => .{},
            .compiled => |*session| .{
                .segments = session.segments,
                .deopts = session.deopts.fuel + session.deopts.depth + session.deopts.allocation +
                    session.deopts.blocked + @intFromBool(session.phase == .fallback),
            },
        };
    }

    pub fn deinit(self: *Triple) void {
        self.oracle.deinit();
        self.candidate.deinit();
        self.reference.deinit();
        self.* = undefined;
    }

    fn fail(self: *Triple, divergence: Divergence) error{CompiledDiverged} {
        if (self.divergence == null) self.divergence = divergence;
        return error.CompiledDiverged;
    }

    fn usable(self: *const Triple) !void {
        if (self.divergence != null) return error.CompiledDiverged;
        if (self.poisoned) return error.InvalidState;
    }

    fn agree(self: *Triple, reference: anytype, candidate: anytype, oracle: anytype) !void {
        agreement(reference, candidate, oracle) catch |err| {
            if (err == error.CompiledDiverged) return self.fail(.rejection);
            return err;
        };
    }

    fn agreement(reference: anytype, candidate: anytype, oracle: anytype) !void {
        const errors = [_]?anyerror{ failure(reference), failure(candidate), failure(oracle) };
        for (errors) |item| if (item) |err| {
            if (runtime_types.resourceFailure(err)) |resource| return resource;
        };
        for (errors[1..]) |item| if (item != errors[0]) return error.CompiledDiverged;
        if (errors[0]) |err| return err;
    }

    fn failure(result: anytype) ?anyerror {
        return if (result) |_| null else |err| err;
    }

    fn advanced(self: *Triple, result: anytype) @TypeOf(result) {
        return result catch |err| {
            if (runtime_types.resourceFailure(err) != null) self.poisoned = true;
            return err;
        };
    }

    pub fn run(self: *Triple, quantum: ?u64) !Observation {
        try self.usable();
        return self.advanced(self.runCompared(quantum));
    }

    fn runCompared(self: *Triple, quantum: ?u64) !Observation {
        const reference = self.reference.run(quantum);
        const candidate = self.candidate.run(quantum);
        const oracle = self.oracle.run(quantum);
        try self.agree(reference, candidate, oracle);
        _ = try reference;
        try self.compareCut();
        return self.reference.observe();
    }

    pub fn resumeYield(self: *Triple) !void {
        try self.usable();
        return self.advanced(self.agreed(
            self.reference.resumeYield(),
            self.candidate.resumeYield(),
            self.oracle.resumeYield(),
        ));
    }

    pub fn cancel(self: *Triple, reason: protocol.Reason) !void {
        try self.usable();
        return self.advanced(self.agreed(
            self.reference.cancel(reason),
            self.candidate.cancel(reason),
            self.oracle.cancel(reason),
        ));
    }

    pub fn answer(self: *Triple, input: []const u8) !void {
        try self.usable();
        return self.advanced(self.agreed(
            self.reference.answer(input),
            self.candidate.answer(input),
            self.oracle.answer(input),
        ));
    }

    fn agreed(self: *Triple, reference: anytype, candidate: anytype, oracle: anytype) !void {
        try self.agree(reference, candidate, oracle);
        try reference;
        try self.compareCut();
    }

    pub fn pendingRequest(self: *Triple, a: std.mem.Allocator) !core.Pending {
        return self.pendingBinding(a, true);
    }

    fn pendingBinding(self: *Triple, a: std.mem.Allocator, materialize: bool) !core.Pending {
        try self.usable();
        var reference_result = self.reference.pendingBinding(a, materialize);
        errdefer if (reference_result) |*owned| owned.deinit() else |_| {};
        var candidate_result = self.candidate.pendingBinding(a, materialize);
        defer if (candidate_result) |*owned| owned.deinit() else |_| {};
        var oracle_result = self.oracle.pendingBinding(a, materialize);
        defer if (oracle_result) |*owned| owned.deinit() else |_| {};
        try self.agree(reference_result, candidate_result, oracle_result);
        const reference = try reference_result;
        const candidate = try candidate_result;
        const oracle = try oracle_result;
        for ([2]*const core.Pending{ &candidate, &oracle }) |other| {
            if (!std.mem.eql(u8, reference.state, other.state) or
                !try sameRequest(a, reference.request, other.request))
                return self.fail(.request);
        }
        return reference;
    }

    pub fn checkpoint(self: *Triple, a: std.mem.Allocator) ![]u8 {
        try self.usable();
        const reference_result = self.reference.checkpoint(a);
        errdefer if (reference_result) |bytes| a.free(bytes) else |_| {};
        const candidate_result = self.candidate.checkpoint(a);
        defer if (candidate_result) |bytes| a.free(bytes) else |_| {};
        const oracle_result = self.oracle.checkpoint(a);
        defer if (oracle_result) |bytes| a.free(bytes) else |_| {};
        try self.agree(reference_result, candidate_result, oracle_result);
        const reference = try reference_result;
        const candidate = try candidate_result;
        const oracle = try oracle_result;
        if (!std.mem.eql(u8, reference, candidate) or !std.mem.eql(u8, reference, oracle))
            return self.fail(.checkpoint);
        return reference;
    }

    fn compareCut(self: *Triple) !void {
        if (self.reference.transitions != self.candidate.transitions or
            self.reference.transitions != self.oracle.transitions) return self.fail(.work);
        try self.compareOuter();
        if (self.reference.driver.operation != null) return;
        if (self.checkpoint(self.allocator)) |bytes| {
            self.allocator.free(bytes);
        } else |err| switch (err) {
            error.CompiledDiverged, error.OutOfMemory, error.Capacity => return err,
            else => {},
        }
        try self.compareOutcome();
    }

    fn compareOuter(self: *Triple) !void {
        const reference = &self.reference.driver.outer;
        const candidate = &self.candidate.driver.outer;
        if (reference.transitions() != candidate.transitions()) return self.fail(.outer);
        const left = reference.checkpoint(self.allocator);
        defer if (left) |bytes| self.allocator.free(bytes) else |_| {};
        const right = candidate.checkpoint(self.allocator);
        defer if (right) |bytes| self.allocator.free(bytes) else |_| {};
        try self.agree(left, right, left);
        if (!std.mem.eql(u8, try left, try right)) return self.fail(.outer);
    }

    fn compareOutcome(self: *Triple) !void {
        const observed = self.reference.observe();
        const compiled = self.candidate.observe();
        const direct_result = self.oracle.observe();
        try self.agree(observed, compiled, direct_result);
        const reference = try observed;
        const candidate = try compiled;
        const oracle = try direct_result;
        for ([2]Observation{ candidate, oracle }, 0..) |other, index| {
            if (std.meta.activeTag(reference) != std.meta.activeTag(other))
                return self.fail(.outcome);
            const same = switch (reference) {
                .progressed, .yielded => true,
                .requested => |request| request.effect == other.requested.effect and
                    try self.sameValue(&request.payload, &other.requested.payload, index),
                .completed => |*value| try self.sameValue(value, &other.completed, index),
                .failed => |*value| try self.sameValue(value, &other.failed, index),
                .cancelled => |reason| sameReason(reason, other.cancelled),
            };
            if (!same) return self.fail(.outcome);
        }
        if (reference == .requested) {
            var pending = try self.pendingBinding(self.allocator, false);
            pending.deinit();
        }
    }

    fn sameValue(
        self: *Triple,
        reference: *const g.Value,
        other: *const g.Value,
        index: usize,
    ) !bool {
        const left = self.reference.bytes(reference);
        const right = if (index == 0) self.candidate.bytes(other) else self.oracle.bytes(other);
        try self.agree(left, right, left);
        return std.mem.eql(u8, try left, try right);
    }
};

fn sameReason(left: protocol.Reason, right: protocol.Reason) bool {
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .text => |text| std.mem.eql(u8, text, right.text),
        .bytes => |content| std.mem.eql(u8, content, right.bytes),
    };
}

fn sameRequest(a: std.mem.Allocator, left: protocol.Request, right: protocol.Request) !bool {
    const left_bytes = try protocol.encodeOwned(protocol.Request, a, left);
    defer a.free(left_bytes);
    const right_bytes = try protocol.encodeOwned(protocol.Request, a, right);
    defer a.free(right_bytes);
    return std.mem.eql(u8, left_bytes, right_bytes);
}
