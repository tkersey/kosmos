// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const emitter = @import("src/compiled/ahead_generate.zig");
const lineage = @import("src/compiled/ahead_lineage.zig");
const corpus = @import("src/compiled/ahead_corpus.zig");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 4) return emitter.Error.Usage;
    var file = try std.Io.Dir.cwd().createFile(init.io, args[3], .{});
    defer file.close(init.io);
    var buffer: [64 * 1024]u8 = undefined;
    var output = file.writer(init.io, &buffer);
    if (std.mem.startsWith(u8, args[1], "corpus:")) {
        const first = try std.fmt.parseInt(u64, args[1]["corpus:".len..], 10);
        const count = try std.fmt.parseInt(u64, args[2], 10);
        try corpus.corpus(allocator, first, count, &output.interface);
    } else {
        const limit: std.Io.Limit = .limited(1 << 28);
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], allocator, limit);
        const name = args[2];
        if (!std.mem.eql(u8, name, "-")) {
            const core = @import("packaged_runtime").bytes;
            lineage.prove(allocator, bytes, name, core) catch |err| {
                std.debug.print("ahead entry {s} refused: {t}\n", .{ name, err });
                return err;
            };
        }
        try emitter.emit(allocator, bytes, &output.interface);
    }
    try output.interface.flush();
}
