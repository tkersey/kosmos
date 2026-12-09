// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const w6 = @import("w6.zig");
const facade = @import("../semantic/session.zig");
const compiler = @import("../semantic/runtime_compiler.zig");
const trusted = @import("../semantic/trusted.zig");
const artifact = @import("../semantic/artifact.zig");
const boundary = @import("../boundary/host.zig");
const functions = @import("../boundary/functions.zig");
const checks = @import("../boundary/checks.zig");
const errors = @import("../boundary/errors.zig");
const projection = @import("../semantic/projection.zig");
const transformation = @import("../semantic/transformation.zig");
const root_exports = @import("../semantic/root_exports.zig");
const packaged = @import("../semantic_packaged.zig");
const base = @import("../base/session.zig");
const source = @import("horos").source;
const ValidationPolicy = functions.ValidationPolicy;
const a = std.testing.allocator;

const Checker = enum { first, second };

fn Counting(comptime checker: Checker) type {
    return struct {
        threadlocal var validations: usize = 0;
        threadlocal var ancestries: usize = 0;
        pub const name = @tagName(checker);
        pub const DeriveOptions = compiler.DeriveOptions;
        pub const deriveRecord = compiler.deriveRecord;

        pub fn validateWithPolicy(
            allocator: std.mem.Allocator,
            admitted: *const trusted.Artifact,
            policy: compiler.ValidationPolicy,
        ) !void {
            validations += 1;
            return compiler.validateWithPolicy(allocator, admitted, policy);
        }

        pub fn validateAgainstWithPolicy(
            allocator: std.mem.Allocator,
            candidate: *const trusted.Artifact,
            ancestor: *const trusted.Artifact,
            policy: compiler.ValidationPolicy,
        ) !void {
            ancestries += 1;
            return compiler.validateAgainstWithPolicy(allocator, candidate, ancestor, policy);
        }
    };
}

const First = Counting(.first);
const Second = Counting(.second);
const capacities: boundary.Capacities = .{ .prepared = 1, .resident = 0, .runtime = 3 };

fn hostOf(comptime checker: Checker, shared: ?*checks.Checks) !*boundary.HostOf(Counting(checker)) {
    const Host = boundary.HostOf(Counting(checker));
    const selected = shared orelse return Host.create(a, capacities);
    return Host.createWithChecks(a, capacities, selected);
}

fn destroyHost(host: anytype) void {
    host.destroy() catch @panic("busy checks Host");
}

const Fixtures = struct {
    root: []u8,
    candidate: []u8,
    helper: []u8,
    rooted: []u8,

    fn init() !Fixtures {
        var root = try facade.builtin(a);
        defer root.deinit();
        const program = try data.program_image.Admitted.decode(a, w6.image);
        defer program.deinit();
        var derived = try @import("w6_setup.zig").derived(a, &root, program);
        defer derived.deinit();
        const root_bytes = try root.encode(a);
        errdefer a.free(root_bytes);
        const candidate = try derived.encode(a);
        errdefer a.free(candidate);
        const helper = try swappedHelpers(&derived);
        errdefer a.free(helper);
        return .{
            .root = root_bytes,
            .candidate = candidate,
            .helper = helper,
            .rooted = try changedRoot(candidate, root_bytes),
        };
    }

    fn deinit(self: *Fixtures) void {
        for ([_][]u8{ self.root, self.candidate, self.helper, self.rooted }) |bytes| a.free(bytes);
        self.* = undefined;
    }

    fn all(self: *const Fixtures) [4][]const u8 {
        return .{ self.root, self.candidate, self.helper, self.rooted };
    }
};

fn swappedHelpers(derived: *const trusted.Artifact) ![]u8 {
    var bundle = try derived.bundle();
    const projector = bundle.recovery.projector;
    bundle.recovery.projector = bundle.recovery.storage;
    bundle.recovery.storage = projector;
    return artifact.encode(a, bundle);
}

fn changedRoot(candidate: []const u8, root: []const u8) ![]u8 {
    const start = std.mem.indexOf(u8, candidate, root) orelse return error.MissingWitness;
    const bytes = try a.dupe(u8, candidate);
    bytes[start + root.len / 2] ^= 1;
    return bytes;
}

const Outcome = struct { failure: []const u8 = "", reason: []const u8 = "" };

fn outcomeOf(result: anytype) Outcome {
    if (result) |_| return .{} else |err| return .{
        .failure = @errorName(err),
        .reason = errors.refusal(),
    };
}

