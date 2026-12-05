const std = @import("std");
const data = @import("horos_data");
const artifact = @import("semantic/artifact.zig");
const compiler = @import("semantic/compiler.zig");
const lineage_root = @import("semantic/lineage_root.zig");
const facade = @import("semantic/session.zig");
const experiment = @import("semantic/experiment.zig");
const projection = @import("semantic/projection.zig");
const machines = @import("semantic/machine.zig");
const edges = @import("semantic/edges.zig");
const instrumentation = @import("semantic/instrumentation.zig");
const support = @import("semantic/test_support.zig");
const roots = @import("semantic_root_tests.zig");
const Author = @import("semantic/author.zig").Author;
const GuestPrepared = @import("base/session.zig").Prepared;
const Id = data.program.Id;
const a = std.testing.allocator;
const input = std.mem.toBytes(@as(u64, 37));

fn approvedPrepared(root: *const artifact.Admitted, image: []const u8) !facade.Prepared {
    const approved = [_]artifact.Digest{root.identity};
    try compiler.validateWithPolicy(a, root, .{ .approved_roots = &approved });
    return roots.prepare(image, root);
}

fn expectSameState(restored: *facade.Session, expected: []const u8) !void {
    defer restored.deinit();
    var fuel = roots.fuel();
    const actual = try restored.checkpointWithFuel(a, &fuel);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

test "every raw checkpoint restore names its producing root and refuses another" {
    var root = try roots.compileEdited(roots.sliceQuanta);
    defer root.deinit();
    const image = try support.guestImage();
    defer a.free(image);
    var authored = try approvedPrepared(&root, image);
    defer authored.deinit();
    var builtin = try facade.Prepared.init(a, image);
    defer builtin.deinit();
    try std.testing.expect(authored.root == .authored and builtin.root == .build);
    var origin = try roots.start(&authored, &input);
    defer origin.deinit();
    _ = try roots.run(&origin, 5);
    var fuel = roots.fuel();
    const checkpoint = try origin.checkpointWithFuel(a, &fuel);
    defer a.free(checkpoint);
    const mismatch = error.RootMismatch;
    try std.testing.expectError(
        mismatch,
        facade.Session.restoreWithFuel(a, &authored, checkpoint, builtin.root, &fuel),
    );
    try std.testing.expectError(mismatch, facade.Session.restoreWithFuel(
        a,
        &builtin,
        checkpoint,
        authored.root,
        &fuel,
    ));
    try std.testing.expectError(mismatch, facade.Session.restore(
        a,
        &authored,
        checkpoint,
    ));
    var unfunded: lineage_root.Fuel = .unbounded;
    try std.testing.expectError(
        error.FuelRequired,
        facade.Session.restoreWithFuel(a, &authored, checkpoint, authored.root, &unfunded),
    );
    const root_of = authored.root;
    var restored = try facade.Session.restoreWithFuel(a, &authored, checkpoint, root_of, &fuel);
    try expectSameState(&restored, checkpoint);
    try std.testing.expectError(
        mismatch,
        facade.Resident.restoreWithFuel(a, &authored, checkpoint, builtin.root, &fuel),
    );
    var resident = try facade.Resident.restoreWithFuel(a, &authored, checkpoint, root_of, &fuel);
    try std.testing.expectError(error.FuelRequired, resident.takeCheckpoint(a));
    const taken = try resident.takeCheckpointWithFuel(a, &fuel);
    defer a.free(taken);
    try std.testing.expectEqualSlices(u8, checkpoint, taken);
    try expectStartedStates(&authored, &builtin, &root, image, checkpoint);
}

fn expectStartedStates(
    authored: *const facade.Prepared,
    builtin: *const facade.Prepared,
    root: *const artifact.Admitted,
    image: []const u8,
    checkpoint: []const u8,
) !void {
    var runtime = try roots.retain(root);
    defer runtime.deinit();
    const mismatch = error.RootMismatch;
    try std.testing.expectError(
        mismatch,
        experiment.Experiment.initFromRoot(a, image, &runtime, checkpoint, builtin.root),
    );
    var accepted = try experiment.Experiment.initFromRoot(
        a,
        image,
        &runtime,
        checkpoint,
        authored.root,
    );
    accepted.deinit();
    var decoded = try data.state_image.decodeGraph(a, checkpoint);
    defer decoded.deinit();
    var fuel = roots.fuel();
    try std.testing.expectError(mismatch, facade.Session.startSelectedWithFuel(
        a,
        builtin,
        &runtime,
        .{ .state = decoded.state },
        builtin.root,
        &fuel,
    ));
    var started = try facade.Session.startSelectedWithFuel(
        a,
        builtin,
        &runtime,
        .{ .state = decoded.state },
        authored.root,
        &fuel,
    );
    try expectSameState(&started, checkpoint);
}

fn cutValue(e: Author, m: machines.Definition, cut: Id, machine: Id, trace: Id) !Id {
    return e.tuple(e.b.functions.items[@intCast(cut)].result, &.{
        try edges.field(e, try m.field(e, machine, .header), machines.Header, "status"),
        try m.field(e, machine, .work),
        trace,
    });
}

fn cutBody(e: Author, m: machines.Definition, cut: Id, traced: bool) !Id {
    const b = e.b;
    const machine = try e.param(cut, 0);
    const optional = try projection.schema(?instrumentation.Trace, b);
    if (!traced)
        return b.pure(try cutValue(e, m, cut, machine, try e.variant(optional, 0, e.unit_value)));
    const trace = try b.variable(try projection.schema(instrumentation.Trace, b));
    const observer = try instrumentation.define(b, m, .{ .control = true });
    const some = try e.variant(optional, 1, try b.reference(trace));
    return b.bind(
        trace,
        try e.call(observer, &.{machine}),
        try b.pure(try cutValue(e, m, cut, machine, some)),
    );
}

const Declaration = enum { gated, ignored };

fn declare(definition: *compiler.SourceDefinition, declaration: Declaration) !Id {
    const b = &definition.builder;
    const flag = try b.constant(bool, false);
    if (declaration == .ignored) return flag;
    const e = try Author.init(b);
    const cut = definition.service.cut;
    const traced = try cutBody(e, definition.machine, cut, true);
    const plain = try cutBody(e, definition.machine, cut, false);
    b.functions.items[@intCast(cut)].body = try e.when(flag, traced, plain);
    return flag;
}

fn hookedRoot(declaration: Declaration, hooks: instrumentation.Hooks) !artifact.Admitted {
    var build = try roots.buildRoot();
    defer build.deinit();
    var exported = try compiler.exportSource(a, &build);
    defer exported.deinit();
    var definition = try compiler.SourceDefinition.init(a, false, .{});
    defer definition.deinit();
    const flag = try declare(&definition, declaration);
    var value = roots.declared(definition.module(), exported.value);
    value.hooks = .{ .control = flag };
    const bytes = try compiler.compileRoot(a, value, .{
        .horos_package = build.content.value.manifest.compiler.horos_package,
        .hooks = hooks,
    });
    defer a.free(bytes);
    return artifact.Admitted.init(a, bytes, artifact.digest(bytes));
}

test "a hooks variant of an approved root is the same root and others stay refused" {
    var plain = try hookedRoot(.gated, .{});
    defer plain.deinit();
    var traced = try hookedRoot(.gated, .{ .control = true });
    defer traced.deinit();
    try std.testing.expectEqual(
        plain.content.value.manifest.source,
        traced.content.value.manifest.source,
    );
    try std.testing.expect(!std.mem.eql(u8, &plain.identity, &traced.identity));
    const only = [_]artifact.Digest{plain.identity};
    try std.testing.expectError(
        error.UnapprovedRoot,
        compiler.validateWithPolicy(a, &traced, .{ .approved_roots = &only }),
    );
    const both = [_]artifact.Digest{ plain.identity, traced.identity };
    try compiler.validateWithPolicy(a, &plain, .{ .approved_roots = &both });
    try compiler.validateWithPolicy(a, &traced, .{ .approved_roots = &both });
    try std.testing.expect(lineage_root.same(
        try roots.producerOf(&plain),
        try roots.producerOf(&traced),
    ));
    try expectCutsMoveBetween(&plain, &traced);
    try expectCutsMoveBetween(&traced, &plain);
    try expectVariantRefusals(&plain);
}

fn expectCutsMoveBetween(origin: *const artifact.Admitted, target: *const artifact.Admitted) !void {
    const image = try support.guestImage();
    defer a.free(image);
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var pump = try roots.advancedDriver(&guest, origin, 5);
    defer pump.deinit();
    const state = try roots.driverCheckpoint(&pump);
    defer a.free(state);
    const cut = try roots.publish(&pump, .guest_cut);
    defer a.free(cut);
    try @import("semantic_root_host_tests.zig").expectCapsuleTransfer(
        origin,
        target,
        image,
        cut,
        state,
    );
    var moved = try roots.hydrate(&guest, origin, target, cut);
    try std.testing.expectEqual(
        target.content.value.hooks.enabled(),
        moved.last_cut.?.trace != null,
    );
    try roots.expectRestored(&moved, state);
    var switched = try roots.rehydrate(&pump, target);
    try roots.expectRestored(&switched, state);
}

fn expectVariantRefusals(plain: *const artifact.Admitted) !void {
    var build = try roots.buildRoot();
    defer build.deinit();
    var other = try roots.compileEdited(roots.sliceQuanta);
    defer other.deinit();
    const image = try support.guestImage();
    defer a.free(image);
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var pump = try roots.advancedDriver(&guest, plain, 5);
    defer pump.deinit();
    const cut = try roots.publish(&pump, .guest_cut);
    defer a.free(cut);
    try roots.expectRefused(&guest, plain, &build, cut);
    try roots.expectRefused(&guest, plain, &other, cut);
    try std.testing.expectError(error.RootMismatch, roots.rehydrate(&pump, &build));
    try std.testing.expectError(error.RootMismatch, roots.rehydrate(&pump, &other));
}

fn hookPair(definition: *compiler.SourceDefinition, distinct: bool) ![2]Id {
    const b = &definition.builder;
    const control = try declare(definition, .gated);
    const boolean = try b.scalar(bool);
    const schema = if (distinct) try b.schemaExcept(.boolean, &.{boolean}) else boolean;
    return .{ control, try b.literal(.{ .schema = schema, .bytes = &.{0} }) };
}

fn pairedRoot(distinct: bool) !artifact.Admitted {
    var build = try roots.buildRoot();
    defer build.deinit();
    var exported = try compiler.exportSource(a, &build);
    defer exported.deinit();
    var definition = try compiler.SourceDefinition.init(a, false, .{});
    defer definition.deinit();
    const flags = try hookPair(&definition, distinct);
    var value = roots.declared(definition.module(), exported.value);
    value.hooks = .{ .control = flags[0], .storage = flags[1] };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try compiler.rootContract(arena.allocator(), value);
    const bytes = try compiler.compileRoot(a, value, .{
        .horos_package = build.content.value.manifest.compiler.horos_package,
        .hooks = .{ .control = true, .storage = true },
    });
    defer a.free(bytes);
    return artifact.Admitted.init(a, bytes, artifact.digest(bytes));
}

test "both hook flags of a source the contract accepts lower and validate" {
    for ([_]bool{ true, false }) |distinct| {
        var root = try pairedRoot(distinct);
        defer root.deinit();
        const approved = [_]artifact.Digest{root.identity};
        try compiler.validateWithPolicy(a, &root, .{ .approved_roots = &approved });
    }
}

test "a declared hook that does not gate the trace still fails at the first cut" {
    var ignored = try hookedRoot(.ignored, .{ .control = true });
    defer ignored.deinit();
    const image = try support.guestImage();
    defer a.free(image);
    var prepared = try approvedPrepared(&ignored, image);
    defer prepared.deinit();
    try std.testing.expectError(error.InvalidServiceEvent, roots.start(&prepared, &input));
}
