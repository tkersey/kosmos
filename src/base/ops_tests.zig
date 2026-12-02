const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const g = data.graph;
const ir = data.activation;
const ops = @import("ops.zig");
const profile = @import("profile.zig");
const Store = @import("../interpreter_v2/store.zig").Store;
const Values = @import("../interpreter_v2/values.zig").Values;
const Outcome = ops.Outcome(g.Value);

const vector: p.Id = 3;
const option: p.Id = 4;
const pair: p.Id = 8;
const text: p.Id = 6;
const schemas = [_]p.Schema{
    .unit,
    .u8,
    .u64,
    .{ .vector = .{ .element = 2, .maximum = 2 } },
    .{ .sum = &.{ 0, 2 } },
    .{ .bounded_bytes = 2 },
    .text,
    .u32,
    .{ .product = &.{ 3, 4 } },
};

fn le(comptime n: u64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, n, .little);
    return bytes;
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    store: Store,
    values: Values,

    fn init(self: *Fixture) void {
        self.arena = .init(std.testing.allocator);
        self.store = .{ .allocator = std.testing.allocator };
        self.values = .{
            .allocator = self.arena.allocator(),
            .schemas = &schemas,
            .store = &self.store,
            .aggregate_storage = .structured,
        };
    }

    fn deinit(self: *Fixture) void {
        self.store.deinit();
        self.arena.deinit();
    }

    fn literal(self: *Fixture, schema: p.Id, bytes: []const u8) !g.Value {
        return self.store.literal(&schemas, .{ .schema = schema, .bytes = bytes });
    }

    fn run(
        self: *Fixture,
        opcode: p.Opcode,
        result: p.Id,
        immediate: p.Id,
        operands: []const g.Value,
    ) !Outcome {
        const ids = [_]p.Id{ 0, 1, 2 };
        return ops.execute(&self.values, .{
            .destination = 0,
            .opcode = opcode,
            .operands = ids[0..operands.len],
            .immediate = immediate,
        }, result, operands);
    }

    fn expectBytes(self: *Fixture, expected: []const u8, outcome: Outcome) !void {
        try std.testing.expect(outcome == .value);
        try std.testing.expectEqualSlices(u8, expected, try self.values.bytes(&outcome.value));
    }
};

fn expectFault(expected: p.Fault, outcome: Outcome) !void {
    try std.testing.expect(outcome == .fault);
    try std.testing.expectEqual(expected, outcome.fault);
}

test "base sequence operations decide capacity and index faults at their boundaries" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const one = try f.literal(vector, &([_]u8{1} ++ le(7)));
    const two = try f.literal(vector, &([_]u8{2} ++ le(7) ++ le(9)));
    const five = try f.literal(2, &le(5));
    const last = try f.literal(2, &le(1));
    const past = try f.literal(2, &le(2));
    const appended = try f.run(.sequence_append, vector, 0, &.{ one, five });
    try f.expectBytes(&([_]u8{2} ++ le(7) ++ le(5)), appended);
    try expectFault(.capacity_exceeded, try f.run(.sequence_append, vector, 0, &.{ two, five }));
    const joined = try f.run(.sequence_concat, vector, 0, &.{ one, one });
    try f.expectBytes(&([_]u8{2} ++ le(7) ++ le(7)), joined);
    try expectFault(.capacity_exceeded, try f.run(.sequence_concat, vector, 0, &.{ two, one }));
    const replaced = try f.run(.sequence_set, vector, 0, &.{ two, last, five });
    try f.expectBytes(&([_]u8{2} ++ le(7) ++ le(5)), replaced);
    try expectFault(.invalid_index, try f.run(.sequence_set, vector, 0, &.{ two, past, five }));
    try f.expectBytes(&([_]u8{1} ++ le(7)), try f.run(.sequence_take, vector, 0, &.{ two, last }));
    try f.expectBytes(&([_]u8{1} ++ le(9)), try f.run(.sequence_get, option, 0, &.{ two, last }));
    try f.expectBytes(&.{0}, try f.run(.sequence_get, option, 0, &.{ two, past }));
    const popped = try f.run(.sequence_pop_last, pair, 0, &.{two});
    try f.expectBytes(&([_]u8{1} ++ le(7) ++ [_]u8{1} ++ le(9)), popped);
}

