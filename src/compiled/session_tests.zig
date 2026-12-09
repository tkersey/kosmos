const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const generate = @import("generate.zig");
const Code = @import("code.zig").Code;
const compiled = @import("session.zig");
const Faults = @import("faults.zig").Faults;
const a = std.testing.allocator;

const Budget = struct { quantum: ?u64, limits: compiled.Limits };

fn budget(seed: u64) Budget {
    var limits: compiled.Limits = .{
        .main = .{ .registers = 1 << 15, .frames = 1 << 10 },
        .projector = .{ .registers = 1 << 10, .frames = 1 << 4 },
    };
    var quantum: ?u64 = null;
    switch (seed % 8) {
        1 => quantum = 1 + seed / 8 % 5,
        3 => limits.main.frames = 2 + @as(u32, @intCast(seed / 8 % 3)),
        5 => limits.heap_words = 4 + seed / 8 % 40,
        else => {},
    }
    return .{ .quantum = quantum, .limits = limits };
}

const Pair = struct {
    prepared: base.Prepared,
    code: *Code,
    reference: base.Session,
    candidate: compiled.Session,
    quantum: ?u64,
    reference_transaction: ?base.Session.Transaction = null,
    candidate_transaction: ?compiled.Session.Transaction = null,

    fn init(self: *Pair, allocator: std.mem.Allocator, case: generate.Case, seed: u64) !void {
        self.prepared = try base.Prepared.init(a, case.image);
        errdefer self.prepared.deinit();
        const admitted = self.prepared.core.?.admitted();
        const effects: profile.Bridge = .{ .effects = admitted.program().effects };
        self.code = try Code.createImage(a, admitted);
        errdefer self.code.release();
        self.reference = try base.Session.start(a, &self.prepared, case.arguments, effects);
        errdefer self.reference.deinit();
        const chosen = budget(seed);
        self.quantum = chosen.quantum;
        self.candidate = try compiled.Session.start(
            allocator,
            self.code,
            &self.prepared,
            case.arguments,
            effects,
            false,
            chosen.limits,
            .ahead,
        );
        self.code.release();
    }

    fn deinit(self: *Pair) void {
        self.candidate.deinit();
        self.reference.deinit();
        self.prepared.deinit();
    }

    fn settle(session: anytype, quantum: ?u64) !base.Observation {
        var observation = try session.run(quantum);
        for (0..1 << 20) |_| {
            if (observation != .progressed) return observation;
            observation = try session.run(quantum);
        }
        return error.Runaway;
    }

    fn same(self: *Pair, expected: base.Observation, actual: base.Observation) !void {
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
        try std.testing.expectEqual(self.reference.transitions, self.candidate.transitions);
        const values: ?[2]data.graph.Value = switch (expected) {
            .requested => |request| .{ request.payload, actual.requested.payload },
            .completed => |value| .{ value, actual.completed },
            .failed => |value| .{ value, actual.failed },
            .progressed, .yielded => null,
        };
        if (values) |pair| try std.testing.expectEqualSlices(
            u8,
            try self.reference.bytes(&pair[0]),
            try self.candidate.bytes(&pair[1]),
        );
        if (expected != .requested) return;
        try std.testing.expectEqual(expected.requested.effect, actual.requested.effect);
        const left = try self.reference.checkpoint(a);
        defer a.free(left);
        const right = try self.candidate.checkpoint(a);
        defer a.free(right);
        try std.testing.expectEqualSlices(u8, left, right);
    }

    fn begin(self: *Pair) !void {
        self.reference_transaction = try self.reference.begin();
        self.candidate_transaction = try self.candidate.begin();
    }

    fn end(self: *Pair, keep: bool) void {
        if (self.reference_transaction) |*active| {
            if (keep) active.commit() else active.rollback();
        }
        if (self.candidate_transaction) |*active| {
            if (keep) active.commit() else active.rollback();
        }
        self.reference_transaction = null;
        self.candidate_transaction = null;
    }
};

fn drive(pair: *Pair, random: std.Random, schemas: []const data.program.Schema) !void {
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(a);
    for (0..48) |_| {
        const transaction = random.uintLessThan(u8, 3) == 0;
        if (transaction) try pair.begin();
        const expected = try Pair.settle(&pair.reference, pair.quantum);
        const actual = try Pair.settle(&pair.candidate, pair.quantum);
        try pair.same(expected, actual);
        const identity = pair.reference.program_identity;
        if (transaction) {
            const keep = random.boolean();
            if (!keep and expected == .requested) {
                const effect = expected.requested.effect;
                const schema = pair.reference.program.effects[@intCast(effect)].result;
                reply.clearRetainingCapacity();
                try generate.value(a, random, schemas, schema, &reply);
                try pair.reference.replyBridge(identity, effect, reply.items);
                try pair.candidate.replyBridge(identity, effect, reply.items);
            }
            pair.end(keep);
            if (!keep) try pair.same(try pair.reference.observe(), try pair.candidate.observe());
            if (!keep) continue;
        }
        if (expected != .requested) return;
        const effect = expected.requested.effect;
        const schema = pair.reference.program.effects[@intCast(effect)].result;
        reply.clearRetainingCapacity();
        try generate.value(a, random, schemas, schema, &reply);
        try pair.begin();
        try pair.reference.replyBridge(identity, effect, reply.items);
        try pair.candidate.replyBridge(identity, effect, reply.items);
        pair.end(true);
    }
}

test "768 paired session drives agree and exercise all three deopt causes and reoptimization" {
    var deopts: compiled.Deopts = .{};
    for (0..768) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(a, prng.random(), .{});
        defer case.deinit(a);
        var pair: Pair = undefined;
        try pair.init(a, case, seed);
        defer pair.deinit();
        try drive(&pair, prng.random(), pair.reference.program.schemas);
        deopts.fuel += pair.candidate.deopts.fuel;
        deopts.depth += pair.candidate.deopts.depth;
        deopts.allocation += pair.candidate.deopts.allocation;
        deopts.reopts += pair.candidate.deopts.reopts;
    }
    try std.testing.expect(deopts.fuel != 0 and deopts.depth != 0 and deopts.allocation != 0);
    try std.testing.expect(deopts.reopts != 0);
}

