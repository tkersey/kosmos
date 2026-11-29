const std = @import("std");
const ValidationPolicy = @import("boundary/functions.zig").ValidationPolicy;
const host_types = @import("boundary/host.zig");
const runtime_compiler = @import("semantic/runtime_compiler.zig");
const artifact = @import("semantic/artifact.zig");
const roots = @import("semantic_root_tests.zig");
const Host = host_types.HostOf(runtime_compiler);
const a = std.testing.allocator;
const input = std.mem.toBytes(@as(u64, 37));

fn admit(host: *Host, root: *const artifact.Admitted) !host_types.RuntimeArtifact {
    const bytes = try artifact.encode(a, root.content.value);
    defer a.free(bytes);
    return host.admitRuntime(a, bytes, root.identity);
}

pub fn expectDebit(root: *const artifact.Admitted, image: []const u8) !void {
    const host = try Host.create(a, .{ .runtime = 1, .prepared = 1, .resident = 2 });
    defer host.destroy() catch |err| @panic(@errorName(err));
    const runtime = try admit(host, root);
    defer host.releaseRuntime(runtime) catch |err| @panic(@errorName(err));
    try std.testing.expectError(
        error.InvalidInput,
        host.prepareWithRuntime(a, image, runtime, .{}),
    );
    const policy: ValidationPolicy = .{ .approved_roots = &.{root.identity} };
    const prepared = try host.prepareWithRuntime(a, image, runtime, policy);
    defer host.releasePrepared(prepared) catch |err| @panic(@errorName(err));
    const missing = host.start(prepared, a, &input, null);
    try std.testing.expectError(error.InvalidInput, missing.result);
    try std.testing.expectEqual(null, missing.remaining);
    const measured = host.start(prepared, a, &input, roots.ample);
    const reference = try measured.result;
    defer host.discardResident(reference) catch |err| @panic(@errorName(err));
    const cost = roots.ample - measured.remaining.?;
    try std.testing.expect(cost > 0);
    const short = host.start(prepared, a, &input, cost - 1);
    try std.testing.expectError(error.Limit, short.result);
    try std.testing.expectEqual(@as(?u64, 0), short.remaining);
    const exact = host.start(prepared, a, &input, cost);
    const resident = try exact.result;
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    try std.testing.expectEqual(@as(?u64, 0), exact.remaining);
    try expectPublicationDebit(host, resident, reference);
}

fn expectPublicationDebit(
    host: *Host,
    resident: host_types.Resident,
    reference: host_types.Resident,
) !void {
    const old = try host.checkpoint(resident, a, roots.ample).result;
    defer a.free(old.state);
    const measured = host.publish(reference, .{ .encoded = a }, .none, .{
        .quantum = 5,
        .base_transitions = roots.ample,
    });
    const expected = try measured.result;
    defer a.free(expected.outcome.encoded);
    const cost = roots.ample - measured.remaining.?;
    try std.testing.expect(cost > 0);
    const short = host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 5,
        .base_transitions = cost - 1,
    });
    try std.testing.expectError(error.Limit, short.result);
    try std.testing.expectEqual(@as(?u64, 0), short.remaining);
    const failed = host.publish(resident, .{ .buffer = &.{} }, .none, .{
        .quantum = 5,
        .base_transitions = roots.ample,
    });
    try std.testing.expectError(error.Capacity, failed.result);
    try std.testing.expectEqual(measured.remaining, failed.remaining);
    const unchanged = try host.checkpoint(resident, a, failed.remaining).result;
    defer a.free(unchanged.state);
    try std.testing.expectEqualDeep(old, unchanged);
    const exact = host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 5,
        .base_transitions = cost,
    });
    const actual = try exact.result;
    defer a.free(actual.outcome.encoded);
    try std.testing.expectEqual(@as(?u64, 0), exact.remaining);
    try std.testing.expectEqualSlices(u8, expected.outcome.encoded, actual.outcome.encoded);
}

pub fn expectInitialLimit(root: *const artifact.Admitted, image: []const u8) !void {
    const host = try Host.create(a, .{ .runtime = 1, .prepared = 1, .resident = 1 });
    defer host.destroy() catch |err| @panic(@errorName(err));
    const runtime = try admit(host, root);
    defer host.releaseRuntime(runtime) catch |err| @panic(@errorName(err));
    const policy: ValidationPolicy = .{ .approved_roots = &.{root.identity} };
    const prepared = try host.prepareWithRuntime(a, image, runtime, policy);
    defer host.releasePrepared(prepared) catch |err| @panic(@errorName(err));
    for ([_]u64{ 0, 1, 19, 512 }) |allowance| {
        const attempt = host.start(prepared, a, &input, allowance);
        try std.testing.expectError(error.Limit, attempt.result);
        try std.testing.expectEqual(@as(?u64, 0), attempt.remaining);
    }
}

pub fn expectCapsuleTransfer(
    origin: *const artifact.Admitted,
    target: *const artifact.Admitted,
    image: []const u8,
    bytes: []const u8,
    expected: []const u8,
) !void {
    const host = try Host.create(a, .{ .runtime = 2, .prepared = 1, .resident = 1 });
    defer host.destroy() catch |err| @panic(@errorName(err));
    const producer = try admit(host, origin);
    defer host.releaseRuntime(producer) catch |err| @panic(@errorName(err));
    const next = try admit(host, target);
    defer host.releaseRuntime(next) catch |err| @panic(@errorName(err));
    const policy: ValidationPolicy = .{ .approved_roots = &.{ target.identity, origin.identity } };
    const prepared = try host.prepareWithRuntime(a, image, next, policy);
    defer host.releasePrepared(prepared) catch |err| @panic(@errorName(err));
    var custody: roots.Custody = .{
        .capsule = @import("semantic/capsule.zig").reference(bytes),
        .target = roots.artifactReference(target),
    };
    const verify = custody.verifier();
    try std.testing.expect(!std.mem.eql(u8, &origin.identity, &target.identity));
    for ([_]artifact.Digest{ origin.identity, target.identity }) |remaining_root| {
        const reduced: ValidationPolicy = .{ .approved_roots = &.{remaining_root} };
        const denied = host.restoreCapsule(prepared, a, bytes, verify, producer, reduced, 17);
        try std.testing.expectError(error.InvalidInput, denied.result);
        try std.testing.expectEqual(@as(?u64, 17), denied.remaining);
        try std.testing.expect(!custody.consumed);
    }
    const refused = host.restoreCapsule(prepared, a, bytes, verify, producer, policy, 0);
    try std.testing.expectError(error.Limit, refused.result);
    try std.testing.expect(!custody.consumed);
    const resident = try host.restoreCapsule(
        prepared,
        a,
        bytes,
        verify,
        producer,
        policy,
        roots.ample,
    ).result;
    try std.testing.expect(custody.consumed);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    const current = try host.checkpoint(resident, a, roots.ample).result;
    defer a.free(current.state);
    try std.testing.expectEqualSlices(u8, expected, current.state);
    try std.testing.expectEqualDeep(try roots.producerOf(target), current.producer);
}
