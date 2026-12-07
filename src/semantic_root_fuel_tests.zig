const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const artifact = @import("semantic/artifact.zig");
const compiler = @import("semantic/compiler.zig");
const capsules = @import("semantic/capsule.zig");
const lineage_root = @import("semantic/lineage_root.zig");
const driver = @import("semantic/driver.zig");
const facade = @import("semantic/session.zig");
const experiment = @import("semantic/experiment.zig");
const projection = @import("semantic/projection.zig");
const service = @import("semantic/service.zig");
const support = @import("semantic/test_support.zig");
const roots = @import("semantic_root_tests.zig");
const Author = @import("semantic/author.zig").Author;
const GuestPrepared = @import("base/session.zig").Prepared;
const base = @import("base/session.zig");
const Fuel = lineage_root.Fuel;
const Id = data.program.Id;
const a = std.testing.allocator;
const input = std.mem.toBytes(@as(u64, 37));
const scarce: u64 = 1 << 16;

fn selfLoop(b: *source.Builder, function: Id) !void {
    const e = try Author.init(b);
    const count = b.functions.items[@intCast(function)].parameters.len;
    var arguments: [4]Id = undefined;
    for (arguments[0..count], 0..) |*argument, index| argument.* = try e.param(function, index);
    b.functions.items[@intCast(function)].body = try e.call(function, arguments[0..count]);
}

fn loopInitialize(definition: *compiler.SourceDefinition) !void {
    const lifecycle = @import("semantic/lifecycle.zig");
    const life = try lifecycle.define(&definition.builder, definition.machine);
    try selfLoop(&definition.builder, life.initialize);
}

test "a looping authored initialization is refused at the Kosmos call bound" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopInitialize);
    defer root.deinit();
    try @import("semantic_root_host_tests.zig").expectInitialLimit(&root, image);
}

pub fn unchanged(_: *compiler.SourceDefinition) !void {}

pub fn loopAdvance(definition: *compiler.SourceDefinition) !void {
    try selfLoop(&definition.builder, definition.service.commit);
}

fn loopProjector(definition: *compiler.SourceDefinition) !void {
    try selfLoop(&definition.builder, definition.helpers[0]);
}

fn loopContext(definition: *compiler.SourceDefinition) !void {
    try selfLoop(&definition.builder, definition.helpers[2]);
}

fn loopObserve(definition: *compiler.SourceDefinition) !void {
    const b = &definition.builder;
    try selfLoop(b, try @import("semantic/observe.zig").define(b, definition.machine));
}

fn loopHydrate(definition: *compiler.SourceDefinition) !void {
    try selfLoop(&definition.builder, definition.machine.hydrate);
}

pub fn approvedPrepared(root: *const artifact.Admitted, image: []const u8) !facade.Prepared {
    const approved = [_]artifact.Digest{root.identity};
    try compiler.validateWithPolicy(a, root, .{ .approved_roots = &approved });
    return roots.prepare(image, root);
}

fn startResident(prepared: *const facade.Prepared, arguments: []const u8) !facade.Resident {
    var fuel = roots.fuel();
    return facade.Resident.startWithFuel(a, prepared, arguments, &fuel);
}

fn parkPumped(resident: *facade.Resident) !void {
    var fuel = roots.fuel();
    try resident.beginAdvanceWithFuel(.none, 16, &fuel);
    for (0..1 << 20) |_| {
        var outcome = try resident.pump(1 << 16);
        defer outcome.deinit();
        if (outcome == .suspended) continue;
        try std.testing.expect(outcome == .event and outcome.event.value.cut.status == .parked);
        return;
    }
    return error.TestUnexpectedResult;
}

fn bindingOf(resident: *facade.Resident) !capsules.Binding {
    var fuel = roots.fuel();
    return resident.runtimeBindingWithFuel(&fuel);
}

fn residentCheckpoint(resident: *facade.Resident) ![]u8 {
    var fuel = roots.fuel();
    return resident.checkpointWithFuel(a, &fuel);
}

pub fn askImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const ask = try b.effect(.{
        .identity = "test/fuel-ask",
        .payload = e.integer,
        .result = e.integer,
        .external = true,
    });
    const entry = try b.declare(&.{e.integer}, e.integer, &.{ask}, &.{});
    const answer = try b.variable(e.integer);
    const asked = try b.term(.{ .perform = .{ .effect = ask, .payload = try e.param(entry, 0) } });
    try b.define(entry, try b.bind(answer, asked, try b.pure(
        try e.binary(.integer_add, try b.reference(answer), e.one),
    )));
    return support.encode(b.module(entry, e.unit));
}