const Fixture = struct {
    case: generate.Case,
    prepared: base.Prepared,
    code: *Code,
    effects: profile.Bridge,

    fn init(seed: u64) !?Fixture {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(a, prng.random(), .{});
        errdefer case.deinit(a);
        var prepared = try base.Prepared.init(a, case.image);
        errdefer prepared.deinit();
        const admitted = prepared.core.?.admitted();
        var probe = try base.Session.start(a, &prepared, case.arguments, .{
            .effects = admitted.program().effects,
        });
        defer probe.deinit();
        const first = probe.run(null) catch null;
        if (first == null or first.? != .requested) {
            prepared.deinit();
            case.deinit(a);
            return null;
        }
        return .{
            .case = case,
            .prepared = prepared,
            .code = try Code.createImage(a, admitted),
            .effects = .{ .effects = admitted.program().effects },
        };
    }

    fn deinit(self: *Fixture) void {
        self.code.release();
        self.prepared.deinit();
        self.case.deinit(a);
    }

    fn session(self: *Fixture, allocator: std.mem.Allocator) !compiled.Session {
        return compiled.Session.start(
            allocator,
            self.code,
            &self.prepared,
            self.case.arguments,
            self.effects,
            false,
            .{ .main = .{ .registers = 1 << 15, .frames = 1 << 10 } },
            .ahead,
        );
    }

    fn reply(self: *Fixture, effect: u64) ![]u8 {
        const schemas = self.code.main.program.schemas;
        var bytes: std.ArrayList(u8) = .empty;
        errdefer bytes.deinit(a);
        var prng = std.Random.DefaultPrng.init(effect);
        const schema = self.code.main.program.effects[@intCast(effect)].result;
        try generate.value(a, prng.random(), schemas, schema, &bytes);
        return bytes.toOwnedSlice(a);
    }
};

const Segment = struct { start: []u8, end: ?[]u8, observation: std.meta.Tag(base.Observation) };

fn checkpointOf(session: *compiled.Session, observation: base.Observation) !?[]u8 {
    return if (observation == .requested) try session.checkpoint(a) else null;
}

const Result = enum { clean, deoptimized, refused, rolled_back };

fn retried(fixture: *Fixture, expected: Segment, index: usize, transactional: bool) !Result {
    var faults: Faults = .{ .backing = a, .ledger = a };
    defer faults.deinit();
    var session = try fixture.session(faults.allocator());
    defer session.deinit();
    const effect = (try session.run(null)).requested.effect;
    const reply = try fixture.reply(effect);
    defer a.free(reply);
    var transaction: ?compiled.Session.Transaction = null;
    if (transactional) transaction = try session.begin();
    const deopts = session.deopts;
    faults.fail_at = faults.allocations + index;
    const answered = session.replyBridge(session.program_identity, effect, reply);
    const outcome = if (answered) |_| session.run(null) else |err| err;
    faults.fail_at = null;
    const observation = outcome catch |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectError(error.OutOfMemory, answered);
        try std.testing.expect(!session.poisoned);
        if (transaction) |*active| active.rollback();
        const restored = try session.checkpoint(a);
        defer a.free(restored);
        try std.testing.expectEqualSlices(u8, expected.start, restored);
        try session.replyBridge(session.program_identity, effect, reply);
        const retry = try session.run(null);
        try std.testing.expectEqual(expected.observation, std.meta.activeTag(retry));
        return if (transactional) .rolled_back else .refused;
    };
    if (transaction) |*active| active.commit();
    try std.testing.expectEqual(expected.observation, std.meta.activeTag(observation));
    const end = try checkpointOf(&session, observation);
    defer if (end) |bytes| a.free(bytes);
    try std.testing.expectEqual(expected.end == null, end == null);
    if (end) |bytes| try std.testing.expectEqualSlices(u8, expected.end.?, bytes);
    if (faults.failures == 0) return .clean;
    try std.testing.expect(session.deopts.allocation > deopts.allocation);
    return .deoptimized;
}

test "six reply sweeps reach deoptimization, refusal and rollback with matching retries" {
    var fixtures: usize = 0;
    var results = std.EnumArray(Result, usize).initFill(0);
    var seed: u64 = 0;
    while (fixtures < 6 and seed < 256) : (seed += 1) {
        var fixture = try Fixture.init(seed) orelse continue;
        defer fixture.deinit();
        fixtures += 1;
        var clean = try fixture.session(a);
        defer clean.deinit();
        const effect = (try clean.run(null)).requested.effect;
        const start = try clean.checkpoint(a);
        defer a.free(start);
        const reply = try fixture.reply(effect);
        defer a.free(reply);
        try clean.replyBridge(clean.program_identity, effect, reply);
        const observation = try clean.run(null);
        const end = try checkpointOf(&clean, observation);
        defer if (end) |bytes| a.free(bytes);
        const expected: Segment = .{
            .start = start,
            .end = end,
            .observation = std.meta.activeTag(observation),
        };
        for ([2]bool{ true, false }) |transactional| {
            for (0..1 << 12) |index| {
                const result = try retried(&fixture, expected, index, transactional);
                results.getPtr(result).* += 1;
                if (result == .clean) break;
            } else return error.Runaway;
        }
    }
    try std.testing.expectEqual(6, fixtures);
    for ([_]Result{ .deoptimized, .refused, .rolled_back }) |result|
        try std.testing.expect(results.get(result) != 0);
}

const Later = struct { fixtures: usize = 0, failures: usize = 0, stored: usize = 0 };

fn failedLater(fixture: *Fixture, index: usize, tally: *Later) !bool {
    var faults: Faults = .{ .backing = a, .ledger = a };
    defer faults.deinit();
    var session = try fixture.session(faults.allocator());
    defer session.deinit();
    const effect = (try session.run(null)).requested.effect;
    const reply = try fixture.reply(effect);
    defer a.free(reply);
    try session.replyBridge(session.program_identity, effect, reply);
    faults.fail_at = faults.allocations + index;
    const outcome = session.run(1);
    faults.fail_at = null;
    _ = outcome catch |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        tally.failures += 1;
        if (session.phase == .stored) tally.stored += 1;
        const fallback = session.fallbackSession();
        try std.testing.expect(session.poisoned or (fallback != null and fallback.?.poisoned));
        try std.testing.expectError(error.InvalidState, session.observe());
        try std.testing.expectError(error.InvalidState, session.checkpoint(a));
        try std.testing.expectError(error.InvalidState, session.begin());
        try std.testing.expectError(error.InvalidState, session.run(1));
        return false;
    };
    return faults.failures == 0;
}