fn prepared(host: anytype, bytes: []const u8, policy: ValidationPolicy) !Outcome {
    const admitted = host.admitRuntime(a, bytes, artifact.digest(bytes));
    const runtime = admitted catch return outcomeOf(admitted);
    defer host.releaseRuntime(runtime) catch @panic("lost checks runtime");
    const preparation = host.prepareWithRuntime(a, w6.image, runtime, policy);
    const outcome = outcomeOf(preparation);
    if (preparation) |selected| try host.releasePrepared(selected) else |_| {}
    return outcome;
}

fn ancestry(host: anytype, bytes: []const u8, parent: []const u8) !Outcome {
    const admitted = host.admitRuntime(a, bytes, artifact.digest(bytes));
    const candidate = admitted catch return outcomeOf(admitted);
    defer host.releaseRuntime(candidate) catch @panic("lost checks candidate");
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost checks ancestor");
    return outcomeOf(host.validateRuntimeAgainst(candidate, ancestor, a, .{}));
}

fn expectOutcome(expected: Outcome, actual: Outcome) !void {
    try std.testing.expectEqualStrings(expected.failure, actual.failure);
    try std.testing.expectEqualStrings(expected.reason, actual.reason);
}

test "a Host sharing checks prepares a candidate another Host checked without checking again" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const worker = try hostOf(.first, shared);
    defer destroyHost(worker);
    const execution = try hostOf(.first, shared);
    defer destroyHost(execution);
    const isolated = try hostOf(.first, null);
    defer destroyHost(isolated);
    First.ancestries = 0;
    try expectOutcome(.{}, try ancestry(worker, fixtures.candidate, fixtures.root));
    try std.testing.expectEqual(1, First.ancestries);
    First.validations = 0;
    try expectOutcome(.{}, try prepared(execution, fixtures.candidate, .{}));
    try std.testing.expectEqual(0, First.validations);
    try expectOutcome(.{}, try prepared(isolated, fixtures.candidate, .{}));
    try std.testing.expectEqual(1, First.validations);
    const observed = checks.statistics(shared);
    try std.testing.expectEqual(1, observed.records);
    try std.testing.expectEqual(1, observed.hits);
}

test "a shared verdict serves only its own policy, checker and artifact identity" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const worker = try hostOf(.first, shared);
    defer destroyHost(worker);
    try expectOutcome(.{}, try ancestry(worker, fixtures.candidate, fixtures.root));
    const execution = try hostOf(.first, shared);
    defer destroyHost(execution);
    First.validations = 0;
    const scant = try prepared(execution, fixtures.candidate, .{ .work = 1 });
    try expectOutcome(.{ .failure = "Limit", .reason = "RelationLimit" }, scant);
    const approved = [_]artifact.Digest{artifact.digest(fixtures.root)};
    try expectOutcome(.{}, try prepared(execution, fixtures.candidate, .{
        .approved_roots = &approved,
    }));
    try std.testing.expectEqual(2, First.validations);
    const other = try hostOf(.second, shared);
    defer destroyHost(other);
    Second.validations = 0;
    try expectOutcome(.{}, try prepared(other, fixtures.candidate, .{}));
    try std.testing.expectEqual(1, Second.validations);
    for ([_][]const u8{ fixtures.helper, fixtures.rooted }, 3..) |forged, validations| {
        const isolated = try hostOf(.first, null);
        defer destroyHost(isolated);
        const expected = try prepared(isolated, forged, .{});
        try std.testing.expect(expected.failure.len != 0);
        First.validations = validations;
        try expectOutcome(expected, try prepared(execution, forged, .{}));
        try std.testing.expectEqual(validations + 1, First.validations);
    }
}

test "a failed ancestry check records no verdict for another Host" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const worker = try hostOf(.first, shared);
    defer destroyHost(worker);
    for ([_][2][]const u8{
        .{ fixtures.helper, fixtures.root },
        .{ fixtures.rooted, fixtures.root },
        .{ fixtures.candidate, fixtures.candidate },
        .{ fixtures.candidate, fixtures.helper },
    }) |pair| {
        const outcome = try ancestry(worker, pair[0], pair[1]);
        try std.testing.expect(outcome.failure.len != 0);
    }
    try std.testing.expectEqual(0, checks.statistics(shared).records);
    const execution = try hostOf(.first, shared);
    defer destroyHost(execution);
    First.validations = 0;
    try expectOutcome(.{}, try prepared(execution, fixtures.candidate, .{}));
    try std.testing.expectEqual(1, First.validations);
}

test "every fixture prepares identically with and without a shared earlier check" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    const policies = [_]ValidationPolicy{ .{}, .{ .work = 1 } };
    for (fixtures.all()) |bytes| for (policies) |policy| {
        const isolated = try hostOf(.first, null);
        defer destroyHost(isolated);
        const expected = try prepared(isolated, bytes, policy);
        const shared = try checks.Checks.create(.{ .plans = 4 });
        defer shared.release();
        const worker = try hostOf(.first, shared);
        defer destroyHost(worker);
        _ = try ancestry(worker, bytes, fixtures.root);
        const execution = try hostOf(.first, shared);
        defer destroyHost(execution);
        try expectOutcome(expected, try prepared(execution, bytes, policy));
        try expectOutcome(expected, try prepared(execution, bytes, policy));
    };
}

