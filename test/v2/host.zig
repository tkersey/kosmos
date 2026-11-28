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
    try std.testing.expectEqual(1, (try host.census()).resident);
    try std.testing.expectEqual(1, (try other.host.census()).resident);
}

test "a host releases a preparation while its residents keep running" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try host.releasePrepared(fixture.prepared);
    try std.testing.expectError(error.InvalidHandle, host.releasePrepared(fixture.prepared));
    try std.testing.expectError(error.InvalidHandle, fixture.start());
    try std.testing.expectEqual(0, (try host.census()).prepared);
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    try std.testing.expect(yielded.outcome.value == .yielded);
    try std.testing.expectError(error.UnfinishedSession, host.close(resident));
    try std.testing.expectError(error.InvalidState, host.abandon(resident));
    try std.testing.expectEqual(1, (try host.census()).resident);
    var completed = try fixture.publish(resident, .resume_yield, null);
    defer completed.deinit();
    try std.testing.expectEqualSlices(
        u8,
        &fixtures.argument,
        completed.outcome.value.completed,
    );
    try host.close(resident);
    try std.testing.expectEqual(0, (try host.census()).resident);
}

test "a host refuses a full table and a failed creation leaves no object" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    var residents: [fixtures.capacities.resident]Host.Resident = undefined;
    for (&residents) |*resident| resident.* = try fixture.start();
    try std.testing.expectError(error.RegistryFull, fixture.start());
    a.free(try host.takeCheckpoint(residents[0], a));
    const live = (try host.census()).resident;
    for (0..std.math.maxInt(usize)) |fail_index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_index });
        const started = host.start(fixture.prepared, failing.allocator(), &fixtures.argument);
        const resident = started catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(live, (try host.census()).resident);
            continue;
        };
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expect(fail_index > 0);
        a.free(try host.takeCheckpoint(resident, a));
        break;
    } else return error.AllocationSweepExhausted;
    try std.testing.expectEqual(live, (try host.census()).resident);
}

const Probe = struct {
    host: *Host,
    resident: Host.Resident,
    decision: Capsule.SwitchDecision = .rejected,
    observed: ?anyerror = null,
    calls: usize = 0,
    destroys: bool = false,

    fn attempt(self: *Probe) anyerror!void {
        if (self.destroys) return self.host.destroy();
        _ = try self.host.statistics(self.resident);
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
    defer a.free(cut.capsule);
    try std.testing.expectEqual(.guest_cut, cut.kind().?);
    try host.transferCapsule(resident, cut, .guest_cut);
    probe.observed = null;
    const resumed = try host.restoreCapsule(fixture.prepared, a, cut.capsule, probe.verifier());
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
    try std.testing.expectEqual(census, try host.census());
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
    defer fixtures.release(host);
    const program = try fixtures.image(false);
    defer a.free(program);
    const prepared = try host.prepare(a, program, .core);
    const runtime = try host.retainRuntime(prepared);
    const resident = try host.start(prepared, a, &fixtures.argument);
    const yielded = try host.publish(resident, .{ .encoded = a }, .none, .{});
    defer fixtures.releasePublication(yielded);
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
    try std.testing.expectEqual(census, try host.census());
}

const Teardown = struct {
    child: std.mem.Allocator,
    host: ?*Host = null,
    other: Host.Resident = undefined,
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
            if (host.statistics(self.other)) |_| {
                self.admitted += 1;
            } else |err| switch (err) {
                error.Busy => self.refusals += 1,
                else => self.admitted += 1,
            }
            if (host.census()) |_| self.admitted += 1 else |_| self.refusals += 1;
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
    const decision = try host.realize(resident, binding, runtime, provenance, probe.owner());
    try std.testing.expectEqual(.rejected, decision);
    try std.testing.expectEqual(error.Busy, probe.observed.?);
    const census: Host.Census = .{ .prepared = 1, .resident = 1, .runtime = 1 };
    try std.testing.expectEqual(census, try host.census());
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
        const prepared: Host.Prepared = @fromBackingInt(bits);
        const resident: Host.Resident = @fromBackingInt(bits);
        try std.testing.expectError(error.InvalidHandle, host.start(prepared, a, &.{}));
        try std.testing.expectError(error.InvalidHandle, host.checkpoint(resident, a));
    }
    const census: Host.Census = .{ .prepared = 0, .resident = 0, .runtime = 0 };
    try std.testing.expectEqual(census, try host.census());
}

test "a host serves runtime, view, capsule and experiment values" {
    var fixture: Fixture = try .init(false, .core);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var yielded = try fixture.publish(resident, .none, null);
    defer yielded.deinit();
    const runtime = try host.retainRuntime(fixture.prepared);
    const copy = try host.copyRuntime(runtime);
    const identity = try host.artifactIdentity(runtime);
    try std.testing.expectEqual(identity, try host.approvedRootIdentity(copy));
    const encoded = try host.encodeRuntime(copy, a);
    defer a.free(encoded);
    try std.testing.expectEqual(identity, Capsule.reference(encoded).digest);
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
    const state = try host.checkpoint(resident, a);
    defer a.free(state);
    const scope: kosmos.Views.Scope = .{
        .checkpoint = Capsule.reference(state).digest,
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
    const experiment = try host.startExperiment(runtime, a, fixture.program, state);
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
    const bytes = try kosmos.Compiler.compile(a, null, .{ .horos_package = "host-test" });
    defer a.free(bytes);
    const digest = Capsule.reference(bytes).digest;
    const host = try Host.create(a, fixtures.capacities);
    defer fixtures.release(host);
    const runtime = try host.admitRuntime(a, bytes, digest);
    try host.validateRuntime(runtime, a);
    try host.validateRuntimeAgainst(runtime, runtime, a);
    try kosmos.Compiler.validate(a, bytes, digest);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const source = try kosmos.Compiler.exportSource(arena.allocator(), bytes, digest);
    try std.testing.expectEqual(digest, source.realization);
    try std.testing.expect(source.guest == null and source.lineage == null);
    try std.testing.expect(!std.mem.allEqual(u8, &source.emitter, 0));
    const module = source.generic.module;
    const references = try kosmos.Compiler.sourceReferences(arena.allocator(), module);
    try std.testing.expectEqual(source.generic.digest, references.source);
    const query = try kosmos.Views.retentionQuery(arena.allocator());
    try std.testing.expect(query.functions.len > 0);
    const example = try kosmos.Analysis.example(arena.allocator());
    try std.testing.expect(example.functions.len > 0);
    const consumer = try kosmos.Transformation.consumer(arena.allocator());
    try std.testing.expect(consumer.functions.len > 0);
    const schema = try kosmos.Views.schema(a);
    defer a.free(schema);
    try std.testing.expect(schema.len > 0);
}
