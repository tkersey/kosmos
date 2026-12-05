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

fn armedRecord(host: *Host, resident: boundary.Resident, sequence: u64) ![]u8 {
    const key: Certification.Key = .{ .issuer = issuer, .sequence = sequence };
    try Certification.arm(host, resident, key);
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    const sealed = published.evidence orelse return error.MissingEvidence;
    std.debug.assert(std.meta.eql(sealed.key, key));
    return sealed.record;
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

fn agreement(host: *Host, prepared: boundary.Prepared, sequence: u64) !Certification.Pair {
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("agreement resident");
    const record = try armedRecord(host, resident, sequence);
    defer a.free(record);
    const replayed = try Certification.replay(
        host,
        prepared,
        a,
        record,
        std.math.maxInt(u64),
        null,
    );
    const verdict = replayed.verdict.?;
    try std.testing.expect(verdict == .agreement);
    return verdict.agreement.pair.?;
}

test "the ahead-of-time pair differs from T's and each certifies W6 agreement on its own pair" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("pair Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("pair preparation");
    const artifact = try artifactOf(host, prepared);
    const planned = (try Certification.planned(host, prepared)).?;
    try std.testing.expectEqualSlices(u8, &fixed(), &planned.compiler);
    try std.testing.expect(!std.mem.eql(u8, &tier(), &fixed()));
    const ahead_pair = try agreement(host, prepared, 1);
    try std.testing.expectEqualSlices(u8, &fixed(), &ahead_pair.compiler);
    try std.testing.expect(!try Certification.fenced(host, pairOf(artifact, fixed())));
    try std.testing.expect(!try Certification.fenced(host, pairOf(artifact, tier())));
    try Certification.importFence(host, pairOf(artifact, fixed()));
    const tier_pair = try agreement(host, prepared, 2);
    try std.testing.expectEqualSlices(u8, &tier(), &tier_pair.compiler);
    try std.testing.expectEqualSlices(u8, &ahead_pair.artifact, &tier_pair.artifact);
    try std.testing.expectEqualSlices(u8, &ahead_pair.code, &tier_pair.code);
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
    const record = try armedRecord(host, resident, 1);
    defer a.free(record);
    const altered = try flipped(record);
    defer a.free(altered);
    const replayed = try Certification.replay(
        host,
        prepared,
        a,
        altered,
        std.math.maxInt(u64),
        null,
    );
    const verdict = replayed.verdict.?;
    try std.testing.expect(verdict == .mismatch);
    try std.testing.expectEqualSlices(u8, &fixed(), &verdict.mismatch.pair.?.compiler);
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

test "a T fence retires ahead-of-time code from running residents whose records name its pair" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("running fence Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("running fence preparation");
    const artifact = try artifactOf(host, prepared);
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("running fence resident");
    const executing = (try Certification.executing(host, resident)).?;
    try std.testing.expectEqualSlices(u8, &fixed(), &executing.compiler);
    const record = try armedRecord(host, resident, 1);
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    try std.testing.expectEqualSlices(u8, &fixed(), &decoded.value.pair.?.compiler);
    try Certification.importFence(host, pairOf(artifact, tier()));
    try std.testing.expect(try Certification.fenced(host, pairOf(artifact, fixed())));
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, resident)).executor);
    try std.testing.expectEqual(null, try Certification.executing(host, resident));
}

const Capsule = boundary.Capsule;
const provenance: Capsule.Provenance = .{
    .execution = @splat(1),
    .custody = @splat(2),
    .publication = null,
};

const Custody = struct {
    claimed: u32 = 0,
    switched: u32 = 0,

    fn claim(
        context: *anyopaque,
        _: Capsule.Reference,
        _: Capsule.Record,
        _: Capsule.Reference,
    ) Capsule.ClaimError!void {
        const self: *Custody = @ptrCast(@alignCast(context));
        self.claimed += 1;
    }

    fn publish(
        context: *anyopaque,
        _: Capsule.Binding,
        _: []const u8,
        _: []const u8,
    ) Capsule.SwitchDecision {
        const self: *Custody = @ptrCast(@alignCast(context));
        self.switched += 1;
        return .committed;
    }

    fn verifier(self: *Custody) Capsule.Verifier {
        return .{ .context = self, .claim = claim };
    }

    fn owner(self: *Custody) Capsule.SwitchOwner {
        return .{ .context = self, .publish = publish };
    }
};

fn expectTierPair(host: *Host, resident: boundary.Resident) !void {
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, resident)).executor);
    const executing = (try Certification.executing(host, resident)).?;
    try std.testing.expectEqualSlices(u8, &tier(), &executing.compiler);
}

fn restoredFrom(
    host: *Host,
    prepared: boundary.Prepared,
    resident: boundary.Resident,
    kind: Capsule.Kind,
    custody: *Custody,
) !boundary.Resident {
    const receipt = try host.publishCapsule(resident, a, kind, provenance, null).result;
    defer a.free(receipt.capsule);
    try host.transferCapsule(resident, receipt, kind);
    const verifier = custody.verifier();
    return host.restoreCapsule(prepared, a, receipt.capsule, verifier, null, .{}, null).result;
}

test "with only the ahead-of-time pair fenced, capsule restore and rehydration run T's pair" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 1 });
    defer host.destroy() catch @panic("continuation Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("continuation preparation");
    const artifact = try artifactOf(host, prepared);
    try Certification.importFence(host, pairOf(artifact, fixed()));
    var custody: Custody = .{};
    var resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("continuation resident");
    try expectTierPair(host, resident);
    for ([_]Capsule.Kind{ .outer_execution, .guest_cut }, 1..) |kind, claims| {
        resident = try restoredFrom(host, prepared, resident, kind, &custody);
        try std.testing.expectEqual(claims, custody.claimed);
        try expectTierPair(host, resident);
    }
    const binding = try host.runtimeBinding(resident, null).result;
    const runtime = try host.retainRuntime(prepared);
    defer host.releaseRuntime(runtime) catch @panic("continuation runtime");
    const decision = try host.realize(
        resident,
        binding,
        runtime,
        provenance,
        custody.owner(),
        .{},
        null,
    ).result;
    try std.testing.expectEqual(.committed, decision);
    try std.testing.expectEqual(1, custody.switched);
    try expectTierPair(host, resident);
}