test "the shared ledger evicts its oldest verdict at capacity and counts every lookup" {
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const ledger = checks.ledger(shared);
    var bindings: [checks.Ledger.capacity + 1][32]u8 = undefined;
    for (&bindings, 0..) |*binding, index| {
        std.crypto.hash.sha2.Sha256.hash(std.mem.asBytes(&index), binding, .{});
        ledger.record(binding.*);
        ledger.record(binding.*);
    }
    try std.testing.expect(!ledger.holds(bindings[0]));
    for (bindings[1..]) |binding| try std.testing.expect(ledger.holds(binding));
    const observed = checks.statistics(shared);
    try std.testing.expectEqual(bindings.len, observed.records);
    try std.testing.expectEqual(bindings.len - 1, observed.hits);
    try std.testing.expectEqual(1, observed.misses);
    try std.testing.expectEqual(0, observed.contended);
}

test "Hosts keep shared checks alive after the embedder releases its reference" {
    const shared = try checks.Checks.create(.{ .plans = 4 });
    const first = try hostOf(.first, try shared.retain());
    shared.release();
    const second = try hostOf(.first, shared);
    shared.release();
    destroyHost(first);
    const ledger = checks.ledger(shared);
    var binding: [32]u8 = @splat(7);
    ledger.record(binding);
    try std.testing.expect(ledger.holds(binding));
    binding[0] = 8;
    try std.testing.expect(!ledger.holds(binding));
    destroyHost(second);
}

fn proposalFor(arena: std.mem.Allocator, parent: *const trusted.Artifact) !compiler.RecordProposal {
    var exported = try compiler.exportSource(arena, parent);
    defer exported.deinit();
    var builder = source.Builder.init(arena);
    defer builder.deinit();
    var lowered = try source.lower(arena, try transformation.scalar(&builder));
    defer lowered.deinit();
    var prepared_program = try base.Prepared.init(arena, try lowered.encode(arena));
    defer prepared_program.deinit();
    const input = try projection.encode(transformation.Input, arena, .{
        .module = exported.value.selected.module,
        .edits_max = 1,
    });
    var session = try base.Session.start(a, &prepared_program, input, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    if (outcome != .completed) return error.MissingWitness;
    const bytes = try session.bytes(&outcome.completed);
    return (try projection.decode(compiler.RecordProposal, arena, bytes)).value;
}

fn derivedBy(host: anytype, parent: []const u8, proposal: compiler.RecordProposal) ![]u8 {
    const ancestor = try host.admitRuntime(a, parent, artifact.digest(parent));
    defer host.releaseRuntime(ancestor) catch @panic("lost derivation ancestor");
    return host.deriveRecord(ancestor, a, w6.image, proposal, .{});
}

test "one rewrite through Hosts sharing checks builds and checks the root once" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var root = try facade.builtin(a);
    defer root.deinit();
    const proposal = try proposalFor(arena.allocator(), &root);
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const deriver = try hostOf(.first, shared);
    defer destroyHost(deriver);
    const bytes = try derivedBy(deriver, fixtures.root, proposal);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, fixtures.candidate, bytes);
    try std.testing.expectEqual(1, checks.statistics(shared).exports.?.misses);
    const worker = try hostOf(.first, shared);
    defer destroyHost(worker);
    try expectOutcome(.{}, try ancestry(worker, bytes, fixtures.root));
    const execution = try hostOf(.first, shared);
    defer destroyHost(execution);
    First.validations = 0;
    try expectOutcome(.{}, try prepared(execution, bytes, .{}));
    try std.testing.expectEqual(0, First.validations);
    const observed = checks.statistics(shared).exports.?;
    try std.testing.expectEqual(1, observed.misses);
    try std.testing.expectEqual(2, observed.hits);
    try std.testing.expectEqual(0, observed.contended);
}

const Chain = struct {
    first: []u8,
    second: []u8,

    fn init(fixtures: *const Fixtures, host: anytype) !Chain {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var root = try trusted.Artifact.init(a, fixtures.root, artifact.digest(fixtures.root));
        defer root.deinit();
        const first = try derivedBy(host, fixtures.root, try proposalFor(arena.allocator(), &root));
        errdefer a.free(first);
        var parent = try trusted.Artifact.init(a, first, artifact.digest(first));
        defer parent.deinit();
        const next = try proposalFor(arena.allocator(), &parent);
        return .{ .first = first, .second = try derivedBy(host, first, next) };
    }

    fn deinit(self: *Chain) void {
        a.free(self.first);
        a.free(self.second);
        self.* = undefined;
    }
};

