const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const artifact = @import("semantic/artifact.zig");
const compiler = @import("semantic/compiler.zig");
const capsules = @import("semantic/capsule.zig");
const lineage_root = @import("semantic/lineage_root.zig");
const driver = @import("semantic/driver.zig");
const facade = @import("semantic/session.zig");
const projection = @import("semantic/projection.zig");
const support = @import("semantic/test_support.zig");
const Author = @import("semantic/author.zig").Author;
const trusted = @import("semantic/trusted.zig");
const GuestPrepared = @import("base/session.zig").Prepared;
const packaged = @import("packaged_runtime");
const Fuel = lineage_root.Fuel;
const a = std.testing.allocator;
const input = std.mem.toBytes(@as(u64, 37));
const Case = std.meta.Elem(@FieldType(@FieldType(source.ast.Term, "match_sum"), "cases"));

pub fn buildRoot() !artifact.Admitted {
    return artifact.Admitted.init(a, packaged.bytes, artifact.digest(packaged.bytes));
}

pub fn retain(root: *const artifact.Admitted) !trusted.Artifact {
    return (trusted.View{ .core = root.core.? }).retain();
}

pub fn prepare(image: []const u8, root: *const artifact.Admitted) !facade.Prepared {
    var runtime = try retain(root);
    defer runtime.deinit();
    return facade.Prepared.initWithRuntime(a, image, &runtime);
}

pub fn producerOf(root: *const artifact.Admitted) !lineage_root.Root {
    return lineage_root.of(a, .{ .core = root.core.? });
}

pub fn driverStart(
    guest: *const GuestPrepared,
    root: *const artifact.Admitted,
    arguments: []const u8,
) !driver.Driver {
    var runtime = try retain(root);
    defer runtime.deinit();
    return driver.Driver.start(a, guest, &runtime, .{ .arguments = arguments });
}

pub const ample: u64 = 1 << 40;

pub fn fuel() Fuel {
    return Fuel.init(ample);
}

pub fn declared(module: source.ast.Module, build: compiler.SourceBundle) compiler.RootSource {
    var helpers: [4]u64 = undefined;
    for (build.helpers, &helpers) |helper, *entry| entry.* = helper.source.module.entry;
    return .{
        .module = module,
        .roles = build.generic_roles,
        .entries = build.generic_entries,
        .helpers = helpers,
    };
}

const Quanta = enum { sliced, ignored };

fn rewrittenQuantum(e: Author, quantum: u64, quanta: Quanta) !u64 {
    return switch (quanta) {
        .sliced => e.when(
            try e.binary(.less, quantum, e.one),
            try e.b.pure(quantum),
            try e.b.pure(e.one),
        ),
        .ignored => e.b.pure(try e.b.constant(u64, std.math.maxInt(u64))),
    };
}

fn boundedAdvance(e: Author, command: u64, requested: u64, quanta: Quanta) !u64 {
    const b = e.b;
    const advance = try b.reference(requested);
    const bounded = try b.variable(e.integer);
    const quantum = try e.field(advance, 1);
    const sliced = try e.tuple(b.values.items[@intCast(advance)].schema, &.{
        try e.field(advance, 0),
        try b.reference(bounded),
    });
    return b.bind(
        bounded,
        try rewrittenQuantum(e, quantum, quanta),
        try b.pure(try e.variant(command, 0, sliced)),
    );
}

pub fn sliceQuanta(definition: *compiler.SourceDefinition) !void {
    return rewriteQuanta(definition, .sliced);
}

pub fn ignoreQuanta(definition: *compiler.SourceDefinition) !void {
    return rewriteQuanta(definition, .ignored);
}

