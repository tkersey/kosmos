// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("horos_data").invocation;
const registry = @import("registry.zig");
const session = @import("../semantic/session.zig");
const residents = @import("../interpreter_v2/resident.zig");
const trusted = @import("../semantic/trusted.zig");
const capsules = @import("../semantic/capsule.zig");
const functions = @import("functions.zig");
const views = @import("../semantic/views.zig");
const service = @import("../semantic/service.zig");
const instrumentation = @import("../semantic/instrumentation.zig");
const experiments = @import("../semantic/experiment.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const artifact = @import("../semantic/artifact.zig");
const errors = @import("errors.zig");
const boundary = @This();
const lineage_root = @import("../semantic/lineage_root.zig");
const code_types = @import("../compiled/code.zig");
const tier_identity = @import("../compiled/identity.zig");
const Fuel = lineage_root.Fuel;
const attempts = @import("../semantic/certification.zig");

pub const Realization = enum { core, direct };
pub const default_realization = @field(Realization, @tagName(runtime_types.default_realization));
pub const Control = protocol.Control;
pub const Publish = struct {
    quantum: ?u64 = null,
    checkpoint: @FieldType(residents.Publish, "checkpoint") = .none,
    trace_buffer: ?[]u8 = null,
    evidence: Custody = .handed,
};
pub const Custody = residents.Custody;
pub const ProducingRoot = lineage_root.Root;
pub const packaged_root = lineage_root.packaged();
pub const RootedCheckpoint = struct { state: []u8, producer: ProducingRoot };
pub fn authoredCallLimit(state_bytes: u64) u64 {
    errors.enter();
    defer errors.leave();
    return lineage_root.authoredCallLimit(state_bytes);
}

pub const CheckpointMode = @FieldType(Publish, "checkpoint");
pub const Ticket = residents.Ticket;
pub const Digest = trusted.Artifact.Digest;
pub const Cut = service.Cut;
pub const Status = @FieldType(Cut, "status");
pub const Reason = protocol.Reason;
pub const Observation = @import("../semantic/observe.zig").Observation;
pub const Requirements = artifact.Requirements;
pub const Prepared = registry.Handle(session.Prepared);
pub const Resident = registry.Handle(Running);
pub const RuntimeArtifact = registry.Handle(trusted.Artifact);
pub const Experiment = registry.Handle(Trial);
pub const Capacities = struct {
    prepared: u16,
    resident: u16,
    runtime: u16,
    experiment: u16 = 0,
};
const Hooks = instrumentation.Hooks;
const TraceOutput = instrumentation.Output;

pub const Destination = union(enum) { encoded: std.mem.Allocator, buffer: []u8 };
pub const Published = union(enum) { encoded: []u8, buffer: usize };
pub const Checkpoint = struct {
    state: []u8,
    producer: ProducingRoot,
    pending_digest: ?[32]u8,
    ticket: Ticket,
};
pub const CapsuleReceipt = struct { capsule: []u8, ticket: Ticket };
pub const Evidence = struct { key: residents.Key, record: []u8 };
pub const Publication = struct {
    producer: ProducingRoot,
    outcome: Published,
    checkpoint: ?Checkpoint,
    trace: ?TraceOutput,
    guest_work: u64,
    evidence: ?Evidence,
};
pub const RuntimeObservation = struct {
    observation: []u8,
    guest_work: u64,
    binding: Capsule.Binding,
};
pub const Pump = union(enum) { suspended, cut: Cut, observation, projection, closed };
pub const Manifest = struct {
    image: Digest,
    source: Digest,
    guest: ?Digest,
    specialization: ?Digest,
    hooks: Hooks,
    code_bytes: u64,
    evidence_bytes: u64,
    horos_package: []u8,
    zig: []u8,
    policy: []u8,
    requirements: Manifest.Requirements,
    lineage: ?Manifest.Lineage,
    text: []u8,

    pub const Requirements = struct { base: []u8, admission: []u8, bridge: []u8 };
    pub const Lineage = struct {
        root: Digest,
        parent: Digest,
        generic_source: Digest,
        selected_source: Digest,
        checker: []u8,
        input: @FieldType(artifact.Lineage, "input"),
    };
};

pub const Capsule = functions.Capsule;
pub const Views = functions.Views;

pub const ExperimentControl = experiments.Control;
pub const ExperimentSegment = struct {
    producer: ProducingRoot,
    checkpoint: []u8,
    observation: []u8,
    guest_work: u64,
    stage: ExperimentStatus.Stage,
};
pub const ExperimentPump = union(enum) { suspended, complete: ExperimentSegment };
pub const ExperimentStatus = struct {
    phase: Phase,
    stage: Stage,
    guest_work: u64,

    pub const Phase = experiments.Phase;
    pub const Stage = experiments.Stage;
};

pub const Running = struct {
    resident: residents.Resident,
    counters: runtime_types.Statistics,
    authored: bool,

    fn entered(resident: residents.Resident, fuel: *const Fuel) Running {
        return .{
            .resident = resident,
            .counters = charged(.{}, fuel),
            .authored = fuel.bounded(),
        };
    }
    fn start(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        arguments: []const u8,
        fuel: *Fuel,
    ) !Running {
        const resident = try residents.Resident.startWithFuel(allocator, prepared, arguments, fuel);
        return .entered(resident, fuel);
    }
    fn restore(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        state: []const u8,
        producer: ProducingRoot,
        revision_floor: u64,
        fuel: *Fuel,
    ) !Running {
        const r = try residents.Resident.restoreFlooredWithFuel(
            allocator,
            prepared,
            state,
            producer,
            revision_floor,
            fuel,
        );
        return .entered(r, fuel);
    }
    fn restoreCapsule(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        origin: *const trusted.Artifact,
        bytes: []const u8,
        verifier: Capsule.Verifier,
        fuel: *Fuel,
    ) !Running {
        const resident = try residents.Resident.restoreCapsuleSelectedWithFuel(
            allocator,
            prepared,
            origin,
            bytes,
            verifier,
            fuel,
        );
        return .entered(resident, fuel);
    }
    pub fn statistics(self: *const Running) runtime_types.Statistics {
        return self.counters;
    }
    fn callFuel(self: *Running) !Fuel {
        return if (self.authored) self.resident.callFuel() else .unbounded;
    }
    fn bounded(self: *Running, comptime call: anytype, arguments: anytype) !Payload(call) {
        var fuel = try self.callFuel();
        defer self.charge(&fuel);
        return @call(.auto, call, arguments ++ .{&fuel}) catch |err| {
            if (!fuel.lost()) return err;
            fuel = fuel.measured() catch return err;
            return @call(.auto, call, arguments ++ .{&fuel});
        };
    }
    fn charge(self: *Running, fuel: *const Fuel) void {
        self.counters = charged(self.counters, fuel);
    }
    pub fn discard(self: *Running) void {
        self.resident.discard();
    }
};

pub const Trial = struct {
    experiment: experiments.Experiment,

    fn start(
        allocator: std.mem.Allocator,
        image: []const u8,
        runtime: *const trusted.Artifact,
        checkpoint: []const u8,
        producer: ProducingRoot,
    ) !Trial {
        const exp = try experiments.Experiment.initFromRoot(
            allocator,
            image,
            runtime,
            checkpoint,
            producer,
        );
        return .{ .experiment = exp };
    }
    fn restore(
        allocator: std.mem.Allocator,
        image: []const u8,
        runtime: *const trusted.Artifact,
        capsule: []const u8,
    ) !Trial {
        return .{ .experiment = try .restore(allocator, image, runtime, capsule) };
    }
    fn status(self: *const Trial) ExperimentStatus {
        const value = &self.experiment;
        return .{ .phase = value.phase, .stage = value.stage, .guest_work = value.guest_work };
    }
    pub fn discard(self: *Trial) void {
        self.experiment.deinit();
    }
};

const Objects = registry.Registry(&.{
    session.Prepared,
    Running,
    trusted.Artifact,
    Trial,
    attempts.Job,
});

const fence_capacity = 64;

const CommittedFences = opaque {
    pub fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*CommittedFences {
        errors.enter();
        defer errors.leave();
        const log = allocator.create(FenceLog) catch |err| return errors.record(err);
        log.* = .{ .allocator = allocator };
        return @ptrCast(log);
    }

    pub fn release(self: *CommittedFences) void {
        errors.enter();
        defer errors.leave();
        FenceLog.of(self).release();
    }

    pub fn commit(self: *CommittedFences, pair: residents.Pair) void {
        errors.enter();
        defer errors.leave();
        FenceLog.of(self).commit(pair);
    }
};

const FenceLog = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    committed: std.atomic.Value(usize) = .init(0),
    // A compiled fence may arrive after the ahead fence it covers, so each listed fence takes at
    // most two entries; a follower lists and saturates by `State.fence`, as an importing host does.
    pairs: [2 * fence_capacity]residents.Pair = undefined,

    var unfollowed: FenceLog = .{ .allocator = undefined };

    fn of(fences: *CommittedFences) *FenceLog {
        return @ptrCast(@alignCast(fences));
    }

    fn retain(self: *FenceLog) void {
        const prior = self.references.fetchAdd(1, .monotonic);
        assert(prior != 0 and prior != std.math.maxInt(usize));
    }

    fn release(self: *FenceLog) void {
        assert(self != &unfollowed);
        const prior = self.references.fetchSub(1, .acq_rel);
        assert(prior != 0);
        if (prior == 1) self.allocator.destroy(self);
    }

    fn commit(self: *FenceLog, pair: residents.Pair) void {
        assert(self != &unfollowed);
        const count = self.committed.load(.monotonic);
        if (count > self.pairs.len) return;
        const listed: code_types.Permits = .{ .fences = self.pairs[0..count] };
        if (listed.fenced(pair.artifact, pair.compiler)) return;
        if (count < self.pairs.len) self.pairs[count] = pair;
        self.committed.store(count + 1, .release);
    }
};

