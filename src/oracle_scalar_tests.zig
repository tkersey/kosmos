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

fn agree(prepared: *core.Prepared, reference: *core.Prepared, quantum: u64) !void {
    const input = std.mem.toBytes(@as(u64, 5));
    var session = try core.Session.start(a, prepared, &input);
    defer session.deinit();
    var other = try direct.Session.start(a, reference, &input);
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

pub fn agreeAll(runtime: *const @import("semantic/trusted.zig").Artifact, image: []const u8) !void {
    var prepared = try core.Prepared.initWithRuntime(a, image, runtime);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    try std.testing.expect(prepared.selection() == .compiled);
    var reference = try core.Prepared.initRealization(a, image, .direct);
    defer reference.deinit();
    for (quanta) |quantum| try agree(&prepared, &reference, quantum);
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
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (signed_min) |entry| {
        const minus_one = (entry[1] << 1) -% 1;
        inline for (.{ p.Opcode.integer_div, .integer_rem, .integer_sub, .integer_mul, .less }) |op|
            try agreeAll(&runtime, try binaryImage(scratch, .{
                .width = entry[0],
                .opcode = op,
                .left = entry[1],
                .right = if (op == .integer_sub) 1 else minus_one,
            }));
    }
    for (unsigned_max) |entry| {
        inline for (.{ p.Opcode.integer_add, .integer_mul, .integer_div, .equal }) |op|
            try agreeAll(&runtime, try binaryImage(scratch, .{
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
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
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
        try agreeAll(&runtime, image);
    }
}

fn arrayImage(arena: std.mem.Allocator, right: []const u8) ![]u8 {
    const element: p.Id = 3;
    const quad: p.Id = 4;
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = boolean_schema, .failure = unit_schema },
        .schemas = &.{
            .unit, .u64, .boolean, .u8, .{ .array = .{ .element = element, .length = 4 } },
        },
        .constants = &.{
            .{ .schema = unit_schema, .bytes = &.{} },
            .{ .schema = quad, .bytes = &.{ 1, 2, 3, 4 } },
            .{ .schema = quad, .bytes = try arena.dupe(u8, right) },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{
            .slots = &.{ input_schema, quad, quad, boolean_schema },
        }, .result = boolean_schema }},
        .blocks = &.{.{ .function = 0, .instructions = &.{
            .{ .destination = 1, .opcode = .constant, .immediate = 1 },
            .{ .destination = 2, .opcode = .constant, .immediate = 2 },
            .{ .destination = 3, .opcode = .equal, .operands = &.{ 1, 2 } },
        }, .terminator = .{ .return_value = 3 } }},
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "array equality stays on the array route and agrees with the direct engine" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    for ([_][]const u8{ &.{ 1, 2, 3, 4 }, &.{ 1, 2, 3, 5 }, &.{ 0, 2, 3, 4 } }) |right|
        try agreeAll(&runtime, try arrayImage(scratch, right));
}

fn loopImage(arena: std.mem.Allocator) ![]u8 {
    const i32_schema: p.Id = 3;
    const pair: p.Id = 4;
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = i32_schema, .failure = unit_schema },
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
            input_schema, i32_schema,   i32_schema, i32_schema, boolean_schema, i32_schema,
            pair,         input_schema, i32_schema, i32_schema,
        } }, .result = i32_schema }},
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
                .{ .destination = 8, .opcode = .select, .operands = &.{ 4, 2, 1 } },
                .{ .destination = 6, .opcode = .product, .operands = &.{ 8, 7 } },
                .{ .destination = 9, .opcode = .field, .operands = &.{6}, .immediate = 0 },
            }, .terminator = .{ .return_value = 9 } },
        },
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "raw counters, branches, selects and aggregates agree with the direct engine" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try agreeAll(&runtime, try loopImage(arena.allocator()));
}

fn constantsImage(arena: std.mem.Allocator) ![]u8 {
    const kinds = [_]p.Schema{ .unit, .boolean, .{ .enumeration = &.{ 3, 7 } }, .u16, .i64 };
    const bits = [_]u64{ 0, 1, 7, 0xbeef, 0xffff_ffff_ffff_fffe };
    const record: p.Id = 3 + kinds.len;
    var schemas: [record + 1]p.Schema = undefined;
    schemas[0] = .unit;
    schemas[1] = .u64;
    schemas[2] = .boolean;
    var fields: [kinds.len]p.Id = undefined;
    var constants: [kinds.len + 1]p.Literal = undefined;
    var slots: [kinds.len + 2]p.Id = undefined;
    var code: [kinds.len + 1]ir.Instruction = undefined;
    constants[0] = .{ .schema = unit_schema, .bytes = &.{} };
    slots[0] = input_schema;
    for (kinds, bits, 0..) |kind, value, at| {
        const id: p.Id = 3 + at;
        schemas[id] = kind;
        fields[at] = id;
        constants[at + 1] = .{ .schema = id, .bytes = try encoded(arena, kind, value) };
        slots[at + 1] = id;
        code[at] = .{ .destination = at + 1, .opcode = .constant, .immediate = at + 1 };
    }
    schemas[record] = .{ .product = &fields };
    slots[kinds.len + 1] = record;
    var operands: [kinds.len]p.Id = undefined;
    for (&operands, 1..) |*operand, slot| operand.* = slot;
    code[kinds.len] = .{ .destination = kinds.len + 1, .opcode = .product, .operands = &operands };
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = record, .failure = unit_schema },
        .schemas = &schemas,
        .constants = &constants,
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{
            .slots = &slots,
        }, .result = record }},
        .blocks = &.{.{ .function = 0, .instructions = &code, .terminator = .{
            .return_value = kinds.len + 1,
        } }},
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "raw constant words of every scalar kind build the same aggregate as the direct engine" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try agreeAll(&runtime, try constantsImage(arena.allocator()));
}

