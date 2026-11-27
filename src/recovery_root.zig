// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const ordinary = @import("root.zig");
const recovery = @import("semantic/recovery_compiler.zig");
const trusted = @import("semantic/trusted.zig");
const preparation = @import("interpreter_v2/prepared.zig");
const functions = @import("boundary/functions.zig");
pub const package_version = ordinary.package_version;
pub const Host = ordinary.Host;
pub const Prepared = ordinary.Prepared;
pub const Resident = ordinary.Resident;
pub const RuntimeArtifact = ordinary.RuntimeArtifact;
pub const Experiment = ordinary.Experiment;
pub const Realization = ordinary.Realization;
pub const default_realization = ordinary.default_realization;
pub const Statistics = ordinary.Statistics;
pub const Control = ordinary.Control;
pub const Drive = ordinary.Drive;
pub const Publish = ordinary.Publish;
pub const Destination = ordinary.Destination;
pub const CheckpointMode = ordinary.CheckpointMode;
pub const Publication = ordinary.Publication;
pub const Published = ordinary.Published;
pub const Checkpoint = ordinary.Checkpoint;
pub const CapsuleReceipt = ordinary.CapsuleReceipt;
pub const Ticket = ordinary.Ticket;
pub const RuntimeObservation = ordinary.RuntimeObservation;
pub const Pump = ordinary.Pump;
pub const Manifest = ordinary.Manifest;
pub const Requirements = ordinary.Requirements;
pub const ExperimentControl = ordinary.ExperimentControl;
pub const ExperimentSegment = ordinary.ExperimentSegment;
pub const ExperimentPump = ordinary.ExperimentPump;
pub const ExperimentStatus = ordinary.ExperimentStatus;
pub const Digest = ordinary.Digest;
pub const Capsule = ordinary.Capsule;
pub const Views = ordinary.Views;
pub const Analysis = ordinary.Analysis;
pub const Instrumentation = ordinary.Instrumentation;
pub const invoke = ordinary.invoke;
pub const Compiler = struct {
    pub const checker_identity = recovery.checker_identity;
    pub const Options = struct {
        horos_package: []const u8 = (recovery.Options{}).horos_package,
        hooks: ordinary.Instrumentation.Hooks = .{},
        policy: ordinary.Compiler.Policy = (recovery.Options{}).policy,
        scalar_field_reuse: bool = false,
    };
    pub const SourceModule = recovery.SourceModule;
    pub const SourceHelper = ordinary.Compiler.SourceHelper;
    pub const Lineage = ordinary.Compiler.Lineage;
    pub const Source = ordinary.Compiler.Source;

    pub fn compile(output: std.mem.Allocator, guest: ?[]const u8, options: Options) ![]u8 {
        var program = if (guest) |image| try preparation.Prepared.init(output, image) else null;
        defer if (program) |*value| value.deinit();
        return recovery.compile(output, .{
            .horos_package = options.horos_package,
            .guest = if (program) |*value| try value.admitted() else null,
            .hooks = options.hooks,
            .policy = options.policy,
            .scalar_field_reuse = options.scalar_field_reuse,
        });
    }
    pub fn validate(scratch: std.mem.Allocator, runtime: []const u8, identity: Digest) !void {
        var admitted = try trusted.Artifact.init(scratch, runtime, identity);
        defer admitted.deinit();
        return recovery.validate(scratch, &admitted);
    }
    pub fn exportSource(
        arena: std.mem.Allocator,
        runtime: []const u8,
        identity: Digest,
    ) !Source {
        var admitted = try trusted.Artifact.init(arena, runtime, identity);
        return functions.sourceOf((try recovery.exportRecoverySource(arena, &admitted)).value);
    }
};