test "base variant and blob operations decide payload, capacity and text faults" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const some = try f.literal(option, &([_]u8{1} ++ le(5)));
    try f.expectBytes(&le(5), try f.run(.variant_payload, 2, 1, &.{some}));
    try expectFault(.invalid_variant, try f.run(.variant_payload, 0, 0, &.{some}));
    const a = try f.literal(5, &.{ 1, 'a' });
    const ab = try f.literal(5, &.{ 2, 'a', 'b' });
    try f.expectBytes(&.{ 2, 'a', 'a' }, try f.run(.blob_concat, 5, 0, &.{ a, a }));
    try expectFault(.capacity_exceeded, try f.run(.blob_concat, 5, 0, &.{ ab, a }));
    const word = try f.literal(text, &.{ 3, 'a', 0xc3, 0xa9 });
    const zero = try f.literal(2, &le(0));
    const two = try f.literal(2, &le(2));
    const three = try f.literal(2, &le(3));
    const four = try f.literal(2, &le(4));
    const whole = try f.run(.blob_slice, text, 0, &.{ word, zero, three });
    try f.expectBytes(&.{ 3, 'a', 0xc3, 0xa9 }, whole);
    try expectFault(.invalid_utf8, try f.run(.blob_slice, text, 0, &.{ word, zero, two }));
    try expectFault(.capacity_exceeded, try f.run(.blob_slice, text, 0, &.{ word, two, zero }));
    try expectFault(.capacity_exceeded, try f.run(.blob_slice, text, 0, &.{ word, zero, four }));
    const maximum = try f.literal(7, &.{ 0xff, 0xff, 0x10, 0 });
    const surrogate = try f.literal(7, &.{ 0x00, 0xd8, 0, 0 });
    const wide = try f.literal(7, &.{ 0, 0, 0x20, 0 });
    const encoded = try f.run(.text_scalar, text, 0, &.{maximum});
    try f.expectBytes(&.{ 4, 0xf4, 0x8f, 0xbf, 0xbf }, encoded);
    try expectFault(.invalid_utf8, try f.run(.text_scalar, text, 0, &.{surrogate}));
    try expectFault(.invalid_utf8, try f.run(.text_scalar, text, 0, &.{wide}));
}

test "base scalar operations report arithmetic faults and select the declared failure" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const top = try f.literal(1, &.{255});
    const unit = try f.literal(1, &.{1});
    try expectFault(.arithmetic_overflow, try f.run(.integer_add, 1, 0, &.{ top, unit }));
    try f.expectBytes(&.{254}, try f.run(.integer_sub, 1, 0, &.{ top, unit }));
    const zero = try f.literal(2, &le(0));
    try expectFault(.division_by_zero, try f.run(.integer_div, 2, 0, &.{ zero, zero }));
    const yes = try f.literal(1, &.{1});
    try f.expectBytes(&.{0}, try f.run(.boolean_not, 1, 0, &.{yes}));
    try f.expectBytes(&.{1}, try f.run(.select, 1, 0, &.{ yes, unit, top }));
    const failures = [_]p.InstructionFailure{
        .{ .kind = .division_by_zero, .value = 4 },
        .{ .kind = .arithmetic_overflow, .value = 9 },
    };
    const instruction: ir.Instruction = .{
        .destination = 0,
        .opcode = .integer_div,
        .failures = &failures,
    };
    try std.testing.expectEqual(@as(?p.Id, 9), ops.failure(instruction, .arithmetic_overflow));
    try std.testing.expectEqual(@as(?p.Id, 4), ops.failure(instruction, .division_by_zero));
    try std.testing.expectEqual(@as(?p.Id, null), ops.failure(instruction, .invalid_index));
}

test "base operations reject every opcode outside the execution profile" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    var rejected: usize = 0;
    inline for (comptime std.meta.tags(p.Opcode)) |opcode| if (!profile.permitsOpcode(opcode)) {
        try std.testing.expectError(error.UnsupportedTransition, f.run(opcode, 0, 0, &.{}));
        rejected += 1;
    };
    try std.testing.expectEqual(@as(usize, 10), rejected);
}

test "base terminator decisions select branch edges, tail calls and continuations" {
    const returned: []const ir.Assignment = &.{.{ .destination = 3, .source = .returned }};
    const instructions: []const ir.Instruction = &.{.{ .destination = 3, .opcode = .move }};
    const blocks = [_]ir.Block{
        .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 3 } },
        .{ .function = 0, .instructions = instructions, .terminator = .{ .return_value = 3 } },
    };
    var program: ir.Program = undefined;
    program.blocks = &blocks;
    try std.testing.expect(ops.isTail(program, .{ .block = 0, .assignments = returned }));
    try std.testing.expect(!ops.isTail(program, .{ .block = 1, .assignments = returned }));
    try std.testing.expect(!ops.isTail(program, .{ .block = 0 }));
    try std.testing.expect(!ops.isTail(program, .{ .block = 0, .assignments = &.{
        .{ .destination = 4, .source = .returned },
    } }));
    try std.testing.expect(!ops.isTail(program, .{ .block = 0, .assignments = &.{
        .{ .destination = 3, .source = .{ .slot = 2 } },
    } }));
    const branch: @FieldType(ir.Terminator, "branch") = .{
        .condition = 0,
        .when_true = .{ .block = 7 },
        .when_false = .{ .block = 8 },
    };
    const truth: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectEqual(@as(p.Id, 7), ops.branchEdge(branch, truth).block);
    try std.testing.expectEqual(@as(p.Id, 8), ops.branchEdge(branch, @splat(0)).block);
    const perform: ir.Terminator = .{ .perform = .{ .effect = 0, .payload = 0, .next = .{
        .block = 5,
    } } };
    try std.testing.expectEqual(@as(p.Id, 5), ops.continuation(perform).?.block);
    try std.testing.expect(ops.continuation(.{ .jump = .{ .block = 5 } }) == null);
}
