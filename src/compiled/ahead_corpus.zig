// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const emitter = @import("ahead_generate.zig");

pub const Cases = struct { seeds: []const tables.Corpus, payloads: [2]tables.Tables };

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
    var cases: Cases = .{ .seeds = entries.items, .payloads = undefined };
    for (&cases.payloads, 0..) |*payload, index| {
        payload.* = try compileTables(allocator, try payloadImage(allocator, index == 1));
    }
    try std.zon.stringify.serialize(cases, emitter.compact, out);
}
