// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const emitter = @import("ahead_generate.zig");

pub const Element = enum {
    plain,
    counted,
    repeated,

    pub fn shape(element: Element) data.program.Schema {
        return switch (element) {
            .plain => .u8,
            .counted => .bytes,
            .repeated => .{ .product = &.{0} },
        };
    }

    fn literals(element: Element) []const data.program.Literal {
        return if (element == .repeated) &.{.{ .schema = 2, .bytes = &.{3} }} else &.{};
    }
};

pub const Read = struct { element: Element, split: bool };

pub const Pop = struct { element: Element, opcode: data.program.Opcode, kept: bool };

pub const Image = union(enum) {
    payload: bool,
    read: Read,
    pop: Pop,

    pub fn element(image: Image) Element {
        return switch (image) {
            .payload => |counted| if (counted) .counted else .plain,
            .read => |read| read.element,
            .pop => |pop| pop.element,
        };
    }

    pub fn encode(image: Image, allocator: std.mem.Allocator) ![]u8 {
        return switch (image) {
            .payload => |counted| payloadImage(allocator, counted),
            .read => |read| readImage(allocator, read),
            .pop => |pop| popImage(allocator, pop),
        };
    }
};

const pops = [_]data.program.Opcode{ .sequence_pop, .sequence_pop_last };

pub const images = images: {
    const elements = std.enums.values(Element);
    var list: [4 + elements.len * pops.len * 2]Image = undefined;
    list[0..4].* = .{
        .{ .payload = false },
        .{ .payload = true },
        .{ .read = .{ .element = .counted, .split = false } },
        .{ .read = .{ .element = .counted, .split = true } },
    };
    var index: usize = 4;
    for (elements) |element| for (pops) |opcode| for ([_]bool{ false, true }) |kept| {
        list[index] = .{ .pop = .{ .element = element, .opcode = opcode, .kept = kept } };
        index += 1;
    };
    std.debug.assert(index == list.len);
    break :images list;
};

pub const Cases = struct { seeds: []const tables.Corpus, fixtures: [images.len]tables.Tables };

pub fn readImage(allocator: std.mem.Allocator, read: Read) ![]u8 {
    var program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 6, .failure = 0 },
        .schemas = &.{
            .unit,
            read.element.shape(),
            .{ .seq = 1 },
            .u64,
            .{ .sum = &.{ 0, 1 } },
            .{ .sum = &.{ 3, 4 } },
            .{ .product = &.{ 2, 4, 4, 5, 5, 3 } },
        },
        .constants = read.element.literals(),
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{ 0, 1 },
            .layout = .{ .slots = &.{ 2, 3, 3, 4, 5, 5, 6 } },
            .result = 6,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &.{
                .{ .opcode = .sequence_length, .destination = 2, .operands = &.{0} },
                .{ .opcode = .sequence_get, .destination = 3, .operands = &.{ 0, 1 } },
                .{ .opcode = .variant, .destination = 4, .operands = &.{3}, .immediate = 1 },
                .{ .opcode = .variant, .destination = 5, .operands = &.{2} },
                .{ .opcode = .product, .destination = 6, .operands = &.{ 0, 3, 3, 4, 5, 2 } },
            },
            .terminator = .{ .return_value = 6 },
        }},
    };
    var blocks: [6]data.activation.Block = undefined;
    if (read.split) {
        const block = program.blocks[0];
        for (blocks[0..5], 0..) |*target, i| target.* = .{
            .function = 0,
            .instructions = block.instructions[i..][0..1],
            .terminator = .{ .jump = .{ .block = i + 1 } },
        };
        blocks[5] = .{ .function = 0, .instructions = &.{}, .terminator = block.terminator };
        program.blocks = &blocks;
    }
    return data.program_image.encodeAlloc(allocator, .unhinted(program));
}

