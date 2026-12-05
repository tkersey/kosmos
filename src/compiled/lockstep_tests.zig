const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const workloads = @import("../semantic_workloads.zig");
const fuzz = @import("../direct/fuzz.zig");
const boundary = @import("../boundary/host.zig");
const lockstep = @import("lockstep.zig");
const w6 = @import("w6.zig");
const protocol = data.invocation;
const base = @import("../base/session.zig");
const direct = @import("../direct/session.zig");
const ops = @import("../base/ops.zig");
const source = @import("horos").source;
const Author = @import("../semantic/author.zig").Author;
const a = std.testing.allocator;
const cuts_max = 4096;

const Pair = struct {
    reference: core.Prepared,
    compiled: core.Prepared,

    fn init(image: []const u8) !Pair {
        var reference = try core.Prepared.initRealization(a, image, .core);
        errdefer reference.deinit();
        var compiled = try reference.clone();
        errdefer compiled.deinit();
        try compiled.selectCompiled(a);
        try std.testing.expect(compiled.plan.?.code != null);
        return .{ .reference = reference, .compiled = compiled };
    }

    fn deinit(self: *Pair) void {
        self.compiled.deinit();
        self.reference.deinit();
    }

    fn view(self: *const Pair) lockstep.Prepared {
        return .{ .reference = &self.reference, .compiled = &self.compiled };
    }
};

const Drive = struct { quantum: ?u64, restore_every: usize };
const drives = [_]Drive{
    .{ .quantum = null, .restore_every = 1 },
    .{ .quantum = 256, .restore_every = 1 },
    .{ .quantum = 1, .restore_every = 7 },
};

fn replyTo(execution: *lockstep.Triple, sample: usize) ![]u8 {
    var pending = try execution.pendingRequest(a);
    defer pending.deinit();
    const request = try protocol.encodeOwned(protocol.Request, a, pending.request);
    defer a.free(request);
    return workloads.reply(a, request, sample);
}

fn advance(execution: *lockstep.Triple, drive: Drive, sample: usize) !bool {
    switch (try execution.run(drive.quantum)) {
        .progressed => {},
        .yielded => try execution.resumeYield(),
        .requested => {
            const answer = try replyTo(execution, sample);
            defer a.free(answer);
            try execution.answer(answer);
        },
        .completed, .failed, .cancelled => return false,
    }
    return true;
}

fn driveTriple(prepared: lockstep.Prepared, input: []const u8, drive: Drive, sample: usize) !void {
    var execution = try lockstep.Triple.start(a, prepared, input);
    defer execution.deinit();
    var native: lockstep.Native = .{};
    for (0..cuts_max) |cut| {
        if (!try advance(&execution, drive, sample)) {
            native.add(execution.native());
            return std.testing.expect(native.complete());
        }
        if (cut % drive.restore_every != 0) continue;
        const saved = try execution.checkpoint(a);
        defer a.free(saved);
        var restored = try lockstep.Triple.restore(a, prepared, saved);
        std.mem.swap(lockstep.Triple, &execution, &restored);
        native.add(restored.native());
        restored.deinit();
    }
    return error.TooManyCuts;
}

test "three-way economy drives complete with the scheduled checkpoint restores" {
    for (std.meta.tags(workloads.Workload)) |kind| {
        const image = try workloads.image(a, kind);
        defer a.free(image);
        var pair = try Pair.init(image);
        defer pair.deinit();
        for (0..3) |sample| {
            const input = try workloads.arguments(a, kind, sample);
            defer a.free(input);
            for (drives) |drive| try driveTriple(pair.view(), input, drive, sample);
        }
    }
}

const quanta = [_]?u64{ null, 0, 1, 1, 2, 3, 5, 17, 256 };

