//! Host handles: validity, re-entry, capacity, caller allocation and release.
const std = @import("std");
const kosmos = @import("kosmos");
const fixtures = @import("host_fixture.zig");
const Host = kosmos.Host;
const Capsule = kosmos.Capsule;
const Diagnostics = kosmos.Diagnostics;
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
    const punned: kosmos.Prepared = @fromBackingInt(@backingInt(first));
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(punned));
    try std.testing.expectEqualStrings("InvalidHandle", Diagnostics.refusal());
    const crossed: kosmos.Resident = @fromBackingInt(@backingInt(fixture.prepared));
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(crossed, a));
    for ([_]u64{ 1 << 20, 1 << 63, 0xffff, std.math.maxInt(u64) }) |bits| {
        const forged: kosmos.Resident = @fromBackingInt(@backingInt(first) ^ bits);
        try std.testing.expectError(error.InvalidHandle, host.checkpoint(forged, a));
    }
    try std.testing.expectError(
        error.InvalidHandle,
        host.checkpoint(@fromBackingInt(0), a),
    );
    var other: Fixture = try .init(false, kosmos.default_realization);
    defer other.deinit();
    const foreign = try other.start();
    try std.testing.expectError(error.InvalidHandle, other.host.checkpoint(first, a));
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(foreign, a));
    const state = (try host.takeCheckpoint(first, a)).state;
    defer a.free(state);
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(copy, a));
    try std.testing.expectError(error.InvalidHandle, host.takeCheckpoint(copy, a));
    try std.testing.expectError(error.InvalidHandle, host.close(copy));
    const successor = try fixture.restore(state);
    try std.testing.expectError(error.InvalidHandle, host.checkpoint(copy, a));
    const resumed = (try host.checkpoint(successor, a)).state;
    defer a.free(resumed);
    try std.testing.expectEqualSlices(u8, state, resumed);
    try std.testing.expectEqual(1, (try Diagnostics.census(host)).resident);
    try std.testing.expectEqual(1, (try Diagnostics.census(other.host)).resident);
}

test "a host releases a preparation while its residents keep running" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try host.releasePrepared(fixture.prepared);
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(fixture.prepared));
    try std.testing.expectError(error.InvalidHandle, fixture.start());
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).prepared);
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    try std.testing.expect(yielded.outcome.value == .yielded);
    try std.testing.expectError(error.InvalidState, host.close(resident));
    try std.testing.expectEqualStrings("UnfinishedSession", Diagnostics.refusal());
    try std.testing.expectEqual(1, (try Diagnostics.census(host)).resident);
    var completed = try fixture.publish(resident, .resume_yield, null);
    defer completed.deinit();
    try std.testing.expectEqualSlices(
        u8,
        &fixtures.argument,
        completed.outcome.value.completed,
    );
    try host.close(resident);
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).resident);
}

test "a call that succeeds leaves no reason from an earlier refusal" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    try expectUnfinished(fixture.host, resident);
    var completed = try fixture.publish(resident, .resume_yield, null);
    defer completed.deinit();
    try std.testing.expectEqualStrings("", Diagnostics.refusal());
    try fixture.host.close(resident);
}

test "a failure outside the registry names its own reason" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const certification = Diagnostics.Certification;
    try expectUnfinished(fixture.host, resident);
    try expectOwnReason(certification.Fences.create(failing.allocator()));
    try expectUnfinished(fixture.host, resident);
    try expectOwnReason(certification.createHost(failing.allocator(), fixtures.capacities, 0));
    try expectUnfinished(fixture.host, resident);
    try expectOwnReason(kosmos.Programs.retentionQuery(failing.allocator()));
}

test "a free function that succeeds leaves no reason from an earlier refusal" {
    const host = try Host.create(a, fixtures.capacities);
    defer fixtures.release(host);
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(@fromBackingInt(0)));
    try std.testing.expectEqualStrings("InvalidHandle", Diagnostics.refusal());
    const schema = try kosmos.Views.schema(a);
    defer a.free(schema);
    try std.testing.expectEqualStrings("", Diagnostics.refusal());
}

fn expectUnfinished(host: *Host, resident: kosmos.Resident) !void {
    try std.testing.expectError(error.InvalidState, host.close(resident));
    try std.testing.expectEqualStrings("UnfinishedSession", Diagnostics.refusal());
}