const Witness = struct {
    checkpoint: []u8,
    binding: capsules.Binding,
    pending: [32]u8,

    fn take(resident: *facade.Resident) !Witness {
        var fuel = roots.fuel();
        var publication = try resident.publishWithFuel(
            .{ .record = a },
            .none,
            .{ .quantum = 0 },
            &fuel,
        );
        defer publication.deinit();
        const record = publication.outcome.record.record;
        var request = try data.invocation.decode(
            data.invocation.Request,
            a,
            record.requested.request,
        );
        defer request.deinit();
        return .{
            .checkpoint = try residentCheckpoint(resident),
            .binding = try bindingOf(resident),
            .pending = request.value.binding.pending_state_digest,
        };
    }
    fn expectSame(self: *Witness, resident: *facade.Resident) !void {
        defer a.free(self.checkpoint);
        const now = try take(resident);
        defer a.free(now.checkpoint);
        try std.testing.expectEqualSlices(u8, self.checkpoint, now.checkpoint);
        try std.testing.expectEqualDeep(self.binding.artifact, now.binding.artifact);
        try std.testing.expectEqual(self.binding.guest_revision, now.binding.guest_revision);
        try std.testing.expectEqual(self.pending, now.pending);
    }
};

fn parkedResident(prepared: *const facade.Prepared) !facade.Resident {
    var resident = try startResident(prepared, &input);
    errdefer resident.discard();
    var fuel = roots.fuel();
    var publication = try resident.publishWithFuel(
        .{ .record = a },
        .none,
        .{ .quantum = 16 },
        &fuel,
    );
    defer publication.deinit();
    try std.testing.expect(publication.outcome.record.record == .requested);
    return resident;
}

fn reply(resident: *facade.Resident) ![]u8 {
    var fuel = roots.fuel();
    var publication = try resident.publishWithFuel(
        .{ .record = a },
        .none,
        .{ .quantum = 0 },
        &fuel,
    );
    defer publication.deinit();
    var request = try data.invocation.decode(
        data.invocation.Request,
        a,
        publication.outcome.record.record.requested.request,
    );
    defer request.deinit();
    return data.invocation.encodeOwned(data.invocation.Result, a, .{
        .request_identity = request.value.request_identity,
        .value = &std.mem.toBytes(@as(u64, 5)),
    });
}

test "Host calls on an authored root need no allowance and stay within the Kosmos bound" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    try @import("semantic_root_host_tests.zig").expectWithinBound(&root, image);
}

test "a looping authored projector is refused at the Kosmos call bound" {
    const metering = @import("compiled/metering.zig");
    const bytes = try metering.loopingProjector(a);
    defer a.free(bytes);
    const refusal = try metering.authoredRefusal(a, bytes);
    try std.testing.expectEqual(refusal.bound, refusal.work);
    try std.testing.expect(refusal.bound > lineage_root.authored_call_base);
}

test "an authored call that stays under the floor never measures its state" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    try @import("semantic_root_host_tests.zig").expectUnmeasuredBelowFloor(&root, image);
}

test "a looping projector is refused at its entry bound for a small and a large state" {
    const host_tests = @import("semantic_root_host_tests.zig");
    var root = try roots.compileEdited(loopProjector);
    defer root.deinit();
    const small = try askImage();
    defer a.free(small);
    const bound = try host_tests.expectEntryBound(&root, small, &input);
    try std.testing.expect(bound > lineage_root.authored_call_base);
    const large = try askDeepImage();
    defer a.free(large);
    const depth = std.mem.toBytes(@as(u64, deep_frames));
    const deep_bound = try host_tests.expectEntryBound(&root, large, &depth);
    try std.testing.expect(deep_bound > 4 * bound);
}

test "a call that writes and then shrinks its state is bounded by its entry length" {
    const image = try askDeepImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    const depth = std.mem.toBytes(@as(u64, deep_frames / 2));
    const host_tests = @import("semantic_root_host_tests.zig");
    try host_tests.expectRetriedWork(&root, image, &depth, 9 << 10);
}

test "a call that writes and then grows its state is refused at its entry bound" {
    const image = try askGrowImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    try @import("semantic_root_host_tests.zig").expectGrowthRefused(&root, image, &input);
}

const deep_frames: u64 = 512;

