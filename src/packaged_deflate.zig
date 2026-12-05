// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const flate = std.compress.flate;

const artifact_bytes_max: usize = 64 << 20;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 2) {
        std.debug.print("Usage: packaged-deflate ARTIFACT\n", .{});
        return error.InvalidUsage;
    }
    const limit: std.Io.Limit = .limited(artifact_bytes_max);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, args[1], a, limit);
    var buffer: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writer(io, &buffer);
    const window = try a.alloc(u8, flate.max_window_len);
    const compress = try a.create(flate.Compress);
    compress.* = try .init(&output.interface, window, .raw, .best);
    try compress.writer.writeAll(bytes);
    try compress.finish();
    try output.interface.flush();
}
