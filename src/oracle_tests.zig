// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const oracle = @import("oracle.zig");
const a = std.testing.allocator;
const recorded = @embedFile("../test/oracle/digests.txt");
const recorded_sha256 = "7a792ae87aa46617dd0d5a8f1cab4df5bc50ad86f909165f89382578eb821db5";

fn firstMismatch(expected: []const u8, actual: []const u8) ?usize {
    var left = std.mem.splitScalar(u8, expected, '\n');
    var right = std.mem.splitScalar(u8, actual, '\n');
    var line: usize = 0;
    while (left.next()) |want| : (line += 1) {
        const have = right.next() orelse return line;
        if (!std.mem.eql(u8, want, have)) return line;
    }
    return if (right.next() == null) null else line;
}

test "the recorded oracle digests are the committed recording" {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(recorded, &digest, .{});
    try std.testing.expectEqualStrings(recorded_sha256, &std.fmt.bytesToHex(digest, .lower));
}

test "the core over T reproduces every recorded row and covers the corpus" {
    var corpus = try oracle.Corpus.init(a);
    defer corpus.deinit();
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    var rows: std.Io.Writer.Allocating = .init(a);
    defer rows.deinit();
    var raw: std.Io.Writer.Allocating = .init(a);
    defer raw.deinit();
    var coverage: oracle.Coverage = .{};
    for (corpus.cases) |case| {
        for (oracle.hooks, 0..) |_, hook| {
            var prepared = try oracle.prepare(a, &runtimes, case, hook, .compiled);
            defer prepared.deinit();
            for (oracle.quanta) |quantum| {
                const row = try @import("oracle_raw.zig").run(
                    a,
                    &prepared,
                    case,
                    hook,
                    quantum,
                    &coverage,
                    &raw.writer,
                );
                try oracle.writeRow(&rows.writer, row);
            }
        }
        try oracle.coverDirect(a, case, &coverage);
    }
    try std.testing.expectEqual(null, firstMismatch(recorded, rows.written()));
    try @import("oracle_raw_tests.zig").expectOriginal(raw.written());
    try std.testing.expectEqual(null, coverage.missing());
}

test "the core over base reproduces the recorded rows of its subset" {
    var corpus = try oracle.Corpus.init(a);
    defer corpus.deinit();
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    var compared: usize = 0;
    for (corpus.cases) |case| for (oracle.hooks, 0..) |_, hook| {
        var prepared = try oracle.prepare(a, &runtimes, case, hook, .base);
        defer prepared.deinit();
        for (oracle.quanta) |quantum| {
            const expected = lines.next() orelse return error.MissingRecordedRow;
            if (!oracle.baseSelected(case, quantum)) continue;
            const row = try oracle.drive(a, &prepared, case, hook, quantum, null, null);
            var line: std.Io.Writer.Allocating = .init(a);
            defer line.deinit();
            try oracle.writeRow(&line.writer, row);
            const written = line.written();
            try std.testing.expectEqualStrings(expected, written[0 .. written.len - 1]);
            compared += 1;
        }
    };
    try std.testing.expect(compared >= 50 * oracle.hooks.len);
}

test "a changed recorded byte is a mismatch on its line" {
    const copy = try a.dupe(u8, recorded);
    defer a.free(copy);
    const line = 7;
    var at: usize = 0;
    for (0..line) |_| at = std.mem.indexOfScalarPos(u8, copy, at, '\n').? + 1;
    const end = std.mem.indexOfScalarPos(u8, copy, at, '\n').?;
    copy[end - 1] = if (copy[end - 1] == '0') '1' else '0';
    try std.testing.expectEqual(line, firstMismatch(recorded, copy));
    try std.testing.expectEqual(null, firstMismatch(recorded, recorded));
}

test "a W6-only corpus misses the coverage rule" {
    var corpus = try oracle.Corpus.init(a);
    defer corpus.deinit();
    var runtimes = try oracle.Runtimes.init(a);
    defer runtimes.deinit();
    const w6 = corpus.cases[0];
    try std.testing.expectEqualStrings("w6", w6.name);
    var coverage: oracle.Coverage = .{};
    for (oracle.hooks, 0..) |_, hook| {
        _ = try oracle.run(a, &runtimes, w6, hook, 256, .compiled, &coverage);
    }
    try oracle.coverDirect(a, w6, &coverage);
    try std.testing.expect(coverage.missing() != null);
}

test {
    _ = @import("oracle_edge_tests.zig");
}