const State = struct {
    registry_allocator: std.mem.Allocator,
    builtin_allocator: std.mem.Allocator,
    objects: Objects,
    builtin: ?trusted.Artifact = null,
    certifier: ?u64 = null,
    ledger: *functions.Ledger,
    fences: [fence_capacity]residents.Pair = undefined,
    fence_count: usize = 0,
    saturated: bool = false,
    followed: *FenceLog = &FenceLog.unfollowed,
    taken: usize = 0,

    fn permits(self: *State) code_types.Permits {
        const committed = self.followed.committed.load(.acquire);
        if (committed != self.taken) self.take(committed);
        return self.recorded();
    }

    fn recorded(self: *const State) code_types.Permits {
        return .{
            .certified = self.certifier != null,
            .fences = self.fences[0..self.fence_count],
            .saturated = self.saturated,
        };
    }

    fn take(self: *State, committed: usize) void {
        assert(committed > self.taken);
        const from = self.taken;
        self.taken = committed;
        const logged = &self.followed.pairs;
        for (logged[from..@min(committed, logged.len)]) |pair| self.fence(pair);
        if (committed > logged.len) self.saturated = true;
    }

    fn follow(self: *State, log: *FenceLog) void {
        log.retain();
        self.unfollow();
        self.followed = log;
    }

    fn unfollow(self: *State) void {
        if (self.followed != &FenceLog.unfollowed) self.followed.release();
        self.followed = &FenceLog.unfollowed;
        self.taken = 0;
    }

    fn fenced(self: *State, artifact_id: Digest, compiler_id: Digest) bool {
        return self.permits().fenced(artifact_id, compiler_id);
    }

    fn decide(self: *State, prepared: *const session.Prepared) code_types.Executor {
        if (prepared.realization != .core) return .direct;
        return code_types.decide(prepared.bound(), self.permits());
    }

    fn fence(self: *State, pair: residents.Pair) void {
        if (self.recorded().fenced(pair.artifact, pair.compiler)) return;
        const arriving: code_types.Permits = .{ .fences = (&pair)[0..1] };
        var kept: usize = 0;
        for (self.fences[0..self.fence_count]) |listed| {
            if (arriving.fenced(listed.artifact, listed.compiler)) continue;
            self.fences[kept] = listed;
            kept += 1;
        }
        assert(self.fence_count - kept <= 1);
        self.fence_count = kept;
        if (self.fence_count == fence_capacity) {
            self.saturated = true;
            return;
        }
        self.fences[self.fence_count] = pair;
        self.fence_count += 1;
    }

    fn admits(self: *State, prepared: *const session.Prepared) trusted.Error!bool {
        if (comptime !code_types.supported) return false;
        if (prepared.force_base or self.certifier == null) return false;
        return !self.fenced(try prepared.runtime.identity(), tier_identity.digest());
    }

    fn executable(
        self: *State,
        prepared: *const session.Prepared,
    ) session.Error!session.Prepared {
        const admitted = prepared.realization == .core and try self.admits(prepared);
        if (admitted) _ = try prepared.code();
        var selected = prepared.*;
        const decided = self.decide(prepared);
        selected.runner = decided.runner();
        if (decided == .base) {
            selected.force_base = true;
            selected.pending = admitted and prepared.selection() == .pending;
        }
        return selected;
    }

    fn select(self: *State, prepared: *session.Prepared) session.Error!void {
        if (prepared.realization != .core) return;
        if (try self.admits(prepared)) return prepared.selectCompiled(self.registry_allocator);
        if (self.ledger.plans.isolated and prepared.root != .authored) try prepared.construct();
        try prepared.prepareLiterals();
    }

    fn gate(self: *State, resident: *residents.Resident) !void {
        try resident.reselect(self.permits());
    }

    fn sharePlan(self: *State, prepared: *session.Prepared) !void {
        assert(self.objects.busy);
        const plan = try self.ledger.plans.adopt(try trusted.view(&prepared.runtime));
        prepared.plan.?.release();
        prepared.plan = plan;
    }

    fn prepare(
        self: *State,
        allocator: std.mem.Allocator,
        image: []const u8,
        selected: runtime_types.Realization,
        force_base: bool,
    ) (session.Error || @import("../direct/qualification.zig").Error)!session.Prepared {
        assert(self.objects.busy);
        var runtime = self.builtin orelse try session.builtin(self.builtin_allocator);
        errdefer if (self.builtin == null) runtime.deinit();
        const prepared = try prepareRuntime(self, allocator, image, &runtime, selected, force_base);
        self.builtin = runtime;
        return prepared;
    }
};

