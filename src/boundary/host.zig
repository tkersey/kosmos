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

pub const Realization = enum { core, direct };
pub const default_realization = @field(Realization, @tagName(runtime_types.default_realization));
pub const Control = protocol.Control;
pub const Publish = residents.Publish;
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
const Census = struct {
    prepared: usize,
    resident: usize,
    runtime: usize,
    experiment: usize = 0,
};
const Hooks = instrumentation.Hooks;
const TraceOutput = instrumentation.Output;

pub const Destination = union(enum) { encoded: std.mem.Allocator, buffer: []u8 };
pub const Published = union(enum) { encoded: []u8, buffer: usize };
pub const Checkpoint = struct { state: []u8, pending_digest: ?[32]u8, ticket: Ticket };
pub const CapsuleReceipt = struct { capsule: []u8, ticket: Ticket };
pub const Publication = struct {
    outcome: Published,
    checkpoint: ?Checkpoint,
    trace: ?TraceOutput,
    guest_work: u64,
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

const Running = struct {
    resident: residents.Resident,
    counters: runtime_types.Statistics,

    fn start(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        arguments: []const u8,
    ) !Running {
        return .{ .resident = try .start(allocator, prepared, arguments), .counters = .{} };
    }
    fn restore(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        state: []const u8,
    ) !Running {
        return .{ .resident = try .restore(allocator, prepared, state), .counters = .{} };
    }
    fn restoreCapsule(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        bytes: []const u8,
        verifier: Capsule.Verifier,
    ) !Running {
        const resident: residents.Resident = try .restoreCapsule(
            allocator,
            prepared,
            bytes,
            verifier,
        );
        return .{ .resident = resident, .counters = .{} };
    }
    fn statistics(self: *const Running) runtime_types.Statistics {
        return self.counters;
    }
    pub fn discard(self: *Running) void {
        self.resident.discard();
    }
};

const Trial = struct {
    experiment: experiments.Experiment,

    fn start(
        allocator: std.mem.Allocator,
        image: []const u8,
        runtime: *const trusted.Artifact,
        checkpoint: []const u8,
    ) !Trial {
        return .{ .experiment = try .init(allocator, image, runtime, checkpoint) };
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

const Objects = registry.Registry(&.{ session.Prepared, Running, trusted.Artifact, Trial });

const State = struct {
    registry_allocator: std.mem.Allocator,
    builtin_allocator: std.mem.Allocator,
    objects: Objects,
    builtin: ?trusted.Artifact = null,

    fn prepare(
        self: *State,
        allocator: std.mem.Allocator,
        image: []const u8,
        selected: runtime_types.Realization,
    ) session.Error!session.Prepared {
        assert(self.objects.busy);
        var runtime = self.builtin orelse try session.builtin(self.builtin_allocator);
        errdefer if (self.builtin == null) runtime.deinit();
        var prepared = try session.Prepared.initWithRuntime(allocator, image, &runtime);
        prepared.realization = selected;
        self.builtin = runtime;
        return prepared;
    }
};

pub fn createHost(
    comptime Host: type,
    registry_allocator: std.mem.Allocator,
    builtin_allocator: std.mem.Allocator,
    capacities: Capacities,
) std.mem.Allocator.Error!*Host {
    const owner = try registry_allocator.create(State);
    errdefer registry_allocator.destroy(owner);
    owner.* = .{
        .registry_allocator = registry_allocator,
        .builtin_allocator = builtin_allocator,
        .objects = try .init(registry_allocator, .{
            capacities.prepared,
            capacities.resident,
            capacities.runtime,
            capacities.experiment,
        }),
    };
    return @ptrCast(owner);
}

pub fn Surface(comptime compiler: type) type {
    return struct {
        pub const Host = HostOf(compiler);
        pub const Compiler = functions.Compiler(compiler);
        pub const Diagnostics = DiagnosticsOf(Host);
    };
}

fn HostOf(comptime compiler: type) type {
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
            return createHost(Self, allocator, allocator, capacities) catch |err|
                return errors.record(err);
        }
        pub fn destroy(self: *Self) error{Busy}!void {
            const owner = self.ownerState();
            const allocator = owner.registry_allocator;
            try owner.objects.deinit(allocator);
            if (owner.builtin) |*runtime| runtime.deinit();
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
        ) errors.Error!void {
            const held = try self.objects().lease(trusted.Artifact, runtime);
            defer held.leave();
            return functions.compilerCall(compiler, "validate", .{ scratch, held.object });
        }
        pub fn validateRuntimeAgainst(
            self: *Self,
            candidate: RuntimeArtifact,
            ancestor: RuntimeArtifact,
            scratch: std.mem.Allocator,
        ) errors.Error!void {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, candidate);
            defer held.leave();
            const parent = try table.resolve(trusted.Artifact, ancestor);
            const args = .{ scratch, held.object, parent };
            return functions.compilerCall(compiler, "validateAgainst", args);
        }
        pub fn deriveRecord(
            self: *Self,
            ancestor: RuntimeArtifact,
            output: std.mem.Allocator,
            guest: []const u8,
            proposal: functions.RecordProposal,
        ) errors.Error![]u8 {
            const held = try self.objects().lease(trusted.Artifact, ancestor);
            defer held.leave();
            var program = try held.run(preparation.Prepared.init(output, guest));
            defer program.deinit();
            const admitted = try held.run(program.admitted());
            const selected: compiler.DeriveOptions = .{
                .horos_package = functions.Compiler(compiler).horos_package,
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
        ) errors.Error!Prepared {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, runtime);
            defer held.leave();
            return held.create(
                session.Prepared,
                session.Prepared.initWithRuntime,
                .{ allocator, image, held.object },
            );
        }
        pub fn derive(
            self: *Self,
            prepared: Prepared,
            selected: Realization,
        ) errors.Error!Prepared {
            return self.deriveSelected(prepared, selection(selected));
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
            return held.create(Running, Running.start, .{ allocator, held.object, arguments });
        }
        pub fn restore(
            self: *Self,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            state: []const u8,
        ) errors.Error!Resident {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            return held.create(Running, Running.restore, .{ allocator, held.object, state });
        }
        pub fn restoreCapsule(
            self: *Self,
            prepared: Prepared,
            allocator: std.mem.Allocator,
            bytes: []const u8,
            verifier: Capsule.Verifier,
        ) errors.Error!Resident {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            const arguments = .{ allocator, held.object, bytes, verifier };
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
            const selected: residents.Destination = switch (destination) {
                .encoded => |allocator| .{ .encoded = allocator },
                .buffer => |buffer| .{ .buffer = buffer },
            };
            const resident_held = &held.object.resident;
            const published = try held.run(resident_held.publish(selected, control, options));
            return .{
                .outcome = switch (published.outcome) {
                    .encoded => |bytes| .{ .encoded = bytes },
                    .buffer => |bytes| .{ .buffer = bytes.len },
                    .record => unreachable,
                },
                .checkpoint = if (published.checkpoint) |receipt| checkpointOf(receipt) else null,
                .trace = published.trace,
                .guest_work = published.guest_work,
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
            return held.run(held.object.resident.beginAdvance(control, guest_quantum));
        }
        pub fn pump(self: *Self, resident: Resident, base_quantum: u64) errors.Error!Pump {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            var progress = try held.run(held.object.resident.pump(base_quantum));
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
        ) errors.Error![]u8 {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            return held.run(held.object.resident.checkpoint(output));
        }
        pub fn residentRealization(self: *Self, resident: Resident) errors.Error!Realization {
            return switch (try self.readRealization(resident)) {
                .core => .core,
                .direct, .lockstep => .direct,
            };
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
            return held.run(held.object.resident.runtimeBinding());
        }
        pub fn runtimeObservation(
            self: *Self,
            resident: Resident,
            output: std.mem.Allocator,
        ) errors.Error!RuntimeObservation {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const observed = try held.run(held.object.resident.runtimeObservation(output));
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
            const resident_held = &held.object.resident;
            const receipt = try held.run(resident_held.publishCapsule(output, kind, provenance));
            return .{ .capsule = receipt.capsule, .ticket = receipt.ticket };
        }
        pub fn realize(
            self: *Self,
            resident: Resident,
            expected: Capsule.Binding,
            target: RuntimeArtifact,
            provenance: Capsule.Provenance,
            publisher: Capsule.SwitchOwner,
        ) errors.Error!Capsule.SwitchDecision {
            const table = self.objects();
            const held = try table.lease(Running, resident);
            defer held.leave();
            const selected = try table.resolve(trusted.Artifact, target);
            const resident_held = &held.object.resident;
            return held.run(resident_held.realize(expected, selected, provenance, publisher));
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
        ) errors.Error![]u8 {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            const state = try held.run(held.object.resident.takeCheckpoint(output));
            held.retire();
            return state;
        }
        pub fn transferCheckpoint(
            self: *Self,
            resident: Resident,
            receipt: Checkpoint,
        ) errors.Error!void {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            try held.run(held.object.resident.transfer(receipt.ticket, null));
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
        ) errors.Error!Experiment {
            const table = self.objects();
            const held = try table.lease(trusted.Artifact, runtime);
            defer held.leave();
            const arguments = .{ allocator, image, held.object, checkpoint_bytes };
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
            return held.run(held.object.experiment.begin(control, guest_quantum));
        }
        pub fn pumpExperiment(
            self: *Self,
            experiment: Experiment,
            base_quantum: u64,
        ) errors.Error!ExperimentPump {
            const held = try self.objects().lease(Trial, experiment);
            defer held.leave();
            return switch (try held.run(held.object.experiment.pump(base_quantum))) {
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
            const table = self.objects();
            try table.enter();
            defer table.leave();
            const arguments = .{ self.ownerState(), allocator, image, selected };
            return table.create(session.Prepared, State.prepare, arguments);
        }
        fn deriveSelected(
            self: *Self,
            prepared: Prepared,
            selected: runtime_types.Realization,
        ) !Prepared {
            const table = self.objects();
            const held = try table.lease(session.Prepared, prepared);
            defer held.leave();
            return held.create(session.Prepared, deriveFrom, .{ held.object, selected });
        }
        fn readRealization(self: *Self, resident: Resident) !runtime_types.Realization {
            const held = try self.objects().lease(Running, resident);
            defer held.leave();
            return held.run(held.object.resident.realization());
        }
    };
}

fn DiagnosticsOf(comptime Host: type) type {
    return struct {
        pub const Realization = runtime_types.Realization;
        pub const Statistics = runtime_types.Statistics;
        pub const refusal = errors.refusal;
        pub const Census = boundary.Census;

        pub fn census(host: *Host) error{Busy}!boundary.Census {
            const table = host.objects();
            try table.enter();
            defer table.leave();
            return .{
                .prepared = table.live(session.Prepared),
                .resident = table.live(Running),
                .runtime = table.live(trusted.Artifact),
                .experiment = table.live(Trial),
            };
        }
        pub const prepare = Host.prepareSelected;
        pub const derive = Host.deriveSelected;
        pub const realization = Host.readRealization;
        pub fn observeStatistics(host: *Host, resident: Resident) !void {
            const held = try host.objects().lease(Running, resident);
            defer held.leave();
            return held.run(held.object.resident.setStatistics(&held.object.counters));
        }
        pub fn statistics(host: *Host, resident: Resident) errors.Handle!Statistics {
            return host.objects().call(Running, resident, Running.statistics, .{});
        }
    };
}

fn selection(selected: Realization) runtime_types.Realization {
    return switch (selected) {
        inline else => |tag| @field(runtime_types.Realization, @tagName(tag)),
    };
}

fn checkpointOf(receipt: residents.Checkpoint) Checkpoint {
    return .{
        .state = receipt.state,
        .pending_digest = receipt.pending_digest,
        .ticket = receipt.ticket,
    };
}
fn segmentOf(segment: experiments.Segment) ExperimentSegment {
    return .{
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
    source: *const session.Prepared,
    selected: runtime_types.Realization,
) session.Error!session.Prepared {
    var copy = try source.clone();
    copy.realization = selected;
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
