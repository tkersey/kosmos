const std = @import("std");
const ValidationPolicy = @import("boundary/functions.zig").ValidationPolicy;
const host_types = @import("boundary/host.zig");
const artifact = @import("semantic/artifact.zig");
const roots = @import("semantic_root_tests.zig");
const metering = @import("compiled/metering.zig");
const w6 = @import("compiled/w6.zig");
const GuestPrepared = @import("base/session.zig").Prepared;
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const a = std.testing.allocator;
const input = std.mem.toBytes(@as(u64, 37));

fn admit(host: *Host, root: *const artifact.Admitted) !host_types.RuntimeArtifact {
    const bytes = try artifact.encode(a, root.content.value);
    defer a.free(bytes);
    return host.admitRuntime(a, bytes, root.identity);
}

const Authored = struct {
    host: *Host,
    runtime: host_types.RuntimeArtifact,
    prepared: host_types.Prepared,

    fn init(root: *const artifact.Admitted, image: []const u8) !Authored {
        const host = try Host.create(a, .{ .runtime = 1, .prepared = 1, .resident = 1 });
        errdefer host.destroy() catch |err| @panic(@errorName(err));
        const runtime = try admit(host, root);
        errdefer host.releaseRuntime(runtime) catch |err| @panic(@errorName(err));
        const policy: ValidationPolicy = .{ .approved_roots = &.{root.identity} };
        const prepared = try host.prepareWithRuntime(a, image, runtime, policy);
        return .{ .host = host, .runtime = runtime, .prepared = prepared };
    }

    fn deinit(self: *Authored) void {
        self.host.releasePrepared(self.prepared) catch |err| @panic(@errorName(err));
        self.host.releaseRuntime(self.runtime) catch |err| @panic(@errorName(err));
        self.host.destroy() catch |err| @panic(@errorName(err));
    }
};

pub fn expectWithinBound(root: *const artifact.Admitted, image: []const u8) !void {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const host = authored.host;
    const resident = try host.start(authored.prepared, a, &input);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    const started = try Diagnostics.statistics(host, resident);
    try std.testing.expect(started.call_transitions > 0);
    const old = try host.checkpoint(resident, a);
    defer a.free(old.state);
    const options: host_types.Publish = .{ .quantum = 5 };
    const failed = host.publish(resident, .{ .buffer = &.{} }, .none, options);
    try std.testing.expectError(error.Capacity, failed);
    const unchanged = try host.checkpoint(resident, a);
    defer a.free(unchanged.state);
    try std.testing.expectEqualDeep(old, unchanged);
    const published = try host.publish(resident, .{ .encoded = a }, .none, options);
    defer a.free(published.outcome.encoded);
    const counters = try Diagnostics.statistics(host, resident);
    try std.testing.expect(counters.call_transitions > started.call_transitions);
    try std.testing.expect(counters.peak_call_transitions < host_types.authoredCallLimit(0));
}

pub fn expectInitialLimit(root: *const artifact.Admitted, image: []const u8) !void {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const attempt = authored.host.start(authored.prepared, a, &input);
    try std.testing.expectError(error.Limit, attempt);
}

pub fn expectPumpUnbounded(root: *const artifact.Admitted, image: []const u8) !void {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const host = authored.host;
    const resident = try host.start(authored.prepared, a, &input);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    try host.beginAdvance(resident, .none, 5);
    const slice = try metering.boundOf(host, resident) + 1;
    try std.testing.expect(try host.pump(resident, slice) == .suspended);
    const counters = try Diagnostics.statistics(host, resident);
    try std.testing.expectEqual(slice, counters.peak_call_transitions);
}

pub fn expectPackagedUnbounded(image: []const u8, arguments: []const u8, quantum: u64) !void {
    var build = try roots.buildRoot();
    defer build.deinit();
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var twin = try roots.driverStart(&guest, &build, arguments);
    defer twin.deinit();
    const state = try twin.outer.baseSession().?.stateLength();
    const host = try Host.create(a, .{ .runtime = 0, .prepared = 2, .resident = 1 });
    defer host.destroy() catch |err| @panic(@errorName(err));
    const prepared = try w6.prepareLane(host, a, image, .base);
    defer host.releasePrepared(prepared) catch |err| @panic(@errorName(err));
    const resident = try host.start(prepared, a, arguments);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    const options: host_types.Publish = .{ .quantum = quantum };
    const published = try host.publish(resident, .{ .encoded = a }, .none, options);
    defer a.free(published.outcome.encoded);
    try std.testing.expectEqual(quantum, published.guest_work);
    const counters = try Diagnostics.statistics(host, resident);
    try std.testing.expect(counters.peak_call_transitions > host_types.authoredCallLimit(state));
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
        const denied = host.restoreCapsule(prepared, a, bytes, verify, producer, reduced);
        try std.testing.expectError(error.InvalidInput, denied);
        try std.testing.expect(!custody.consumed);
    }
    const resident = try host.restoreCapsule(prepared, a, bytes, verify, producer, policy);
    try std.testing.expect(custody.consumed);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    const current = try host.checkpoint(resident, a);
    defer a.free(current.state);
    try std.testing.expectEqualSlices(u8, expected, current.state);
    try std.testing.expectEqualDeep(try roots.producerOf(target), current.producer);
}