pub fn popImage(allocator: std.mem.Allocator, pop: Pop) ![]u8 {
    const popped: data.program.Id = if (pop.opcode == .sequence_pop) 6 else 7;
    const result: data.program.Id = if (pop.kept) 8 else popped;
    const kept = [_]data.program.Id{ popped, 2 };
    const schemas = [_]data.program.Schema{
        .unit,
        pop.element.shape(),
        .{ .seq = 1 },
        .u64,
        .{ .sum = &.{ 0, 1 } },
        .{ .product = &.{ 1, 2 } },
        .{ .sum = &.{ 0, 5 } },
        .{ .product = &.{ 2, 4 } },
        .{ .product = &kept },
    };
    const slots = [_]data.program.Id{ 2, 3, 3, popped, result };
    const both = [_]data.activation.Instruction{
        .{ .opcode = .product, .destination = 4, .operands = &.{ 3, 0 } },
    };
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = result, .failure = 0 },
        .schemas = if (pop.kept) &schemas else schemas[0..8],
        .constants = pop.element.literals(),
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{ 0, 1 },
            .layout = .{ .slots = if (pop.kept) &slots else slots[0..4] },
            .result = result,
        }},
        .blocks = &.{ .{
            .function = 0,
            .instructions = &.{.{
                .opcode = .sequence_length,
                .destination = 2,
                .operands = &.{0},
            }},
            .terminator = .{ .jump = .{ .block = 1 } },
        }, .{
            .function = 0,
            .instructions = &.{.{ .opcode = pop.opcode, .destination = 3, .operands = &.{0} }},
            .terminator = .{ .jump = .{ .block = 2 } },
        }, .{
            .function = 0,
            .instructions = if (pop.kept) &both else &.{},
            .terminator = .{ .return_value = if (pop.kept) 4 else 3 },
        } },
    };
    return data.program_image.encodeAlloc(allocator, .unhinted(program));
}

pub fn payloadImage(allocator: std.mem.Allocator, counted: bool) ![]u8 {
    const element: data.program.Schema = if (counted) .bytes else .u8;
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 5, .failure = 3 },
        .schemas = &.{
            .unit,
            element,
            .{ .seq = 1 },
            .u64,
            .{ .sum = &.{ 0, 1 } },
            .{ .product = &.{ 1, 3 } },
        },
        .constants = &.{.{ .schema = 3, .bytes = &.{ 97, 0, 0, 0, 0, 0, 0, 0 } }},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{ 0, 1 },
            .layout = .{ .slots = &.{ 2, 3, 4, 1, 5, 3 } },
            .result = 5,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &.{
                .{ .opcode = .constant, .destination = 5 },
                .{ .opcode = .sequence_get, .destination = 2, .operands = &.{ 0, 1 } },
                .{
                    .opcode = .variant_payload,
                    .destination = 3,
                    .operands = &.{2},
                    .immediate = 1,
                    .failures = &.{.{ .kind = .invalid_variant, .value = 0 }},
                },
                .{ .opcode = .product, .destination = 4, .operands = &.{ 3, 5 } },
            },
            .terminator = .{ .return_value = 4 },
        }},
    };
    return data.program_image.encodeAlloc(allocator, .unhinted(program));
}

fn compileTables(allocator: std.mem.Allocator, image: []const u8) !tables.Tables {
    const admitted = try data.program_image.Admitted.decode(allocator, image);
    const lowered = try lower.compile(allocator, admitted, .{});
    const role = try emitter.Role.init(allocator, lowered);
    return role.of(lowered);
}

pub fn corpus(
    allocator: std.mem.Allocator,
    first: u64,
    count: u64,
    out: *std.Io.Writer,
) !void {
    @setEvalBranchQuota(100_000);
    var entries: std.ArrayList(tables.Corpus) = .empty;
    for (first..first + count) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(allocator, prng.random(), generate.differential);
        try entries.append(allocator, .{ .seed = seed, .tables = try compileTables(
            allocator,
            case.image,
        ) });
        case.deinit(allocator);
    }
    var cases: Cases = .{ .seeds = entries.items, .fixtures = undefined };
    for (&cases.fixtures, images) |*fixture, image| {
        fixture.* = try compileTables(allocator, try image.encode(allocator));
    }
    try std.zon.stringify.serialize(cases, emitter.compact, out);
}