test "sampled post-deopt allocation failures leave observe, checkpoint, begin and run invalid" {
    var tally: Later = .{};
    var seed: u64 = 0;
    while (tally.fixtures < 8 and seed < 512) : (seed += 1) {
        var fixture = try Fixture.init(seed) orelse continue;
        defer fixture.deinit();
        var clean = try fixture.session(a);
        defer clean.deinit();
        const effect = (try clean.run(null)).requested.effect;
        const reply = try fixture.reply(effect);
        defer a.free(reply);
        try clean.replyBridge(clean.program_identity, effect, reply);
        _ = clean.run(1) catch continue;
        if (clean.deopts.fuel == 0 or clean.phase != .fallback) continue;
        tally.fixtures += 1;
        for (0..1 << 12) |index| {
            if (try failedLater(&fixture, index, &tally)) break;
        } else return error.Runaway;
    }
    try std.testing.expect(tally.fixtures != 0);
    try std.testing.expect(tally.failures != 0 and tally.stored != 0);
}

test "a trailing reply byte returns NonCanonical and poisons without a deopt" {
    var checked: usize = 0;
    var seed: u64 = 0;
    while (checked < 4 and seed < 256) : (seed += 1) {
        var fixture = try Fixture.init(seed) orelse continue;
        defer fixture.deinit();
        var session = try fixture.session(a);
        defer session.deinit();
        const effect = (try session.run(null)).requested.effect;
        const reply = try fixture.reply(effect);
        defer a.free(reply);
        try session.replyBridge(session.program_identity, effect, reply);
        const trailing = try a.alloc(u8, reply.len + 1);
        @memcpy(trailing[0..reply.len], reply);
        trailing[reply.len] = 0;
        a.free(session.command);
        session.command = trailing;
        try std.testing.expectError(error.NonCanonical, session.run(null));
        try std.testing.expect(session.poisoned);
        try std.testing.expectEqual(compiled.Deopts{}, session.deopts);
        checked += 1;
    }
    try std.testing.expectEqual(4, checked);
}

const repr = @import("repr.zig");
const core = @import("../semantic/session.zig");
const realization = @import("../semantic/realization.zig");
const w6 = @import("w6.zig");

fn starved(fixture: *Fixture) !compiled.Session {
    return compiled.Session.start(
        a,
        fixture.code,
        &fixture.prepared,
        fixture.case.arguments,
        fixture.effects,
        false,
        .{ .main = .{ .registers = 1 << 15, .frames = 1 << 10 }, .budget_ratio = 1 },
        .ahead,
    );
}

fn storedReplied(fixture: *Fixture) !?compiled.Session {
    var session = try starved(fixture);
    errdefer session.deinit();
    const effect = (try session.run(null)).requested.effect;
    const reply = try fixture.reply(effect);
    defer a.free(reply);
    try session.replyBridge(session.program_identity, effect, reply);
    var transaction = try session.begin();
    _ = try session.run(1);
    transaction.rollback();
    if (session.phase == .stored and session.phase.stored.replied) return session;
    session.deinit();
    return null;
}

fn storedParked(fixture: *Fixture) !?compiled.Session {
    var session = try starved(fixture);
    errdefer session.deinit();
    const effect = (try session.run(null)).requested.effect;
    const reply = try fixture.reply(effect);
    defer a.free(reply);
    var transaction = try session.begin();
    try session.replyBridge(session.program_identity, effect, reply);
    _ = try session.run(1);
    transaction.rollback();
    if (session.phase == .stored and !session.phase.stored.replied) return session;
    session.deinit();
    return null;
}

fn storedOutputKept(
    session: *compiled.Session,
    output: std.mem.Allocator,
    expected: []const u8,
) !bool {
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var digest: [32]u8 = undefined;
    Sha256.hash(expected, &digest, .{});
    var hasher = Sha256.init(.{});
    const serialized = try session.serializeCheckpoint(.{ .allocate_if_granted = output }, &hasher);
    defer if (serialized.bytes) |bytes| output.free(bytes);
    try std.testing.expectEqual(expected.len, serialized.length);
    try std.testing.expectEqual(digest, hasher.finalResult());
    if (serialized.bytes) |bytes| try std.testing.expectEqualSlices(u8, expected, bytes);
    try std.testing.expect(session.phase == .stored);
    return serialized.bytes != null;
}

test "a stored parked head keeps its checkpoint bytes only when the output allocator grants them" {
    for (0..256) |seed| {
        var fixture = try Fixture.init(seed) orelse continue;
        defer fixture.deinit();
        var session = try storedParked(&fixture) orelse continue;
        defer session.deinit();
        const expected = try session.checkpoint(a);
        defer a.free(expected);
        var refused: std.testing.FailingAllocator = .init(a, .{ .fail_index = 0 });
        try std.testing.expect(!try storedOutputKept(&session, refused.allocator(), expected));
        try std.testing.expect(refused.has_induced_failure and refused.allocations == 0);
        var granted: std.testing.FailingAllocator = .init(a, .{});
        try std.testing.expect(try storedOutputKept(&session, granted.allocator(), expected));
        try std.testing.expectEqual(1, granted.allocations);
        try std.testing.expectEqual(expected.len, granted.allocated_bytes);
        return;
    }
    return error.NoFixture;
}