fn rewriteQuanta(definition: *compiler.SourceDefinition, quanta: Quanta) !void {
    const b = &definition.builder;
    const e = try Author.init(b);
    const command = definition.service.command;
    const variants = b.schemas.items[@intCast(command)].sum;
    const slice = try b.declare(&.{command}, command, &.{}, &.{});
    const cases = try b.allocator().alloc(Case, variants.len);
    for (variants, cases, 0..) |payload, *case, tag| {
        case.variable = try b.variable(payload);
        case.body = if (tag == 0)
            try boundedAdvance(e, command, case.variable, quanta)
        else
            try b.pure(try e.param(slice, 0));
    }
    try b.define(slice, try b.term(.{ .match_sum = .{
        .value = try e.param(slice, 0),
        .cases = cases,
    } }));
    const s = definition.service;
    const requested = try b.variable(command);
    const sliced = try b.variable(command);
    const exchange = try b.term(.{ .perform = .{
        .effect = s.effect,
        .payload = try e.param(s.loop, 2),
    } });
    const bounded = try e.call(slice, &.{try b.reference(requested)});
    const dispatch = try e.call(s.dispatch, &.{
        try e.param(s.loop, 0),
        try e.param(s.loop, 1),
        try b.reference(sliced),
    });
    b.functions.items[@intCast(s.loop)].body = try b.bind(
        requested,
        exchange,
        try b.bind(sliced, bounded, dispatch),
    );
}

pub const Edit = *const fn (*compiler.SourceDefinition) anyerror!void;

pub fn compileEdited(edit: Edit) !artifact.Admitted {
    var build = try buildRoot();
    defer build.deinit();
    var exported = try compiler.exportSource(a, &build);
    defer exported.deinit();
    var definition = try compiler.SourceDefinition.init(a, false, .{});
    defer definition.deinit();
    try edit(&definition);
    const value = declared(definition.module(), exported.value);
    const bytes = try compiler.compileRoot(a, value, .{
        .horos_package = build.content.value.manifest.compiler.horos_package,
    });
    defer a.free(bytes);
    return artifact.Admitted.init(a, bytes, artifact.digest(bytes));
}

test "an authored interpreter root runs and derives only under operator approval" {
    var root = try compileEdited(sliceQuanta);
    defer root.deinit();
    var build = try buildRoot();
    defer build.deinit();
    try expectApproval(&root, &build);
    const image = try support.guestImage();
    defer a.free(image);
    try expectSlicedScheduling(&root, image);
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    try expectDescendant(&root, guest, image);
    try expectSpecializedDescendant(&root, guest, image);
    try expectBoundCheckpoints(&root, &build, image);
    try expectBuildCutStaysBuild(&root, &build, image);
    try expectContractClauses(&root);
    try expectAdmissionClauses(&root);
    try expectUndeclaredHooks(&root);
}

test "the packaged build root satisfies the authored interpreter contract" {
    var build = try buildRoot();
    defer build.deinit();
    var exported = try compiler.exportSource(a, &build);
    defer exported.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const declaration = declared(exported.value.generic.module, exported.value);
    const schemas = try compiler.rootContract(arena.allocator(), declaration);
    try std.testing.expectEqualDeep(exported.schemas, schemas);
    const definition = exported.definition.?;
    try std.testing.expectEqualDeep(compiler.InterfaceSchemas{
        .private = .{
            definition.service.state,
            definition.machine.schema,
            definition.clone.context,
        },
        .fixed = .{
            definition.machine.program,
            definition.machine.state,
            definition.service.command,
            definition.service.event,
        },
    }, schemas);
    try std.testing.expectEqualDeep(
        compiler.contextWithHooks(@splat(3), .{ .control = true }),
        compiler.rootContext(build.content.value.manifest.source, @splat(3), .{ .control = true }),
    );
}

