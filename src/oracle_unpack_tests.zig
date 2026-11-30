// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const oracle = @import("oracle.zig");
const scalars = @import("oracle_scalar_tests.zig");
const core = @import("semantic/session.zig");
const a = std.testing.allocator;
const p = data.program;
const ir = data.activation;

const wide_pattern = [_]p.Id{ 3, 0, 4, 5, 6, 8, 9, 7, 10, 2, 1 };
const wide_width = 31;
const wide: [wide_width]p.Id = blk: {
    var fields: [wide_width]p.Id = undefined;
    for (&fields, 0..) |*item, at| item.* = wide_pattern[at % wide_pattern.len];
    break :blk fields;
};
const base_schemas = [_]p.Schema{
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
    .{ .product = &.{ 3, 11 } },
    .{ .seq = 10 },
    .{ .product = &wide },
    .{ .product = &.{ 0, 5, 0 } },
    .{ .product = &.{5} },
    .{ .product = &.{ 8, 9, 10, 0, 13 } },
    .{ .product = &.{0} },
};
const result_schema: p.Id = base_schemas.len;

const Case = struct { source: p.Id, peek: p.Id, seed: u8 };

const cases = [_]Case{
    .{ .source = 12, .peek = 0, .seed = 1 },
    .{ .source = 12, .peek = 15, .seed = 2 },
    .{ .source = 12, .peek = wide_width - 1, .seed = 3 },
    .{ .source = 12, .peek = 3, .seed = 4 },
    .{ .source = 13, .peek = 1, .seed = 5 },
    .{ .source = 13, .peek = 2, .seed = 6 },
    .{ .source = 14, .peek = 0, .seed = 7 },
    .{ .source = 15, .peek = 2, .seed = 8 },
    .{ .source = 15, .peek = 4, .seed = 9 },
    .{ .source = 16, .peek = 0, .seed = 10 },
    .{ .source = 10, .peek = 1, .seed = 11 },
    .{ .source = 8, .peek = 1, .seed = 12 },
};

fn fieldsOf(schema: p.Id) []const p.Id {
    return base_schemas[@intCast(schema)].product;
}

const Pending = struct { schema: p.Id, seed: u8 };
const pending_capacity = 64;

fn push(stack: *[pending_capacity]Pending, count: *usize, item: Pending) void {
    std.debug.assert(count.* < pending_capacity);
    stack[count.*] = item;
    count.* += 1;
}

fn encode(out: *std.ArrayList(u8), arena: std.mem.Allocator, schema: p.Id, seed: u8) !void {
    var stack: [pending_capacity]Pending = undefined;
    var count: usize = 0;
    push(&stack, &count, .{ .schema = schema, .seed = seed });
    while (count > 0) {
        count -= 1;
        const item = stack[count];
        switch (base_schemas[@intCast(item.schema)]) {
            .unit => {},
            .boolean => try out.append(arena, item.seed & 1),
            .u8 => try out.append(arena, item.seed),
            .u16 => try out.appendSlice(arena, &.{ item.seed, item.seed +% 1 }),
            .u32 => try out.appendSlice(arena, &.{ item.seed, 2, 3, item.seed +% 4 }),
            .u64, .i64 => for (0..8) |at| try out.append(arena, item.seed +% @as(u8, @intCast(at))),
            .bytes => {
                const length = item.seed % 5;
                try out.append(arena, length);
                for (0..length) |at| try out.append(arena, 'a' + @as(u8, @intCast(at)));
            },
            .array => |array| for (0..array.length) |back| {
                const at = array.length - 1 - back;
                push(&stack, &count, .{
                    .schema = array.element,
                    .seed = item.seed +% @as(u8, @intCast(at)),
                });
            },
            .seq => {
                try out.append(arena, @intFromBool(item.seed % 3 == 0));
                if (item.seed % 3 == 0) {
                    push(&stack, &count, .{ .schema = 10, .seed = item.seed +% 1 });
                }
            },
            .product => |fields| for (0..fields.len) |back| {
                const at = fields.len - 1 - back;
                push(&stack, &count, .{
                    .schema = fields[at],
                    .seed = item.seed +% @as(u8, @intCast(at)),
                });
            },
            else => unreachable,
        }
    }
}

fn encoded(arena: std.mem.Allocator, case: Case) ![]const u8 {
    var bytes: std.ArrayList(u8) = .empty;
    try encode(&bytes, arena, case.source, case.seed);
    return bytes.items;
}

