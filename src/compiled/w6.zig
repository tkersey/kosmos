// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const service = @import("../semantic/service.zig");
const projection = @import("../semantic/projection.zig");
const Resident = @import("../interpreter_v2/resident.zig").Resident;

const boundary = @import("../boundary/host.zig");
pub const Public = @import("../boundary/surface.zig").Surface(
    @import("../semantic/runtime_compiler.zig"),
);
pub const Lane = enum { base, compiled, direct };

pub fn prepareLane(
    host: *Public.Host,
    allocator: std.mem.Allocator,
    guest: []const u8,
    lane: Lane,
) !boundary.Prepared {
    if (lane == .compiled) try Public.Diagnostics.Certification.attach(host, 1);
    const prepared = try host.prepare(allocator, guest, if (lane == .direct) .direct else .core);
    if (lane != .base) return prepared;
    defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
    return Public.Diagnostics.deriveBase(host, prepared);
}

pub const image = @embedFile("../../test/direct/w6/check.bpi3");
pub const state = @embedFile("../../test/direct/w6/check.pst3");
pub const replies = [_][]const u8{
    @embedFile("../../test/direct/w6/reply-0.ers3"),
    @embedFile("../../test/direct/w6/reply-1.ers3"),
    @embedFile("../../test/direct/w6/reply-2.ers3"),
};
pub const quantum = 256;
pub const exchanges_max = 4096;
pub const publications_max = 4096;

pub const Pair = struct {
    allocator: std.mem.Allocator,
    reference: driver.Driver,
    candidate: driver.Driver,
    replied: usize = 0,
    observed: bool = false,

    pub fn init(allocator: std.mem.Allocator, prepared: *const core.Prepared) !Pair {
        var initial = try data.state_image.decodeGraph(allocator, state);
        defer initial.deinit();
        var reference = try driver.Driver.startOuter(
            allocator,
            &prepared.guest,
            &prepared.runtime,
            .{ .state = initial.state },
            null,
        );
        errdefer reference.deinit();
        return .{
            .allocator = allocator,
            .reference = reference,
            .candidate = try driver.Driver.startOuter(
                allocator,
                &prepared.guest,
                &prepared.runtime,
                .{ .state = initial.state },
                prepared.plan.?.code,
            ),
        };
    }

    pub fn deinit(self: *Pair) void {
        self.candidate.deinit();
        self.reference.deinit();
        self.* = undefined;
    }

    pub fn pump(self: *Pair) !void {
        var left = try self.reference.pump(null);
        defer left.deinit();
        var right = try self.candidate.pump(null);
        defer right.deinit();
        if (left != .event or right != .event) {
            if (std.meta.activeTag(left) != std.meta.activeTag(right)) return error.Diverged;
            return;
        }
        const expected = try projection.encode(service.Event, self.allocator, left.event.value);
        defer self.allocator.free(expected);
        const actual = try projection.encode(service.Event, self.allocator, right.event.value);
        defer self.allocator.free(actual);
        if (!std.mem.eql(u8, expected, actual)) return error.Diverged;
    }

    pub fn submit(self: *Pair, command: service.Command) !void {
        try self.reference.submit(command);
        try self.candidate.submit(command);
        try self.pump();
    }

    pub fn answer(self: *Pair) !void {
        var pending = try self.reference.pendingBinding(self.allocator, false);
        defer pending.deinit();
        var mirrored = try self.candidate.pendingBinding(self.allocator, false);
        defer mirrored.deinit();
        const left = try protocol.encodeOwned(protocol.Request, self.allocator, pending.request);
        defer self.allocator.free(left);
        const right = try protocol.encodeOwned(protocol.Request, self.allocator, mirrored.request);
        defer self.allocator.free(right);
        if (!std.mem.eql(u8, left, right)) return error.Diverged;
        if (self.replied >= replies.len) return error.MissingReply;
        const reply = try self.allocator.dupe(u8, replies[self.replied]);
        defer self.allocator.free(reply);
        @memcpy(reply[20..52], &pending.request.request_identity);
        self.replied += 1;
        try self.reference.reply(reply, quantum);
        try self.candidate.reply(reply, quantum);
        try self.pump();
    }

    pub fn step(self: *Pair) !bool {
        if (self.reference.closed) return false;
        const cut = self.reference.last_cut orelse return error.Diverged;
        const settled = cut.status != .active and cut.status != .unwinding;
        if (!settled) {
            try self.submit(.{ .advance = .{ .control = .none, .quantum = quantum } });
        } else if (!self.observed) {
            try self.submit(.observe);
            self.observed = true;
            return true;
        } else if (cut.status == .parked) {
            try self.answer();
        } else try self.submit(.finish);
        self.observed = false;
        return !self.reference.closed;
    }
};

pub const Published = struct {
    outcome: [32]u8,
    checkpoint: [32]u8,
    guest_work: u64,
};

pub fn sha256(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

pub const Publisher = struct {
    allocator: std.mem.Allocator,
    resident: Resident,
    control: protocol.Control = .none,
    reply: ?[]u8 = null,
    replied: usize = 0,
    finished: bool = false,

    pub fn deinit(self: *Publisher) void {
        if (self.reply) |bytes| self.allocator.free(bytes);
        self.* = undefined;
    }

    pub fn publish(self: *Publisher, output: std.mem.Allocator) !Published {
        var publication = try self.resident.publish(
            .{ .encoded = output },
            self.control,
            .{ .quantum = quantum, .checkpoint = .receipt },
        );
        defer publication.deinit();
        const encoded = publication.outcome.encoded;
        const checkpoint: []const u8 = if (publication.checkpoint) |receipt|
            receipt.bytes()
        else
            &.{};
        const result: Published = .{
            .outcome = sha256(encoded),
            .checkpoint = sha256(checkpoint),
            .guest_work = publication.guest_work,
        };
        try self.next(encoded);
        return result;
    }

    fn next(self: *Publisher, encoded: []const u8) !void {
        var decoded = try protocol.decode(protocol.Outcome, self.allocator, encoded);
        defer decoded.deinit();
        if (self.reply) |bytes| self.allocator.free(bytes);
        self.reply = null;
        self.control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| control: {
                if (self.replied >= replies.len) return error.MissingReply;
                const request_bytes = pending.request;
                var request = try protocol.decode(protocol.Request, self.allocator, request_bytes);
                defer request.deinit();
                const reply = try self.allocator.dupe(u8, replies[self.replied]);
                @memcpy(reply[20..52], &request.value.request_identity);
                self.replied += 1;
                self.reply = reply;
                break :control .{ .reply = reply };
            },
            else => blk: {
                self.finished = true;
                break :blk .none;
            },
        };
    }
};
