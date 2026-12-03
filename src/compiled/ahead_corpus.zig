// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const emitter = @import("ahead_generate.zig");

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
        const admitted = try data.program_image.Admitted.decode(allocator, case.image);
        const lowered = try lower.compile(allocator, admitted, .{});
        const role = try emitter.Role.init(allocator, lowered);
        try entries.append(allocator, .{ .seed = seed, .tables = role.of(lowered) });
        case.deinit(allocator);
    }
    try std.zon.stringify.serialize(entries.items, emitter.compact, out);
}
