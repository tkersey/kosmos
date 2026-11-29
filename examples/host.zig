// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("kosmos");
const horos = @import("horos");
const protocol = horos.data.invocation;
const Host = kosmos.Host;
const Capsule = kosmos.Capsule;
const a = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const provenance: Capsule.Provenance = .{
    .execution = @splat(1),
    .custody = @splat(2),
    .publication = null,
};

fn guest() ![]u8 {
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const integer = try b.scalar(u64);
    const unit = try b.scalar(void);
    const asking = try b.effect(.{
        .identity = "example/number",
        .payload = unit,
        .result = integer,
    });
    const entry = try b.declare(&.{integer}, integer, &.{asking}, &.{});
    const nothing = try b.constant(void, {});
    const answer = try b.variable(integer);
    const sum = try b.value(.{ .schema = integer, .expression = .{ .primitive = .{
        .opcode = .integer_add,
        .operands = &.{ try b.reference(b.parameter(entry, 0)), try b.reference(answer) },
        .failures = &.{.{ .kind = .arithmetic_overflow, .value = try b.failureLiteral(nothing) }},
    } } });
    const asked = try b.term(.{ .perform = .{ .effect = asking, .payload = nothing } });
    try b.define(entry, try b.bind(answer, asked, try b.pure(sum)));
    var compiled = try horos.program.compile(a, b.module(entry, unit));
    defer compiled.deinit();
    const bytes = try a.alloc(u8, try horos.data.program_image.encodedLength(compiled.program));
    errdefer a.free(bytes);
    _ = try compiled.encode(a, bytes);
    return bytes;
}

fn number(value: u64) [8]u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u64, value));
}