const Driver = struct {
    prepared: lockstep.Prepared,
    random: std.Random,
    execution: lockstep.Triple,
    stepping: u8 = 0,
    requests: usize = 0,
    rejections: usize = 0,
    native: lockstep.Native = .{},

    fn chance(self: *Driver, denominator: u8) bool {
        return self.random.uintLessThan(u8, denominator) == 0;
    }

    fn restore(self: *Driver) !void {
        const saved = self.execution.checkpoint(a) catch |err| switch (err) {
            error.CompiledDiverged, error.OutOfMemory, error.Capacity => return err,
            else => return,
        };
        defer a.free(saved);
        var restored = try lockstep.Triple.restore(a, self.prepared, saved);
        std.mem.swap(lockstep.Triple, &self.execution, &restored);
        self.native.add(restored.native());
        restored.deinit();
    }

    fn cancel(self: *Driver) !void {
        const reason: protocol.Reason = if (self.random.boolean())
            .{ .text = "fuzz" }
        else
            .{ .bytes = &.{ 0, 255, 7 } };
        try self.execution.cancel(reason);
        self.stepping = 4;
    }

    fn reply(self: *Driver) !void {
        var pending = try self.execution.pendingRequest(a);
        defer pending.deinit();
        const request = pending.request;
        const unit = std.mem.eql(u8, request.binding.semantic_identity, "fuzz/finalize");
        var value: [8]u8 = undefined;
        std.mem.writeInt(u64, &value, self.random.int(u64), .little);
        if (self.chance(12)) try self.rejected(request, if (unit) &value else value[0..3], true);
        if (self.chance(12)) try self.rejected(request, if (unit) &.{} else &value, false);
        const answer = try protocol.encodeOwned(protocol.Result, a, .{
            .request_identity = request.request_identity,
            .value = if (unit) &.{} else &value,
        });
        defer a.free(answer);
        try self.execution.answer(answer);
    }

    fn rejected(self: *Driver, request: protocol.Request, value: []const u8, bound: bool) !void {
        var identity = request.request_identity;
        if (!bound) identity[0] ^= 1;
        const answer = try protocol.encodeOwned(protocol.Result, a, .{
            .request_identity = identity,
            .value = value,
        });
        defer a.free(answer);
        if (self.execution.answer(answer)) |_| return error.AcceptedInvalidReply else |err| {
            if (err == error.CompiledDiverged or err == error.Capacity or
                err == error.OutOfMemory) return err;
        }
        self.rejections += 1;
    }

    fn advance(self: *Driver) !bool {
        const quantum: ?u64 = if (self.stepping != 0)
            1
        else
            quanta[self.random.uintLessThan(usize, quanta.len)];
        self.stepping -|= 1;
        const observation = self.execution.run(quantum) catch |err| switch (err) {
            error.CompiledDiverged, error.OutOfMemory, error.Capacity => return err,
            else => {
                self.rejections += 1;
                return true;
            },
        };
        switch (observation) {
            .progressed => if (self.chance(48)) try self.cancel(),
            .yielded => if (self.chance(8)) try self.cancel() else try self.execution.resumeYield(),
            .requested => {
                self.requests += 1;
                if (self.chance(8)) try self.cancel() else try self.reply();
                if (self.stepping == 0 and self.chance(4)) {
                    _ = try self.execution.run(0);
                    if (self.random.boolean()) try self.cancel();
                }
            },
            .completed, .failed, .cancelled => return false,
        }
        if (self.chance(4)) try self.restore();
        return true;
    }
};

pub const pinned_seeds = 256;

test "three-way drives complete for 256 seeds and encounter requests and rejections" {
    var requests: usize = 0;
    var rejections: usize = 0;
    for (1..pinned_seeds + 1) |seed| {
        var program = try fuzz.generate(a, seed);
        defer program.deinit(a);
        var pair = try Pair.init(program.image);
        defer pair.deinit();
        var prng = std.Random.DefaultPrng.init(seed ^ 0x9e3779b97f4a7c15);
        var driver: Driver = .{
            .prepared = pair.view(),
            .random = prng.random(),
            .execution = try lockstep.Triple.start(a, pair.view(), program.arguments),
        };
        defer driver.execution.deinit();
        for (0..cuts_max) |_| {
            if (!try driver.advance()) break;
        } else return error.UnboundedFuzzProgram;
        driver.native.add(driver.execution.native());
        try std.testing.expect(driver.native.complete());
        requests += driver.requests;
        rejections += driver.rejections;
    }
    try std.testing.expect(requests != 0 and rejections != 0);
}