test "rewrites and checks agree byte for byte with and without a shared root export" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    const isolated = try hostOf(.first, null);
    defer destroyHost(isolated);
    var expected = try Chain.init(&fixtures, isolated);
    defer expected.deinit();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const warm = try hostOf(.first, shared);
    defer destroyHost(warm);
    try expectOutcome(.{}, try ancestry(warm, fixtures.candidate, fixtures.root));
    var actual = try Chain.init(&fixtures, warm);
    defer actual.deinit();
    try std.testing.expectEqualSlices(u8, expected.first, actual.first);
    try std.testing.expectEqualSlices(u8, expected.second, actual.second);
    try std.testing.expectEqual(2, checks.statistics(shared).exports.?.misses);
    const pairs = [_][2][]const u8{
        .{ expected.first, fixtures.root },  .{ expected.second, expected.first },
        .{ expected.second, fixtures.root }, .{ fixtures.helper, fixtures.root },
        .{ fixtures.rooted, fixtures.root }, .{ expected.first, expected.second },
    };
    for (pairs) |pair| {
        const reference = try hostOf(.first, null);
        defer destroyHost(reference);
        const outcome = try ancestry(reference, pair[0], pair[1]);
        try expectOutcome(outcome, try ancestry(warm, pair[0], pair[1]));
        for ([_]ValidationPolicy{ .{}, .{ .work = 1 } }) |policy| {
            const fresh = try hostOf(.first, null);
            defer destroyHost(fresh);
            const execution = try hostOf(.first, shared);
            defer destroyHost(execution);
            const verdict = try prepared(fresh, pair[0], policy);
            try expectOutcome(verdict, try prepared(execution, pair[0], policy));
        }
    }
}

fn leaseOutcome(
    exports: *root_exports.Exports,
    root: *const trusted.Artifact,
    policy: compiler.ValidationPolicy,
) !Outcome {
    var selected = policy;
    selected.exports = exports;
    const admitted = (try trusted.view(root)).borrow();
    var leased = root_exports.lease(a, &admitted, selected) catch |err|
        return .{ .failure = @errorName(err) };
    leased.release();
    return .{};
}

fn changedHelpers(root: *const trusted.Artifact) !trusted.Artifact {
    const bytes = try swappedHelpers(root);
    defer a.free(bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

test "a shared root export serves only its own root, policy and checker" {
    const ledger = try checks.Ledger.sharing(a, .{ .plans = 0 });
    defer ledger.release();
    const exports = ledger.shared().?;
    var root = try facade.builtin(a);
    defer root.deinit();
    const policy: compiler.ValidationPolicy = .{ .horos_package = packaged.horos_package };
    for (0..2) |_| try expectOutcome(.{}, try leaseOutcome(exports, &root, policy));
    try std.testing.expectEqual(1, exports.statistics().misses);
    try std.testing.expectEqual(1, exports.statistics().hits);
    const identity = [_]artifact.Digest{try root.identity()};
    for ([_]compiler.ValidationPolicy{
        .{ .horos_package = packaged.horos_package, .work = policy.work + 1 },
        .{ .horos_package = packaged.horos_package, .approved_roots = &identity },
        .{},
    }, 2..) |changed, misses| {
        try expectOutcome(.{}, try leaseOutcome(exports, &root, changed));
        try std.testing.expectEqual(misses, exports.statistics().misses);
    }
    var foreign = exports.checker;
    foreign[0] ^= 1;
    exports.checker = foreign;
    try expectOutcome(.{}, try leaseOutcome(exports, &root, policy));
    try std.testing.expectEqual(5, exports.statistics().misses);
    var helper = try changedHelpers(&root);
    defer helper.deinit();
    for (6..8) |misses| {
        const outcome = try leaseOutcome(exports, &helper, policy);
        try std.testing.expect(outcome.failure.len != 0);
        try std.testing.expectEqual(misses, exports.statistics().misses);
    }
}

test "a shared root export that cannot be stored leaves every result as without sharing" {
    var fixtures = try Fixtures.init();
    defer fixtures.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var root = try trusted.Artifact.init(a, fixtures.root, artifact.digest(fixtures.root));
    defer root.deinit();
    const proposal = try proposalFor(arena.allocator(), &root);
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 1 });
    const shared = checks.handle(try checks.Ledger.sharing(exhausted.allocator(), .{ .plans = 0 }));
    defer shared.release();
    const host = try boundary.HostOf(First).createWithChecks(a, capacities, shared);
    defer destroyHost(host);
    const bytes = try derivedBy(host, fixtures.root, proposal);
    defer a.free(bytes);
    try std.testing.expectEqualSlices(u8, fixtures.candidate, bytes);
    for (fixtures.all()) |candidate| {
        const reference = try hostOf(.first, null);
        defer destroyHost(reference);
        const expected = try ancestry(reference, candidate, fixtures.root);
        try expectOutcome(expected, try ancestry(host, candidate, fixtures.root));
    }
    const observed = checks.statistics(shared).exports.?;
    try std.testing.expectEqual(0, observed.hits);
    try std.testing.expect(observed.misses >= 4);
}

