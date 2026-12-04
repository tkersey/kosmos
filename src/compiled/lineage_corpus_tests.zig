// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const relation = @import("horos").source.relation;
const suite = @import("lineage_tests.zig");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const construction = @import("../semantic/construction.zig");
const checks = @import("../boundary/checks.zig");
const functions = @import("../boundary/functions.zig");
const errors = @import("../boundary/errors.zig");
const a = std.testing.allocator;
const Allocator = std.mem.Allocator;
const Policy = functions.ValidationPolicy;
const Cost = construction.StepCost;

const chain_costs = [_]Cost{
    .{ .decode = 2_182_959, .fold = 3_879_740 },
    .{ .decode = 2_183_336, .fold = 4_061_823 },
    .{ .decode = 2_183_324, .fold = 3_495_664 },
    .{ .decode = 18_963_405, .fold = 37_060_905 },
};
const special_costs = [_]Cost{
    .{ .decode = 18_963_603, .fold = 37_057_596 },
    .{ .decode = 11_137_392, .fold = 17_440_809 },
};
const deep_pair = [_]Cost{
    .{ .decode = 11_137_766, .fold = 17_432_048 },
    .{ .decode = 11_137_769, .fold = 17_432_048 },
};
const deep_inline = Cost{ .decode = 11_137_769, .fold = 17_962_058 };
const deep_costs = costs: {
    var result: [17]Cost = undefined;
    result[0..3].* = special_costs ++ [_]Cost{deep_inline};
    for (result[3..], 0..) |*cost, i| cost.* = deep_pair[i % 2];
    break :costs result;
};

const Entry = struct { bytes: []const u8, costs: []const Cost, kept: usize };

fn corpus() ![8]Entry {
    const fx = try suite.fixture();
    const deep = try suite.deepFixture(fx);
    return .{
        .{ .bytes = fx.chain[0], .costs = chain_costs[0..1], .kept = 3_071_979 },
        .{ .bytes = fx.chain[1], .costs = chain_costs[0..2], .kept = 3_263_531 },
        .{ .bytes = fx.chain[2], .costs = chain_costs[0..3], .kept = 3_263_754 },
        .{ .bytes = fx.chain[3], .costs = chain_costs[0..4], .kept = 13_642_359 },
        .{ .bytes = fx.specialized[0], .costs = special_costs[0..1], .kept = 12_771_860 },
        .{ .bytes = fx.specialized[1], .costs = special_costs[0..2], .kept = 15_168_139 },
        .{ .bytes = deep.inlined.child, .costs = deep_costs[0..3], .kept = 16_297_749 },
        .{ .bytes = deep.final.child, .costs = &deep_costs, .kept = 49_847_515 },
    };
}

fn costsOf(bytes: []const u8, policy: Policy) !construction.UnitCosts {
    var held = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer held.deinit();
    const admitted = (try trusted.view(&held)).borrow();
    return construction.unitCosts(a, &admitted, functions.validation(policy));
}

fn keptBytes(bytes: []const u8, policy: Policy) !usize {
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    try suite.expectOutcome(.{}, try suite.standalone(host, bytes, policy));
    const ledger = checks.ledger(shared);
    const selected = functions.shared(policy, ledger);
    const identity = artifact.digest(bytes);
    var kept = ledger.retained().?.find(identity, selected) orelse return error.MissingLineage;
    defer kept.release();
    return kept.entry.payload(.lineages).len;
}

fn expectCosts(bytes: []const u8, policy: Policy, expected: []const Cost) !void {
    const costs = try costsOf(bytes, policy);
    defer a.free(costs.steps);
    try std.testing.expectEqualSlices(Cost, expected, costs.steps);
}

test "the lineage corpus preserves each decode and fold charge" {
    for (try corpus()) |entry| try expectCosts(entry.bytes, .{}, entry.costs);
}

test "each retained lineage preserves its compact byte extent" {
    for (try corpus()) |entry| {
        try std.testing.expectEqual(entry.kept, try keptBytes(entry.bytes, .{}));
    }
}

pub fn expectIdentityLineage(comptime depth: usize, bytes: []const u8) !void {
    const policy: Policy = .{ .steps = depth };
    const charges: [depth]Cost = @splat(.{ .decode = 2_182_954, .fold = 3_447_025 });
    try expectCosts(bytes, policy, &charges);
    try std.testing.expectEqual(2_647_067, try keptBytes(bytes, policy));
}

