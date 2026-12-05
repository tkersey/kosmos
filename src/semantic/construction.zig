const std = @import("std");
const Arena = std.heap.ArenaAllocator;
const data = @import("horos_data");
const source = @import("horos").source;
const relation = source.relation;
const compiler = @import("compiler.zig");
const artifact = @import("artifact.zig");
const projection = @import("projection.zig");
const profile = @import("../base/profile.zig");
const root_exports = @import("root_exports.zig");
const lineage_checks = @import("lineage_checks.zig");
const Id = data.program.Id;
const Input = @FieldType(artifact.Lineage, "input");
const RecoveryEvidence = @FieldType(compiler.Evidence, "recovery");

pub const Interfaces = struct {
    roles: []const compiler.SourceRole,
    entries: compiler.SourceEntries,
    helpers: [4]Id,
    layout: artifact.Layout,
    input: Input,
};
pub const Proposal = struct {
    selected: source.ast.Module,
    steps: []const relation.Step,
    interfaces: ?Interfaces = null,
};
pub const RecordProposal = struct {
    selected: source.ast.Module,
    steps: []const relation.RecordStep,
    interfaces: ?Interfaces = null,
};
pub const ValidationPolicy = struct {
    work: u64 = 64_000_000,
    steps: u64 = 256,
    approved_roots: []const artifact.Digest = &.{},
    horos_package: ?[]const u8 = null,
    exports: ?*root_exports.Exports = null,
    lineages: ?*lineage_checks.Lineages = null,

    pub fn checkCompiler(self: ValidationPolicy, manifest: artifact.Manifest) !void {
        const expected = self.horos_package orelse return;
        if (!std.mem.eql(u8, expected, manifest.compiler.horos_package) or
            !std.mem.eql(u8, @import("builtin").zig_version_string, manifest.compiler.zig))
            return error.UnsupportedSource;
    }
};
pub const Options = struct {
    horos_package: []const u8,
    approved_roots: []const artifact.Digest = &.{},
    work: u64 = (ValidationPolicy{}).work,
    steps: u64 = (ValidationPolicy{}).steps,
    exports: ?*root_exports.Exports = null,
    lineages: ?*lineage_checks.Lineages = null,
};
pub const Evidence = struct {
    root: []const u8,
    guest: []const u8,
    prefix: u64,
    steps: []const relation.Step,
    selected: ?source.ast.Module,
    interfaces: Interfaces,
    recovery: RecoveryEvidence,
};
pub const Delta = struct { prefix: u64, suffix: u64, inserted: []const u8 };
pub const StoredStep = struct { successor: Delta, rule: relation.RecordRule };
pub const StoredEvidence = struct {
    root: []const u8,
    guest: []const u8,
    prefix: u64,
    steps: []const StoredStep,
    selected: source.ast.Module,
    interfaces: Interfaces,
    recovery: RecoveryEvidence,
};
const Mapping = struct {
    interfaces: Interfaces,
    private_schemas: [3]Id,
    fixed_schemas: [4]Id,
    specialization: ?artifact.Digest,
};
const Scope = struct { program: Id, input: Input };
pub const Lineage = struct {
    root_identity: artifact.Digest,
    root: []const u8,
    guest: ?artifact.Digest,
    prefix: u64,
    steps: []const StoredStep,
    terminal: []const u8,
    fold: relation.Fold,
    mapping: Mapping,
    scope: Scope,
    parameters: []const source.RecoveryBinding,
};

fn initialMapping(exported: *const compiler.CheckedRoot) Mapping {
    var helpers: [4]Id = undefined;
    for (exported.value.helpers, 0..) |helper, i| helpers[i] = helper.source.module.entry;
    return .{
        .interfaces = .{
            .roles = exported.value.selected_roles,
            .entries = exported.value.selected_entries,
            .helpers = helpers,
            .layout = .{},
            .input = if (exported.program_argument)
                .program_and_initial
            else
                .initial,
        },
        .private_schemas = exported.schemas.private,
        .fixed_schemas = exported.schemas.fixed,
        .specialization = exported.specialization,
    };
}

fn mapId(map: []const ?Id, id: Id) !Id {
    if (id >= map.len) return error.InvalidRelation;
    return map[@intCast(id)] orelse error.InvalidRelation;
}

fn relocateMapping(a: std.mem.Allocator, mapping: *Mapping, maps: relation.Relocation.Maps) !void {
    const roles = try a.dupe(compiler.SourceRole, mapping.interfaces.roles);
    for (roles) |*role| role.function = try mapId(maps.functions, role.function);
    mapping.interfaces.roles = roles;
    mapping.interfaces.entries.service = try mapId(
        maps.functions,
        mapping.interfaces.entries.service,
    );
    mapping.interfaces.entries.branch_returns = try relocateIds(
        a,
        mapping.interfaces.entries.branch_returns,
        maps.functions,
    );
    mapping.interfaces.entries.templates = try relocateIds(
        a,
        mapping.interfaces.entries.templates,
        maps.functions,
    );
    for (&mapping.interfaces.helpers) |*entry| entry.* = try mapId(maps.functions, entry.*);
    for (&mapping.private_schemas) |*schema| schema.* = try mapId(maps.schemas, schema.*);
    for (&mapping.fixed_schemas) |*schema| schema.* = try mapId(maps.schemas, schema.*);
}

fn relocateIds(a: std.mem.Allocator, ids: []const Id, map: []const ?Id) ![]const Id {
    const result = try a.alloc(Id, ids.len);
    for (ids, result) |id, *next| next.* = try mapId(map, id);
    return result;
}

fn layoutMapping(mapping: *Mapping, layouts: []const relation.Layout) !void {
    inline for (.{ "service_machine", "machine_program", "clone_machine" }, 0..) |field, i| {
        for (layouts) |layout| {
            if (layout.schema != mapping.private_schemas[i]) continue;
            @field(mapping.interfaces.layout, field) = std.mem.indexOfScalar(
                Id,
                layout.coordinates,
                @field(mapping.interfaces.layout, field),
            ) orelse return error.InvalidRelation;
        }
    }
}