const Public = functions.Compiler(compiler);

const Trial = struct {
    fixtures: Fixtures,
    arena: std.heap.ArenaAllocator,
    proposal: compiler.RecordProposal,
    next: compiler.RecordProposal,

    fn init(self: *Trial) !void {
        self.fixtures = try Fixtures.init();
        errdefer self.fixtures.deinit();
        self.arena = .init(a);
        errdefer self.arena.deinit();
        const storage = self.arena.allocator();
        const bytes = self.fixtures.root;
        var root = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
        defer root.deinit();
        self.proposal = try proposalFor(storage, &root);
        const first = self.fixtures.candidate;
        var parent = try trusted.Artifact.init(a, first, artifact.digest(first));
        defer parent.deinit();
        self.next = try proposalFor(storage, &parent);
    }

    fn deinit(self: *Trial) void {
        self.arena.deinit();
        self.fixtures.deinit();
        self.* = undefined;
    }
};

const Operation = enum {
    root,
    ancestry,
    derivation,
    descendant,
    root_source,
    descendant_source,
};

const Swept = struct {
    failure: []const u8 = "",
    allocations: usize = 0,
    allocated_bytes: usize = 0,
    digest: [32]u8 = @splat(0),

    fn expectEqual(expected: Swept, actual: Swept) !void {
        try std.testing.expectEqualStrings(expected.failure, actual.failure);
        try std.testing.expectEqual(expected.allocations, actual.allocations);
        try std.testing.expectEqual(expected.allocated_bytes, actual.allocated_bytes);
        try std.testing.expectEqualSlices(u8, &expected.digest, &actual.digest);
    }
};

fn admittedBy(host: anytype, bytes: []const u8) !boundary.RuntimeArtifact {
    return host.admitRuntime(a, bytes, artifact.digest(bytes));
}

fn sourceDigest(value: Public.ExportedSource) ![32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(&value.approved_root);
    var writer: data.wire.Writer = .{ .hasher = &hash };
    try data.record.writeAlloc(compiler.SourceBundle, a, value.source.lowering, &writer);
    return hash.finalResult();
}

fn exportedDigest(scratch: std.mem.Allocator, bytes: []const u8, shared: ?*checks.Checks) ![32]u8 {
    var arena = std.heap.ArenaAllocator.init(scratch);
    defer arena.deinit();
    const storage = arena.allocator();
    const identity = artifact.digest(bytes);
    const value = if (shared) |selected|
        try Public.exportSourceWithChecks(storage, bytes, identity, .{}, selected)
    else
        try Public.exportSource(storage, bytes, identity, .{});
    return sourceDigest(value);
}

fn derivedDigest(
    host: anytype,
    scratch: std.mem.Allocator,
    parent: []const u8,
    proposal: compiler.RecordProposal,
) ![32]u8 {
    const ancestor = try admittedBy(host, parent);
    defer host.releaseRuntime(ancestor) catch @panic("lost swept ancestor");
    const bytes = try host.deriveRecord(ancestor, scratch, w6.image, proposal, .{});
    defer scratch.free(bytes);
    return artifact.digest(bytes);
}

fn perform(
    trial: *const Trial,
    operation: Operation,
    host: anytype,
    shared: ?*checks.Checks,
    scratch: std.mem.Allocator,
) ![32]u8 {
    const fixtures = &trial.fixtures;
    switch (operation) {
        .root, .ancestry => {
            const root = try admittedBy(host, fixtures.root);
            defer host.releaseRuntime(root) catch @panic("lost swept root");
            if (operation == .root) {
                try host.validateRuntime(root, scratch, .{});
            } else {
                const candidate = try admittedBy(host, fixtures.candidate);
                defer host.releaseRuntime(candidate) catch @panic("lost swept candidate");
                try host.validateRuntimeAgainst(candidate, root, scratch, .{});
            }
            return @splat(0);
        },
        .derivation => return derivedDigest(host, scratch, fixtures.root, trial.proposal),
        .descendant => return derivedDigest(host, scratch, fixtures.candidate, trial.next),
        .root_source => return exportedDigest(scratch, fixtures.root, shared),
        .descendant_source => return exportedDigest(scratch, fixtures.candidate, shared),
    }
}