fn expectApproval(root: *const artifact.Admitted, build: *const artifact.Admitted) !void {
    const approved = [_]artifact.Digest{root.identity};
    const policy: compiler.ValidationPolicy = .{ .approved_roots = &approved };
    const unrelated = [_]artifact.Digest{build.identity};
    try std.testing.expectError(error.UnapprovedRoot, compiler.validate(a, root));
    try std.testing.expectError(error.UnapprovedRoot, compiler.validateWithPolicy(a, root, .{
        .approved_roots = &unrelated,
    }));
    try std.testing.expectError(error.UnapprovedRoot, compiler.exportSource(a, root));
    try std.testing.expectError(error.UnsupportedSource, compiler.exportBuiltinSource(a, root));
    try compiler.validateWithPolicy(a, root, policy);
    try std.testing.expectError(
        error.InvalidAncestor,
        compiler.validateAgainstWithPolicy(a, root, build, policy),
    );
    try std.testing.expectEqual(root.identity, compiler.approvedRootIdentity(root));
    try compiler.validateWithPolicy(a, build, policy);
    var exported = try compiler.exportSourceWithPolicy(a, root, policy);
    defer exported.deinit();
    try std.testing.expect(exported.definition == null);
    try std.testing.expectEqual(root.content.value.manifest.source, exported.value.emitter);
    try std.testing.expectEqual(exported.value.generic.digest, exported.value.selected.digest);
    try std.testing.expectEqual(@as(usize, 0), exported.value.generic_pure_entries.len);
    var reference = try compiler.exportSource(a, build);
    defer reference.deinit();
    try std.testing.expectEqualDeep(reference.schemas, exported.schemas);
    try std.testing.expect(!std.mem.eql(u8, &reference.value.emitter, &exported.value.emitter));
}

fn checkpoint(session: *facade.Session) ![]u8 {
    var tank = fuel();
    return session.checkpointWithFuel(a, &tank);
}

pub fn start(prepared: *const facade.Prepared, arguments: []const u8) !facade.Session {
    var tank = fuel();
    return facade.Session.startWithFuel(a, prepared, arguments, &tank);
}

pub fn run(session: *facade.Session, quantum: ?u64) !facade.Observation {
    var tank = fuel();
    return session.runWithFuel(quantum, &tank);
}

fn sameCheckpoint(left: *facade.Session, right: *facade.Session) !bool {
    const expected = try checkpoint(left);
    defer a.free(expected);
    const actual = try checkpoint(right);
    defer a.free(actual);
    return std.mem.eql(u8, expected, actual);
}

fn expectSlicedScheduling(root: *const artifact.Admitted, image: []const u8) !void {
    var sliced = try prepare(image, root);
    defer sliced.deinit();
    var generic = try facade.Prepared.init(a, image);
    defer generic.deinit();
    try std.testing.expectError(error.FuelRequired, facade.Session.start(a, &sliced, &input));
    var authored = try start(&sliced, &input);
    defer authored.deinit();
    var stepped = try facade.Session.start(a, &generic, &input);
    defer stepped.deinit();
    var batched = try facade.Session.start(a, &generic, &input);
    defer batched.deinit();
    _ = try run(&authored, 5);
    _ = try stepped.run(1);
    _ = try batched.run(5);
    try std.testing.expect(try sameCheckpoint(&stepped, &authored));
    try std.testing.expect(!try sameCheckpoint(&batched, &authored));
    try std.testing.expectError(error.FuelRequired, authored.run(5));
    try std.testing.expectError(error.FuelRequired, authored.checkpoint(a));
    const completed = try run(&authored, null);
    const reference = try batched.run(null);
    try std.testing.expect(completed == .completed and reference == .completed);
    try std.testing.expect(try sameCheckpoint(&batched, &authored));
}

pub fn complete(session: *facade.Session, quantum: u64) !facade.Observation {
    for (0..1 << 20) |_| {
        const observed = try run(session, quantum);
        if (observed != .progressed) return observed;
    }
    return error.TestUnexpectedResult;
}