fn digestOf(bytes: []const u8) kosmos.Digest {
    var digest: kosmos.Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

const Published = struct {
    outcome: protocol.Owned(protocol.Outcome),
    receipt: ?kosmos.Checkpoint,

    fn read(publication: kosmos.Publication) !Published {
        defer a.free(publication.outcome.encoded);
        const outcome = try protocol.decode(protocol.Outcome, a, publication.outcome.encoded);
        return .{ .outcome = outcome, .receipt = publication.checkpoint };
    }
    fn deinit(self: *Published) void {
        if (self.receipt) |receipt| a.free(receipt.state);
        self.outcome.deinit();
    }
};

fn publish(
    host: *Host,
    resident: kosmos.Resident,
    control: kosmos.Control,
    quantum: ?u64,
) !Published {
    const options: kosmos.Publish = .{ .quantum = quantum, .checkpoint = .receipt };
    return .read(try host.publish(resident, .{ .encoded = a }, control, options).result);
}

fn reply(request: []const u8, value: u64) ![]u8 {
    var decoded = try protocol.decode(protocol.Request, a, request);
    defer decoded.deinit();
    const bytes = number(value);
    const result: protocol.Result = .{
        .request_identity = decoded.value.request_identity,
        .value = &bytes,
    };
    return protocol.encodeOwned(protocol.Result, a, result);
}

fn expectSum(published: Published, expected: u64) !void {
    try std.testing.expectEqualSlices(u8, &number(expected), published.outcome.value.completed);
}

fn pumpToCut(host: *Host, resident: kosmos.Resident) !kosmos.Cut {
    for (0..1024) |_| switch (try host.pump(resident, 1 << 10).result) {
        .cut => |cut| return cut,
        .suspended => {},
        else => return error.UnexpectedPump,
    };
    return error.PumpBoundExhausted;
}

const Owner = struct {
    decision: Capsule.SwitchDecision,

    fn publish(
        context: *anyopaque,
        _: Capsule.Binding,
        _: []const u8,
        _: []const u8,
    ) Capsule.SwitchDecision {
        const self: *Owner = @ptrCast(@alignCast(context));
        return self.decision;
    }
    fn owner(self: *Owner) Capsule.SwitchOwner {
        return .{ .context = self, .publish = Owner.publish };
    }
};

fn claim(
    _: *anyopaque,
    _: Capsule.Reference,
    _: Capsule.Record,
    _: Capsule.Reference,
) Capsule.ClaimError!void {}

const Example = struct {
    host: *Host,
    image: []u8,
    arena: std.heap.ArenaAllocator,
    prepared: kosmos.Prepared,
    core: kosmos.Prepared,
    runtime: kosmos.RuntimeArtifact,
    identity: kosmos.Digest,
    encoded: []u8,
    requested: Published,
    answer: []u8,
    context: u8 = 0,

    fn init(self: *Example) !void {
        const capacities: Host.Capacities = .{
            .prepared = 4,
            .resident = 4,
            .runtime = 4,
            .experiment = 2,
        };
        self.host = try Host.create(a, capacities);
        self.image = try guest();
        self.arena = .init(a);
        self.prepared = try self.host.prepare(a, self.image, .direct);
        self.core = try self.host.derive(self.prepared, .core);
        self.runtime = try self.host.retainRuntime(self.prepared);
        self.identity = try self.host.artifactIdentity(self.runtime);
        self.encoded = try self.host.encodeRuntime(self.runtime, a);
        try expectEqual(self.identity, digestOf(self.encoded));
        try self.host.releaseResident(try self.host.start(
            self.prepared,
            a,
            &number(40),
            null,
        ).result);
        const resident = try self.host.start(self.prepared, a, &number(40), null).result;
        const running = try self.host.residentRuntime(resident);
        try expectEqual(self.identity, try self.host.artifactIdentity(running));
        try self.host.releaseRuntime(running);
        try expectEqual(.direct, try self.host.residentRealization(resident));
        self.requested = try publish(self.host, resident, .none, null);
        self.answer = try reply(self.requested.outcome.value.requested.request, 2);
        const held = (try self.host.checkpoint(resident, a, null).result).state;
        defer a.free(held);
        try std.testing.expectEqualSlices(u8, self.state(), held);
        try self.host.transferCheckpoint(resident, self.requested.receipt.?);
    }
    fn deinit(self: *Example) void {
        a.free(self.answer);
        self.requested.deinit();
        a.free(self.encoded);
        self.arena.deinit();
        a.free(self.image);
        self.host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    }
    fn producer(self: *const @This()) kosmos.ProducingRoot {
        return self.requested.receipt.?.producer;
    }

    fn state(self: *const Example) []const u8 {
        return self.requested.receipt.?.state;
    }
    fn verifier(self: *Example) Capsule.Verifier {
        return .{ .context = &self.context, .claim = claim };
    }

    fn artifact(self: *Example) !void {
        const host = self.host;
        const manifest = try host.runtimeManifest(self.runtime, a);
        defer a.free(manifest.text);
        try expectEqual(manifest.hooks.enabled(), try host.hooksEnabled(self.prepared));
        const program = try host.runtimeImage(self.runtime, a);
        defer a.free(program);
        try expectEqual(manifest.code_bytes, program.len);
        const copy = try host.copyRuntime(self.runtime);
        try host.validateRuntime(copy, a, .{});
        try host.validateRuntimeAgainst(copy, self.runtime, a, .{});
        try host.releaseRuntime(copy);
        const compiled = try kosmos.Compiler.compile(a, null, .{});
        defer a.free(compiled);
        try expectEqual(self.identity, digestOf(compiled));
    }

    fn views(self: *Example) !void {
        const host = self.host;
        const restored = try host.restore(
            self.prepared,
            a,
            self.state(),
            self.producer(),
            null,
        ).result;
        const taken = (try host.takeCheckpoint(restored, a, null).result).state;
        defer a.free(taken);
        try std.testing.expectEqualSlices(u8, self.state(), taken);
        const scope: kosmos.Views.Scope = .{
            .checkpoint = digestOf(self.state()),
            .execution = @splat(3),
            .guest_revision = 1,
            .realization_revision = 0,
            .disclosure = @splat(4),
        };
        const view = try host.inspect(self.prepared, a, self.state(), scope, null);
        defer a.free(view);
        const detailed = try host.inspectDetailed(self.prepared, a, self.state(), scope, .{});
        defer a.free(detailed);
        const schemas = [_][]u8{ try kosmos.Views.schema(a), try kosmos.Views.detailedSchema(a) };
        defer for (schemas) |schema| a.free(schema);
        try expect(view.len > 0 and detailed.len > view.len and schemas[0].len < schemas[1].len);
    }

    fn switching(self: *Example) !void {
        const host = self.host;
        const restored = try host.restore(self.core, a, self.state(), self.producer(), null).result;
        const observed = try host.runtimeObservation(restored, a, null).result;
        a.free(observed.observation);
        const binding = try host.runtimeBinding(restored, null).result;
        try expectEqual(binding.guest_revision, observed.binding.guest_revision);
        var uncertain: Owner = .{ .decision = .uncertain };
        const runtime = self.runtime;
        const owner = uncertain.owner();
        const switched = try host.realize(
            restored,
            binding,
            runtime,
            provenance,
            owner,
            .{},
            null,
        ).result;
        try expectEqual(.uncertain, switched);
        var committed: Owner = .{ .decision = .committed };
        try expectEqual(.committed, try host.resolveRealization(restored, committed.owner()));
        try host.beginAdvance(restored, .{ .reply = self.answer }, 1 << 20, null).result;
        try expectEqual(.completed, (try pumpToCut(host, restored)).status);
        var completed = try publish(host, restored, .none, 0);
        defer completed.deinit();
        try expectSum(completed, 42);
        try host.close(restored);
    }

    fn capsules(self: *Example) !void {
        const host = self.host;
        const holder = try host.restore(self.core, a, self.state(), self.producer(), null).result;
        const cut = try host.publishCapsule(holder, a, .guest_cut, provenance, null).result;
        defer a.free(cut.capsule);
        try host.transferCapsule(holder, cut, .guest_cut);
        const envelope = try Capsule.read(self.arena.allocator(), cut.capsule);
        try std.testing.expectEqualSlices(u8, self.state(), envelope.checkpoint);
        const moved = try host.restoreCapsule(
            self.core,
            a,
            cut.capsule,
            self.verifier(),
            null,
            .{},
            null,
        ).result;
        try host.beginAdvance(moved, .{ .reply = self.answer }, 1 << 20, null).result;
        try expect(try host.pump(moved, 1).result == .suspended);
        const outer = try host.publishCapsule(moved, a, .outer_execution, provenance, null).result;
        defer a.free(outer.capsule);
        const pending_command = (try Capsule.read(self.arena.allocator(), outer.capsule)).command;
        const command = try Capsule.readCommand(self.arena.allocator(), pending_command);
        try expect(command == .advance);
        const outer_view = try host.inspectOuter(self.core, a, outer.capsule, .{}, @splat(5));
        defer a.free(outer_view);
        const outer_schema = try Capsule.outerViewSchema(a);
        defer a.free(outer_schema);
        try expect(outer_view.len > 0 and outer_schema.len > 0);
        const copy = try host.restoreCapsule(
            self.core,
            a,
            outer.capsule,
            self.verifier(),
            null,
            .{},
            null,
        ).result;
        try host.releaseResident(copy);
        _ = try pumpToCut(host, moved);
        var resumed = try publish(host, moved, .none, 0);
        defer resumed.deinit();
        try expectSum(resumed, 42);
        try host.close(moved);
    }

    fn experiments(self: *Example) !void {
        const host = self.host;
        const experiment = try host.startExperiment(
            self.runtime,
            a,
            self.image,
            self.state(),
            self.producer(),
        );
        try finish(host, experiment);
        try host.beginExperiment(experiment, .{ .answer = &number(2) }, 1 << 20, null).result;
        try finish(host, experiment);
        const segment = try host.experimentSegment(experiment, a);
        defer for ([_][]u8{ segment.checkpoint, segment.observation }) |bytes| a.free(bytes);
        try expectEqual(.ready, (try host.experimentStatus(experiment)).phase);
        const recorded = try host.checkpointExperiment(experiment, a);
        defer a.free(recorded);
        try host.releaseExperiment(experiment);
        const runtime = self.runtime;
        try host.releaseExperiment(try host.restoreExperiment(
            runtime,
            a,
            self.image,
            recorded,
        ));
    }

    fn construction(self: *Example) !void {
        const host = self.host;
        const arena = self.arena.allocator();
        const exported = try kosmos.Compiler.exportSource(arena, self.encoded, self.identity, .{});
        try self.authored(exported.source.lowering);
        const proposal: kosmos.Compiler.RecordProposal = .{
            .selected = exported.source.lowering.selected.module,
            .steps = &.{},
        };
        const references = try kosmos.Compiler.sourceReferences(arena, proposal.selected);
        try expectEqual(exported.source.lowering.selected.digest, references.source);
        const runtime = self.runtime;
        const derived = try host.deriveRecord(runtime, a, self.image, proposal, .{});
        defer a.free(derived);
        const candidate = try host.admitRuntime(a, derived, digestOf(derived));
        try host.validateRuntimeAgainst(candidate, self.runtime, a, .{});
        const successor = try kosmos.Compiler.exportSource(arena, derived, digestOf(derived), .{});
        try expect(successor.source.lowering.lineage != null);
        try expectEqual(self.identity, successor.approved_root);
        try expectEqual(successor.approved_root, try host.approvedRootIdentity(candidate));
        try expectEqual(self.identity, try host.approvedRootIdentity(runtime));
        try self.residentSwitches(candidate, digestOf(derived));
        const rewritten = try host.prepareWithRuntime(a, self.image, candidate, .{});
        const trial = try host.start(rewritten, a, &number(40), null).result;
        var pending = try publish(host, trial, .none, null);
        defer pending.deinit();
        const answer = try reply(pending.outcome.value.requested.request, 2);
        defer a.free(answer);
        var finished = try publish(host, trial, .{ .reply = answer }, null);
        defer finished.deinit();
        try expectSum(finished, 42);
        try host.close(trial);
        try host.releasePrepared(rewritten);
        try host.releaseRuntime(candidate);
        const interpretation = try kosmos.Analysis.interpretation(arena, self.image, null);
        var lowered = try horos.program.compile(a, interpretation);
        lowered.deinit();
    }

    fn authored(self: *Example, source: kosmos.Compiler.Lowering) !void {
        const host = self.host;
        var helpers: [4]u64 = undefined;
        for (source.helpers, &helpers) |helper, *entry| entry.* = helper.source.module.entry;
        const bytes = try kosmos.Compiler.compileRoot(a, .{
            .module = source.generic.module,
            .entries = source.generic_entries,
            .roles = source.generic_roles,
            .helpers = helpers,
        }, .{});
        defer a.free(bytes);
        const root = try host.admitRuntime(a, bytes, digestOf(bytes));
        defer host.releaseRuntime(root) catch |err| std.debug.panic("{s}", .{@errorName(err)});
        try std.testing.expectError(error.InvalidInput, host.prepareWithRuntime(
            a,
            self.image,
            root,
            .{},
        ));
        const approved = try host.approvedRootIdentity(root);
        const policy: kosmos.Compiler.ValidationPolicy = .{ .approved_roots = &.{approved} };
        const prepared = try host.prepareWithRuntime(a, self.image, root, policy);
        try host.releasePrepared(prepared);
    }

    fn residentSwitches(
        self: *Example,
        candidate: kosmos.RuntimeArtifact,
        target: kosmos.Digest,
    ) !void {
        const host = self.host;
        const resident = try host.restore(self.core, a, self.state(), self.producer(), null).result;
        for ([_]Capsule.SwitchDecision{ .rejected, .committed }) |decision| {
            var decided: Owner = .{ .decision = decision };
            const binding = try host.runtimeBinding(resident, null).result;
            const owner = decided.owner();
            const switched = try host.realize(
                resident,
                binding,
                candidate,
                provenance,
                owner,
                .{},
                null,
            ).result;
            try expectEqual(decision, switched);
            const running = try host.residentRuntime(resident);
            const expected = if (decision == .committed) target else self.identity;
            try expectEqual(expected, try host.artifactIdentity(running));
            try host.releaseRuntime(running);
        }
        try host.discardResident(resident);
    }

    fn release(self: *Example) !void {
        try self.host.releasePrepared(self.core);
        try self.host.releasePrepared(self.prepared);
        try self.host.releaseRuntime(self.runtime);
    }
};

fn finish(host: *Host, experiment: kosmos.Experiment) !void {
    for (0..1024) |_| switch (try host.pumpExperiment(experiment, 1 << 10).result) {
        .suspended => {},
        .complete => |segment| {
            a.free(segment.observation);
            a.free(segment.checkpoint);
            return;
        },
    };
    return error.ExperimentIncomplete;
}

test "an example host drives a guest through every stable operation" {
    var example: Example = undefined;
    try example.init();
    defer example.deinit();
    try example.artifact();
    try example.views();
    try example.switching();
    try example.capsules();
    try example.experiments();
    try example.construction();
    try example.release();
}