fn prepareRuntime(
    owner: *State,
    a: std.mem.Allocator,
    image: []const u8,
    runtime: *const trusted.Artifact,
    selected: runtime_types.Realization,
    force_base: bool,
) (session.Error || @import("../direct/qualification.zig").Error)!session.Prepared {
    if (selected != .core) try @import("../direct/qualification.zig").checkRuntime(runtime);
    var prepared = try session.Prepared.initWithRuntime(a, image, runtime);
    errdefer prepared.deinit();
    try owner.sharePlan(&prepared);
    prepared.realization = selected;
    prepared.force_base = force_base or prepared.root == .authored;
    try owner.select(&prepared);
    return prepared;
}

fn prepareAdmittedBytes(
    owner: *State,
    allocator: std.mem.Allocator,
    image: []const u8,
    bytes: []const u8,
    expected: Digest,
    approved: []align(1) const Digest,
) errors.Error!session.Prepared {
    var admitted = try errors.stable(trusted.Artifact.init(allocator, bytes, expected));
    defer admitted.deinit();
    const identity = try errors.stable(admitted.identity());
    const listed = for (approved) |digest| {
        if (std.mem.eql(u8, &digest, &identity)) break true;
    } else std.mem.eql(u8, &identity, &functions.pinned);
    if (!listed) return errors.checked(error.UnapprovedRoot);
    const unowned = owner.certifier == null;
    return errors.stable(prepareRuntime(owner, allocator, image, &admitted, .core, unowned));
}

pub fn createHost(
    comptime Host: type,
    registry_allocator: std.mem.Allocator,
    builtin_allocator: std.mem.Allocator,
    capacities: Capacities,
    replay_capacity: u16,
) std.mem.Allocator.Error!*Host {
    const ledger = try functions.Ledger.create(registry_allocator, capacities.prepared);
    errdefer ledger.release();
    return hostWith(
        Host,
        registry_allocator,
        builtin_allocator,
        capacities,
        replay_capacity,
        ledger,
    );
}

pub fn createSharing(
    comptime Host: type,
    allocator: std.mem.Allocator,
    capacities: Capacities,
    checks: *functions.Checks,
) error{ OutOfMemory, Capacity }!*Host {
    const ledger = @import("checks.zig").ledger(checks);
    try ledger.retain();
    errdefer ledger.release();
    return hostWith(Host, allocator, allocator, capacities, 0, ledger);
}

fn hostWith(
    comptime Host: type,
    registry_allocator: std.mem.Allocator,
    builtin_allocator: std.mem.Allocator,
    capacities: Capacities,
    replay_capacity: u16,
    ledger: *functions.Ledger,
) std.mem.Allocator.Error!*Host {
    const owner = try registry_allocator.create(State);
    errdefer registry_allocator.destroy(owner);
    owner.* = .{
        .registry_allocator = registry_allocator,
        .builtin_allocator = builtin_allocator,
        .ledger = ledger,
        .objects = try .init(registry_allocator, .{
            capacities.prepared,
            capacities.resident,
            capacities.runtime,
            capacities.experiment,
            replay_capacity,
        }),
    };
    return @ptrCast(owner);
}