fn expectOwnReason(result: anytype) !void {
    const err = if (result) |_| return error.TestUnexpectedSuccess else |err| err;
    try std.testing.expectEqualStrings(@errorName(err), Diagnostics.refusal());
}

test "a host releases a resident that has committed nothing since the host created it" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const started = try fixture.start();
    try host.releaseResident(started);
    try std.testing.expectError(error.InvalidHandle, host.releaseResident(started));
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    try std.testing.expectError(error.InvalidState, host.releaseResident(resident));
    const restored = try fixture.restore(yielded.receipt().state);
    try host.releaseResident(restored);
    const cut = try host.publishCapsule(resident, a, .guest_cut, provenance);
    defer a.free(cut.capsule);
    try host.transferCapsule(resident, cut, .guest_cut);
    var probe: Probe = .{ .host = host, .resident = resident };
    const resumed = try host.restoreCapsule(
        fixture.prepared,
        a,
        cut.capsule,
        probe.verifier(),
        null,
        .{},
    );
    try host.beginAdvance(resumed, .resume_yield, 0);
    try std.testing.expectError(error.InvalidState, host.releaseResident(resumed));
    for (0..64) |_| {
        if (try host.pump(resumed, 1 << 16) == .cut) break;
    } else return error.TestCutUnreached;
    a.free((try host.takeCheckpoint(resumed, a)).state);
    const again = try host.restoreCapsule(
        fixture.prepared,
        a,
        cut.capsule,
        probe.verifier(),
        null,
        .{},
    );
    try host.releaseResident(again);
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).resident);
}

test "a host discards an advanced candidate after checkpoint allocation fails" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    {
        const candidate = try fixture.start();
        defer host.discardResident(candidate) catch |err|
            std.debug.panic("{s}", .{@errorName(err)});
        var yielded = try fixture.publish(candidate, .none, null);
        defer yielded.deinit();
        try std.testing.expectError(error.InvalidState, host.releaseResident(candidate));
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        const retired = host.takeCheckpoint(candidate, failing.allocator());
        try std.testing.expectError(error.OutOfMemory, retired);
        try std.testing.expectEqual(1, (try Diagnostics.census(host)).resident);
    }
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).resident);
}

test "a host refuses a full table and a failed creation leaves no object" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    var residents: [fixtures.capacities.resident]kosmos.Resident = undefined;
    for (&residents) |*resident| resident.* = try fixture.start();
    try std.testing.expectError(error.RegistryFull, fixture.start());
    try std.testing.expectEqualStrings("RegistryFull", Diagnostics.refusal());
    a.free((try host.takeCheckpoint(residents[0], a)).state);
    const live = (try Diagnostics.census(host)).resident;
    for (0..std.math.maxInt(usize)) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const started = host.start(
            fixture.prepared,
            failing.allocator(),
            &fixtures.argument,
        );
        const resident = started catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(live, (try Diagnostics.census(host)).resident);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(fail_index > 0);
        a.free((try host.takeCheckpoint(resident, a)).state);
        break;
    } else return error.AllocationSweepExhausted;
    try std.testing.expectEqual(live, (try Diagnostics.census(host)).resident);
}