fn askDeepImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const ask = try b.effect(.{
        .identity = "test/fuel-ask",
        .payload = e.integer,
        .result = e.integer,
        .external = true,
    });
    const entry = try b.declare(&.{e.integer}, e.integer, &.{ask}, &.{});
    const deep = try b.declare(&.{e.integer}, e.integer, &.{ask}, &.{});
    const spin = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const left = try e.param(spin, 0);
    try b.define(spin, try e.when(
        try e.binary(.equal, left, e.zero),
        try b.pure(left),
        try e.call(spin, &.{try e.binary(.integer_sub, left, e.one)}),
    ));
    const depth = try e.param(deep, 0);
    const below = try b.variable(e.integer);
    const asked = try b.term(.{ .perform = .{ .effect = ask, .payload = depth } });
    const nested = try e.call(deep, &.{try e.binary(.integer_sub, depth, e.one)});
    try b.define(deep, try e.when(
        try e.binary(.equal, depth, e.zero),
        asked,
        try b.bind(below, nested, try b.pure(
            try e.binary(.integer_add, try b.reference(below), e.one),
        )),
    ));
    const reached = try b.variable(e.integer);
    const unwound = try e.call(spin, &.{try b.reference(reached)});
    try b.define(entry, try b.bind(reached, try e.call(deep, &.{try e.param(entry, 0)}), unwound));
    return support.encode(b.module(entry, e.unit));
}

fn askGrowImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const ask = try b.effect(.{
        .identity = "test/fuel-ask",
        .payload = e.integer,
        .result = e.integer,
        .external = true,
    });
    const list = try b.reserveSchema();
    const cell = try b.schema(.{ .product = &.{ e.integer, list } });
    try b.defineSchema(list, .{ .sum = &.{ e.integer, cell } });
    const grow = try b.declare(&.{list}, e.integer, &.{}, &.{});
    const entry = try b.declare(&.{e.integer}, e.integer, &.{ask}, &.{});
    const longer = try e.variant(list, 1, try e.tuple(cell, &.{ e.one, try e.param(grow, 0) }));
    try b.define(grow, try e.call(grow, &.{longer}));
    const answer = try b.variable(e.integer);
    const asked = try b.term(.{ .perform = .{ .effect = ask, .payload = try e.param(entry, 0) } });
    const empty = try e.variant(list, 0, try b.reference(answer));
    try b.define(entry, try b.bind(answer, asked, try e.call(grow, &.{empty})));
    return support.encode(b.module(entry, e.unit));
}

test "pumping a looping authored advance never refuses for budget" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopAdvance);
    defer root.deinit();
    try @import("semantic_root_host_tests.zig").expectPumpUnbounded(&root, image);
}

test "a packaged root runs one call past the authored bound" {
    const image = try spinImage();
    defer a.free(image);
    const count = std.mem.toBytes(@as(u64, 1 << 40));
    const host_tests = @import("semantic_root_host_tests.zig");
    try host_tests.expectPackagedUnbounded(image, &count, 1 << 17);
}

test "unfueled internal entries refuse an authored root and build roots need no fuel" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    try std.testing.expectError(error.FuelRequired, facade.Resident.start(a, &prepared, &input));
    var resident = try parkedResident(&prepared);
    defer resident.discard();
    var witness = try Witness.take(&resident);
    try std.testing.expectError(error.FuelRequired, resident.drive(a, .none, .{ .quantum = 1 }));
    try std.testing.expectError(error.FuelRequired, resident.checkpoint(a));
    try std.testing.expectError(error.FuelRequired, resident.beginAdvance(.none, 1));
    try std.testing.expectError(
        error.FuelRequired,
        resident.publishCapsule(a, .guest_cut, roots.provenance),
    );
    const answer = try reply(&resident);
    defer a.free(answer);
    try std.testing.expectError(error.FuelRequired, resident.drive(a, .{ .reply = answer }, .{}));
    try witness.expectSame(&resident);
    var builtin = try facade.Prepared.init(a, image);
    defer builtin.deinit();
    var session = try facade.Session.start(a, &builtin, &input);
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .requested);
    const checkpoint = try session.checkpoint(a);
    a.free(checkpoint);
}