pub fn derived(
    root: *const artifact.Admitted,
    guest: *const data.program_image.Admitted,
    proposal: compiler.Proposal,
    approved: []const artifact.Digest,
) !artifact.Admitted {
    const bytes = try compiler.derive(a, root, guest, proposal, .{
        .horos_package = root.content.value.manifest.compiler.horos_package,
        .approved_roots = approved,
    });
    defer a.free(bytes);
    return artifact.Admitted.init(a, bytes, artifact.digest(bytes));
}

fn expectDescendant(
    root: *const artifact.Admitted,
    guest: *const data.program_image.Admitted,
    image: []const u8,
) !void {
    const approved = [_]artifact.Digest{root.identity};
    const policy: compiler.ValidationPolicy = .{ .approved_roots = &approved };
    var exported = try compiler.exportSourceWithPolicy(a, root, policy);
    defer exported.deinit();
    const proposal: compiler.Proposal = .{
        .selected = exported.value.selected.module,
        .steps = &.{},
    };
    try std.testing.expectError(error.UnapprovedRoot, derived(root, guest, proposal, &.{}));
    var candidate = try derived(root, guest, proposal, &approved);
    defer candidate.deinit();
    try compiler.validateAgainstWithPolicy(a, &candidate, root, policy);
    try std.testing.expectError(
        error.UnapprovedRoot,
        compiler.validateAgainst(a, &candidate, root),
    );
    try std.testing.expectError(error.UnapprovedRoot, compiler.validate(a, &candidate));
    try std.testing.expectEqual(root.identity, compiler.approvedRootIdentity(&candidate));
    try std.testing.expectEqual(
        root.content.value.manifest.source,
        candidate.content.value.manifest.source,
    );
    var descendant = try compiler.exportSourceWithPolicy(a, &candidate, policy);
    defer descendant.deinit();
    try std.testing.expectEqualDeep(exported.schemas, descendant.schemas);
    try std.testing.expectEqual(root.identity, descendant.value.lineage.?.root);
    try expectLineageHydration(root, &candidate, image);
}

pub fn advancedDriver(
    prepared: *const GuestPrepared,
    selected: *const artifact.Admitted,
    quantum: u64,
) !driver.Driver {
    var pump = try driverStart(prepared, selected, &input);
    errdefer pump.deinit();
    var tank = fuel();
    var initialized = try pump.runOperation(&tank);
    initialized.deinit();
    const command: @import("semantic/service.zig").Command = .{ .advance = .{
        .control = .none,
        .quantum = quantum,
    } };
    var cut = try pump.exchangeWithFuel(command, &tank);
    cut.deinit();
    return pump;
}

pub fn publish(pump: *driver.Driver, kind: capsules.Kind) ![]u8 {
    var tank = fuel();
    return capsules.publishWithFuel(a, pump, kind, provenance, &tank);
}

pub fn rehydrate(pump: *driver.Driver, target: *const artifact.Admitted) !driver.Driver {
    var tank = fuel();
    var runtime = try retain(target);
    defer runtime.deinit();
    return capsules.rehydrateWithCodeAndFuel(a, pump, &runtime, null, &tank);
}

pub fn driverCheckpoint(pump: *driver.Driver) ![]u8 {
    var tank = fuel();
    return pump.checkpointWithFuel(a, &tank);
}

pub fn restoreSelected(
    guest: *const GuestPrepared,
    producer: *const artifact.Admitted,
    next: *const artifact.Admitted,
    bytes: []const u8,
    verifier: capsules.Verifier,
    tank: *Fuel,
) !driver.Driver {
    var origin_runtime = try retain(producer);
    defer origin_runtime.deinit();
    var target_runtime = try retain(next);
    defer target_runtime.deinit();
    return capsules.restoreWithCodeAndFuel(
        a,
        guest,
        &origin_runtime,
        &target_runtime,
        bytes,
        verifier,
        null,
        tank,
    );
}

