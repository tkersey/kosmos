// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const boundary = @import("../boundary/host.zig");
const attempts = @import("../semantic/certification.zig");
const artifact = @import("../semantic/artifact.zig");
const core = @import("../semantic/session.zig");
const identity = @import("identity.zig");
const w6 = @import("w6.zig");
const Host = w6.Public.Host;
const Certification = w6.Public.Diagnostics.Certification;
const Capsule = boundary.Capsule;
const a = std.testing.allocator;
const issuer = 11;
const publications = 6;
const fuels = [_]u64{ 0, 1, 2, 3, 5, 8, 13, 21, 34, 55, 89, 144, 233 };
pub const quanta = [_]u64{ 1, 7, 64, 256 };

pub const Setup = enum { base, compiled, decided };
pub const Runtime = enum { root, child };

const provenance: Capsule.Provenance = .{
    .execution = @splat(3),
    .custody = @splat(4),
    .publication = null,
};

const Restored = struct {
    resident: ?boundary.Resident,
    work: u64,
    remaining: ?u64,
    refusal: ?anyerror,
};

pub const Fixture = struct {
    host: *Host,
    prepared: boundary.Prepared,
    runtime: ?boundary.RuntimeArtifact,

    pub fn init(setup: Setup, runtime: Runtime) !Fixture {
        const host = try Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 2 });
        errdefer host.destroy() catch @panic("fixture Host");
        if (setup != .base) try Certification.attach(host, issuer);
        const child: ?boundary.RuntimeArtifact = switch (runtime) {
            .root => null,
            .child => try admitChild(host),
        };
        errdefer if (child) |owned| host.releaseRuntime(owned) catch @panic("fixture runtime");
        const prepared = if (child) |owned|
            try host.prepareWithRuntime(a, w6.image, owned, .{})
        else
            try host.prepare(a, w6.image, .core);
        errdefer host.releasePrepared(prepared) catch @panic("fixture preparation");
        var fixture: Fixture = .{ .host = host, .prepared = prepared, .runtime = child };
        if (setup == .compiled) try fixture.fenceAhead(prepared);
        return fixture;
    }

    pub fn deinit(self: *Fixture) void {
        self.host.releasePrepared(self.prepared) catch @panic("fixture preparation");
        if (self.runtime) |owned| self.host.releaseRuntime(owned) catch @panic("fixture runtime");
        self.host.destroy() catch @panic("fixture Host");
    }

    pub fn fenceAhead(self: *Fixture, prepared: boundary.Prepared) !void {
        const described = try Certification.describePrepared(self.host, prepared);
        const pair = described.pair orelse return error.MissingPair;
        try Certification.importFence(self.host, .{
            .artifact = pair.artifact,
            .compiler = identity.ahead(identity.digest()),
            .code = pair.code,
        });
    }

    pub fn restore(self: *Fixture) !boundary.Resident {
        const origin = boundary.packaged_root;
        return self.host.restore(self.prepared, a, w6.state, origin, null).result;
    }

    fn restored(self: *Fixture, fuel: ?u64) !Restored {
        const origin = boundary.packaged_root;
        const metered = self.host.restore(self.prepared, a, w6.state, origin, fuel);
        const resident = metered.result catch |err| return .{
            .resident = null,
            .work = metered.work,
            .remaining = metered.remaining,
            .refusal = err,
        };
        return .{
            .resident = resident,
            .work = metered.work,
            .remaining = metered.remaining,
            .refusal = null,
        };
    }

    pub fn discard(self: *Fixture, resident: boundary.Resident) void {
        self.host.discardResident(resident) catch @panic("fixture resident");
    }

    pub fn planned(self: *Fixture) !Certification.Description {
        return Certification.describePrepared(self.host, self.prepared);
    }

    pub fn running(self: *Fixture, resident: boundary.Resident) !Certification.Description {
        return Certification.describeResident(self.host, resident);
    }

    pub fn transcript(self: *Fixture, quantum: u64, fuel: ?u64) ![32]u8 {
        const resident = try self.restore();
        defer self.discard(resident);
        var hash = std.crypto.hash.sha2.Sha256.init(.{});
        for (0..publications) |_| {
            const metered = self.host.publish(resident, .{ .encoded = a }, .none, .{
                .quantum = quantum,
                .base_transitions = fuel,
            });
            hash.update(std.mem.asBytes(&metered.work));
            const remaining: u64 = metered.remaining orelse std.math.maxInt(u64);
            hash.update(std.mem.asBytes(&remaining));
            const published = metered.result catch |err| {
                hash.update(@errorName(err));
                break;
            };
            defer a.free(published.outcome.encoded);
            hash.update(published.outcome.encoded);
            hash.update(std.mem.asBytes(&published.guest_work));
        }
        return hash.finalResult();
    }

    fn cost(self: *Fixture) !u64 {
        const resident = try self.restore();
        defer self.discard(resident);
        const metered = self.host.publish(resident, .{ .encoded = a }, .none, .{ .quantum = 7 });
        a.free((try metered.result).outcome.encoded);
        return metered.work;
    }

    pub fn publishWithin(self: *Fixture, resident: boundary.Resident, grant: ?u64) !void {
        const published = try self.host.publish(resident, .{ .encoded = a }, .none, .{
            .quantum = 7,
            .base_transitions = grant,
        }).result;
        a.free(published.outcome.encoded);
    }

    fn pumpToCut(self: *Fixture, resident: boundary.Resident) !void {
        for (0..1 << 16) |_| switch (try self.host.pump(resident, 64).result) {
            .suspended => {},
            .cut => return,
            .observation, .projection, .closed => return error.TestUnexpectedResult,
        };
        return error.TestUnexpectedResult;
    }

    fn settled(
        self: *Fixture,
        resident: boundary.Resident,
        key: Certification.Key,
        lost: bool,
    ) !attempts.Verdict {
        const record = (try Certification.takeRecord(self.host, resident, a, key)) orelse
            return error.MissingEvidence;
        defer a.free(record);
        var decoded = try attempts.read(a, record);
        defer decoded.deinit();
        try std.testing.expectEqual(lost, decoded.value.lost);
        const budget = std.math.maxInt(u64);
        const replayed =
            try Certification.replay(self.host, self.prepared, a, record, budget, null);
        return replayed.verdict.?;
    }

    fn realized(self: *Fixture, target: boundary.RuntimeArtifact) !boundary.Resident {
        const resident = try self.restore();
        errdefer self.discard(resident);
        const binding = try self.host.runtimeBinding(resident, null).result;
        var switched: u32 = 0;
        const owner: Capsule.SwitchOwner = .{ .context = &switched, .publish = committed };
        const decision = try self.host.realize(
            resident,
            binding,
            target,
            provenance,
            owner,
            .{},
            null,
        ).result;
        try std.testing.expectEqual(.committed, decision);
        try std.testing.expectEqual(1, switched);
        const published = try self.host.publish(resident, .{ .encoded = a }, .none, .{
            .quantum = 7,
        }).result;
        a.free(published.outcome.encoded);
        return resident;
    }
};

