// Copyright (c) 2026 World contributors. MIT license.
pub const Handle = error{ Busy, InvalidHandle };
pub const Registration = error{ HandleExhausted, RegistryFull };
pub const Custody = error{ InvalidState, PublicationUncertain, RealizationDiverged };
pub const Decoding = error{
    Capacity,
    InvalidBuffers,
    InvalidFamily,
    InvalidFlags,
    InvalidLength,
    InvalidTag,
    InvalidUtf8,
    InvalidValue,
    NonCanonical,
    OutOfMemory,
    RelationLimit,
    Truncated,
    UnsupportedFamily,
    UnsupportedVersion,
};
pub const Program = error{
    DuplicateDestination,
    InvalidEffect,
    InvalidOwnership,
    InvalidProgram,
    InvalidReference,
    InvalidSchema,
    OverwrittenOwner,
    TypeMismatch,
    UnavailableSlot,
    UnsupportedInstruction,
    UnsupportedProfile,
    ValueWorkLimit,
};
pub const Runtime = error{
    ArtifactIdentityMismatch,
    InvalidInventory,
    InvalidRealization,
    InvalidRecovery,
    NonCanonicalArtifact,
    UnsupportedArtifact,
};
pub const Bridge = error{
    InvalidBridge,
    UnsupportedBaseDeclaration,
    UnsupportedBaseOperation,
    UnsupportedBaseSchema,
};
pub const Machine = error{
    CapacityExceeded,
    InvalidControl,
    InvalidOutcome,
    InvalidRequest,
    InvalidResult,
    InvalidScalar,
    InvalidSelection,
    InvalidSlot,
    NotInteger,
    StaleIterator,
    UninitializedSlot,
    UnsupportedTransition,
};
pub const Service = error{ InvalidServiceEvent, OperationInProgress };
pub const Recovery = error{ GuestCutUnavailable, MissingRecoveryAnchor };
pub const Outcome = error{ NoOperation, RuntimeFailure };
pub const Realization = error{ RealizationUnqualified, RealizationUnsupported, UnprojectableCut };
pub const Disclosure = error{ InvalidDisclosure, InvalidViewBinding };
pub const Reconstruction = error{ IncompatibleRuntime, InvalidCapsule, ReconstructionMismatch };
pub const Source = error{
    CallPatternLimit,
    CommonTailLimit,
    ConstructorContextLimit,
    ContextCompressionLimit,
    ContificationLimit,
    EqualityWorkLimit,
    EvidenceWorkLimit,
    ExpressionWorkLimit,
    HandlerWorkLimit,
    InlineLimit,
    InvalidAffineCandidate,
    InvalidAffineInduction,
    InvalidAffineSpace,
    InvalidAggregateReduction,
    InvalidBranchReduction,
    InvalidCallPattern,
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
    InvalidEqualityProof,
    InvalidEvidenceForwarding,
    InvalidExpressionReuse,
    InvalidHandlerElimination,
    InvalidInductionReduction,
    InvalidLeafInlining,
    InvalidLoopMotion,
    InvalidLoopUnswitch,
    InvalidOptimizationProfile,
    InvalidOutlining,
    InvalidPartialRedundancy,
    InvalidReaderFusion,
    InvalidRectangularLoop,
    InvalidRectangularTiling,
    InvalidRestriction,
    InvalidSequenceFusion,
    InvalidSlotPacking,
    InvalidSource,
    InvalidSpecialization,
    InvalidTailClause,
    InvalidTailDuplication,
    InvalidThunkForwarding,
    InvalidUnfoldFusion,
    LoopWorkLimit,
    OutliningLimit,
    PlacementWorkLimit,
    ReaderFusionLimit,
    SemanticWorkLimit,
    SequenceFusionLimit,
    SlotPackingLimit,
    StaleFacts,
    TailClauseWorkLimit,
    TailDuplicationLimit,
    ThunkForwardingLimit,
    UnboundVariable,
    UndefinedFunction,
    UnfoldFusionLimit,
    UnrepresentableAffineObservation,
    WorkLimit,
};
pub const Specialization = error{ SpecializationLimit, UnsupportedSpecialization };
pub const Relation = error{
    InvalidAncestor,
    InvalidRelation,
    InvalidSourceDelta,
    NonCanonicalSourceDelta,
    UnsupportedRelation,
    UnsupportedSource,
};

pub const Read = Handle || error{InvalidState};
pub const Copy = Read || error{OutOfMemory};
pub const Retirement = Handle || Custody;
pub const Closing = Retirement || error{UnfinishedSession};
pub const Retention = Read || Registration || error{Overflow};
pub const ResidentRetention = Retention || Retirement || error{RealizationUnsupported};
pub const CapsuleDecoding = Decoding || error{InvalidCapsule};
pub const Encoding = Copy || Decoding || error{UnsupportedArtifact};
pub const Inspection = Read || Decoding || Program || Disclosure || error{InvalidScope};
pub const OuterInspection = Inspection || error{ GuestIdentityMismatch, InvalidCapsule };
pub const Admission = Decoding || Program || Runtime || Bridge || Registration ||
    error{ Busy, InvalidState };
pub const ExperimentCheckpoint = Read || Decoding || Program || Machine || Bridge ||
    error{InvalidScope};
pub const ExperimentSegment = ExperimentCheckpoint || Service || error{InvalidExperiment};
pub const ExperimentStart = ExperimentCheckpoint || Registration ||
    error{ GuestIdentityMismatch, Overflow };
pub const ExperimentAdvance = ExperimentCheckpoint || Service || Recovery ||
    error{ GuestIdentityMismatch, InvalidRecovery, Overflow };
pub const ExperimentRestore = ExperimentStart || Service ||
    error{ InvalidExperiment, NonCanonicalExperiment };
pub const ExperimentPump = ExperimentAdvance || Outcome || error{InvalidExperiment};
pub const Preparation = Read || Registration || Decoding || Program || Machine || Runtime ||
    Bridge || Recovery || Service || Outcome ||
    error{ GuestIdentityMismatch, InvalidScope, Overflow };
pub const Drive = Retirement || Decoding || Program || Machine || Runtime || Bridge || Recovery ||
    Service || Outcome || Realization || error{ GuestIdentityMismatch, InvalidScope, Overflow };
pub const Residency = Preparation || Realization || error{RealizationDiverged};
pub const Publication = Drive || error{TracePublicationBlocked};
pub const Switch = Drive || Reconstruction || error{StaleRuntimeBinding};
pub const CapsuleRestore = Residency || Reconstruction || error{UnauthorizedCapsule};
pub const Schema = Decoding || Program || Source;
pub const Interpretation = Schema || error{ InvalidScope, InvalidState };
pub const Compilation = Schema || Runtime || Bridge || Specialization || error{InvalidState};
pub const Export = Compilation || Relation || error{ GuestIdentityMismatch, Overflow };
pub const Validation = Export || Handle;
