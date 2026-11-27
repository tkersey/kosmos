//! Host handles: validity, re-entry, capacity, caller allocation and release.
const std = @import("std");
const kosmos = @import("kosmos");
const fixtures = @import("host_fixture.zig");
const Host = kosmos.Host;
const Capsule = kosmos.Capsule;
const Fixture = fixtures.Fixture;
const a = std.testing.allocator;
const provenance: Capsule.Provenance = .{
    .execution = @splat(1),
    .custody = @splat(2),
    .publication = null,
};

test "host handles refuse stale, forged, cross-type and foreign use" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const first = try fixture.start();
    const copy = first;
    const punned: Host.Prepared = @fromBackingInt(@backingInt(first));
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(punned));
    const crossed: Host.Resident = @fromBackingInt(@backingInt(fixture.prepared));
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(crossed, a));
    for ([_]u64{ 1 << 20, 1 << 63, 0xffff, std.math.maxInt(u64) }) |bits| {
        const forged: Host.Resident = @fromBackingInt(@backingInt(first) ^ bits);
        try std.testing.expectError(error.InvalidHandle, host.checkpoint(forged, a));
    }
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(@fromBackingInt(0), a));
    var other: Fixture = try .init(false, kosmos.default_realization);
    defer other.deinit();
    const foreign = try other.start();
    try std.testing.expectError(error.InvalidHandle, other.host.checkpoint(first, a));
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(foreign, a));
    const state = try host.takeCheckpoint(first, a);
    defer a.free(state);
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(copy, a));
    try std.testing.expectError(error.InvalidHandle, host.takeCheckpoint(copy, a));
    try std.testing.expectError(error.InvalidHandle, host.close(copy));
    const successor = try fixture.restore(state);
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(copy, a));
    const resumed = try host.checkpoint(successor, a);
    defer a.free(resumed);
    try std.testing.expectEqualSlices(u8, state, resumed);
    try std.testing.expectEqual(1, host.census().resident);
    try std.testing.expectEqual(1, other.host.census().resident);
}

test "a host releases a preparation while its residents keep running" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try host.releasePrepared(fixture.prepared);
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(fixture.prepared));
    try std.testing.expectError(error.InvalidHandle, fixture.start());
    try std.testing.expectEqual(0, host.census().prepared);
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    try std.testing.expect(yielded.outcome.record.record == .yielded);
    try std.testing.expectError(error.UnfinishedSession, host.close(resident));
    try std.testing.expectError(error.InvalidState, host.abandon(resident));
    try std.testing.expectEqual(1, host.census().resident);
    var completed = try fixture.publish(resident, .resume_yield, null);
    defer completed.deinit();
    try std.testing.expectEqualSlices(
        u8,
        &fixtures.argument,
        completed.outcome.record.record.completed,
    );
    try host.close(resident);
    try std.testing.expectEqual(0, host.census().resident);
}

test "a host refuses a full table and a failed creation leaves no object" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    var residents: [fixtures.capacities.resident]Host.Resident = undefined;
    for (&residents) |*resident| resident.* = try fixture.start();
    try std.testing.expectError(error.RegistryFull, fixture.start());
    a.free(try host.takeCheckpoint(residents[0], a));
    const live = host.census().resident;
    for (0..std.math.maxInt(usize)) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const started = host.start(fixture.prepared, failing.allocator(), &fixtures.argument);
        const resident = started catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(live, host.census().resident);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(fail_index > 0);
        a.free(try host.takeCheckpoint(resident, a));
        break;
    } else return error.AllocationSweepExhausted;
    try std.testing.expectEqual(live, host.census().resident);
}

const Probe = struct {
    host: *Host,
    resident: Host.Resident,
    decision: Capsule.SwitchDecision = .rejected,
    observed: ?anyerror = null,
    calls: usize = 0,

    fn reenter(self: *Probe) void {
        self.calls += 1;
        self.observed = if (self.host.statistics(self.resident)) |_| null else |err| err;
    }
    fn publish(
        context: *anyopaque,
        _: Capsule.Binding,
        _: []const u8,
        _: []const u8,
    ) Capsule.SwitchDecision {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.reenter();
        return self.decision;
    }
    fn claim(
        context: *anyopaque,
        _: Capsule.Reference,
        _: Capsule.Record,
        _: Capsule.Reference,
    ) anyerror!void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.reenter();
    }
    fn owner(self: *Probe) Capsule.SwitchOwner {
        return .{ .context = self, .publish = publish };
    }
    fn verifier(self: *Probe) Capsule.Verifier {
        return .{ .context = self, .claim = claim };
    }
};