const Probe = struct {
    host: *Host,
    resident: kosmos.Resident,
    decision: Capsule.SwitchDecision = .rejected,
    observed: ?anyerror = null,
    calls: usize = 0,
    destroys: bool = false,

    fn attempt(self: *Probe) anyerror!void {
        if (self.destroys) return self.host.destroy();
        _ = try Diagnostics.statistics(self.host, self.resident);
    }
    fn reenter(self: *Probe) void {
        self.calls += 1;
        self.observed = if (self.attempt()) |_| null else |err| err;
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
    ) Capsule.ClaimError!void {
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
    const decision = try host.realize(
        resident,
        binding,
        runtime,
        provenance,
        probe.owner(),
        .{},
    );
    try std.testing.expectEqual(.rejected, decision);
    try std.testing.expectEqual(1, probe.calls);
    try std.testing.expectEqual(error.Busy, probe.observed.?);
    try std.testing.expectEqualStrings("", Diagnostics.refusal());
    try std.testing.expectEqual(binding, try host.runtimeBinding(resident));
    const cut = try host.publishCapsule(resident, a, .guest_cut, provenance);
    defer a.free(cut.capsule);
    try std.testing.expectEqual(.guest_cut, cut.ticket.kind.?);
    try host.transferCapsule(resident, cut, .guest_cut);
    probe.observed = null;
    const resumed = try host.restoreCapsule(
        fixture.prepared,
        a,
        cut.capsule,
        probe.verifier(),
        null,
        .{},
    );
    try std.testing.expectEqual(2, probe.calls);
    try std.testing.expectEqual(error.Busy, probe.observed.?);
    try std.testing.expectEqualStrings("", Diagnostics.refusal());
    try std.testing.expectEqual(.core, try host.residentRealization(resumed));
    try std.testing.expectError(error.InvalidHandle, Diagnostics.statistics(host, resident));
}

const Reentry = struct {
    child: std.mem.Allocator,
    host: ?*Host = null,
    resident: kosmos.Resident = undefined,
    attempted: bool = false,
    observed: ?anyerror = null,

    fn allocator(self: *Reentry) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .free = free,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }
    fn alloc(pointer: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Reentry = @ptrCast(@alignCast(pointer));
        if (self.host != null and !self.attempted) {
            self.attempted = true;
            if (self.host.?.checkpoint(self.resident, self.child)) |bytes| {
                self.child.free(bytes.state);
                self.observed = error.AcceptedReentrancy;
            } else |err| self.observed = err;
        }
        return self.child.rawAlloc(len, alignment, ra);
    }
    fn free(pointer: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Reentry = @ptrCast(@alignCast(pointer));
        self.child.rawFree(bytes, alignment, ra);
    }
};

test "a host refuses re-entry from the resident's allocator" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    var reentry: Reentry = .{ .child = a };
    reentry.resident = try fixture.host.start(
        fixture.prepared,
        reentry.allocator(),
        &fixtures.argument,
    );
    reentry.host = fixture.host;
    var published = try fixture.publish(reentry.resident, .none, 1);
    defer published.deinit();
    try std.testing.expect(reentry.attempted);
    try std.testing.expectEqual(error.Busy, reentry.observed.?);
    try std.testing.expectEqualStrings("", Diagnostics.refusal());
}

test "a host derives preparations and runtimes as handles and reads them as values" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const prepared = fixture.prepared;
    const derived = try host.derive(prepared, .direct);
    try std.testing.expectEqual(try host.hooksEnabled(prepared), try host.hooksEnabled(derived));
    const runtime = try host.retainRuntime(prepared);
    const identity = try host.artifactIdentity(runtime);
    const hosted = try host.prepareWithRuntime(a, fixture.program, runtime, .{});
    const lockstep = try Diagnostics.derive(host, hosted, .lockstep);
    try std.testing.expectError(error.RegistryFull, host.derive(prepared, .core));
    const resident = try host.start(derived, a, &fixtures.argument);
    try std.testing.expectEqual(.direct, try host.residentRealization(resident));
    const paired = try host.start(lockstep, a, &fixtures.argument);
    try std.testing.expectEqual(.lockstep, try Diagnostics.realization(host, paired));
    try std.testing.expectEqual(.direct, try host.residentRealization(paired));
    try host.releaseResident(paired);
    const bytes = try host.encodeRuntime(runtime, a);
    defer a.free(bytes);
    const admitted = try host.admitRuntime(a, bytes, identity);
    try std.testing.expectEqual(identity, try host.artifactIdentity(admitted));
    try std.testing.expectError(error.RegistryFull, host.retainRuntime(prepared));
    try host.releaseRuntime(runtime);
    try std.testing.expectError(error.InvalidHandle, host.artifactIdentity(runtime));
    try std.testing.expectError(error.InvalidHandle, host.releaseRuntime(runtime));
    try std.testing.expectEqual(identity, try host.artifactIdentity(admitted));
    const census: Diagnostics.Census = .{ .prepared = 4, .resident = 1, .runtime = 1 };
    try std.testing.expectEqual(census, try Diagnostics.census(host));
}

