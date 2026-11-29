const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const artifact = @import("artifact.zig");
const compiler = @import("compiler.zig");
const construction = @import("construction.zig");
const projection = @import("projection.zig");
const profile = @import("../base/profile.zig");
const service = @import("service.zig");
const Id = data.program.Id;
const RecoveryEvidence = @FieldType(compiler.Evidence, "recovery");

pub const policy = artifact.authored_policy;

pub fn declares(bundle: artifact.Bundle) bool {
    return std.mem.eql(u8, bundle.manifest.compiler.policy, policy);
}
pub const Hooks = struct { control: ?Id = null, storage: ?Id = null };
pub const Source = struct {
    module: source.ast.Module,
    roles: []const compiler.SourceRole,
    entries: compiler.SourceEntries,
    helpers: [4]Id,
    hooks: Hooks = .{},
};
pub const Evidence = struct { source: Source, recovery: RecoveryEvidence };
pub const Options = struct {
    horos_package: []const u8,
    hooks: service.instrumentation.Hooks = .{},
};

const Shapes = struct {
    program: []const u8,
    initial: []const u8,
    state: []const u8,
    command: []const u8,
    event: []const u8,
    boolean: []const u8,
    integer: []const u8,
};
const Signature = struct { parameters: []const Id, result: Id, effects: []const Id };
const Helpers = struct { machine: Id, state: Id, context: []const Id, rebase: []const Id };

pub fn approved(roots: []const artifact.Digest, identity: artifact.Digest) bool {
    for (roots) |root| if (std.mem.eql(u8, &root, &identity)) return true;
    return false;
}

pub fn sourceDigest(value: Source) !artifact.Digest {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(policy);
    var writer: data.wire.Writer = .{ .hasher = &hash };
    try data.record.write(Source, value, &writer);
    return hash.finalResult();
}

pub fn encodeEvidence(a: std.mem.Allocator, value: Evidence) ![]u8 {
    var size: data.wire.Writer = .{};
    try data.record.write(Evidence, value, &size);
    const bytes = try a.alloc(u8, size.position);
    errdefer a.free(bytes);
    var writer: data.wire.Writer = .{ .output = bytes };
    try data.record.write(Evidence, value, &writer);
    return bytes;
}

pub fn decodeEvidence(a: std.mem.Allocator, bytes: []const u8, work: u64) !Evidence {
    var remaining = std.math.cast(usize, work) orelse std.math.maxInt(usize);
    if (bytes.len > remaining) return error.RelationLimit;
    var reader: data.wire.Reader = .{ .input = bytes };
    const value = try data.record.readBounded(Evidence, &reader, a, &remaining);
    try reader.finish();
    return value;
}

fn shape(a: std.mem.Allocator, b: *source.Builder, id: Id) ![]const u8 {
    return data.schema.encodeOwned(a, b.schemas.items, id);
}

fn shapes(a: std.mem.Allocator) !Shapes {
    var b = source.Builder.init(a);
    defer b.deinit();
    return .{
        .program = try shape(a, &b, try projection.schema(projection.Program, &b)),
        .initial = try shape(a, &b, try projection.schema(service.Initial, &b)),
        .state = try shape(a, &b, try projection.schema(projection.State, &b)),
        .command = try shape(a, &b, try projection.schema(service.Command, &b)),
        .event = try shape(a, &b, try projection.schema(service.Event, &b)),
        .boolean = try shape(a, &b, try b.scalar(bool)),
        .integer = try shape(a, &b, try b.scalar(u64)),
    };
}

fn conforms(a: std.mem.Allocator, module: source.ast.Module, id: Id, expected: []const u8) !bool {
    if (id >= module.schemas.len) return false;
    return std.mem.eql(u8, try data.schema.encodeOwned(a, module.schemas, id), expected);
}

fn signature(a: std.mem.Allocator, module: source.ast.Module, function: Id) !?Signature {
    if (function >= module.functions.len) return null;
    const declared = module.functions[@intCast(function)];
    const parameters = try a.alloc(Id, declared.parameters.len);
    for (declared.parameters, parameters) |variable, *schema| {
        if (variable >= module.variables.len) return null;
        schema.* = module.variables[@intCast(variable)];
    }
    return .{ .parameters = parameters, .result = declared.result, .effects = declared.effects };
}

