// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const suite = @import("lineage_tests.zig");
const checks = @import("../boundary/checks.zig");
const functions = @import("../boundary/functions.zig");
const errors = @import("../boundary/errors.zig");
const compiler = @import("../semantic/runtime_compiler.zig");
const construction = @import("../semantic/construction.zig");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const root_exports = @import("../semantic/root_exports.zig");
const source_compiler = @import("../semantic/compiler.zig");
const a = std.testing.allocator;
const ValidationPolicy = functions.ValidationPolicy;
const Shared = checks.Checks;
const Operation = enum { standalone, against };

fn check(
    shared: ?*Shared,
    link: suite.Link,
    operation: Operation,
    scratch: std.mem.Allocator,
    policy: ValidationPolicy,
) !suite.Outcome {
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    const child = try host.admitRuntime(a, link.child, artifact.digest(link.child));
    defer host.releaseRuntime(child) catch @panic("lost validated child");
    const result = switch (operation) {
        .standalone => host.validateRuntime(child, scratch, policy),
        .against => blk: {
            const parent = try host.admitRuntime(a, link.parent, artifact.digest(link.parent));
            defer host.releaseRuntime(parent) catch @panic("lost validated parent");
            break :blk host.validateRuntimeAgainst(child, parent, scratch, policy);
        },
    };
    if (result) |_| return .{} else |err| return .{
        .failure = @errorName(err),
        .reason = errors.refusal(),
    };
}

fn warmParent(shared: *Shared, root: []const u8, link: suite.Link, policy: ValidationPolicy) !bool {
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    const ready = if (link.grandparent == null)
        true
    else
        (try suite.standalone(host, link.parent, policy)).failure.len == 0;
    if (checks.statistics(shared).exports.?.retained_bytes == 0) {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        _ = try functions.Compiler(compiler).exportSourceWithChecks(
            arena.allocator(),
            root,
            artifact.digest(root),
            policy,
            shared,
        );
    }
    try std.testing.expect(checks.statistics(shared).exports.?.retained_bytes != 0);
    if (ready and link.grandparent != null) {
        const table = checks.ledger(shared).retained().?;
        const selected = functions.shared(policy, checks.ledger(shared));
        var lease = table.find(artifact.digest(link.parent), selected) orelse
            return error.MissingParentLineage;
        lease.release();
    }
    return ready;
}

fn reused(before: checks.Statistics, after: checks.Statistics) bool {
    return before.hits < after.hits or before.exports.?.hits < after.exports.?.hits or
        before.lineages.?.hits < after.lineages.?.hits;
}

fn expectWarm(
    shared: *Shared,
    link: suite.Link,
    operation: Operation,
    scratch: std.mem.Allocator,
    policy: ValidationPolicy,
    private: suite.Outcome,
    ample: suite.Outcome,
    parent_ready: bool,
) !bool {
    const before = checks.statistics(shared);
    const actual = try check(shared, link, operation, scratch, policy);
    const saved = std.mem.eql(u8, private.failure, "OutOfMemory") and
        !std.mem.eql(u8, actual.failure, private.failure);
    try suite.expectOutcome(if (saved) ample else private, actual);
    const after = checks.statistics(shared);
    const checked = actual.failure.len == 0 and after.hits == before.hits;
    if (checked or (operation == .against and parent_ready)) {
        if (!parent_ready or link.grandparent == null) {
            try std.testing.expect(after.exports.?.hits > before.exports.?.hits);
        } else {
            try std.testing.expect(after.lineages.?.hits > before.lineages.?.hits);
            if (checked) {
                const resumed = after.lineages.?.resumes - before.lineages.?.resumes;
                try std.testing.expectEqual(1, resumed);
            }
        }
    }
    return reused(before, after);
}

fn failing(index: usize) std.testing.FailingAllocator {
    return .init(a, .{ .fail_index = index, .resize_fail_index = 0 });
}

