const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const artifact = @import("semantic/artifact.zig");
const compiler = @import("semantic/compiler.zig");
const machines = @import("semantic/machine.zig");
const edges = @import("semantic/edges.zig");
const steps = @import("semantic/step.zig");
const support = @import("semantic/test_support.zig");
const roots = @import("semantic_root_tests.zig");
const driver = @import("semantic/driver.zig");
const capsule = @import("semantic/capsule.zig");
const projection = @import("semantic/projection.zig");
const repr = @import("compiled/repr.zig");
const Author = @import("semantic/author.zig").Author;
const GuestPrepared = @import("base/session.zig").Prepared;
const Id = data.program.Id;
const a = std.testing.allocator;

fn misreportStatus(definition: *compiler.SourceDefinition) !void {
    const b = &definition.builder;
    const e = try Author.init(b);
    const cut = definition.service.cut;
    const shape = b.functions.items[@intCast(cut)].result;
    const fields = b.schemas.items[@intCast(shape)].product;
    const machine = try e.param(cut, 0);
    b.functions.items[@intCast(cut)].body = try b.pure(try e.tuple(shape, &.{
        try e.literal(data.process_state.Status, .yielded),
        try definition.machine.field(e, machine, .work),
        try e.variant(fields[2], 0, e.unit_value),
    }));
}

fn statusIs(
    e: Author,
    m: machines.Definition,
    machine: Id,
    wanted: data.process_state.Status,
) !Id {
    const header = try m.field(e, machine, .header);
    const status = try edges.field(e, header, machines.Header, "status");
    return e.binary(.equal, try e.b.primitive(
        try e.b.scalar(u32),
        .enum_tag,
        &.{status},
        0,
    ), try e.b.constant(u32, @backingInt(wanted)));
}

fn advanceOnHydration(definition: *compiler.SourceDefinition) !void {
    const b = &definition.builder;
    const e = try Author.init(b);
    const m = definition.machine;
    const step = try steps.define(b, m);
    const hydrated = try b.declare(&.{ m.program, m.state }, m.schema, &.{}, &.{});
    var redirected: usize = 0;
    for (b.terms.items) |*term| if (term.* == .call and term.call.function == m.hydrate) {
        term.call.function = hydrated;
        redirected += 1;
    };
    try std.testing.expectEqual(@as(usize, 1), redirected);
    const machine = try b.variable(m.schema);
    const stepped = try b.variable(step.result);
    const active = try statusIs(e, m, try b.reference(machine), .active);
    const advance = try b.bind(
        stepped,
        try e.call(step.active, &.{try b.reference(machine)}),
        try b.pure(try e.replace(
            try e.payload(try b.reference(stepped), 0),
            @backingInt(machines.Field.work),
            e.zero,
        )),
    );
    try b.define(hydrated, try b.bind(machine, try e.call(m.hydrate, &.{
        try e.param(hydrated, 0),
        try e.param(hydrated, 1),
    }), try e.when(active, advance, try b.pure(try b.reference(machine)))));
}

fn selectAtBridge(owner: *driver.Driver, root: *const artifact.Admitted, image: []const u8) !void {
    var prepared = try roots.prepare(image, root);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    const plan = try prepared.executor();
    try owner.prepareContinuation(try driver.runtime(owner), plan.code, plan.runner);
    var bridge = try owner.begin();
    bridge.commit();
    try std.testing.expect(owner.outer.compiled.fallbackSession() == null);
}

fn rejectRestore(
    owner: *driver.Driver,
    record: capsule.Envelope,
    refusal: anyerror,
    decision: repr.Decision,
) !void {
    const bytes = try projection.encode(capsule.Envelope, a, record);
    defer a.free(bytes);
    var custody: roots.Custody = .{
        .capsule = capsule.reference(bytes),
        .target = record.record.artifact,
    };
    var tank = roots.fuel();
    repr.decision_hook = .{ .fault = decision };
    defer repr.decision_hook = .{};
    try std.testing.expectError(refusal, capsule.restoreWithCodeAndFuel(
        a,
        &owner.guest,
        &owner.selected,
        &owner.selected,
        bytes,
        custody.verifier(),
        owner.outer.compiled.code,
        &tank,
    ));
    try std.testing.expect(!custody.consumed);
    try std.testing.expectEqual(decision, repr.decision_hook.fault.?);
}

