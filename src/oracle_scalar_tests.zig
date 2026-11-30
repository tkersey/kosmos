// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const oracle = @import("oracle.zig");
const core = @import("semantic/session.zig");
const direct = @import("direct/session.zig");
const a = std.testing.allocator;
const p = data.program;
const ir = data.activation;

const quanta = [_]u64{ 1, 2, 7, 256 };
const unit_schema: p.Id = 0;
const input_schema: p.Id = 1;
const boolean_schema: p.Id = 2;
const operand_schema: p.Id = 3;
const failure: p.Id = 0;

const Binary = struct { width: p.Schema, opcode: p.Opcode, left: u64, right: u64 };

fn width(schema: p.Schema) []const u8 {
    return switch (schema) {
        .unit => &.{},
        .boolean, .u8, .i8 => "x",
        .u16, .i16 => "xx",
        .u32, .i32, .enumeration => "xxxx",
        else => "xxxxxxxx",
    };
}

fn encoded(arena: std.mem.Allocator, schema: p.Schema, bits: u64) ![]const u8 {
    const bytes = try arena.alloc(u8, width(schema).len);
    for (bytes, 0..) |*byte, at| byte.* = @truncate(bits >> @intCast(8 * at));
    return bytes;
}

fn faults(opcode: p.Opcode) []const p.InstructionFailure {
    return switch (opcode) {
        .integer_add, .integer_sub, .integer_mul, .integer_convert => &.{
            .{ .kind = .arithmetic_overflow, .value = failure },
        },
        .integer_div, .integer_rem => &.{
            .{ .kind = .arithmetic_overflow, .value = failure },
            .{ .kind = .division_by_zero, .value = failure },
        },
        else => &.{},
    };
}

fn comparison(opcode: p.Opcode) bool {
    return opcode == .less or opcode == .equal;
}

fn binaryImage(arena: std.mem.Allocator, case: Binary) ![]u8 {
    const result: p.Id = if (comparison(case.opcode)) boolean_schema else operand_schema;
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = result, .failure = unit_schema },
        .schemas = &.{ .unit, .u64, .boolean, case.width },
        .constants = &.{
            .{ .schema = unit_schema, .bytes = &.{} },
            .{ .schema = operand_schema, .bytes = try encoded(arena, case.width, case.left) },
            .{ .schema = operand_schema, .bytes = try encoded(arena, case.width, case.right) },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{
            .slots = &.{ input_schema, operand_schema, operand_schema, result },
        }, .result = result }},
        .blocks = &.{.{ .function = 0, .instructions = &.{
            .{ .destination = 1, .opcode = .constant, .immediate = 1 },
            .{ .destination = 2, .opcode = .constant, .immediate = 2 },
            .{
                .destination = 3,
                .opcode = case.opcode,
                .operands = &.{ 1, 2 },
                .failures = faults(case.opcode),
            },
        }, .terminator = .{ .return_value = 3 } }},
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

fn agree(runtimes: *const oracle.Runtimes, image: []const u8, quantum: u64) !void {
    const input = std.mem.toBytes(@as(u64, 5));
    var prepared = try core.Prepared.initWithRuntime(a, image, &runtimes.artifacts[0]);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    try std.testing.expect(prepared.selection() == .compiled);
    var reference = try core.Prepared.initRealization(a, image, .direct);
    defer reference.deinit();
    var session = try core.Session.start(a, &prepared, &input);
    defer session.deinit();
    var other = try direct.Session.start(a, &reference, &input);
    defer other.deinit();
    for (0..64) |_| {
        const left = try session.run(quantum);
        const right = try other.run(quantum);
        try std.testing.expectEqualStrings(@tagName(right), @tagName(left));
        const actual = try session.checkpoint(a);
        defer a.free(actual);
        const expected = try other.checkpoint(a);
        defer a.free(expected);
        try std.testing.expectEqualSlices(u8, expected, actual);
        if (left != .progressed) return;
    }
    return error.Runaway;
}

fn agreeAll(runtimes: *const oracle.Runtimes, image: []const u8) !void {
    for (quanta) |quantum| try agree(runtimes, image, quantum);
}

const signed_min = [_]struct { p.Schema, u64 }{
    .{ .i8, 0x80 },
    .{ .i16, 0x8000 },
    .{ .i32, 0x8000_0000 },
    .{ .i64, 0x8000_0000_0000_0000 },
};

const unsigned_max = [_]struct { p.Schema, u64 }{
    .{ .u8, 0xff },
    .{ .u16, 0xffff },
    .{ .u32, 0xffff_ffff },
    .{ .u64, std.math.maxInt(u64) },
};