fn committed(
    context: *anyopaque,
    _: Capsule.Binding,
    _: []const u8,
    _: []const u8,
) Capsule.SwitchDecision {
    const switched: *u32 = @ptrCast(@alignCast(context));
    switched.* += 1;
    return .committed;
}

fn admitChild(host: *Host) !boundary.RuntimeArtifact {
    var root = try core.builtin(a);
    defer root.deinit();
    const program = try data.program_image.Admitted.decode(a, w6.image);
    defer program.deinit();
    var rewritten = try @import("w6_setup.zig").derived(a, &root, program);
    defer rewritten.deinit();
    const bytes = try artifact.encode(a, try rewritten.bundle());
    defer a.free(bytes);
    return host.admitRuntime(a, bytes, artifact.digest(bytes));
}

pub fn expectPair(described: Certification.Description, compiler: [32]u8) !void {
    const pair = described.pair orelse return error.MissingPair;
    try std.testing.expectEqualSlices(u8, &compiler, &pair.compiler);
    try std.testing.expectEqualSlices(u8, &described.artifact, &pair.artifact);
}

pub fn expectSame(expected: Certification.Description, actual: Certification.Description) !void {
    try std.testing.expectEqual(expected.executor, actual.executor);
    try std.testing.expectEqualSlices(u8, &expected.artifact, &actual.artifact);
    try std.testing.expectEqual(expected.pair, actual.pair);
}