const rigid: std.mem.Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = rigidAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = rigidFree,
    },
};

fn rigidAlloc(_: *anyopaque, len: usize, alignment: std.mem.Alignment, at: usize) ?[*]u8 {
    return a.rawAlloc(len, alignment, at);
}

fn rigidFree(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, at: usize) void {
    a.rawFree(memory, alignment, at);
}

fn swept(
    trial: *const Trial,
    operation: Operation,
    shared: ?*checks.Checks,
    fail_index: usize,
) !Swept {
    const host = try hostOf(.first, shared);
    defer destroyHost(host);
    var failing = std.testing.FailingAllocator.init(rigid, .{ .fail_index = fail_index });
    var result: Swept = .{};
    if (perform(trial, operation, host, shared, failing.allocator())) |digest| {
        result.digest = digest;
    } else |err| result.failure = @errorName(err);
    result.allocations = failing.allocations;
    result.allocated_bytes = failing.allocated_bytes;
    return result;
}

const sweep_strides = 16;

fn following(index: usize, total: usize) usize {
    if (index < 3 or index + 3 >= total) return index + 1;
    return @min(index + @max(total / sweep_strides, 1), total - 3);
}

fn expectColdEqualsPrivate(trial: *const Trial, operation: Operation) !void {
    const complete = try swept(trial, operation, null, std.math.maxInt(usize));
    try std.testing.expectEqualStrings("", complete.failure);
    var index: usize = 0;
    while (index <= complete.allocations) : (index = following(index, complete.allocations)) {
        const private = try swept(trial, operation, null, index);
        const shared = try checks.Checks.create(.{ .plans = 4 });
        defer shared.release();
        const cold = try swept(trial, operation, shared, index);
        errdefer std.debug.print("{t} at {d}: {any} {any}\n", .{ operation, index, private, cold });
        try private.expectEqual(cold);
    }
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    try complete.expectEqual(try swept(trial, operation, shared, std.math.maxInt(usize)));
    const warm = try swept(trial, operation, shared, std.math.maxInt(usize));
    try std.testing.expectEqualStrings("", warm.failure);
    try std.testing.expectEqualSlices(u8, &complete.digest, &warm.digest);
}

test "a cold shared check fails at the same caller allocation as a private check" {
    if (!@import("lineage_sweeps").enabled) return error.SkipZigTest;
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();
    for (std.enums.values(Operation)) |operation| try expectColdEqualsPrivate(&trial, operation);
}

const retention_allocations_max = 192;

const Kept = struct {
    swept: Swept,
    exports: u64,
    lineages: u64,
    induced: bool,
    allocations: usize,
};

fn keptBytes(trial: *const Trial, op: Operation, index: usize) !Kept {
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
    const shared = checks.handle(try checks.Ledger.sharing(exhausted.allocator(), .{ .plans = 0 }));
    defer shared.release();
    const actual = try swept(trial, op, shared, std.math.maxInt(usize));
    const observed = checks.statistics(shared);
    return .{
        .swept = actual,
        .exports = observed.exports.?.retained_bytes,
        .lineages = observed.lineages.?.retained_bytes,
        .induced = exhausted.has_induced_failure,
        .allocations = exhausted.allocations,
    };
}

test "a root export the shared checks cannot keep leaves every result as without sharing" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();
    const building = [_]Operation{
        .ancestry, .derivation, .descendant, .root_source, .descendant_source,
    };
    for (building) |op| {
        const expected = try swept(&trial, op, null, std.math.maxInt(usize));
        const complete = try keptBytes(&trial, op, std.math.maxInt(usize));
        try std.testing.expect(complete.exports > 0);
        try std.testing.expect(complete.allocations < retention_allocations_max);
        var index: usize = 1;
        while (index < complete.allocations) : (index = following(index, complete.allocations)) {
            const kept = try keptBytes(&trial, op, index);
            try std.testing.expectEqualStrings(expected.failure, kept.swept.failure);
            try std.testing.expectEqualSlices(u8, &expected.digest, &kept.swept.digest);
            try std.testing.expect(kept.induced);
            try std.testing.expect(kept.exports == 0 or kept.exports == complete.exports);
            try std.testing.expect(kept.lineages == 0 or kept.lineages == complete.lineages);
        }
    }
}