const Faulted = struct {
    fixture: Fixture,
    shared: core.Prepared,

    fn init(self: *Faulted) !void {
        for (0..256) |seed| {
            self.fixture = try Fixture.init(seed) orelse continue;
            const stored = storedReplied(&self.fixture) catch |err| {
                self.fixture.deinit();
                return err;
            };
            var found = stored orelse {
                self.fixture.deinit();
                continue;
            };
            found.deinit();
            break;
        } else return error.NoFixture;
        errdefer self.fixture.deinit();
        self.shared = try core.Prepared.initRealization(a, w6.image, .core);
        errdefer self.shared.deinit();
        try self.shared.selectCompiled(a);
    }

    fn deinit(self: *Faulted) void {
        self.shared.deinit();
        self.fixture.deinit();
    }

    fn entered(self: *Faulted, decision: repr.Decision, ordinal: usize) anyerror!void {
        const injection: repr.DecisionHook = .{ .fault = decision, .ordinal = ordinal };
        switch (decision) {
            .admission => {
                repr.decision_hook = injection;
                var session = try self.fixture.session(a);
                session.deinit();
            },
            .pin, .segment, .settle => {
                var session = try self.fixture.session(a);
                defer session.deinit();
                repr.decision_hook = injection;
                _ = try session.run(null);
            },
            .materialize => {
                var stored = try storedReplied(&self.fixture) orelse return error.NoFixture;
                defer stored.deinit();
                repr.decision_hook = injection;
                _ = try stored.run(null);
            },
            .compact => {
                var session = try self.fixture.session(a);
                defer session.deinit();
                _ = try session.run(null);
                session.tainted = true;
                repr.decision_hook = injection;
                var transaction = try session.begin();
                transaction.rollback();
            },
            .reoptimize, .cut => {
                var pair = try w6.Pair.init(a, &self.shared);
                defer pair.deinit();
                try pair.pump();
                const outer = &pair.candidate.outer;
                try std.testing.expect(outer.* == .compiled);
                repr.decision_hook = injection;
                if (decision == .reoptimize) {
                    var transaction = try outer.begin();
                    transaction.rollback();
                    return;
                }
                const guest = try pair.candidate.guest.admitted();
                const selected = try @import("../semantic/driver.zig").runtime(&pair.candidate);
                var cut = try realization.guestCut(a, outer, selected, .{ .admitted = guest });
                cut.deinit();
            },
            .selection => {
                var fresh = try core.Prepared.initRealization(a, w6.image, .core);
                defer fresh.deinit();
                repr.decision_hook = injection;
                try fresh.selectCompiled(a);
            },
        }
    }
};

const injected_names_max = 256;

test "decision entry points propagate the injected ordinary errors" {
    var faulted: Faulted = undefined;
    try faulted.init();
    defer faulted.deinit();
    defer repr.decision_hook = .{};
    for (std.enums.values(repr.Decision)) |decision| {
        for (0..injected_names_max) |ordinal| {
            const entered = faulted.entered(decision, ordinal);
            const names = repr.decision_hook.names;
            try std.testing.expectEqual(null, repr.decision_hook.fault);
            const raised = repr.decision_hook.raised orelse {
                try entered;
                try std.testing.expectEqual(0, names);
                break;
            };
            std.testing.expectError(raised, entered) catch |err| {
                std.debug.print("{t}: {t} raised, entry point returned {any}\n", .{
                    decision,
                    raised,
                    entered,
                });
                return err;
            };
            repr.decision_hook = .{};
            if (ordinal + 1 == names) break;
        } else return error.Unexhausted;
    }
}

const source = @import("horos").source;
const Author = @import("../semantic/author.zig").Author;
const fuzz = @import("fuzz.zig");
const engine = @import("engine.zig");
const Id = data.program.Id;

const Shape = union(enum) { deep, dead, held: u8 };
const Carried = enum { scalar, product };
const held_max = 16;

fn parkImage(shape: Shape, carried: Carried) ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const pair = try b.schema(.{ .product = &.{ e.integer, e.integer } });
    const effect = try b.effect(.{
        .identity = "kosmos.compiled.test/park",
        .payload = if (carried == .product) pair else e.integer,
        .result = e.integer,
    });
    const asks: []const Id = if (shape == .dead) &.{} else &.{effect};
    const deep = try b.declare(&.{e.integer}, e.integer, asks, &.{});
    const n = try e.param(deep, 0);
    const below = try b.variable(e.integer);
    var locals: [held_max]Id = undefined;
    const kept = locals[0..switch (shape) {
        .held => |count| count,
        .deep, .dead => 0,
    }];
    for (kept) |*local| local.* = try b.variable(pair);
    var total = try e.binary(.integer_add, try b.reference(below), e.one);
    for (kept) |local|
        total = try e.binary(.integer_add, total, try e.field(try b.reference(local), 0));
    var recursed = try b.bind(
        below,
        try e.call(deep, &.{try e.binary(.integer_sub, n, e.one)}),
        try b.pure(total),
    );
    for (kept) |local|
        recursed = try b.bind(local, try b.pure(try e.tuple(pair, &.{ n, n })), recursed);
    const bottom = try e.binary(.equal, n, e.zero);
    if (shape != .dead) {
        try b.define(deep, try e.when(bottom, try ask(&b, e, effect, pair, carried, n), recursed));
        return encoded(&b, e, deep);
    }
    try b.define(deep, try e.when(bottom, try b.pure(e.zero), recursed));
    const entry = try b.declare(&.{e.integer}, e.integer, &.{effect}, &.{});
    const depth = try b.variable(e.integer);
    const answer = try b.variable(e.integer);
    const asked = try ask(&b, e, effect, pair, carried, try b.reference(depth));
    try b.define(entry, try b.bind(
        depth,
        try e.call(deep, &.{try e.param(entry, 0)}),
        try b.bind(answer, asked, try b.pure(try b.reference(answer))),
    ));
    return encoded(&b, e, entry);
}

fn ask(b: *source.Builder, e: Author, effect: Id, pair: Id, carried: Carried, n: Id) !Id {
    const payload = if (carried == .product) try e.tuple(pair, &.{ n, n }) else n;
    return b.term(.{ .perform = .{ .effect = effect, .payload = payload } });
}

fn encoded(b: *source.Builder, e: Author, entry: Id) ![]u8 {
    var lowered = try source.lower(a, b.module(entry, e.unit));
    defer lowered.deinit();
    return lowered.encode(a);
}

const roomy: compiled.Limits = .{
    .main = .{ .registers = 1 << 18, .frames = 1 << 13 },
    .budget_ratio = 1,
};