fn unpackImage(arena: std.mem.Allocator, case: Case, bytes: []const u8) ![]u8 {
    const fields = fieldsOf(case.source);
    const peeked = fields[@intCast(case.peek)];
    var schemas = try arena.alloc(p.Schema, base_schemas.len + 1);
    @memcpy(schemas[0..base_schemas.len], &base_schemas);
    schemas[result_schema] = .{ .product = try arena.dupe(p.Id, &.{ case.source, peeked }) };
    const first: p.Id = 3;
    const peek_slot = first + fields.len;
    const rebuilt = peek_slot + 1;
    const result = rebuilt + 1;
    const slots = try arena.alloc(p.Id, result + 1);
    slots[0] = 1;
    slots[1] = 0;
    slots[2] = case.source;
    for (fields, first..) |field, slot| slots[slot] = field;
    slots[peek_slot] = peeked;
    slots[rebuilt] = case.source;
    slots[result] = result_schema;
    const destinations = try arena.alloc(p.Id, fields.len);
    for (destinations, first..) |*item, slot| item.* = slot;
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = result_schema, .failure = 0 },
        .schemas = schemas,
        .constants = &.{
            .{ .schema = 0, .bytes = &.{} },
            .{ .schema = case.source, .bytes = bytes },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .layout = .{
            .slots = slots,
        }, .result = result_schema }},
        .blocks = &.{
            .{ .function = 0, .instructions = try arena.dupe(ir.Instruction, &.{
                .{ .destination = 2, .opcode = .constant, .immediate = 1 },
                .{
                    .destination = peek_slot,
                    .opcode = .field,
                    .operands = try arena.dupe(p.Id, &.{2}),
                    .immediate = case.peek,
                },
            }), .terminator = .{ .unpack_product = .{
                .value = 2,
                .destinations = destinations,
                .next = .{ .block = 1 },
            } } },
            .{ .function = 0, .instructions = try arena.dupe(ir.Instruction, &.{
                .{ .destination = rebuilt, .opcode = .product, .operands = destinations },
                .{
                    .destination = result,
                    .opcode = .product,
                    .operands = try arena.dupe(p.Id, &.{ rebuilt, peek_slot }),
                },
            }), .terminator = .{ .return_value = result } },
        },
    };
    return data.program_image.encodeAlloc(arena, data.program_image.Image.unhinted(program));
}

test "one pass product unpack agrees with the direct engine at every field position" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (cases) |case|
        try scalars.agreeAll(&runtime, try unpackImage(scratch, case, try encoded(scratch, case)));
}

fn refusal(
    runtime: *const @import("semantic/trusted.zig").Artifact,
    image: []const u8,
) ![2]anyerror {
    var outcomes: [2]anyerror = undefined;
    if (core.Prepared.initWithRuntime(a, image, runtime)) |prepared| {
        var owned = prepared;
        owned.deinit();
        return error.TestUnexpectedResult;
    } else |err| outcomes[0] = err;
    if (core.Prepared.initRealization(a, image, .direct)) |prepared| {
        var owned = prepared;
        owned.deinit();
        return error.TestUnexpectedResult;
    } else |err| outcomes[1] = err;
    return outcomes;
}

test "a malformed unpacked product is refused before any unpack on the core and direct engine" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (cases) |case| {
        const full = try encoded(scratch, case);
        for (0..full.len) |cut| {
            const refused = unpackImage(scratch, case, full[0..cut]);
            if (refused) |_| return error.TestUnexpectedResult else |_| {}
        }
    }
    const case = cases[0];
    const full = try encoded(scratch, case);
    const fields = fieldsOf(case.source);
    const boolean = std.mem.indexOfScalar(p.Id, fields, 2).?;
    var prefix: std.ArrayList(u8) = .empty;
    for (fields[0..boolean], 0..) |field, at|
        try encode(&prefix, scratch, field, case.seed +% @as(u8, @intCast(at)));
    const flag = prefix.items.len;
    try std.testing.expect(full[flag] <= 1);
    const image = try unpackImage(scratch, case, full);
    const at = std.mem.indexOf(u8, image, full).?;
    const changed = try scratch.dupe(u8, image);
    changed[at + flag] = 2;
    const refused = try refusal(&runtime, changed);
    try std.testing.expectEqual(refused[1], refused[0]);
}
