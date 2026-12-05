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
pub const SourceModule = legacy.SourceModule;
pub const SourceReferences = legacy.SourceReferences;
pub const OwnedSourceReferences = legacy.OwnedSourceReferences;
pub const sourceReferences = legacy.sourceReferences;
pub const SourceHelper = legacy.SourceHelper;
pub const PureEntry = legacy.PureEntry;
pub const SourceEntries = legacy.SourceEntries;
pub const SourceBundle = legacy.SourceBundle;
pub const Source = @import("exported_source.zig").Source;
pub const sourceModule = legacy.sourceModule;
pub const compile = legacy.compile;
pub const compileRoot = legacy.compileRoot;
pub const context = legacy.context;
pub const contextWithHooks = legacy.contextWithHooks;
pub const SourceRole = legacy.SourceRole;
pub const anchorsForRoles = legacy.anchorsForRoles;

pub const ExportedSource = struct {
    arena: *std.heap.ArenaAllocator,
    value: SourceBundle,
    retained: trusted.Retained,
    derived: trusted.Retained,
    definition: ?legacy.SourceDefinition,

    pub fn deinit(self: *ExportedSource) void {
        trusted.release(&self.derived);
        if (self.definition) |*definition| definition.deinit();
        trusted.release(&self.retained);
        const parent = self.arena.child_allocator;
        self.arena.deinit();
        parent.destroy(self.arena);
        self.* = undefined;
    }
};

fn exported(result: legacy.ExportedSource) ExportedSource {
    return .{
        .arena = result.arena,
        .value = result.value,
        .retained = trusted.keep(result.retained),
        .derived = trusted.keep(result.derived),
        .definition = result.definition,
    };
}

pub fn derive(
    a: std.mem.Allocator,
    ancestor: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
    proposal: Proposal,
    options: DeriveOptions,
) ![]u8 {
    const executed = (try trusted.view(ancestor)).borrow();
    return legacy.derive(a, &executed, guest, proposal, options);
}

pub fn deriveRecord(
    a: std.mem.Allocator,
    ancestor: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
    proposal: RecordProposal,
    options: DeriveOptions,
) ![]u8 {
    const executed = (try trusted.view(ancestor)).borrow();
    return legacy.deriveRecord(a, &executed, guest, proposal, options);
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
    const executed = (try trusted.view(candidate)).borrow();
    const parent = (try trusted.view(ancestor)).borrow();
    try policy.checkCompiler(executed.content.value.manifest);
    try policy.checkCompiler(parent.content.value.manifest);
    return legacy.validateAgainstWithPolicy(a, &executed, &parent, policy);
}

pub fn approvedRootIdentity(candidate: *const trusted.Artifact) trusted.Error!artifact.Digest {
    return candidate.approvedRoot();
}

pub fn validate(a: std.mem.Allocator, admitted: *const trusted.Artifact) !void {
    const executed = (try trusted.view(admitted)).borrow();
    return legacy.validate(a, &executed);
}

pub fn validateWithPolicy(
    a: std.mem.Allocator,
    admitted: *const trusted.Artifact,
    policy: ValidationPolicy,
) !void {
    const executed = (try trusted.view(admitted)).borrow();
    return legacy.validateWithPolicy(a, &executed, policy);
}

pub fn exportSource(a: std.mem.Allocator, admitted: *const trusted.Artifact) !ExportedSource {
    return exportSourceWithPolicy(a, admitted, .{});
}

pub fn exportSourceWithPolicy(
    a: std.mem.Allocator,
    admitted: *const trusted.Artifact,
    policy: ValidationPolicy,
) !ExportedSource {
    const executed = (try trusted.view(admitted)).borrow();
    return exported(try legacy.exportSourceWithPolicy(a, &executed, policy));
}

pub fn source(
    arena: std.mem.Allocator,
    admitted: *const trusted.Artifact,
    policy: ValidationPolicy,
) !Source {
    const executed = (try trusted.view(admitted)).borrow();
    return .{ .lowering = try legacy.sourceBundle(arena, &executed, policy) };
}

pub fn exportBuiltinSource(
    a: std.mem.Allocator,
    admitted: *const trusted.Artifact,
) !ExportedSource {
    const executed = (try trusted.view(admitted)).borrow();
    return exported(try legacy.exportBuiltinSource(a, &executed));
}