const Parking = struct {
    image: []u8,
    prepared: base.Prepared,
    code: *Code,

    fn init(self: *Parking, shape: Shape, carried: Carried) !void {
        return self.load(try parkImage(shape, carried));
    }

    fn load(self: *Parking, image: []u8) !void {
        self.image = image;
        errdefer a.free(self.image);
        self.prepared = try base.Prepared.init(a, self.image);
        errdefer self.prepared.deinit();
        self.code = try Code.createImage(a, self.prepared.core.?.admitted());
    }

    fn deinit(self: *Parking) void {
        self.code.release();
        self.prepared.deinit();
        a.free(self.image);
    }

    fn started(
        self: *Parking,
        meter: *fuzz.Meter,
        n: u64,
        limits: compiled.Limits,
    ) !compiled.Session {
        var arguments: [8]u8 = undefined;
        std.mem.writeInt(u64, &arguments, n, .little);
        const admitted = self.prepared.core.?.admitted();
        return compiled.Session.start(
            meter.allocator(),
            self.code,
            &self.prepared,
            &arguments,
            .{ .effects = admitted.program().effects },
            false,
            limits,
            .ahead,
        );
    }

    fn parked(
        self: *Parking,
        meter: *fuzz.Meter,
        n: u64,
        limits: compiled.Limits,
    ) !compiled.Session {
        var session = try self.started(meter, n, limits);
        errdefer session.deinit();
        if (try session.run(1) == .progressed)
            try std.testing.expect(try Pair.settle(&session, null) == .requested);
        try std.testing.expect(session.phase == .fallback);
        return session;
    }
};

const Measured = struct { need: u64, live: u64, left: u64 };

fn faultAfterReplyImage() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const bytes = try b.schema(.bytes);
    const effect = try b.effect(.{
        .identity = "kosmos.compiled.test/fault-after-reply",
        .payload = e.integer,
        .result = bytes,
    });
    const entry = try b.declare(&.{e.integer}, bytes, &.{effect}, &.{});
    const offset = try e.param(entry, 0);
    const request = try b.term(.{ .perform = .{ .effect = effect, .payload = offset } });
    const reply = try b.variable(bytes);
    const slice = try e.slice(try b.reference(reply), offset, offset);
    try b.define(entry, try b.bind(reply, request, try b.pure(slice)));
    return encoded(&b, e, entry);
}

const Footprint = struct {
    resident_bytes: usize,
    heap_words: u64,

    fn read(session: *const compiled.Session, meter: *const fuzz.Meter) Footprint {
        return .{ .resident_bytes = meter.live, .heap_words = session.executor.?.heap.live_words };
    }
};

fn faultAfterReply(session: *compiled.Session) !u64 {
    const before = session.executor.?.heap.live_words;
    try session.replyBridge(session.program_identity, 0, "\x01x");
    try std.testing.expect(try session.run(null) == .failed);
    try std.testing.expect(session.phase == .finished);
    const heap = &session.executor.?.heap;
    try std.testing.expect(heap.live_words > before);
    try std.testing.expect(heap.live_words <= heap.statistics.peak_words);
    try std.testing.expect(heap.statistics.peak_words <= session.limits.heap_words);
    return heap.live_words - before;
}

fn recoverFaults(parking: *Parking, meter: *fuzz.Meter) !void {
    var session = try parking.started(meter, 2, roomy);
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .requested);
    var first = try session.begin();
    const retained = try faultAfterReply(&session);
    first.rollback();
    const parked_words = session.executor.?.heap.live_words - retained;
    var opened: Footprint = undefined;
    var restored: Footprint = undefined;
    for (0..8) |index| {
        var transaction = try session.begin();
        const after_begin = Footprint.read(&session, meter);
        if (index == 0) opened = after_begin;
        try std.testing.expectEqual(parked_words, after_begin.heap_words);
        try std.testing.expectEqual(opened, after_begin);
        try std.testing.expectEqual(retained, try faultAfterReply(&session));
        transaction.rollback();
        const after_rollback = Footprint.read(&session, meter);
        if (index == 0) restored = after_rollback;
        try std.testing.expectEqual(parked_words + retained, after_rollback.heap_words);
        try std.testing.expectEqual(restored, after_rollback);
    }
    try std.testing.expectEqual(retained, try faultAfterReply(&session));
    const twice = session.executor.?.heap.live_words;
    try std.testing.expectEqual(parked_words + 2 * retained, twice);
    try std.testing.expect(try session.run(null) == .failed);
    try std.testing.expectEqual(twice, session.executor.?.heap.live_words);
}

fn refuseCompaction(parking: *Parking, meter: *fuzz.Meter) !void {
    var limits = roomy;
    limits.heap_words = 8;
    var session = try parking.started(meter, 2, limits);
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .requested);
    const reply_words = repr.blobWords(1);
    const count = limits.heap_words / reply_words;
    try std.testing.expect(count > 2);
    for (0..@intCast(count)) |index| {
        if (index != 0) meter.fail_at = meter.requests;
        var transaction = try session.begin();
        meter.fail_at = null;
        try std.testing.expectEqual(index, meter.failures);
        try std.testing.expectEqual(index * reply_words, session.executor.?.heap.live_words);
        try std.testing.expectEqual(reply_words, try faultAfterReply(&session));
        transaction.rollback();
        try std.testing.expectEqual((index + 1) * reply_words, session.executor.?.heap.live_words);
    }
    try std.testing.expectEqual(limits.heap_words, session.executor.?.heap.live_words);
    try session.replyBridge(session.program_identity, 0, "\x01x");
    try std.testing.expect(try session.run(null) == .failed);
    try std.testing.expect(session.phase == .fallback and session.executor == null);
    try std.testing.expectEqual(1, session.deopts.allocation);
}

test "failed tier T runs share the heap limit until compaction or executor release" {
    var parking: Parking = undefined;
    try parking.load(try faultAfterReplyImage());
    defer parking.deinit();
    var meter: fuzz.Meter = .{ .parent = a };
    try recoverFaults(&parking, &meter);
    try std.testing.expectEqual(0, meter.live);
    try refuseCompaction(&parking, &meter);
    try std.testing.expectEqual(0, meter.live);
}

fn measured(parking: *Parking, n: u64) !Measured {
    var meter: fuzz.Meter = .{ .parent = a };
    var session = try parking.parked(&meter, n, roomy);
    defer session.deinit();
    const live = meter.live;
    meter.mark();
    var transaction = try session.begin();
    transaction.commit();
    try std.testing.expect(session.phase == .parked);
    return .{ .need = meter.required - live, .live = live, .left = meter.live };
}

fn blocked(session: *compiled.Session, meter: *fuzz.Meter, room: usize) !void {
    const original = try session.checkpoint(a);
    defer a.free(original);
    const live = meter.live;
    const count = session.deopts.blocked;
    meter.limit = live +| room;
    var refused = try session.begin();
    refused.rollback();
    meter.limit = std.math.maxInt(usize);
    try std.testing.expectEqual(count + 1, session.deopts.blocked);
    try std.testing.expect(session.phase == .fallback);
    try std.testing.expectEqual(live, meter.live);
    const after = try session.checkpoint(a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, original, after);
}

