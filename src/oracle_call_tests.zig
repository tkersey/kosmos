const std = @import("std");
const data = @import("horos_data");
const oracle = @import("oracle.zig");
const core = @import("semantic/session.zig");
const realization = @import("semantic/realization.zig");
const resident = @import("interpreter_v2/resident.zig");
const a = std.testing.allocator;
const ir = data.activation;
const p = data.program;
const Hash = std.crypto.hash.sha2.Sha256;
const quanta = [_]u64{ 1, 63, 64, 65 };
const slots: [479]p.Id = @splat(1);
const arguments: []const p.Id = &.{ 15, 16, 478 };
const pad = 60;
const before_return = pad + 3 + 3 + 2;

fn integer(value: i32) [4]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(i32, value));
}

fn function(entry: p.Id, inputs: []const p.Id) ir.Function {
    return .{ .entry = entry, .inputs = inputs, .result = 1, .layout = .{ .slots = &slots } };
}

fn constant(slot: p.Id, index: p.Id) ir.Instruction {
    return .{ .destination = slot, .opcode = .constant, .immediate = index };
}

fn arithmetic(slot: p.Id, opcode: p.Opcode, operands: []const p.Id) ir.Instruction {
    return .{
        .destination = slot,
        .opcode = opcode,
        .operands = operands,
        .failures = &.{.{ .kind = .arithmetic_overflow, .value = 0 }},
    };
}

fn continuation(block: p.Id) ir.Edge {
    return .{ .block = block, .assignments = &.{.{ .source = .returned, .destination = 16 }} };
}

fn call(target: p.Id, next: p.Id) ir.Terminator {
    return .{ .call = .{ .function = target, .arguments = arguments, .next = continuation(next) } };
}

fn image() ![]u8 {
    const padding: [pad]ir.Instruction = @splat(constant(0, 1));
    const caller = padding ++ [_]ir.Instruction{
        constant(15, 1), constant(16, 2), constant(478, 3),
    };
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .i32 },
        .constants = &.{
            .{ .schema = 0, .bytes = &.{} },
            .{ .schema = 1, .bytes = &integer(-11) },
            .{ .schema = 1, .bytes = &integer(23) },
            .{ .schema = 1, .bytes = &integer(101) },
        },
        .effects = &.{},
        .functions = &.{ function(0, &.{}), function(2, arguments), function(5, arguments) },
        .blocks = &.{
            .{ .function = 0, .instructions = &caller, .terminator = call(1, 1) },
            .{ .function = 0, .instructions = &.{
                arithmetic(16, .integer_sub, &.{ 16, 15 }),
                arithmetic(16, .integer_add, &.{ 16, 478 }),
            }, .terminator = .{ .return_value = 16 } },
            .{ .function = 1, .instructions = &.{}, .terminator = .{ .jump = .{
                .block = 3,
                .assignments = &.{
                    .{ .destination = 15, .source = .{ .slot = 16 } },
                    .{ .destination = 16, .source = .{ .slot = 15 } },
                },
            } } },
            .{ .function = 1, .instructions = &.{}, .terminator = call(2, 4) },
            .{ .function = 1, .instructions = &.{}, .terminator = .{ .return_value = 16 } },
            .{ .function = 2, .instructions = &.{
                arithmetic(15, .integer_sub, &.{ 15, 16 }),
                arithmetic(16, .integer_add, &.{ 15, 478 }),
            }, .terminator = .{ .return_value = 16 } },
        },
    };
    return data.program_image.encodeAlloc(a, data.program_image.Image.unhinted(program));
}

const Transcript = struct {
    executor: @FieldType(resident.Resident.Physical, "executor"),
    events: Hash = .init(.{}),
    raw: Hash = .init(.{}),

    fn field(self: *Transcript, bytes: []const u8) void {
        self.events.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, bytes.len)));
        self.events.update(bytes);
    }

    fn publish(
        self: *Transcript,
        session: *resident.Resident,
        command: data.invocation.Control,
        q: u64,
    ) !resident.Publication {
        realization.Test.projections = &self.raw;
        defer realization.Test.projections = null;
        var publication = try session.publish(.{ .encoded = a }, command, .{
            .quantum = q,
            .checkpoint = .receipt,
        });
        errdefer publication.deinit();
        try std.testing.expectEqual(self.executor, (try session.physical()).executor);
        self.field(publication.outcome.encoded);
        self.field(&std.mem.toBytes(std.mem.nativeToLittle(u64, publication.guest_work)));
        self.field((publication.checkpoint orelse return error.MissingCheckpoint).state);
        return publication;
    }

    fn refuse(self: *Transcript, session: *resident.Resident, q: u64) !void {
        const checkpoint = try session.checkpoint(a);
        defer a.free(checkpoint);
        try std.testing.expectError(error.OutputBufferTooSmall, session.publish(
            .{ .buffer = &.{} },
            .none,
            .{ .quantum = q, .checkpoint = .receipt },
        ));
        self.field(@errorName(error.OutputBufferTooSmall));
        realization.Test.projections = &self.raw;
        defer realization.Test.projections = null;
        const retry = try session.checkpoint(a);
        defer a.free(retry);
        try std.testing.expectEqualSlices(u8, checkpoint, retry);
        self.field(retry);
    }
};