fn publishAll(image: []const u8, lane: w6.Lane, input: ?[]const u8, quantum: u64) ![]u8 {
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    const prepared = try w6.prepareLane(host, a, image, lane);
    var resident = if (input) |bytes|
        try host.start(prepared, a, bytes, null).result
    else
        try host.restore(prepared, a, w6.state, boundary.packaged_root, null).result;
    var transcript: std.ArrayList(u8) = .empty;
    errdefer transcript.deinit(a);
    var control: protocol.Control = .none;
    var reply: ?[]u8 = null;
    defer if (reply) |bytes| a.free(bytes);
    var replied: usize = 0;
    for (0..cuts_max) |_| {
        const publication = try host.publish(resident, .{ .encoded = a }, control, .{
            .quantum = quantum,
            .checkpoint = .receipt,
        }).result;
        defer a.free(publication.outcome.encoded);
        defer if (publication.checkpoint) |receipt| a.free(receipt.state);
        const selected = try w6.Public.Diagnostics.physical(host, resident);
        try std.testing.expectEqualStrings(@tagName(lane), @tagName(selected.executor));
        if (lane == .compiled) {
            try std.testing.expect(selected.segments != 0);
            const deopts = selected.deopts;
            try std.testing.expectEqual(0, deopts.fuel + deopts.depth + deopts.allocation +
                deopts.blocked);
        }
        try appendPublication(&transcript, publication);
        var decoded = try protocol.decode(protocol.Outcome, a, publication.outcome.encoded);
        defer decoded.deinit();
        if (reply) |bytes| a.free(bytes);
        reply = null;
        control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| blk: {
                reply = try replyFor(pending.request, input == null, replied);
                replied += 1;
                break :blk .{ .reply = reply.? };
            },
            else => {
                try host.close(resident);
                return transcript.toOwnedSlice(a);
            },
        };
        if (publication.checkpoint) |receipt| {
            const saved = (try host.checkpoint(resident, a, null).result).state;
            defer a.free(saved);
            try std.testing.expectEqualSlices(u8, saved, receipt.state);
            try host.transferCheckpoint(resident, receipt);
            resident = try host.restore(prepared, a, receipt.state, receipt.producer, null).result;
        }
    }
    return error.TooManyCuts;
}

fn appendPublication(transcript: *std.ArrayList(u8), publication: boundary.Publication) !void {
    const Entry = struct {
        outcome: []const u8,
        state: ?[]const u8,
        digest: ?[32]u8,
        work: u64,
        trace: @FieldType(boundary.Publication, "trace"),
    };
    const encoded = try @import("../semantic/projection.zig").encode(Entry, a, .{
        .outcome = publication.outcome.encoded,
        .state = if (publication.checkpoint) |receipt| receipt.state else null,
        .digest = if (publication.checkpoint) |receipt| receipt.pending_digest else null,
        .work = publication.guest_work,
        .trace = publication.trace,
    });
    defer a.free(encoded);
    try transcript.appendSlice(a, encoded);
}

fn replyFor(request: []const u8, captured: bool, index: usize) ![]u8 {
    if (!captured) return workloads.reply(a, request, 0);
    var decoded = try protocol.decode(protocol.Request, a, request);
    defer decoded.deinit();
    const reply = try a.dupe(u8, w6.replies[index]);
    @memcpy(reply[20..52], &decoded.value.request_identity);
    return reply;
}

fn residents(image: []const u8, input: ?[]const u8, quantum: u64, sha256: []const u8) !void {
    const expected = try publishAll(image, .base, input, quantum);
    defer a.free(expected);
    try std.testing.expectEqualStrings(sha256, &std.fmt.bytesToHex(w6.sha256(expected), .lower));
    for ([_]w6.Lane{ .compiled, .direct }) |lane| {
        const actual = try publishAll(image, lane, input, quantum);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
}

test "multi-shot and W6 resident publication bytes agree across the three realizations" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    try residents(
        image,
        input,
        5,
        "f8df7eae0208ae8a64dfa2a96f8c6c91fef1a346e49417a3658b431790107ef6",
    );
    try residents(
        w6.image,
        null,
        w6.quantum,
        "b4eebfda04d404a7beddc3047b6ef86f9dc052d50ef3e78e7902dc8a699cbca8",
    );
}

const Scalar = union(enum) { value: [8]u8, failed: [8]u8, refused };