test "a host reads the runtime a resident runs without moving it onto the core" {
    var fixture: Fixture = try .init(true, .direct);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    const prepared = try host.retainRuntime(fixture.prepared);
    const running = try host.residentRuntime(resident);
    try std.testing.expect(running != prepared);
    const identity = try host.artifactIdentity(prepared);
    try std.testing.expectEqual(identity, try host.artifactIdentity(running));
    try std.testing.expectEqual(.direct, try Diagnostics.realization(host, resident));
    try host.releaseRuntime(running);
    var requested = try fixture.publish(resident, .none, null);
    defer requested.deinit();
    var probe: Probe = .{ .host = host, .resident = resident, .decision = .uncertain };
    const binding = try host.runtimeBinding(resident);
    const decision = try host.realize(
        resident,
        binding,
        prepared,
        provenance,
        probe.owner(),
        .{},
    );
    try std.testing.expectEqual(.uncertain, decision);
    try std.testing.expectError(error.PublicationUncertain, host.residentRuntime(resident));
    probe.decision = .committed;
    try std.testing.expectEqual(.committed, try host.resolveRealization(resident, probe.owner()));
    const switched = try host.residentRuntime(resident);
    try std.testing.expectEqual(identity, try host.artifactIdentity(switched));
    try std.testing.expectError(error.RegistryFull, host.residentRuntime(resident));
    probe.decision = .uncertain;
    const next = try host.runtimeBinding(resident);
    const uncertain = try host.realize(
        resident,
        next,
        prepared,
        provenance,
        probe.owner(),
        .{},
    );
    try std.testing.expectEqual(.uncertain, uncertain);
    try host.discardResident(resident);
    const stale = host.resolveRealization(resident, probe.owner());
    try std.testing.expectError(error.InvalidHandle, stale);
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).resident);
}

test "first preparation admits the builtin once with the Host allocator" {
    var owner = std.testing.FailingAllocator.init(a, .{});
    const capacities: Host.Capacities = .{ .prepared = 1, .resident = 0, .runtime = 0 };
    const host = try Host.create(owner.allocator(), capacities);
    defer fixtures.release(host);
    const program = try fixtures.image(false);
    defer a.free(program);
    const initial = owner.allocated_bytes - owner.freed_bytes;
    owner.fail_index = owner.alloc_index;
    try std.testing.expectError(error.OutOfMemory, host.prepare(a, program, .direct));
    owner.fail_index = std.math.maxInt(usize);
    var guest = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, host.prepare(guest.allocator(), program, .core));
    try std.testing.expectEqual(initial, owner.allocated_bytes - owner.freed_bytes);
    try host.releasePrepared(try host.prepare(a, program, .direct));
    try std.testing.expect(owner.allocated_bytes - owner.freed_bytes > initial);
    owner.fail_index = owner.alloc_index;
    try host.releasePrepared(try Diagnostics.prepare(host, a, program, .lockstep));
}

test "a diagnostic preparation holds one preparation slot in every realization" {
    const capacities: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
    const host = try Host.create(a, capacities);
    defer fixtures.release(host);
    const program = try fixtures.image(false);
    defer a.free(program);
    for (std.enums.values(Diagnostics.Realization)) |realization| {
        const prepared = try Diagnostics.prepare(host, a, program, realization);
        const refused = Diagnostics.prepare(host, a, program, realization);
        try std.testing.expectError(error.RegistryFull, refused);
        const resident = try host.start(prepared, a, &fixtures.argument);
        try std.testing.expectEqual(realization, try Diagnostics.realization(host, resident));
        try host.releaseResident(resident);
        try host.releasePrepared(prepared);
    }
}