const Sharer = struct {
    trial: *const Trial,
    shared: *checks.Checks,
    start: *std.atomic.Value(bool),
    derived: [32]u8 = @splat(0),
    descendant: [32]u8 = @splat(0),
    source: [32]u8 = @splat(0),
    failure: ?anyerror = null,

    fn run(self: *Sharer) void {
        self.share() catch |err| {
            self.failure = err;
        };
    }

    fn share(self: *Sharer) !void {
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint(); // tiger: event-loop
        const host = try hostOf(.first, self.shared);
        defer destroyHost(host);
        self.source = try perform(self.trial, .descendant_source, host, self.shared, a);
        self.derived = try perform(self.trial, .derivation, host, self.shared, a);
        _ = try perform(self.trial, .ancestry, host, self.shared, a);
        self.descendant = try perform(self.trial, .descendant, host, self.shared, a);
        try expectOutcome(.{}, try prepared(host, self.trial.fixtures.candidate, .{}));
    }
};

test "Hosts on several threads share one checks object and agree with a private Host" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();
    const isolated = try hostOf(.first, null);
    defer destroyHost(isolated);
    const derived = try perform(&trial, .derivation, isolated, null, a);
    const descendant = try perform(&trial, .descendant, isolated, null, a);
    const source_digest = try perform(&trial, .descendant_source, isolated, null, a);
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    var start: std.atomic.Value(bool) = .init(false);
    var sharers: [4]Sharer = @splat(.{ .trial = &trial, .shared = shared, .start = &start });
    var threads: [sharers.len]std.Thread = undefined;
    var active: usize = 0;
    defer {
        start.store(true, .release);
        for (threads[0..active]) |thread| thread.join();
    }
    for (&sharers, &threads) |*sharer, *thread| {
        thread.* = try std.Thread.spawn(.{}, Sharer.run, .{sharer});
        active += 1;
    }
    start.store(true, .release);
    for (threads) |thread| thread.join();
    active = 0;
    for (sharers) |sharer| {
        if (sharer.failure) |err| return err;
        try std.testing.expectEqualSlices(u8, &derived, &sharer.derived);
        try std.testing.expectEqualSlices(u8, &descendant, &sharer.descendant);
        try std.testing.expectEqualSlices(u8, &source_digest, &sharer.source);
    }
    const observed = checks.statistics(shared).exports.?;
    try std.testing.expect(observed.hits > 0);
    try std.testing.expect(observed.retained_bytes > 0);
}

test "a source export served from shared checks matches the private export byte for byte" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(.first, null);
    defer destroyHost(host);
    for ([_]Operation{ .root_source, .descendant_source }) |operation| {
        const expected = try perform(&trial, operation, host, null, a);
        for (0..2) |_| {
            const actual = try perform(&trial, operation, host, shared, a);
            try std.testing.expectEqualSlices(u8, &expected, &actual);
        }
    }
    const observed = checks.statistics(shared).exports.?;
    try std.testing.expectEqual(1, observed.misses);
    try std.testing.expectEqual(3, observed.hits);
}

test "a rewrite of a rewrite reuses the retained root once its carried bytes match" {
    var trial: Trial = undefined;
    try trial.init();
    defer trial.deinit();
    const shared = try checks.Checks.create(.{ .plans = 4 });
    defer shared.release();
    const host = try hostOf(.first, shared);
    defer destroyHost(host);
    const derived = try perform(&trial, .derivation, host, shared, a);
    try std.testing.expectEqualSlices(u8, &artifact.digest(trial.fixtures.candidate), &derived);
    const before = checks.statistics(shared).exports.?;
    const isolated = try hostOf(.first, null);
    defer destroyHost(isolated);
    const expected = try perform(&trial, .descendant, isolated, null, a);
    const actual = try perform(&trial, .descendant, host, shared, a);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
    _ = try perform(&trial, .ancestry, host, shared, a);
    const after = checks.statistics(shared).exports.?;
    try std.testing.expectEqual(before.misses, after.misses);
    try std.testing.expectEqual(before.hits + 3, after.hits);
    const forged = try ancestry(host, trial.fixtures.rooted, trial.fixtures.root);
    try expectOutcome(try ancestry(isolated, trial.fixtures.rooted, trial.fixtures.root), forged);
    try std.testing.expect(forged.failure.len != 0);
}