fn specializedFunctions(
    a: std.mem.Allocator,
    original: []const Id,
    functions: []const source.specialize.FunctionProof,
) ![]const Id {
    var result: std.ArrayList(Id) = .empty;
    try result.appendSlice(a, original);
    for (functions) |function| {
        if (std.mem.indexOfScalar(Id, original, function.before) != null)
            try result.append(a, function.after);
    }
    return result.toOwnedSlice(a);
}

fn specializedRoles(
    a: std.mem.Allocator,
    roles: []const compiler.SourceRole,
    functions: []const source.specialize.FunctionProof,
) ![]const compiler.SourceRole {
    var result: std.ArrayList(compiler.SourceRole) = .empty;
    try result.appendSlice(a, roles);
    for (functions) |function| for (roles) |role| {
        if (function.before != role.function) continue;
        var ordinals: std.ArrayList(u32) = .empty;
        for (role.ordinals) |original| {
            if (original >= function.arguments.len) return error.InvalidRelation;
            if (function.arguments[original] == .known) break;
            var ordinal: u32 = 0;
            for (function.arguments[0..original]) |argument| {
                if (argument != .known) ordinal += 1;
            }
            try ordinals.append(a, ordinal);
        }
        if (ordinals.items.len == role.ordinals.len) try result.append(a, .{
            .function = function.after,
            .role = role.role,
            .ordinals = try ordinals.toOwnedSlice(a),
        });
    };
    return result.toOwnedSlice(a);
}

fn specializeMapping(
    a: std.mem.Allocator,
    mapping: *Mapping,
    before: source.ast.Module,
    proof: relation.Specialization,
) !void {
    mapping.interfaces.roles = try specializedRoles(a, mapping.interfaces.roles, proof.functions);
    mapping.interfaces.entries.branch_returns = try specializedFunctions(
        a,
        mapping.interfaces.entries.branch_returns,
        proof.functions,
    );
    mapping.interfaces.entries.templates = try specializedFunctions(
        a,
        mapping.interfaces.entries.templates,
        proof.functions,
    );
    mapping.interfaces.entries.service = proof.entry;
    for (proof.request.arguments) |argument| if (argument != .dynamic) {
        mapping.interfaces.input = .initial;
        break;
    };
    mapping.specialization = try source.specialize.identity(a, before, proof.request);
}

fn transport(
    a: std.mem.Allocator,
    initial: Mapping,
    original: source.ast.Module,
    steps: []const relation.Step,
) !Mapping {
    var mapping = initial;
    var before = original;
    for (steps) |step| {
        switch (step.rule) {
            .relocation => |maps| try relocateMapping(a, &mapping, maps),
            .product_layout => |layouts| try layoutMapping(&mapping, layouts),
            .specialization => |proof| try specializeMapping(a, &mapping, before, proof),
            else => {},
        }
        before = step.successor;
    }
    return mapping;
}

fn protectedFunctions(a: std.mem.Allocator, interfaces: Interfaces) ![]const Id {
    var result: std.ArrayList(Id) = .empty;
    try result.append(a, interfaces.entries.service);
    try result.appendSlice(a, &interfaces.helpers);
    try result.appendSlice(a, interfaces.entries.branch_returns);
    try result.appendSlice(a, interfaces.entries.templates);
    for (interfaces.roles) |role| try result.append(a, role.function);
    return result.toOwnedSlice(a);
}

fn staticScopes(
    a: std.mem.Allocator,
    root: *const compiler.CheckedRoot,
    initial: Mapping,
    guest: *const data.program_image.Admitted,
    base: source.ast.Module,
    scope: *Scope,
    steps: []const relation.Step,
) ![]const relation.StaticScope {
    const original = root.value.selected.module;
    var result: std.ArrayList(relation.StaticScope) = .empty;
    var before = base;
    const program = initial.fixed_schemas[0];
    const bytes = try projection.bytesForSchema(a, guest, original.schemas, program);
    const context = compiler.rootContext(root.value.emitter, guest.identity(), root.hooks);
    for (steps) |step| {
        if (step.rule == .relocation)
            scope.program = try mapId(step.rule.relocation.schemas, scope.program);
        if (step.rule == .specialization) {
            const request = step.rule.specialization.request;
            if (try staticRequest(scope.*, request, bytes, context)) {
                try result.append(a, .{
                    .predecessor = try relation.identity(before),
                    .request = request,
                });
                scope.input = .initial;
            }
        }
        before = step.successor;
    }
    return result.toOwnedSlice(a);
}

fn staticRequest(
    scope: Scope,
    request: source.specialize.Request,
    bytes: []const u8,
    context: source.specialize.Context,
) !bool {
    var known = false;
    for (request.arguments) |argument| known = known or argument != .dynamic;
    if (!known) return false;
    if (scope.input != .program_and_initial or request.arguments.len != 2 or
        request.arguments[0] != .known or request.arguments[1] != .dynamic)
        return error.InvalidRealization;
    const value = request.arguments[0].known;
    if (value.schema != scope.program or !std.mem.eql(u8, value.bytes, bytes) or
        !data.record.equal(source.specialize.Context, request.context, context))
        return error.InvalidRealization;
    return true;
}

fn selectedModule(evidence: Evidence, original: source.ast.Module) source.ast.Module {
    if (evidence.selected) |selected| return selected;
    if (evidence.steps.len == 0) return original;
    return evidence.steps[evidence.steps.len - 1].successor;
}

pub fn decodeEvidence(a: std.mem.Allocator, bytes: []const u8) !Evidence {
    return decodeEvidenceWithPolicy(a, bytes, .{});
}

fn decodeEvidenceWithPolicy(
    a: std.mem.Allocator,
    bytes: []const u8,
    policy: ValidationPolicy,
) !Evidence {
    const decoded = try decodeLineage(a, bytes, null, policy, null);
    defer a.free(decoded.terminal);
    const stored = decoded.stored;
    return .{
        .root = stored.root,
        .guest = stored.guest,
        .prefix = stored.prefix,
        .steps = decoded.fresh,
        .selected = stored.selected,
        .interfaces = stored.interfaces,
        .recovery = stored.recovery,
    };
}