pub fn HostOf(comptime compiler: type) type {
    return opaque {
        const Self = @This();

        pub const Capacities = boundary.Capacities;

        fn ownerState(self: *Self) *State {
            return @ptrCast(@alignCast(self));
        }

        fn objects(self: *Self) *Objects {
            return &self.ownerState().objects;
        }

        pub fn create(
            allocator: std.mem.Allocator,
            capacities: boundary.Capacities,
        ) std.mem.Allocator.Error!*Self {
            errors.enter();
            defer errors.leave();
            return createHost(Self, allocator, allocator, capacities, 0) catch |err|
                return errors.record(err);
        }
        pub fn createWithChecks(
            allocator: std.mem.Allocator,
            capacities: boundary.Capacities,
            checks: *functions.Checks,
        ) error{ OutOfMemory, Capacity }!*Self {
            errors.enter();
            defer errors.leave();
            return createSharing(Self, allocator, capacities, checks) catch |err|
                return errors.record(err);
        }
        pub fn destroy(self: *Self) error{Busy}!void {
            const owner = self.ownerState();
            const allocator = owner.registry_allocator;
            try owner.objects.deinit(allocator);
            if (owner.builtin) |*runtime| runtime.deinit();
            owner.unfollow();
            owner.ledger.release();
            allocator.destroy(owner);
        }
        pub fn admitRuntime(
            self: *Self,
            allocator: std.mem.Allocator,
            bytes: []const u8,
            expected: Digest,
        ) errors.Error!RuntimeArtifact {
            const table = self.objects();
            try table.enter();
            defer table.leave();
            const arguments = .{ allocator, bytes, expected };
            return table.create(trusted.Artifact, trusted.Artifact.init, arguments);
        }
        pub fn copyRuntime(self: *Self, runtime: RuntimeArtifact) errors.Error!RuntimeArtifact {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, runtime);
            defer held.leave();
            return held.create(trusted.Artifact, trusted.Artifact.clone, .{held.object});
        }
        pub fn releaseRuntime(self: *Self, runtime: RuntimeArtifact) errors.Handle!void {
            return self.objects().consume(trusted.Artifact, runtime, trusted.Artifact.discard, .{});
        }
        pub fn artifactIdentity(self: *Self, runtime: RuntimeArtifact) errors.Error!Digest {
            return self.objects().call(trusted.Artifact, runtime, trusted.Artifact.identity, .{});
        }
        pub fn approvedRootIdentity(self: *Self, runtime: RuntimeArtifact) errors.Error!Digest {
            const approved = trusted.Artifact.approvedRoot;
            return self.objects().call(trusted.Artifact, runtime, approved, .{});
        }
        pub fn encodeRuntime(
            self: *Self,
            runtime: RuntimeArtifact,
            output: std.mem.Allocator,
        ) errors.Error![]u8 {
            const encode = trusted.Artifact.encode;
            return self.objects().call(trusted.Artifact, runtime, encode, .{output});
        }
        pub fn runtimeManifest(
            self: *Self,
            runtime: RuntimeArtifact,
            output: std.mem.Allocator,
        ) errors.Error!Manifest {
            return self.objects().call(trusted.Artifact, runtime, readManifest, .{output});
        }
        pub fn runtimeImage(
            self: *Self,
            runtime: RuntimeArtifact,
            output: std.mem.Allocator,
        ) errors.Error![]u8 {
            return self.objects().call(trusted.Artifact, runtime, readImage, .{output});
        }
        pub fn validateRuntime(
            self: *Self,
            runtime: RuntimeArtifact,
            scratch: std.mem.Allocator,
            policy: functions.ValidationPolicy,
        ) errors.Error!void {
            const held = try self.objects().lease(trusted.Artifact, runtime);
            defer held.leave();
            const ledger = self.ownerState().ledger;
            return functions.check(compiler, scratch, held.object, policy, ledger);
        }
        pub fn validateRuntimeAgainst(
            self: *Self,
            candidate: RuntimeArtifact,
            ancestor: RuntimeArtifact,
            scratch: std.mem.Allocator,
            policy: functions.ValidationPolicy,
        ) errors.Error!void {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, candidate);
            defer held.leave();
            const parent = try table.resolve(trusted.Artifact, ancestor);
            const ledger = self.ownerState().ledger;
            return functions.checkAgainst(compiler, scratch, held.object, parent, policy, ledger);
        }
        pub fn deriveRecord(
            self: *Self,
            ancestor: RuntimeArtifact,
            output: std.mem.Allocator,
            guest: []const u8,
            proposal: functions.RecordProposal,
            policy: functions.ValidationPolicy,
        ) errors.Error![]u8 {
            const held = try self.objects().lease(trusted.Artifact, ancestor);
            defer held.leave();
            var program = try held.run(preparation.Prepared.init(output, guest));
            defer program.deinit();
            const admitted = try held.run(program.admitted());
            const selected: compiler.DeriveOptions = .{
                .horos_package = functions.Compiler(compiler).horos_package,
                .approved_roots = policy.approved_roots,
                .work = policy.work,
                .steps = policy.steps,
                .exports = self.ownerState().ledger.shared(),
                .lineages = self.ownerState().ledger.retained(),
            };
            const result = compiler.deriveRecord(output, held.object, admitted, proposal, selected);
            return held.run(result);
        }

        pub fn prepare(
            self: *Self,
            allocator: std.mem.Allocator,
            image: []const u8,
            realization: Realization,
        ) errors.Error!Prepared {
            return self.prepareSelected(allocator, image, selection(realization));
        }
        pub fn prepareWithRuntime(
            self: *Self,
            allocator: std.mem.Allocator,
            image: []const u8,
            runtime: RuntimeArtifact,
            policy: functions.ValidationPolicy,
        ) errors.Error!Prepared {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, runtime);
            defer held.leave();
            try self.authorize(allocator, held.object, policy);
            return held.create(
                session.Prepared,
                prepareRuntime,
                .{ self.ownerState(), allocator, image, held.object, .core, false },
            );
        }
        fn authorize(
            self: *Self,
            scratch: std.mem.Allocator,
            runtime: *const trusted.Artifact,
            policy: functions.ValidationPolicy,
        ) errors.Error!void {
            const owner = self.ownerState();
            assert(owner.objects.busy);
            return functions.authorize(compiler, scratch, runtime, policy, owner.ledger);
        }
        pub fn derive(
            self: *Self,
            prepared: Prepared,
            selected: Realization,
        ) errors.Error!Prepared {
            return self.deriveOuter(prepared, selection(selected), null);
        }
        pub fn releasePrepared(self: *Self, prepared: Prepared) errors.Handle!void {
            const discard = session.Prepared.discard;
            return self.objects().consume(session.Prepared, prepared, discard, .{});
        }
        pub fn hooksEnabled(self: *Self, prepared: Prepared) errors.Error!bool {
            return self.objects().call(session.Prepared, prepared, readHooks, .{});
        }
        pub fn retainRuntime(self: *Self, prepared: Prepared) errors.Error!RuntimeArtifact {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            return held.create(trusted.Artifact, trusted.Artifact.clone, .{&held.object.runtime});
        }
        pub fn inspect(
            self: *Self,
            prepared: Prepared,
            output: std.mem.Allocator,
            state: []const u8,
            scope: Views.Scope,
            nodes: ?[]const bool,
        ) errors.Error![]u8 {
            const held = try self.objects().lease(session.Prepared, prepared);
            defer held.leave();
            const guest = try held.run(held.object.guest.admitted());
            const binding = try held.run(viewBinding(held.object, guest, scope));
            var view = try held.run(views.capture(output, guest, state, binding, nodes));
            defer view.deinit();
            return held.run(views.encode(output, view.value));
        }
        pub fn inspectDetailed(
            self: *Self,
            prepared: Prepared,
            output: std.mem.Allocator,
            state: []const u8,
            scope: Views.Scope,
            disclosure: Views.Disclosure,
        ) errors.Error![]u8 {
            const held = try self.objects().lease(session.Prepared, prepared);
            defer held.leave();
            const guest = try held.run(held.object.guest.admitted());
            const binding = try held.run(viewBinding(held.object, guest, scope));
            const captured = views.captureDetailed(output, guest, state, binding, disclosure);
            var view = try held.run(captured);
            defer view.deinit();
            return held.run(views.encodeDetailed(output, view.value));
        }
        pub fn inspectOuter(
            self: *Self,
            prepared: Prepared,
            output: std.mem.Allocator,
            capsule: []const u8,
            disclosure: Views.Disclosure,
            disclosure_identity: Digest,
        ) errors.Error![]u8 {
            const held = try self.objects().lease(session.Prepared, prepared);
            defer held.leave();
            const guest = try held.run(held.object.guest.admitted());
            const runtime = &held.object.runtime;
            const identity = disclosure_identity;
            var view = try held.run(capsules.inspectOuter(
                output,
                guest,
                runtime,
                capsule,
                disclosure,
                identity,
            ));
            defer view.deinit();
            return held.run(capsules.encodeOuterView(output, view.value));
        }

        pub fn start(
            self: *Self,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            arguments: []const u8,
        ) errors.Error!Resident {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            const selected = try held.run(self.ownerState().executable(held.object));
            var fuel = Fuel.of(held.object.root, arguments.len);
            return held.create(
                Running,
                Running.start,
                .{ allocator, &selected, arguments, &fuel },
            );
        }
        pub fn restore(
            self: *Self,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            state: []const u8,
            producer: ProducingRoot,
        ) errors.Error!Resident {
            return self.restoreFloored(prepared, allocator, state, producer, 0);
        }
        pub fn restoreFloored(
            self: *Self,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            state: []const u8,
            producer: ProducingRoot,
            revision_floor: u64,
        ) errors.Error!Resident {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            const selected = try held.run(self.ownerState().executable(held.object));
            var fuel = Fuel.of(held.object.root, state.len);
            const args = .{ allocator, &selected, state, producer, revision_floor, &fuel };
            return held.create(Running, Running.restore, args);
        }
        pub fn restoreCapsule(
            self: *Self,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            bytes: []const u8,
            verifier: Capsule.Verifier,
            origin: ?RuntimeArtifact,
            policy: functions.ValidationPolicy,
        ) errors.Error!Resident {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            const source = if (origin) |id|
                try table.resolve(trusted.Artifact, id)
            else
                &held.object.runtime;
            const prepared_root = held.object.root;
            if (prepared_root == .authored and !@import("../semantic/authored_root.zig").approved(
                policy.approved_roots,
                prepared_root.authored.identity,
            )) return errors.checked(error.UnapprovedRoot);
            if (origin != null) try self.authorize(allocator, source, policy);
            const selected = try held.run(self.ownerState().executable(held.object));
            var fuel = Fuel.of(prepared_root, bytes.len);
            const arguments = .{ allocator, &selected, source, bytes, verifier, &fuel };
            return held.create(Running, Running.restoreCapsule, arguments);
        }

        pub fn publish(
            self: *Self,
            resident: Resident,
            destination: Destination,
            control: Control,
            options: Publish,
        ) errors.Error!Publication {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(self.ownerState().gate(&held.object.resident));
            const selected: residents.Destination = switch (destination) {
                .encoded => |allocator| .{ .encoded = allocator },
                .buffer => |buffer| .{ .buffer = buffer },
            };
            const resident_held = &held.object.resident;
            const physical: residents.Publish = .{
                .quantum = options.quantum,
                .checkpoint = options.checkpoint,
                .trace_buffer = options.trace_buffer,
                .evidence = options.evidence,
            };
            const published = try held.run(held.object.bounded(
                residents.Resident.publishWithFuel,
                .{ resident_held, selected, control, physical },
            ));
            return .{
                .producer = published.producer,
                .outcome = switch (published.outcome) {
                    .encoded => |bytes| .{ .encoded = bytes },
                    .buffer => |bytes| .{ .buffer = bytes.len },
                    .record => unreachable,
                },
                .checkpoint = if (published.checkpoint) |receipt| checkpointOf(receipt) else null,
                .trace = published.trace,
                .guest_work = published.guest_work,
                .evidence = if (published.evidence) |sealed|
                    .{ .key = sealed.key, .record = sealed.record }
                else
                    null,
            };
        }
        pub fn beginAdvance(
            self: *Self,
            resident: Resident,
            control: Control,
            guest_quantum: u64,
        ) errors.Error!void {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(self.ownerState().gate(&held.object.resident));
            return held.run(held.object.bounded(
                residents.Resident.beginAdvanceWithFuel,
                .{ &held.object.resident, control, guest_quantum },
            ));
        }
        pub fn pump(self: *Self, resident: Resident, slice: u64) errors.Error!Pump {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(self.ownerState().gate(&held.object.resident));
            var fuel = Fuel.init(slice);
            defer held.object.charge(&fuel);
            var progress = try held.run(held.object.resident.pumpWithFuel(&fuel));
            defer progress.deinit();
            return switch (progress) {
                .suspended => .suspended,
                .closed => .closed,
                .event => |event| switch (event.value) {
                    .cut => |cut| .{ .cut = cut },
                    .observation => .observation,
                    .projection => .projection,
                },
            };
        }
        pub fn checkpoint(
            self: *Self,
            resident: Resident,
            output: std.mem.Allocator,
        ) errors.Error!RootedCheckpoint {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const resident_held = &held.object.resident;
            const producer = try held.run(resident_held.producingRoot());
            const read = residents.Resident.checkpointWithFuel;
            const state = try held.run(held.object.bounded(read, .{ resident_held, output }));
            return .{ .state = state, .producer = producer };
        }
        pub fn residentRealization(self: *Self, resident: Resident) errors.Error!Realization {
            return switch (try self.readRealization(resident)) {
                .core => .core,
                .direct, .lockstep => .direct,
            };
        }
        pub fn residentRevision(self: *Self, resident: Resident) errors.Error!u64 {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            return held.run(held.object.resident.revision());
        }
        pub fn residentRuntime(
            self: *Self,
            resident: Resident,
        ) errors.Error!RuntimeArtifact {
            const table = self.objects();
            const held = try table.lease(Running, resident);
            defer held.leave();
            const retain = residents.Resident.retainRuntime;
            return held.create(trusted.Artifact, retain, .{&held.object.resident});
        }
        pub fn runtimeBinding(self: *Self, resident: Resident) errors.Error!Capsule.Binding {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const bound = residents.Resident.runtimeBindingWithFuel;
            return held.run(held.object.bounded(bound, .{&held.object.resident}));
        }
        pub fn runtimeObservation(
            self: *Self,
            resident: Resident,
            output: std.mem.Allocator,
        ) errors.Error!RuntimeObservation {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const observed = try held.run(held.object.bounded(
                residents.Resident.runtimeObservationWithFuel,
                .{ &held.object.resident, output },
            ));
            return .{
                .observation = observed.observation,
                .guest_work = observed.guest_work,
                .binding = observed.binding,
            };
        }
        pub fn publishCapsule(
            self: *Self,
            resident: Resident,
            output: std.mem.Allocator,
            kind: Capsule.Kind,
            provenance: Capsule.Provenance,
        ) errors.Error!CapsuleReceipt {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const receipt = try held.run(held.object.bounded(
                residents.Resident.publishCapsuleWithFuel,
                .{ &held.object.resident, output, kind, provenance },
            ));
            return .{ .capsule = receipt.capsule, .ticket = receipt.ticket };
        }
        pub fn realize(
            self: *Self,
            resident: Resident,
            expected: Capsule.Binding,
            target: RuntimeArtifact,
            provenance: Capsule.Provenance,
            publisher: Capsule.SwitchOwner,
            policy: functions.ValidationPolicy,
        ) errors.Error!Capsule.SwitchDecision {
            const table = self.objects();
            const held = try table.lease(Running, resident);
            defer held.leave();
            const selected = try table.resolve(trusted.Artifact, target);
            const resident_held = &held.object.resident;
            try self.authorize(self.ownerState().registry_allocator, selected, policy);
            const owner = self.ownerState();
            return held.run(held.object.bounded(residents.Resident.realizeWithFuel, .{
                resident_held,
                expected,
                selected,
                provenance,
                publisher,
                owner.permits(),
                &owner.ledger.plans,
            }));
        }
        pub fn resolveRealization(
            self: *Self,
            resident: Resident,
            publisher: Capsule.SwitchOwner,
        ) errors.Error!Capsule.SwitchDecision {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            return held.run(held.object.resident.resolveRealization(publisher));
        }
        pub fn takeCheckpoint(
            self: *Self,
            resident: Resident,
            output: std.mem.Allocator,
        ) errors.Error!RootedCheckpoint {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const resident_held = &held.object.resident;
            const producer = try held.run(resident_held.producingRoot());
            const taken = residents.Resident.takeCheckpointWithFuel;
            const state = try held.run(held.object.bounded(taken, .{ resident_held, output }));
            held.retire();
            return .{ .state = state, .producer = producer };
        }
        pub fn transferCheckpoint(
            self: *Self,
            resident: Resident,
            receipt: Checkpoint,
        ) errors.Error!void {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(held.object.resident.transferRooted(receipt.ticket, receipt.producer));
            held.retire();
        }
        pub fn transferCapsule(
            self: *Self,
            resident: Resident,
            receipt: CapsuleReceipt,
            kind: Capsule.Kind,
        ) errors.Error!void {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(held.object.resident.transfer(receipt.ticket, kind));
            held.retire();
        }
        pub fn close(self: *Self, resident: Resident) errors.Error!void {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(held.object.resident.close());
            held.retire();
        }
        pub fn releaseResident(self: *Self, resident: Resident) errors.Error!void {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(held.object.resident.release());
            held.retire();
        }
        pub fn discardResident(self: *Self, resident: Resident) error{ Busy, InvalidHandle }!void {
            return self.objects().consume(Running, resident, Running.discard, .{});
        }
        pub fn startExperiment(
            self: *Self,
            runtime: RuntimeArtifact,
            allocator: std.mem.Allocator,
            image: []const u8,
            checkpoint_bytes: []const u8,
            producer: ProducingRoot,
        ) errors.Error!Experiment {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, runtime);
            defer held.leave();
            const arguments = .{ allocator, image, held.object, checkpoint_bytes, producer };
            return held.create(Trial, Trial.start, arguments);
        }
        pub fn restoreExperiment(
            self: *Self,
            runtime: RuntimeArtifact,
            allocator: std.mem.Allocator,
            image: []const u8,
            capsule: []const u8,
        ) errors.Error!Experiment {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, runtime);
            defer held.leave();
            return held.create(Trial, Trial.restore, .{ allocator, image, held.object, capsule });
        }
        pub fn beginExperiment(
            self: *Self,
            experiment: Experiment,
            control: ExperimentControl,
            guest_quantum: u64,
        ) errors.Error!void {
            const held = try self.objects().lease(Trial, experiment);
            defer held.leave();
            const trial = &held.object.experiment;
            var fuel = try held.run(trial.execution.callFuel());
            return held.run(trial.beginWithFuel(control, guest_quantum, &fuel));
        }
        pub fn pumpExperiment(
            self: *Self,
            experiment: Experiment,
            slice: u64,
        ) errors.Error!ExperimentPump {
            const held = try self.objects().lease(Trial, experiment);
            defer held.leave();
            var fuel = Fuel.init(slice);
            return switch (try held.run(held.object.experiment.pumpWithFuel(&fuel))) {
                .suspended => .suspended,
                .complete => |segment| .{ .complete = segmentOf(segment) },
            };
        }
        pub fn experimentSegment(
            self: *Self,
            experiment: Experiment,
            output: std.mem.Allocator,
        ) errors.Error!ExperimentSegment {
            const held = try self.objects().lease(Trial, experiment);
            defer held.leave();
            return segmentOf(try held.run(held.object.experiment.completedSegment(output)));
        }
        pub fn checkpointExperiment(
            self: *Self,
            experiment: Experiment,
            output: std.mem.Allocator,
        ) errors.Error![]u8 {
            const held = try self.objects().lease(Trial, experiment);
            defer held.leave();
            return held.run(held.object.experiment.checkpointOuter(output));
        }
        pub fn experimentStatus(
            self: *Self,
            experiment: Experiment,
        ) errors.Handle!ExperimentStatus {
            return self.objects().call(Trial, experiment, Trial.status, .{});
        }
        pub fn releaseExperiment(self: *Self, experiment: Experiment) errors.Handle!void {
            return self.objects().consume(Trial, experiment, Trial.discard, .{});
        }

        fn prepareSelected(
            self: *Self,
            allocator: std.mem.Allocator,
            image: []const u8,
            selected: runtime_types.Realization,
        ) !Prepared {
            return self.prepareBuiltin(allocator, image, selected, false);
        }
        fn prepareBuiltin(
            self: *Self,
            allocator: std.mem.Allocator,
            image: []const u8,
            selected: runtime_types.Realization,
            force_base: bool,
        ) !Prepared {
            const table = self.objects();
            try table.enter();
            defer table.leave();
            const arguments = .{ self.ownerState(), allocator, image, selected, force_base };
            return table.create(session.Prepared, State.prepare, arguments);
        }
        fn admitAndPrepare(
            self: *Self,
            allocator: std.mem.Allocator,
            image: []const u8,
            bytes: []const u8,
            expected: Digest,
            approved: []align(1) const Digest,
        ) errors.Error!Prepared {
            const table = self.objects();
            try table.enter();
            defer table.leave();
            return table.create(session.Prepared, prepareAdmittedBytes, .{
                self.ownerState(), allocator, image, bytes, expected, approved,
            });
        }
        fn deriveSelected(
            self: *Self,
            prepared: Prepared,
            selected: runtime_types.Realization,
        ) !Prepared {
            return self.deriveOuter(prepared, selected, false);
        }
        fn deriveOuter(
            self: *Self,
            prepared: Prepared,
            selected: runtime_types.Realization,
            force_base: ?bool,
        ) !Prepared {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            const arguments = .{ self.ownerState(), held.object, selected, force_base };
            return held.create(session.Prepared, deriveFrom, arguments);
        }
        fn readRealization(self: *Self, resident: Resident) !runtime_types.Realization {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            return held.run(held.object.resident.realization());
        }
    };
}