test "a host refuses re-entry from the callbacks it runs" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    const binding = try host.runtimeBinding(resident);
    const runtime = try host.retainRuntime(fixture.prepared);
    var probe: Probe = .{ .host = host, .resident = resident };
    const decision = try host.realize(resident, binding, runtime, provenance, probe.owner());
    try std.testing.expectEqual(.rejected, decision);
    try std.testing.expectEqual(1, probe.calls);
    try std.testing.expectEqual(error.Busy, probe.observed.?);
    try std.testing.expectEqual(binding, try host.runtimeBinding(resident));
    const cut = try host.publishCapsule(resident, a, .guest_cut, provenance);
    defer cut.deinit();
    try std.testing.expectEqual(.guest_cut, cut.kind().?);
    try host.transferCapsule(resident, cut, .guest_cut);
    probe.observed = null;
    const resumed = try host.restoreCapsule(fixture.prepared, a, cut.bytes(), probe.verifier());
    try std.testing.expectEqual(2, probe.calls);
    try std.testing.expectEqual(error.Busy, probe.observed.?);
    try std.testing.expectEqual(.core, try host.residentRealization(resumed));
    try std.testing.expectError(error.InvalidHandle, host.statistics(resident));
}

test "a host derives preparations and runtimes as handles and reads them as values" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const prepared = fixture.prepared;
    const identity = try host.runtimeIdentity(prepared);
    const derived = try host.derive(prepared, .direct);
    try std.testing.expectEqual(.direct, try host.preparedRealization(derived));
    try std.testing.expectEqual(.core, try host.preparedRealization(prepared));
    try std.testing.expectEqual(identity, try host.runtimeIdentity(derived));
    try std.testing.expectEqual(try host.hooksEnabled(prepared), try host.hooksEnabled(derived));
    const runtime = try host.retainRuntime(prepared);
    try std.testing.expectEqual(identity, try host.artifactIdentity(runtime));
    const guest = try host.prepareGuest(prepared, a, fixture.program);
    const hosted = try host.prepareWithRuntime(a, fixture.program, runtime);
    try std.testing.expectEqual(identity, try host.runtimeIdentity(guest));
    try std.testing.expectEqual(identity, try host.runtimeIdentity(hosted));
    try std.testing.expectError(error.RegistryFull, host.derive(prepared, .lockstep));
    const resident = try host.start(derived, a, &fixtures.argument);
    try std.testing.expectEqual(.direct, try host.residentRealization(resident));
    const bytes = try host.runtimeBytes(resident, a);
    defer a.free(bytes);
    const admitted = try host.admitRuntime(a, bytes, identity);
    try std.testing.expectEqual(identity, try host.artifactIdentity(admitted));
    try std.testing.expectError(error.RegistryFull, host.retainRuntime(prepared));
    try host.releaseRuntime(runtime);
    try std.testing.expectError(error.InvalidHandle, host.artifactIdentity(runtime));
    try std.testing.expectError(error.InvalidHandle, host.releaseRuntime(runtime));
    try std.testing.expectEqual(identity, try host.artifactIdentity(admitted));
    const census: Host.Census = .{ .prepared = 4, .resident = 1, .runtime = 1 };
    try std.testing.expectEqual(census, host.census());
}

test "a host counts statistics only after it observes them" {
    var fixture: Fixture = try .init(true, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const unobserved = try fixture.start();
    var silent = try fixture.publish(unobserved, .none, null);
    defer silent.deinit();
    try std.testing.expectEqual(0, (try host.statistics(unobserved)).state_projections);
    const observed = try fixture.start();
    try host.observeStatistics(observed);
    var counted = try fixture.publish(observed, .none, null);
    defer counted.deinit();
    const statistics = try host.statistics(observed);
    try std.testing.expectEqual(1, statistics.state_projections);
    try std.testing.expectEqual(1, statistics.pending_bindings);
    try std.testing.expect(statistics.transitions > 0);
}

test "destroying a host discards every live object, including an uncertain switch" {
    const host = try Host.create(a, fixtures.capacities);
    defer host.destroy();
    const program = try fixtures.image(false);
    defer a.free(program);
    const prepared = try host.prepare(a, program, .core);
    const runtime = try host.retainRuntime(prepared);
    const resident = try host.start(prepared, a, &fixtures.argument);
    var yielded = try host.publish(resident, .{ .record = a }, .none, .{});
    defer yielded.deinit();
    const bytes = try host.runtimeBytes(resident, a);
    defer a.free(bytes);
    _ = try host.admitRuntime(a, bytes, try host.artifactIdentity(runtime));
    var probe: Probe = .{ .host = host, .resident = resident, .decision = .uncertain };
    const binding = try host.runtimeBinding(resident);
    try std.testing.expectEqual(
        .uncertain,
        try host.realize(resident, binding, runtime, provenance, probe.owner()),
    );
    try std.testing.expectError(error.PublicationUncertain, host.checkpoint(resident, a));
    _ = try host.start(prepared, a, &fixtures.argument);
    const census: Host.Census = .{ .prepared = 1, .resident = 2, .runtime = 2 };
    try std.testing.expectEqual(census, host.census());
}
