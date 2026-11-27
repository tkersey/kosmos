const std = @import("std");
const runtime = @import("../runtime_sources.zig");
const old = @import("horos");
const current = @import("horos_recovery");
const artifact = runtime.artifact;
const trusted = runtime.trusted;
const tenure = runtime.tenure;
const backend = @import("recovery_backend.zig");
const legacy = runtime.compiler;
const roles = @import("recovery_roles.zig");
const records = @import("recovery_records.zig");
const opt = current.source.recovery_optimization;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;

pub const RecoverySourceBundle = struct {
    realization: artifact.Digest,
    image: artifact.Digest,
    emitter: artifact.Digest,
    guest: ?artifact.Digest,
    requirements: artifact.Requirements,
    bridge: old.data.program.Effect,
    generic: legacy.SourceModule,
    selected: legacy.SourceModule,
    helpers: [4]legacy.SourceHelper,
    generic_entries: legacy.SourceEntries,
    selected_entries: legacy.SourceEntries,
    generic_roles: [9]legacy.SourceRole,
    selected_roles: []const legacy.SourceRole,
    generic_pure_entries: [6]legacy.PureEntry,
    parameters: []const old.source.RecoveryBinding,
    anchors: []const artifact.Anchor,
    branch_returns: []const u64,
    template_entries: []const u64,
    evidence: struct {
        recovery: opt.Evidence,
        derivation: ?legacy.Derivation,
    },
};

