// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const raw = @import("oracle_raw.zig");
const a = std.testing.allocator;
const recorded = @embedFile("../test/oracle/raw.txt");
const recorded_sha256 = "3b0b6eeac7fde3dbbd18424b9636a7152903a0067653716112cea0cb2bdd3e02";

test "the recorded raw helper-0 states are the committed recording" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(recorded, &digest, .{});
    try std.testing.expectEqualStrings(recorded_sha256, &std.fmt.bytesToHex(digest, .lower));
}

test "the core over T reproduces the raw helper-0 states recorded at its parent" {
    var rows: std.Io.Writer.Allocating = .init(a);
    defer rows.deinit();
    try raw.write(a, &rows.writer);
    const original = recorded[0 .. recorded.len - storageRows().len];
    try std.testing.expectEqualStrings(original, rows.written());
}

test "storage-only raw cuts survive rejected replies and cancellation on both core executors" {
    for (std.enums.values(@import("oracle.zig").Executor)) |executor| {
        var rows: std.Io.Writer.Allocating = .init(a);
        defer rows.deinit();
        try raw.writeStorage(a, &rows.writer, executor);
        try std.testing.expectEqualStrings(storageRows(), rows.written());
    }
}

fn storageRows() []const u8 {
    const start = std.mem.indexOf(u8, recorded, "w6 2 65 run ") orelse return &.{};
    return recorded[start..];
}