fn expectLimited(
    root: []const u8,
    link: suite.Link,
    accepted: *Shared,
    index: usize,
    ample: suite.Outcome,
) !void {
    var isolated = failing(index);
    const private = try check(null, link, .standalone, isolated.allocator(), .{});
    for (std.enums.values(Operation)) |operation| {
        const parents = try Shared.create(.{ .plans = 4 });
        defer parents.release();
        try std.testing.expect(try warmParent(parents, root, link, .{}));
        for ([_]*Shared{ parents, accepted }) |shared| {
            var limited = failing(index);
            const before = checks.statistics(shared);
            const scratch = limited.allocator();
            _ = try expectWarm(shared, link, operation, scratch, .{}, private, ample, true);
            if (shared == accepted and operation == .standalone) {
                try std.testing.expectEqual(before.hits + 1, checks.statistics(shared).hits);
                try std.testing.expectEqual(0, limited.allocations);
            }
        }
    }
}

pub fn scratchLimits(root: []const u8, link: suite.Link) !void {
    var counting = failing(std.math.maxInt(usize));
    const ample = try check(null, link, .standalone, counting.allocator(), .{});
    try suite.expectOutcome(.{}, ample);
    try std.testing.expect(counting.allocations > 0);
    const shared = try Shared.create(.{ .plans = 4 });
    defer shared.release();
    try std.testing.expect(try warmParent(shared, root, link, .{}));
    try suite.expectOutcome(ample, try check(shared, link, .standalone, a, .{}));
    var child = checks.ledger(shared).retained().?.find(
        artifact.digest(link.child),
        functions.shared(.{}, checks.ledger(shared)),
    ) orelse return error.MissingChildLineage;
    child.release();
    var index: usize = 0;
    while (index <= counting.allocations) : (index = suite.following(index, counting.allocations)) {
        errdefer std.debug.print("private allocation {d}/{d}\n", .{ index, counting.allocations });
        try expectLimited(root, link, shared, index, ample);
    }
}

fn evictExport(shared: *Shared, root: *const artifact.Admitted, exported: anytype) !void {
    const policy = functions.shared(.{}, checks.ledger(shared));
    try std.testing.expect(root_exports.holds(root, policy));
    for (0..root_exports.Exports.capacity) |index| {
        var changed = policy;
        changed.work += index + 1;
        root_exports.retain(changed, root.identity, exported);
    }
    try std.testing.expect(!root_exports.holds(root, policy));
}

pub fn evictedExportAncestry(root: []const u8, link: suite.Link) !void {
    var counting = failing(std.math.maxInt(usize));
    const ample = try check(null, link, .against, counting.allocator(), .{});
    try suite.expectOutcome(.{}, ample);
    var admitted = try artifact.Admitted.init(a, root, artifact.digest(root));
    defer admitted.deinit();
    var exported = try source_compiler.exportRoot(a, &admitted, .{});
    defer exported.deinit();
    var index: usize = 0;
    while (index <= counting.allocations) : (index = suite.following(index, counting.allocations)) {
        errdefer std.debug.print("ancestry allocation {d}/{d}\n", .{ index, counting.allocations });
        var isolated = failing(index);
        const private = try check(null, link, .against, isolated.allocator(), .{});
        const shared = try Shared.create(.{ .plans = 4 });
        defer shared.release();
        try std.testing.expect(try warmParent(shared, root, link, .{}));
        try evictExport(shared, &admitted, &exported);
        var limited = failing(index);
        const scratch = limited.allocator();
        _ = try expectWarm(shared, link, .against, scratch, .{}, private, ample, true);
    }
}

fn addBoundary(limits: *std.ArrayList(u64), value: u64) !void {
    for ([_]u64{ value -| 1, value, value + 1 }) |work| {
        if (std.mem.indexOfScalar(u64, limits.items, work) == null) try limits.append(a, work);
    }
}

pub fn unitCosts(bytes: []const u8) !construction.UnitCosts {
    var held = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer held.deinit();
    const admitted = (try trusted.view(&held)).borrow();
    return construction.unitCosts(a, &admitted, functions.validation(.{}));
}

pub fn widest(costs: construction.UnitCosts) u64 {
    var work = @max(costs.evidence_bytes, costs.envelope, costs.begin);
    for (costs.steps) |step| work = @max(work, step.decode, step.fold);
    return work;
}