test "a looping advance fails typed under fuel and rolls back completely" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopAdvance);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    var resident = try startResident(&prepared, &input);
    defer resident.discard();
    const before = try residentCheckpoint(&resident);
    defer a.free(before);
    const binding = try bindingOf(&resident);
    var fuel = Fuel.init(scarce);
    try std.testing.expectError(
        error.BaseAllowanceExhausted,
        resident.publishWithFuel(.{ .record = a }, .none, .{ .quantum = 5 }, &fuel),
    );
    try std.testing.expectEqual(@as(?u64, 0), fuel.remaining);
    const after = try residentCheckpoint(&resident);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try std.testing.expectEqualDeep(binding, try bindingOf(&resident));
    var session = try roots.start(&prepared, &input);
    defer session.deinit();
    const revision = session.driver.revision;
    const outer = try session.driver.outer.checkpoint(a);
    defer a.free(outer);
    for ([_]?u64{ 1, 5, null }) |quantum| {
        var tank = Fuel.init(scarce);
        try std.testing.expectError(
            error.BaseAllowanceExhausted,
            session.runWithFuel(quantum, &tank),
        );
        try std.testing.expectEqual(revision, session.driver.revision);
        try std.testing.expectEqual(@as(usize, 0), session.transitions);
        const current = try session.driver.outer.checkpoint(a);
        defer a.free(current);
        try std.testing.expectEqualSlices(u8, outer, current);
    }
}

test "pumped driving of a looping advance makes exactly its budget of progress per call" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopAdvance);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    var resident = try startResident(&prepared, &input);
    defer resident.discard();
    var fuel = roots.fuel();
    const checkpoint = try residentCheckpoint(&resident);
    defer a.free(checkpoint);
    try resident.beginAdvanceWithFuel(.none, 5, &fuel);
    for (0..4) |_| {
        const before = (try resident.diagnostics()).transitions;
        var outcome = try resident.pump(1000);
        defer outcome.deinit();
        try std.testing.expect(outcome == .suspended);
        try std.testing.expectEqual(before + 1000, (try resident.diagnostics()).transitions);
    }
    var session = try roots.start(&prepared, &input);
    defer session.deinit();
    try session.submitAdvanceWithFuel(.none, 5, null, &fuel);
    try std.testing.expectError(error.FuelRequired, session.driver.pump(null));
    for (0..4) |_| {
        const before = session.driver.outer.transitions();
        var outcome = try session.pump(777);
        defer outcome.deinit();
        try std.testing.expect(outcome == .suspended);
        try std.testing.expectEqual(before + 777, session.driver.outer.transitions());
    }
    var runtime = try roots.retain(&root);
    defer runtime.deinit();
    var origin = try experiment.Experiment.initFromRoot(
        a,
        image,
        &runtime,
        checkpoint,
        prepared.root,
    );
    defer origin.deinit();
    for (0..8) |_| switch (try origin.pump(1 << 20)) {
        .suspended => continue,
        .complete => |segment| {
            var owned = segment;
            owned.deinit();
            break;
        },
    } else return error.TestUnexpectedResult;
    try origin.beginWithFuel(.none, 5, &fuel);
    for (0..4) |_| {
        const before = origin.execution.outer.transitions();
        try std.testing.expect(try origin.pump(1000) == .suspended);
        try std.testing.expectEqual(before + 1000, origin.execution.outer.transitions());
    }
}

test "a looping projector fails typed at every helper entry without changing state or custody" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopProjector);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    var resident = try startResident(&prepared, &input);
    defer resident.discard();
    try parkPumped(&resident);
    const binding = try bindingOf(&resident);
    const shape = try resident.diagnostics();
    const exhausted = error.BaseAllowanceExhausted;
    var fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, resident.checkpointWithFuel(a, &fuel));
    fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, resident.takeCheckpointWithFuel(a, &fuel));
    for ([_]capsules.Kind{ .guest_cut, .outer_execution }) |kind| {
        fuel = Fuel.init(scarce);
        try std.testing.expectError(
            exhausted,
            resident.publishCapsuleWithFuel(a, kind, roots.provenance, &fuel),
        );
    }
    fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, resident.publishWithFuel(
        .{ .record = a },
        .none,
        .{ .quantum = 0 },
        &fuel,
    ));
    fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, resident.beginAdvanceWithFuel(.{
        .reply = &.{},
    }, 1, &fuel));
    try std.testing.expectEqualDeep(binding, try bindingOf(&resident));
    const now = try resident.diagnostics();
    try std.testing.expectEqual(shape.transitions, now.transitions);
    try std.testing.expectEqual(shape.nodes, now.nodes);
    var session = try roots.start(&prepared, &input);
    defer session.deinit();
    try session.submitAdvanceWithFuel(.none, 16, null, &fuel);
    var parked = try session.pump(1 << 20);
    parked.deinit();
    fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, session.checkpointWithFuel(a, &fuel));
    fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, session.pendingBindingWithFuel(a, false, &fuel));
}

