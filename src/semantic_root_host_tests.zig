const std = @import("std");
const ValidationPolicy = @import("boundary/functions.zig").ValidationPolicy;
const host_types = @import("boundary/host.zig");
const artifact = @import("semantic/artifact.zig");
const roots = @import("semantic_root_tests.zig");
const metering = @import("compiled/metering.zig");
const w6 = @import("compiled/w6.zig");
const base = @import("base/session.zig");
const capsules = @import("semantic/capsule.zig");
const protocol = @import("horos_data").invocation;
const GuestPrepared = base.Prepared;
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const Certification = Diagnostics.Certification;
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
        const host = try Host.create(a, .{ .runtime = 1, .prepared = 1, .resident = 3 });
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

const Reject = struct {
    fn publish(
        _: *anyopaque,
        _: capsules.Binding,
        _: []const u8,
        _: []const u8,
    ) capsules.SwitchDecision {
        return .rejected;
    }
};

fn parked(host: *Host, resident: host_types.Resident) !void {
    try host.beginAdvance(resident, .none, 1 << 20);
    while (try host.pump(resident, 1 << 16) == .suspended) {}
}

pub fn expectUnmeasuredBelowFloor(root: *const artifact.Admitted, image: []const u8) !void {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const host = authored.host;
    const resident = try host.start(authored.prepared, a, &input);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    const measured = base.Test.measured_lengths;
    try parked(host, resident);
    const old = try host.checkpoint(resident, a);
    a.free(old.state);
    const receipt = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 0,
        .checkpoint = .receipt,
    });
    a.free(receipt.outcome.encoded);
    if (receipt.checkpoint) |held| a.free(held.state);
    const observed = try host.runtimeObservation(resident, a);
    a.free(observed.observation);
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{ .quantum = 5 });
    a.free(published.outcome.encoded);
    var context: u8 = 0;
    const publisher: capsules.SwitchOwner = .{ .context = &context, .publish = Reject.publish };
    const policy: ValidationPolicy = .{ .approved_roots = &.{root.identity} };
    const binding = try host.runtimeBinding(resident);
    const runtime = authored.runtime;
    const provenance = roots.provenance;
    const realized = try host.realize(resident, binding, runtime, provenance, publisher, policy);
    try std.testing.expectEqual(capsules.SwitchDecision.rejected, realized);
    try std.testing.expectEqual(measured, base.Test.measured_lengths);
    const counters = try Diagnostics.statistics(host, resident);
    try std.testing.expect(counters.peak_call_transitions <= host_types.authoredCallLimit(0));
}

pub fn expectEntryBound(
    root: *const artifact.Admitted,
    image: []const u8,
    arguments: []const u8,
) !u64 {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const host = authored.host;
    const resident = try host.start(authored.prepared, a, arguments);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    try parked(host, resident);
    const bound = try metering.boundOf(host, resident);
    try std.testing.expectError(error.Limit, host.checkpoint(resident, a));
    const checked = try Diagnostics.statistics(host, resident);
    try std.testing.expectEqual(bound, checked.peak_call_transitions);
    const receipt = host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 0,
        .checkpoint = .receipt,
    });
    try std.testing.expectError(error.Limit, receipt);
    const published = try Diagnostics.statistics(host, resident);
    try std.testing.expectEqual(bound, published.call_transitions - checked.call_transitions);
    try std.testing.expectEqual(bound, try metering.boundOf(host, resident));
    return bound;
}

fn replyFor(host: *Host, resident: host_types.Resident, value: u64) ![]u8 {
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{ .quantum = 0 });
    defer a.free(published.outcome.encoded);
    var outcome = try protocol.decode(protocol.Outcome, a, published.outcome.encoded);
    defer outcome.deinit();
    var request = try protocol.decode(protocol.Request, a, outcome.value.requested.request);
    defer request.deinit();
    return protocol.encodeOwned(protocol.Result, a, .{
        .request_identity = request.value.request_identity,
        .value = &std.mem.toBytes(value),
    });
}

pub fn expectRetriedWork(
    root: *const artifact.Admitted,
    image: []const u8,
    arguments: []const u8,
    value: u64,
) !void {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const host = authored.host;
    const deferred = try host.start(authored.prepared, a, arguments);
    defer host.discardResident(deferred) catch |err| @panic(@errorName(err));
    const measured = try host.start(authored.prepared, a, arguments);
    defer host.discardResident(measured) catch |err| @panic(@errorName(err));
    try parked(host, deferred);
    try parked(host, measured);
    const reply = reply: {
        const asker = try host.start(authored.prepared, a, arguments);
        defer host.discardResident(asker) catch |err| @panic(@errorName(err));
        try parked(host, asker);
        break :reply try replyFor(host, asker, value);
    };
    defer a.free(reply);
    const key: Certification.Key = .{ .issuer = 1, .sequence = 1 };
    try Certification.attach(host, key.issuer);
    try Certification.arm(host, deferred, key);
    const before = try Diagnostics.statistics(host, deferred);
    const published = try host.publish(deferred, .{ .encoded = a }, .{ .reply = reply }, .{});
    defer a.free(published.outcome.encoded);
    const sealed = published.evidence orelse return error.MissingEvidence;
    defer a.free(sealed.record);
    const after = try Diagnostics.statistics(host, deferred);
    const work = after.call_transitions - before.call_transitions;
    try std.testing.expect(work > try metering.boundOf(host, deferred));
    const twin = try metering.measuredPublish(a, host, measured, .{ .reply = reply });
    defer a.free(twin.outcome);
    try std.testing.expectEqual(twin.work, work);
    try std.testing.expectEqualSlices(u8, twin.outcome, published.outcome.encoded);
    const prepared = authored.prepared;
    const maximum = std.math.maxInt(u64);
    const replayed = try Certification.replay(host, prepared, a, sealed.record, maximum, null);
    try std.testing.expect(replayed.verdict.? == .agreement);
}

pub fn expectGrowthRefused(
    root: *const artifact.Admitted,
    image: []const u8,
    arguments: []const u8,
) !void {
    var authored = try Authored.init(root, image);
    defer authored.deinit();
    const host = authored.host;
    const resident = try host.start(authored.prepared, a, arguments);
    defer host.discardResident(resident) catch |err| @panic(@errorName(err));
    try parked(host, resident);
    const reply = try replyFor(host, resident, 0);
    defer a.free(reply);
    const bound = try metering.boundOf(host, resident);
    const before = try Diagnostics.statistics(host, resident);
    const grown = host.publish(resident, .{ .encoded = a }, .{ .reply = reply }, .{});
    try std.testing.expectError(error.Limit, grown);
    const after = try Diagnostics.statistics(host, resident);
    try std.testing.expectEqual(bound, after.call_transitions - before.call_transitions);
    try std.testing.expectEqual(bound, try metering.boundOf(host, resident));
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