fn disagreeOnReconstruction(owner: *driver.Driver, outer: []const u8) !void {
    var envelope = try capsule.read(a, outer);
    defer envelope.deinit();
    var candidate = envelope.value;
    candidate.record.last_cut.?.status = .completed;
    try rejectRestore(owner, candidate, error.InvalidCapsule, .cut);
    candidate = envelope.value;
    candidate.checkpoint = try roots.driverCheckpoint(owner);
    defer a.free(candidate.checkpoint);
    candidate.record.kind = .guest_cut;
    candidate.record.checkpoint = capsule.reference(candidate.checkpoint);
    try rejectRestore(owner, candidate, error.ReconstructionMismatch, .segment);
}

test "publication refuses guest cuts that restoration would refuse" {
    const image = try support.guestImage();
    defer a.free(image);
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var misreported = try roots.compileEdited(misreportStatus);
    defer misreported.deinit();
    var status = try roots.advancedDriver(&guest, &misreported, 1);
    defer status.deinit();
    try selectAtBridge(&status, &misreported, image);
    try std.testing.expectEqual(.yielded, status.last_cut.?.status);
    try std.testing.expectError(error.InvalidCapsule, roots.publish(&status, .guest_cut));
    try std.testing.expectError(error.InvalidCapsule, roots.publish(&status, .outer_execution));
    var advancing = try roots.compileEdited(advanceOnHydration);
    defer advancing.deinit();
    var hydrated = try roots.advancedDriver(&guest, &advancing, 1);
    defer hydrated.deinit();
    try selectAtBridge(&hydrated, &advancing, image);
    try std.testing.expectError(
        error.ReconstructionMismatch,
        roots.publish(&hydrated, .guest_cut),
    );
    const outer = try roots.publish(&hydrated, .outer_execution);
    defer a.free(outer);
    try disagreeOnReconstruction(&hydrated, outer);
}

const Contract = struct {
    arena: std.mem.Allocator,
    value: compiler.RootSource,

    fn functions(self: *Contract) ![]source.ast.Function {
        const result = try self.arena.dupe(source.ast.Function, self.value.module.functions);
        self.value.module.functions = result;
        return result;
    }
    fn variables(self: *Contract) ![]Id {
        const result = try self.arena.dupe(Id, self.value.module.variables);
        self.value.module.variables = result;
        return result;
    }
    fn effects(self: *Contract) ![]data.program.Effect {
        const result = try self.arena.dupe(data.program.Effect, self.value.module.effects);
        self.value.module.effects = result;
        return result;
    }
    fn parameter(self: *Contract, function: Id, index: usize) Id {
        return self.value.module.functions[@intCast(function)].parameters[index];
    }
    fn schemaOf(self: *Contract, function: Id, index: usize) Id {
        return self.value.module.variables[@intCast(self.parameter(function, index))];
    }
    fn retype(self: *Contract, function: Id, index: usize, schema: Id) !void {
        const variable = self.parameter(function, index);
        (try self.variables())[@intCast(variable)] = schema;
    }
    fn lead(self: *Contract, product: Id, schema: Id) !void {
        const schemas = try self.arena.dupe(data.program.Schema, self.value.module.schemas);
        const fields = try self.arena.dupe(Id, schemas[@intCast(product)].product);
        fields[0] = schema;
        schemas[@intCast(product)] = .{ .product = fields };
        self.value.module.schemas = schemas;
    }
    fn retypeRoles(
        self: *Contract,
        role: artifact.Role,
        expected: usize,
        schema: Id,
    ) !void {
        for (self.value.roles) |declared| if (declared.role == role)
            try self.retype(declared.function, @intCast(declared.ordinals[expected]), schema);
    }
    fn integer(self: *Contract) Id {
        return self.schemaOf(self.value.helpers[2], 1);
    }
    fn boolean(self: *Contract) Id {
        return self.value.module.functions[@intCast(self.value.helpers[1])].result;
    }
    fn machine(self: *Contract) Id {
        return self.schemaOf(self.value.helpers[0], 0);
    }
};

const Mutation = struct {
    expected: anyerror,
    apply: *const fn (*Contract) anyerror!void,
};

fn entryArity(c: *Contract) !void {
    const variables = try std.mem.concat(c.arena, Id, &.{ c.value.module.variables, &.{0} });
    const entry = &(try c.functions())[@intCast(c.value.module.entry)];
    const fresh: Id = @intCast(variables.len - 1);
    entry.parameters = try std.mem.concat(c.arena, Id, &.{ entry.parameters, &.{fresh} });
    c.value.module.variables = variables;
}