test "a looping observe rolls back the advance that preceded it" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopObserve);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    var resident = try startResident(&prepared, &input);
    try parkPumped(&resident);
    const before = try residentCheckpoint(&resident);
    defer a.free(before);
    const binding = try bindingOf(&resident);
    var fuel = roots.fuel();
    const receipt = try resident.publishCapsuleWithFuel(a, .guest_cut, roots.provenance, &fuel);
    defer receipt.deinit();
    for ([_]?u64{ 1, 16, null }) |quantum| {
        fuel = Fuel.init(scarce);
        try std.testing.expectError(
            error.BaseAllowanceExhausted,
            resident.publishWithFuel(.{ .record = a }, .none, .{ .quantum = quantum }, &fuel),
        );
        fuel = Fuel.init(scarce);
        try std.testing.expectError(
            error.BaseAllowanceExhausted,
            resident.runtimeObservationWithFuel(a, &fuel),
        );
    }
    const after = try residentCheckpoint(&resident);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
    try std.testing.expectEqualDeep(binding, try bindingOf(&resident));
    try resident.transferCapsule(receipt, .guest_cut);
}

const Lockstep = struct {
    image: []u8,
    prepared: GuestPrepared,
    reference: driver.Driver,
    looping: driver.Driver,

    fn deinit(self: *Lockstep) void {
        self.looping.deinit();
        self.reference.deinit();
        self.prepared.deinit();
        a.free(self.image);
    }
};

fn cloneAnchorLive(owner: *driver.Driver) bool {
    const anchors = (owner.selected.bundle() catch return false).recovery.anchors;
    const session = owner.outer.baseSession() orelse return false;
    var frames = session.frames.entries.iterator();
    while (frames.next()) |entry| for (anchors) |anchor| {
        if (anchor.role == .clone_context and anchor.function == entry.value_ptr.function)
            return true;
    };
    return false;
}

fn cloneValidated(owner: *driver.Driver) !bool {
    if (!cloneAnchorLive(owner)) return false;
    var fuel = roots.fuel();
    const inspection = try @import("semantic/realization.zig").inspectWithFuel(
        a,
        &owner.outer,
        try driver.runtime(owner),
        try owner.realized(),
        &fuel,
    );
    return inspection.clone_contexts != 0;
}

fn startLockstep(reference: *const artifact.Admitted, looping: *const artifact.Admitted) !Lockstep {
    const image = try @import("semantic/capsule_tests.zig").rawCloneGuest();
    errdefer a.free(image);
    var prepared = try GuestPrepared.init(a, image);
    errdefer prepared.deinit();
    const arguments = std.mem.toBytes(@as(u64, 17));
    var pair: [2]driver.Driver = undefined;
    for ([_]*const artifact.Admitted{ reference, looping }, &pair) |selected, *owner| {
        owner.* = try roots.driverStart(&prepared, selected, &arguments);
        var fuel = roots.fuel();
        var initialized = try owner.runOperation(&fuel);
        initialized.deinit();
    }
    return .{ .image = image, .prepared = prepared, .reference = pair[0], .looping = pair[1] };
}

fn stepLockstep(pair: *Lockstep) !bool {
    for ([_]*driver.Driver{ &pair.reference, &pair.looping }) |owner| {
        if (owner.operation == null) {
            const yielded = owner.last_cut.?.status == .yielded;
            var fuel = roots.fuel();
            try owner.submitWithFuel(.{ .advance = .{
                .control = if (yielded) .resume_yield else .none,
                .quantum = 1,
            } }, &fuel);
        }
        var outcome = try owner.pump(1);
        outcome.deinit();
    }
    try std.testing.expectEqual(
        pair.reference.outer.transitions(),
        pair.looping.outer.transitions(),
    );
    return cloneValidated(&pair.reference);
}

