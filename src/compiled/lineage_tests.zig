// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const facade = @import("../semantic/session.zig");
const compiler = @import("../semantic/runtime_compiler.zig");
const source_compiler = @import("../semantic/compiler.zig");
const construction = @import("../semantic/construction.zig");
const trusted = @import("../semantic/trusted.zig");
const artifact = @import("../semantic/artifact.zig");
const projection = @import("../semantic/projection.zig");
const transformation = @import("../semantic/transformation.zig");
const support = @import("../semantic/test_support.zig");
const boundary = @import("../boundary/host.zig");
const functions = @import("../boundary/functions.zig");
const checks = @import("../boundary/checks.zig");
const errors = @import("../boundary/errors.zig");
const base = @import("../base/session.zig");
const relation = source.relation;
const Sha256 = std.crypto.hash.sha2.Sha256;
const ValidationPolicy = functions.ValidationPolicy;
const a = std.testing.allocator;
const lasting = std.heap.page_allocator;
const sweeps = @import("lineage_sweeps").enabled;

const Backend = struct {
    pub const name = "lineage";
    pub const DeriveOptions = compiler.DeriveOptions;
    pub const deriveRecord = compiler.deriveRecord;
    pub const validateWithPolicy = compiler.validateWithPolicy;
    pub const validateAgainstWithPolicy = compiler.validateAgainstWithPolicy;
};
const Host = boundary.HostOf(Backend);
const capacities: boundary.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 3 };

pub const Kind = enum { specialization, relocation, inline_call, scalar };
pub const kinds = [_]Kind{ .relocation, .inline_call, .scalar, .specialization };
const specialized_kinds = [_]Kind{ .specialization, .relocation };

pub const Link = struct { child: []const u8, parent: []const u8, grandparent: ?[]const u8 };

pub const Alternate = struct {
    bytes: []const u8,
    identity: artifact.Digest,
    generic: artifact.Digest,
    emitter: artifact.Digest,
};

pub const Fixture = struct {
    guest: []const u8,
    root: []const u8,
    chain: [kinds.len][]const u8,
    specialized: [specialized_kinds.len][]const u8,
    alternate: Alternate,

    pub fn parent(self: *const Fixture, index: usize) []const u8 {
        return if (index == 0) self.root else self.chain[index - 1];
    }

    pub fn link(self: *const Fixture, index: usize) Link {
        return .{
            .child = self.chain[index],
            .parent = self.parent(index),
            .grandparent = if (index == 0) null else self.parent(index - 1),
        };
    }

    pub fn afterSpecialization(self: *const Fixture) Link {
        return .{
            .child = self.specialized[1],
            .parent = self.specialized[0],
            .grandparent = self.root,
        };
    }
};

var cached: ?Fixture = null;

pub fn fixture() !*const Fixture {
    if (cached == null) cached = try buildFixture();
    return &cached.?;
}

fn buildFixture() !Fixture {
    var root = try facade.builtin(lasting);
    defer root.deinit();
    const image = try support.guestImage();
    defer a.free(image);
    const guest_bytes = try lasting.dupe(u8, image);
    const guest = try data.program_image.Admitted.decode(lasting, guest_bytes);
    defer guest.deinit();
    const encoded = try root.encode(lasting);
    return .{
        .guest = guest_bytes,
        .root = encoded,
        .chain = try chainOf(kinds.len, kinds, encoded, guest_bytes, guest),
        .specialized = try chainOf(
            specialized_kinds.len,
            specialized_kinds,
            encoded,
            guest_bytes,
            guest,
        ),
        .alternate = try alternateRoot(encoded),
    };
}

fn alternateRoot(root: []const u8) !Alternate {
    var build = try artifact.Admitted.init(lasting, root, artifact.digest(root));
    defer build.deinit();
    var exported = try source_compiler.exportSource(lasting, &build);
    defer exported.deinit();
    var definition = try source_compiler.SourceDefinition.init(lasting, false, .{});
    defer definition.deinit();
    _ = try definition.builder.constant(bool, false);
    var helpers: [4]u64 = undefined;
    for (exported.value.helpers, &helpers) |helper, *entry| entry.* = helper.source.module.entry;
    const bytes = try source_compiler.compileRoot(lasting, .{
        .module = definition.module(),
        .roles = exported.value.generic_roles,
        .entries = exported.value.generic_entries,
        .helpers = helpers,
    }, .{ .horos_package = build.content.value.manifest.compiler.horos_package });
    const identity = artifact.digest(bytes);
    var admitted = try artifact.Admitted.init(lasting, bytes, identity);
    defer admitted.deinit();
    const approved = [_]artifact.Digest{identity};
    var described = try source_compiler.exportSourceWithPolicy(lasting, &admitted, .{
        .approved_roots = &approved,
    });
    defer described.deinit();
    return .{
        .bytes = bytes,
        .identity = identity,
        .generic = described.value.generic.digest,
        .emitter = described.value.emitter,
    };
}

fn chainOf(
    comptime length: usize,
    order: [length]Kind,
    root: []const u8,
    guest_bytes: []const u8,
    guest: *const data.program_image.Admitted,
) ![length][]const u8 {
    var chain: [length][]const u8 = undefined;
    for (order, &chain, 0..) |kind, *link, index| {
        var arena = std.heap.ArenaAllocator.init(lasting);
        defer arena.deinit();
        const bytes = if (index == 0) root else chain[index - 1];
        var held = try trusted.Artifact.init(lasting, bytes, artifact.digest(bytes));
        defer held.deinit();
        const proposal = try proposalOf(arena.allocator(), kind, &held, guest);
        link.* = try deriveRecord(lasting, bytes, guest_bytes, proposal, null);
    }
    return chain;
}

pub fn hostOf(shared: ?*checks.Checks) !*Host {
    const selected = shared orelse return Host.create(a, capacities);
    return Host.createWithChecks(a, capacities, selected);
}

pub fn destroyHost(host: *Host) void {
    host.destroy() catch @panic("busy lineage Host");
}

pub fn deriveRecord(
    output: std.mem.Allocator,
    parent: []const u8,
    guest: []const u8,
    proposal: compiler.RecordProposal,
    shared: ?*checks.Checks,
) ![]u8 {
    const host = try hostOf(shared);
    defer destroyHost(host);
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost lineage ancestor");
    return host.deriveRecord(ancestor, output, guest, proposal, .{});
}

fn proposalOf(
    arena: std.mem.Allocator,
    kind: Kind,
    parent: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
) !compiler.RecordProposal {
    var exported = try compiler.exportSource(lasting, parent);
    defer exported.deinit();
    const module = try source.own(source.ast.Module, arena, exported.value.selected.module);
    const step: relation.Step = switch (kind) {
        .specialization => try specialized(arena, &exported, parent, guest),
        .relocation => try relocated(arena, module),
        .inline_call => try inlined(arena, module, try protectedOf(arena, &exported)),
        .scalar => return generated(arena, module),
    };
    const records = try arena.alloc(relation.RecordStep, 1);
    records[0] = try relation.encodeRecordStep(arena, step);
    return .{ .selected = step.successor, .steps = records };
}

fn specialized(
    arena: std.mem.Allocator,
    exported: *const compiler.ExportedSource,
    parent: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
) !relation.Step {
    const module = exported.value.selected.module;
    const Argument = std.meta.Elem(@FieldType(source.specialize.Request, "arguments"));
    const arguments = try arena.dupe(Argument, &.{ .{ .known = .{
        .schema = exported.definition.?.machine.program,
        .bytes = try projection.plannedBytes(arena, guest),
    } }, .dynamic });
    const request: source.specialize.Request = .{
        .function = module.entry,
        .arguments = arguments,
        .context = compiler.contextWithHooks(guest.identity(), (try parent.bundle()).hooks),
        .policy = .{ .work = 8_000_000, .keys_per_function = 1, .depth = 1024 },
    };
    const output = try arena.create(source.specialize.Output);
    output.* = try source.specialize.specialize(arena, module, request);
    return .{ .successor = output.module(), .rule = .{ .specialization = .{
        .request = request,
        .entry = output.entry,
        .functions = output.functions.items,
        .values = output.value_proofs.items,
        .terms = output.term_proofs.items,
    } } };
}