fn expectBoundary(bytes: []const u8, after: bool) !void {
    var owned = try data.state_image.decodeGraph(a, bytes);
    defer owned.deinit();
    const state = owned.state;
    try std.testing.expectEqual(.active, state.status);
    const node = state.nodes[@intCast(state.roots.current.?.id)];
    try std.testing.expectEqual(@as(p.Id, if (after) 1 else 5), node.record.control.block);
    try std.testing.expectEqual(@as(p.Id, if (after) 0 else 2), node.activation.?.position);
}

fn finish(
    t: *Transcript,
    session: *resident.Resident,
    q: u64,
    cancel: bool,
    refuse: bool,
) !void {
    if (cancel) {
        var begun = try t.publish(session, .{ .cancel = .{ .text = "call" } }, 0);
        defer begun.deinit();
        var state = try data.state_image.decodeGraph(a, begun.checkpoint.?.state);
        defer state.deinit();
        try std.testing.expectEqual(.unwinding, state.state.status);
    }
    if (refuse) try t.refuse(session, q);
    for (0..12) |at| {
        const command: data.invocation.Control = if (cancel and at == 0)
            .{ .cancel = .{ .text = "during unwind" } }
        else
            .none;
        var publication = try t.publish(session, command, q);
        defer publication.deinit();
        var decoded = try data.invocation.decode(
            data.invocation.Outcome,
            a,
            publication.outcome.encoded,
        );
        defer decoded.deinit();
        switch (decoded.value) {
            .progressed => continue,
            .completed => |bytes| {
                try std.testing.expect(!cancel);
                return std.testing.expectEqualSlices(u8, &integer(247), bytes);
            },
            .cancelled => |event| {
                try std.testing.expect(cancel);
                return std.testing.expectEqualStrings("call", event.reason.text);
            },
            else => return error.UnexpectedOutcome,
        }
    }
    return error.Runaway;
}

fn boundary(t: *Transcript, prepared: *const core.Prepared, q: u64, after: bool) !void {
    errdefer std.debug.print("call return {t}, quantum {d}, after return {}\n", .{
        t.executor, q, after,
    });
    var session = try resident.Resident.start(a, prepared, &.{});
    defer session.discard();
    const work = before_return + @as(u64, @intFromBool(after));
    var prefix = try t.publish(&session, .none, work - q);
    defer prefix.deinit();
    try std.testing.expectEqual(work - q, prefix.guest_work);
    try t.refuse(&session, q);
    var cut = try t.publish(&session, .none, q);
    defer cut.deinit();
    try std.testing.expectEqual(q, cut.guest_work);
    const bytes = cut.checkpoint.?.state;
    try expectBoundary(bytes, after);
    for ([_]bool{ false, true }) |cancel| for ([_]bool{ false, true }) |refuse| {
        var fuel: core.Fuel = .unbounded;
        var restored = try resident.Resident.restoreWithFuel(
            a,
            prepared,
            bytes,
            prepared.root,
            &fuel,
        );
        defer restored.discard();
        try finish(t, &restored, q, cancel, refuse);
    };
}

fn transcript(prepared: *const core.Prepared, q: u64) !Transcript {
    var result: Transcript = .{ .executor = if (prepared.realization == .direct)
        .direct
    else if (prepared.force_base)
        .base
    else
        .compiled };
    try boundary(&result, prepared, q, false);
    try boundary(&result, prepared, q, true);
    return result;
}

const recorded = @embedFile("../test/oracle/call-return.txt");

test "call return restores parallel moves and retained signed slots across every boundary" {
    const guest = try image();
    defer a.free(guest);
    var direct = try core.Prepared.initRealization(a, guest, .direct);
    defer direct.deinit();
    var expected: [quanta.len][32]u8 = undefined;
    for (quanta, &expected) |q, *digest| {
        var observed = try transcript(&direct, q);
        digest.* = observed.events.finalResult();
    }
    for ([_]usize{ 0, 2 }) |hook| {
        var runtime = if (hook == 0) try direct.runtime.clone() else try oracle.buildRuntime(
            a,
            oracle.hooks[hook],
        );
        defer runtime.deinit();
        var compiled = try core.Prepared.initWithGuestAndRuntime(a, &direct.guest, &runtime);
        defer compiled.deinit();
        try compiled.selectCompiled(a);
        try std.testing.expect(compiled.selection() == .compiled);
        const base = compiled.baseReference();
        var rows: std.Io.Writer.Allocating = .init(a);
        defer rows.deinit();
        for (quanta, expected) |q, digest| {
            var left = try transcript(&compiled, q);
            var right = try transcript(&base, q);
            try std.testing.expectEqual(digest, left.events.finalResult());
            try std.testing.expectEqual(digest, right.events.finalResult());
            var empty: Hash = .init(.{});
            const raw = left.raw.finalResult();
            try std.testing.expect(!std.mem.eql(u8, &raw, &empty.finalResult()));
            try std.testing.expectEqual(raw, right.raw.finalResult());
            try rows.writer.print("{d} {x} {x}\n", .{ q, &digest, &raw });
        }
        try std.testing.expectEqualStrings(recorded, rows.written());
    }
}
