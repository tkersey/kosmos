// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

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

const Boundary = packed struct {
    last: @Int(.unsigned, @bitSizeOf(anyerror)) = 0,
    depth: u24 = 0,
    recorded: u24 = 0,
};

threadlocal var boundary: Boundary = .{};

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var entries: usize = 0;

    pub fn open() bool {
        return boundary.depth != 0;
    }
} else void;

pub fn refusal() [:0]const u8 {
    const last = boundary.last;
    return if (last == 0) "" else @errorName(@errorFromInt(last));
}

pub fn enter() void {
    if (builtin.is_test) Test.entries += 1;
    const before = boundary;
    var current = before;
    if (current.depth == 0) current.last = 0;
    current.depth +%= 1;
    boundary = current;
    assert(current.depth > before.depth);
}

pub fn leave() void {
    const before = boundary;
    var current = before;
    current.depth -%= 1;
    if (current.depth == 0 and current.recorded > 1) current.last = 0;
    boundary = current;
    assert(before.depth > 0);
}

pub fn record(err: anytype) @TypeOf(err) {
    keep(err);
    return err;
}

fn keep(err: anyerror) void {
    var current = boundary;
    if (current.last != 0 and current.recorded < current.depth) return;
    current.last = @intFromError(err);
    current.recorded = current.depth;
    boundary = current;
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
    keep(err);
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
        keep(err);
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

test "a nested boundary call keeps the outer reason, and the outer call drops a nested one" {
    enter();
    try std.testing.expectEqual(error.Outer, record(error.Outer));
    enter();
    leave();
    leave();
    try std.testing.expectEqualStrings("Outer", refusal());
    enter();
    enter();
    try std.testing.expectEqual(error.Inner, record(error.Inner));
    leave();
    leave();
    try std.testing.expectEqualStrings("", refusal());
    enter();
    try std.testing.expectEqual(error.Outer, record(error.Outer));
    enter();
    try std.testing.expectEqual(error.Inner, record(error.Inner));
    leave();
    leave();
    try std.testing.expectEqualStrings("Outer", refusal());
    enter();
    enter();
    try std.testing.expectEqual(error.Inner, record(error.Inner));
    leave();
    try std.testing.expectEqual(error.Outer, record(error.Outer));
    leave();
    try std.testing.expectEqualStrings("Outer", refusal());
}