test "a host counts statistics only after it observes them" {
    var fixture: Fixture = try .init(true, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const unobserved = try fixture.start();
    var silent = try fixture.publish(unobserved, .none, null);
    defer silent.deinit();
    const silence = try Diagnostics.statistics(host, unobserved);
    try std.testing.expectEqual(0, silence.state_projections);
    const observed = try fixture.start();
    try Diagnostics.observeStatistics(host, observed);
    var counted = try fixture.publish(observed, .none, null);
    defer counted.deinit();
    const statistics = try Diagnostics.statistics(host, observed);
    try std.testing.expectEqual(1, statistics.state_projections);
    try std.testing.expectEqual(1, statistics.pending_bindings);
    try std.testing.expect(statistics.transitions > 0);
}

test "destroying a host discards every live object, including an uncertain switch" {
    const host = try Host.create(a, fixtures.capacities);
    defer fixtures.release(host);
    const program = try fixtures.image(false);
    defer a.free(program);
    const prepared = try host.prepare(a, program, .core);
    const runtime = try host.retainRuntime(prepared);
    const resident = try host.start(prepared, a, &fixtures.argument);
    const yielded = try host.publish(resident, .{ .encoded = a }, .none, .{});
    defer fixtures.releasePublication(yielded);
    const bytes = try host.encodeRuntime(runtime, a);
    defer a.free(bytes);
    _ = try host.admitRuntime(a, bytes, try host.artifactIdentity(runtime));
    var probe: Probe = .{ .host = host, .resident = resident, .decision = .uncertain };
    const binding = try host.runtimeBinding(resident);
    try std.testing.expectEqual(
        .uncertain,
        try host.realize(resident, binding, runtime, provenance, probe.owner(), .{}),
    );
    try std.testing.expectError(
        error.PublicationUncertain,
        host.checkpoint(resident, a),
    );
    _ = try host.start(prepared, a, &fixtures.argument);
    const census: Diagnostics.Census = .{ .prepared = 1, .resident = 2, .runtime = 2 };
    try std.testing.expectEqual(census, try Diagnostics.census(host));
}

const Teardown = struct {
    child: std.mem.Allocator,
    host: ?*Host = null,
    other: kosmos.Resident = undefined,
    refusals: usize = 0,
    admitted: usize = 0,

    fn allocator(self: *Teardown) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(pointer: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Teardown = @ptrCast(@alignCast(pointer));
        return self.child.rawAlloc(len, alignment, ra);
    }
    fn resize(
        pointer: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) bool {
        const self: *Teardown = @ptrCast(@alignCast(pointer));
        return self.child.rawResize(memory, alignment, len, ra);
    }
    fn remap(
        pointer: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *Teardown = @ptrCast(@alignCast(pointer));
        return self.child.rawRemap(memory, alignment, len, ra);
    }
    fn free(pointer: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Teardown = @ptrCast(@alignCast(pointer));
        if (self.host) |host| {
            if (Diagnostics.statistics(host, self.other)) |_| {
                self.admitted += 1;
            } else |err| switch (err) {
                error.Busy => self.refusals += 1,
                else => self.admitted += 1,
            }
            if (Diagnostics.census(host)) |_| self.admitted += 1 else |_| self.refusals += 1;
        }
        self.child.rawFree(memory, alignment, ra);
    }
};

test "a host refuses destroy inside a call and every call while it destroys" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    const binding = try host.runtimeBinding(resident);
    const runtime = try host.retainRuntime(fixture.prepared);
    var probe: Probe = .{ .host = host, .resident = resident, .destroys = true };
    const decision = try host.realize(
        resident,
        binding,
        runtime,
        provenance,
        probe.owner(),
        .{},
    );
    try std.testing.expectEqual(.rejected, decision);
    try std.testing.expectEqual(error.Busy, probe.observed.?);
    const census: Diagnostics.Census = .{ .prepared = 1, .resident = 1, .runtime = 1 };
    try std.testing.expectEqual(census, try Diagnostics.census(host));
    const owned = try Host.create(a, fixtures.capacities);
    var teardown: Teardown = .{ .child = a };
    const prepared = try owned.prepare(a, fixture.program, .core);
    _ = try owned.start(prepared, teardown.allocator(), &fixtures.argument);
    teardown.other = try owned.start(prepared, a, &fixtures.argument);
    teardown.host = owned;
    try owned.destroy();
    try std.testing.expect(teardown.refusals > 0);
    try std.testing.expectEqual(0, teardown.admitted);
}

test "a host with zero capacities refuses creation and every handle" {
    const host = try Host.create(a, .{ .prepared = 0, .resident = 0, .runtime = 0 });
    defer fixtures.release(host);
    const program = try fixtures.image(false);
    defer a.free(program);
    try std.testing.expectError(error.RegistryFull, host.prepare(a, program, .core));
    try std.testing.expectError(error.RegistryFull, host.admitRuntime(a, program, @splat(0)));
    for ([_]u64{ 0, 1 << 16, std.math.maxInt(u64) }) |bits| {
        const prepared: kosmos.Prepared = @fromBackingInt(bits);
        const resident: kosmos.Resident = @fromBackingInt(bits);
        try std.testing.expectError(
            error.InvalidHandle,
            host.start(prepared, a, &.{}),
        );
        try std.testing.expectError(error.InvalidHandle, host.checkpoint(resident, a));
    }
    const census: Diagnostics.Census = .{ .prepared = 0, .resident = 0, .runtime = 0 };
    try std.testing.expectEqual(census, try Diagnostics.census(host));
}

