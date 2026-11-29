// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("../root.zig");
const wire = @import("wire.zig");
const a = std.testing.allocator;
const guest = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");
const runtime = @import("packaged_runtime").bytes;
const digest = @import("../semantic/artifact.zig").digest;

test "a supplied runtime occupies only its prepared slot and outlives the temporary admission" {
    const host = try kosmos.Host.create(a, .{ .prepared = 16, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    const identity = digest(runtime);
    try std.testing.expectError(error.RegistryFull, host.admitRuntime(a, runtime, identity));
    const wrong_digest = wire.admitAndPrepare(host, a, guest, runtime, @splat(0), &.{});
    try std.testing.expectError(error.InvalidInput, wrong_digest);
    const invalid_guest = wire.admitAndPrepare(host, a, "", runtime, identity, &.{});
    try std.testing.expectError(error.InvalidInput, invalid_guest);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const refused = wire.admitAndPrepare(host, failing.allocator(), guest, runtime, identity, &.{});
    try std.testing.expectError(error.OutOfMemory, refused);
    try std.testing.expectEqual(0, (try kosmos.Diagnostics.census(host)).prepared);
    var handles: [15]kosmos.Prepared = undefined;
    for (&handles) |*handle| handle.* = try wire.Operations.prepare(host, a, guest, .direct);
    const prepared = try wire.admitAndPrepare(host, a, guest, runtime, identity, &.{});
    try std.testing.expectEqual(16, (try kosmos.Diagnostics.census(host)).prepared);
    try std.testing.expectEqual(0, (try kosmos.Diagnostics.census(host)).runtime);
    const excess = wire.admitAndPrepare(host, a, guest, runtime, identity, &.{});
    try std.testing.expectError(error.RegistryFull, excess);
    const resident = try host.start(prepared, a, &@as([8]u8, @splat(0)), null).result;
    try host.releasePrepared(prepared);
    const replacement = try wire.admitAndPrepare(host, a, guest, runtime, identity, &.{});
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(prepared));
    try host.releasePrepared(replacement);
    for (handles) |handle| try host.releasePrepared(handle);
    const result = try host.publish(resident, .{ .encoded = a }, .none, .{}).result;
    defer a.free(result.outcome.encoded);
    try host.close(resident);
}
