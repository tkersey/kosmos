const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const legacy = @import("compiler.zig");
const trusted = @import("trusted.zig");

pub const checker_identity = legacy.checker_identity;
pub const Proposal = legacy.Proposal;
pub const RecordProposal = legacy.RecordProposal;
pub const ProposedInterfaces = legacy.ProposedInterfaces;
pub const DeriveOptions = legacy.DeriveOptions;
pub const ValidationPolicy = legacy.ValidationPolicy;
pub const Options = legacy.Options;
pub const Derivation = legacy.Derivation;
pub const Evidence = legacy.Evidence;
pub const SourceDefinition = legacy.SourceDefinition;
pub const SourceModule = legacy.SourceModule;
pub const SourceReferences = legacy.SourceReferences;
pub const OwnedSourceReferences = legacy.OwnedSourceReferences;
pub const sourceReferences = legacy.sourceReferences;
pub const SourceHelper = legacy.SourceHelper;
pub const PureEntry = legacy.PureEntry;
pub const SourceEntries = legacy.SourceEntries;
pub const SourceBundle = legacy.SourceBundle;
pub const ExportedSource = legacy.ExportedSource;
pub const sourceModule = legacy.sourceModule;
pub const compile = legacy.compile;
pub const context = legacy.context;
pub const contextWithHooks = legacy.contextWithHooks;
pub const SourceRole = legacy.SourceRole;
pub const anchorsForRoles = legacy.anchorsForRoles;

pub fn derive(
    a: std.mem.Allocator,
    ancestor: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
    proposal: Proposal,
    options: DeriveOptions,
) ![]u8 {
    const executed = ancestor.borrow();
    return legacy.derive(a, &executed, guest, proposal, options);
}

pub fn deriveRecord(
    a: std.mem.Allocator,
    ancestor: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
    proposal: RecordProposal,
    options: DeriveOptions,
) ![]u8 {
    const executed = ancestor.borrow();
    return legacy.deriveRecord(a, &executed, guest, proposal, options);
}

pub fn validateAgainst(
    a: std.mem.Allocator,
    candidate: *const trusted.Artifact,
    ancestor: *const trusted.Artifact,
) !void {
    const executed = candidate.borrow();
    const parent = ancestor.borrow();
    return legacy.validateAgainst(a, &executed, &parent);
}

pub fn approvedRootIdentity(candidate: *const trusted.Artifact) artifact.Digest {
    return candidate.approvedRoot();
}

pub fn validate(a: std.mem.Allocator, admitted: *const trusted.Artifact) !void {
    const executed = admitted.borrow();
    return legacy.validate(a, &executed);
}

pub fn validateWithPolicy(
    a: std.mem.Allocator,
    admitted: *const trusted.Artifact,
    policy: ValidationPolicy,
) !void {
    const executed = admitted.borrow();
    return legacy.validateWithPolicy(a, &executed, policy);
}

pub fn exportSource(a: std.mem.Allocator, admitted: *const trusted.Artifact) !ExportedSource {
    const executed = admitted.borrow();
    return legacy.exportSource(a, &executed);
}

pub fn exportBuiltinSource(
    a: std.mem.Allocator,
    admitted: *const trusted.Artifact,
) !ExportedSource {
    const executed = admitted.borrow();
    return legacy.exportBuiltinSource(a, &executed);
}
