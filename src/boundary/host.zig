// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const protocol = @import("horos_data").invocation;
const registry = @import("registry.zig");
const session = @import("../semantic/session.zig");
const residents = @import("../interpreter_v2/resident.zig");
const trusted = @import("../semantic/trusted.zig");
const capsules = @import("../semantic/capsule.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");

pub const Error = registry.Error;
pub const Realization = runtime_types.Realization;
pub const default_realization = runtime_types.default_realization;
pub const Statistics = runtime_types.Statistics;
pub const Control = protocol.Control;
pub const Drive = residents.Drive;
pub const Publish = residents.Publish;
pub const Destination = residents.Destination;
pub const CheckpointMode = @FieldType(Publish, "checkpoint");
pub const Publication = residents.Publication;
pub const Published = residents.Published;
pub const Checkpoint = residents.Checkpoint;
pub const CapsuleReceipt = residents.CapsuleReceipt;
pub const Ticket = residents.Ticket;
pub const RuntimeObservation = residents.RuntimeObservation;
pub const Pump = session.Session.Pump;
pub const Digest = trusted.Artifact.Digest;

pub const Capsule = struct {
    pub const Kind = capsules.Kind;
    pub const Reference = capsules.Reference;
    pub const Record = capsules.Record;
    pub const Provenance = capsules.Provenance;
    pub const Binding = capsules.Binding;
    pub const Verifier = capsules.Verifier;
    pub const SwitchOwner = capsules.SwitchOwner;
    pub const SwitchDecision = capsules.SwitchDecision;
    pub const reference = capsules.reference;
};

