// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("../root.zig");
const wire = @import("wire.zig");
const a = std.testing.allocator;
const guest = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");
const runtime = @import("packaged_runtime").bytes;
const digest = @import("../semantic/artifact.zig").digest;
const protocol = @import("horos_data").invocation;

test "a supplied runtime occupies only its prepared slot and outlives the temporary admission" {
    const host = try kosmos.Host.create(a, .{ .prepared = 16, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    const identity = digest(runtime);
    try std.testing.expectError(error.RegistryFull, host.admitRuntime(a, runtime, identity));
    const wrong_digest = wire.admitAndPrepare(host, a, guest, runtime, @splat(0), &.{});
    try std.testing.expectError(error.InvalidInput, wrong_digest);
    const invalid_guest = wire.admitAndPrepare(host, a, "", runtime, identity, &.{});
    try std.testing.expectError(error.InvalidInput, invalid_guest);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const refused = wire.admitAndPrepare(host, failing.allocator(), guest, runtime, identity, &.{});
    try std.testing.expectError(error.OutOfMemory, refused);
    try std.testing.expectEqual(0, (try kosmos.Diagnostics.census(host)).prepared);
    var handles: [15]kosmos.Prepared = undefined;
    for (&handles) |*handle| handle.* = try wire.Operations.prepare(host, a, guest, .direct);
    const prepared = try wire.admitAndPrepare(host, a, guest, runtime, identity, &.{});
    try std.testing.expectEqual(16, (try kosmos.Diagnostics.census(host)).prepared);
    try std.testing.expectEqual(0, (try kosmos.Diagnostics.census(host)).runtime);
    const excess = wire.admitAndPrepare(host, a, guest, runtime, identity, &.{});
    try std.testing.expectError(error.RegistryFull, excess);
    const resident = try host.start(prepared, a, &@as([8]u8, @splat(0)), null).result;
    try host.releasePrepared(prepared);
    const replacement = try wire.admitAndPrepare(host, a, guest, runtime, identity, &.{});
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(prepared));
    try host.releasePrepared(replacement);
    for (handles) |handle| try host.releasePrepared(handle);
    const result = try host.publish(resident, .{ .encoded = a }, .none, .{}).result;
    defer a.free(result.outcome.encoded);
    try host.close(resident);
}

fn staged(roots: []const [32]u8) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    for ([_][]const u8{ guest, runtime }) |field| {
        try bytes.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, field.len)));
        try bytes.appendSlice(a, field);
    }
    try bytes.appendSlice(a, &digest(runtime));
    try bytes.appendSlice(a, &std.mem.toBytes(std.mem.nativeToLittle(u64, roots.len)));
    for (roots) |root| try bytes.appendSlice(a, &root);
    return bytes.toOwnedSlice(a);
}

fn describe(host: *kosmos.Host, kind: wire.Info, handle: u64) ![wire.info_bytes]u8 {
    const bytes = try wire.Operations.runtimeInfo(host, kind, .{ .handle = handle }, a);
    defer a.free(bytes);
    try std.testing.expectEqual(wire.info_version, bytes[0]);
    return bytes[0..wire.info_bytes].*;
}