fn retainDecodedStep(
    a: std.mem.Allocator,
    module: source.ast.Module,
    rule: relation.RecordRule,
    remaining: *usize,
) !relation.Step {
    return switch (rule) {
        .specialization => try relation.decodeRecordStep(a, .{
            .successor = module,
            .rule = rule,
        }, remaining),
        inline else => |payload, tag| .{
            .successor = module,
            .rule = @unionInit(relation.Rule, @tagName(tag), payload),
        },
    };
}

fn moduleBytes(a: std.mem.Allocator, module: source.ast.Module) ![]u8 {
    var size: data.wire.Writer = .{};
    try data.record.write(source.ast.Module, module, &size);
    const bytes = try a.alloc(u8, size.position);
    errdefer a.free(bytes);
    var writer: data.wire.Writer = .{ .output = bytes };
    try data.record.write(source.ast.Module, module, &writer);
    return bytes;
}

fn sourceDelta(before: []const u8, after: []const u8) Delta {
    const common = @min(before.len, after.len);
    var prefix: usize = 0;
    while (prefix < common and before[prefix] == after[prefix]) prefix += 1;
    var suffix: usize = 0;
    while (suffix < common - prefix and
        before[before.len - suffix - 1] == after[after.len - suffix - 1]) suffix += 1;
    return .{
        .prefix = prefix,
        .suffix = suffix,
        .inserted = after[prefix .. after.len - suffix],
    };
}

fn restoreDelta(
    a: std.mem.Allocator,
    before: []const u8,
    delta: Delta,
    remaining: *usize,
) ![]u8 {
    if (delta.prefix > before.len or delta.suffix > before.len - delta.prefix)
        return error.InvalidSourceDelta;
    const retained: usize = @intCast(delta.prefix + delta.suffix);
    const length = std.math.add(usize, retained, delta.inserted.len) catch
        return error.RelationLimit;
    if (length > remaining.*) return error.RelationLimit;
    remaining.* -= length;
    const bytes = try a.alloc(u8, length);
    errdefer a.free(bytes);
    const prefix: usize = @intCast(delta.prefix);
    const suffix: usize = @intCast(delta.suffix);
    @memcpy(bytes[0..prefix], before[0..prefix]);
    @memcpy(bytes[prefix..][0..delta.inserted.len], delta.inserted);
    @memcpy(bytes[length - suffix ..], before[before.len - suffix ..]);
    if (!data.record.equal(Delta, delta, sourceDelta(before, bytes)))
        return error.NonCanonicalSourceDelta;
    return bytes;
}

fn encodeEvidence(
    a: std.mem.Allocator,
    evidence: Evidence,
    original: source.ast.Module,
    start: ?*const Lineage,
) ![]u8 {
    const selected = selectedModule(evidence, original);
    const shared = if (start) |known| known.steps.len else 0;
    const steps = try a.alloc(StoredStep, shared + evidence.steps.len);
    var successor = try moduleBytes(a, selected);
    var index = evidence.steps.len;
    while (index != 0) {
        index -= 1;
        const step = evidence.steps[index];
        const previous = try moduleBytes(a, step.successor);
        const record = try relation.encodeRecordStep(a, step);
        steps[shared + index] = .{
            .successor = sourceDelta(successor, previous),
            .rule = record.rule,
        };
        successor = previous;
    }
    if (start) |known| if (shared != 0) {
        @memcpy(steps[0 .. shared - 1], known.steps[0 .. shared - 1]);
        steps[shared - 1] = .{
            .successor = sourceDelta(successor, known.terminal),
            .rule = known.steps[shared - 1].rule,
        };
    };
    const stored: StoredEvidence = .{
        .root = evidence.root,
        .guest = evidence.guest,
        .prefix = evidence.prefix,
        .steps = steps,
        .selected = selected,
        .interfaces = evidence.interfaces,
        .recovery = evidence.recovery,
    };
    var size: data.wire.Writer = .{};
    try data.record.write(StoredEvidence, stored, &size);
    const bytes = try a.alloc(u8, size.position);
    errdefer a.free(bytes);
    var writer: data.wire.Writer = .{ .output = bytes };
    try data.record.write(StoredEvidence, stored, &writer);
    return bytes;
}

pub fn helperImages(
    a: std.mem.Allocator,
    selected: source.ast.Module,
    entries: [4]Id,
) ![4]artifact.Helper {
    var helpers: [4]artifact.Helper = undefined;
    for (entries, 0..) |entry, i| {
        var module = selected;
        module.entry = entry;
        var lowered = try source.lower(a, module);
        defer lowered.deinit();
        const bytes = try lowered.encode(a);
        const image = try data.program_image.Admitted.decode(a, bytes);
        defer image.deinit();
        helpers[i] = .{
            .image = bytes,
            .inventory = try artifact.inventory(a, try profile.check(image, .{})),
        };
    }
    return helpers;
}

pub fn finalFunctions(
    a: std.mem.Allocator,
    roots: []const Id,
    parameters: []const source.RecoveryBinding,
) ![]const Id {
    var result: std.ArrayList(Id) = .empty;
    for (parameters) |parameter| {
        if (std.mem.indexOfScalar(Id, roots, parameter.source_function) == null or
            std.mem.indexOfScalar(Id, result.items, parameter.function) != null) continue;
        try result.append(a, parameter.function);
    }
    return result.toOwnedSlice(a);
}