fn identityMap(arena: std.mem.Allocator, count: usize) ![]?u64 {
    const map = try arena.alloc(?u64, count);
    for (map, 0..) |*entry, index| entry.* = index;
    return map;
}

fn relocated(arena: std.mem.Allocator, module: source.ast.Module) !relation.Step {
    const functions_map = try identityMap(arena, module.functions.len);
    std.mem.swap(?u64, &functions_map[module.functions.len - 1], &functions_map[0]);
    const maps: relation.Relocation.Maps = .{
        .schemas = try identityMap(arena, module.schemas.len),
        .constants = try identityMap(arena, module.constants.len),
        .effects = try identityMap(arena, module.effects.len),
        .handlers = try identityMap(arena, module.handlers.len),
        .resources = try identityMap(arena, module.resources.len),
        .variables = try identityMap(arena, module.variables.len),
        .values = try identityMap(arena, module.values.len),
        .terms = try identityMap(arena, module.terms.len),
        .functions = functions_map,
        .region_count = module.region_count,
    };
    const successor = try relation.Relocation.relocate(arena, module, maps);
    return .{ .successor = successor, .rule = .{ .relocation = maps } };
}

fn protectedOf(arena: std.mem.Allocator, exported: *const compiler.ExportedSource) ![]u64 {
    const value = exported.value;
    var list: std.ArrayList(u64) = .empty;
    try list.append(arena, value.selected_entries.service);
    for (value.helpers) |helper| try list.append(arena, helper.source.module.entry);
    try list.appendSlice(arena, value.selected_entries.branch_returns);
    try list.appendSlice(arena, value.selected_entries.templates);
    for (value.selected_roles) |role| try list.append(arena, role.function);
    return list.toOwnedSlice(arena);
}

fn leafCall(module: source.ast.Module, term: source.ast.Term) bool {
    if (term != .call or term.call.function == module.entry) return false;
    const callee = module.functions[@intCast(term.call.function)];
    const body = callee.body orelse return false;
    return callee.effects.len == 0 and callee.regions.len == 0 and
        module.terms[@intCast(body)] == .value;
}

fn inlined(
    arena: std.mem.Allocator,
    module: source.ast.Module,
    protected: []const u64,
) !relation.Step {
    for (module.terms, 0..) |term, id| {
        if (!leafCall(module, term)) continue;
        var left: u64 = 64_000_000;
        const policy: relation.Policy = .{ .protected_functions = protected };
        return relation.inlined(arena, module, id, policy, &left) catch continue;
    }
    return error.MissingWitness;
}

fn generated(arena: std.mem.Allocator, module: source.ast.Module) !compiler.RecordProposal {
    var builder = source.Builder.init(arena);
    defer builder.deinit();
    var lowered = try source.lower(arena, try transformation.scalar(&builder));
    defer lowered.deinit();
    var prepared = try base.Prepared.init(arena, try lowered.encode(arena));
    defer prepared.deinit();
    const input = try projection.encode(transformation.Input, arena, .{
        .module = module,
        .edits_max = 1,
    });
    var session = try base.Session.start(a, &prepared, input, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    if (outcome != .completed) return error.MissingWitness;
    const bytes = try session.bytes(&outcome.completed);
    return (try projection.decode(compiler.RecordProposal, arena, bytes)).value;
}

pub const Outcome = struct { failure: []const u8 = "", reason: []const u8 = "" };

pub fn outcomeOf(result: anytype) Outcome {
    if (result) |_| return .{} else |err| return .{
        .failure = @errorName(err),
        .reason = errors.refusal(),
    };
}

pub fn expectOutcome(expected: Outcome, actual: Outcome) !void {
    try std.testing.expectEqualStrings(expected.failure, actual.failure);
    try std.testing.expectEqualStrings(expected.reason, actual.reason);
}

pub fn ancestry(
    host: *Host,
    bytes: []const u8,
    parent: []const u8,
    policy: ValidationPolicy,
) !Outcome {
    const admitted = host.admitRuntime(a, bytes, artifact.digest(bytes));
    const candidate = admitted catch return outcomeOf(admitted);
    defer host.releaseRuntime(candidate) catch @panic("lost lineage candidate");
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost lineage parent");
    return outcomeOf(host.validateRuntimeAgainst(candidate, ancestor, a, policy));
}

pub fn standalone(host: *Host, bytes: []const u8, policy: ValidationPolicy) !Outcome {
    const admitted = host.admitRuntime(a, bytes, artifact.digest(bytes));
    const runtime = admitted catch return outcomeOf(admitted);
    defer host.releaseRuntime(runtime) catch @panic("lost lineage runtime");
    return outcomeOf(host.validateRuntime(runtime, a, policy));
}

fn privately(check: anytype, arguments: anytype) !Outcome {
    const host = try hostOf(null);
    defer destroyHost(host);
    return @call(.auto, check, .{host} ++ arguments);
}

fn statistics(shared: *checks.Checks) @import("../semantic/lineage_checks.zig").Statistics {
    return checks.statistics(shared).lineages.?;
}

fn retainParent(
    shared: *checks.Checks,
    fx: *const Fixture,
    index: usize,
    policy: ValidationPolicy,
) !void {
    if (index == 0) return;
    try retain(shared, fx.chain[index - 1], fx.parent(index - 1), policy);
}

fn retain(
    shared: *checks.Checks,
    bytes: []const u8,
    parent: []const u8,
    policy: ValidationPolicy,
) !void {
    const host = try hostOf(shared);
    defer destroyHost(host);
    _ = try ancestry(host, bytes, parent, policy);
}

fn expectResumedChecks(link: Link) !void {
    const expected = try privately(ancestry, .{ link.child, link.parent, ValidationPolicy{} });
    try expectOutcome(.{}, expected);
    const served: u64 = @intFromBool(link.grandparent != null);
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    if (link.grandparent) |known| try retain(shared, link.parent, known, .{});
    const before = statistics(shared);
    const host = try hostOf(shared);
    defer destroyHost(host);
    try expectOutcome(expected, try ancestry(host, link.child, link.parent, .{}));
    const after = statistics(shared);
    try std.testing.expectEqual(before.hits + served, after.hits);
    try std.testing.expectEqual(before.resumes + served, after.resumes);
    try std.testing.expectEqual(before.declines, after.declines);
    const lone = try checks.Checks.create(.{ .plans = 4 });
    defer lone.release();
    if (link.grandparent) |known| try retain(lone, link.parent, known, .{});
    const other = try hostOf(lone);
    defer destroyHost(other);
    const alone = try privately(standalone, .{ link.child, ValidationPolicy{} });
    const prior = statistics(lone);
    try expectOutcome(alone, try standalone(other, link.child, .{}));
    try std.testing.expectEqual(prior.resumes + served, statistics(lone).resumes);
}

test "every rewrite kind checks from its retained parent exactly as from the root" {
    const fx = try fixture();
    for (0..kinds.len) |index| try expectResumedChecks(fx.link(index));
    try expectResumedChecks(fx.afterSpecialization());
}

fn expectDerivation(kind: Kind, link: Link, guest_bytes: []const u8) !void {
    const guest = try data.program_image.Admitted.decode(a, guest_bytes);
    defer guest.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var held = try trusted.Artifact.init(a, link.parent, artifact.digest(link.parent));
    defer held.deinit();
    const proposal = try proposalOf(arena.allocator(), kind, &held, guest);
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const cold = try deriveRecord(a, link.parent, guest_bytes, proposal, shared);
    defer a.free(cold);
    try std.testing.expectEqualSlices(u8, link.child, cold);
    if (link.grandparent) |known| try retain(shared, link.parent, known, .{});
    const warm = try deriveRecord(a, link.parent, guest_bytes, proposal, shared);
    defer a.free(warm);
    try std.testing.expectEqualSlices(u8, link.child, warm);
}

test "derivation from a retained parent writes the bytes a full check derives" {
    const fx = try fixture();
    for (kinds, 0..) |kind, index| try expectDerivation(kind, fx.link(index), fx.guest);
    try expectDerivation(specialized_kinds[1], fx.afterSpecialization(), fx.guest);
}

const Public = functions.Compiler(compiler);

fn exportedDigest(bytes: []const u8, shared: ?*checks.Checks) ![32]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    const identity = artifact.digest(bytes);
    const value = if (shared) |selected|
        try Public.exportSourceWithChecks(storage, bytes, identity, .{}, selected)
    else
        try Public.exportSource(storage, bytes, identity, .{});
    var hash = Sha256.init(.{});
    hash.update(&value.approved_root);
    var writer: data.wire.Writer = .{ .hasher = &hash };
    try data.record.writeAlloc(compiler.SourceBundle, a, value.source.lowering, &writer);
    return hash.finalResult();
}