fn bounded(parking: *Parking, n: u64, need: u64) !void {
    var meter: fuzz.Meter = .{ .parent = a };
    var session = try parking.parked(&meter, n, roomy);
    defer session.deinit();
    try blocked(&session, &meter, need - 1);
    meter.limit = meter.live + need;
    var admitted = try session.begin();
    admitted.commit();
    try std.testing.expect(session.phase == .parked);
}

const depth_exponent = 12;
const swept = [_]Shape{
    .deep,          .dead,          .{ .held = 1 },        .{ .held = 2 },
    .{ .held = 4 }, .{ .held = 8 }, .{ .held = held_max },
};

const dense_depth_max = 1 << 10;

fn next(shape: Shape, n: u64) u64 {
    if (shape == .deep) return n + @as(u64, if (n < dense_depth_max) 1 else 64);
    const power = std.math.floorPowerOfTwo(u64, n + 1);
    if (n + 1 == power) return power;
    return if (n == power) n + 1 else 2 * power - 1;
}

fn deepGrowth(n: u64) u64 {
    const nodes = n + 2;
    const slots = std.math.ceilPowerOfTwoAssert(u64, nodes * 100 /
        std.hash_map.default_max_load_percentage + 1);
    const index_growth = (2 * @sizeOf(u64) + 1) * (@max(8, slots) - 8);
    const node_bytes = @sizeOf(data.process_state.Node);
    const projection = (n - 1) * (node_bytes + @sizeOf(u64)) + index_growth;
    const adoption = (n - 1) * (node_bytes + @sizeOf(engine.Site));
    return @max(projection, adoption, (n - 1) * @sizeOf(engine.Frame));
}

fn grows(parking: *Parking, shape: Shape) !u64 {
    const shallow = try measured(parking, 1);
    var n: u64 = 2;
    while (n <= 1 << depth_exponent) : (n = next(shape, n)) {
        const tall = try measured(parking, n);
        switch (shape) {
            .dead => try std.testing.expectEqual(shallow.need, tall.need),
            .deep => try std.testing.expect(tall.need <= shallow.need + deepGrowth(n)),
            .held => try std.testing.expect(tall.need * 4 <=
                (shallow.need + (2 << 10)) * 4 + (tall.live - shallow.live) * 3),
        }
    }
    return shallow.need;
}

test "swept reoptimization needs meet the depth, dead and held bounds" {
    for ([_]Carried{ .scalar, .product }) |carried| for (swept) |shape| {
        var parking: Parking = undefined;
        try parking.init(shape, carried);
        defer parking.deinit();
        const need = try grows(&parking, shape);
        if (shape == .dead) try bounded(&parking, 1 << depth_exponent, need);
    };
}

fn refusedAt(parking: *Parking, index: usize, left: u64) !bool {
    var meter: fuzz.Meter = .{ .parent = a };
    var session = try parking.parked(&meter, 16, roomy);
    defer session.deinit();
    const original = try session.checkpoint(a);
    defer a.free(original);
    const live = meter.live;
    const failures = meter.failures;
    meter.fail_at = meter.requests + index;
    const opened = session.begin();
    meter.fail_at = null;
    if (opened) |transaction| {
        var active = transaction;
        active.rollback();
        if (meter.failures == failures) return false;
        try std.testing.expectEqual(@as(u64, 1), session.deopts.blocked);
        try std.testing.expect(session.phase == .fallback);
        try std.testing.expectEqual(live, meter.live);
    } else |err| {
        try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expect(session.phase == .parked);
        try std.testing.expectEqual(@as(u64, 0), session.deopts.blocked);
        try std.testing.expectEqual(left, meter.live);
    }
    const after = try session.checkpoint(a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, original, after);
    return true;
}

test "six depth-16 allocation sweeps preserve checkpoint bytes after a refused begin or rollback" {
    const shapes = [_]Shape{ .deep, .dead, .{ .held = held_max } };
    for (shapes) |shape| for ([_]Carried{ .scalar, .product }) |carried| {
        var parking: Parking = undefined;
        try parking.init(shape, carried);
        defer parking.deinit();
        const left = (try measured(&parking, 16)).left;
        for (0..1 << 12) |index| {
            if (try refusedAt(&parking, index, left)) continue;
            try std.testing.expect(index > 8);
            break;
        } else return error.Unexhausted;
    };
}

test "a 64-deep chain one frame or register short blocks without another allocation request" {
    var parking: Parking = undefined;
    try parking.init(.deep, .scalar);
    defer parking.deinit();
    var meter: fuzz.Meter = .{ .parent = a };
    var fitted = try parking.parked(&meter, 64, roomy);
    defer fitted.deinit();
    var left = try fitted.begin();
    left.commit();
    const machine = &fitted.executor.?.main;
    const top = machine.frames[machine.depth];
    const frames: u32 = @intCast(machine.depth + 1);
    const words = machine.end(top);
    const tight = [_]engine.Limits{
        .{ .frames = frames, .registers = words },
        .{ .frames = frames - 1, .registers = words },
        .{ .frames = frames, .registers = words - 1 },
    };
    for (tight, 0..) |main, index| {
        var counted: fuzz.Meter = .{ .parent = a };
        var limits = roomy;
        limits.main = main;
        var session = try parking.parked(&counted, 64, limits);
        defer session.deinit();
        const requests = counted.requests;
        var transaction = try session.begin();
        transaction.rollback();
        try std.testing.expectEqual(index != 0, session.phase == .fallback);
        try std.testing.expectEqual(@intFromBool(index != 0), session.deopts.blocked);
        if (index != 0) try std.testing.expectEqual(requests, counted.requests);
    }
}

test "a 64-deep product chain with two heap words stays on fallback at the same live bytes" {
    var parking: Parking = undefined;
    try parking.init(.deep, .product);
    defer parking.deinit();
    var limits = roomy;
    limits.heap_words = 2;
    var meter: fuzz.Meter = .{ .parent = a };
    var session = try parking.parked(&meter, 64, limits);
    defer session.deinit();
    try blocked(&session, &meter, std.math.maxInt(usize));
}