fn derivedManifest(
    a: std.mem.Allocator,
    root: *const compiler.CheckedRoot,
    image: *const data.program_image.Admitted,
    options: Options,
) !artifact.Manifest {
    const effects = image.program().effects;
    const bridge = @import("service.zig").identity;
    if (effects.len != 1 or !std.mem.eql(u8, effects[0].identity, bridge)) {
        return error.InvalidBridge;
    }
    return .{
        .contract = artifact.derived_identity,
        .image = image.identity(),
        .source = root.value.emitter,
        .compiler = .{
            .horos_package = options.horos_package,
            .zig = @import("builtin").zig_version_string,
            .policy = artifact.derived_policy,
        },
        .requirements = root.value.requirements,
        .bridge = try source.own(data.program.Effect, a, effects[0]),
        .inventory = try artifact.inventory(a, try profile.check(image, .{ .effects = effects })),
    };
}

const Derivation = struct {
    parent: artifact.Digest,
    start: ?*const Lineage,
    base: source.ast.Module,
    specialization: ?artifact.Digest,
};

fn buildBundle(
    a: std.mem.Allocator,
    root: *const compiler.CheckedRoot,
    derivation: Derivation,
    selected: source.ast.Module,
    evidence: Evidence,
    options: Options,
) !artifact.Bundle {
    var compiled = try source.lowerObserved(a, selected, .{ .recovery = true });
    defer compiled.deinit();
    const bytes = try compiled.encode(a);
    const image = try data.program_image.Admitted.decode(a, bytes);
    defer image.deinit();
    const helpers = try helperImages(a, selected, evidence.interfaces.helpers);
    const guest = try data.program_image.Admitted.decode(a, evidence.guest);
    defer guest.deinit();
    var carried = evidence;
    carried.recovery = compiled.recovery_evidence.?;
    var bundle: artifact.Bundle = .{
        .manifest = try derivedManifest(a, root, image, options),
        .image = bytes,
        .guest = guest.identity(),
        .specialization = derivation.specialization,
        .hooks = root.hooks,
        .recovery = undefined,
        .branch_returns = undefined,
        .template_entries = undefined,
        .evidence = undefined,
    };
    bundle.recovery = .{
        .projector = helpers[0],
        .storage = helpers[1],
        .clone_context = helpers[2],
        .clone_rebase = helpers[3],
        .anchors = try compiler.anchorsForRoles(
            a,
            evidence.interfaces.roles,
            selected,
            compiled.parameters,
        ),
        .layout = evidence.interfaces.layout,
    };
    bundle.branch_returns = try finalFunctions(
        a,
        evidence.interfaces.entries.branch_returns,
        compiled.parameters,
    );
    bundle.template_entries = try finalFunctions(
        a,
        evidence.interfaces.entries.templates,
        compiled.parameters,
    );
    bundle.evidence = try encodeEvidence(a, carried, derivation.base, derivation.start);
    bundle.lineage = .{
        .root = root.identity,
        .parent = derivation.parent,
        .generic_source = root.value.generic.digest,
        .selected_source = (try compiler.sourceModule(selected)).digest,
        .checker = artifact.derived_policy,
        .input = evidence.interfaces.input,
    };
    return bundle;
}

fn rootOf(
    arena: *Arena,
    carrier: *const artifact.Admitted,
    bytes: []const u8,
    policy: ValidationPolicy,
) !root_exports.Lease {
    const lineage = carrier.content.value.lineage orelse return error.InvalidRealization;
    if (root_exports.carried(policy, lineage.root, bytes, .probing)) |shared| return shared;
    var root = try rootArtifact(arena.allocator(), carrier, bytes);
    defer root.deinit();
    return root_exports.lease(arena.child_allocator, &root, policy);
}

fn rootArtifact(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    bytes: []const u8,
) !artifact.Admitted {
    const lineage = candidate.content.value.lineage orelse return error.InvalidRealization;
    var root = try artifact.Admitted.init(a, bytes, lineage.root);
    errdefer root.deinit();
    if (!std.mem.eql(u8, root.content.value.manifest.contract, artifact.identity))
        return error.InvalidAncestor;
    return root;
}

fn optionsPolicy(options: Options) ValidationPolicy {
    return .{
        .approved_roots = options.approved_roots,
        .work = options.work,
        .steps = options.steps,
        .horos_package = options.horos_package,
        .exports = options.exports,
        .lineages = options.lineages,
    };
}

pub fn derive(
    a: std.mem.Allocator,
    ancestor: *const artifact.Admitted,
    guest: *const data.program_image.Admitted,
    proposal: Proposal,
    options: Options,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    const policy = optionsPolicy(options);
    try policy.checkCompiler(ancestor.content.value.manifest);
    var parent = if (ancestor.content.value.lineage != null)
        try lineageOf(&arena, ancestor, policy, null)
    else
        null;
    defer if (parent) |*held| held.release();
    var leased = if (parent) |*held|
        try held.rootLease(&arena, ancestor, policy)
    else
        try root_exports.lease(a, ancestor, policy);
    defer leased.release();
    const exported = leased.root();
    try validateGuestScope(ancestor.content.value.guest, guest.identity());
    const start: ?*const Lineage = if (parent) |*held| &held.state else null;
    const prefix: u64 = if (start) |known| known.steps.len else 0;
    const total = std.math.add(u64, prefix, proposal.steps.len) catch return error.RelationLimit;
    if (total > policy.steps) return error.RelationLimit;
    const base = if (start) |known| known.fold.before else exported.value.selected.module;
    const initial = if (start) |known| known.mapping else initialMapping(exported);
    const mapping = try transport(storage, initial, base, proposal.steps);
    const terminal = if (proposal.steps.len == 0)
        base
    else
        proposal.steps[proposal.steps.len - 1].successor;
    const evidence: Evidence = .{
        .root = if (start) |known| known.root else try ancestor.encode(storage),
        .guest = try data.program_image.encodeAlloc(storage, guest.image()),
        .prefix = if (start) |known| known.steps.len else 0,
        .steps = proposal.steps,
        .selected = if (data.record.equal(source.ast.Module, terminal, proposal.selected))
            null
        else
            proposal.selected,
        .interfaces = proposal.interfaces orelse mapping.interfaces,
        .recovery = undefined,
    };
    const bundle = try buildBundle(storage, exported, .{
        .parent = ancestor.identity,
        .start = start,
        .base = base,
        .specialization = mapping.specialization,
    }, proposal.selected, evidence, options);
    const bytes = try artifact.encode(a, bundle);
    errdefer a.free(bytes);
    var admitted = try artifact.Admitted.init(storage, bytes, artifact.digest(bytes));
    admitted.deinit();
    return bytes;
}