test "a looping clone validator fails typed during outer publication" {
    var reference = try roots.compileEdited(unchanged);
    defer reference.deinit();
    var looping = try roots.compileEdited(loopContext);
    defer looping.deinit();
    var pair = try startLockstep(&reference, &looping);
    defer pair.deinit();
    for (0..1 << 20) |_| {
        if (try stepLockstep(&pair)) break;
    } else return error.TestUnexpectedResult;
    const published = try roots.publish(&pair.reference, .outer_execution);
    a.free(published);
    const before = try pair.looping.outer.checkpoint(a);
    defer a.free(before);
    var fuel = Fuel.init(scarce);
    try std.testing.expectError(error.BaseAllowanceExhausted, capsules.publishWithFuel(
        a,
        &pair.looping,
        .outer_execution,
        roots.provenance,
        &fuel,
    ));
    const after = try pair.looping.outer.checkpoint(a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "a looping restore fails typed and an underfueled hydration never consumes custody" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(loopHydrate);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    var session = try roots.start(&prepared, &input);
    defer session.deinit();
    _ = try roots.run(&session, 16);
    var fuel = roots.fuel();
    const checkpoint = try session.checkpointWithFuel(a, &fuel);
    defer a.free(checkpoint);
    const exhausted = error.BaseAllowanceExhausted;
    fuel = Fuel.init(scarce);
    try std.testing.expectError(
        exhausted,
        facade.Session.restoreWithFuel(a, &prepared, checkpoint, prepared.root, &fuel),
    );
    fuel = Fuel.init(scarce);
    try std.testing.expectError(
        exhausted,
        facade.Resident.restoreWithFuel(a, &prepared, checkpoint, prepared.root, &fuel),
    );
    fuel = Fuel.init(scarce);
    try std.testing.expectError(exhausted, capsules.publishWithFuel(
        a,
        &session.driver,
        .guest_cut,
        roots.provenance,
        &fuel,
    ));
    try expectCustodyAfterFuel(image);
}

fn expectCustodyAfterFuel(image: []const u8) !void {
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var pump = try roots.advancedDriver(&guest, &root, 16);
    defer pump.deinit();
    const cut = try roots.publish(&pump, .guest_cut);
    defer a.free(cut);
    var custody: roots.Custody = .{
        .capsule = capsules.reference(cut),
        .target = roots.artifactReference(&root),
    };
    var fuel = Fuel.init(1);
    try std.testing.expectError(error.BaseAllowanceExhausted, roots.restoreSelected(
        &guest,
        &root,
        &root,
        cut,
        custody.verifier(),
        &fuel,
    ));
    try std.testing.expect(!custody.consumed);
    fuel = roots.fuel();
    var restored = try roots.restoreSelected(
        &guest,
        &root,
        &root,
        cut,
        custody.verifier(),
        &fuel,
    );
    defer restored.deinit();
    try std.testing.expect(custody.consumed);
}

fn need(session: *facade.Session, quantum: u64) !u64 {
    var fuel = roots.fuel();
    _ = try session.runWithFuel(quantum, &fuel);
    return roots.ample - fuel.remaining.?;
}

test "each call receives exactly its own fuel and an exhausted call can be retried" {
    const image = try deepImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    const depth = std.mem.toBytes(@as(u64, 64));
    var reference = try roots.start(&prepared, &depth);
    defer reference.deinit();
    var subject = try roots.start(&prepared, &depth);
    defer subject.deinit();
    for (0..24) |_| {
        const required = try need(&reference, 7);
        var short = Fuel.init(required - 1);
        try std.testing.expectError(error.BaseAllowanceExhausted, subject.runWithFuel(7, &short));
        var exact = Fuel.init(required);
        _ = try subject.runWithFuel(7, &exact);
        try std.testing.expectEqual(@as(?u64, 0), exact.remaining);
        const expected = try roots.driverCheckpoint(&reference.driver);
        defer a.free(expected);
        const actual = try roots.driverCheckpoint(&subject.driver);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
}

pub fn deepImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const entry = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const deep = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const count = try e.param(deep, 0);
    const below = try b.variable(e.integer);
    try b.define(deep, try e.when(
        try e.binary(.equal, count, e.zero),
        try b.pure(count),
        try b.bind(
            below,
            try e.call(deep, &.{try e.binary(.integer_sub, count, e.one)}),
            try b.pure(try e.binary(.integer_bit_xor, try b.reference(below), count)),
        ),
    ));
    try b.define(entry, try e.call(deep, &.{try e.param(entry, 0)}));
    return support.encode(b.module(entry, e.unit));
}

fn spinImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const entry = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const spin = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const count = try e.param(spin, 0);
    try b.define(spin, try e.when(
        try e.binary(.equal, count, e.zero),
        try b.pure(count),
        try e.call(spin, &.{try e.binary(.integer_sub, count, e.one)}),
    ));
    try b.define(entry, try e.call(spin, &.{try e.param(entry, 0)}));
    return support.encode(b.module(entry, e.unit));
}

