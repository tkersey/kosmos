// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const boundary = @import("../boundary/host.zig");
const attempts = @import("../semantic/certification.zig");
const projection = @import("../semantic/projection.zig");
const identity = @import("identity.zig");
const w6 = @import("w6.zig");
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const Certification = Diagnostics.Certification;
const a = std.testing.allocator;
const issuer = 9;

fn restore(host: *Host, prepared: boundary.Prepared) !boundary.Resident {
    return host.restore(prepared, a, w6.state, boundary.packaged_root, null).result;
}

fn tier() [32]u8 {
    return identity.digest();
}

fn fixed() [32]u8 {
    return identity.ahead(identity.digest());
}

fn pairOf(artifact: [32]u8, compiler: [32]u8) Certification.Pair {
    return .{ .artifact = artifact, .compiler = compiler, .code = @splat(0) };
}

fn artifactOf(host: *Host, prepared: boundary.Prepared) ![32]u8 {
    return (try Certification.describePrepared(host, prepared)).artifact;
}

fn armedRecord(host: *Host, resident: boundary.Resident) ![]u8 {
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    try Certification.arm(host, resident, key);
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    return (try Certification.evidence(host, resident, a, key)) orelse error.MissingEvidence;
}

fn flipped(record: []const u8) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const steps = try a.dupe(attempts.Step, decoded.value.steps);
    defer a.free(steps);
    const outcome = &steps[0].result.published.outcome;
    outcome[outcome.len - 1] ^= 1;
    var value = decoded.value;
    value.steps = steps;
    return projection.encode(attempts.Record, a, value);
}

test "the ahead-of-time pair differs from T's and both certify W6 agreement on their own pair" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("pair Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("pair preparation");
    const artifact = try artifactOf(host, prepared);
    const planned = (try Certification.planned(host, prepared)).?;
    try std.testing.expectEqualSlices(u8, &fixed(), &planned.compiler);
    try std.testing.expect(!std.mem.eql(u8, &tier(), &fixed()));
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("pair resident");
    const record = try armedRecord(host, resident);
    defer a.free(record);
    const replayed = try Certification.replay(host, prepared, a, record, std.math.maxInt(u64));
    const verdict = replayed.verdict.?;
    try std.testing.expect(verdict == .agreement);
    try std.testing.expectEqualSlices(u8, &fixed(), &verdict.agreement.pair.?.compiler);
    try std.testing.expect(!try Certification.fenced(host, pairOf(artifact, fixed())));
    try std.testing.expect(!try Certification.fenced(host, pairOf(artifact, tier())));
}

test "an injected ahead-of-time discrepancy mints exactly one fence and later residents run T" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("discrepancy Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("discrepancy preparation");
    const artifact = try artifactOf(host, prepared);
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("discrepancy resident");
    const record = try armedRecord(host, resident);
    defer a.free(record);
    const altered = try flipped(record);
    defer a.free(altered);
    const replayed = try Certification.replay(host, prepared, a, altered, std.math.maxInt(u64));
    const verdict = replayed.verdict.?;
    try std.testing.expect(verdict == .mismatch);
    try std.testing.expectEqualSlices(u8, &fixed(), &verdict.mismatch.pair.compiler);
    try Certification.fence(host, verdict);
    try std.testing.expect(try Certification.fenced(host, pairOf(artifact, fixed())));
    try std.testing.expect(!try Certification.fenced(host, pairOf(artifact, tier())));
    const later = try restore(host, prepared);
    defer host.discardResident(later) catch @panic("later resident");
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, later)).executor);
    const executing = (try Certification.executing(host, later)).?;
    try std.testing.expectEqualSlices(u8, &tier(), &executing.compiler);
}

test "a T fence fences the ahead-of-time pair and later residents run base" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("T fence Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("T fence preparation");
    const artifact = try artifactOf(host, prepared);
    try Certification.importFence(host, pairOf(artifact, tier()));
    try std.testing.expect(try Certification.fenced(host, pairOf(artifact, fixed())));
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("T fence resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, resident)).executor);
}

test "an ahead-of-time fence leaves the T pair eligible for new preparations" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("ahead fence Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("ahead fence preparation");
    const artifact = try artifactOf(host, prepared);
    try Certification.importFence(host, pairOf(artifact, fixed()));
    const planned = (try Certification.planned(host, prepared)).?;
    try std.testing.expectEqualSlices(u8, &tier(), &planned.compiler);
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("ahead fence resident");
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, resident)).executor);
    const executing = (try Certification.executing(host, resident)).?;
    try std.testing.expectEqualSlices(u8, &tier(), &executing.compiler);
}