pub const ExportedRecoverySource = struct {
    arena: Arena,
    value: RecoverySourceBundle,
    retained: trusted.Retained,
    definition: legacy.SourceDefinition,
    transport: opt.Decoded,
    tenure: tenure.Tenure,

    pub fn deinit(self: *ExportedRecoverySource) void {
        if (!self.tenure.release()) return;
        self.transport.deinit();
        self.definition.deinit();
        trusted.release(&self.retained);
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn exportRecoverySource(
    a: Allocator,
    candidate: *const trusted.Artifact,
) !ExportedRecoverySource {
    var retained = try backend.independentCopy(a, try trusted.view(candidate));
    errdefer trusted.release(&retained);
    const view = try trusted.kept(&retained);
    const bundle = view.bundle();
    var definition = try legacy.SourceDefinition.init(a, bundle.guest != null, bundle.hooks);
    errdefer definition.deinit();
    var inputs = try backend.Inputs.init(a, &definition);
    defer inputs.arena.deinit();
    var remaining = backend.limits.source_work;
    var validated = try backend.validateDefined(a, &remaining, view, &definition, &inputs);
    defer a.free(validated.parameters);
    errdefer validated.proof.deinit();
    const parts = try records.evidenceParts(
        bundle.evidence,
        bundle.guest != null,
        backend.limits,
    );
    var physical = backend.limits.lowering_bytes;
    var cap: current.data.AllocationBudget =
        .{ .parent = a, .remaining = &physical, .accounting = .live };
    var arena = Arena.init(cap.allocator());
    errdefer arena.deinit();
    var export_work = backend.limits.source_work;
    const value = sourceBundle(
        arena.allocator(),
        view,
        &definition,
        inputs.roots,
        validated.parameters,
        parts.derivation,
        validated.proof.evidence,
        &export_work,
    ) catch |err| {
        if (err == error.OutOfMemory and cap.exhausted) return error.Capacity;
        return err;
    };
    arena.child_allocator = a;
    return .{
        .arena = arena,
        .value = value,
        .retained = retained,
        .definition = definition,
        .transport = validated.proof,
        .tenure = .issue(),
    };
}

fn sourceBundle(
    storage: Allocator,
    retained: trusted.View,
    definition: *legacy.SourceDefinition,
    roots: roles.Roots,
    bindings: []const current.source.RecoveryBinding,
    derivation_bytes: ?[]const u8,
    recovery: opt.Evidence,
    work: *u64,
) !RecoverySourceBundle {
    const derivation: ?legacy.Derivation = if (derivation_bytes) |bytes|
        try readDerivation(storage, bytes, work)
    else
        null;
    const functions: []const Function = if (derivation) |d| d.functions else &.{};
    const bundle = retained.bundle();
    const pure = try pureEntries(definition);
    const original = definition.module();
    const generic = try legacy.sourceModule(original);
    const selected = if (derivation) |d| try residualSource(d.residual, work) else generic;
    try current.data.admission.spend(work, bindings.len);
    const parameters = try storage.alloc(old.source.RecoveryBinding, bindings.len);
    for (parameters, bindings) |*binding, checked| binding.* = .{
        .source_function = checked.source_function,
        .variable = checked.variable,
        .source_schema = checked.source_schema,
        .function = checked.function,
        .slot = checked.slot,
        .schema = checked.schema,
    };
    return .{
        .realization = retained.identity(),
        .image = bundle.manifest.image,
        .emitter = bundle.manifest.source,
        .guest = bundle.guest,
        .requirements = bundle.manifest.requirements,
        .bridge = bundle.manifest.bridge,
        .generic = generic,
        .selected = selected,
        .helpers = try helperSources(definition, retained),
        .generic_entries = try entries(storage, definition, original.entry, &.{}, work),
        .selected_entries = try entries(
            storage,
            definition,
            selected.module.entry,
            functions,
            work,
        ),
        .generic_roles = roots,
        .selected_roles = try roles.selected(storage, roots, functions, work),
        .generic_pure_entries = pure,
        .parameters = parameters,
        .anchors = bundle.recovery.anchors,
        .branch_returns = bundle.branch_returns,
        .template_entries = bundle.template_entries,
        .evidence = .{
            .derivation = derivation,
            .recovery = recovery,
        },
    };
}

fn residualSource(module: old.source.Module, work: *u64) !legacy.SourceModule {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var writer: old.data.wire.Writer = .{ .hasher = &hash, .remaining = work };
    try old.data.record.write(old.source.Module, module, &writer);
    return .{ .module = module, .digest = hash.finalResult() };
}

fn readDerivation(storage: Allocator, bytes: []const u8, work: *u64) !legacy.Derivation {
    try current.data.admission.spend(work, bytes.len);
    var reader: old.data.wire.Reader = .{ .input = bytes };
    var capacity = backend.limits.lowering_bytes;
    const result = try old.data.record.readBounded(legacy.Derivation, &reader, storage, &capacity);
    try reader.finish();
    return result;
}

fn helperSources(
    definition: *const legacy.SourceDefinition,
    retained: trusted.View,
) ![4]legacy.SourceHelper {
    var helpers: [4]legacy.SourceHelper = undefined;
    for (definition.helpers, retained.helpers(), &helpers, 0..) |entry, image, *helper, i| {
        helper.* = .{
            .role = @fromBackingInt(@intCast(i)),
            .source = try legacy.sourceModule(definition.builder.module(entry, definition.failure)),
            .image = image.identity(),
        };
    }
    return helpers;
}

const Function = old.source.specialize.FunctionProof;

fn entries(
    a: Allocator,
    definition: *const legacy.SourceDefinition,
    service: u64,
    functions: []const Function,
    work: *u64,
) !legacy.SourceEntries {
    return .{
        .service = service,
        .branch_returns = try sourceFunctions(a, definition.clone.instantiate, functions, work),
        .templates = try sourceFunctions(a, definition.template, functions, work),
    };
}

fn sourceFunctions(
    a: Allocator,
    original: u64,
    functions: []const Function,
    work: *u64,
) ![]const u64 {
    try current.data.admission.spend(work, functions.len);
    var selected: std.ArrayList(u64) = .empty;
    try selected.append(a, original);
    for (functions) |f| if (f.before == original) try selected.append(a, f.after);
    return selected.items;
}

fn pureEntries(definition: *legacy.SourceDefinition) ![6]legacy.PureEntry {
    const b = &definition.builder;
    const m = definition.machine;
    const life = try runtime.lifecycle.define(b, m);
    const step = try runtime.step.define(b, m);
    const observe = try runtime.observe.define(b, m);
    const functions = [_]u64{
        life.initialize, step.active, life.respond, observe, m.hydrate, m.project,
    };
    var pure: [6]legacy.PureEntry = undefined;
    for (functions, &pure, 0..) |function, *entry, i| entry.* = .{
        .role = @fromBackingInt(@intCast(i)),
        .function = function,
        .signature = b.functions.items[function],
    };
    return pure;
}