fn expectRuntimeCopy(host: *Host, runtime: kosmos.RuntimeArtifact) !void {
    const copy = try host.copyRuntime(runtime);
    const identity = try host.artifactIdentity(runtime);
    try std.testing.expectEqual(identity, try host.artifactIdentity(copy));
    const encoded = try host.encodeRuntime(copy, a);
    defer a.free(encoded);
    try std.testing.expectEqual(identity, digestOf(encoded));
    const manifest = try host.runtimeManifest(copy, a);
    defer a.free(manifest.text);
    try std.testing.expect(manifest.lineage == null);
    try std.testing.expect(encoded.len > manifest.code_bytes + manifest.evidence_bytes);
    const image = try host.runtimeImage(copy, a);
    defer a.free(image);
    try std.testing.expectEqual(manifest.code_bytes, image.len);
    try std.testing.expect(std.mem.indexOf(u8, encoded, image) != null);
    try std.testing.expect(manifest.requirements.base.len > 0);
    try std.testing.expect(manifest.policy.len > 0 and manifest.horos_package.len > 0);
    const owned = manifest.horos_package.len + manifest.zig.len + manifest.policy.len +
        manifest.requirements.base.len + manifest.requirements.admission.len +
        manifest.requirements.bridge.len;
    try std.testing.expectEqual(owned, manifest.text.len);
    try host.releaseRuntime(copy);
}

test "a host serves runtime, view, capsule and experiment values" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    const runtime = try host.retainRuntime(fixture.prepared);
    try expectRuntimeCopy(host, runtime);
    const state = (try host.checkpoint(resident, a)).state;
    defer a.free(state);
    const scope: kosmos.Views.Scope = .{
        .checkpoint = digestOf(state),
        .execution = @splat(3),
        .guest_revision = 1,
        .realization_revision = 0,
        .disclosure = @splat(4),
    };
    const view = try host.inspect(fixture.prepared, a, state, scope, null);
    defer a.free(view);
    try std.testing.expect(view.len > 0);
    const cut = try host.publishCapsule(resident, a, .guest_cut, provenance);
    defer a.free(cut.capsule);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const envelope = try Capsule.read(arena.allocator(), cut.capsule);
    try std.testing.expectEqual(.guest_cut, envelope.record.kind);
    try std.testing.expectEqualSlices(u8, state, envelope.checkpoint);
    const analysis = try kosmos.Analysis.interpretation(arena.allocator(), fixture.program, null);
    try std.testing.expect(analysis.functions.len > 0);
    const experiment = try host.startExperiment(
        runtime,
        a,
        fixture.program,
        state,
        kosmos.packaged_root,
    );
    const segment = for (0..1024) |_| switch (try host.pumpExperiment(experiment, 31)) {
        .suspended => {},
        .complete => |done| break done,
    } else return error.TestExperimentIncomplete;
    defer for ([_][]u8{ segment.checkpoint, segment.observation }) |bytes| a.free(bytes);
    try std.testing.expectEqualSlices(u8, state, segment.checkpoint);
    try std.testing.expectEqual(.ready, (try host.experimentStatus(experiment)).phase);
    const outer = try host.checkpointExperiment(experiment, a);
    defer a.free(outer);
    try host.releaseExperiment(experiment);
    try std.testing.expectError(error.InvalidHandle, host.experimentStatus(experiment));
    const restored = try host.restoreExperiment(runtime, a, fixture.program, outer);
    try host.releaseExperiment(restored);
}

test "the compiler, view and analysis functions return values the caller owns" {
    const bytes = try kosmos.Compiler.compile(a, null, .{});
    defer a.free(bytes);
    const digest = digestOf(bytes);
    const host = try Host.create(a, fixtures.capacities);
    defer fixtures.release(host);
    const runtime = try host.admitRuntime(a, bytes, digest);
    try host.validateRuntime(runtime, a, .{});
    try host.validateRuntimeAgainst(runtime, runtime, a, .{});
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const exported = try kosmos.Compiler.exportSource(arena.allocator(), bytes, digest, .{});
    const source = exported.source.lowering;
    try std.testing.expectEqual(digest, source.realization);
    try std.testing.expect(source.guest == null and source.lineage == null);
    try std.testing.expect(!std.mem.allEqual(u8, &source.emitter, 0));
    const module = source.generic.module;
    const references = try kosmos.Compiler.sourceReferences(arena.allocator(), module);
    try std.testing.expectEqual(source.generic.digest, references.source);
    const query = try kosmos.Programs.retentionQuery(arena.allocator());
    try std.testing.expect(query.functions.len > 0);
    const example = try kosmos.Programs.exampleGuestAnalysis(arena.allocator());
    try std.testing.expect(example.functions.len > 0);
    const schema = try kosmos.Views.schema(a);
    defer a.free(schema);
    try std.testing.expect(schema.len > 0);
}

