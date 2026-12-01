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
const ValidationPolicy = functions.ValidationPolicy;
const a = std.testing.allocator;

const Checker = enum { first, second };

fn Counting(comptime checker: Checker) type {
    return struct {
        threadlocal var validations: usize = 0;
        threadlocal var ancestries: usize = 0;
        pub const name = @tagName(checker);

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
    const shared = try checks.Checks.create(a);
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
    const shared = try checks.Checks.create(a);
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
    const shared = try checks.Checks.create(a);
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
        const shared = try checks.Checks.create(a);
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
    const shared = try checks.Checks.create(a);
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
    const shared = try checks.Checks.create(a);
    const first = try hostOf(.first, shared.retain());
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