pub fn deriveRecord(
    a: std.mem.Allocator,
    ancestor: *const artifact.Admitted,
    guest: *const data.program_image.Admitted,
    proposal: RecordProposal,
    options: Options,
) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    const steps = try storage.alloc(relation.Step, proposal.steps.len);
    for (proposal.steps, steps) |record, *step| {
        var remaining = decodeBudget(options.work);
        step.* = try relation.decodeRecordStep(storage, record, &remaining);
    }
    return derive(a, ancestor, guest, .{
        .selected = proposal.selected,
        .steps = steps,
        .interfaces = proposal.interfaces,
    }, options);
}

fn validateGuestScope(ancestor: ?artifact.Digest, successor: ?artifact.Digest) !void {
    if (ancestor) |expected| {
        const actual = successor orelse return error.GuestIdentityMismatch;
        if (!std.mem.eql(u8, &expected, &actual)) return error.GuestIdentityMismatch;
    }
}

fn validateIdentity(
    candidate: *const artifact.Admitted,
    root: *const compiler.CheckedRoot,
    stored: StoredEvidence,
    guest: *const data.program_image.Admitted,
) !void {
    const selected = stored.selected;
    const bundle = candidate.content.value;
    const lineage = bundle.lineage orelse return error.InvalidRealization;
    if (!std.mem.eql(u8, bundle.manifest.contract, artifact.derived_identity) or
        !std.mem.eql(u8, &lineage.root, &root.identity) or
        !std.mem.eql(u8, &lineage.generic_source, &root.value.generic.digest) or
        !std.mem.eql(u8, &lineage.selected_source, &(try compiler.sourceModule(selected)).digest) or
        !std.mem.eql(u8, &bundle.manifest.source, &root.value.emitter) or
        !std.meta.eql(bundle.hooks, root.hooks) or
        stored.prefix > stored.steps.len or
        std.mem.eql(u8, &lineage.parent, &candidate.identity))
        return error.InvalidAncestor;
    if (bundle.guest == null or !std.mem.eql(u8, &bundle.guest.?, &guest.identity()))
        return error.GuestIdentityMismatch;
    try validateGuestScope(root.guest, guest.identity());
}

fn validateHelpers(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    module: source.ast.Module,
    entries: [4]Id,
) !void {
    for (entries, candidate.helpers) |entry, helper| {
        var selected = module;
        selected.entry = entry;
        var lowered = try source.lower(a, selected);
        defer lowered.deinit();
        if (!data.record.equal(data.program_image.Image, lowered.image(), helper.image()))
            return error.InvalidRecovery;
    }
}

fn validateMaps(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    stored: StoredEvidence,
    mapping: Mapping,
) ![]const source.RecoveryBinding {
    const bundle = candidate.content.value;
    const lineage = bundle.lineage orelse return error.InvalidRealization;
    if (!data.record.equal(Interfaces, mapping.interfaces, stored.interfaces) or
        !std.meta.eql(bundle.recovery.layout, mapping.interfaces.layout) or
        lineage.input != mapping.interfaces.input or
        !data.record.equal(?artifact.Digest, bundle.specialization, mapping.specialization))
        return error.InvalidRecovery;
    return validateCorrespondence(
        a,
        candidate,
        stored.selected,
        stored.recovery,
        mapping.interfaces,
    );
}

pub fn validateCorrespondence(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    selected: source.ast.Module,
    recovery: RecoveryEvidence,
    interfaces: Interfaces,
) ![]const source.RecoveryBinding {
    const bundle = candidate.content.value;
    if (candidate.program.image().hints.len != 0) return error.InvalidCorrespondence;
    const parameters = try source.recovery.parameters(
        a,
        selected,
        candidate.program.program(),
        recovery,
    );
    const anchors = try compiler.anchorsForRoles(a, interfaces.roles, selected, parameters);
    const branch_returns = try finalFunctions(a, interfaces.entries.branch_returns, parameters);
    const templates = try finalFunctions(a, interfaces.entries.templates, parameters);
    if (!data.record.equal([]const artifact.Anchor, anchors, bundle.recovery.anchors) or
        !std.mem.eql(Id, branch_returns, bundle.branch_returns) or
        !std.mem.eql(Id, templates, bundle.template_entries)) return error.InvalidRecovery;
    try validateHelpers(a, candidate, selected, interfaces.helpers);
    return parameters;
}

const Decoded = struct {
    stored: StoredEvidence,
    fresh: []const relation.Step,
    terminal: []const u8,
    parent: ?*const Lineage,
};

const Prefix = struct { bundle: *const artifact.Bundle, parent: *const Lineage };

fn decodeBudget(work: u64) usize {
    return std.math.cast(usize, work) orelse std.math.maxInt(usize);
}

