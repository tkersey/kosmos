const std = @import("std");
const checked = @import("kosmos_recovery");

test "checked generic source compiles, validates and exports through ordinary admission" {
    const a = std.testing.allocator;
    const bytes = try checked.Compiler.compile(a, null, .{ .scalar_field_reuse = true });
    defer a.free(bytes);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    const host = try checked.Host.create(a, .{ .prepared = 0, .resident = 0, .runtime = 1 });
    defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    const admitted = try host.admitRuntime(a, bytes, digest);
    try std.testing.expectEqual(digest, try host.artifactIdentity(admitted));
    try host.validateRuntime(admitted, a);
    try host.validateRuntimeAgainst(admitted, admitted, a);
    try host.releaseRuntime(admitted);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const recovered = try checked.Compiler.exportSource(arena.allocator(), bytes, digest);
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
    try host.validateRuntime(lowered, a);
    try host.releaseRuntime(lowered);
    const exported = try checked.Compiler.exportSource(arena.allocator(), ordinary, root);
    try std.testing.expectEqual(root, exported.source.lowering.realization);
}