fn refusesNested(session: *compiled.Session, meter: *fuzz.Meter) !void {
    const before = try session.checkpoint(a);
    defer a.free(before);
    const phase = std.meta.activeTag(session.phase);
    const live = meter.live;
    const requests = meter.requests;
    try std.testing.expectError(error.InvalidState, session.begin());
    try std.testing.expectEqual(phase, std.meta.activeTag(session.phase));
    try std.testing.expectEqual(live, meter.live);
    try std.testing.expectEqual(requests, meter.requests);
    const after = try session.checkpoint(a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, before, after);
}

test "nested begin preserves checkpoint and live bytes in three tested phases" {
    var parking: Parking = undefined;
    try parking.init(.deep, .scalar);
    defer parking.deinit();
    const need = (try measured(&parking, 16)).need;
    var meter: fuzz.Meter = .{ .parent = a };
    var initial = try parking.started(&meter, 16, roomy);
    defer initial.deinit();
    var first = try initial.begin();
    try refusesNested(&initial, &meter);
    first.rollback();
    var session = try parking.parked(&meter, 16, roomy);
    defer session.deinit();
    meter.limit = meter.live + need - 1;
    var open = try session.begin();
    meter.limit = std.math.maxInt(usize);
    try std.testing.expect(session.phase == .fallback);
    try refusesNested(&session, &meter);
    try std.testing.expectEqual(@as(u64, 1), session.deopts.blocked);
    open.rollback();
    var reopened = try session.begin();
    try std.testing.expect(session.phase == .parked);
    try refusesNested(&session, &meter);
    reopened.commit();
}

test "start allocation refusals leave fallback checkpoints equal to the base start" {
    var parking: Parking = undefined;
    try parking.init(.deep, .scalar);
    defer parking.deinit();
    var arguments: [8]u8 = undefined;
    std.mem.writeInt(u64, &arguments, 16, .little);
    const program = parking.prepared.core.?.admitted().program();
    const effects: profile.Bridge = .{ .effects = program.effects };
    var expected = try base.Session.start(a, &parking.prepared, &arguments, effects);
    defer expected.deinit();
    const state = try expected.checkpoint(a);
    defer a.free(state);
    for (0..1 << 8) |index| {
        var meter: fuzz.Meter = .{ .parent = a, .fail_at = index };
        var session = try parking.started(&meter, 16, roomy);
        defer session.deinit();
        if (meter.failures == 0) return std.testing.expect(index != 0);
        const fallback = session.fallbackSession() orelse return error.TestUnexpectedResult;
        const actual = try fallback.checkpoint(a);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, state, actual);
    }
    return error.Unexhausted;
}

test "finite outer pumps match base transitions and checkpoints through reply and rollback" {
    var parking: Parking = undefined;
    try parking.init(.deep, .scalar);
    defer parking.deinit();
    var arguments: [8]u8 = undefined;
    std.mem.writeInt(u64, &arguments, 32, .little);
    const admitted = try parking.prepared.admitted();
    const effects: profile.Bridge = .{ .effects = admitted.program().effects };
    var oracle = try base.Session.start(a, &parking.prepared, &arguments, effects);
    defer oracle.deinit();
    var meter: fuzz.Meter = .{ .parent = a };
    const Outer = @import("../semantic/driver.zig").Outer;
    var outer: Outer = .{ .compiled = try parking.started(&meter, 32, roomy) };
    defer outer.deinit();
    for ([_]u64{ 0, 1, 31 }) |steps| {
        try std.testing.expect(try oracle.run(steps) == .progressed);
        try std.testing.expect(try outer.run(steps) == .progressed);
        try std.testing.expectEqual(oracle.transitions, outer.transitions());
        const expected = try oracle.checkpoint(a);
        defer a.free(expected);
        const actual = try outer.checkpoint(a);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
    const request = (try oracle.run(null)).requested;
    try std.testing.expect(try outer.run(null) == .requested);
    const parked = try oracle.checkpoint(a);
    defer a.free(parked);
    var transaction = try outer.begin();
    try std.testing.expect(outer.compiled.fallbackSession() == null);
    try outer.replyBridge(oracle.program_identity, request.effect, &arguments);
    try std.testing.expect(try outer.run(1) == .progressed);
    transaction.rollback();
    const restored = try outer.checkpoint(a);
    defer a.free(restored);
    try std.testing.expectEqualSlices(u8, parked, restored);
    try oracle.replyBridge(oracle.program_identity, request.effect, &arguments);
    try outer.replyBridge(oracle.program_identity, request.effect, &arguments);
    for (0..1024) |_| {
        const expected = try oracle.run(31);
        const actual = try outer.run(31);
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
        try std.testing.expectEqual(oracle.transitions, outer.transitions());
        if (expected == .completed) {
            return std.testing.expectEqualSlices(
                u8,
                try oracle.bytes(&expected.completed),
                try outer.bytes(&actual.completed),
            );
        }
        try std.testing.expect(expected == .progressed);
    }
    return error.UnexpectedEnd;
}

fn shortBlockImage(bridge: bool) ![]u8 {
    const successor: data.activation.Edge = .{ .block = 1 };
    const first: data.activation.Terminator = if (bridge)
        .{ .perform = .{ .effect = 0, .payload = 2, .next = successor } }
    else
        .{ .jump = successor };
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .u64, .{ .product = &.{ 1, 1 } } },
        .constants = &.{},
        .effects = &.{.{ .identity = "test/short-block", .payload = 1, .result = 1 }},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{0},
            .layout = .{ .slots = &.{ 1, 1, 1, 2, 1, 1, 1, 1 } },
            .result = 1,
            .effects = &.{0},
        }},
        .blocks = &.{
            .{ .function = 0, .instructions = &.{
                .{ .opcode = .move, .operands = &.{0}, .destination = 1 },
                .{ .opcode = .move, .operands = &.{1}, .destination = 2 },
            }, .terminator = first },
            .{ .function = 0, .instructions = &.{
                .{ .opcode = .product, .operands = &.{ 2, 2 }, .destination = 3 },
                .{ .opcode = .field, .operands = &.{3}, .destination = 4 },
                .{ .opcode = .move, .operands = &.{4}, .destination = 5 },
            }, .terminator = .{ .perform = .{
                .effect = 0,
                .payload = 5,
                .next = .{ .block = 2, .assignments = &.{
                    .{ .source = .returned, .destination = 6 },
                } },
            } } },
            .{ .function = 0, .instructions = &.{
                .{ .opcode = .move, .operands = &.{6}, .destination = 7 },
            }, .terminator = .{ .return_value = 7 } },
        },
    };
    return data.program_image.encodeAlloc(a, .unhinted(program));
}

