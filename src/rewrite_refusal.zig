// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("root.zig");
const wire = @import("kernel/wire.zig");
const artifact = @import("semantic/artifact.zig");
const literals = @import("compiled/literals.zig");

pub fn report(
    allocator: std.mem.Allocator,
    guest: []const u8,
    kar: []const u8,
    output: *std.Io.Writer,
) !void {
    const host = try kosmos.Host.create(allocator, .{ .prepared = 1, .resident = 0, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    try kosmos.Diagnostics.Certification.attach(host, 1);
    const digest = artifact.digest(kar);
    const prepared = try wire.admitAndPrepare(host, allocator, guest, kar, digest, &.{digest});
    defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
    const selection = try kosmos.Diagnostics.selection(host, prepared);
    try std.json.Stringify.value(.{
        .selection = selection,
        .limit_bytes = (literals.Extent{}).limit,
    }, .{}, output);
}

pub fn native(allocator: std.mem.Allocator, io: std.Io, guest: []const u8, kar: []const u8) !void {
    var buffer: [1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &buffer);
    try report(allocator, guest, kar, &output.interface);
    try output.interface.writeByte('\n');
    try output.interface.flush();
}