pub fn hydrate(
    prepared: *const GuestPrepared,
    origin: *const artifact.Admitted,
    target: *const artifact.Admitted,
    cut: []const u8,
) !driver.Driver {
    var custody: Custody = .{
        .capsule = capsules.reference(cut),
        .target = artifactReference(target),
    };
    var tank = fuel();
    return restoreSelected(
        prepared,
        origin,
        target,
        cut,
        custody.verifier(),
        &tank,
    );
}

pub fn expectRefused(
    prepared: *const GuestPrepared,
    origin: *const artifact.Admitted,
    target: *const artifact.Admitted,
    cut: []const u8,
) !void {
    var custody: Custody = .{
        .capsule = capsules.reference(cut),
        .target = artifactReference(target),
    };
    var tank = fuel();
    try std.testing.expectError(error.RootMismatch, restoreSelected(
        prepared,
        origin,
        target,
        cut,
        custody.verifier(),
        &tank,
    ));
    try std.testing.expect(!custody.consumed);
}

fn expectLineageHydration(
    root: *const artifact.Admitted,
    descendant: *const artifact.Admitted,
    image: []const u8,
) !void {
    var prepared = try GuestPrepared.init(a, image);
    defer prepared.deinit();
    var pump = try advancedDriver(&prepared, root, 5);
    defer pump.deinit();
    const state = try driverCheckpoint(&pump);
    defer a.free(state);
    const cut = try publish(&pump, .guest_cut);
    defer a.free(cut);
    var lowered = try hydrate(&prepared, root, descendant, cut);
    defer lowered.deinit();
    const back = try publish(&lowered, .guest_cut);
    defer a.free(back);
    var envelope = try capsules.read(a, back);
    defer envelope.deinit();
    try std.testing.expectEqualDeep(
        @as(?capsules.Reference, artifactReference(root)),
        try capsules.producingRoot(envelope.value.record),
    );
    var raised = try hydrate(&prepared, descendant, root, back);
    try expectRestored(&raised, state);
    var switched = try rehydrate(&pump, descendant);
    try expectRestored(&switched, state);
}

pub fn specializedProposal(
    arena: std.mem.Allocator,
    exported: *const compiler.ExportedSource,
    guest: *const data.program_image.Admitted,
    context: source.specialize.Context,
) !compiler.Proposal {
    const Argument = std.meta.Elem(@FieldType(source.specialize.Request, "arguments"));
    const arguments = try arena.dupe(Argument, &.{ .{ .known = .{
        .schema = exported.schemas.fixed[0],
        .bytes = try projection.programBytes(arena, guest),
    } }, .dynamic });
    const request: source.specialize.Request = .{
        .function = exported.value.selected.module.entry,
        .arguments = arguments,
        .context = context,
        .policy = .{ .work = 8_000_000, .keys_per_function = 1, .depth = 1024 },
    };
    const specialized = try arena.create(source.specialize.Output);
    specialized.* = try source.specialize.specialize(
        arena,
        exported.value.selected.module,
        request,
    );
    const steps = try arena.alloc(source.relation.Step, 1);
    steps[0] = .{ .successor = specialized.module(), .rule = .{ .specialization = .{
        .request = request,
        .entry = specialized.entry,
        .functions = specialized.functions.items,
        .values = specialized.value_proofs.items,
        .terms = specialized.term_proofs.items,
    } } };
    return .{ .selected = specialized.module(), .steps = steps };
}

