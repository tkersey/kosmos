// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const core = @import("../semantic/session.zig");
const workloads = @import("../semantic_workloads.zig");
const w6 = @import("../compiled/w6.zig");
const Statistics = @import("../interpreter_v2/runtime_types.zig").Statistics;
const Budget = core.AllocationBudget;
const a = std.testing.allocator;
const ample = std.math.maxInt(usize);
const Fixture = enum { agent_turn, short_turn };
const Direct = @import("session.zig").Session;
const ElementOffsets = @import("../interpreter_v2/element_offsets.zig").ElementOffsets;

fn offsets(session: *Direct) ?*const ElementOffsets {
    const cache = session.store.cache orelse return null;
    return &cache.offsets;
}

const Counts = struct {
    refusals: usize = 0,
    releases: usize = 0,
    retries: usize = 0,
    ample_peak: usize = 0,
    memo_hits: u64 = 0,
    offset_scans: u64 = 0,
    transcript: [32]u8 = undefined,
};

fn replay(fixture: Fixture, prepared: *core.Prepared, args: []const u8, limit: usize) !Counts {
    var budget: Budget = .{ .parent = a, .limit = ample };
    var publisher: w6.Publisher = .{
        .allocator = a,
        .resident = switch (fixture) {
            .agent_turn => try core.Resident.restore(budget.allocator(), prepared, w6.state),
            .short_turn => try core.Resident.start(budget.allocator(), prepared, args),
        },
    };
    defer publisher.deinit();
    defer publisher.resident.discard();
    var stats: Statistics = .{};
    try publisher.resident.setStatistics(&stats);
    const cuts: []const u64 = switch (fixture) {
        .agent_turn => &.{ 256, 256, 95, 13, 256, 252, 256, 256, 256, 256, 168 },
        .short_turn => &.{97},
    };
    budget.resetObservation();
    var counts: Counts = .{};
    var digest = std.crypto.hash.sha2.Sha256.init(.{});
    for (cuts) |work| {
        budget.limit = limit;
        const cut = publisher.publish(a) catch |err| readmitted: {
            if (err != error.OutOfMemory) return err;
            counts.refusals += 1;
            budget.limit = ample;
            break :readmitted try publisher.publish(a);
        };
        try std.testing.expectEqual(work, cut.guest_work);
        digest.update(&cut.outcome);
        digest.update(&cut.checkpoint);
    }
    try std.testing.expect(publisher.finished);
    counts.ample_peak = budget.peak;
    counts.releases = budget.domain.releases;
    counts.retries = budget.retries;
    counts.memo_hits = stats.storage.field_projection_hits + stats.storage.element_projection_hits;
    const engine = core.resident_types.simulation.execution(&publisher.resident);
    if (offsets(&engine.realized.direct)) |index| counts.offset_scans = index.scans;
    if (fixture == .short_turn) {
        try std.testing.expect(engine.realized.direct.store.cache == null);
    }
    counts.transcript = digest.finalResult();
    return counts;
}

test "cache_pressure_fixture_counts" {
    const short = try workloads.image(a, .scalar_chain);
    defer a.free(short);
    const args = try workloads.arguments(a, .scalar_chain, 0);
    defer a.free(args);
    for (std.enums.values(Fixture)) |fixture| {
        const image = if (fixture == .agent_turn) w6.image else short;
        var prepared = try core.Prepared.initRealization(a, image, .direct);
        defer prepared.deinit();
        const reference = try replay(fixture, &prepared, args, ample);
        try std.testing.expectEqual(0, reference.refusals);
        try std.testing.expectEqual(0, reference.releases);
        try std.testing.expectEqual(0, reference.retries);
        const limit: usize = switch (fixture) {
            .agent_turn => 96_458,
            .short_turn => 12_028,
        };
        const tight = try replay(fixture, &prepared, args, limit);
        try std.testing.expectEqualSlices(u8, &reference.transcript, &tight.transcript);
        if (fixture == .agent_turn) {
            try std.testing.expectEqual(0, tight.refusals);
            if (reference.ample_peak > limit) try std.testing.expect(tight.retries > 0);
            try std.testing.expectEqual(tight.releases, tight.retries);
        } else {
            try std.testing.expectEqual(@intFromBool(reference.ample_peak > limit), tight.refusals);
            try std.testing.expectEqual(0, tight.releases + tight.retries);
        }
        std.debug.print(
            "cache pressure {t} ample peak {d} hits {d} scans {d} " ++
                "tight limit {d} refusals {d} releases {d} retries {d} hits {d} scans {d}\n",
            .{
                fixture,         reference.ample_peak, reference.memo_hits, reference.offset_scans,
                limit,           tight.refusals,       tight.releases,      tight.retries,
                tight.memo_hits, tight.offset_scans,
            },
        );
    }
}