test "executor row: an ordinary rewritten child runs compiled with nothing bound ahead" {
    var child = try Fixture.init(.decided, .child);
    defer child.deinit();
    var reference = try Fixture.init(.base, .child);
    defer reference.deinit();
    const planned = try child.planned();
    try std.testing.expectEqual(.compiled, planned.executor);
    try expectPair(planned, identity.digest());
    try std.testing.expectEqual(.base, (try reference.planned()).executor);
    const resident = try child.restore();
    defer child.discard(resident);
    try expectSame(planned, try child.running(resident));
    for (quanta) |quantum| {
        try std.testing.expectEqual(
            try reference.transcript(quantum, null),
            try child.transcript(quantum, null),
        );
    }
}

test "executor row: fuel never changes the decision and low-fuel runs equal base" {
    const rows = .{
        .{ Setup.decided, Runtime.root },
        .{ Setup.compiled, Runtime.root },
        .{ Setup.decided, Runtime.child },
    };
    inline for (rows) |row| {
        var fixture = try Fixture.init(row[0], row[1]);
        defer fixture.deinit();
        var reference = try Fixture.init(.base, row[1]);
        defer reference.deinit();
        const decided = try fixture.planned();
        try std.testing.expect(decided.pair != null);
        for (fuels) |fuel| {
            const expected = try reference.restored(fuel);
            defer if (expected.resident) |resident| reference.discard(resident);
            const actual = try fixture.restored(fuel);
            defer if (actual.resident) |resident| fixture.discard(resident);
            try std.testing.expectEqual(expected.refusal, actual.refusal);
            try std.testing.expectEqual(expected.work, actual.work);
            try std.testing.expectEqual(expected.remaining, actual.remaining);
            if (actual.resident) |resident| try expectSame(decided, try fixture.running(resident));
            try expectSame(decided, try fixture.planned());
            try std.testing.expectEqual(
                try reference.transcript(7, fuel),
                try fixture.transcript(7, fuel),
            );
        }
    }
}

test "executor row: an unfinishable hard grant keeps the executor and its attempt agrees" {
    var reference = try Fixture.init(.base, .root);
    defer reference.deinit();
    const full = try reference.cost();
    inline for (.{ Setup.decided, Setup.compiled }) |setup| {
        var fixture = try Fixture.init(setup, .root);
        defer fixture.deinit();
        const resident = try fixture.restore();
        defer fixture.discard(resident);
        const decided = try fixture.planned();
        try expectSame(decided, try fixture.running(resident));
        for ([_]u64{ 1, full / 2, full - 1 }, 1..) |grant, sequence| {
            const key: Certification.Key = .{ .issuer = issuer, .sequence = sequence };
            try Certification.arm(fixture.host, resident, key);
            try std.testing.expectError(error.Limit, fixture.publishWithin(resident, grant));
            try expectSame(decided, try fixture.running(resident));
            const verdict = try fixture.settled(resident, key, false);
            try std.testing.expect(verdict == .agreement);
            try std.testing.expectEqual(decided.pair, verdict.agreement.pair);
        }
        try fixture.publishWithin(resident, null);
        try expectSame(decided, try fixture.running(resident));
    }
}

test "executor row: a fence that moves a resident off its attempt's pair closes it incomplete" {
    inline for (.{ Setup.decided, Setup.compiled }) |setup| {
        var fixture = try Fixture.init(setup, .root);
        defer fixture.deinit();
        const resident = try fixture.restore();
        defer fixture.discard(resident);
        const opened = try fixture.running(resident);
        const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
        try Certification.arm(fixture.host, resident, key);
        try fixture.host.beginAdvance(resident, .none, 7, null).result;
        try std.testing.expect(try fixture.host.pump(resident, 64).result == .suspended);
        try Certification.importFence(fixture.host, opened.pair.?);
        try fixture.pumpToCut(resident);
        const published = try fixture.host.publish(resident, .{ .encoded = a }, .none, .{
            .quantum = 0,
            .evidence = .held,
        }).result;
        a.free(published.outcome.encoded);
        const moved = try fixture.running(resident);
        const planned = try fixture.planned();
        try std.testing.expectEqual(planned.executor, moved.executor);
        try std.testing.expectEqualSlices(u8, &planned.artifact, &moved.artifact);
        try std.testing.expectEqual(moved.pair orelse opened.pair, planned.pair);
        try std.testing.expect(!std.meta.eql(opened.pair, moved.pair));
        const verdict = try fixture.settled(resident, key, true);
        try std.testing.expect(verdict == .incomplete);
    }
}