fn digestOf(bytes: []const u8) kosmos.Digest {
    var digest: kosmos.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

test "finite core pumps retain the same outer capsule as the base" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    try Diagnostics.Certification.attach(host, 1);
    const reference = try Diagnostics.deriveBase(host, fixture.prepared);
    const candidate = try fixture.start();
    const base = try host.start(reference, a, &fixtures.argument);
    try std.testing.expectEqual(.core, try host.residentRealization(candidate));
    try std.testing.expect((try Diagnostics.physical(host, candidate)).executor == .compiled);
    try std.testing.expect((try Diagnostics.physical(host, base)).executor == .base);
    try host.releasePrepared(fixture.prepared);
    try host.releasePrepared(reference);
    try host.beginAdvance(candidate, .none, 256);
    try host.beginAdvance(base, .none, 256);
    for ([_]u64{ 0, 1, 31 }) |budget| {
        const expected = try host.pump(base, budget);
        try std.testing.expectEqualDeep(expected, try host.pump(candidate, budget));
        const first = try host.publishCapsule(base, a, .outer_execution, provenance);
        defer a.free(first.capsule);
        const second = try host.publishCapsule(
            candidate,
            a,
            .outer_execution,
            provenance,
        );
        defer a.free(second.capsule);
        try std.testing.expectEqualSlices(u8, first.capsule, second.capsule);
    }
}

test "a derived preparation retries a refused compilation and shares its result" {
    var code = std.testing.FailingAllocator.init(a, .{ .resize_fail_index = 0 });
    const host = try Host.create(code.allocator(), fixtures.capacities);
    defer fixtures.release(host);
    try Diagnostics.Certification.attach(host, 1);
    const program = try fixtures.image(false);
    defer a.free(program);
    const prepared = try host.prepare(a, program, .direct);
    try std.testing.expect((try Diagnostics.selection(host, prepared)) == .pending);
    code.fail_index = code.alloc_index;
    const derived = try host.derive(prepared, .core);
    const refusal = try Diagnostics.selection(host, derived);
    try std.testing.expect(refusal == .refused and refusal.refused == .allocation);
    const first = try host.start(derived, a, &fixtures.argument);
    try std.testing.expect((try Diagnostics.physical(host, first)).executor == .base);
    code.fail_index = std.math.maxInt(usize);
    const retried = try host.derive(prepared, .core);
    try std.testing.expect((try Diagnostics.selection(host, retried)) == .compiled);
    try std.testing.expect((try Diagnostics.selection(host, prepared)) == .compiled);
    const requests = code.alloc_index;
    const second = try host.start(derived, a, &fixtures.argument);
    try std.testing.expect((try Diagnostics.physical(host, second)).executor == .compiled);
    const third = try host.start(retried, a, &fixtures.argument);
    try std.testing.expectEqual(requests, code.alloc_index);
    try std.testing.expectEqual(.core, try host.residentRealization(third));
}

const Revisions = struct { outer: u64, guest: u64 };

fn revisionsOf(capsule: []const u8) !Revisions {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const record = (try Capsule.read(arena.allocator(), capsule)).record;
    return .{ .outer = record.outer_revision, .guest = record.guest_revision };
}

const Accept = struct {
    claims: usize = 0,

    fn claim(
        context: *anyopaque,
        _: Capsule.Reference,
        _: Capsule.Record,
        _: Capsule.Reference,
    ) Capsule.ClaimError!void {
        const self: *Accept = @ptrCast(@alignCast(context));
        self.claims += 1;
    }
    fn verifier(self: *Accept) Capsule.Verifier {
        return .{ .context = self, .claim = claim };
    }
};

