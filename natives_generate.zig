// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const qualification = @import("src/compiled/native_qualification.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.Usage;
    const source = try qualification.manifest(arena);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[1], .data = source });
}