pub fn Certification(comptime Host: type) type {
    return struct {
        pub const Key = residents.Key;
        pub const Pair = residents.Pair;
        pub const Verdict = attempts.Verdict;
        pub const Replayed = attempts.Replayed;
        pub const Advanced = attempts.Advanced;
        pub const Measured = attempts.Measured;
        pub const Measurement = attempts.Measurement;
        pub const Dropped = attempts.Dropped;
        pub const Binding = attempts.Binding;
        pub const Position = attempts.Position;
        pub const Kind = attempts.Kind;
        pub const Result = attempts.Result;
        pub const Published = attempts.Published;
        pub const Pumped = attempts.Pumped;
        pub const End = attempts.End;
        pub fn outcomeKind(encoded: []const u8) error{InvalidState}!Kind {
            errors.enter();
            defer errors.leave();
            return attempts.outcomeKind(encoded) catch |err| return errors.record(err);
        }
        pub const Replay = registry.Handle(attempts.Job);
        pub const ReplayAuthority = attempts.ReplayAuthority;
        pub const Fences = CommittedFences;
        pub const Executor = enum(u8) { base, compiled, direct, pending, ahead, generated };
        pub const Description = struct {
            executor: Executor,
            artifact: Digest,
            pair: ?Pair,
            fenced: bool,
            owner: bool,
        };

        fn state(host: *Host) *State {
            return Access(Host).state(host);
        }

        fn result(value: anytype) errors.Error!@typeInfo(@TypeOf(value)).error_union.payload {
            return value catch |err| errors.checked(err);
        }

        pub fn attach(host: *Host, issuer: u64) errors.Error!void {
            const table = Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            if (issuer == 0) return errors.checked(error.InvalidCapsule);
            const owner = state(host);
            if (owner.certifier) |current| if (current != issuer)
                return errors.checked(error.InvalidState);
            owner.certifier = issuer;
        }

        pub fn detach(host: *Host) errors.Error!void {
            const table = Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            state(host).certifier = null;
            state(host).unfollow();
        }

        pub fn follow(host: *Host, fences: *Fences) errors.Error!void {
            const table = Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            const owner = state(host);
            if (owner.certifier == null) return errors.checked(error.InvalidState);
            owner.follow(FenceLog.of(fences));
        }

        pub fn arm(host: *Host, resident: Resident, key: Key) errors.Error!void {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            if (state(host).certifier != key.issuer) return errors.checked(error.InvalidState);
            return result(held.object.resident.arm(key));
        }

        pub fn takeRecord(
            host: *Host,
            resident: Resident,
            output: std.mem.Allocator,
            key: Key,
        ) errors.Error!?[]u8 {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            return result(held.object.resident.takeRecord(output, key));
        }

        pub fn copyRecord(
            host: *Host,
            resident: Resident,
            output: std.mem.Allocator,
            key: Key,
        ) errors.Error!?[]u8 {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            return result(held.object.resident.copyRecord(output, key));
        }

        pub fn drop(host: *Host, resident: Resident, key: Key) errors.Error!Dropped {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            return result(held.object.resident.dropRecord(key));
        }

        pub fn adopt(host: *Host, resident: Resident, record: []const u8) errors.Error!void {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            return result(held.object.resident.adoptAttempt(record));
        }

        pub fn executing(host: *Host, resident: Resident) errors.Error!?Pair {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            return result(held.object.resident.executingPair());
        }

        pub fn planned(host: *Host, prepared: Prepared) errors.Error!?Pair {
            const held = try Access(Host).objects(host).lease(session.Prepared, prepared);
            defer held.leave();
            return state(host).decide(held.object).pair();
        }

        pub fn createHost(
            allocator: std.mem.Allocator,
            capacities: Host.Capacities,
            replay_capacity: u16,
        ) std.mem.Allocator.Error!*Host {
            errors.enter();
            defer errors.leave();
            return boundary.createHost(
                Host,
                allocator,
                allocator,
                capacities,
                replay_capacity,
            ) catch |err| return errors.record(err);
        }

        pub fn openReplay(
            host: *Host,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            record: []const u8,
        ) errors.Error!Replay {
            const held = try Access(Host).objects(host).lease(session.Prepared, prepared);
            defer held.leave();
            return held.create(attempts.Job, open, .{ allocator, held.object, record });
        }

        fn open(
            allocator: std.mem.Allocator,
            prepared: *const session.Prepared,
            bytes: []const u8,
        ) errors.Error!attempts.Job {
            return result(attempts.Job.init(allocator, prepared, bytes));
        }

        pub fn nextReplayWork(host: *Host, replay_job: Replay) errors.Error!u64 {
            const held = try Access(Host).objects(host).lease(attempts.Job, replay_job);
            defer held.leave();
            return result(held.object.nextWork());
        }

        pub fn replayPosition(host: *Host, replay_job: Replay) errors.Error!Position {
            const held = try Access(Host).objects(host).lease(attempts.Job, replay_job);
            defer held.leave();
            return result(held.object.position());
        }

        pub fn advanceReplay(
            host: *Host,
            replay_job: Replay,
            budget: u64,
            measured: ?[]Measured,
        ) errors.Error!Advanced {
            const held = try Access(Host).objects(host).lease(attempts.Job, replay_job);
            defer held.leave();
            return result(held.object.advance(budget, measured));
        }

        pub fn saveReplay(
            host: *Host,
            replay_job: Replay,
            output: std.mem.Allocator,
        ) errors.Error![]u8 {
            const held = try Access(Host).objects(host).lease(attempts.Job, replay_job);
            defer held.leave();
            return result(held.object.save(output));
        }

        pub fn restoreReplay(
            host: *Host,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            record: []const u8,
            cursor: []const u8,
            authority: ReplayAuthority,
        ) errors.Error!Replay {
            const held = try Access(Host).objects(host).lease(session.Prepared, prepared);
            defer held.leave();
            const args = .{ allocator, held.object, record, cursor, authority };
            return held.create(attempts.Job, restore, args);
        }

        fn restore(
            a: std.mem.Allocator,
            prepared: *const session.Prepared,
            record: []const u8,
            cursor: []const u8,
            authority: ReplayAuthority,
        ) errors.Error!attempts.Job {
            return result(attempts.Job.restore(a, prepared, record, cursor, authority));
        }

        pub fn abandonReplay(host: *Host, replay_job: Replay) errors.Handle!void {
            const table = Access(Host).objects(host);
            return table.consume(attempts.Job, replay_job, attempts.Job.discard, .{});
        }

        pub fn replay(
            host: *Host,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            record: []const u8,
            budget: u64,
            measure: ?std.mem.Allocator,
        ) errors.Error!Replayed {
            const held = try Access(Host).objects(host).lease(session.Prepared, prepared);
            defer held.leave();
            return result(attempts.Job.once(allocator, held.object, record, budget, measure));
        }

        pub fn attached(host: *Host) bool {
            errors.enter();
            defer errors.leave();
            return state(host).certifier != null;
        }

        pub fn describePrepared(host: *Host, prepared: Prepared) errors.Error!Description {
            const held = try Access(Host).objects(host).lease(session.Prepared, prepared);
            defer held.leave();
            const object = held.object;
            const owner = state(host);
            const decided = owner.decide(object);
            const pending = object.selection() == .pending;
            const executor: Executor = switch (decided) {
                .direct => .direct,
                .base => if (pending and try result(owner.admits(object))) .pending else .base,
                .ahead, .generated, .compiled => if (pending) .pending else kind(decided),
            };
            const artifact_id = try result(object.runtime.identity());
            const bound = if (object.bound()) |code| code.executor(.compiled).pair() else null;
            const held_back = if (decided == .base) bound else null;
            return describe(host, executor, artifact_id, decided.pair() orelse held_back);
        }

        fn kind(executor: code_types.Executor) Executor {
            return switch (executor) {
                .direct => .direct,
                .ahead => .ahead,
                .generated => .generated,
                .compiled => .compiled,
                .base => .base,
            };
        }

        pub fn describeResident(host: *Host, resident: Resident) errors.Error!Description {
            const held = try Access(Host).objects(host).lease(Running, resident);
            defer held.leave();
            const live = &held.object.resident;
            const selected = try result(live.executing());
            const artifact_id = try result(live.artifactIdentity());
            return describe(host, kind(selected), artifact_id, selected.pair());
        }

        fn describe(host: *Host, executor: Executor, artifact_id: Digest, pair: ?Pair) Description {
            const owner = state(host);
            return .{
                .executor = executor,
                .artifact = artifact_id,
                .pair = pair,
                .fenced = if (pair) |known|
                    owner.fenced(known.artifact, known.compiler)
                else
                    false,
                .owner = owner.certifier != null,
            };
        }

        pub fn fence(host: *Host, verdict: Verdict) errors.Error!void {
            const table = Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            const mismatch = switch (verdict) {
                .mismatch => |value| value,
                .agreement, .incomplete => return errors.checked(error.InvalidState),
            };
            const owner = state(host);
            if (owner.certifier != mismatch.key.issuer) return errors.checked(error.InvalidState);
            const pair = mismatch.pair orelse return errors.checked(error.InvalidState);
            owner.fence(pair);
        }

        pub fn importFence(host: *Host, pair: Pair) errors.Error!void {
            const table = Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            const owner = state(host);
            if (owner.certifier == null) return errors.checked(error.InvalidState);
            owner.fence(pair);
        }

        pub fn fenced(host: *Host, pair: Pair) errors.Error!bool {
            const table = Access(Host).objects(host);
            try table.enter();
            defer table.leave();
            return state(host).fenced(pair.artifact, pair.compiler);
        }
    };
}