test "profile 6 meters calls and certifies a staged runtime through the owner adapter" {
    const host = try kosmos.Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    const record = try staged(&.{});
    defer a.free(record);
    const trailing = try std.mem.concat(a, u8, &.{ record, &.{0} });
    defer a.free(trailing);
    try std.testing.expectError(error.InvalidInput, wire.Operations.prepareRuntime(host, a, "x"));
    const extended = wire.Operations.prepareRuntime(host, a, trailing);
    try std.testing.expectError(error.InvalidInput, extended);
    const unowned = try wire.Operations.prepareRuntime(host, a, record);
    const plain = try describe(host, .prepared, @backingInt(unowned));
    try std.testing.expectEqual(0, plain[2]);
    try std.testing.expectEqual(0, plain[3]);
    try host.releasePrepared(unowned);
    try wire.Operations.attachOwner(host, .{ .issuer = 9 });
    const prepared = try wire.Operations.prepareRuntime(host, a, record);
    defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
    const planned = try describe(host, .prepared, @backingInt(prepared));
    try std.testing.expectEqual(1, planned[2]);
    try std.testing.expectEqual(0b101, planned[3]);
    const grant: u64 = 1 << 40;
    var call: wire.Call = .{ .objects = a, .allowance = grant };
    const input = std.mem.toBytes(std.mem.nativeToLittle(u64, 37));
    const resident = try wire.Operations.start(host, prepared, a, &input, &call);
    try std.testing.expect(call.work != 0 and call.remaining.? == grant - call.work);
    try std.testing.expectEqual(1, (try describe(host, .resident, @backingInt(resident)))[2]);
    var compiled: u64 = 0;
    var finished = false;
    var sequence: u64 = 1;
    while (!finished) : (sequence += 1) {
        if (sequence == 4096) return error.TooManyPublications;
        const key: wire.Key = .{ .issuer = 9, .sequence = sequence };
        try wire.Operations.arm(host, resident, key);
        call = .{ .objects = a, .allowance = grant };
        const options: wire.Drive = .{ .quantum = 16 };
        const outcome = try wire.Operations.drive(host, resident, a, .none, options, &call);
        defer a.free(outcome);
        try std.testing.expectEqual(grant - call.work, call.remaining.?);
        var decoded = try protocol.decode(protocol.Outcome, a, outcome);
        defer decoded.deinit();
        finished = decoded.value != .progressed;
        const evidence = try wire.Operations.evidence(host, resident, key, a);
        defer a.free(evidence);
        try std.testing.expect(evidence.len != 0);
        call = .{ .objects = a, .allowance = null };
        const budget: wire.Budget = .{ .budget = grant, .measure = 0 };
        const verdict = try wire.Operations.replay(host, prepared, budget, evidence, a, &call);
        defer a.free(verdict);
        try std.testing.expectEqual(wire.verdict_bytes, verdict.len);
        try std.testing.expectEqual(0, verdict[0]);
        try std.testing.expectEqual(sequence, std.mem.readInt(u64, verdict[9..17], .little));
        compiled += std.mem.readInt(u64, verdict[26..34], .little);
        try expectMeasuredReplay(host, prepared, evidence, verdict);
        const absent = try wire.Operations.evidence(host, resident, key, a);
        defer a.free(absent);
        try std.testing.expectEqual(0, absent.len);
    }
    try std.testing.expect(compiled != 0);
    try host.close(resident);
    try std.testing.expectError(error.InvalidInput, wire.Operations.fence(host, "short"));
    try wire.Operations.fence(host, planned[36..132]);
    const fenced = try describe(host, .prepared, @backingInt(prepared));
    try std.testing.expectEqual(0b111, fenced[3]);
    call = .{ .objects = a, .allowance = null };
    const later = try wire.Operations.start(host, prepared, a, &input, &call);
    try std.testing.expectEqual(0, (try describe(host, .resident, @backingInt(later)))[2]);
    try host.discardResident(later);
}

const receipt = @embedFile("../../test/direct/release-9.3.0/receipt.pst3");

test "only checkpoint fields of published outcomes borrow a checkpoint" {
    for ([_]?[]const u8{ null, receipt }) |state| {
        const outcomes = [_]protocol.Outcome{
            .{ .progressed = state },
            .{ .requested = .{ .state = state, .request = receipt } },
            .{ .yielded = state },
        };
        for (outcomes) |outcome| {
            const encoded = try protocol.encodeOwned(protocol.Outcome, a, outcome);
            defer a.free(encoded);
            const found = wire.outcomeCheckpoint(encoded);
            if (state) |expected| {
                const at = std.mem.indexOf(u8, encoded, expected).?;
                try std.testing.expectEqual(encoded[at..].ptr, found.?.ptr);
                try std.testing.expectEqualSlices(u8, expected, found.?);
            } else try std.testing.expectEqual(null, found);
        }
    }
    const others = [_]protocol.Outcome{
        .{ .completed = receipt },
        .{ .failed = .{ .value = receipt } },
        .{ .cancelled = .{ .reason = .{ .bytes = receipt } } },
        .{ .needs_capacity = .{ .arena = .working } },
    };
    for (others) |outcome| {
        const encoded = try protocol.encodeOwned(protocol.Outcome, a, outcome);
        defer a.free(encoded);
        try std.testing.expectEqual(null, wire.outcomeCheckpoint(encoded));
    }
}

