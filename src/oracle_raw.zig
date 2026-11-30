// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const oracle = @import("oracle.zig");
const realization = @import("semantic/realization.zig");

pub const hooks = [_]usize{ 0, 3 };
pub const quanta = [_]u64{ 1, 64, 256 };

pub fn write(a: std.mem.Allocator, writer: *std.Io.Writer) !void {
    var corpus = try oracle.Corpus.init(a);
    defer corpus.deinit();
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    for (corpus.cases) |case| for (hooks) |hook| for (quanta) |quantum| {
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        realization.Test.projections = &hash;
        defer realization.Test.projections = null;
        const row = try oracle.run(a, &runtimes, case, hook, quantum, .compiled, null);
        try writer.print("{s} {d} {d} {d} {x}\n", .{
            case.name, hook, quantum, row.cuts, hash.finalResult(),
        });
    };
}