fn entryEffects(c: *Contract) !void {
    (try c.functions())[@intCast(c.value.module.entry)].effects = &.{};
}

fn entryProgram(c: *Contract) !void {
    try c.retype(c.value.module.entry, 0, c.integer());
    try c.lead(c.machine(), c.integer());
}

fn entryInitial(c: *Contract) !void {
    try c.retype(c.value.module.entry, 1, c.integer());
}

fn bridgeCount(c: *Contract) !void {
    const effects = c.value.module.effects;
    c.value.module.effects = try std.mem.concat(c.arena, data.program.Effect, &.{
        effects,
        effects[0..1],
    });
}

fn bridgeIdentity(c: *Contract) !void {
    (try c.effects())[0].identity = "kosmos.semantic-service/0";
}

fn bridgeCommand(c: *Contract) !void {
    const effects = try c.effects();
    effects[0].result = effects[0].payload;
}

fn storageMachine(c: *Contract) !void {
    try c.retype(c.value.helpers[1], 0, c.integer());
}

fn rebaseMachine(c: *Contract) !void {
    try c.retypeRoles(.clone_rebase, 0, c.integer());
    try c.retype(c.value.helpers[3], 0, c.integer());
}

fn contextInteger(c: *Contract) !void {
    try c.retypeRoles(.clone_context, 1, c.boolean());
    try c.retype(c.value.helpers[2], 1, c.boolean());
}

fn rebaseInteger(c: *Contract) !void {
    try c.retypeRoles(.clone_rebase, 3, c.boolean());
    try c.retype(c.value.helpers[3], 3, c.boolean());
}

fn serviceMachine(c: *Contract) !void {
    const entry = c.value.module.functions[@intCast(c.value.module.entry)];
    try c.lead(entry.result, c.integer());
}

fn machineProgram(c: *Contract) !void {
    try c.lead(c.machine(), c.integer());
}

fn cloneMachine(c: *Contract) !void {
    try c.lead(c.schemaOf(c.value.helpers[2], 0), c.integer());
}

fn hookRange(c: *Contract) !void {
    c.value.hooks.control = c.value.module.values.len;
}

fn hookLiteral(c: *Contract) !void {
    for (c.value.module.values, 0..) |value, id| {
        if (value.expression != .literal or value.schema != c.integer()) continue;
        c.value.hooks.control = id;
        return;
    }
    return error.TestUnexpectedResult;
}

const mutations = [_]Mutation{
    .{ .expected = error.InvalidEntry, .apply = entryArity },
    .{ .expected = error.InvalidEntry, .apply = entryEffects },
    .{ .expected = error.InvalidEntry, .apply = entryProgram },
    .{ .expected = error.InvalidEntry, .apply = entryInitial },
    .{ .expected = error.InvalidBridge, .apply = bridgeCount },
    .{ .expected = error.InvalidBridge, .apply = bridgeIdentity },
    .{ .expected = error.InvalidBridge, .apply = bridgeCommand },
    .{ .expected = error.InvalidHelper, .apply = storageMachine },
    .{ .expected = error.InvalidHelper, .apply = rebaseMachine },
    .{ .expected = error.InvalidHelper, .apply = contextInteger },
    .{ .expected = error.InvalidHelper, .apply = rebaseInteger },
    .{ .expected = error.InvalidRecovery, .apply = serviceMachine },
    .{ .expected = error.InvalidRecovery, .apply = machineProgram },
    .{ .expected = error.InvalidRecovery, .apply = cloneMachine },
    .{ .expected = error.InvalidHooks, .apply = hookRange },
    .{ .expected = error.InvalidHooks, .apply = hookLiteral },
};

test "each interpreter contract clause rejects exactly its own violation" {
    var build = try roots.buildRoot();
    defer build.deinit();
    var exported = try compiler.exportSource(a, &build);
    defer exported.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const original = roots.declared(exported.value.generic.module, exported.value);
    _ = try compiler.rootContract(arena.allocator(), original);
    for (mutations) |mutation| {
        var contract: Contract = .{ .arena = arena.allocator(), .value = original };
        try mutation.apply(&contract);
        try std.testing.expectError(
            mutation.expected,
            compiler.rootContract(arena.allocator(), contract.value),
        );
    }
}
