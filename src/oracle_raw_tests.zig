// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const raw = @import("oracle_raw.zig");
const a = std.testing.allocator;
const recorded = @embedFile("../test/oracle/raw.txt");
const recorded_sha256 = "a1979c832325f138455a668c2fd85c1c6c2e3d5c9a04df383a5bae30e1b41f8f";

test "the recorded raw helper-0 states are the committed recording" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(recorded, &digest, .{});
    try std.testing.expectEqualStrings(recorded_sha256, &std.fmt.bytesToHex(digest, .lower));
}

test "the core over T reproduces the raw helper-0 states recorded at its parent" {
    var rows: std.Io.Writer.Allocating = .init(a);
    defer rows.deinit();
    try raw.write(a, &rows.writer);
    try std.testing.expectEqualStrings(recorded, rows.written());
}