fn decodeLineage(
    a: std.mem.Allocator,
    bytes: []const u8,
    prefix: ?Prefix,
    policy: ValidationPolicy,
    costs: ?*UnitCosts,
) !Decoded {
    const work = decodeBudget(policy.work);
    if (bytes.len > work) return error.RelationLimit;
    var left = work;
    var reader: data.wire.Reader = .{ .input = bytes };
    const stored = try data.record.readBounded(StoredEvidence, &reader, a, &left);
    try reader.finish();
    if (stored.steps.len > policy.steps) return error.RelationLimit;
    if (costs) |units| {
        units.evidence_bytes = bytes.len;
        units.envelope = work - left;
        units.steps = try a.alloc(StepCost, stored.steps.len);
    }
    var parent: ?*const Lineage = null;
    if (prefix) |known| {
        if (extends(known.bundle.*, stored, known.parent)) {
            parent = known.parent;
        } else {
            noteResumption(policy, false);
        }
    }
    const steps = try a.alloc(relation.Step, stored.steps.len);
    const terminal = try moduleBytes(a, stored.selected);
    var successor: []const u8 = terminal;
    var index = steps.len;
    while (index != 0) {
        index -= 1;
        left = work;
        const record = stored.steps[index];
        successor = try restoreDelta(a, successor, record.successor, &left);
        if (parent) |known| {
            if (index + 1 == known.steps.len) {
                if (std.mem.eql(u8, successor, known.terminal)) break;
                noteResumption(policy, false);
                parent = null;
            }
        }
        steps[index] = try decodeStep(a, successor, record.rule, &left);
        if (costs) |units| units.steps[index].decode = work - left;
    }
    const shared = if (parent) |known| known.steps.len else 0;
    return .{ .stored = stored, .fresh = steps[shared..], .terminal = terminal, .parent = parent };
}

fn extends(bundle: artifact.Bundle, stored: StoredEvidence, parent: *const Lineage) bool {
    const lineage = bundle.lineage orelse return false;
    const shared = parent.steps.len;
    if (stored.steps.len < shared or
        !std.mem.eql(u8, &lineage.root, &parent.root_identity) or
        !std.mem.eql(u8, stored.root, parent.root)) return false;
    if (parent.guest) |known| {
        const guest = bundle.guest orelse return false;
        if (!std.mem.eql(u8, &known, &guest)) return false;
    }
    for (stored.steps[0..shared], parent.steps, 0..) |mine, theirs, index| {
        if (!data.record.equal(relation.RecordRule, mine.rule, theirs.rule)) return false;
        if (index + 1 < shared and !data.record.equal(Delta, mine.successor, theirs.successor))
            return false;
    }
    return true;
}

fn decodeStep(
    a: std.mem.Allocator,
    restored: []const u8,
    rule: relation.RecordRule,
    left: *usize,
) !relation.Step {
    var reader: data.wire.Reader = .{ .input = restored };
    const module = try data.record.readBounded(source.ast.Module, &reader, a, left);
    try reader.finish();
    return retainDecodedStep(a, module, rule, left);
}

const Checked = struct { held: Held, resumed: bool };

fn checkLineage(
    arena: *Arena,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
    parent: ?*const Lineage,
    given: ?*const compiler.CheckedRoot,
) !Checked {
    const scratch = arena.allocator();
    const bundle = &candidate.content.value;
    const prefix: ?Prefix = if (parent) |known| .{ .bundle = bundle, .parent = known } else null;
    const decoded = try decodeLineage(scratch, bundle.evidence, prefix, policy, null);
    var leased = if (given == null)
        try rootOf(arena, candidate, decoded.stored.root, policy)
    else
        null;
    errdefer if (leased) |*held| held.release();
    const root = given orelse leased.?.root();
    const held: Held = .{
        .state = try checkDecoded(arena, candidate, root, decoded, policy, null),
        .root = leased,
        .lease = null,
    };
    if (policy.lineages) |table| table.keep(candidate.identity, policy, &held);
    const resumed = decoded.parent != null;
    if (resumed) noteResumption(policy, true);
    return .{ .held = held, .resumed = resumed };
}

fn rootPolicy(a: std.mem.Allocator, initial: Mapping, policy: ValidationPolicy) !relation.Policy {
    return .{
        .work = policy.work,
        .private_schemas = try a.dupe(Id, &initial.private_schemas),
        .fixed_schemas = try a.dupe(Id, &initial.fixed_schemas),
        .protected_functions = try protectedFunctions(a, initial.interfaces),
    };
}

const RecycledArena = struct {
    arena: Arena,
    journal: Journal = .{},

    const Allocator = std.mem.Allocator;
    const is_test = @import("builtin").is_test;

    const Journal = if (@import("builtin").is_test) struct {
        const Allocation = struct { bytes: []u8, recorded_prefix: usize = 0 };
        const Alignment = std.mem.Alignment;
        const metadata = std.heap.page_allocator;
        slices: std.ArrayList(Allocation) = .empty,

        fn allocator(owner: *RecycledArena) Allocator {
            return .{ .ptr = owner, .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            } };
        }

        fn poison(self: *@This()) void {
            for (self.slices.items) |slice| @memset(slice.bytes[slice.recorded_prefix..], 0xaa);
            self.slices.clearRetainingCapacity();
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
            const owner: *RecycledArena = @ptrCast(@alignCast(ctx));
            const slices = &owner.journal.slices;
            slices.ensureUnusedCapacity(metadata, 1) catch return null;
            const ptr = owner.arena.allocator().rawAlloc(len, alignment, ra) orelse return null;
            slices.appendAssumeCapacity(.{ .bytes = ptr[0..len] });
            return ptr;
        }

        fn resize(ctx: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) bool {
            return remap(ctx, bytes, alignment, len, ra) != null;
        }

        fn remap(
            ctx: *anyopaque,
            bytes: []u8,
            alignment: Alignment,
            len: usize,
            ra: usize,
        ) ?[*]u8 {
            const owner: *RecycledArena = @ptrCast(@alignCast(ctx));
            const slices = &owner.journal.slices;
            slices.ensureUnusedCapacity(metadata, 1) catch return null;
            if (!owner.arena.allocator().rawResize(bytes, alignment, len, ra)) return null;
            slices.appendAssumeCapacity(.{
                .bytes = bytes.ptr[0..len],
                .recorded_prefix = @min(bytes.len, len),
            });
            return bytes.ptr;
        }

        fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
            const owner: *RecycledArena = @ptrCast(@alignCast(ctx));
            owner.arena.allocator().rawFree(bytes, alignment, ra);
        }
    } else struct {};

    fn init(backing: Allocator) RecycledArena {
        return .{ .arena = Arena.init(backing) };
    }

    fn allocator(self: *RecycledArena) Allocator {
        return if (is_test) Journal.allocator(self) else self.arena.allocator();
    }

    fn recycle(self: *RecycledArena) void {
        if (is_test) self.journal.poison();
        _ = self.arena.reset(.retain_capacity);
    }

    fn deinit(self: *RecycledArena) void {
        if (is_test) {
            self.journal.poison();
            self.journal.slices.deinit(Journal.metadata);
        }
        self.arena.deinit();
    }
};