fn forceRelease(budget: *Budget, bytes: usize) void {
    if (bytes > budget.limit -| budget.live) _ = budget.domain.release();
}

const ParkedCut = struct {
    peak: usize,
    refused: bool,
    releases: usize,
    retries: usize,
    lists: usize,
    capacity: usize,
    positions: usize,
    required: u64,
    next_short: w6.Published,
    next_agent: w6.Published,
};

fn openParked(allocator: std.mem.Allocator, prepared: *const core.Prepared) !w6.Publisher {
    var publisher: w6.Publisher = .{
        .allocator = a,
        .resident = try core.Resident.restore(allocator, prepared, w6.state),
    };
    errdefer publisher.deinit();
    errdefer publisher.resident.discard();
    for (0..11) |_| {
        _ = try publisher.publish(a);
        if (publisher.control == .reply) return publisher;
    }
    return error.MissingPendingAgentRequest;
}

fn parkedCut(
    agent: *const core.Prepared,
    short: *const core.Prepared,
    args: []const u8,
    limit: usize,
    forced: bool,
) !ParkedCut {
    var budget: Budget = .{ .parent = a, .limit = ample };
    const allocator = budget.allocator();
    var parked = try openParked(allocator, agent);
    defer parked.deinit();
    defer parked.resident.discard();
    var running: w6.Publisher = .{
        .allocator = a,
        .resident = try core.Resident.start(allocator, short, args),
    };
    defer running.deinit();
    defer running.resident.discard();
    const engine = core.resident_types.simulation.execution(&parked.resident);
    const index = offsets(&engine.realized.direct);
    const lists = if (index) |held| held.positions.count() else 0;
    const capacity = if (index) |held| held.positions.capacity() else 0;
    var positions: usize = 0;
    if (index) |held| for (held.positions.values()) |list| {
        positions += list.items.len;
    };
    budget.resetObservation();
    budget.limit = limit;
    budget.before_request = if (forced) forceRelease else null;
    const result = running.publish(a);
    budget.before_request = null;
    const required = budget.required;
    const peak = budget.peak;
    budget.limit = ample;
    var refused = false;
    const short_cut = result catch |err| retry: {
        if (err != error.OutOfMemory) return err;
        refused = true;
        break :retry try running.publish(a);
    };
    try std.testing.expectEqual(97, short_cut.guest_work);
    return .{
        .peak = peak,
        .refused = refused,
        .releases = budget.domain.releases,
        .retries = budget.retries,
        .lists = lists,
        .capacity = capacity,
        .positions = positions,
        .required = required,
        .next_short = short_cut,
        .next_agent = try parked.publish(a),
    };
}