test "a source export of a retained runtime matches the private export byte for byte" {
    const fx = try fixture();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    for (fx.chain, 0..) |child, index| {
        const expected = try exportedDigest(child, null);
        try std.testing.expectEqualSlices(u8, &expected, &try exportedDigest(child, shared));
        try retainParent(shared, fx, index + 1, .{});
        const hits = statistics(shared).hits;
        try std.testing.expectEqualSlices(u8, &expected, &try exportedDigest(child, shared));
        try std.testing.expect(statistics(shared).hits > hits);
    }
}

const agreement = @import("shared_validation_tests.zig");

test "shared checks agree with fresh private checks at scratch limits" {
    if (!sweeps) return error.SkipZigTest;
    const fx = try fixture();
    const links = [_]Link{
        fx.link(0), fx.link(1), fx.link(kinds.len - 1), fx.afterSpecialization(),
    };
    for (links) |link| try agreement.scratchLimits(fx.root, link);
}

fn budgetLinks(fx: *const Fixture) [kinds.len + specialized_kinds.len]Link {
    var links: [kinds.len + specialized_kinds.len]Link = undefined;
    for (0..kinds.len) |i| links[i] = fx.link(i);
    links[kinds.len] = .{ .child = fx.specialized[0], .parent = fx.root, .grandparent = null };
    links[kinds.len + 1] = fx.afterSpecialization();
    return links;
}

test "private and shared checks agree at every lineage work unit boundary" {
    if (!sweeps) return error.SkipZigTest;
    const fx = try fixture();
    for (budgetLinks(fx)) |link| try agreement.workLimits(fx.root, link);
}

fn cumulative(costs: construction.UnitCosts) struct { decode: u64, fold: u64 } {
    var decode = costs.envelope;
    var fold = costs.begin;
    for (costs.steps) |step| {
        decode += step.decode;
        fold += step.fold;
    }
    return .{ .decode = decode, .fold = fold };
}

test "a lineage within steps accepted at its cumulative work threshold still passes" {
    const thresholds = [_]u64{
        6_971_019, 10_963_670, 14_401_671, 50_852_435, 39_607_028, 56_874_896,
    };
    for (budgetLinks(try fixture()), thresholds) |link, prior| {
        const costs = try agreement.unitCosts(link.child);
        defer a.free(costs.steps);
        const old = cumulative(costs);
        const threshold = @max(costs.evidence_bytes, old.decode, old.fold);
        std.debug.print("depth {d}: cumulative decode {d}, fold {d}, threshold {d}\n", .{
            costs.steps.len, old.decode, old.fold, threshold,
        });
        for ([_]u64{ prior, threshold, old.decode + old.fold }) |work| {
            const policy: ValidationPolicy = .{ .work = work };
            try expectOutcome(.{}, try privately(standalone, .{ link.child, policy }));
        }
    }
}

const meter_fields = [_][]const u8{
    "charge", "charges", "meter", "remaining", "left", "spent", "budget",
};

fn RetainedFields(comptime T: type, comptime parents: []const type) type {
    for (parents) |parent| if (T == parent) return struct {
        const has_meter = false;
    };
    const path = parents ++ .{T};
    return struct {
        const has_meter = switch (@typeInfo(T)) {
            inline .@"struct", .@"union" => |info| blk: {
                for (info.field_names) |name| {
                    for (meter_fields) |key| if (std.mem.eql(u8, name, key)) break :blk true;
                    const policy = T == relation.Policy or T == source.specialize.Policy;
                    if (!policy and std.mem.eql(u8, name, "work")) break :blk true;
                    if (RetainedFields(@FieldType(T, name), path).has_meter) break :blk true;
                }
                break :blk false;
            },
            inline .optional, .pointer, .array => |info| RetainedFields(info.child, path).has_meter,
            else => false,
        };
    };
}

test "a retained lineage carries no meter into a resumed rewrite" {
    @setEvalBranchQuota(250_000);
    try std.testing.expect(!RetainedFields(construction.Lineage, &.{}).has_meter);
    const link = (try fixture()).afterSpecialization();
    const costs = try agreement.unitCosts(link.child);
    defer a.free(costs.steps);
    const policy: ValidationPolicy = .{ .work = agreement.widest(costs) };
    try std.testing.expect(policy.work < cumulative(costs).fold);
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(shared);
    defer destroyHost(host);
    try expectOutcome(.{}, try standalone(host, link.parent, policy));
    const before = statistics(shared);
    try expectOutcome(.{}, try standalone(host, link.child, policy));
    try std.testing.expectEqual(before.resumes + 1, statistics(shared).resumes);
}

const Forgery = enum {
    root,
    helpers,
    guest,
    sibling,
    prefix,
    rule,
    delta,
    terminal,
    rerooted,
    last_delta,
};

fn reencoded(bytes: []const u8, forgery: Forgery, fx: *const Fixture) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const storage = arena.allocator();
    var held = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer held.deinit();
    var bundle = try held.bundle();
    var reader: data.wire.Reader = .{ .input = bundle.evidence };
    var stored = try data.record.read(construction.StoredEvidence, &reader, storage);
    switch (forgery) {
        .helpers => {
            const recovery = &bundle.recovery;
            std.mem.swap(artifact.Helper, &recovery.projector, &recovery.storage);
        },
        .guest => {
            stored.guest = try @import("../semantic_workloads.zig").image(storage, .scalar);
            const admitted = try data.program_image.Admitted.decode(storage, stored.guest);
            defer admitted.deinit();
            bundle.guest = admitted.identity();
        },
        .sibling => {
            var lineage = bundle.lineage.?;
            lineage.parent = artifact.digest(fx.chain[0]);
            bundle.lineage = lineage;
        },
        .prefix => stored.prefix = 0,
        .rule => {
            const steps = try storage.dupe(construction.StoredStep, stored.steps);
            steps[1].rule = .identity;
            stored.steps = steps;
        },
        .delta, .terminal => stored.steps = try alteredDelta(
            storage,
            stored.steps,
            if (forgery == .delta) 0 else stored.steps.len - 2,
        ),
        .last_delta => {
            const steps = try storage.dupe(construction.StoredStep, stored.steps);
            steps[steps.len - 1].successor.prefix = std.math.maxInt(u64);
            stored.steps = steps;
        },
        .rerooted => {
            stored.root = fx.alternate.bytes;
            var lineage = bundle.lineage.?;
            lineage.root = fx.alternate.identity;
            lineage.generic_source = fx.alternate.generic;
            bundle.lineage = lineage;
            bundle.manifest.source = fx.alternate.emitter;
        },
        .root => unreachable,
    }
    var size: data.wire.Writer = .{};
    try data.record.write(construction.StoredEvidence, stored, &size);
    const evidence = try storage.alloc(u8, size.position);
    var writer: data.wire.Writer = .{ .output = evidence };
    try data.record.write(construction.StoredEvidence, stored, &writer);
    bundle.evidence = evidence;
    return artifact.encode(a, bundle);
}