fn leading(module: source.ast.Module, product: Id, index: u64, field: Id) bool {
    if (product >= module.schemas.len) return false;
    const schema = module.schemas[@intCast(product)];
    return schema == .product and index < schema.product.len and
        schema.product[@intCast(index)] == field;
}

fn entrySchemas(
    a: std.mem.Allocator,
    value: Source,
    expected: *const Shapes,
) !Signature {
    const module = value.module;
    const entry = try signature(a, module, module.entry) orelse return error.InvalidEntry;
    if (value.entries.service != module.entry or entry.parameters.len != 2 or
        !std.mem.eql(Id, entry.effects, &.{0}) or
        !try conforms(a, module, entry.parameters[0], expected.program) or
        !try conforms(a, module, entry.parameters[1], expected.initial)) return error.InvalidEntry;
    if (module.effects.len != 1) return error.InvalidBridge;
    const bridge = module.effects[0];
    if (!std.mem.eql(u8, bridge.identity, service.identity) or
        !try conforms(a, module, bridge.payload, expected.event) or
        !try conforms(a, module, bridge.result, expected.command)) return error.InvalidBridge;
    return entry;
}

fn helperSchemas(
    a: std.mem.Allocator,
    module: source.ast.Module,
    entries: [4]Id,
    expected: *const Shapes,
) !Helpers {
    const arity = [4]usize{ 1, 1, 2, 4 };
    var helpers: [4]Signature = undefined;
    for (entries, arity, &helpers) |entry, count, *helper| {
        helper.* = try signature(a, module, entry) orelse return error.InvalidHelper;
        if (helper.parameters.len != count or helper.effects.len != 0) return error.InvalidHelper;
    }
    const machine = helpers[0].parameters[0];
    if (!try conforms(a, module, helpers[0].result, expected.state)) return error.InvalidHelper;
    for (helpers[1..]) |helper| {
        if (!try conforms(a, module, helper.result, expected.boolean)) return error.InvalidHelper;
    }
    if (helpers[1].parameters[0] != machine or helpers[3].parameters[0] != machine or
        !try conforms(a, module, helpers[2].parameters[1], expected.integer) or
        !try conforms(a, module, helpers[3].parameters[3], expected.integer))
        return error.InvalidHelper;
    return .{
        .machine = machine,
        .state = helpers[0].result,
        .context = helpers[2].parameters,
        .rebase = helpers[3].parameters,
    };
}

fn roleSchemas(
    a: std.mem.Allocator,
    module: source.ast.Module,
    role: compiler.SourceRole,
    service_state: Id,
    helpers: Helpers,
) !void {
    const services = [1]Id{service_state};
    const machines = [1]Id{helpers.machine};
    const expected: []const Id = switch (role.role) {
        .published_service, .committed_service => &services,
        .committed_machine => &machines,
        .clone_context => helpers.context,
        .clone_rebase => helpers.rebase,
    };
    const function = try signature(a, module, role.function) orelse return error.InvalidRecovery;
    if (role.ordinals.len != expected.len) return error.InvalidRecovery;
    for (role.ordinals, expected) |ordinal, schema| {
        if (ordinal >= function.parameters.len or
            function.parameters[ordinal] != schema) return error.InvalidRecovery;
    }
}

pub fn contract(a: std.mem.Allocator, value: Source) !compiler.InterfaceSchemas {
    const module = value.module;
    const expected = try shapes(a);
    const entry = try entrySchemas(a, value, &expected);
    const helpers = try helperSchemas(a, module, value.helpers, &expected);
    const program = entry.parameters[0];
    const layout: artifact.Layout = .{};
    if (!leading(module, entry.result, layout.service_machine, helpers.machine) or
        !leading(module, helpers.machine, layout.machine_program, program) or
        !leading(module, helpers.context[0], layout.clone_machine, helpers.machine))
        return error.InvalidRecovery;
    try hookValues(a, module, value.hooks, &expected);
    for (value.roles) |role| try roleSchemas(a, module, role, entry.result, helpers);
    const bridge = module.effects[0];
    return .{
        .private = .{ entry.result, helpers.machine, helpers.context[0] },
        .fixed = .{ program, helpers.state, bridge.result, bridge.payload },
    };
}