fn checkDecoded(
    arena: *Arena,
    candidate: *const artifact.Admitted,
    root: *const compiler.CheckedRoot,
    decoded: Decoded,
    policy: ValidationPolicy,
    costs: ?*UnitCosts,
) !Lineage {
    const scratch = arena.allocator();
    const stored = decoded.stored;
    const parent = decoded.parent;
    const guest = try data.program_image.Admitted.decode(scratch, stored.guest);
    defer guest.deinit();
    try validateIdentity(candidate, root, stored, guest);
    const initial = initialMapping(root);
    var scope: Scope = if (parent) |known| known.scope else .{
        .program = initial.fixed_schemas[0],
        .input = initial.interfaces.input,
    };
    const original = root.value.selected.module;
    const base = if (parent) |known| known.fold.before else original;
    const scopes = try staticScopes(scratch, root, initial, guest, base, &scope, decoded.fresh);
    var temporary = RecycledArena.init(arena.child_allocator);
    defer temporary.deinit();
    const step_storage = temporary.allocator();
    var fold = if (parent) |known| known.fold else try relation.Fold.begin(
        step_storage,
        scratch,
        original,
        try rootPolicy(scratch, initial, policy),
    );
    temporary.recycle();
    fold.policy.static_scopes = try std.mem.concat(scratch, relation.StaticScope, &.{
        fold.policy.static_scopes,
        scopes,
    });
    var catalogs: [2]RecycledArena = @splat(RecycledArena.init(arena.child_allocator));
    defer for (&catalogs) |*catalog| catalog.deinit();
    const shared = stored.steps.len - decoded.fresh.len;
    for (decoded.fresh, 0..) |step, index| {
        const catalog = if (index + 1 == decoded.fresh.len) scratch else recycled: {
            const next = &catalogs[index % catalogs.len];
            next.recycle();
            break :recycled next.allocator();
        };
        const spent = try fold.advanceWithin(step_storage, .{
            .step = step_storage,
            .catalog = catalog,
            .policy = scratch,
        }, step);
        temporary.recycle();
        if (costs) |units| units.steps[shared + index].fold = spent;
    }
    try fold.finish(stored.selected);
    const start = if (parent) |known| known.mapping else initial;
    const mapping = try transport(scratch, start, base, decoded.fresh);
    return .{
        .root_identity = candidate.content.value.lineage.?.root,
        .root = stored.root,
        .guest = candidate.content.value.guest,
        .prefix = stored.prefix,
        .steps = stored.steps,
        .terminal = decoded.terminal,
        .fold = fold,
        .mapping = mapping,
        .scope = scope,
        .parameters = try validateMaps(scratch, candidate, stored, mapping),
    };
}

pub const Held = struct {
    lease: ?lineage_checks.Lease,
    root: ?root_exports.Lease,
    state: Lineage,

    pub fn release(self: *Held) void {
        if (self.root) |*root| root.release();
        if (self.lease) |*lease| lease.release();
        self.* = undefined;
    }

    fn rootLease(
        self: *Held,
        arena: *Arena,
        carrier: *const artifact.Admitted,
        policy: ValidationPolicy,
    ) !root_exports.Lease {
        if (self.root) |root| {
            self.root = null;
            return root;
        }
        return rootOf(arena, carrier, self.state.root, policy);
    }
};

fn lineageOf(
    arena: *Arena,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
    given: ?*const compiler.CheckedRoot,
) !Held {
    const lineage = candidate.content.value.lineage orelse return error.InvalidRealization;
    if (policy.lineages) |table| {
        if (table.find(candidate.identity, policy)) |held| {
            return .{ .lease = held, .root = null, .state = held.state().* };
        }
    }
    var parent = if (policy.lineages) |table| table.find(lineage.parent, policy) else null;
    errdefer if (parent) |*held| held.release();
    const prefix = if (parent) |*held| held.state() else null;
    var checked = try checkLineage(arena, candidate, policy, prefix, given);
    if (checked.resumed) {
        checked.held.lease = parent;
    } else if (parent) |*held| held.release();
    return checked.held;
}

fn noteResumption(policy: ValidationPolicy, resumed: bool) void {
    const table = policy.lineages orelse return;
    table.note(resumed);
}

pub const StepCost = struct { decode: u64, fold: u64 };
pub const UnitCosts = struct { evidence_bytes: u64, envelope: u64, begin: u64, steps: []StepCost };

pub fn unitCosts(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
) !UnitCosts {
    var arena = Arena.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var costs: UnitCosts = undefined;
    const bytes = candidate.content.value.evidence;
    const decoded = try decodeLineage(scratch, bytes, null, policy, &costs);
    var lease = try rootOf(&arena, candidate, decoded.stored.root, policy);
    defer lease.release();
    const root = lease.root();
    _ = try checkDecoded(&arena, candidate, root, decoded, policy, &costs);
    costs.begin = try beginCost(a, root.value.selected.module, policy.work);
    costs.steps = try a.dupe(StepCost, costs.steps);
    return costs;
}

fn beginCost(a: std.mem.Allocator, module: source.ast.Module, work: u64) !u64 {
    var low: u64 = 0;
    var high = work;
    while (low < high) {
        const mid = low + (high - low) / 2;
        var trial = Arena.init(a);
        defer trial.deinit();
        if (relation.Fold.begin(a, trial.allocator(), module, .{ .work = mid })) |_| {
            high = mid;
        } else |err| {
            if (err != error.RelationLimit) return err;
            low = mid + 1;
        }
    }
    return low;
}

pub fn validate(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
) !void {
    if (candidate.content.value.evidence.len > policy.work) return error.RelationLimit;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var held = try lineageOf(&arena, candidate, policy, null);
    held.release();
}

