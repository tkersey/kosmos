// Copyright (c) 2026 World contributors. MIT license.
const ordinary = @import("root.zig");
const boundary = @import("boundary/host.zig");
const functions = @import("boundary/functions.zig");
const compiler = @import("semantic/recovery_compiler.zig");
pub const package_version = ordinary.package_version;
pub const Host = boundary.HostOf(compiler);
pub const Prepared = ordinary.Prepared;
pub const Resident = ordinary.Resident;
pub const RuntimeArtifact = ordinary.RuntimeArtifact;
pub const Experiment = ordinary.Experiment;
pub const Realization = ordinary.Realization;
pub const default_realization = ordinary.default_realization;
pub const Control = ordinary.Control;
pub const Reason = ordinary.Reason;
pub const Publish = ordinary.Publish;
pub const Destination = ordinary.Destination;
pub const CheckpointMode = ordinary.CheckpointMode;
pub const Publication = ordinary.Publication;
pub const Published = ordinary.Published;
pub const Checkpoint = ordinary.Checkpoint;
pub const CapsuleReceipt = ordinary.CapsuleReceipt;
pub const Ticket = ordinary.Ticket;
pub const RuntimeObservation = ordinary.RuntimeObservation;
pub const Observation = ordinary.Observation;
pub const Pump = ordinary.Pump;
pub const Cut = ordinary.Cut;
pub const Status = ordinary.Status;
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
pub const Compiler = functions.Compiler(compiler);
pub const Diagnostics = boundary.DiagnosticsOf(Host);
pub const Programs = ordinary.Programs;

comptime {
    @import("boundary/surface.zig").require(ordinary, @This());
}