fn alteredDelta(
    storage: std.mem.Allocator,
    original: []const construction.StoredStep,
    index: usize,
) ![]construction.StoredStep {
    const steps = try storage.dupe(construction.StoredStep, original);
    const delta = &steps[index].successor;
    const inserted = try storage.dupe(u8, delta.inserted);
    if (inserted.len == 0) return error.MissingWitness;
    inserted[inserted.len / 2] +%= 1;
    delta.inserted = inserted;
    return steps;
}

fn forged(fx: *const Fixture, bytes: []const u8, forgery: Forgery) ![]u8 {
    if (forgery != .root) return reencoded(bytes, forgery, fx);
    const start = std.mem.indexOf(u8, bytes, fx.root) orelse return error.MissingWitness;
    const changed = try a.dupe(u8, bytes);
    changed[start + fx.root.len / 2] ^= 1;
    return changed;
}

fn fillLineages(shared: *checks.Checks, parent: []const u8) !void {
    const host = try hostOf(shared);
    defer destroyHost(host);
    const slots = @import("../semantic/shared_storage.zig").Storage.lineage_slots;
    const existing: usize = @intCast(statistics(shared).records);
    for (existing..slots) |index| {
        const policy: ValidationPolicy = .{ .work = (ValidationPolicy{}).work + index };
        try expectOutcome(.{}, try standalone(host, parent, policy));
    }
    try std.testing.expectEqual(slots, statistics(shared).records);
    try std.testing.expectEqual(0, statistics(shared).evictions);
}

fn expectKeptAfterRefusal(
    shared: *checks.Checks,
    child: []const u8,
    policy: ValidationPolicy,
    before: checks.Statistics,
) !void {
    const owner = checks.ledger(shared);
    const checked = functions.shared(policy, owner);
    var lease = owner.retained().?.find(artifact.digest(child), checked) orelse
        return error.MissingChildLineage;
    defer lease.release();
    const after = checks.statistics(shared);
    try std.testing.expectEqual(before.lineages.?.evictions + 1, after.lineages.?.evictions);
    try std.testing.expectEqual(before.records, after.records);
}

fn expectForgery(
    fx: *const Fixture,
    link: Link,
    forgery: Forgery,
    policy: ValidationPolicy,
) !Outcome {
    const bytes = try forged(fx, link.child, forgery);
    defer a.free(bytes);
    const parent = if (forgery == .sibling) fx.chain[0] else link.parent;
    const expected = try privately(ancestry, .{ bytes, parent, policy });
    const alone = try privately(standalone, .{ bytes, policy });
    errdefer std.debug.print("{t}: {any} {any}\n", .{ forgery, expected, alone });
    try std.testing.expect(expected.failure.len != 0);
    const shared = if (forgery == .prefix)
        checks.handle(try checks.Ledger.sharingBounded(a, std.math.maxInt(usize), .{ .plans = 0 }))
    else
        try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    if (link.grandparent) |known| try retain(shared, link.parent, known, policy);
    if (forgery == .prefix) try fillLineages(shared, parent);
    for (0..2) |attempt| {
        const host = try hostOf(shared);
        defer destroyHost(host);
        const before = checks.statistics(shared);
        try expectOutcome(expected, try ancestry(host, bytes, parent, policy));
        if (forgery == .prefix and attempt == 0)
            try expectKeptAfterRefusal(shared, bytes, policy, before);
        try expectOutcome(alone, try standalone(host, bytes, policy));
    }
    return alone;
}

test "altered evidence is refused from a retained parent exactly as from the root" {
    const fx = try fixture();
    for (std.enums.values(Forgery)) |forgery| {
        if (forgery == .rerooted or forgery == .last_delta) continue;
        _ = try expectForgery(fx, fx.link(2), forgery, .{});
    }
    _ = try expectForgery(fx, fx.link(1), .guest, .{});
    const guest = try expectForgery(fx, fx.afterSpecialization(), .guest, .{});
    try std.testing.expect(guest.failure.len != 0);
    const approved = [_]artifact.Digest{fx.alternate.identity};
    const rerooted = try expectForgery(fx, fx.link(1), .rerooted, .{ .approved_roots = &approved });
    try std.testing.expect(rerooted.failure.len != 0);
}

fn expectDepthRefusal(
    host: *Host,
    link: Link,
    bytes: []const u8,
    policy: ValidationPolicy,
    expected: Outcome,
) !void {
    try expectOutcome(expected, try standalone(host, bytes, policy));
    try expectOutcome(expected, try ancestry(host, bytes, link.parent, policy));
}

test "the step ceiling refuses a lineage before its malformed last delta is read" {
    const fx = try fixture();
    const count = 2;
    const link = fx.link(count - 1);
    const bytes = try forged(fx, link.child, .last_delta);
    defer a.free(bytes);
    for ([_]u64{ count - 1, count }) |steps| {
        const policy: ValidationPolicy = .{ .steps = steps };
        const expected: Outcome = if (steps < count)
            .{ .failure = "Limit", .reason = "RelationLimit" }
        else
            .{ .failure = "InvalidInput", .reason = "InvalidSourceDelta" };
        const private = try hostOf(null);
        defer destroyHost(private);
        try expectDepthRefusal(private, link, bytes, policy, expected);
        const shared = try checks.Checks.create(.{ .plans = 4 });
        defer shared.release();
        const host = try hostOf(shared);
        defer destroyHost(host);
        try expectOutcome(.{}, try standalone(host, link.parent, policy));
        try expectDepthRefusal(host, link, bytes, policy, expected);
    }
}

test "a retained parent serves only its own policy" {
    const fx = try fixture();
    const index = kinds.len - 1;
    const child = fx.chain[index];
    const parent = fx.parent(index);
    const approved = [_]artifact.Digest{artifact.digest(fx.root)};
    const costs = try agreement.unitCosts(child);
    defer a.free(costs.steps);
    const policies = [_]ValidationPolicy{
        .{ .work = agreement.widest(costs) - 1 },
        .{ .steps = costs.steps.len - 1 },
        .{ .approved_roots = &approved },
    };
    for (policies) |policy| {
        const expected = try privately(ancestry, .{ child, parent, policy });
        const shared = try checks.Checks.create(.{ .plans = 4 });
        defer shared.release();
        try retainParent(shared, fx, index, .{});
        const host = try hostOf(shared);
        defer destroyHost(host);
        const hits = statistics(shared).hits;
        try expectOutcome(expected, try ancestry(host, child, parent, policy));
        try std.testing.expectEqual(hits, statistics(shared).hits);
        const fresh = try checks.Checks.create(.{ .plans = 4 });
        defer fresh.release();
        try retainParent(fresh, fx, index, .{});
        const other = try hostOf(fresh);
        defer destroyHost(other);
        const prior = statistics(fresh).hits;
        const alone = try privately(standalone, .{ child, policy });
        try expectOutcome(alone, try standalone(other, child, policy));
        try std.testing.expectEqual(prior, statistics(fresh).hits);
    }
}