fn scalarImage(opcode: data.program.Opcode, shape: data.program.Schema) ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const operand = try b.schema(shape);
    const result = switch (opcode) {
        .equal, .less => e.boolean,
        .enum_tag => try b.scalar(u32),
        else => operand,
    };
    const arity: usize = if (opcode == .enum_tag) 1 else 2;
    const parameters = [_]data.program.Id{ operand, operand };
    const entry = try b.declare(parameters[0..arity], result, &.{}, &.{});
    const faults = [_]data.program.InstructionFailure{
        .{ .kind = .arithmetic_overflow, .value = try b.failureLiteral(e.one) },
        .{ .kind = .division_by_zero, .value = try b.failureLiteral(try b.constant(u64, 2)) },
    };
    const failures: []const data.program.InstructionFailure = switch (opcode) {
        .integer_add, .integer_sub, .integer_mul => faults[0..1],
        .integer_div, .integer_rem => &faults,
        else => &.{},
    };
    var operands: [2]data.program.Id = undefined;
    for (operands[0..arity], 0..) |*operand_id, index| operand_id.* = try e.param(entry, index);
    try b.define(entry, try b.pure(try b.value(.{ .schema = result, .expression = .{ .primitive = .{
        .opcode = opcode,
        .operands = operands[0..arity],
        .failures = failures,
    } } })));
    var lowered = try source.lower(a, b.module(entry, e.integer));
    defer lowered.deinit();
    return lowered.encode(a);
}

fn scalar(observation: anytype) Scalar {
    return switch (observation) {
        .completed => |value| .{ .value = value.body.scalar },
        .failed => |value| .{ .failed = value.body.scalar },
        else => .refused,
    };
}

fn agree(image: []const u8, prepared: *const core.Prepared, input: []const u8) !void {
    var reference = try base.Session.initImage(a, image, input, .{});
    defer reference.deinit();
    var oracle = try direct.Session.start(a, prepared, input);
    defer oracle.deinit();
    const expected = scalar(try reference.run(null));
    try std.testing.expectEqualDeep(expected, scalar(try oracle.run(null)));
}

test "base and direct scalar outcomes agree on the sampled operand boundaries" {
    const members = [_]u32{ 0, 3, 9 };
    inline for (ops.checked_scalars) |opcode| {
        const integers = .{ i8, i16, i32, i64, u8, u16, u32, u64 };
        const operands = if (opcode == .enum_tag) .{u32} else if (opcode == .equal)
            integers ++ .{bool}
        else
            integers;
        inline for (operands) |T| {
            const shape = if (opcode == .enum_tag)
                data.program.Schema{ .enumeration = &members }
            else if (T == bool)
                @as(data.program.Schema, .boolean)
            else
                @unionInit(data.program.Schema, @typeName(T), {});
            const image = try scalarImage(opcode, shape);
            defer a.free(image);
            var prepared = try core.Prepared.init(a, image);
            defer prepared.deinit();
            if (opcode == .enum_tag) {
                for (members) |member| try agree(image, &prepared, &std.mem.toBytes(member));
            } else if (T == bool) {
                for ([_][2]u8{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 } }) |pair|
                    try agree(image, &prepared, &pair);
            } else {
                const low: i128 = std.math.minInt(T);
                const high: i128 = std.math.maxInt(T);
                const edges = [_]i128{ low, low + 1, -7, -2, -1, 0, 1, 2, 7, high - 1, high };
                for (edges) |x| for (edges) |y| {
                    const left = std.math.cast(T, x) orelse continue;
                    const right = std.math.cast(T, y) orelse continue;
                    try agree(image, &prepared, &(std.mem.toBytes(left) ++ std.mem.toBytes(right)));
                };
            }
        }
    }
}

test "three-way rollback restores a failed comparison and preserves a work disagreement" {
    const image = try workloads.image(a, .dynamic_loop);
    defer a.free(image);
    const input = try workloads.arguments(a, .dynamic_loop, 0);
    defer a.free(input);
    var pair = try Pair.init(image);
    defer pair.deinit();
    var execution = try lockstep.Triple.start(a, pair.view(), input);
    defer execution.deinit();
    const saved = try execution.checkpoint(a);
    defer a.free(saved);
    var refused = try execution.begin();
    {
        errdefer refused.rollback();
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        execution.allocator = failing.allocator();
        defer execution.allocator = a;
        try std.testing.expectError(error.OutOfMemory, execution.run(1));
        try std.testing.expectError(error.InvalidState, execution.run(1));
    }
    refused.rollback();
    const restored = try execution.checkpoint(a);
    defer a.free(restored);
    try std.testing.expectEqualSlices(u8, saved, restored);
    var diverged = try execution.begin();
    {
        errdefer diverged.rollback();
        execution.candidate.transitions += 1;
        try std.testing.expectError(error.CompiledDiverged, execution.run(1));
    }
    diverged.rollback();
    try std.testing.expectError(error.CompiledDiverged, execution.checkpoint(a));
}
