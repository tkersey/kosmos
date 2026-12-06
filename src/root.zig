// Copyright (c) 2026 World contributors. MIT license.
const boundary = @import("boundary/host.zig");
const functions = @import("boundary/functions.zig");
const selection = @import("kosmos_selection");
comptime {
    if (@hasDecl(selection, "reverse_import"))
        @compileError("stable implementation imports the diagnostic facade: " ++
            selection.reverse_import);
}
const surface = @import("boundary/surface.zig").Surface(if (selection.checked)
    @import("semantic/recovery_compiler.zig")
else
    @import("semantic/runtime_compiler.zig"));
pub const package_version = "10.0.0";
pub const Host = surface.Host;
pub const Prepared = boundary.Prepared;
pub const Resident = boundary.Resident;
pub const RuntimeArtifact = boundary.RuntimeArtifact;
pub const Experiment = boundary.Experiment;
pub const Realization = boundary.Realization;
pub const default_realization = boundary.default_realization;
pub const Control = boundary.Control;
pub const Reason = boundary.Reason;
pub const Publish = boundary.Publish;
pub const Destination = boundary.Destination;
pub const ProducingRoot = boundary.ProducingRoot;
pub const RootedCheckpoint = boundary.RootedCheckpoint;
pub const packaged_root = boundary.packaged_root;
pub const authoredCallLimit = boundary.authoredCallLimit;
pub const CheckpointMode = boundary.CheckpointMode;
pub const Publication = boundary.Publication;
pub const Evidence = boundary.Evidence;
pub const Custody = boundary.Custody;
pub const Published = boundary.Published;
pub const Checkpoint = boundary.Checkpoint;
pub const CapsuleReceipt = boundary.CapsuleReceipt;
pub const Ticket = boundary.Ticket;
pub const RuntimeObservation = boundary.RuntimeObservation;
pub const Observation = boundary.Observation;
pub const Pump = boundary.Pump;
pub const Cut = boundary.Cut;
pub const Status = boundary.Status;
pub const Manifest = boundary.Manifest;
pub const Requirements = boundary.Requirements;
pub const ExperimentControl = boundary.ExperimentControl;
pub const ExperimentSegment = boundary.ExperimentSegment;
pub const ExperimentPump = boundary.ExperimentPump;
pub const ExperimentStatus = boundary.ExperimentStatus;
pub const Digest = boundary.Digest;
pub const Error = @import("boundary/errors.zig").Error;
pub const Capsule = functions.Capsule;
pub const Checks = functions.Checks;
pub const Views = functions.Views;
pub const Analysis = functions.Analysis;
pub const Instrumentation = functions.Instrumentation;
pub const Compiler = surface.Compiler;
pub const Diagnostics = surface.Diagnostics;
pub const Programs = functions.Programs;