test "a lineage keyed by another checker is not served" {
    const fx = try fixture();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    try retainParent(shared, fx, 2, .{});
    checks.ledger(shared).retained().?.checker[0] ^= 1;
    const host = try hostOf(shared);
    defer destroyHost(host);
    const hits = statistics(shared).hits;
    try expectOutcome(.{}, try ancestry(host, fx.chain[1], fx.chain[0], .{}));
    try std.testing.expectEqual(hits, statistics(shared).hits);
}

fn checkChain(shared: *checks.Checks, fx: *const Fixture) !void {
    for (fx.chain, 0..) |child, index| {
        const expected = try privately(ancestry, .{ child, fx.parent(index), ValidationPolicy{} });
        const host = try hostOf(shared);
        defer destroyHost(host);
        try expectOutcome(expected, try ancestry(host, child, fx.parent(index), .{}));
    }
}

const BudgetMeter = @import("../interpreter_v2/allocation_budget.zig").Budget;
const RootExports = @import("../semantic/root_exports.zig");
const Sizes = struct { root: usize, ordinary: usize, specialized: usize };

fn checkWith(shared: *checks.Checks, child: []const u8, policy: ValidationPolicy) !void {
    const expected = try privately(standalone, .{ child, policy });
    const host = try hostOf(shared);
    defer destroyHost(host);
    try expectOutcome(expected, try standalone(host, child, policy));
}

fn measuredEntries(fx: *const Fixture) !Sizes {
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    try checkWith(shared, fx.chain[0], .{});
    const ordinary: usize = @intCast(statistics(shared).indexed_bytes);
    const root: usize = @intCast(checks.statistics(shared).exports.?.indexed_bytes);
    checks.ledger(shared).storage.clear();
    try checkWith(shared, fx.chain[kinds.len - 1], .{});
    const specialized_size: usize = @intCast(statistics(shared).indexed_bytes);
    try std.testing.expect(root > 0 and ordinary > 0 and specialized_size > ordinary);
    return .{ .root = root, .ordinary = ordinary, .specialized = specialized_size };
}

fn expectBytes(shared: *checks.Checks, meter: *const BudgetMeter) !void {
    const ledger = checks.ledger(shared);
    const observed = checks.statistics(shared);
    const bytes = observed.lineages.?.retained_bytes + observed.exports.?.retained_bytes;
    try std.testing.expectEqual(@sizeOf(checks.Ledger) + bytes, meter.live);
    try std.testing.expectEqual(bytes, ledger.storage.charged.load(.acquire));
    try std.testing.expect(meter.peak <= @sizeOf(checks.Ledger) + ledger.storage.bytes_max);
}

fn writeWithReaders(
    shared: *checks.Checks,
    fx: *const Fixture,
    meter: *const BudgetMeter,
) !void {
    const ledger = checks.ledger(shared);
    const policy = functions.shared(.{}, ledger);
    const root_digest = artifact.digest(fx.root);
    var root = RootExports.carried(policy, root_digest, fx.root, .probing) orelse
        return error.MissingRoot;
    defer root.release();
    var lineage = ledger.retained().?.find(artifact.digest(fx.chain[0]), policy) orelse
        return error.MissingLineage;
    defer lineage.release();
    const terminal = try a.dupe(u8, lineage.state().terminal);
    defer a.free(terminal);
    ledger.storage.clear();
    try std.testing.expectEqual(0, statistics(shared).indexed_bytes);
    try std.testing.expectEqual(0, checks.statistics(shared).exports.?.indexed_bytes);
    try expectBytes(shared, meter);
    for (fx.chain, 1..) |child, offset| {
        const work = (ValidationPolicy{}).work + offset;
        try checkWith(shared, child, .{ .work = work });
        try expectBytes(shared, meter);
    }
    try std.testing.expectEqualSlices(u8, terminal, lineage.state().terminal);
    try std.testing.expectEqual(root_digest, root.root().identity);
    try std.testing.expect(checks.statistics(shared).exports.?.indexed_bytes != 0);
    try std.testing.expect(statistics(shared).refusals > 0);
}

test "one byte budget bounds shared checks while readers hold evicted exports and lineages" {
    const fx = try fixture();
    const sizes = try measuredEntries(fx);
    const bound = sizes.root * 2 + sizes.ordinary;
    var meter: BudgetMeter = .{ .parent = a, .limit = std.math.maxInt(usize) };
    const ledger = try checks.Ledger.sharingBounded(meter.allocator(), bound, .{ .plans = 0 });
    const shared = checks.handle(ledger);
    defer shared.release();
    try checkWith(shared, fx.chain[0], .{});
    try writeWithReaders(shared, fx, &meter);
    try expectBytes(shared, &meter);
    const observed = checks.statistics(shared);
    const indexed = observed.lineages.?.indexed_bytes + observed.exports.?.indexed_bytes;
    try std.testing.expectEqual(@sizeOf(checks.Ledger) + indexed, meter.live);
    try std.testing.expectEqual(bound + @sizeOf(checks.Ledger), meter.peak);
    const measurement = "root {d}, ordinary {d}, specialized {d}, budget {d}, " ++
        "ledger {d}, peak {d}\n";
    std.debug.print(measurement, .{
        sizes.root, sizes.ordinary, sizes.specialized, bound, @sizeOf(checks.Ledger), meter.peak,
    });
}

test "the shared byte budget includes overflow cursors for recursively nested values" {
    const Node = struct { children: []const @This() = &.{} };
    const compact = @import("../semantic/compact_source.zig");
    var levels: [128][2]Node = @splat(@splat(.{}));
    for (levels[0 .. levels.len - 1], levels[1..]) |*level, *next| level[0].children = next;
    const tree = Node{ .children = &levels[0] };
    var meter: BudgetMeter = .{ .parent = a, .limit = std.math.maxInt(usize) };
    const generous = try checks.Ledger.sharing(meter.allocator(), .{ .plans = 0 });
    defer generous.release();
    const work = generous.storage.work(.lineages);
    const size = try compact.measureValue(Node, work, tree);
    const needed = meter.peak - @sizeOf(checks.Ledger);
    try std.testing.expect(needed > 0);
    try std.testing.expectEqual(@sizeOf(checks.Ledger), meter.live);
    const block = try a.alignedAlloc(u8, compact.alignment, size);
    defer a.free(block);
    const copied = try compact.copyValue(Node, work, tree, block);
    var cursor = copied;
    for (levels) |level| {
        try std.testing.expectEqual(level.len, cursor.children.len);
        cursor = cursor.children[0];
    }
    try std.testing.expectEqual(0, cursor.children.len);
    var tight: BudgetMeter = .{ .parent = a, .limit = std.math.maxInt(usize) };
    const none: checks.Checks.Capacities = .{ .plans = 0 };
    const bounded = try checks.Ledger.sharingBounded(tight.allocator(), needed - 1, none);
    defer bounded.release();
    const limited = bounded.storage.work(.lineages);
    try std.testing.expectError(error.OutOfMemory, compact.measureValue(Node, limited, tree));
    try std.testing.expectError(error.OutOfMemory, compact.copyValue(Node, limited, tree, block));
    try std.testing.expectEqual(@sizeOf(checks.Ledger), tight.live);
    try std.testing.expect(tight.peak <= @sizeOf(checks.Ledger) + needed - 1);
}

