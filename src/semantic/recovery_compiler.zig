const std = @import("std");
const runtime = @import("../runtime_sources.zig");
const legacy = runtime.compiler;
const backend = @import("recovery_backend.zig");
const artifact = runtime.artifact;
const trusted = runtime.trusted;
const ordinary = runtime.runtime_compiler;

const export_source = @import("recovery_export.zig");

pub const recovery_policy = backend.policy;
pub const recovery_limits = backend.limits;
pub const recoveryContext = backend.context;
pub const RecoveryEvidence = backend.Evidence;
pub const RecoveryDerivation = backend.Derivation;

pub const Options = struct {
    horos_package: []const u8 = runtime.packaged.horos_package,
    guest: @FieldType(legacy.Options, "guest") = null,
    hooks: @FieldType(legacy.Options, "hooks") = .{},
    policy: @FieldType(legacy.Options, "policy") = (legacy.Options{ .horos_package = "" }).policy,
    scalar_field_reuse: bool = false,
};

pub fn compile(a: std.mem.Allocator, options: Options) ![]u8 {
    const original: legacy.Options = .{
        .horos_package = options.horos_package,
        .guest = options.guest,
        .hooks = options.hooks,
        .policy = options.policy,
    };
    if (options.scalar_field_reuse) return (try backend.compile(a, original)).bytes;
    return legacy.compile(a, original);
}

pub fn validate(a: std.mem.Allocator, admitted: *const trusted.Artifact) !void {
    return validateWithPolicy(a, admitted, .{});
}

fn recovers(admitted: *const trusted.Artifact) trusted.Error!bool {
    const policy = (try trusted.view(admitted)).bundle().manifest.compiler.policy;
    return std.mem.eql(u8, policy, recovery_policy);
}

pub fn validateWithPolicy(
    a: std.mem.Allocator,
    admitted: *const trusted.Artifact,
    policy: ValidationPolicy,
) !void {
    if (!try recovers(admitted)) return ordinary.validateWithPolicy(a, admitted, policy);
    return backend.validate(a, try trusted.view(admitted));
}

pub fn validateAgainst(
    a: std.mem.Allocator,
    candidate: *const trusted.Artifact,
    ancestor: *const trusted.Artifact,
) !void {
    return validateAgainstWithPolicy(a, candidate, ancestor, .{});
}

pub fn validateAgainstWithPolicy(
    a: std.mem.Allocator,
    candidate: *const trusted.Artifact,
    ancestor: *const trusted.Artifact,
    policy: ValidationPolicy,
) !void {
    if (!try recovers(candidate))
        return ordinary.validateAgainstWithPolicy(a, candidate, ancestor, policy);
    const view = try trusted.view(candidate);
    const parent = try trusted.view(ancestor);
    if (!std.mem.eql(u8, &view.identity(), &parent.identity())) return error.InvalidAncestor;
    if (!view.same(parent)) {
        if (view.encodedLength() != parent.encodedLength()) return error.InvalidAncestor;
        var work = recovery_limits.source_work;
        if (!try @import("horos_recovery").data.record.equalWithWork(
            artifact.Bundle,
            view.bundle(),
            parent.bundle(),
            &work,
        )) return error.InvalidAncestor;
        try backend.bindOwners(parent, &work);
    }
    return backend.validate(a, view);
}

pub const checker_identity = legacy.checker_identity;
pub const Proposal = legacy.Proposal;
pub const RecordProposal = legacy.RecordProposal;
pub const ProposedInterfaces = legacy.ProposedInterfaces;
pub const DeriveOptions = legacy.DeriveOptions;
pub const ValidationPolicy = legacy.ValidationPolicy;
pub const derive = ordinary.derive;
pub const compileRoot = legacy.compileRoot;
pub const deriveRecord = ordinary.deriveRecord;
pub const approvedRootIdentity = ordinary.approvedRootIdentity;
pub const Derivation = legacy.Derivation;
pub const Evidence = legacy.Evidence;
pub const SourceModule = legacy.SourceModule;
pub const SourceReferences = legacy.SourceReferences;
pub const OwnedSourceReferences = legacy.OwnedSourceReferences;
pub const sourceReferences = legacy.sourceReferences;
pub const SourceHelper = legacy.SourceHelper;
pub const PureEntry = legacy.PureEntry;
pub const SourceEntries = legacy.SourceEntries;
pub const SourceBundle = legacy.SourceBundle;
pub const ExportedSource = ordinary.ExportedSource;
pub const exportSource = ordinary.exportSource;
pub const exportSourceWithPolicy = ordinary.exportSourceWithPolicy;
pub const exportBuiltinSource = ordinary.exportBuiltinSource;
pub const RecoverySourceBundle = export_source.RecoverySourceBundle;
pub const ExportedRecoverySource = export_source.ExportedRecoverySource;
pub const exportRecoverySource = export_source.exportRecoverySource;
pub const Source = ordinary.Source;

pub fn source(
    arena: std.mem.Allocator,
    admitted: *const trusted.Artifact,
    policy: ValidationPolicy,
) !Source {
    if (!try recovers(admitted)) return ordinary.source(arena, admitted, policy);
    return .{ .transport = (try exportRecoverySource(arena, admitted)).value };
}
pub const sourceModule = legacy.sourceModule;
pub const context = legacy.context;
pub const contextWithHooks = legacy.contextWithHooks;
pub const SourceRole = legacy.SourceRole;
pub const anchorsForRoles = legacy.anchorsForRoles;