test "executor row: a compiled fence makes later preparations plan base, never pending" {
    var fixture = try Fixture.init(.compiled, .root);
    defer fixture.deinit();
    const resident = try fixture.restore();
    defer fixture.discard(resident);
    const opened = try fixture.running(resident);
    try std.testing.expectEqual(.compiled, opened.executor);
    try Certification.importFence(fixture.host, opened.pair.?);
    const later = try fixture.host.prepare(a, w6.image, .core);
    defer fixture.host.releasePrepared(later) catch @panic("later preparation");
    const planned = try Certification.describePrepared(fixture.host, later);
    try std.testing.expectEqual(.base, planned.executor);
    try std.testing.expect(planned.fenced and std.meta.eql(planned.pair, opened.pair));
    try expectSame(planned, try fixture.planned());
}

test "executor row: rehydrating into another target decides for that target under Host fences" {
    var fixture = try Fixture.init(.decided, .child);
    defer fixture.deinit();
    const root = try fixture.host.prepare(a, w6.image, .core);
    defer fixture.host.releasePrepared(root) catch @panic("target preparation");
    const target = try fixture.host.retainRuntime(root);
    defer fixture.host.releaseRuntime(target) catch @panic("target runtime");
    const decided = try Certification.describePrepared(fixture.host, root);
    const child = try fixture.planned();
    try std.testing.expect(!std.mem.eql(u8, &decided.artifact, &child.artifact));
    const unfenced = try fixture.realized(target);
    defer fixture.discard(unfenced);
    try expectSame(decided, try fixture.running(unfenced));
    try fixture.fenceAhead(root);
    try expectSame(child, try fixture.planned());
    const fenced = try fixture.realized(target);
    defer fixture.discard(fenced);
    const live = try fixture.running(fenced);
    try std.testing.expectEqual(.compiled, live.executor);
    try std.testing.expectEqualSlices(u8, &decided.artifact, &live.artifact);
    try expectPair(live, identity.digest());
    try std.testing.expect(!live.fenced);
}

test "a decision after a committed fence the host has not yet seen honours the fence" {
    var fixture = try Fixture.init(.compiled, .root);
    defer fixture.deinit();
    var unfollowed = try Fixture.init(.compiled, .root);
    defer unfollowed.deinit();
    const fences = try Certification.Fences.create(a);
    defer fences.release();
    try Certification.follow(fixture.host, fences);
    const resident = try fixture.restore();
    defer fixture.discard(resident);
    const opened = try fixture.running(resident);
    try std.testing.expectEqual(.compiled, opened.executor);
    fences.commit(opened.pair.?);
    try std.testing.expectEqual(.compiled, (try unfollowed.planned()).executor);
    const planned = try fixture.planned();
    try std.testing.expectEqual(.base, planned.executor);
    try std.testing.expect(planned.fenced);
    const reopened = try fixture.restore();
    defer fixture.discard(reopened);
    try std.testing.expectEqual(.base, (try fixture.running(reopened)).executor);
    try fixture.publishWithin(resident, null);
    try std.testing.expectEqual(.base, (try fixture.running(resident)).executor);
}

test "an uncommitted or rolled-back fence never reaches a decision" {
    var importer = try Fixture.init(.compiled, .root);
    defer importer.deinit();
    var follower = try Fixture.init(.compiled, .root);
    defer follower.deinit();
    const fences = try Certification.Fences.create(a);
    defer fences.release();
    try Certification.follow(importer.host, fences);
    try Certification.follow(follower.host, fences);
    const pair = (try follower.planned()).pair.?;
    try Certification.importFence(importer.host, pair);
    try std.testing.expectEqual(.base, (try importer.planned()).executor);
    try std.testing.expectEqual(.compiled, (try follower.planned()).executor);
    const resident = try follower.restore();
    defer follower.discard(resident);
    try std.testing.expectEqual(.compiled, (try follower.running(resident)).executor);
    try follower.publishWithin(resident, null);
    try std.testing.expectEqual(.compiled, (try follower.running(resident)).executor);
}