test "byte pressure evicts the least recently used idle entry across both tables" {
    const fx = try fixture();
    const sizes = try measuredEntries(fx);
    const none: checks.Checks.Capacities = .{ .plans = 0 };
    const ledger = try checks.Ledger.sharingBounded(a, sizes.root + sizes.ordinary, none);
    defer ledger.release();
    const shared = checks.handle(ledger);
    try checkWith(shared, fx.chain[0], .{});
    const policy = functions.shared(.{}, ledger);
    const child = artifact.digest(fx.chain[0]);
    var latest = ledger.retained().?.find(child, policy) orelse return error.MissingLineage;
    latest.release();
    const identity = artifact.digest(fx.root);
    var root = try artifact.Admitted.init(a, fx.root, identity);
    defer root.deinit();
    var exported = try source_compiler.exportRoot(a, &root, .{});
    defer exported.deinit();
    var changed = policy;
    changed.work += 1;
    RootExports.retain(changed, identity, &exported);
    try std.testing.expect(!RootExports.holds(&root, policy));
    try std.testing.expectEqual(sizes.ordinary, statistics(shared).indexed_bytes);
    try std.testing.expect(RootExports.holds(&root, changed));
    changed.work += 1;
    RootExports.retain(changed, identity, &exported);
    try std.testing.expect(ledger.retained().?.find(child, policy) == null);
    try std.testing.expect(RootExports.holds(&root, changed));
}

test "restarted Hosts keep retained lineages and released checks rebuild them" {
    const fx = try fixture();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    try checkChain(shared, fx);
    const records = statistics(shared).records;
    try std.testing.expectEqual(fx.chain.len, records);
    for (0..2) |_| {
        const misses = statistics(shared).misses;
        try checkChain(shared, fx);
        try std.testing.expectEqual(misses, statistics(shared).misses);
        try std.testing.expectEqual(records, statistics(shared).records);
    }
    shared.release();
    const restarted = try checks.Checks.create(.{ .plans = 4 });
    defer restarted.release();
    try checkChain(restarted, fx);
    try std.testing.expectEqual(records, statistics(restarted).records);
}

test "a cold lookup refuses evidence longer than the work limit before decoding it" {
    const fx = try fixture();
    const child = fx.chain[2];
    var held = try trusted.Artifact.init(a, child, artifact.digest(child));
    defer held.deinit();
    const length = (try held.bundle()).evidence.len;
    const policy: ValidationPolicy = .{ .work = length - 1 };
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(shared);
    defer destroyHost(host);
    const runtime = try host.admitRuntime(a, child, artifact.digest(child));
    defer host.releaseRuntime(runtime) catch @panic("lost limited runtime");
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.Limit,
        host.validateRuntime(runtime, failing.allocator(), policy),
    );
    try std.testing.expectEqualStrings("RelationLimit", errors.refusal());
    try std.testing.expectEqual(0, failing.allocations);
    try expectAncestorLimited(fx, host);
}

fn expectAncestorLimited(fx: *const Fixture, host: *Host) !void {
    const parent = fx.chain[1];
    var held = try trusted.Artifact.init(a, parent, artifact.digest(parent));
    defer held.deinit();
    const policy: ValidationPolicy = .{ .work = (try held.bundle()).evidence.len - 1 };
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost limited parent");
    const child = try host.admitRuntime(a, fx.chain[2], artifact.digest(fx.chain[2]));
    defer host.releaseRuntime(child) catch @panic("lost limited child");
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.Limit,
        host.validateRuntimeAgainst(child, ancestor, failing.allocator(), policy),
    );
    try std.testing.expectEqualStrings("RelationLimit", errors.refusal());
    try std.testing.expectEqual(0, failing.allocations);
}

const publications_max = 256;
const OutcomeTag = std.meta.Tag(data.invocation.Outcome);

const Driven = struct {
    host: *Host,
    runtime: boundary.RuntimeArtifact,
    prepared: boundary.Prepared,

    fn init(host: *Host, link: Link, guest: []const u8) !Driven {
        const runtime = try host.admitRuntime(a, link.child, artifact.digest(link.child));
        errdefer host.releaseRuntime(runtime) catch @panic("lost driven runtime");
        return .{
            .host = host,
            .runtime = runtime,
            .prepared = try host.prepareWithRuntime(a, guest, runtime, .{}),
        };
    }

    fn deinit(self: Driven) void {
        self.host.releasePrepared(self.prepared) catch @panic("lost driven preparation");
        self.host.releaseRuntime(self.runtime) catch @panic("lost driven runtime");
    }
};

fn releasePublication(publication: boundary.Publication) void {
    a.free(publication.outcome.encoded);
    if (publication.checkpoint) |receipt| a.free(receipt.state);
}

fn callWork(host: *Host, resident: boundary.Resident) !u64 {
    const table = boundary.Access(Host).objects(host);
    const counters = try table.call(boundary.Running, resident, boundary.Running.statistics, .{});
    return counters.call_transitions;
}

fn drive(reference: Driven, resumed: Driven, input: u64, terminal: OutcomeTag) !void {
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, input));
    const left = try reference.host.start(reference.prepared, a, &bytes);
    defer reference.host.discardResident(left) catch @panic("lost reference resident");
    const right = try resumed.host.start(resumed.prepared, a, &bytes);
    defer resumed.host.discardResident(right) catch @panic("lost resumed resident");
    const work = try callWork(reference.host, left);
    try std.testing.expectEqual(work, try callWork(resumed.host, right));
    const options: boundary.Publish = .{ .quantum = 1, .checkpoint = .receipt };
    for (0..publications_max) |_| {
        const expected = try reference.host.publish(left, .{ .encoded = a }, .none, options);
        defer releasePublication(expected);
        const actual = try resumed.host.publish(right, .{ .encoded = a }, .none, options);
        defer releasePublication(actual);
        try std.testing.expectEqual(
            try callWork(reference.host, left),
            try callWork(resumed.host, right),
        );
        try std.testing.expectEqual(expected.guest_work, actual.guest_work);
        try std.testing.expectEqualSlices(u8, expected.outcome.encoded, actual.outcome.encoded);
        const checkpoint = expected.checkpoint orelse return error.MissingCheckpoint;
        const observed = actual.checkpoint orelse return error.MissingCheckpoint;
        try std.testing.expectEqualSlices(u8, checkpoint.state, observed.state);
        const protocol = data.invocation;
        var decoded = try protocol.decode(protocol.Outcome, a, expected.outcome.encoded);
        defer decoded.deinit();
        if (decoded.value == .progressed) continue;
        try std.testing.expectEqual(terminal, std.meta.activeTag(decoded.value));
        return;
    }
    return error.TooManyPublications;
}

fn driveChecked(fx: *const Fixture, link: Link) !void {
    const reference = try hostOf(null);
    defer destroyHost(reference);
    try std.testing.expect(boundary.Access(Host).state(reference).ledger.retained() == null);
    try expectOutcome(.{}, try standalone(reference, link.child, .{}));
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const worker = try hostOf(shared);
    defer destroyHost(worker);
    if (link.grandparent != null) {
        try expectOutcome(.{}, try standalone(worker, link.parent, .{}));
    } else {
        _ = try exportedDigest(fx.root, shared);
    }
    const before = checks.statistics(shared);
    try expectOutcome(.{}, try ancestry(worker, link.child, link.parent, .{}));
    const after = checks.statistics(shared);
    const resumes: u64 = @intFromBool(link.grandparent != null);
    try std.testing.expectEqual(before.lineages.?.resumes + resumes, after.lineages.?.resumes);
    try std.testing.expect(after.exports.?.hits > before.exports.?.hits);
    const expected = try Driven.init(reference, link, fx.guest);
    defer expected.deinit();
    const actual = try Driven.init(worker, link, fx.guest);
    defer actual.deinit();
    try drive(expected, actual, 37, .completed);
    try drive(expected, actual, std.math.maxInt(u64) - 3, .failed);
}

