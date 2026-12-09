// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const lower = @import("lower.zig");
const ahead = @import("ahead.zig");
const generate = @import("ahead_generate.zig");
const lineage = @import("ahead_lineage.zig");
const proof = @import("ahead_proof.zig");
const files = @import("ahead_files");
const a = std.testing.allocator;
const core = @import("packaged_runtime").bytes;
const old_core = @embedFile("../../test/direct/release-9.3.0/semantic-core.kar");
const child = @embedFile("ahead_child");
const grandchild = @embedFile("ahead_grandchild");
const Root = data.analysis_sets.Root;

fn name(bytes: []const u8) [64]u8 {
    return std.fmt.bytesToHex(artifact.digest(bytes), .lower);
}

fn compiledIn(digest: artifact.Digest) bool {
    for (ahead.entries) |*entry| {
        if (std.mem.eql(u8, &entry.artifact, &digest)) return true;
    }
    return false;
}

fn listed(digest: artifact.Digest) bool {
    for (files.entries) |bytes| {
        if (std.mem.eql(u8, &artifact.digest(bytes), &digest)) return true;
    }
    return false;
}

fn refused(bytes: []const u8, entry_name: []const u8) !void {
    if (lineage.prove(a, bytes, entry_name, core)) |_| {
        return error.MutatedEntryProven;
    } else |_| {}
}

test "every compiled-in entry is one listed file and no unlisted ancestor is compiled in" {
    try std.testing.expectEqual(files.entries.len, ahead.entries.len);
    for (files.entries, ahead.entries) |bytes, *entry| {
        try std.testing.expectEqualSlices(u8, &artifact.digest(bytes), &entry.artifact);
    }
    var ancestors: usize = 0;
    for (files.entries ++ [_][]const u8{grandchild}) |bytes| {
        var subject = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
        defer subject.deinit();
        const carried = (try subject.bundle()).lineage orelse continue;
        for ([_]artifact.Digest{ carried.parent, carried.root }) |ancestor| {
            if (listed(ancestor)) continue;
            ancestors += 1;
            try std.testing.expect(!compiledIn(ancestor));
        }
    }
    try std.testing.expect(ancestors >= 2);
}

test "entries on this build's core pass the build-time proof with only their carried lineage" {
    for ([_][]const u8{ core, child, grandchild } ++ files.entries) |bytes| {
        try lineage.prove(a, bytes, &name(bytes), core);
    }
}

test "a mutated entry renamed to its new hash fails the build-time proof" {
    var source = try trusted.Artifact.init(a, grandchild, artifact.digest(grandchild));
    defer source.deinit();
    var bundle = try source.bundle();
    const original = bundle.evidence;
    const evidence = try a.dupe(u8, original);
    defer a.free(evidence);
    for (1..5) |fifth| {
        const at = original.len * fifth / 5;
        evidence[at] ^= 1;
        defer evidence[at] ^= 1;
        bundle.evidence = evidence;
        const mutated = try artifact.encode(a, bundle);
        defer a.free(mutated);
        try std.testing.expectError(
            generate.Error.NameHashMismatch,
            lineage.prove(a, mutated, &name(grandchild), core),
        );
        var tables = std.heap.ArenaAllocator.init(a);
        defer tables.deinit();
        var sink = std.Io.Writer.Discarding.init(&.{});
        try generate.emit(tables.allocator(), mutated, &sink.writer);
        try refused(mutated, &name(mutated));
    }
}

test "an entry on an old core is refused by name" {
    try std.testing.expectError(
        lineage.Error.OldCore,
        lineage.prove(a, old_core, &name(old_core), core),
    );
}

test "every compiled-in entry runs its own program in agreement with T at every park" {
    for (files.entries) |bytes| {
        const result = try proof.entry(a, bytes);
        std.debug.print("{s}: {d} parks, {d} on ahead-of-time code, {d} replies\n", .{
            name(bytes)[0..12],
            result.parks,
            result.bound,
            result.replies,
        });
        try std.testing.expect(result.bound > 0);
        if (std.mem.eql(u8, bytes, child)) try std.testing.expect(result.replies > 0);
    }
}

fn swapRow(compiled: *const lower.Compiled) ![]Root {
    const rows = @constCast(compiled.facts.live);
    for (rows) |row| {
        if (row.len >= 2 and row[0] != row[1]) {
            const mutable = @constCast(row);
            std.mem.swap(Root, &mutable[0], &mutable[1]);
            return mutable;
        }
    }
    return error.NoDistinctRows;
}

test "a planted table mismatch fails the own-program proof" {
    const first = if (files.entries.len > 0) files.entries[0] else return error.SkipZigTest;
    var subject = try proof.Subject.init(a, first);
    defer subject.deinit();
    const code = subject.prepared.plan.?.code.?;
    const bound = code.ahead;
    try std.testing.expect(bound != null);
    const swapped = try swapRow(code.roleImage(.projector).?);
    defer std.mem.swap(Root, &swapped[0], &swapped[1]);
    code.ahead = code.bindAhead();
    defer code.ahead = bound;
    try std.testing.expectEqual(null, code.ahead);
    try std.testing.expectError(proof.Error.AheadUnbound, proof.run(a, &subject.prepared));
}
