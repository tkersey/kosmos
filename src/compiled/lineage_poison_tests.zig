// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const relation = @import("horos").source.relation;
const suite = @import("lineage_tests.zig");
const artifact = @import("../semantic/artifact.zig");
const construction = @import("../semantic/construction.zig");
const lineage = @import("../semantic/lineage_checks.zig");
const checks = @import("../boundary/checks.zig");
const functions = @import("../boundary/functions.zig");
const a = std.testing.allocator;

fn addIdentity(fx: *const suite.Fixture, parent: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var admitted = try artifact.Admitted.init(a, parent, artifact.digest(parent));
    defer admitted.deinit();
    const evidence = try construction.decodeEvidence(
        arena.allocator(),
        admitted.content.value.evidence,
    );
    const module = evidence.selected.?;
    return suite.deriveRecord(a, parent, fx.guest, .{
        .selected = module,
        .steps = &.{.{ .successor = module, .rule = .identity }},
    }, null);
}

fn kept(shared: *checks.Checks, bytes: []const u8) !lineage.Lease {
    const owner = checks.ledger(shared);
    return owner.retained().?.find(artifact.digest(bytes), functions.shared(.{}, owner)) orelse
        error.MissingLineage;
}

fn checkTerminal(state: *const construction.Lineage) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const reference = try relation.Fold.begin(a, arena.allocator(), state.fold.before, .{
        .work = state.fold.policy.work,
    });
    try std.testing.expect(try data.record.equalAlloc(
        @TypeOf(reference.catalog),
        a,
        reference.catalog,
        state.fold.catalog,
    ));
    const policy = state.fold.policy;
    try std.testing.expectEqualSlices(u64, &state.mapping.private_schemas, policy.private_schemas);
    try std.testing.expectEqualSlices(u64, &state.mapping.fixed_schemas, policy.fixed_schemas);
    try std.testing.expect(std.mem.indexOfScalar(
        u64,
        policy.protected_functions,
        state.mapping.interfaces.entries.service,
    ) != null);
}

fn checkRetained(parent: []const u8, child: []const u8) !void {
    const cold = try checks.Checks.create(.{ .plans = 4 });
    defer cold.release();
    const reference = try suite.hostOf(cold);
    defer suite.destroyHost(reference);
    try suite.expectOutcome(.{}, try suite.standalone(reference, child, .{}));
    var expected = try kept(cold, child);
    defer expected.release();
    try checkTerminal(expected.state());
    const warm = try checks.Checks.create(.{ .plans = 4 });
    defer warm.release();
    const host = try suite.hostOf(warm);
    defer suite.destroyHost(host);
    try suite.expectOutcome(.{}, try suite.standalone(host, parent, .{}));
    const before = checks.statistics(warm).lineages.?;
    try suite.expectOutcome(.{}, try suite.standalone(host, child, .{}));
    try std.testing.expectEqual(before.resumes + 1, checks.statistics(warm).lineages.?.resumes);
    var actual = try kept(warm, child);
    defer actual.release();
    try std.testing.expect(try data.record.equalAlloc(
        construction.Lineage,
        a,
        expected.state().*,
        actual.state().*,
    ));
}

fn checkRefusedRetention(parent: []const u8, child: []const u8) !void {
    var exhausted = std.testing.FailingAllocator.init(a, .{});
    const shared = checks.handle(try checks.Ledger.sharing(exhausted.allocator(), .{ .plans = 4 }));
    defer shared.release();
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    exhausted.fail_index = exhausted.alloc_index;
    const before = checks.statistics(shared).lineages.?;
    try suite.expectOutcome(.{}, try suite.ancestry(host, child, parent, .{}));
    const after = checks.statistics(shared).lineages.?;
    try std.testing.expect(exhausted.has_induced_failure);
    try std.testing.expectEqual(before.records, after.records);
    try std.testing.expect(after.refusals > before.refusals);
    try std.testing.expectEqual(before.resumes + 1, after.resumes);
}

test "relocation followed by identity keeps its catalog and policy across scratch reuse" {
    const fx = try suite.fixture();
    const parent = fx.chain[0];
    const child = try addIdentity(fx, parent);
    defer a.free(child);
    try checkRetained(parent, child);
    try checkRefusedRetention(parent, child);
}

test "relocation reads the specialized policy and keeps its catalog through the next identity" {
    const fx = try suite.fixture();
    const link = fx.afterSpecialization();
    try checkRetained(link.parent, link.child);
    try checkRefusedRetention(link.parent, link.child);
    const child = try addIdentity(fx, link.child);
    defer a.free(child);
    try checkRetained(link.child, child);
    try checkRefusedRetention(link.child, child);
}