fn sharedImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const tree = try b.reserveSchema();
    const pair = try b.schema(.{ .product = &.{ tree, tree } });
    try b.defineSchema(tree, .{ .sum = &.{ e.integer, pair } });
    const build = try b.declare(&.{e.integer}, tree, &.{}, &.{});
    const hold = try b.declare(&.{ tree, e.integer }, e.integer, &.{}, &.{});
    const entry = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const count = try e.param(build, 0);
    const below = try b.variable(tree);
    const shared = try b.reference(below);
    try b.define(build, try e.when(
        try e.binary(.equal, count, e.zero),
        try b.pure(try e.variant(tree, 0, count)),
        try b.bind(
            below,
            try e.call(build, &.{try e.binary(.integer_sub, count, e.one)}),
            try b.pure(try e.variant(tree, 1, try e.tuple(pair, &.{ shared, shared }))),
        ),
    ));
    const remaining = try e.param(hold, 1);
    try b.define(hold, try e.when(
        try e.binary(.equal, remaining, e.zero),
        try b.pure(remaining),
        try e.call(hold, &.{ try e.param(hold, 0), try e.binary(.integer_sub, remaining, e.one) }),
    ));
    const built = try b.variable(tree);
    try b.define(entry, try b.bind(built, try e.call(build, &.{try e.param(entry, 0)}), try e.call(
        hold,
        &.{ try b.reference(built), try e.param(entry, 0) },
    )));
    return support.encode(b.module(entry, e.unit));
}

pub fn expectPumpedCompletion(session: *facade.Session, quantum: u64) !void {
    var fuel = roots.fuel();
    try session.submitAdvanceWithFuel(.none, quantum, null, &fuel);
    for (0..1 << 24) |_| switch (try session.pump(1 << 12)) {
        .suspended => continue,
        .event => |event| {
            var owned = event;
            owned.deinit();
            return;
        },
        .closed => return error.TestUnexpectedResult,
    };
    return error.TestUnexpectedResult;
}

test "a shared heap DAG completes under enough fuel and when pumped" {
    const image = try sharedImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    var prepared = try approvedPrepared(&root, image);
    defer prepared.deinit();
    const levels = std.mem.toBytes(@as(u64, 20));
    var fueled = try roots.start(&prepared, &levels);
    defer fueled.deinit();
    try std.testing.expect(try roots.run(&fueled, 64) == .progressed);
    try std.testing.expect(try roots.run(&fueled, null) == .completed);
    var pumped = try roots.start(&prepared, &levels);
    defer pumped.deinit();
    try expectPumpedCompletion(&pumped, 64);
    try expectPumpedCompletion(&pumped, std.math.maxInt(u64));
    try std.testing.expect(try roots.run(&pumped, 0) == .completed);
}

test "an outer capsule and an experiment record of an authored root carry no fuel" {
    const image = try askImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var pump = try roots.driverStart(&guest, &root, &input);
    defer pump.deinit();
    var fuel = roots.fuel();
    var initialized = try pump.runOperation(&fuel);
    initialized.deinit();
    try pump.submitWithFuel(.{ .advance = .{ .control = .none, .quantum = 16 } }, &fuel);
    try std.testing.expect(try pump.pump(3) == .suspended);
    const outer = try roots.publish(&pump, .outer_execution);
    defer a.free(outer);
    var envelope = try capsules.read(a, outer);
    defer envelope.deinit();
    try std.testing.expectEqualStrings(capsules.rooted_identity, envelope.value.record.contract);
    var custody: roots.Custody = .{
        .capsule = capsules.reference(outer),
        .target = roots.artifactReference(&root),
    };
    var restored = try roots.restoreSelected(
        &guest,
        &root,
        &root,
        outer,
        custody.verifier(),
        &fuel,
    );
    defer restored.deinit();
    for ([_]*driver.Driver{ &pump, &restored }) |owner| {
        var event = try owner.runOperation(&fuel);
        event.deinit();
    }
    const expected = try roots.driverCheckpoint(&pump);
    defer a.free(expected);
    const actual = try roots.driverCheckpoint(&restored);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
    const produced = try roots.producerOf(&root);
    var runtime = try roots.retain(&root);
    defer runtime.deinit();
    var origin = try experiment.Experiment.initFromRoot(a, image, &runtime, expected, produced);
    defer origin.deinit();
    try std.testing.expect(try origin.pump(2) == .suspended);
    const record = try origin.checkpointOuter(a);
    defer a.free(record);
    var decoded = try projection.decode(experiment.Record, a, record);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("kosmos.runtime-experiment/1", decoded.value.contract);
    var resumed = try experiment.Experiment.restore(a, image, &runtime, record);
    defer resumed.deinit();
}

