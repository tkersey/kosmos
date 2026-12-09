// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const oracle = @import("src/oracle.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.Usage;
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const a = safe.allocator();
    var corpus = try oracle.Corpus.init(a);
    defer corpus.deinit();
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    var rows: std.Io.Writer.Allocating = .init(a);
    defer rows.deinit();
    var coverage: oracle.Coverage = .{};
    for (corpus.cases) |case| {
        for (oracle.hooks, 0..) |_, hook| for (oracle.quanta) |quantum| {
            const row = try oracle.run(a, &runtimes, case, hook, quantum, .compiled, &coverage);
            try oracle.writeRow(&rows.writer, row);
        };
        try oracle.coverDirect(a, case, &coverage);
    }
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = rows.written() });
    var buffer: [4096]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try std.json.Stringify.value(.{
        .cases = corpus.cases.len,
        .rows = corpus.cases.len * oracle.hooks.len * oracle.quanta.len,
        .coverage = coverage,
    }, .{}, &out.interface);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}