test "standalone and resumed children publish identical cuts through completion or guest failure" {
    const fx = try fixture();
    for (0..kinds.len) |index| try driveChecked(fx, fx.link(index));
    try driveChecked(fx, fx.afterSpecialization());
}

fn ancestryWith(
    shared: *checks.Checks,
    bytes: []const u8,
    parent: []const u8,
    scratch: std.mem.Allocator,
) !Outcome {
    const host = try hostOf(shared);
    defer destroyHost(host);
    const candidate = try host.admitRuntime(a, bytes, artifact.digest(bytes));
    defer host.releaseRuntime(candidate) catch @panic("lost swept candidate");
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost swept parent");
    return outcomeOf(host.validateRuntimeAgainst(candidate, ancestor, scratch, .{}));
}

const sweep_strides = 16;

fn relocating(fail_index: usize) std.testing.FailingAllocator {
    return .init(a, .{ .fail_index = fail_index, .resize_fail_index = 0 });
}

pub fn following(index: usize, total: usize) usize {
    if (index < 3 or index + 3 >= total) return index + 1;
    return @min(index + @max(total / sweep_strides, 1), total - 3);
}

test "allocation failures in a resumed check retain nothing and decide like a full check" {
    const fx = try fixture();
    const index = 2;
    const child = fx.chain[index];
    const parent = fx.parent(index);
    const counted = try checks.Checks.create(.{ .plans = 4 });
    defer counted.release();
    try retainParent(counted, fx, index, .{});
    var counting = relocating(std.math.maxInt(usize));
    try expectOutcome(.{}, try ancestryWith(counted, child, parent, counting.allocator()));
    const total = counting.allocations;
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    try retainParent(shared, fx, index, .{});
    const records = statistics(shared).records;
    var fail_index: usize = 0;
    while (fail_index < total) : (fail_index = following(fail_index, total)) {
        var failing = relocating(fail_index);
        const outcome = try ancestryWith(shared, child, parent, failing.allocator());
        errdefer std.debug.print("allocation {d}: {any}\n", .{ fail_index, outcome });
        try std.testing.expectEqualStrings("OutOfMemory", outcome.failure);
        try std.testing.expectEqual(records, statistics(shared).records);
    }
    try expectOutcome(.{}, try ancestryWith(shared, child, parent, a));
    try std.testing.expectEqual(records + 1, statistics(shared).records);
    try std.testing.expect(statistics(shared).hits != 0);
}

const Retention = struct { allocations: usize, induced: bool };

fn retainedWith(
    fx: *const Fixture,
    index: usize,
    fail_index: usize,
    expected: [2]Outcome,
) !Retention {
    const child = fx.chain[index];
    var exhausted = relocating(fail_index);
    const shared = checks.handle(try checks.Ledger.sharing(exhausted.allocator(), .{ .plans = 0 }));
    defer shared.release();
    try retainParent(shared, fx, index, .{});
    const host = try hostOf(shared);
    defer destroyHost(host);
    try expectOutcome(expected[0], try ancestry(host, child, fx.parent(index), .{}));
    try expectOutcome(expected[1], try standalone(host, child, .{}));
    const observed = statistics(shared);
    try std.testing.expectEqual(observed.indexed_bytes, observed.retained_bytes);
    return .{ .allocations = exhausted.allocations, .induced = exhausted.has_induced_failure };
}

test "a lineage the shared checks cannot keep leaves every result as without sharing" {
    const fx = try fixture();
    const index = 2;
    const expected = [2]Outcome{
        try privately(ancestry, .{ fx.chain[index], fx.parent(index), ValidationPolicy{} }),
        try privately(standalone, .{ fx.chain[index], ValidationPolicy{} }),
    };
    const total = (try retainedWith(fx, index, std.math.maxInt(usize), expected)).allocations;
    var fail_index: usize = 1;
    while (fail_index < total) : (fail_index = following(fail_index, total)) {
        try std.testing.expect((try retainedWith(fx, index, fail_index, expected)).induced);
    }
}

test {
    _ = @import("lineage_lifetime_tests.zig");
    _ = @import("lineage_poison_tests.zig");
    _ = @import("lineage_corpus_tests.zig");
    _ = @import("lineage_depth_tests.zig");
}

fn declinedScratch(forgery: Forgery) !void {
    const fx = try fixture();
    const sibling = forgery == .sibling;
    const child = try forged(fx, fx.specialized[@intFromBool(!sibling)], forgery);
    defer a.free(child);
    try @import("shared_validation_tests.zig").declinedScratch(.{
        .child = child,
        .parent = if (sibling) fx.chain[0] else fx.specialized[0],
        .grandparent = fx.root,
    }, sibling);
}

test "a declined resume uses private scratch when the named parent is a sibling" {
    try declinedScratch(.sibling);
}

test "a declined resume uses private scratch when the restored terminal differs" {
    try declinedScratch(.terminal);
}

const DeepFixture = struct {
    inlined: Link,
    final: Link,
};

var deep_cached: ?DeepFixture = null;

fn deriveFixture(
    host: *Host,
    fx: *const Fixture,
    parent: []const u8,
    steps: []const relation.RecordStep,
    output: std.mem.Allocator,
) ![]u8 {
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost fixture ancestor");
    const proposal: compiler.RecordProposal = .{
        .selected = steps[steps.len - 1].successor,
        .steps = steps,
    };
    return host.deriveRecord(ancestor, output, fx.guest, proposal, .{});
}

pub fn deepFixture(fx: *const Fixture) !*const DeepFixture {
    if (deep_cached == null) deep_cached = try buildDeepFixture(fx);
    return &deep_cached.?;
}

fn buildDeepFixture(fx: *const Fixture) !DeepFixture {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(shared);
    defer destroyHost(host);
    const seed = fx.afterSpecialization();
    var held = try trusted.Artifact.init(a, seed.child, artifact.digest(seed.child));
    defer held.deinit();
    const guest = try data.program_image.Admitted.decode(a, fx.guest);
    defer guest.deinit();
    const proposal = try proposalOf(scratch, .inline_call, &held, guest);
    const third = try deriveFixture(host, fx, seed.child, proposal.steps, lasting);
    errdefer lasting.free(third);
    const forward = try relocated(scratch, proposal.selected);
    const backward = try relocated(scratch, forward.successor);
    const pair = [_]relation.RecordStep{
        try relation.encodeRecordStep(scratch, forward),
        try relation.encodeRecordStep(scratch, backward),
    };
    var suffix: [14]relation.RecordStep = undefined;
    for (&suffix, 0..) |*step, index| step.* = pair[index % pair.len];
    const parent = try deriveFixture(host, fx, third, suffix[0..13], lasting);
    errdefer lasting.free(parent);
    const child = try deriveFixture(host, fx, parent, suffix[13..], lasting);
    return .{
        .inlined = .{ .child = third, .parent = seed.child, .grandparent = seed.parent },
        .final = .{ .child = child, .parent = parent, .grandparent = third },
    };
}

test "specialization and sixteen further steps publish the same cuts cold and resumed" {
    const fx = try fixture();
    const deep = try deepFixture(fx);
    try driveChecked(fx, deep.inlined);
    const costs = try @import("shared_validation_tests.zig").unitCosts(deep.inlined.child);
    defer a.free(costs.steps);
    try std.testing.expectEqual(3, costs.steps.len);
    const old = cumulative(costs);
    try std.testing.expect(old.fold > (ValidationPolicy{}).work);
    const message = "specialization, relocation, inline call: cumulative fold {d}, decode {d}\n";
    std.debug.print(message, .{ old.fold, old.decode });
    try driveChecked(fx, deep.final);
}

