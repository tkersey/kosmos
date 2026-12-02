const std = @import("std");
const assert = std.debug.assert;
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
pub const Charge = struct { restore: usize, read: usize, rule: usize };
pub const Lineage = struct {
    root_identity: artifact.Digest,
    root: []const u8,
    guest: ?artifact.Digest,
    prefix: u64,
    steps: []const StoredStep,
    charges: []const Charge,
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
    var remaining = std.math.cast(usize, policy.work) orelse std.math.maxInt(usize);
    if (bytes.len > remaining) return error.RelationLimit;
    var reader: data.wire.Reader = .{ .input = bytes };
    const stored = try data.record.readBounded(StoredEvidence, &reader, a, &remaining);
    try reader.finish();
    const steps = try a.alloc(relation.Step, stored.steps.len);
    const initial = try moduleBytes(a, stored.selected);
    defer a.free(initial);
    var successor: []const u8 = initial;
    var index = steps.len;
    while (index != 0) {
        index -= 1;
        const record = stored.steps[index];
        const restored = try restoreDelta(a, successor, record.successor, &remaining);
        errdefer a.free(restored);
        var module_reader: data.wire.Reader = .{ .input = restored };
        const module = try data.record.readBounded(
            source.ast.Module,
            &module_reader,
            a,
            &remaining,
        );
        try module_reader.finish();
        steps[index] = try retainDecodedStep(a, module, record.rule, &remaining);
        successor = restored;
    }
    return .{
        .root = stored.root,
        .guest = stored.guest,
        .prefix = stored.prefix,
        .steps = steps,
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
    scratch: std.mem.Allocator,
    carrier: *const artifact.Admitted,
    bytes: []const u8,
    policy: ValidationPolicy,
) !root_exports.Lease {
    const lineage = carrier.content.value.lineage orelse return error.InvalidRealization;
    if (root_exports.carried(policy, lineage.root, bytes, .probing)) |shared| return shared;
    var root = try rootArtifact(scratch, carrier, bytes);
    defer root.deinit();
    return root_exports.lease(scratch, &root, policy);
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
        try lineageOf(storage, ancestor, policy, null)
    else
        null;
    defer if (parent) |*held| held.release();
    var leased = if (parent) |*held|
        try held.rootLease(storage, ancestor, policy)
    else
        try root_exports.lease(storage, ancestor, policy);
    defer leased.release();
    const exported = leased.root();
    try validateGuestScope(ancestor.content.value.guest, guest.identity());
    const start: ?*const Lineage = if (parent) |*held| &held.state else null;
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
    var remaining = std.math.cast(usize, options.work) orelse std.math.maxInt(usize);
    const steps = try storage.alloc(relation.Step, proposal.steps.len);
    for (proposal.steps, steps) |record, *step| {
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
    charges: []const Charge,
    terminal: []const u8,
};

fn decodeLineage(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    parent: ?*const Lineage,
    policy: ValidationPolicy,
) !?Decoded {
    const bundle = candidate.content.value;
    var remaining = std.math.cast(usize, policy.work) orelse std.math.maxInt(usize);
    if (bundle.evidence.len > remaining) return error.RelationLimit;
    var reader: data.wire.Reader = .{ .input = bundle.evidence };
    const stored = try data.record.readBounded(StoredEvidence, &reader, a, &remaining);
    try reader.finish();
    if (parent) |known| if (!extends(bundle, stored, known)) return null;
    const budget = remaining;
    const shared = if (parent) |known| known.steps.len else 0;
    const charges = try a.alloc(Charge, stored.steps.len);
    const fresh = try a.alloc(relation.Step, stored.steps.len - shared);
    const terminal = try moduleBytes(a, stored.selected);
    var successor: []const u8 = terminal;
    var index = stored.steps.len;
    while (index > shared) {
        index -= 1;
        const step = try decodeStep(a, successor, stored.steps[index], &remaining, &charges[index]);
        fresh[index - shared] = step.decoded;
        successor = step.bytes;
    }
    if (parent) |known| {
        if (!try replayPrefix(a, successor, stored.steps, known, charges, &remaining)) return null;
    }
    assert(budget - remaining == chargeTotal(charges));
    return .{ .stored = stored, .fresh = fresh, .charges = charges, .terminal = terminal };
}

fn chargeTotal(charges: []const Charge) usize {
    var total: usize = 0;
    for (charges) |charge| total += charge.restore + charge.read + charge.rule;
    return total;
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

const Restored = struct { bytes: []const u8, decoded: relation.Step };

fn decodeStep(
    a: std.mem.Allocator,
    successor: []const u8,
    record: StoredStep,
    remaining: *usize,
    charge: *Charge,
) !Restored {
    var left = remaining.*;
    const restored = try restoreDelta(a, successor, record.successor, remaining);
    charge.restore = left - remaining.*;
    left = remaining.*;
    var reader: data.wire.Reader = .{ .input = restored };
    const module = try data.record.readBounded(source.ast.Module, &reader, a, remaining);
    try reader.finish();
    charge.read = left - remaining.*;
    left = remaining.*;
    const step = try retainDecodedStep(a, module, record.rule, remaining);
    charge.rule = left - remaining.*;
    return .{ .bytes = restored, .decoded = step };
}

fn replayPrefix(
    a: std.mem.Allocator,
    successor: []const u8,
    steps: []const StoredStep,
    parent: *const Lineage,
    charges: []Charge,
    remaining: *usize,
) !bool {
    const shared = parent.steps.len;
    if (shared == 0) return true;
    const last = shared - 1;
    const restored = try restoreDelta(a, successor, steps[last].successor, remaining);
    if (!std.mem.eql(u8, restored, parent.terminal)) return false;
    assert(restored.len == parent.charges[last].restore);
    try spendDecoded(parent.charges[last].read, remaining);
    try spendDecoded(parent.charges[last].rule, remaining);
    charges[last] = parent.charges[last];
    var index = last;
    while (index != 0) {
        index -= 1;
        const charge = parent.charges[index];
        if (charge.restore > remaining.*) return error.RelationLimit;
        remaining.* -= charge.restore;
        try spendDecoded(charge.read, remaining);
        try spendDecoded(charge.rule, remaining);
        charges[index] = charge;
    }
    return true;
}

fn spendDecoded(bytes: usize, remaining: *usize) !void {
    if (bytes > remaining.*) return error.Capacity;
    remaining.* -= bytes;
}

const Checked = struct { state: Lineage, root: ?root_exports.Lease };

fn checkLineage(
    scratch: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
    parent: ?*const Lineage,
    given: ?*const compiler.CheckedRoot,
) !?Checked {
    const decoded = try decodeLineage(scratch, candidate, parent, policy) orelse return null;
    var leased = if (given == null)
        try rootOf(scratch, candidate, decoded.stored.root, policy)
    else
        null;
    errdefer if (leased) |*held| held.release();
    const root = given orelse leased.?.root();
    const state = try checkDecoded(scratch, candidate, root, decoded, parent, policy);
    return .{ .state = state, .root = leased };
}

fn rootPolicy(a: std.mem.Allocator, initial: Mapping, policy: ValidationPolicy) !relation.Policy {
    return .{
        .work = policy.work,
        .private_schemas = try a.dupe(Id, &initial.private_schemas),
        .fixed_schemas = try a.dupe(Id, &initial.fixed_schemas),
        .protected_functions = try protectedFunctions(a, initial.interfaces),
    };
}

fn checkDecoded(
    scratch: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    root: *const compiler.CheckedRoot,
    decoded: Decoded,
    parent: ?*const Lineage,
    policy: ValidationPolicy,
) !Lineage {
    const stored = decoded.stored;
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
    var fold = if (parent) |known| known.fold else try relation.Fold.begin(
        scratch,
        scratch,
        original,
        try rootPolicy(scratch, initial, policy),
    );
    fold.policy.static_scopes = try std.mem.concat(scratch, relation.StaticScope, &.{
        fold.policy.static_scopes,
        scopes,
    });
    for (decoded.fresh) |step| try fold.advance(scratch, scratch, step);
    try fold.finish(stored.selected);
    const start = if (parent) |known| known.mapping else initial;
    const mapping = try transport(scratch, start, base, decoded.fresh);
    return .{
        .root_identity = candidate.content.value.lineage.?.root,
        .root = stored.root,
        .guest = candidate.content.value.guest,
        .prefix = stored.prefix,
        .steps = stored.steps,
        .charges = decoded.charges,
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
        scratch: std.mem.Allocator,
        carrier: *const artifact.Admitted,
        policy: ValidationPolicy,
    ) !root_exports.Lease {
        if (self.root) |root| {
            self.root = null;
            return root;
        }
        return rootOf(scratch, carrier, self.state.root, policy);
    }
};

fn lineageOf(
    scratch: std.mem.Allocator,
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
    const resumed = if (parent) |*held|
        try checkLineage(scratch, candidate, policy, held.state(), given)
    else
        null;
    if (parent != null) noteResumption(policy, resumed != null);
    if (resumed == null) if (parent) |*held| {
        held.release();
        parent = null;
    };
    const result = resumed orelse (try checkLineage(scratch, candidate, policy, null, given)).?;
    if (policy.lineages) |table| table.keep(candidate.identity, policy, &result.state);
    return .{ .lease = parent, .root = result.root, .state = result.state };
}

fn noteResumption(policy: ValidationPolicy, resumed: bool) void {
    const table = policy.lineages orelse return;
    table.note(resumed);
}

pub fn evidenceCharge(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
) !usize {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const decoded = (try decodeLineage(arena.allocator(), candidate, null, policy)).?;
    const total = chargeTotal(decoded.charges);
    var reader: data.wire.Reader = .{ .input = candidate.content.value.evidence };
    var remaining: usize = std.math.maxInt(usize);
    _ = try data.record.readBounded(StoredEvidence, &reader, arena.allocator(), &remaining);
    return total + (std.math.maxInt(usize) - remaining);
}

pub fn validate(
    a: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    policy: ValidationPolicy,
) !void {
    if (candidate.content.value.evidence.len > policy.work) return error.RelationLimit;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var held = try lineageOf(arena.allocator(), candidate, policy, null);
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
    var parent = try lineageOf(arena.allocator(), ancestor, policy, null);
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
    const scratch = arena.allocator();
    var resumed = if (parent) |known|
        try checkLineage(scratch, candidate, policy, known, null)
    else
        null;
    if (parent != null) noteResumption(policy, resumed != null);
    if (resumed) |*result| if (result.root) |*root| root.release();
    if (resumed == null) {
        var full = (try checkLineage(scratch, candidate, policy, null, null)).?;
        if (full.root) |*root| root.release();
        if (parent != null or full.state.prefix != 0) return error.InvalidAncestor;
        resumed = full;
    }
    const state = resumed.?.state;
    if (state.prefix != if (parent) |known| known.steps.len else 0) return error.InvalidAncestor;
    if (policy.lineages) |table| table.keep(candidate.identity, policy, &state);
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
    return exportCandidate(a, scratch, candidate, decoded, policy);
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
        return (try exportCandidate(a, scratch, candidate, decoded, policy)).value;
    defer leased.release();
    var root = leased.root().*;
    root.value = try root_exports.copy(a, root.value);
    const retained = try artifact.Admitted.init(a, try candidate.encode(a), candidate.identity);
    return (try describe(a, scratch, &root, &retained, policy)).value;
}

fn exportCandidate(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    candidate: *const artifact.Admitted,
    decoded: Evidence,
    policy: ValidationPolicy,
) !compiler.ExportedSource {
    var root = try rootArtifact(scratch, candidate, decoded.root);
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
    const described = try describe(storage, scratch, &checked, &exported.derived.?, policy);
    exported.value = described.value;
    exported.schemas = described.schemas;
    return exported;
}

const Described = struct { value: compiler.SourceBundle, schemas: compiler.InterfaceSchemas };

fn describe(
    storage: std.mem.Allocator,
    scratch: std.mem.Allocator,
    root: *const compiler.CheckedRoot,
    retained: *const artifact.Admitted,
    policy: ValidationPolicy,
) !Described {
    const evidence = try decodeEvidenceWithPolicy(storage, retained.content.value.evidence, policy);
    var validated = try lineageOf(scratch, retained, policy, root);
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