const Running = struct {
    resident: residents.Resident,
    counters: Statistics,

    fn start(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        arguments: []const u8,
    ) residents.Error!Running {
        return .{ .resident = try .start(allocator, prepared, arguments), .counters = .{} };
    }
    fn restore(
        allocator: std.mem.Allocator,
        prepared: *const session.Prepared,
        state: []const u8,
    ) residents.Error!Running {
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
    pub fn discard(self: *Running) void {
        self.resident.discard();
    }
};

const Objects = registry.Registry(&.{ session.Prepared, Running, trusted.Artifact });

const State = struct {
    allocator: std.mem.Allocator,
    objects: Objects,
};

pub const Host = opaque {
    pub const Prepared = registry.Handle(session.Prepared);
    pub const Resident = registry.Handle(Running);
    pub const RuntimeArtifact = registry.Handle(trusted.Artifact);
    pub const Capacities = struct { prepared: u16, resident: u16, runtime: u16 };
    pub const Census = struct { prepared: usize, resident: usize, runtime: usize };

    fn objects(self: *Host) *Objects {
        const owner: *State = @ptrCast(@alignCast(self));
        return &owner.objects;
    }

    pub fn create(
        allocator: std.mem.Allocator,
        capacities: Capacities,
    ) std.mem.Allocator.Error!*Host {
        const owner = try allocator.create(State);
        errdefer allocator.destroy(owner);
        owner.* = .{ .allocator = allocator, .objects = try .init(allocator, .{
            capacities.prepared,
            capacities.resident,
            capacities.runtime,
        }) };
        return @ptrCast(owner);
    }
    pub fn destroy(self: *Host) error{Busy}!void {
        const owner: *State = @ptrCast(@alignCast(self));
        const allocator = owner.allocator;
        try owner.objects.deinit(allocator);
        allocator.destroy(owner);
    }
    pub fn census(self: *Host) error{Busy}!Census {
        const table = self.objects();
        try table.enter();
        defer table.leave();
        return .{
            .prepared = table.live(session.Prepared),
            .resident = table.live(Running),
            .runtime = table.live(trusted.Artifact),
        };
    }

    pub fn admitRuntime(
        self: *Host,
        allocator: std.mem.Allocator,
        bytes: []const u8,
        expected: Digest,
    ) !RuntimeArtifact {
        const table = self.objects();
        try table.enter();
        defer table.leave();
        const arguments = .{ allocator, bytes, expected };
        return table.create(trusted.Artifact, trusted.Artifact.init, arguments);
    }
    pub fn releaseRuntime(self: *Host, runtime: RuntimeArtifact) Error!void {
        return self.objects().consume(trusted.Artifact, runtime, trusted.Artifact.discard, .{});
    }
    pub fn artifactIdentity(self: *Host, runtime: RuntimeArtifact) !Digest {
        return self.objects().call(trusted.Artifact, runtime, trusted.Artifact.identity, .{});
    }

    pub fn prepare(
        self: *Host,
        allocator: std.mem.Allocator,
        image: []const u8,
        realization: Realization,
    ) !Prepared {
        const table = self.objects();
        try table.enter();
        defer table.leave();
        return table.create(
            session.Prepared,
            session.Prepared.initRealization,
            .{ allocator, image, realization },
        );
    }
    pub fn prepareWithRuntime(
        self: *Host,
        allocator: std.mem.Allocator,
        image: []const u8,
        runtime: RuntimeArtifact,
    ) !Prepared {
        const table = self.objects();
        const held = try table.lease(trusted.Artifact, runtime);
        defer held.leave();
        return table.create(
            session.Prepared,
            session.Prepared.initWithRuntime,
            .{ allocator, image, held.object },
        );
    }
    pub fn prepareGuest(
        self: *Host,
        prepared: Prepared,
        allocator: std.mem.Allocator,
        image: []const u8,
    ) !Prepared {
        const table = self.objects();
        const held = try table.lease(session.Prepared, prepared);
        defer held.leave();
        return table.create(
            session.Prepared,
            session.Prepared.initWithRuntime,
            .{ allocator, image, &held.object.runtime },
        );
    }
    pub fn derive(self: *Host, prepared: Prepared, selected: Realization) !Prepared {
        const table = self.objects();
        const held = try table.lease(session.Prepared, prepared);
        defer held.leave();
        return table.create(session.Prepared, deriveFrom, .{ held.object, selected });
    }
    pub fn releasePrepared(self: *Host, prepared: Prepared) Error!void {
        return self.objects().consume(session.Prepared, prepared, session.Prepared.discard, .{});
    }
    pub fn preparedRealization(self: *Host, prepared: Prepared) Error!Realization {
        return self.objects().call(session.Prepared, prepared, readRealization, .{});
    }
    pub fn hooksEnabled(self: *Host, prepared: Prepared) !bool {
        return self.objects().call(session.Prepared, prepared, readHooks, .{});
    }
    pub fn runtimeIdentity(self: *Host, prepared: Prepared) !Digest {
        return self.objects().call(session.Prepared, prepared, readIdentity, .{});
    }
    pub fn retainRuntime(self: *Host, prepared: Prepared) !RuntimeArtifact {
        const table = self.objects();
        const held = try table.lease(session.Prepared, prepared);
        defer held.leave();
        return table.create(trusted.Artifact, trusted.Artifact.clone, .{&held.object.runtime});
    }

    pub fn start(
        self: *Host,
        prepared: Prepared,
        allocator: std.mem.Allocator,
        arguments: []const u8,
    ) !Resident {
        const table = self.objects();
        const held = try table.lease(session.Prepared, prepared);
        defer held.leave();
        return table.create(Running, Running.start, .{ allocator, held.object, arguments });
    }
    pub fn restore(
        self: *Host,
        prepared: Prepared,
        allocator: std.mem.Allocator,
        state: []const u8,
    ) !Resident {
        const table = self.objects();
        const held = try table.lease(session.Prepared, prepared);
        defer held.leave();
        return table.create(Running, Running.restore, .{ allocator, held.object, state });
    }
    pub fn restoreCapsule(
        self: *Host,
        prepared: Prepared,
        allocator: std.mem.Allocator,
        bytes: []const u8,
        verifier: Capsule.Verifier,
    ) !Resident {
        const table = self.objects();
        const held = try table.lease(session.Prepared, prepared);
        defer held.leave();
        const arguments = .{ allocator, held.object, bytes, verifier };
        return table.create(Running, Running.restoreCapsule, arguments);
    }

    pub fn drive(
        self: *Host,
        resident: Resident,
        output: std.mem.Allocator,
        control: Control,
        options: Drive,
    ) ![]u8 {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.driveEncoded(output, control, options);
    }
    pub fn publish(
        self: *Host,
        resident: Resident,
        destination: Destination,
        control: Control,
        options: Publish,
    ) !Publication {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.publish(destination, control, options);
    }
    pub fn beginAdvance(
        self: *Host,
        resident: Resident,
        control: Control,
        guest_quantum: u64,
    ) !void {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.beginAdvance(control, guest_quantum);
    }
    pub fn pump(self: *Host, resident: Resident, base_quantum: u64) !Pump {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.pump(base_quantum);
    }
    pub fn checkpoint(self: *Host, resident: Resident, output: std.mem.Allocator) ![]u8 {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.checkpoint(output);
    }
    pub fn residentRealization(self: *Host, resident: Resident) !Realization {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.realization();
    }
    pub fn runtimeBinding(self: *Host, resident: Resident) !Capsule.Binding {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.runtimeBinding();
    }
    pub fn runtimeBytes(self: *Host, resident: Resident, output: std.mem.Allocator) ![]u8 {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.runtimeBytes(output);
    }
    pub fn runtimeObservation(
        self: *Host,
        resident: Resident,
        output: std.mem.Allocator,
    ) !RuntimeObservation {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.runtimeObservation(output);
    }
    pub fn publishCapsule(
        self: *Host,
        resident: Resident,
        output: std.mem.Allocator,
        kind: Capsule.Kind,
        provenance: Capsule.Provenance,
    ) !CapsuleReceipt {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.publishCapsule(output, kind, provenance);
    }
    pub fn realize(
        self: *Host,
        resident: Resident,
        expected: Capsule.Binding,
        target: RuntimeArtifact,
        provenance: Capsule.Provenance,
        publisher: Capsule.SwitchOwner,
    ) !Capsule.SwitchDecision {
        const table = self.objects();
        const held = try table.lease(Running, resident);
        defer held.leave();
        const selected = try table.resolve(trusted.Artifact, target);
        return held.object.resident.realize(expected, selected, provenance, publisher);
    }
    pub fn resolveRealization(
        self: *Host,
        resident: Resident,
        publisher: Capsule.SwitchOwner,
    ) !Capsule.SwitchDecision {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.resolveRealization(publisher);
    }
    pub fn observeStatistics(self: *Host, resident: Resident) !void {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.resident.setStatistics(&held.object.counters);
    }
    pub fn statistics(self: *Host, resident: Resident) Error!Statistics {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        return held.object.counters;
    }

    pub fn takeCheckpoint(self: *Host, resident: Resident, output: std.mem.Allocator) ![]u8 {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        const state = try held.object.resident.takeCheckpoint(output);
        held.retire();
        return state;
    }
    pub fn transferCheckpoint(self: *Host, resident: Resident, receipt: Checkpoint) !void {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        try held.object.resident.transferCheckpoint(receipt);
        held.retire();
    }
    pub fn transferCapsule(
        self: *Host,
        resident: Resident,
        receipt: CapsuleReceipt,
        kind: Capsule.Kind,
    ) !void {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        try held.object.resident.transferCapsule(receipt, kind);
        held.retire();
    }
    pub fn close(self: *Host, resident: Resident) !void {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        try held.object.resident.close();
        held.retire();
    }
    pub fn abandon(self: *Host, resident: Resident) !void {
        const held = try self.objects().lease(Running, resident);
        defer held.leave();
        try held.object.resident.abandonFenced();
        held.retire();
    }
};

fn deriveFrom(
    source: *const session.Prepared,
    selected: Realization,
) session.Error!session.Prepared {
    var copy = try source.clone();
    copy.realization = selected;
    return copy;
}
fn readRealization(prepared: *const session.Prepared) Realization {
    return prepared.realization;
}
fn readHooks(prepared: *const session.Prepared) trusted.Error!bool {
    return (try prepared.runtime.bundle()).hooks.enabled();
}
fn readIdentity(prepared: *const session.Prepared) trusted.Error!Digest {
    return prepared.runtime.identity();
}