fn expectSpecializedDescendant(
    root: *const artifact.Admitted,
    guest: *const data.program_image.Admitted,
    image: []const u8,
) !void {
    const approved = [_]artifact.Digest{root.identity};
    const policy: compiler.ValidationPolicy = .{ .approved_roots = &approved };
    var exported = try compiler.exportSourceWithPolicy(a, root, policy);
    defer exported.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const bundle = root.content.value;
    const context = compiler.rootContext(bundle.manifest.source, guest.identity(), bundle.hooks);
    const proposal = try specializedProposal(arena.allocator(), &exported, guest, context);
    var candidate = try derived(root, guest, proposal, &approved);
    defer candidate.deinit();
    try compiler.validateAgainstWithPolicy(a, &candidate, root, policy);
    try std.testing.expect(!artifact.hasProgramArgument(candidate.content.value));
    var specialized = try prepare(image, &candidate);
    defer specialized.deinit();
    var authored = try prepare(image, root);
    defer authored.deinit();
    var actual = try start(&specialized, &input);
    defer actual.deinit();
    var expected = try start(&authored, &input);
    defer expected.deinit();
    _ = try run(&actual, 5);
    _ = try run(&expected, 5);
    try std.testing.expect(try sameCheckpoint(&expected, &actual));
    var mismatched = proposal;
    const steps = try arena.allocator().dupe(source.relation.Step, proposal.steps);
    steps[0].rule.specialization.request.context = compiler.contextWithHooks(
        guest.identity(),
        bundle.hooks,
    );
    mismatched.steps = steps;
    var forged = try derived(root, guest, mismatched, &approved);
    defer forged.deinit();
    try std.testing.expectError(
        error.InvalidRealization,
        compiler.validateAgainstWithPolicy(a, &forged, root, policy),
    );
}

pub const provenance: capsules.Provenance = .{
    .execution = @splat(21),
    .custody = @splat(22),
    .publication = null,
};

pub const Custody = struct {
    capsule: capsules.Reference,
    target: capsules.Reference,
    consumed: bool = false,
    fn claim(
        context: *anyopaque,
        actual: capsules.Reference,
        record: capsules.Record,
        target: capsules.Reference,
    ) capsules.ClaimError!void {
        const self: *@This() = @ptrCast(@alignCast(context));
        if (self.consumed or !std.meta.eql(self.capsule, actual) or
            !std.meta.eql(self.target, target) or
            !std.meta.eql(record.provenance, provenance)) return error.UnauthorizedCapsule;
        self.consumed = true;
    }
    pub fn verifier(self: *@This()) capsules.Verifier {
        return .{ .context = self, .claim = claim };
    }
};

pub fn artifactReference(selected: *const artifact.Admitted) capsules.Reference {
    return .{ .digest = selected.identity, .bytes = selected.core.?.encoded_length };
}

pub fn expectRestored(restored: *driver.Driver, expected: []const u8) !void {
    defer restored.deinit();
    const actual = try driverCheckpoint(restored);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
}

fn expectBoundCheckpoints(
    root: *const artifact.Admitted,
    build: *const artifact.Admitted,
    image: []const u8,
) !void {
    var prepared = try GuestPrepared.init(a, image);
    defer prepared.deinit();
    var pump = try advancedDriver(&prepared, root, 5);
    defer pump.deinit();
    try std.testing.expectEqual(@as(u64, 1), pump.last_cut.?.guest_work);
    const state = try driverCheckpoint(&pump);
    defer a.free(state);
    const outer = try publish(&pump, .outer_execution);
    defer a.free(outer);
    var custody: Custody = .{
        .capsule = capsules.reference(outer),
        .target = artifactReference(root),
    };
    var tank = fuel();
    try std.testing.expectError(error.IncompatibleRuntime, restoreSelected(
        &prepared,
        root,
        build,
        outer,
        custody.verifier(),
        &tank,
    ));
    try std.testing.expectError(
        error.InvalidCapsule,
        restoreSelected(&prepared, build, build, outer, custody.verifier(), &tank),
    );
    var restored = try restoreSelected(
        &prepared,
        root,
        root,
        outer,
        custody.verifier(),
        &tank,
    );
    try expectRestored(&restored, state);
    const cut = try publish(&pump, .guest_cut);
    defer a.free(cut);
    var envelope = try capsules.read(a, cut);
    defer envelope.deinit();
    try std.testing.expectEqualStrings(capsules.rooted_identity, envelope.value.record.contract);
    try std.testing.expectEqualDeep(
        @as(?capsules.Reference, artifactReference(root)),
        try capsules.producingRoot(envelope.value.record),
    );
    try expectRefused(&prepared, root, build, cut);
    try expectForeignRootRefused(&prepared, root, cut);
    try std.testing.expectError(error.RootMismatch, rehydrate(&pump, build));
    var hydrated = try hydrate(&prepared, root, root, cut);
    try expectRestored(&hydrated, state);
}