test "raw scalar arithmetic faults at every width agree with the direct engine at every cut" {
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (signed_min) |entry| {
        const minus_one = (entry[1] << 1) -% 1;
        inline for (.{ p.Opcode.integer_div, .integer_rem, .integer_sub, .integer_mul, .less }) |op|
            try agreeAll(&runtimes, try binaryImage(scratch, .{
                .width = entry[0],
                .opcode = op,
                .left = entry[1],
                .right = if (op == .integer_sub) 1 else minus_one,
            }));
    }
    for (unsigned_max) |entry| {
        inline for (.{ p.Opcode.integer_add, .integer_mul, .integer_div, .equal }) |op|
            try agreeAll(&runtimes, try binaryImage(scratch, .{
                .width = entry[0],
                .opcode = op,
                .left = entry[1],
                .right = if (op == .integer_div) 0 else entry[1],
            }));
    }
}

fn convertImage(arena: std.mem.Allocator, from: p.Schema, to: p.Schema, bits: u64) ![]u8 {
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = 4, .failure = unit_schema },
        .schemas = &.{ .unit, .u64, .boolean, from, to },
        .constants = &.{
            .{ .schema = unit_schema, .bytes = &.{} },
            .{ .schema = operand_schema, .bytes = try encoded(arena, from, bits) },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{
            .slots = &.{ input_schema, operand_schema, 4 },
        }, .result = 4 }},
        .blocks = &.{.{ .function = 0, .instructions = &.{
            .{ .destination = 1, .opcode = .constant, .immediate = 1 },
            .{
                .destination = 2,
                .opcode = .integer_convert,
                .operands = &.{1},
                .failures = if (data.scalar.conversionCanFail(from, to))
                    faults(.integer_convert)
                else
                    &.{},
            },
        }, .terminator = .{ .return_value = 2 } }},
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "raw scalar width conversions agree with the direct engine at every cut" {
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const cases = [_]struct { p.Schema, p.Schema, u64 }{
        .{ .i64, .u8, std.math.maxInt(u64) },
        .{ .i64, .i8, 0xffff_ffff_ffff_ff80 },
        .{ .i64, .i8, 0xffff_ffff_ffff_ff7f },
        .{ .u64, .i64, 0x8000_0000_0000_0000 },
        .{ .i32, .u16, 0xffff },
        .{ .u8, .i64, 0xff },
    };
    for (cases) |entry| {
        const image = try convertImage(scratch, entry[0], entry[1], entry[2]);
        try agreeAll(&runtimes, image);
    }
}

fn loopImage(arena: std.mem.Allocator) ![]u8 {
    const i32_schema: p.Id = 3;
    const pair: p.Id = 4;
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = input_schema, .failure = unit_schema },
        .schemas = &.{
            .unit, .u64, .boolean, .i32, .{ .product = &.{ i32_schema, input_schema } },
        },
        .constants = &.{
            .{ .schema = unit_schema, .bytes = &.{} },
            .{ .schema = i32_schema, .bytes = try encoded(arena, .i32, 0xffff_fffd) },
            .{ .schema = i32_schema, .bytes = try encoded(arena, .i32, 1) },
            .{ .schema = i32_schema, .bytes = try encoded(arena, .i32, 4) },
            .{ .schema = input_schema, .bytes = try encoded(arena, .u64, 9) },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{ .slots = &.{
            input_schema, i32_schema,   i32_schema, i32_schema,   boolean_schema, i32_schema,
            pair,         input_schema, i32_schema, input_schema,
        } }, .result = input_schema }},
        .blocks = &.{
            .{ .function = 0, .instructions = &.{
                .{ .destination = 1, .opcode = .constant, .immediate = 1 },
                .{ .destination = 2, .opcode = .constant, .immediate = 2 },
                .{ .destination = 3, .opcode = .constant, .immediate = 3 },
            }, .terminator = .{ .jump = .{ .block = 1 } } },
            .{ .function = 0, .instructions = &.{
                .{ .destination = 4, .opcode = .less, .operands = &.{ 1, 3 } },
            }, .terminator = .{ .branch = .{
                .condition = 4,
                .when_true = .{ .block = 2 },
                .when_false = .{ .block = 3 },
            } } },
            .{ .function = 0, .instructions = &.{.{
                .destination = 5,
                .opcode = .integer_add,
                .operands = &.{ 1, 2 },
                .failures = faults(.integer_add),
            }}, .terminator = .{ .jump = .{ .block = 1, .assignments = &.{
                .{ .destination = 1, .source = .{ .slot = 5 } },
            } } } },
            .{ .function = 0, .instructions = &.{
                .{ .destination = 7, .opcode = .constant, .immediate = 4 },
                .{ .destination = 8, .opcode = .select, .operands = &.{ 4, 3, 1 } },
                .{ .destination = 6, .opcode = .product, .operands = &.{ 8, 7 } },
                .{ .destination = 9, .opcode = .field, .operands = &.{6}, .immediate = 1 },
            }, .terminator = .{ .return_value = 9 } },
        },
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "raw counters, branches, selects and aggregates agree with the direct engine" {
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try agreeAll(&runtimes, try loopImage(arena.allocator()));
}
