// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

pub const Error = error{
    InvalidHandle,
    Busy,
    RegistryFull,
    OutOfMemory,
    Capacity,
    Limit,
    InvalidState,
    PublicationUncertain,
    GuestCutUnavailable,
    UnauthorizedCapsule,
    InvalidInput,
    InvalidDisclosure,
    Unsupported,
    Failure,
};

const Class = struct { result: Error, reasons: type };
const classes = [_]Class{
    .{ .result = error.InvalidInput, .reasons = error{
        ArtifactIdentityMismatch,
        DuplicateDestination,
        GuestIdentityMismatch,
        IncompatibleRuntime,
        InvalidAffineCandidate,
        InvalidAffineInduction,
        InvalidAffineSpace,
        InvalidAggregateReduction,
        InvalidAncestor,
        InvalidBranchReduction,
        InvalidBridge,
        InvalidBuffers,
        InvalidCallPattern,
        InvalidCapsule,
        InvalidCaptureProjection,
        InvalidCaptureReduction,
        InvalidCaptureSummary,
        InvalidCaptureUnpack,
        InvalidCellReduction,
        InvalidCommonTail,
        InvalidConstructorContext,
        InvalidContextCompression,
        InvalidContification,
        InvalidCorrespondence,
        InvalidDeadArguments,
        InvalidDeadComputation,
        InvalidEffect,
        InvalidEqualityProof,
        InvalidEvidenceForwarding,
        InvalidExperiment,
        InvalidExpressionReuse,
        InvalidFamily,
        InvalidFlags,
        InvalidHandlerElimination,
        InvalidInductionReduction,
        InvalidInventory,
        InvalidLeafInlining,
        InvalidLength,
        InvalidLoopMotion,
        InvalidLoopUnswitch,
        InvalidOptimizationProfile,
        InvalidOutlining,
        InvalidOwnership,
        InvalidPartialRedundancy,
        InvalidProgram,
        InvalidReaderFusion,
        InvalidRealization,
        InvalidRecovery,
        InvalidRectangularLoop,
        InvalidRectangularTiling,
        InvalidReference,
        InvalidRelation,
        InvalidRestriction,
        InvalidSchema,
        InvalidScope,
        InvalidSequenceFusion,
        InvalidSlotPacking,
        InvalidSource,
        InvalidSourceDelta,
        InvalidSpecialization,
        InvalidTag,
        InvalidTailClause,
        InvalidTailDuplication,
        InvalidThunkForwarding,
        InvalidUnfoldFusion,
        InvalidUtf8,
        InvalidValue,
        InvalidViewBinding,
        MissingRecoveryAnchor,
        NonCanonical,
        NonCanonicalArtifact,
        NonCanonicalExperiment,
        NonCanonicalSourceDelta,
        OverwrittenOwner,
        ReconstructionMismatch,
        StaleFacts,
        Truncated,
        TypeMismatch,
        UnavailableSlot,
        UnboundVariable,
        UndefinedFunction,
        UnrepresentableAffineObservation,
    } },
    .{ .result = error.Limit, .reasons = error{
        CallPatternLimit,
        CapacityExceeded,
        CommonTailLimit,
        ConstructorContextLimit,
        ContextCompressionLimit,
        ContificationLimit,
        EqualityWorkLimit,
        EvidenceWorkLimit,
        ExpressionWorkLimit,
        HandleExhausted,
        HandlerWorkLimit,
        InlineLimit,
        LoopWorkLimit,
        OutliningLimit,
        Overflow,
        PlacementWorkLimit,
        ReaderFusionLimit,
        RelationLimit,
        SemanticWorkLimit,
        SequenceFusionLimit,
        SlotPackingLimit,
        SpecializationLimit,
        TailClauseWorkLimit,
        TailDuplicationLimit,
        ThunkForwardingLimit,
        UnfoldFusionLimit,
        ValueWorkLimit,
        WorkLimit,
    } },
    .{ .result = error.Capacity, .reasons = error{ Capacity, TracePublicationBlocked } },
    .{ .result = error.Failure, .reasons = error{
        CertificationFenced,
        CertificationMismatch,
        InvalidControl,
        InvalidHandle,
        InvalidOutcome,
        InvalidRequest,
        InvalidResult,
        InvalidScalar,
        InvalidSelection,
        InvalidServiceEvent,
        InvalidSlot,
        NotInteger,
        RealizationDiverged,
        RealizationUnsupported,
        RuntimeFailure,
        StaleIterator,
        StaleSegment,
        UninitializedSlot,
        UnprojectableCut,
    } },
    .{ .result = error.GuestCutUnavailable, .reasons = error{GuestCutUnavailable} },
    .{ .result = error.InvalidDisclosure, .reasons = error{InvalidDisclosure} },
    .{ .result = error.InvalidState, .reasons = error{
        InvalidState,
        NoOperation,
        OperationInProgress,
        RealizationUnqualified,
        StaleRuntimeBinding,
        UnfinishedSession,
    } },
    .{ .result = error.OutOfMemory, .reasons = error{OutOfMemory} },
    .{ .result = error.PublicationUncertain, .reasons = error{PublicationUncertain} },
    .{ .result = error.UnauthorizedCapsule, .reasons = error{UnauthorizedCapsule} },
    .{ .result = error.Unsupported, .reasons = error{
        UnsupportedArtifact,
        UnsupportedBaseDeclaration,
        UnsupportedBaseOperation,
        UnsupportedBaseSchema,
        UnsupportedFamily,
        UnsupportedInstruction,
        UnsupportedProfile,
        UnsupportedRelation,
        UnsupportedSource,
        UnsupportedSpecialization,
        UnsupportedTransition,
        UnsupportedVersion,
    } },
};

threadlocal var last: ?anyerror = null;

pub fn refusal() [:0]const u8 {
    return if (last) |err| @errorName(err) else "";
}

pub fn record(err: anytype) @TypeOf(err) {
    last = err;
    return err;
}

fn classify(comptime name: []const u8) Error {
    comptime {
        @setEvalBranchQuota(20_000);
        for (classes) |class| {
            for (@typeInfo(class.reasons).error_set.error_names.?) |entry| {
                if (std.mem.eql(u8, entry, name)) return class.result;
            }
        }
        @compileError("unclassified internal error: " ++ name);
    }
}

fn dynamic(err: anyerror) Error {
    inline for (classes) |class| {
        inline for (@typeInfo(class.reasons).error_set.error_names.?) |entry| {
            if (err == @field(anyerror, entry)) return class.result;
        }
    }
    return error.Failure;
}

pub fn Result(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .error_union => |info| Error!info.payload,
        else => T,
    };
}

pub fn stable(result: anytype) Result(@TypeOf(result)) {
    if (@typeInfo(@TypeOf(result)) != .error_union) return result;
    return result catch |err| {
        last = err;
        if (@typeInfo(@TypeOf(err)).error_set.error_names == null) return dynamic(err);
        switch (err) {
            inline else => |known| return comptime classify(@errorName(known)),
        }
    };
}