fn hookValues(
    a: std.mem.Allocator,
    module: source.ast.Module,
    hooks: Hooks,
    expected: *const Shapes,
) !void {
    if (hooks.control != null and std.meta.eql(hooks.control, hooks.storage))
        return error.InvalidHooks;
    for ([2]?Id{ hooks.control, hooks.storage }) |declared| {
        const id = declared orelse continue;
        if (id >= module.values.len) return error.InvalidHooks;
        const value = module.values[@intCast(id)];
        if (value.expression != .literal or
            value.expression.literal >= module.constants.len) return error.InvalidHooks;
        const literal = module.constants[@intCast(value.expression.literal)];
        if (literal.schema != value.schema or
            !try conforms(a, module, value.schema, expected.boolean) or
            !std.mem.eql(u8, literal.bytes, &.{0})) return error.InvalidHooks;
    }
}

fn bind(a: std.mem.Allocator, value: Source, flags: service.instrumentation.Hooks) !Source {
    const selected = [2]bool{ flags.control, flags.storage };
    const declared = [2]?Id{ value.hooks.control, value.hooks.storage };
    for (selected, declared) |enabled, id| if (enabled and id == null) return error.InvalidHooks;
    if (!flags.enabled()) return value;
    var bound = value;
    const module = value.module;
    const values = try a.dupe(source.ast.Value, module.values);
    var constants: std.ArrayList(data.program.Literal) = .empty;
    try constants.appendSlice(a, module.constants);
    for (selected, declared) |enabled, id| if (enabled) {
        const hook = &values[@intCast(id.?)];
        hook.expression = .{ .literal = constants.items.len };
        try constants.append(a, .{ .schema = hook.schema, .bytes = &.{1} });
    };
    bound.module.values = values;
    bound.module.constants = constants.items;
    return bound;
}

fn interfaces(value: Source) construction.Interfaces {
    return .{
        .roles = value.roles,
        .entries = value.entries,
        .helpers = value.helpers,
        .layout = .{},
        .input = .program_and_initial,
    };
}

fn manifest(
    a: std.mem.Allocator,
    value: Source,
    program: *const data.program_image.Admitted,
    horos_package: []const u8,
) !artifact.Manifest {
    const effects = program.program().effects;
    if (effects.len != 1) return error.InvalidBridge;
    return .{
        .image = program.identity(),
        .source = try sourceDigest(value),
        .compiler = .{
            .horos_package = horos_package,
            .zig = @import("builtin").zig_version_string,
            .policy = policy,
        },
        .requirements = .{
            .base = profile.identity,
            .admission = artifact.admission_profile,
            .bridge = service.identity,
        },
        .bridge = effects[0],
        .inventory = try artifact.inventory(a, try profile.check(program, .{ .effects = effects })),
    };
}

pub fn compile(allocator: std.mem.Allocator, value: Source, options: Options) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try contract(a, value);
    const bound = try bind(a, value, options.hooks);
    var compiled = try source.lowerObserved(a, bound.module, .{ .recovery = true });
    defer compiled.deinit();
    const recovery = compiled.recovery_evidence orelse return error.InvalidCorrespondence;
    const image = try construction.encodeImage(a, compiled.program);
    const program = try data.program_image.Admitted.decode(a, image);
    defer program.deinit();
    const helpers = try construction.helperImages(a, bound.module, value.helpers);
    const roles = interfaces(value);
    const bytes = try artifact.encode(allocator, .{
        .manifest = try manifest(a, value, program, options.horos_package),
        .image = image,
        .guest = null,
        .specialization = null,
        .hooks = options.hooks,
        .recovery = .{
            .projector = helpers[0],
            .storage = helpers[1],
            .clone_context = helpers[2],
            .clone_rebase = helpers[3],
            .anchors = try compiler.anchorsForRoles(
                a,
                roles.roles,
                bound.module,
                compiled.parameters,
            ),
        },
        .branch_returns = try construction.finalFunctions(
            a,
            roles.entries.branch_returns,
            compiled.parameters,
        ),
        .template_entries = try construction.finalFunctions(
            a,
            roles.entries.templates,
            compiled.parameters,
        ),
        .evidence = try encodeEvidence(a, .{ .source = value, .recovery = recovery }),
    });
    errdefer allocator.free(bytes);
    var checked = try artifact.Admitted.init(a, bytes, artifact.digest(bytes));
    checked.deinit();
    return bytes;
}