fn guestAfterIdentities(fx: *const Fixture, output: std.mem.Allocator) !Link {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(shared);
    defer destroyHost(host);
    var root = try trusted.Artifact.init(a, fx.root, artifact.digest(fx.root));
    defer root.deinit();
    var exported = try compiler.exportSource(a, &root);
    defer exported.deinit();
    const steps: [8]relation.RecordStep = @splat(.{
        .successor = exported.value.selected.module,
        .rule = .identity,
    });
    const parent = try deriveFixture(host, fx, fx.root, &steps, output);
    errdefer output.free(parent);
    const guest = try data.program_image.Admitted.decode(a, fx.guest);
    defer guest.deinit();
    const last = try specialized(scratch, &exported, &root, guest);
    const record = try relation.encodeRecordStep(scratch, last);
    return .{
        .parent = parent,
        .child = try deriveFixture(host, fx, parent, &.{record}, output),
        .grandparent = fx.root,
    };
}

fn expectLastUnit(link: Link, work: u64, expected: Outcome) !void {
    const policy: ValidationPolicy = .{ .work = work };
    try expectOutcome(expected, try privately(standalone, .{ link.child, policy }));
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(shared);
    defer destroyHost(host);
    try expectOutcome(.{}, try standalone(host, link.parent, policy));
    const before = statistics(shared);
    try expectOutcome(expected, try standalone(host, link.child, policy));
    const alone = statistics(shared);
    try std.testing.expect(alone.hits > before.hits);
    try expectOutcome(expected, try ancestry(host, link.child, link.parent, policy));
    const against = statistics(shared);
    try std.testing.expect(against.hits > alone.hits);
    if (expected.failure.len == 0) {
        try std.testing.expectEqual(before.resumes + 1, alone.resumes);
        try std.testing.expectEqual(alone.resumes + 1, against.resumes);
    }
}

test "a cheap prefix lends no work to a guest specialization" {
    const fx = try fixture();
    const link = try guestAfterIdentities(fx, a);
    defer a.free(link.parent);
    defer a.free(link.child);
    const costs = try @import("shared_validation_tests.zig").unitCosts(link.child);
    defer a.free(costs.steps);
    try std.testing.expectEqual(9, costs.steps.len);
    const last = costs.steps[costs.steps.len - 1];
    const largest = @max(last.decode, last.fold);
    const below = largest - 1;
    var prefix = @max(costs.evidence_bytes, costs.envelope, costs.begin);
    for (costs.steps[0 .. costs.steps.len - 1]) |unit| {
        prefix = @max(prefix, unit.decode, unit.fold);
    }
    try std.testing.expect(below >= prefix);
    std.debug.print("prefix maximum {d}, specialization decode {d}, fold {d}\n", .{
        prefix, last.decode, last.fold,
    });
    try expectLastUnit(link, below, .{ .failure = "Limit", .reason = "RelationLimit" });
    try expectLastUnit(link, largest, .{});
}

test "shared ancestry with an evicted root export agrees with private ancestry at scratch limits" {
    if (!sweeps) return error.SkipZigTest;
    const fx = try fixture();
    const links = [_]Link{ fx.link(1), fx.link(kinds.len - 1), fx.afterSpecialization() };
    for (links) |link| try agreement.evictedExportAncestry(fx.root, link);
}

fn deriveWithPolicy(
    output: std.mem.Allocator,
    parent: []const u8,
    guest: []const u8,
    proposal: compiler.RecordProposal,
    shared: ?*checks.Checks,
    policy: ValidationPolicy,
) ![]u8 {
    const host = try hostOf(shared);
    defer destroyHost(host);
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost ceiling ancestor");
    return host.deriveRecord(ancestor, output, guest, proposal, policy);
}

fn derivationOutcome(
    parent: []const u8,
    guest: []const u8,
    proposal: compiler.RecordProposal,
    shared: ?*checks.Checks,
    policy: ValidationPolicy,
) !Outcome {
    const host = try hostOf(shared);
    defer destroyHost(host);
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost ceiling ancestor");
    const derived = host.deriveRecord(ancestor, a, guest, proposal, policy);
    defer if (derived) |bytes| a.free(bytes) else |_| {};
    return outcomeOf(derived);
}

fn nextProposal(
    arena: std.mem.Allocator,
    fx: *const Fixture,
    index: usize,
) !compiler.RecordProposal {
    const parent = fx.chain[index];
    var held = try trusted.Artifact.init(lasting, parent, artifact.digest(parent));
    defer held.deinit();
    const guest = try data.program_image.Admitted.decode(lasting, fx.guest);
    defer guest.deinit();
    return proposalOf(arena, kinds[index + 1], &held, guest);
}

test "derivation refuses a rewrite that would pass the step ceiling" {
    const fx = try fixture();
    const policy: ValidationPolicy = .{ .steps = 2 };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const within = try nextProposal(arena.allocator(), fx, 0);
    const child = try deriveWithPolicy(a, fx.chain[0], fx.guest, within, null, policy);
    defer a.free(child);
    try expectOutcome(.{}, try privately(standalone, .{ child, policy }));
    const beyond = try nextProposal(arena.allocator(), fx, 1);
    for ([_]bool{ false, true }) |sharing| {
        const shared = if (sharing) try checks.Checks.create(.{ .plans = 4 }) else null;
        defer if (shared) |held| held.release();
        const refused = try derivationOutcome(fx.chain[1], fx.guest, beyond, shared, policy);
        try expectOutcome(.{ .failure = "Limit", .reason = "RelationLimit" }, refused);
    }
}

const identity_depth = 257;
const identity_batch = 16;
var identities: ?[]const u8 = null;

fn identityLineage() ![]const u8 {
    if (identities) |bytes| return bytes;
    const fx = try fixture();
    var root = try trusted.Artifact.init(lasting, fx.root, artifact.digest(fx.root));
    defer root.deinit();
    var exported = try compiler.exportSource(lasting, &root);
    defer exported.deinit();
    const module = exported.value.selected.module;
    const batch: [identity_batch]relation.RecordStep = @splat(.{
        .successor = module,
        .rule = .identity,
    });
    const policy: ValidationPolicy = .{ .steps = identity_depth };
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    var parent: []const u8 = fx.root;
    var depth: usize = 0;
    while (depth < identity_depth) {
        const count = @min(identity_batch, identity_depth - depth);
        const proposal: compiler.RecordProposal = .{ .selected = module, .steps = batch[0..count] };
        const child = try deriveWithPolicy(lasting, parent, fx.guest, proposal, shared, policy);
        if (depth != 0) lasting.free(parent);
        parent = child;
        depth += count;
    }
    identities = parent;
    return parent;
}

test "a lineage of 257 identity steps is refused at the default step ceiling" {
    const bytes = try identityLineage();
    const limited: Outcome = .{ .failure = "Limit", .reason = "RelationLimit" };
    try expectOutcome(limited, try privately(standalone, .{ bytes, ValidationPolicy{} }));
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(shared);
    defer destroyHost(host);
    try expectOutcome(limited, try standalone(host, bytes, .{}));
}

test "a lineage of 257 identity steps passes a ceiling of 257 steps" {
    if (!sweeps) return error.SkipZigTest;
    const bytes = try identityLineage();
    const policy: ValidationPolicy = .{ .steps = identity_depth };
    try expectOutcome(.{}, try privately(standalone, .{ bytes, policy }));
    const below: ValidationPolicy = .{ .steps = identity_depth - 1 };
    const limited: Outcome = .{ .failure = "Limit", .reason = "RelationLimit" };
    try expectOutcome(limited, try privately(standalone, .{ bytes, below }));
    try @import("lineage_corpus_tests.zig").expectIdentityLineage(identity_depth, bytes);
}