test "an authored root and its specialized descendant need fuel and complete with it" {
    const image = try support.guestImage();
    defer a.free(image);
    var root = try roots.compileEdited(unchanged);
    defer root.deinit();
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    const approved = [_]artifact.Digest{root.identity};
    var exported = try compiler.exportSourceWithPolicy(a, &root, .{ .approved_roots = &approved });
    defer exported.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bundle = root.content.value;
    const context = compiler.rootContext(bundle.manifest.source, guest.identity(), bundle.hooks);
    const proposal = try roots.specializedProposal(arena.allocator(), &exported, guest, context);
    var candidate = try roots.derived(&root, guest, proposal, &approved);
    defer candidate.deinit();
    for ([_]*const artifact.Admitted{ &root, &candidate }) |selected| {
        var prepared = try roots.prepare(image, selected);
        defer prepared.deinit();
        const lineage = try roots.producerOf(&root);
        try std.testing.expect(lineage_root.same(lineage, prepared.root));
        try std.testing.expectError(error.FuelRequired, facade.Session.start(a, &prepared, &input));
        var session = try roots.start(&prepared, &input);
        defer session.deinit();
        try std.testing.expectError(error.FuelRequired, session.run(1));
        try std.testing.expect(try roots.run(&session, null) == .completed);
    }
}

test "the build lineage runs without fuel with unchanged observations and transitions" {
    var build = try roots.buildRoot();
    defer build.deinit();
    const image = try support.guestImage();
    defer a.free(image);
    var guest = try GuestPrepared.init(a, image);
    defer guest.deinit();
    var pump = try roots.driverStart(&guest, &build, &input);
    defer pump.deinit();
    try std.testing.expect(pump.root == .build);
    var reference = try referenceSession(&build, &guest);
    defer reference.deinit();
    var expected = try support.event(&reference);
    defer expected.deinit();
    var actual = try pumpEvent(&pump, 7);
    defer actual.deinit();
    try expectSameEvent(&reference, &pump, expected.value, actual.value);
    const commands = [_]service.Command{
        .{ .advance = .{ .control = .none, .quantum = 3 } },
        .observe,
        .{ .advance = .{ .control = .none, .quantum = 2 } },
        .project,
    };
    for (commands, [_]?u64{ null, 7, 1, null }) |command, budget| {
        try support.send(&reference, command);
        var next_expected = try support.event(&reference);
        defer next_expected.deinit();
        var next_actual = if (budget == null) try pump.exchange(command) else submitted: {
            try pump.submit(command);
            break :submitted try pumpEvent(&pump, budget);
        };
        defer next_actual.deinit();
        try expectSameEvent(&reference, &pump, next_expected.value, next_actual.value);
    }
}

fn expectSameEvent(
    reference: *const base.Session,
    pump: *const driver.Driver,
    expected: service.Event,
    actual: service.Event,
) !void {
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqual(reference.transitions, pump.outer.transitions());
}

fn referenceSession(build: *const artifact.Admitted, guest: *const GuestPrepared) !base.Session {
    const core = build.core.?;
    const code = core.program.program();
    const entry = code.functions[@intCast(code.roots.entry)];
    const program = try projection.bytesForSchema(
        a,
        guest.core.?.admitted(),
        code.schemas,
        entry.layout.slots[@intCast(entry.inputs[0])],
    );
    defer a.free(program);
    const initial = try projection.encode(service.Initial, a, .{ .arguments = &input });
    defer a.free(initial);
    const arguments = try std.mem.concat(a, u8, &.{ program, initial });
    defer a.free(arguments);
    return base.Session.start(a, &core.executable, arguments, .{
        .effects = code.effects,
    });
}

fn pumpEvent(pump: *driver.Driver, budget: ?u64) !driver.Event {
    for (0..1 << 20) |_| switch (try pump.pump(budget)) {
        .suspended => continue,
        .event => |event| return event,
        .closed => return error.TestUnexpectedResult,
    };
    return error.TestUnexpectedResult;
}

test {
    _ = @import("semantic_root_compiled_tests.zig");
}