const Checked = struct {
    evidence: Evidence,
    bound: Source,
    schemas: compiler.InterfaceSchemas,
    parameters: []const source.RecoveryBinding,
};

fn check(a: std.mem.Allocator, root: *const artifact.Admitted, work: u64) !Checked {
    const bundle = root.content.value;
    if (!declares(bundle) or !std.mem.eql(u8, bundle.manifest.contract, artifact.identity))
        return error.UnsupportedSource;
    if (bundle.guest != null or bundle.specialization != null or bundle.lineage != null)
        return error.InvalidRealization;
    const evidence = try decodeEvidence(a, bundle.evidence, work);
    if (!std.mem.eql(u8, &bundle.manifest.source, &try sourceDigest(evidence.source)))
        return error.UnsupportedSource;
    const schemas = try contract(a, evidence.source);
    const bound = try bind(a, evidence.source, bundle.hooks);
    return .{
        .evidence = evidence,
        .bound = bound,
        .schemas = schemas,
        .parameters = try construction.validateCorrespondence(
            a,
            root,
            bound.module,
            evidence.recovery,
            interfaces(bound),
        ),
    };
}

pub fn validate(
    a: std.mem.Allocator,
    root: *const artifact.Admitted,
    validation: construction.ValidationPolicy,
) !void {
    if (!approved(validation.approved_roots, root.identity)) return error.UnapprovedRoot;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try check(arena.allocator(), root, validation.work);
}

fn sourceBundle(
    storage: std.mem.Allocator,
    retained: *const artifact.Admitted,
    checked: Checked,
) !compiler.SourceBundle {
    const bundle = retained.content.value;
    const value = checked.bound;
    const module = try compiler.sourceModule(value.module);
    return .{
        .realization = retained.identity,
        .image = bundle.manifest.image,
        .emitter = bundle.manifest.source,
        .guest = null,
        .requirements = bundle.manifest.requirements,
        .bridge = bundle.manifest.bridge,
        .generic = module,
        .selected = module,
        .helpers = try construction.exportHelpers(value.module, value.helpers, retained),
        .generic_entries = value.entries,
        .selected_entries = value.entries,
        .generic_roles = value.roles,
        .selected_roles = value.roles,
        .generic_pure_entries = &.{},
        .parameters = try storage.dupe(source.RecoveryBinding, checked.parameters),
        .anchors = bundle.recovery.anchors,
        .branch_returns = bundle.branch_returns,
        .template_entries = bundle.template_entries,
        .evidence = .{ .recovery = checked.evidence.recovery, .derivation = null },
    };
}

pub fn exportSource(
    a: std.mem.Allocator,
    root: *const artifact.Admitted,
    validation: construction.ValidationPolicy,
) !compiler.ExportedSource {
    if (!approved(validation.approved_roots, root.identity)) return error.UnapprovedRoot;
    const arena = try a.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(a);
    errdefer {
        arena.deinit();
        a.destroy(arena);
    }
    const storage = arena.allocator();
    var retained = try artifact.Admitted.init(storage, try root.encode(storage), root.identity);
    errdefer retained.deinit();
    const checked = try check(storage, &retained, validation.work);
    return .{
        .arena = arena,
        .retained = retained,
        .definition = null,
        .schemas = checked.schemas,
        .value = try sourceBundle(storage, &retained, checked),
    };
}
