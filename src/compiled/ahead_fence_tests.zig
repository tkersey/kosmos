// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const boundary = @import("../boundary/host.zig");
const identity = @import("identity.zig");
const w6 = @import("w6.zig");
const Host = w6.Public.Host;
const Certification = w6.Public.Diagnostics.Certification;
const Pair = Certification.Pair;
const a = std.testing.allocator;
const issuer = 9;
const capacity = 64;
const artifacts_max = capacity + 3;
const probes_max = 2 * artifacts_max;

fn tier() [32]u8 {
    return identity.digest();
}

fn fixed() [32]u8 {
    return identity.ahead(identity.digest());
}

fn artifactAt(index: usize) [32]u8 {
    var digest: [32]u8 = @splat(0x5a);
    std.mem.writeInt(u64, digest[0..8], index, .little);
    return digest;
}

fn pairOf(artifact: [32]u8, compiler: [32]u8) Pair {
    return .{ .artifact = artifact, .compiler = compiler, .code = @splat(0) };
}

fn idOf(pair: Pair) [96]u8 {
    return pair.artifact ++ pair.compiler ++ pair.code;
}

fn lessById(_: void, left: Pair, right: Pair) bool {
    return std.mem.order(u8, &idOf(left), &idOf(right)) == .lt;
}

fn lessKey(_: void, left: [64]u8, right: [64]u8) bool {
    return std.mem.order(u8, &left, &right) == .lt;
}

const Fences = struct {
    saturated: bool,
    count: usize = 0,
    listed: [capacity][64]u8 = @splat(@splat(0)),
    fenced: [probes_max]bool = @splat(false),
};

fn fencesOf(host: *Host, probes: []const Pair) !Fences {
    const owner = boundary.Access(Host).state(host);
    var result: Fences = .{ .saturated = try saturatedOf(host) };
    if (!owner.saturated) {
        result.count = owner.fence_count;
        const listed = owner.fences[0..owner.fence_count];
        for (listed, result.listed[0..listed.len]) |pair, *key| {
            key.* = pair.artifact ++ pair.compiler;
        }
        std.mem.sort([64]u8, result.listed[0..listed.len], {}, lessKey);
    }
    for (probes, result.fenced[0..probes.len]) |probe, *fenced| {
        fenced.* = try Certification.fenced(host, probe);
    }
    return result;
}

fn saturatedOf(host: *Host) !bool {
    _ = try Certification.fenced(host, pairOf(artifactAt(0), tier()));
    return boundary.Access(Host).state(host).saturated;
}

/// A Host learns fences by importing them or by following a log of committed fences.
const Source = enum { imported, followed };

fn openHost(arrivals: []const Pair, source: Source) !*Host {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 0, .runtime = 0 });
    errdefer host.destroy() catch @panic("fence Host");
    try Certification.attach(host, issuer);
    if (source == .imported) {
        for (arrivals) |pair| try Certification.importFence(host, pair);
        return host;
    }
    const fences = try Certification.Fences.create(a);
    defer fences.release();
    for (arrivals) |pair| fences.commit(pair);
    try Certification.follow(host, fences);
    return host;
}

const Observation = struct {
    fences: Fences,
    planned: ?Pair,
    described: Certification.Description,
};

fn observe(arrivals: []const Pair, probes: []const Pair, source: Source) !Observation {
    const host = try openHost(arrivals, source);
    defer host.destroy() catch @panic("fence Host");
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("fence preparation");
    return .{
        .fences = try fencesOf(host, probes),
        .planned = try Certification.planned(host, prepared),
        .described = try Certification.describePrepared(host, prepared),
    };
}

fn unrelatedArtifact() ![32]u8 {
    const host = try openHost(&.{}, .imported);
    defer host.destroy() catch @panic("unrelated Host");
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("unrelated preparation");
    return (try Certification.describePrepared(host, prepared)).artifact;
}

const subject = capacity + 1;

fn arrivalsOf(
    buffer: []Pair,
    unrelated: usize,
    first: [32]u8,
    second: [32]u8,
    extra: usize,
) []Pair {
    for (buffer[0..unrelated], 0..) |*pair, index| {
        pair.* = pairOf(artifactAt(index), if (index % 2 == 0) tier() else fixed());
    }
    buffer[unrelated] = pairOf(artifactAt(subject), first);
    buffer[unrelated + 1] = pairOf(artifactAt(subject), second);
    for (buffer[unrelated + 2 ..][0..extra], unrelated..) |*pair, index| {
        pair.* = pairOf(artifactAt(index), tier());
    }
    return buffer[0 .. unrelated + 2 + extra];
}

fn probesOf(buffer: []Pair, w6_artifact: [32]u8) []const Pair {
    for (0..artifacts_max - 1) |index| {
        buffer[2 * index] = pairOf(artifactAt(index), tier());
        buffer[2 * index + 1] = pairOf(artifactAt(index), fixed());
    }
    buffer[probes_max - 2] = pairOf(w6_artifact, tier());
    buffer[probes_max - 1] = pairOf(w6_artifact, fixed());
    return buffer[0..probes_max];
}

fn observeOrders(
    unrelated: usize,
    extra: usize,
    probes: []const Pair,
) ![6]Observation {
    var compiled_first: [capacity + 3]Pair = undefined;
    var ahead_first: [capacity + 3]Pair = undefined;
    const forward = arrivalsOf(&compiled_first, unrelated, tier(), fixed(), extra);
    const backward = arrivalsOf(&ahead_first, unrelated, fixed(), tier(), extra);
    const reopened = try a.dupe(Pair, forward);
    defer a.free(reopened);
    std.mem.sort(Pair, reopened, {}, lessById);
    const orders = [_][]const Pair{ forward, backward, reopened };
    var observed: [6]Observation = undefined;
    for ([_]Source{ .imported, .followed }, 0..) |source, index| {
        for (orders, observed[3 * index ..][0..3]) |order, *each|
            each.* = try observe(order, probes, source);
    }
    return observed;
}

