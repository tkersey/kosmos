// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const cases = @import("src/compiled/typing_cases.zig");

const Writer = struct {
    out: *std.Io.Writer,

    fn frame(self: Writer, bytes: []const u8) !void {
        try self.out.writeInt(u32, @intCast(bytes.len), .little);
        try self.out.writeAll(bytes);
    }

    pub fn case(self: Writer, arguments: []const u8, expected: cases.Outcome) !void {
        try self.out.writeByte(1);
        try self.frame(arguments);
        try self.out.writeByte(@intFromBool(expected.failed));
        try self.frame(expected.bytes);
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    var buffer: [1 << 16]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const writer: Writer = .{ .out = &stdout.interface };
    var enumeration: cases.Enumeration = try .init(allocator);
    defer enumeration.deinit();
    try enumeration.run();
    for (enumeration.typings.items) |*typing| {
        if (typing.opcode != .blob_slice and typing.opcode != .blob_span) continue;
        var built: cases.Image = .{};
        const image = try built.encode(allocator, typing);
        defer allocator.free(image);
        try writer.out.writeByte(0);
        try writer.frame(image);
        var crafted: cases.Crafted(Writer) = .{
            .allocator = allocator,
            .typing = typing,
            .visitor = writer,
        };
        defer crafted.deinit();
        try crafted.run();
    }
    try stdout.interface.flush();
}
