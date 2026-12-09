const std = @import("std");
const checked = @import("kosmos_recovery");

test "checked generic source compiles, validates and exports through ordinary admission" {
    const a = std.testing.allocator;
    const bytes = try checked.Compiler.compile(a, null, .{ .scalar_field_reuse = true });
    defer a.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const host = try checked.Host.create(a, .{ .prepared = 0, .resident = 0, .runtime = 2 });
    defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    const admitted = try host.admitRuntime(a, bytes, digest);
    try std.testing.expectEqual(digest, try host.artifactIdentity(admitted));
    try host.validateRuntime(admitted, a, .{});
    try host.validateRuntimeAgainst(admitted, admitted, a, .{});
    try host.releaseRuntime(admitted);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const recovered = try checked.Compiler.exportSource(arena.allocator(), bytes, digest, .{});
    const source = recovered.source.transport;
    try std.testing.expectEqual(digest, recovered.approved_root);
    try std.testing.expectEqual(digest, source.realization);
    try std.testing.expect(source.guest == null);
    try std.testing.expect(source.selected.module.functions.len > 0);
    try std.testing.expect(source.evidence.transport.len > 0);
    const ordinary = try checked.Compiler.compile(a, null, .{});
    defer a.free(ordinary);
    try std.testing.expectEqualSlices(u8, @embedFile("ordinary"), ordinary);
    var root: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(ordinary, &root, .{});
    const lowered = try host.admitRuntime(a, ordinary, root);
    try host.validateRuntime(lowered, a, .{});
    try host.releaseRuntime(lowered);
    const exported = try checked.Compiler.exportSource(arena.allocator(), ordinary, root, .{});
    try std.testing.expectEqual(root, exported.source.lowering.realization);
    try checkAuthored(host, arena.allocator(), exported.source.lowering);
}

fn checkAuthored(
    host: *checked.Host,
    arena: std.mem.Allocator,
    lowering: checked.Compiler.Lowering,
) !void {
    const a = std.testing.allocator;
    var helpers: [4]u64 = undefined;
    for (lowering.helpers, &helpers) |helper, *entry| entry.* = helper.source.module.entry;
    const root: checked.Compiler.RootSource = .{
        .module = lowering.generic.module,
        .roles = lowering.generic_roles,
        .entries = lowering.generic_entries,
        .helpers = helpers,
    };
    const bytes = try checked.Compiler.compileRoot(a, root, .{});
    defer a.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const runtime = try host.admitRuntime(a, bytes, digest);
    defer host.releaseRuntime(runtime) catch |err| std.debug.panic("{s}", .{@errorName(err)});
    const approved = try host.approvedRootIdentity(runtime);
    try std.testing.expectEqual(digest, approved);
    const wrong: checked.Compiler.ValidationPolicy = .{
        .approved_roots = &.{lowering.realization},
    };
    try std.testing.expectError(error.InvalidInput, host.validateRuntime(runtime, a, wrong));
    try std.testing.expectError(error.InvalidInput, host.validateRuntimeAgainst(
        runtime,
        runtime,
        a,
        .{},
    ));
    try std.testing.expectError(error.InvalidInput, checked.Compiler.exportSource(
        arena,
        bytes,
        digest,
        wrong,
    ));
    const policy: checked.Compiler.ValidationPolicy = .{ .approved_roots = &.{approved} };
    try host.validateRuntimeAgainst(runtime, runtime, a, policy);
    const authored = try checked.Compiler.exportSource(arena, bytes, digest, policy);
    try std.testing.expectEqual(digest, authored.approved_root);
    try std.testing.expectEqual(0, authored.source.lowering.generic_pure_entries.len);
    try std.testing.expectEqual(root.roles.len, authored.source.lowering.generic_roles.len);
    try std.testing.expectError(error.Limit, host.validateRuntime(runtime, a, .{
        .approved_roots = &.{approved},
        .work = 0,
    }));
    try checkDerived(host, runtime, authored, policy);
}

fn checkDerived(
    host: *checked.Host,
    runtime: checked.RuntimeArtifact,
    authored: checked.Compiler.ExportedSource,
    policy: checked.Compiler.ValidationPolicy,
) !void {
    const a = std.testing.allocator;
    const guest = @embedFile("guest");
    const proposal: checked.Compiler.RecordProposal = .{
        .steps = &.{},
        .selected = authored.source.lowering.selected.module,
    };
    try std.testing.expectError(error.InvalidInput, host.deriveRecord(
        runtime,
        a,
        guest,
        proposal,
        .{},
    ));
    const bytes = try host.deriveRecord(runtime, a, guest, proposal, policy);
    defer a.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const derived = try host.admitRuntime(a, bytes, digest);
    defer host.releaseRuntime(derived) catch |err| std.debug.panic("{s}", .{@errorName(err)});
    try std.testing.expectEqual(authored.approved_root, try host.approvedRootIdentity(derived));
    try std.testing.expectError(error.InvalidInput, host.validateRuntimeAgainst(
        derived,
        runtime,
        a,
        .{ .approved_roots = &.{digest} },
    ));
    try host.validateRuntimeAgainst(derived, runtime, a, policy);
    try std.testing.expectError(error.InvalidInput, host.validateRuntimeAgainst(
        derived,
        derived,
        a,
        policy,
    ));
}