pub fn Access(comptime Host: type) type {
    return struct {
        pub const objects = Host.objects;
        pub const state = Host.ownerState;
        pub const prepare = Host.prepareSelected;
        pub const prepareBuiltin = Host.prepareBuiltin;
        pub const admitAndPrepare = Host.admitAndPrepare;
        pub const derive = Host.deriveSelected;
        pub const deriveOuter = Host.deriveOuter;
        pub const realization = Host.readRealization;
    };
}

fn selection(selected: Realization) runtime_types.Realization {
    return switch (selected) {
        inline else => |tag| @field(runtime_types.Realization, @tagName(tag)),
    };
}

fn Payload(comptime call: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(call)).@"fn".return_type.?).error_union.payload;
}

fn charged(counters: runtime_types.Statistics, fuel: *const Fuel) runtime_types.Statistics {
    var result = counters;
    result.call_transitions +|= fuel.work;
    result.peak_call_transitions = @max(result.peak_call_transitions, fuel.work);
    return result;
}

fn checkpointOf(receipt: residents.Checkpoint) Checkpoint {
    return .{
        .state = receipt.state,
        .producer = receipt.producer,
        .pending_digest = receipt.pending_digest,
        .ticket = receipt.ticket,
    };
}
fn segmentOf(segment: experiments.Segment) ExperimentSegment {
    return .{
        .producer = segment.producer,
        .checkpoint = segment.checkpoint,
        .observation = segment.observation,
        .guest_work = segment.guest_work,
        .stage = segment.stage,
    };
}
fn viewBinding(
    prepared: *const session.Prepared,
    guest: *const @import("horos_data").program_image.Admitted,
    scope: Views.Scope,
) trusted.Error!views.Binding {
    return .{
        .guest = guest.identity(),
        .core = (try prepared.runtime.bundle()).manifest.source,
        .realization = try prepared.runtime.identity(),
        .checkpoint = scope.checkpoint,
        .execution = scope.execution,
        .guest_revision = scope.guest_revision,
        .realization_revision = scope.realization_revision,
        .disclosure = scope.disclosure,
    };
}
fn deriveFrom(
    owner: *State,
    source: *const session.Prepared,
    selected: runtime_types.Realization,
    force_base: ?bool,
) (session.Error || @import("../direct/qualification.zig").Error)!session.Prepared {
    if (selected != .core) try @import("../direct/qualification.zig").check(source);
    var copy = try source.clone();
    errdefer copy.deinit();
    copy.force_base = force_base orelse (source.root == .authored);
    copy.realization = selected;
    try owner.select(&copy);
    return copy;
}
fn readHooks(prepared: *const session.Prepared) trusted.Error!bool {
    return (try prepared.runtime.bundle()).hooks.enabled();
}
fn readImage(
    runtime: *const trusted.Artifact,
    output: std.mem.Allocator,
) (trusted.Error || std.mem.Allocator.Error)![]u8 {
    return output.dupe(u8, (try runtime.bundle()).image);
}
fn readManifest(
    runtime: *const trusted.Artifact,
    output: std.mem.Allocator,
) (trusted.Error || std.mem.Allocator.Error)!Manifest {
    const bundle = try runtime.bundle();
    const declared = bundle.manifest;
    const parts = [_][]const u8{
        declared.compiler.horos_package,
        declared.compiler.zig,
        declared.compiler.policy,
        declared.requirements.base,
        declared.requirements.admission,
        declared.requirements.bridge,
        if (bundle.lineage) |lineage| lineage.checker else "",
    };
    var length: usize = 0;
    for (parts) |part| length += part.len;
    const text = try output.alloc(u8, length);
    var copied: [parts.len][]u8 = undefined;
    var at: usize = 0;
    for (parts, &copied) |part, *slot| {
        slot.* = text[at..][0..part.len];
        @memcpy(slot.*, part);
        at += part.len;
    }
    assert(at == text.len);
    return .{
        .image = declared.image,
        .source = declared.source,
        .guest = bundle.guest,
        .specialization = bundle.specialization,
        .hooks = bundle.hooks,
        .code_bytes = bundle.image.len,
        .evidence_bytes = bundle.evidence.len,
        .horos_package = copied[0],
        .zig = copied[1],
        .policy = copied[2],
        .requirements = .{ .base = copied[3], .admission = copied[4], .bridge = copied[5] },
        .lineage = if (bundle.lineage) |lineage| .{
            .root = lineage.root,
            .parent = lineage.parent,
            .generic_source = lineage.generic_source,
            .selected_source = lineage.selected_source,
            .checker = copied[6],
            .input = lineage.input,
        } else null,
        .text = text,
    };
}