fn expectForeignRootRefused(
    prepared: *const GuestPrepared,
    root: *const artifact.Admitted,
    cut: []const u8,
) !void {
    var foreign = try compileEdited(ignoreQuanta);
    defer foreign.deinit();
    try std.testing.expect(!std.mem.eql(
        u8,
        &root.content.value.manifest.source,
        &foreign.content.value.manifest.source,
    ));
    try expectRefused(prepared, root, &foreign, cut);
}

fn expectBuildCutStaysBuild(
    root: *const artifact.Admitted,
    build: *const artifact.Admitted,
    image: []const u8,
) !void {
    var prepared = try GuestPrepared.init(a, image);
    defer prepared.deinit();
    var pump = try advancedDriver(&prepared, build, 5);
    defer pump.deinit();
    const state = try pump.checkpoint(a);
    defer a.free(state);
    const cut = try capsules.publish(a, &pump, .guest_cut, provenance);
    defer a.free(cut);
    var envelope = try capsules.read(a, cut);
    defer envelope.deinit();
    const record = envelope.value.record;
    try std.testing.expectEqualStrings(capsules.identity, record.contract);
    try std.testing.expectEqualDeep(
        @as([]const capsules.Reference, &.{ artifactReference(build), record.guest.image }),
        record.dependencies,
    );
    try std.testing.expectEqual(null, try capsules.producingRoot(record));
    try expectRefused(&prepared, build, root, cut);
    try std.testing.expectError(error.RootMismatch, rehydrate(&pump, root));
    var hydrated = try hydrate(&prepared, build, build, cut);
    try expectRestored(&hydrated, state);
}

fn rejected(bundle: artifact.Bundle, expected: anyerror) !void {
    const bytes = try artifact.encode(a, bundle);
    defer a.free(bytes);
    var candidate = try artifact.Admitted.init(a, bytes, artifact.digest(bytes));
    defer candidate.deinit();
    const approved = [_]artifact.Digest{candidate.identity};
    try std.testing.expectError(expected, compiler.validateWithPolicy(a, &candidate, .{
        .approved_roots = &approved,
    }));
}

fn inadmissible(bundle: artifact.Bundle, expected: anyerror) !void {
    const bytes = try artifact.encode(a, bundle);
    defer a.free(bytes);
    try std.testing.expectError(expected, artifact.Admitted.init(a, bytes, artifact.digest(bytes)));
}

fn amended(
    arena: std.mem.Allocator,
    bundle: artifact.Bundle,
    evidence: compiler.RootEvidence,
) !artifact.Bundle {
    var changed = bundle;
    changed.evidence = try compiler.encodeRootEvidence(arena, evidence);
    changed.manifest.source = try compiler.rootSourceDigest(evidence.source);
    return changed;
}

fn redirectedBridge(
    arena: std.mem.Allocator,
    evidence: compiler.RootEvidence,
) !compiler.RootEvidence {
    var changed = evidence;
    const effects = try arena.dupe(data.program.Effect, evidence.source.module.effects);
    effects[0].payload = effects[0].result;
    changed.source.module.effects = effects;
    return changed;
}

fn misassignedRole(
    arena: std.mem.Allocator,
    evidence: compiler.RootEvidence,
) !compiler.RootEvidence {
    var changed = evidence;
    const roles = try arena.dupe(compiler.SourceRole, evidence.source.roles);
    for (roles) |*role| if (role.role == .committed_machine) {
        role.role = .committed_service;
        break;
    };
    changed.source.roles = roles;
    return changed;
}