test "a leased root export stays indexed when an idle export can supply the slot" {
    const ledger = try checks.Ledger.sharing(a, .{ .plans = 0 });
    defer ledger.release();
    const exports = ledger.shared().?;
    var root = try facade.builtin(a);
    defer root.deinit();
    const admitted = (try trusted.view(&root)).borrow();
    const policy: compiler.ValidationPolicy = .{ .exports = exports };
    var exported = try @import("../semantic/compiler.zig").exportRoot(a, &admitted, .{});
    defer exported.deinit();
    var leased = try root_exports.lease(a, &admitted, policy);
    leased.release();
    const kept = exports.statistics().retained_bytes;
    const compact = @import("../semantic/compact_source.zig");
    const overhead = @import("../semantic/shared_storage.zig").Block.overhead(.exports);
    try std.testing.expectEqual(overhead + try compact.measure(a, exported.value), kept);
    try std.testing.expect(kept * 4 < exported.arena.queryCapacity());
    leased = try root_exports.lease(a, &admitted, policy);
    try std.testing.expect(leased.shared());
    try std.testing.expect(try data.record.equalAlloc(
        compiler.SourceBundle,
        a,
        exported.value,
        leased.root().value,
    ));
    const capacity = root_exports.Exports.capacity;
    for (0..capacity) |index| {
        var changed = policy;
        changed.work += index + 1;
        var other = try root_exports.lease(a, &admitted, changed);
        other.release();
    }
    try std.testing.expectEqual(1, exports.statistics().evictions);
    try std.testing.expectEqual(kept * capacity, exports.statistics().retained_bytes);
    try std.testing.expect(root_exports.holds(&admitted, policy));
    leased.release();
    try std.testing.expectEqual(kept * capacity, exports.statistics().retained_bytes);
}

fn blobProgram(opcode: data.program.Opcode, from: u64, to: u64) ![]u8 {
    const span = opcode == .blob_span;
    const inputs: []const u64 = if (span) &.{ 0, 1, 2, 3 } else &.{ 0, 1, 2 };
    const capacity: data.program.InstructionFailure = .{ .kind = .capacity_exceeded, .value = 0 };
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = to, .failure = 0 },
        .schemas = &.{ .unit, .u64, .text, .bytes, .{ .bounded_bytes = 8 }, .u8, .{
            .array = .{ .element = 5, .length = 4 },
        } },
        .constants = &.{.{ .schema = 0, .bytes = &.{} }},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = inputs,
            .layout = .{ .slots = &.{ from, 1, 1, 3, to } },
            .result = to,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &.{.{
                .destination = 4,
                .opcode = opcode,
                .operands = inputs,
                .failures = if (span) &.{} else &.{capacity},
            }},
            .terminator = .{ .return_value = 4 },
        }},
    };
    return data.program_image.encodeAlloc(a, data.program_image.Image.unhinted(program));
}

test "guest preparation, base admission and projections accept blob_span and blob re-typings" {
    const Prepared = @import("../interpreter_v2/prepared.zig").Prepared;
    const profile = @import("../base/profile.zig");
    const Case = struct { opcode: data.program.Opcode, from: u64, to: u64 };
    for ([_]Case{
        .{ .opcode = .blob_span, .from = 3, .to = 1 },
        .{ .opcode = .blob_slice, .from = 2, .to = 3 },
        .{ .opcode = .blob_slice, .from = 6, .to = 3 },
        .{ .opcode = .blob_slice, .from = 3, .to = 6 },
        .{ .opcode = .blob_slice, .from = 3, .to = 4 },
    }) |case| {
        const image = try blobProgram(case.opcode, case.from, case.to);
        defer a.free(image);
        const program = try data.program_image.Admitted.decode(a, image);
        defer program.deinit();
        var guest = try Prepared.init(a, image);
        defer guest.deinit();
        _ = try profile.check(program, .{});
        for (std.enums.values(projection.Format)) |format| {
            const encoded = projection.encodeProgram(a, program, format);
            if (format == .release_9_3 and case.opcode == .blob_span) {
                try std.testing.expectError(error.InvalidValue, encoded);
            } else a.free(try encoded);
        }
    }
}

test "the 9.3 projection takes only the 9.3 opcode catalog and the current ones only the current" {
    var builder = source.Builder.init(a);
    defer builder.deinit();
    const formats = [_]projection.Format{ .release_9_3, .public, .planned };
    const roots = [_]u64{
        try projection.schema(projection.ReleaseProgram(data), &builder),
        try projection.schema(projection.Program, &builder),
        try projection.schema(projection.PlannedProgram, &builder),
    };
    const schemas = builder.schemas.items;
    try std.testing.expectError(error.InvalidValue, projection.format(schemas, roots[0], null));
    for (roots[1..], formats[1..]) |root, format|
        try std.testing.expectEqual(format, try projection.format(schemas, root, null));
    const current = comptime data.schema.native.enumTags(data.program.Opcode);
    var replaced = false;
    for (schemas) |*shape| {
        if (shape.* == .enumeration and std.mem.eql(u32, shape.enumeration, &current)) {
            shape.enumeration = shape.enumeration[0..48];
            replaced = true;
        }
    }
    try std.testing.expect(replaced);
    try std.testing.expectEqual(.release_9_3, try projection.format(schemas, roots[0], null));
    for (roots[1..]) |root|
        try std.testing.expectError(error.InvalidValue, projection.format(schemas, root, null));
}