test "checkpoint fingerprints distinguish every bit and every prefix of a receipt" {
    const expected = wire.fingerprint(receipt);
    try std.testing.expect(expected != 0);
    try std.testing.expectEqual(@as(u64, 0xef46db3751d8e999), wire.fingerprint(""));
    var changed = receipt[0..receipt.len].*;
    for (&changed, 0..) |*byte, index| {
        try std.testing.expect(wire.fingerprint(receipt[0..index]) != expected);
        for (0..8) |bit| {
            const mask = @as(u8, 1) << @intCast(bit);
            byte.* ^= mask;
            try std.testing.expect(wire.fingerprint(&changed) != expected);
            byte.* ^= mask;
        }
    }
}

fn expectMeasuredReplay(
    host: *kosmos.Host,
    prepared: kosmos.Prepared,
    evidence: []const u8,
    verdict: []const u8,
) !void {
    var call: wire.Call = .{ .objects = a, .allowance = null };
    const refused: wire.Budget = .{ .budget = std.math.maxInt(u64), .measure = 2 };
    const invalid = wire.Operations.replay(host, prepared, refused, evidence, a, &call);
    try std.testing.expectError(error.InvalidInput, invalid);
    const budget: wire.Budget = .{ .budget = std.math.maxInt(u64), .measure = 1 };
    const bytes = try wire.Operations.replay(host, prepared, budget, evidence, a, &call);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, verdict, bytes[0..wire.verdict_bytes]);
    const block = bytes[wire.verdict_bytes..];
    var expected: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(evidence, &expected, .{});
    try std.testing.expectEqualSlices(u8, &expected, block[0..32]);
    try std.testing.expectEqualSlices(u8, verdict[1..17], block[32..48]);
    try std.testing.expectEqual(1, block[48]);
    const Certification = kosmos.Diagnostics.Certification;
    const limit = std.math.maxInt(u64);
    var replayed = try Certification.replay(host, prepared, a, evidence, limit, a);
    defer if (replayed.measurement) |*owned| owned.release(a);
    const measured = replayed.measurement.?.measured();
    const count = std.mem.readInt(u32, block[97..101], .little);
    try std.testing.expectEqual(measured.len, count);
    const steps = std.mem.readInt(u64, verdict[18..26], .little);
    try std.testing.expectEqual(steps, std.mem.readInt(u64, block[89..97], .little));
    var at: usize = wire.measurement_bytes;
    for (measured) |record| {
        const row = block[at..];
        try std.testing.expectEqual(record.step, std.mem.readInt(u64, row[0..8], .little));
        try std.testing.expectEqual(record.work, std.mem.readInt(u64, row[16..24], .little));
        try std.testing.expectEqual(@backingInt(record.result), row[32]);
        at += wire.measured_bytes + std.mem.readInt(u32, row[36..40], .little);
    }
    try std.testing.expectEqual(block.len, at);
    try std.testing.expect(measured.len <= steps);
    try std.testing.expect(measured[measured.len - 1].result == .published);
}

test "a packaged root runs direct on its preparation and its resident in every direct realization" {
    const host = try kosmos.Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    try kosmos.Diagnostics.Certification.attach(host, 5);
    const direct = @backingInt(kosmos.Diagnostics.Certification.Executor.direct);
    for ([_]wire.Realization{ .direct, .lockstep }) |realization| {
        const prepared = try wire.Operations.prepare(host, a, guest, realization);
        defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
        const resident = try host.start(prepared, a, &@as([8]u8, @splat(0)), null).result;
        defer host.discardResident(resident) catch |err| std.debug.panic("{t}", .{err});
        const planned = try describe(host, .prepared, @backingInt(prepared));
        const running = try describe(host, .resident, @backingInt(resident));
        for ([_][wire.info_bytes]u8{ planned, running }) |info| {
            try std.testing.expectEqual(direct, info[2]);
            try std.testing.expectEqual(0b100, info[3]);
        }
    }
}