fn expectContractClauses(root: *const artifact.Admitted) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const bundle = root.content.value;
    const evidence = try compiler.decodeRootEvidence(scratch, bundle.evidence, 64_000_000);
    var changed = bundle;
    changed.manifest.source[0] ^= 1;
    try rejected(changed, error.UnsupportedSource);
    changed = bundle;
    changed.guest = artifact.digest("guest");
    changed.specialization = artifact.digest("specialization");
    try rejected(changed, error.InvalidRealization);
    var entry = evidence;
    entry.source.entries.service = evidence.source.roles[0].function;
    try rejected(try amended(scratch, bundle, entry), error.InvalidEntry);
    try rejected(
        try amended(scratch, bundle, try redirectedBridge(scratch, evidence)),
        error.InvalidBridge,
    );
    var storage = evidence;
    storage.source.helpers[1] = evidence.source.helpers[0];
    try rejected(try amended(scratch, bundle, storage), error.InvalidHelper);
    var projector = evidence;
    projector.source.helpers[0] = evidence.source.helpers[1];
    try rejected(try amended(scratch, bundle, projector), error.InvalidHelper);
    try std.testing.expectError(error.InvalidHelper, compiler.compileRoot(a, projector.source, .{
        .horos_package = bundle.manifest.compiler.horos_package,
    }));
    const misassigned = try misassignedRole(scratch, evidence);
    try rejected(try amended(scratch, bundle, misassigned), error.InvalidRecovery);
    const options: compiler.RootOptions = .{
        .horos_package = bundle.manifest.compiler.horos_package,
    };
    try std.testing.expectError(
        error.InvalidRecovery,
        compiler.compileRoot(a, misassigned.source, options),
    );
}

fn unprofiledImage() ![]u8 {
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .u64, .{ .internal = .{
            .computation = .{ .parameters = &.{1}, .result = 1 },
        } } },
        .constants = &.{},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{0},
            .layout = .{ .slots = &.{1} },
            .result = 1,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &.{},
            .terminator = .{ .return_value = 0 },
        }},
    };
    const bytes = try a.alloc(u8, try data.program_image.encodedLength(program));
    errdefer a.free(bytes);
    _ = try data.program_image.encode(a, program, bytes);
    return bytes;
}

fn expectAdmissionClauses(root: *const artifact.Admitted) !void {
    const bundle = root.content.value;
    var changed = bundle;
    changed.manifest.inventory.instructions += 1;
    try inadmissible(changed, error.InvalidInventory);
    const unprofiled = try unprofiledImage();
    defer a.free(unprofiled);
    changed = bundle;
    changed.recovery.projector.image = unprofiled;
    try inadmissible(changed, error.UnsupportedBaseSchema);
    var program = root.program.program();
    const constants = try a.dupe(data.program.Literal, program.constants);
    defer a.free(constants);
    var literal: [8]u8 = undefined;
    for (constants) |*constant| {
        if (program.schemas[@intCast(constant.schema)] != .u64) continue;
        @memcpy(&literal, constant.bytes);
        literal[0] ^= 1;
        constant.bytes = &literal;
        break;
    }
    program.constants = constants;
    const image = try a.alloc(u8, try data.program_image.encodedLength(program));
    defer a.free(image);
    _ = try data.program_image.encode(a, program, image);
    const checked = try data.program_image.Admitted.decode(a, image);
    defer checked.deinit();
    changed = bundle;
    changed.image = image;
    changed.manifest.image = checked.identity();
    try rejected(changed, error.InvalidCorrespondence);
}

fn expectUndeclaredHooks(root: *const artifact.Admitted) !void {
    var changed = root.content.value;
    changed.hooks = .{ .control = true };
    try rejected(changed, error.InvalidHooks);
}