const Read = struct { constant: p.Id, index: p.Id, schema: p.Id };

const field_pair_bytes = [_]u8{ 9, 1, 2, 3, 4, 5, 6, 7, 8 };
const field_array_bytes = field_pair_bytes ++ field_pair_bytes ++ field_pair_bytes;
const field_first = [_]u8{ 0x11, 0x44, 0x33, 0x22, 0x11, 3, 'a', 'b', 'c', 0x66, 0x55 } ++
    field_array_bytes ++ [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
const field_second = [_]u8{0x7f} ++ field_array_bytes ++
    [_]u8{ 0xbb, 0xaa, 8, 7, 6, 5, 4, 3, 2, 1 };
const field_recursive = [_]u8{ 5, 1, 6, 0 };
const field_schemas = [_]p.Schema{
    .unit,
    .u64,
    .boolean,
    .u8,
    .u32,
    .bytes,
    .u16,
    .i64,
    .{ .product = &.{ 3, 7 } },
    .{ .array = .{ .element = 8, .length = 3 } },
    .{ .product = &.{ 3, 0, 4, 5, 6, 9, 1 } },
    .{ .product = &.{ 3, 9, 6, 0, 1 } },
    .{ .product = &.{ 3, 13 } },
    .{ .seq = 12 },
    .{ .product = &.{ 3, 0, 4, 6, 9, 1, 1, 6, 3 } },
};
const field_reads = [_]Read{
    .{ .constant = 1, .index = 0, .schema = 3 },
    .{ .constant = 1, .index = 1, .schema = 0 },
    .{ .constant = 1, .index = 2, .schema = 4 },
    .{ .constant = 1, .index = 4, .schema = 6 },
    .{ .constant = 1, .index = 5, .schema = 9 },
    .{ .constant = 1, .index = 6, .schema = 1 },
    .{ .constant = 2, .index = 4, .schema = 1 },
    .{ .constant = 2, .index = 2, .schema = 6 },
    .{ .constant = 3, .index = 0, .schema = 3 },
};
const field_sources = [_]p.Id{ 10, 11, 12 };
const field_result: p.Id = 14;
const field_slots = 2 + 2 * field_reads.len;

const FieldCode = struct {
    slots: [field_slots]p.Id,
    code: [field_slots - 1]ir.Instruction,
    operands: [field_reads.len]p.Id,

    fn fill(self: *FieldCode, arena: std.mem.Allocator) !void {
        self.slots[0] = input_schema;
        for (field_reads, 0..) |read, at| {
            const held: p.Id = 1 + 2 * at;
            self.slots[held] = field_sources[read.constant - 1];
            self.slots[held + 1] = read.schema;
            self.code[2 * at] = .{
                .destination = held,
                .opcode = .constant,
                .immediate = read.constant,
            };
            self.code[2 * at + 1] = .{
                .destination = held + 1,
                .opcode = .field,
                .operands = try arena.dupe(p.Id, &.{held}),
                .immediate = read.index,
            };
            self.operands[at] = held + 1;
        }
        self.slots[field_slots - 1] = field_result;
        self.code[field_slots - 2] = .{
            .destination = field_slots - 1,
            .opcode = .product,
            .operands = &self.operands,
        };
    }
};

fn fieldsImage(arena: std.mem.Allocator) ![]u8 {
    const built = try arena.create(FieldCode);
    try built.fill(arena);
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = field_result, .failure = unit_schema },
        .schemas = &field_schemas,
        .constants = &.{
            .{ .schema = unit_schema, .bytes = &.{} },
            .{ .schema = 10, .bytes = &field_first },
            .{ .schema = 11, .bytes = &field_second },
            .{ .schema = 12, .bytes = &field_recursive },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{
            .slots = &built.slots,
        }, .result = field_result }},
        .blocks = &.{.{ .function = 0, .instructions = &built.code, .terminator = .{
            .return_value = field_slots - 1,
        } }},
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "static and scanned field offsets agree with the direct engine on every field kind" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try agreeAll(&runtime, try fieldsImage(arena.allocator()));
}