fn comparePrefix(pair: *Pair, limit: u64) !void {
    const expected = try pair.reference.run(limit);
    const actual = try pair.candidate.runBounded(limit);
    try pair.same(expected, actual);
    if (actual == .progressed) {
        try std.testing.expect(pair.candidate.fallbackSession() != null);
        const left = try pair.reference.checkpoint(a);
        defer a.free(left);
        const right = try pair.candidate.checkpoint(a);
        defer a.free(right);
        try std.testing.expectEqualSlices(u8, left, right);
    }
}

fn replyPair(pair: *Pair, argument: []const u8) !void {
    try pair.reference.replyBridge(pair.reference.program_identity, 0, argument);
    try pair.candidate.replyBridge(pair.candidate.program_identity, 0, argument);
}

test "a five-transition grant over blocks of three and four preserves the exact base frontier" {
    var argument = std.mem.toBytes(@as(u64, 37));
    for ([_]bool{ false, true }) |bridge| {
        const image = try shortBlockImage(bridge);
        defer a.free(image);
        var pair: Pair = undefined;
        try pair.init(a, .{ .image = image, .arguments = &argument }, 0);
        defer pair.deinit();
        try comparePrefix(&pair, 5);
        if (bridge) {
            try std.testing.expectEqual(1, pair.candidate.segments);
            try std.testing.expectEqual(3, pair.candidate.transitions);
            try replyPair(&pair, &argument);
            try comparePrefix(&pair, 2);
            try std.testing.expect(pair.candidate.conversion_bytes > 0);
        }
        try std.testing.expectEqual(5, pair.candidate.transitions);
        const discarded: u64 = if (bridge) 0 else 3;
        try std.testing.expectEqual(discarded, pair.candidate.discarded_transitions);
        try comparePrefix(&pair, 2);
        try std.testing.expectEqual(7, pair.candidate.transitions);
    }
}

test "discarding three compiled transitions preserves the two units left after a seven-unit event" {
    const image = try shortBlockImage(false);
    defer a.free(image);
    var argument = std.mem.toBytes(@as(u64, 19));
    var pair: Pair = undefined;
    try pair.init(a, .{ .image = image, .arguments = &argument }, 0);
    defer pair.deinit();
    pair.candidate.limits.heap_words = 0;
    try comparePrefix(&pair, 9);
    try std.testing.expectEqual(3, pair.candidate.discarded_transitions);
    try std.testing.expectEqual(1, pair.candidate.deopts.allocation);
    const left = 9 - pair.candidate.transitions;
    try std.testing.expectEqual(2, left);
    try replyPair(&pair, &argument);
    try comparePrefix(&pair, left);
    try std.testing.expectEqual(9, pair.candidate.transitions);
}

test "a funded dynamic recursive branch reaches the service and returns entirely on T" {
    const image = try parkImage(.deep, .scalar);
    defer a.free(image);
    var argument = std.mem.toBytes(@as(u64, 13));
    var pair: Pair = undefined;
    try pair.init(a, .{ .image = image, .arguments = &argument }, 0);
    defer pair.deinit();
    try comparePrefix(&pair, 4096);
    try std.testing.expectEqual(1, pair.candidate.segments);
    try replyPair(&pair, &argument);
    try comparePrefix(&pair, 4096);
    try std.testing.expectEqual(2, pair.candidate.segments);
    try std.testing.expectEqual(0, pair.candidate.discarded_transitions);
}

test "a fault in a funded block refunds each unexecuted source transition" {
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .u64 },
        .effects = &.{},
        .constants = &.{.{ .schema = 0, .bytes = &.{} }},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{0},
            .layout = .{ .slots = &.{ 1, 1, 1, 1 } },
            .result = 1,
        }},
        .blocks = &.{.{ .function = 0, .instructions = &.{
            .{ .opcode = .move, .operands = &.{0}, .destination = 1 },
            .{ .opcode = .integer_div, .operands = &.{ 1, 1 }, .destination = 2, .failures = &.{
                .{ .kind = .arithmetic_overflow, .value = 0 },
                .{ .kind = .division_by_zero, .value = 0 },
            } },
            .{ .opcode = .move, .operands = &.{2}, .destination = 3 },
        }, .terminator = .{ .return_value = 3 } }},
    };
    const image = try data.program_image.encodeAlloc(a, .unhinted(program));
    defer a.free(image);
    var argument = std.mem.toBytes(@as(u64, 0));
    for ([_]u64{ 1, 2, 3, 4 }) |grant| {
        var pair: Pair = undefined;
        try pair.init(a, .{ .image = image, .arguments = &argument }, 0);
        defer pair.deinit();
        try comparePrefix(&pair, grant);
        try std.testing.expectEqual(@min(grant, 2), pair.candidate.transitions);
        try std.testing.expectEqual(@intFromBool(grant == 4), pair.candidate.segments);
    }
}

test "a funded reply keeps its transaction's bridge through a compiled commit or a capacity trip" {
    const image = try shortBlockImage(true);
    defer a.free(image);
    var argument = std.mem.toBytes(@as(u64, 29));
    for ([_]bool{ false, true }) |trip| {
        var pair: Pair = undefined;
        try pair.init(a, .{ .image = image, .arguments = &argument }, 0);
        defer pair.deinit();
        if (trip) pair.candidate.limits.heap_words = 0;
        try comparePrefix(&pair, 3);
        try pair.begin();
        try replyPair(&pair, &argument);
        try comparePrefix(&pair, 4);
        try std.testing.expectEqual(trip, pair.candidate.fallbackSession() != null);
        try std.testing.expect(pair.candidate.conversion_bytes > 0);
        pair.end(false);
        try pair.same(try pair.reference.observe(), try pair.candidate.observe());
        try std.testing.expectEqual(3, pair.candidate.transitions);
        try replyPair(&pair, &argument);
        try comparePrefix(&pair, 4);
        try std.testing.expectEqual(7, pair.candidate.transitions);
    }
}