fn restart(fixture: *Fixture, state: []const u8, floor: ?u64) !kosmos.Resident {
    const revision_floor = floor orelse return fixture.restore(state);
    const root = kosmos.packaged_root;
    return fixture.host.restoreFloored(fixture.prepared, a, state, root, revision_floor);
}

fn restartedCut(fixture: *Fixture, state: []const u8, floor: ?u64) ![]u8 {
    const host = fixture.host;
    const resident = try restart(fixture, state, floor);
    var observed = try fixture.publish(resident, .none, 0);
    defer observed.deinit();
    const receipt = try host.publishCapsule(resident, a, .guest_cut, provenance);
    errdefer a.free(receipt.capsule);
    try host.transferCapsule(resident, receipt, .guest_cut);
    return receipt.capsule;
}

fn hydratedCut(fixture: *Fixture, capsule: []const u8) !Revisions {
    const host = fixture.host;
    var accept: Accept = .{};
    const verifier = accept.verifier();
    const resumed = try host.restoreCapsule(fixture.prepared, a, capsule, verifier, null, .{});
    try std.testing.expectEqual(1, accept.claims);
    const receipt = try host.publishCapsule(resumed, a, .guest_cut, provenance);
    defer a.free(receipt.capsule);
    try host.transferCapsule(resumed, receipt, .guest_cut);
    return revisionsOf(receipt.capsule);
}

test "a restart from a checkpoint numbers its outer revisions above the dropped capsule" {
    for ([_]kosmos.Realization{ .core, .direct }) |realization| {
        var fixture: Fixture = try .init(false, realization);
        defer fixture.deinit();
        var yielded = try fixture.publish(try fixture.start(), .none, null);
        defer yielded.deinit();
        const state = yielded.receipt().state;
        const dropped = try restartedCut(&fixture, state, null);
        defer a.free(dropped);
        const unfloored = try restartedCut(&fixture, state, 0);
        defer a.free(unfloored);
        try std.testing.expectEqualSlices(u8, dropped, unfloored);
        const before = try revisionsOf(dropped);
        const floor = before.outer + 1;
        const restarted = try restartedCut(&fixture, state, floor);
        defer a.free(restarted);
        const after = try revisionsOf(restarted);
        try std.testing.expect(after.outer > before.outer);
        try std.testing.expect(after.outer >= floor);
        try std.testing.expectEqual(before.guest, after.guest);
        const hydrated = try hydratedCut(&fixture, restarted);
        try std.testing.expectEqual(after.outer + 1, hydrated.outer);
        try std.testing.expectEqual(after.guest, hydrated.guest);
    }
}

test "a resident reports its floored revision, each begin and pump, and its projection" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    var yielded = try fixture.publish(try fixture.start(), .none, null);
    defer yielded.deinit();
    const state = yielded.receipt().state;
    const unfloored = try fixture.restore(state);
    const start = try host.residentRevision(unfloored);
    try std.testing.expectEqual(start, try host.residentRevision(try restart(&fixture, state, 0)));
    const floor = start + 7;
    const resident = try restart(&fixture, state, floor);
    try std.testing.expectEqual(floor, try host.residentRevision(resident));
    try host.beginAdvance(resident, .resume_yield, 256);
    try std.testing.expectEqual(floor + 1, try host.residentRevision(resident));
    _ = try host.pump(resident, 0);
    try std.testing.expectEqual(floor + 2, try host.residentRevision(resident));
    try std.testing.expectEqual(floor + 2, (try host.runtimeBinding(resident)).outer_revision);
    var direct: Fixture = try .init(false, .direct);
    defer direct.deinit();
    var direct_yield = try direct.publish(try direct.start(), .none, null);
    defer direct_yield.deinit();
    for ([_]?u64{ null, floor }) |selected| {
        const parked = try restart(&direct, direct_yield.receipt().state, selected);
        try std.testing.expectEqual(.direct, try Diagnostics.realization(direct.host, parked));
        const projected = try direct.host.residentRevision(parked);
        if (selected) |revision_floor| try std.testing.expectEqual(revision_floor, projected);
        const cut = try direct.host.publishCapsule(parked, a, .guest_cut, provenance);
        defer a.free(cut.capsule);
        try std.testing.expectEqual(.core, try Diagnostics.realization(direct.host, parked));
        try std.testing.expectEqual(projected, (try revisionsOf(cut.capsule)).outer);
        try std.testing.expectEqual(projected, try direct.host.residentRevision(parked));
    }
}