test "an artifact's two fences after 63 others list and decide the same in either order" {
    var buffer: [probes_max]Pair = undefined;
    const probes = probesOf(&buffer, try unrelatedArtifact());
    const observed = try observeOrders(capacity - 1, 0, probes);
    for (observed) |each| {
        try std.testing.expect(!each.fences.saturated);
        try std.testing.expectEqual(capacity, each.fences.count);
        try std.testing.expectEqualSlices(u8, &fixed(), &each.planned.?.compiler);
        try std.testing.expectEqual(.ahead, each.described.executor);
        try std.testing.expect(!each.described.fenced);
        try std.testing.expect(!each.fences.fenced[probes_max - 2]);
        try std.testing.expect(!each.fences.fenced[probes_max - 1]);
        try std.testing.expect(each.fences.fenced[2 * subject]);
        try std.testing.expect(each.fences.fenced[2 * subject + 1]);
        try std.testing.expectEqualDeep(observed[0], each);
    }
}

test "the sixty-fifth listed fence saturates the Host in either order and on reopen" {
    var buffer: [probes_max]Pair = undefined;
    const probes = probesOf(&buffer, try unrelatedArtifact());
    for ([_][2]usize{ .{ capacity - 1, 1 }, .{ capacity, 0 } }) |shape| {
        const observed = try observeOrders(shape[0], shape[1], probes);
        for (observed) |each| {
            try std.testing.expect(each.fences.saturated);
            try std.testing.expectEqual(null, each.planned);
            try std.testing.expectEqual(.base, each.described.executor);
            for (each.fences.fenced) |fenced| try std.testing.expect(fenced);
            try std.testing.expectEqualDeep(observed[0], each);
        }
    }
    var compiled_first: [capacity + 3]Pair = undefined;
    var ahead_first: [capacity + 3]Pair = undefined;
    const forward = arrivalsOf(&compiled_first, capacity - 1, tier(), fixed(), 1);
    const backward = arrivalsOf(&ahead_first, capacity - 1, fixed(), tier(), 1);
    for ([_][]const Pair{ forward, backward }) |arrivals| {
        const host = try openHost(&.{}, .imported);
        defer host.destroy() catch @panic("arrival Host");
        const follower = try openHost(&.{}, .followed);
        defer follower.destroy() catch @panic("following Host");
        const fences = try Certification.Fences.create(a);
        defer fences.release();
        try Certification.follow(follower, fences);
        for (arrivals, 1..) |pair, arrived| {
            try Certification.importFence(host, pair);
            fences.commit(pair);
            try std.testing.expectEqual(arrived == arrivals.len, try saturatedOf(host));
            try std.testing.expectEqual(arrived == arrivals.len, try saturatedOf(follower));
        }
    }
}

const Mask = enum(u2) { compiled = 1, ahead = 2, both = 3 };

fn expectedFenced(mask: Mask, compiler: enum { compiled, ahead }) bool {
    return switch (compiler) {
        .compiled => mask != .ahead,
        .ahead => true,
    };
}

test "every permutation of a generated fence set gives the same fences and saturation" {
    var prng: std.Random.DefaultPrng = .init(0x6b2d_f3a1_0c47_e955);
    const random = prng.random();
    var masks: [artifacts_max]Mask = undefined;
    var arrivals: [2 * artifacts_max]Pair = undefined;
    var probes: [probes_max]Pair = undefined;
    for ([_]usize{ capacity - 1, capacity, capacity + 1 }) |canonical| {
        for (0..8) |_| {
            var count: usize = 0;
            for (masks[0..canonical], 0..) |*mask, index| {
                mask.* = random.enumValue(Mask);
                if (mask.* != .ahead) {
                    arrivals[count] = pairOf(artifactAt(index), tier());
                    count += 1;
                }
                if (mask.* != .compiled) {
                    arrivals[count] = pairOf(artifactAt(index), fixed());
                    count += 1;
                }
            }
            for (0..artifacts_max - 1) |index| {
                probes[2 * index] = pairOf(artifactAt(index), tier());
                probes[2 * index + 1] = pairOf(artifactAt(index), fixed());
            }
            const probed = probes[0 .. 2 * (artifacts_max - 1)];
            const saturated = canonical > capacity;
            var reference: ?Fences = null;
            for (0..34) |run| {
                const order = arrivals[0..count];
                if (run == 32) {
                    std.mem.sort(Pair, order, {}, lessById);
                } else if (run % 2 == 0) {
                    random.shuffle(Pair, order);
                }
                const host = try openHost(order, if (run % 2 == 0) .imported else .followed);
                defer host.destroy() catch @panic("permutation Host");
                const observed = try fencesOf(host, probed);
                try std.testing.expectEqual(saturated, observed.saturated);
                if (!saturated) try std.testing.expectEqual(canonical, observed.count);
                for (0..artifacts_max - 1) |index| {
                    const listed = index < canonical;
                    const compiled = observed.fenced[2 * index];
                    const ahead = observed.fenced[2 * index + 1];
                    try std.testing.expectEqual(
                        saturated or (listed and expectedFenced(masks[index], .compiled)),
                        compiled,
                    );
                    try std.testing.expectEqual(
                        saturated or (listed and expectedFenced(masks[index], .ahead)),
                        ahead,
                    );
                }
                if (reference) |known| try std.testing.expectEqualDeep(known, observed);
                reference = observed;
            }
        }
    }
}