pub fn approvedRootIdentity(candidate: *const artifact.Admitted) artifact.Digest {
    return if (candidate.content.value.lineage) |lineage| lineage.root else candidate.identity;
}

pub fn validateAgainst(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    ancestor: *const artifact.Admitted,
) !void {
    return validateAgainstWithPolicy(a, candidate, ancestor, .{});
}

pub fn validateAgainstWithPolicy(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    ancestor: *const artifact.Admitted,
    policy: ValidationPolicy,
) !void {
    const lineage = candidate.content.value.lineage orelse {
        if (!std.mem.eql(u8, &candidate.identity, &ancestor.identity)) return error.InvalidAncestor;
        return compiler.validateWithPolicy(a, candidate, policy);
    };
    if (!std.mem.eql(u8, &lineage.parent, &ancestor.identity) or
        !std.mem.eql(u8, &lineage.root, &approvedRootIdentity(ancestor)))
        return error.InvalidAncestor;
    try validateGuestScope(ancestor.content.value.guest, candidate.content.value.guest);
    if (ancestor.content.value.lineage == null) {
        try compiler.validateWithPolicy(a, ancestor, policy);
        return admitChild(a, candidate, null, policy);
    }
    try policy.checkCompiler(ancestor.content.value.manifest);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var parent = try lineageOf(&arena, ancestor, policy, null);
    defer parent.release();
    return admitChild(a, candidate, &parent.state, policy);
}

fn admitChild(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    parent: ?*const Lineage,
    policy: ValidationPolicy,
) !void {
    if (candidate.content.value.evidence.len > policy.work) return error.RelationLimit;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var checked = try checkLineage(&arena, candidate, policy, parent, null);
    defer checked.held.release();
    if (parent != null and !checked.resumed) return error.InvalidAncestor;
    if (checked.held.state.prefix != if (parent) |known| known.steps.len else 0)
        return error.InvalidAncestor;
}

pub fn exportHelpers(
    module: source.ast.Module,
    entries: [4]Id,
    candidate: *const artifact.Admitted,
) ![4]compiler.SourceHelper {
    var helpers: [4]compiler.SourceHelper = undefined;
    for (entries, 0..) |entry, i| {
        var helper = module;
        helper.entry = entry;
        helpers[i] = .{
            .role = @fromBackingInt(@intCast(i)),
            .source = try compiler.sourceModule(helper),
            .image = candidate.helpers[i].identity(),
        };
    }
    return helpers;
}

pub fn exportSource(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
) !compiler.ExportedSource {
    var temporary = std.heap.ArenaAllocator.init(a);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    const decoded = try decodeEvidenceWithPolicy(scratch, candidate.content.value.evidence, policy);
    return exportCandidate(a, &temporary, candidate, decoded, policy);
}

pub fn exportedSource(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
) !compiler.SourceBundle {
    var temporary = std.heap.ArenaAllocator.init(a);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    const decoded = try decodeEvidenceWithPolicy(scratch, candidate.content.value.evidence, policy);
    const lineage = candidate.content.value.lineage orelse return error.InvalidRealization;
    var leased = root_exports.carried(policy, lineage.root, decoded.root, .deciding) orelse
        return (try exportCandidate(a, &temporary, candidate, decoded, policy)).value;
    defer leased.release();
    var root = leased.root().*;
    root.value = try root_exports.copy(a, root.value);
    const retained = try artifact.Admitted.init(a, try candidate.encode(a), candidate.identity);
    return (try describe(a, &temporary, &root, &retained, policy)).value;
}

fn exportCandidate(
    a: std.mem.Allocator,
    temporary: *Arena,
    candidate: *const artifact.Admitted,
    decoded: Evidence,
    policy: ValidationPolicy,
) !compiler.ExportedSource {
    var root = try rootArtifact(temporary.allocator(), candidate, decoded.root);
    defer root.deinit();
    var exported = try compiler.exportRoot(a, &root, policy);
    errdefer exported.deinit();
    const storage = exported.arena.allocator();
    exported.derived = try artifact.Admitted.init(
        storage,
        try candidate.encode(storage),
        candidate.identity,
    );
    const checked = exported.checked();
    const described = try describe(storage, temporary, &checked, &exported.derived.?, policy);
    exported.value = described.value;
    exported.schemas = described.schemas;
    return exported;
}

const Described = struct { value: compiler.SourceBundle, schemas: compiler.InterfaceSchemas };

fn describe(
    storage: std.mem.Allocator,
    temporary: *Arena,
    root: *const compiler.CheckedRoot,
    retained: *const artifact.Admitted,
    policy: ValidationPolicy,
) !Described {
    const evidence = try decodeEvidenceWithPolicy(storage, retained.content.value.evidence, policy);
    var validated = try lineageOf(temporary, retained, policy, root);
    defer validated.release();
    const original = root.value.selected.module;
    const selected = selectedModule(evidence, original);
    const mapping = try transport(storage, initialMapping(root), original, evidence.steps);
    const bundle = retained.content.value;
    var value = root.value;
    value.realization = retained.identity;
    value.image = bundle.manifest.image;
    value.guest = bundle.guest;
    value.bridge = bundle.manifest.bridge;
    value.selected = try compiler.sourceModule(selected);
    value.helpers = try exportHelpers(selected, mapping.interfaces.helpers, retained);
    value.selected_entries = mapping.interfaces.entries;
    value.selected_roles = mapping.interfaces.roles;
    value.parameters = try storage.dupe(source.RecoveryBinding, validated.state.parameters);
    value.anchors = bundle.recovery.anchors;
    value.branch_returns = bundle.branch_returns;
    value.template_entries = bundle.template_entries;
    value.construction = evidence;
    value.lineage = bundle.lineage;
    return .{
        .value = value,
        .schemas = .{
            .private = validated.state.mapping.private_schemas,
            .fixed = validated.state.mapping.fixed_schemas,
        },
    };
}