fn workLimitsOf(costs: construction.UnitCosts) ![]u64 {
    var limits: std.ArrayList(u64) = .empty;
    errdefer limits.deinit(a);
    try addBoundary(&limits, costs.evidence_bytes);
    try addBoundary(&limits, costs.envelope);
    try addBoundary(&limits, costs.begin);
    for (costs.steps) |step| {
        try addBoundary(&limits, step.decode);
        try addBoundary(&limits, step.fold);
    }
    return limits.toOwnedSlice(a);
}

pub fn workLimits(root: []const u8, link: suite.Link) !void {
    const costs = try unitCosts(link.child);
    defer a.free(costs.steps);
    const threshold = widest(costs);
    const limits = try workLimitsOf(costs);
    defer a.free(limits);
    var hit = false;
    var refused = false;
    var passed = false;
    for (limits) |work| {
        const policy: ValidationPolicy = .{ .work = work };
        const expected = try check(null, link, .standalone, a, policy);
        errdefer std.debug.print("work {d}, widest unit {d}\n", .{ work, threshold });
        try std.testing.expectEqual(work >= threshold, expected.failure.len == 0);
        const shared = try Shared.create(.{ .plans = 4 });
        defer shared.release();
        const ready = try warmParent(shared, root, link, policy);
        errdefer std.debug.print("policy work {d}, parent accepted {}\n", .{ work, ready });
        const alone = try expectWarm(
            shared,
            link,
            .standalone,
            a,
            policy,
            expected,
            expected,
            ready,
        );
        const against = try check(null, link, .against, a, policy);
        if (ready) try suite.expectOutcome(expected, against);
        const related = try expectWarm(shared, link, .against, a, policy, against, against, ready);
        if (alone or related) hit = true;
        if (expected.failure.len == 0) passed = true else refused = true;
    }
    try std.testing.expect(hit and refused and passed);
    std.debug.print("depth {d}: {d} distinct work limits, minimum passing work {d}\n", .{
        costs.steps.len, limits.len, threshold,
    });
}

pub fn declinedScratch(link: suite.Link, valid: bool) !void {
    const seed = try Shared.create(.{ .plans = 4 });
    defer seed.release();
    const host = try suite.hostOf(seed);
    defer suite.destroyHost(host);
    try suite.expectOutcome(.{}, try suite.standalone(host, link.parent, .{}));
    const owner = checks.ledger(seed);
    const identity = artifact.digest(link.parent);
    var parent = owner.retained().?.find(identity, functions.shared(.{}, owner)) orelse
        return error.MissingParentLineage;
    defer parent.release();
    owner.storage.clear();
    var counting = failing(std.math.maxInt(usize));
    const ample = try check(null, link, .standalone, counting.allocator(), .{});
    try std.testing.expectEqual(valid, ample.failure.len == 0);
    const total = counting.allocations;
    for (0..total + 1) |offset| {
        const index = total - offset;
        const shared = try Shared.create(.{ .plans = 4 });
        defer shared.release();
        const ledger = checks.ledger(shared);
        const policy = functions.shared(.{}, ledger);
        const kept: construction.Held = .{ .state = parent.state().*, .root = null, .lease = null };
        ledger.retained().?.keep(identity, policy, &kept);
        try std.testing.expectEqual(1, checks.statistics(shared).lineages.?.records);
        try std.testing.expectEqual(0, checks.statistics(shared).exports.?.indexed_bytes);
        var cold = failing(index);
        const private = try check(null, link, .standalone, cold.allocator(), .{});
        var limited = failing(index);
        const actual = try check(shared, link, .standalone, limited.allocator(), .{});
        errdefer std.debug.print("valid {} allocation {d}/{d}\n", .{ valid, index, total });
        try suite.expectOutcome(private, actual);
        try std.testing.expectEqual(cold.allocations, limited.allocations);
        try std.testing.expectEqual(cold.allocated_bytes, limited.allocated_bytes);
        try std.testing.expectEqual(1, checks.statistics(shared).lineages.?.hits);
    }
    std.debug.print("declined resume valid {} matched {d} indices\n", .{ valid, total + 1 });
}