fn encode(comptime T: type, storage: Allocator, value: T) ![]const u8 {
    var size: data.wire.Writer = .{};
    try data.record.writeAlloc(T, storage, value, &size);
    const encoded = try storage.alloc(u8, size.position);
    var writer: data.wire.Writer = .{ .output = encoded };
    try data.record.writeAlloc(T, storage, value, &writer);
    return encoded;
}

const Faults = enum { identity, scope, both };

fn invalidSteps(fx: *const suite.Fixture, faults: Faults) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    const original = fx.chain[3];
    var held = try trusted.Artifact.init(a, original, artifact.digest(original));
    defer held.deinit();
    var bundle = try held.bundle();
    var reader: data.wire.Reader = .{ .input = bundle.evidence };
    var stored = try data.record.read(construction.StoredEvidence, &reader, storage);
    bundle.lineage.?.parent = artifact.digest(fx.chain[1]);
    stored.prefix = 2;
    const steps = try storage.dupe(construction.StoredStep, stored.steps);
    if (faults != .scope) steps[2].rule = .identity;
    if (faults != .identity) {
        var proof_reader: data.wire.Reader = .{ .input = steps[3].rule.specialization };
        var left: usize = std.math.maxInt(usize);
        var proof = try data.record.readBounded(
            relation.Specialization,
            &proof_reader,
            storage,
            &left,
        );
        proof.request.context.guest[0] ^= 1;
        steps[3].rule = .{ .specialization = try encode(relation.Specialization, storage, proof) };
    }
    stored.steps = steps;
    bundle.evidence = try encode(construction.StoredEvidence, storage, stored);
    return artifact.encode(a, bundle);
}

test "an invalid static request precedes an earlier unequal identity successor" {
    const fx = try suite.fixture();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const warm = try suite.hostOf(shared);
    defer suite.destroyHost(warm);
    try suite.expectOutcome(.{}, try suite.standalone(warm, fx.chain[1], .{}));
    for (std.enums.values(Faults)) |faults| {
        const bytes = try invalidSteps(fx, faults);
        defer a.free(bytes);
        const expected: suite.Outcome = .{
            .failure = "InvalidInput",
            .reason = if (faults == .identity) "InvalidRelation" else "InvalidRealization",
        };
        const cold = try suite.hostOf(null);
        defer suite.destroyHost(cold);
        try suite.expectOutcome(expected, try suite.standalone(cold, bytes, .{}));
        const before = checks.statistics(shared).lineages.?;
        try suite.expectOutcome(expected, try suite.standalone(warm, bytes, .{}));
        const after = checks.statistics(shared).lineages.?;
        try std.testing.expectEqual(before.hits + 1, after.hits);
        try std.testing.expectEqual(before.declines, after.declines);
    }
}

fn coldCheck(bytes: []const u8, fail_index: usize) !usize {
    var limits = std.testing.FailingAllocator.init(a, .{
        .fail_index = fail_index,
        .resize_fail_index = 0,
    });
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    checks.ledger(shared).exports = null;
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    const runtime = try host.admitRuntime(a, bytes, artifact.digest(bytes));
    defer host.releaseRuntime(runtime) catch @panic("lost allocation sweep candidate");
    const checked = host.validateRuntime(runtime, limits.allocator(), .{});
    if (fail_index == std.math.maxInt(usize)) {
        try checked;
        try std.testing.expectEqual(1, checks.statistics(shared).lineages.?.records);
    } else {
        try std.testing.expect(limits.has_induced_failure);
        try std.testing.expectError(error.OutOfMemory, checked);
        try std.testing.expectEqualStrings("OutOfMemory", errors.refusal());
        const counts = checks.statistics(shared);
        try std.testing.expectEqual(0, counts.records);
        try std.testing.expectEqual(0, counts.lineages.?.retained_bytes);
        try std.testing.expectEqual(0, checks.ledger(shared).storage.charged.load(.monotonic));
    }
    try std.testing.expectEqual(limits.allocated_bytes, limits.freed_bytes);
    return limits.allocations;
}

test "cold standalone allocation refusals release scratch and retain no lineage" {
    const fx = try suite.fixture();
    const bytes = fx.chain[2];
    const total = try coldCheck(bytes, std.math.maxInt(usize));
    try std.testing.expect(total > 0);
    std.debug.print("cold standalone sweep covers {d} allocation ordinals\n", .{total});
    var first: usize = 0;
    while (first < total) {
        const next = suite.following(first, total);
        for (first..next) |index| {
            errdefer std.debug.print("cold standalone allocation {d}/{d}\n", .{ index, total });
            _ = try coldCheck(bytes, index);
        }
        first = next;
    }
}