test "cache_pressure_parked_agent_short_turn" {
    const image = try workloads.image(a, .scalar_chain);
    defer a.free(image);
    const args = try workloads.arguments(a, .scalar_chain, 0);
    defer a.free(args);
    var agent = try core.Prepared.initRealization(a, w6.image, .direct);
    defer agent.deinit();
    var short = try core.Prepared.initRealization(a, image, .direct);
    defer short.deinit();
    const baseline = try parkedCut(&agent, &short, args, ample, false);
    const limit = 35_502;
    const forced = try parkedCut(&agent, &short, args, limit, true);
    const subject = try parkedCut(&agent, &short, args, limit, false);
    try std.testing.expect(!baseline.refused and baseline.releases == 0);
    try std.testing.expect(!forced.refused and !subject.refused);
    try std.testing.expectEqualDeep(baseline.next_short, subject.next_short);
    try std.testing.expectEqualDeep(baseline.next_agent, subject.next_agent);
    try std.testing.expectEqualDeep(forced.next_short, subject.next_short);
    try std.testing.expectEqualDeep(forced.next_agent, subject.next_agent);
    try std.testing.expectEqual(forced.required, subject.required);
    try std.testing.expectEqual(forced.releases, subject.releases);
    try std.testing.expectEqual(0, forced.retries);
    try std.testing.expectEqual(forced.releases, subject.retries);
    if (baseline.peak > limit) try std.testing.expectEqual(1, subject.retries);
    std.debug.print(
        "parked agent lists {d} map capacity {d} positions {d} short turn ample peak {d} " ++
            "limit {d} refusals 0 releases {d} retries {d} demand {d}\n",
        .{
            subject.lists, subject.capacity, subject.positions, baseline.peak,
            limit,         subject.releases, subject.retries,   subject.required,
        },
    );
}

const RestoreCounts = struct {
    refused: bool,
    failed: bool,
    peak: usize,
    required: u64,
    releases: usize,
    retries: usize,
};

fn restoreW6(
    prepared: *const core.Prepared,
    with_parked: bool,
    limit: usize,
    forced: bool,
) !RestoreCounts {
    var budget: Budget = .{ .parent = a, .limit = ample };
    const working = budget.allocator();
    var parked: ?w6.Publisher = if (with_parked) try openParked(working, prepared) else null;
    defer if (parked) |*owner| {
        owner.resident.discard();
        owner.deinit();
    };
    budget.resetObservation();
    budget.limit = limit;
    budget.before_request = if (forced) forceRelease else null;
    const result = core.Resident.restore(working, prepared, w6.state);
    budget.before_request = null;
    budget.limit = ample;
    var counts: RestoreCounts = .{
        .refused = false,
        .failed = budget.failed,
        .peak = budget.peak,
        .required = budget.required,
        .releases = budget.domain.releases,
        .retries = budget.retries,
    };
    var restored = result catch |err| {
        if (err != error.OutOfMemory) return err;
        counts.refused = true;
        return counts;
    };
    defer restored.discard();
    const checkpoint = try restored.checkpoint(a);
    defer a.free(checkpoint);
    try std.testing.expectEqualSlices(u8, w6.state, checkpoint);
    return counts;
}

test "cache_pressure_w6_restore_counts" {
    var agent = try core.Prepared.initRealization(a, w6.image, .direct);
    defer agent.deinit();
    for ([_]bool{ false, true }) |parked| {
        const baseline = try restoreW6(&agent, parked, ample, false);
        try std.testing.expect(!baseline.refused and !baseline.failed);
        try std.testing.expectEqual(0, baseline.releases + baseline.retries);
        const parent_limit: usize = if (parked) 29_479 else 6_005;
        const candidate_limit = baseline.peak - 1;
        const limits = [_]usize{ parent_limit, candidate_limit };
        for (limits, 0..) |limit, index| {
            if (index == 1 and parent_limit == candidate_limit) continue;
            const forced = try restoreW6(&agent, parked, limit, true);
            const tight = try restoreW6(&agent, parked, limit, false);
            try std.testing.expectEqual(forced.refused, tight.refused);
            try std.testing.expectEqual(forced.failed, tight.failed);
            try std.testing.expectEqual(forced.required, tight.required);
            try std.testing.expectEqual(forced.releases, tight.releases);
            try std.testing.expectEqual(0, forced.retries);
            try std.testing.expectEqual(forced.releases, tight.retries);
            if (limit == candidate_limit) {
                try std.testing.expectEqual(!parked, tight.refused);
                try std.testing.expectEqual(@intFromBool(parked), tight.retries);
            }
            const source = if (parent_limit == candidate_limit)
                "parent and candidate"
            else if (index == 0) "parent" else "candidate";
            std.debug.print(
                "W6 restore parked {} ample peak {d} {s} limit {d} refused {} " ++
                    "demand {d} releases {d} retries {d}\n",
                .{
                    parked,        baseline.peak,  source,         limit,
                    tight.refused, tight.required, tight.releases, tight.retries,
                },
            );
        }
    }
}
