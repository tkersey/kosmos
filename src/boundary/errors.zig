// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");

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

pub const Handle = error{ InvalidHandle, Busy };

const Class = struct { result: Error, reasons: type };
const classes = [_]Class{
    .{ .result = error.InvalidInput, .reasons = error{
        ArtifactIdentityMismatch,
        CapturedExitOnLiveChain,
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
        InvalidControl,
        InvalidCorrespondence,
        InvalidDeadArguments,
        InvalidDeadComputation,
        InvalidEntry,
        InvalidHelper,
        InvalidHooks,
        UnapprovedRoot,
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
        InvalidRequest,
        InvalidRestriction,
        InvalidResult,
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
        Capacity,
        CapacityExceeded,
        CommonTailLimit,
        ConstructorContextLimit,
        ContextCompressionLimit,
        ContificationLimit,
        EqualityWorkLimit,
        EvidenceWorkLimit,
        BaseAllowanceExhausted,
        ExpressionWorkLimit,
        HandleExhausted,
        HandlerWorkLimit,
        InlineLimit,
        LimitExceeded,
        LoopWorkLimit,
        OutliningLimit,
        Overflow,
        PlacementWorkLimit,
        ReaderFusionLimit,
        RelationLimit,
        ScalarFieldLimit,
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
    .{ .result = error.Capacity, .reasons = error{
        OutputBufferTooSmall,
        TracePublicationBlocked,
    } },
    .{ .result = error.Failure, .reasons = error{
        CertificationFenced,
        CertificationMismatch,
        CompiledDiverged,
        DepthExhausted,
        FuelExhausted,
        FuelRequired,
        InvalidCompiledBridge,
        InvalidTranslation,
        LivenessShape,
        UnsupportedValue,
        InvalidHandle,
        InvalidOutcome,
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
    } },
    .{ .result = error.GuestCutUnavailable, .reasons = error{GuestCutUnavailable} },
    .{ .result = error.InvalidDisclosure, .reasons = error{InvalidDisclosure} },
    .{ .result = error.InvalidState, .reasons = error{
        InvalidState,
        NoOperation,
        OperationInProgress,
        RealizationUnqualified,
        RootMismatch,
        StaleRuntimeBinding,
        UnfinishedSession,
        UnprojectableCut,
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

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var clears: usize = 0;
} else void;

pub fn refusal() [:0]const u8 {
    return if (last) |err| @errorName(err) else "";
}

pub fn clear() void {
    last = null;
    if (builtin.is_test) Test.clears += 1;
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
                if (@field(anyerror, entry) == @field(anyerror, name)) return class.result;
            }
        }
        @compileError("unclassified internal error: " ++ name);
    }
}

pub fn checked(err: anyerror) Error {
    last = err;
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
        if (@typeInfo(@TypeOf(err)).error_set.error_names == null)
            @compileError("ordinary translation requires a finite error set");
        switch (err) {
            inline else => |known| return comptime classify(@errorName(known)),
        }
    };
}

test "internal capacity is a limit" {
    const exhausted: error{Capacity}!void = error.Capacity;
    try std.testing.expectError(error.Limit, stable(exhausted));
    try std.testing.expectEqual(error.Limit, checked(error.Capacity));
}
