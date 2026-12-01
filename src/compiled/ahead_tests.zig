// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const protocol = data.invocation;
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const service = @import("../semantic/service.zig");
const projection = @import("../semantic/projection.zig");
const lineage_root = @import("../semantic/lineage_root.zig");
const kci = @import("kci.zig");
const engine = @import("engine.zig");
const tables = @import("tables.zig");
const plan = @import("ahead_plan.zig");
const ahead = @import("ahead.zig");
const identity = @import("identity.zig");
const w6 = @import("w6.zig");
const a = std.testing.allocator;

fn prepared() !core.Prepared {
    var result = try core.Prepared.initRealization(a, w6.image, .core);
    errdefer result.deinit();
    try result.selectCompiled(a);
    return result;
}

fn started(shared: *const core.Prepared, state: anytype, selected: bool) !driver.Driver {
    const code = shared.plan.?.code;
    return driver.Driver.startBound(
        a,
        &shared.guest,
        &shared.runtime,
        .{ .state = state },
        lineage_root.packaged(),
        .{
            .code = code,
            .literals = if (code) |owner| owner.literalLease() else null,
            .ahead = selected,
        },
    );
}

const Lockstep = struct {
    tier: driver.Driver,
    fixed: driver.Driver,
    quantum: u64,
    replied: usize = 0,
    observed: bool = false,
    parks: u64 = 0,

    fn init(shared: *const core.Prepared, quantum: u64) !Lockstep {
        var initial = try data.state_image.decodeGraph(a, w6.state);
        defer initial.deinit();
        var tier = try started(shared, initial.state, false);
        errdefer tier.deinit();
        return .{
            .tier = tier,
            .fixed = try started(shared, initial.state, true),
            .quantum = quantum,
        };
    }

    fn deinit(self: *Lockstep) void {
        self.fixed.deinit();
        self.tier.deinit();
        self.* = undefined;
    }

    fn engines(self: *Lockstep) ?[2]*const engine.Engine {
        if (self.tier.outer != .compiled or self.fixed.outer != .compiled) return null;
        const left = self.tier.outer.compiled.executor orelse return null;
        const right = self.fixed.outer.compiled.executor orelse return null;
        return .{ &left.main, &right.main };
    }

    fn pump(self: *Lockstep) !void {
        var left = try self.tier.pump(null);
        defer left.deinit();
        var right = try self.fixed.pump(null);
        defer right.deinit();
        try std.testing.expectEqual(std.meta.activeTag(left), std.meta.activeTag(right));
        try self.park();
        if (left != .event) return;
        const expected = try projection.encode(service.Event, a, left.event.value);
        defer a.free(expected);
        const actual = try projection.encode(service.Event, a, right.event.value);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }

    fn park(self: *Lockstep) !void {
        self.parks += 1;
        try std.testing.expectEqual(self.tier.outer.transitions(), self.fixed.outer.transitions());
        const pair = self.engines() orelse return;
        try std.testing.expectEqual(pair[0].trace, pair[1].trace);
        try std.testing.expectEqual(pair[0].transitions, pair[1].transitions);
        try std.testing.expectEqual(null, pair[0].ahead);
        try std.testing.expect(pair[1].ahead != null);
    }

    fn submit(self: *Lockstep, command: service.Command) !void {
        try self.tier.submit(command);
        try self.fixed.submit(command);
        try self.pump();
    }

    fn answer(self: *Lockstep) !void {
        var pending = try self.tier.pendingBinding(a, false);
        defer pending.deinit();
        if (self.replied >= w6.replies.len) return error.MissingReply;
        const reply = try a.dupe(u8, w6.replies[self.replied]);
        defer a.free(reply);
        @memcpy(reply[20..52], &pending.request.request_identity);
        self.replied += 1;
        try self.tier.reply(reply, self.quantum);
        try self.fixed.reply(reply, self.quantum);
        try self.pump();
    }

    fn step(self: *Lockstep) !bool {
        if (self.tier.closed) return false;
        const cut = self.tier.last_cut orelse return error.Diverged;
        const settled = cut.status != .active and cut.status != .unwinding;
        if (!settled) {
            try self.submit(.{ .advance = .{ .control = .none, .quantum = self.quantum } });
        } else if (!self.observed) {
            try self.submit(.observe);
            self.observed = true;
            return true;
        } else if (cut.status == .parked) {
            try self.answer();
        } else try self.submit(.finish);
        self.observed = false;
        return !self.tier.closed;
    }
};

fn drive(shared: *const core.Prepared, quantum: u64) !Lockstep {
    var lockstep = try Lockstep.init(shared, quantum);
    errdefer lockstep.deinit();
    try lockstep.pump();
    for (0..w6.exchanges_max * 64) |_| {
        if (!try lockstep.step()) break;
    } else return error.Runaway;
    try std.testing.expect(lockstep.tier.closed and lockstep.fixed.closed);
    try std.testing.expectEqual(w6.replies.len, lockstep.replied);
    return lockstep;
}

test "W6 on the packaged root's compiled-in tables binds both roles" {
    var shared = try prepared();
    defer shared.deinit();
    const code = shared.plan.?.code.?;
    try std.testing.expect(code.ahead[0] != null);
    try std.testing.expect(code.ahead[1] != null);
    try std.testing.expectEqual(.trapped, ahead.mode);
    try std.testing.expect(engine.tracing);
}

test "W6 agrees with T at every park in trace, transitions and events with dead slots trapped" {
    var shared = try prepared();
    defer shared.deinit();
    var lockstep = try drive(&shared, w6.quantum);
    defer lockstep.deinit();
    try std.testing.expect(lockstep.parks > 12);
}

test "W6 quanta 1, 2, 3, 7, 63, 64 and 65 agree with T at every park" {
    var shared = try prepared();
    defer shared.deinit();
    for ([_]u64{ 1, 2, 3, 7, 63, 64, 65 }) |quantum| {
        var lockstep = try drive(&shared, quantum);
        defer lockstep.deinit();
        try std.testing.expect(lockstep.parks > 12);
    }
}

fn Mutation(comptime T: type) type {
    return struct {
        fn apply(item: *T) void {
            switch (T) {
                kci.Op => item.immediate +%= 1,
                kci.Block => item.charge +%= 1,
                kci.Function => item.slots +%= 1,
                kci.Edge => item.block +%= 1,
                kci.Move => item.destination +%= 1,
                kci.Drop => item.slot +%= 1,
                kci.Operand => item.slot +%= 1,
                kci.Range => item.len +%= 1,
                u32 => item.* +%= 1,
                bool => item.* = !item.*,
                else => @compileError("no mutation for " ++ @typeName(T)),
            }
        }
    };
}

fn mutatedField(
    allocator: std.mem.Allocator,
    local: tables.Tables,
    comptime name: []const u8,
) !?tables.Tables {
    var copy = local;
    const field = @field(local, name);
    const T = @TypeOf(field);
    if (T == tables.Layouts) {
        const kinds = try allocator.dupe(@import("repr.zig").Kind, field.kinds);
        kinds[0] = if (kinds[0] == .scalar) .empty else .scalar;
        copy.layouts = .{ .kinds = kinds, .children = field.children };
        return copy;
    }
    if (@typeInfo(T) != .pointer) {
        @field(copy, name) +%= 1;
        return copy;
    }
    if (field.len == 0) return null;
    const items = try allocator.dupe(@typeInfo(T).pointer.child, field);
    Mutation(@typeInfo(T).pointer.child).apply(&items[items.len / 2]);
    @field(copy, name) = items;
    return copy;
}

test "one mutated element of any compiled-in table refuses to bind" {
    var shared = try prepared();
    defer shared.deinit();
    const code = shared.plan.?.code.?;
    const entry = &ahead.entries[0];
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const roles = .{
        .{ code.main, &entry.main },
        .{ code.roleImage(.projector).?, &entry.projector },
    };
    inline for (roles) |role| {
        var derived = try plan.Derived.of(scratch, role[0]);
        const local = plan.tablesOf(role[0], try plan.layouts(scratch, role[0]), &derived);
        try std.testing.expect(plan.same(role[1], &local));
        var refused: usize = 0;
        inline for (@typeInfo(tables.Tables).@"struct".field_names) |name| {
            if (try mutatedField(scratch, local, name)) |changed| {
                try std.testing.expect(!plan.same(role[1], &changed));
                refused += 1;
            }
        }
        try std.testing.expectEqual(@typeInfo(tables.Tables).@"struct".field_names.len, refused);
    }
}

test "a changed lowered element, artifact or plan digest declines both roles to T" {
    var shared = try prepared();
    defer shared.deinit();
    const code = shared.plan.?.code.?;
    const artifact_id = code.artifact.?;
    const projector = code.roleImage(.projector).?;
    const plan_digest = code.code_digest;
    try std.testing.expect(try ahead.bind(a, artifact_id, plan_digest, .main, code.main) != null);
    const ops = @constCast(code.main.image.ops);
    ops[ops.len - 1].immediate +%= 1;
    const changed = try ahead.bind(a, artifact_id, code.code_digest, .main, code.main);
    ops[ops.len - 1].immediate -%= 1;
    try std.testing.expectEqual(null, changed);
    var other = artifact_id;
    other[0] ^= 1;
    try std.testing.expectEqual(null, try ahead.bind(a, other, code.code_digest, .main, code.main));
    var digest = code.code_digest;
    digest[31] ^= 1;
    const declined = try ahead.bind(a, artifact_id, digest, .projector, projector);
    try std.testing.expectEqual(null, declined);
    const rows = @constCast(projector.facts.live);
    const swap = for (rows, 0..) |row, bid| {
        if (row.len >= 2 and row[0] != row[1]) break bid;
    } else return error.NoDistinctRows;
    const saved = rows[swap][0];
    @constCast(rows[swap])[0] = rows[swap][1];
    const swapped = try ahead.bind(a, artifact_id, code.code_digest, .projector, projector);
    @constCast(rows[swap])[0] = saved;
    try std.testing.expectEqual(null, swapped);
}

test "the ahead-of-time compiler identity frames the tier identity, Zig version and mode" {
    const tier = identity.digest();
    const fixed = identity.ahead(tier);
    try std.testing.expect(!std.mem.eql(u8, &tier, &fixed));
    var other = tier;
    other[0] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &fixed, &identity.ahead(other)));
    const version = builtin.zig_version_string;
    const mode = @tagName(builtin.mode);
    try std.testing.expectEqualSlices(u8, &fixed, &identity.aheadOf(tier, version, mode));
    const released = identity.aheadOf(tier, "0.0.0", mode);
    try std.testing.expect(!std.mem.eql(u8, &fixed, &released));
    const debug = identity.aheadOf(tier, version, "Debug-other");
    try std.testing.expect(!std.mem.eql(u8, &fixed, &debug));
    var found = [_]bool{ false, false, false };
    for (identity.embedded) |source| {
        if (std.mem.endsWith(u8, source.path, "ahead.zig")) found[0] = true;
        if (std.mem.endsWith(u8, source.path, "ahead_generate.zig")) found[1] = true;
        if (std.mem.endsWith(u8, source.path, "ahead_plan.zig")) found[2] = true;
    }
    try std.testing.expect(found[0] and found[1] and found[2]);
}

test "no compiled-path source loads code or maps memory executable" {
    const forbidden = [_][]const u8{ "DynLib", "dlopen", "dlsym", "PROT.EXEC", "mprotect" };
    for (identity.embedded) |source| {
        for (forbidden) |token| {
            if (std.mem.indexOf(u8, source.bytes, token) != null) {
                std.debug.print("{s} contains {s}\n", .{ source.path, token });
                return error.CodeLoading;
            }
        }
    }
}

const fuzz = @import("fuzz.zig");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const corpus: []const tables.Corpus = @import("ahead_corpus");

fn bound(comptime entry: *const tables.Corpus) !void {
    var prng = std.Random.DefaultPrng.init(entry.seed);
    var case = try generate.case(a, prng.random(), .{});
    defer case.deinit(a);
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    const lowered = try lower.compile(a, admitted, .{});
    defer lowered.deinit();
    try std.testing.expect(try ahead.matches(a, &entry.tables, lowered));
}

test "the compiled fuzz corpus agrees with base under ahead-of-time code and covers each exit" {
    ahead.coverage = .{};
    var tally: fuzz.Tally = .{};
    var present: std.EnumSet(kci.Code) = .empty;
    inline for (corpus) |*entry| {
        try bound(entry);
        for (entry.tables.ops) |op| present.insert(op.code);
        const run = ahead.Skeleton(&entry.tables, .trapped).run;
        try fuzz.differential(a, entry.seed, .{}, .{ .ahead = run }, &tally);
    }
    try std.testing.expectEqual(corpus.len, tally.programs);
    var missing = present;
    missing.setIntersection(ahead.coverage.codes.complement());
    var exits = ahead.coverage.exits.iterator();
    std.debug.print("corpus {d} programs, exits:", .{corpus.len});
    while (exits.next()) |exit| std.debug.print(" {t}", .{exit});
    std.debug.print(", unexecuted codes {d}\n", .{missing.count()});
    try std.testing.expectEqual(0, missing.count());
    inline for (.{ .fuel, .fault, .call, .returned, .completed, .perform }) |exit|
        try std.testing.expect(ahead.coverage.exits.contains(exit));
}

const repr = @import("repr.zig");
const codec = @import("codec.zig");
const budgets = [_]u64{ 1, 2, 3, 4, 5, 7, 9, 12, 16, 24, 32, 48, 64, 1 << 24 };

const Walk = struct {
    compiled: *const lower.Compiled,
    derived: *const plan.Derived,
    machines: *[2]engine.Engine,
    heaps: *[2]repr.Heap,
    random: std.Random,
    bytes: std.ArrayList(u8) = .empty,
    encoded: [2]std.ArrayList(u8) = .{ .empty, .empty },
    exits: std.EnumSet(ahead.Departure) = .empty,
    slots: u64 = 0,

    fn deinit(self: *Walk) void {
        self.bytes.deinit(a);
        for (&self.encoded) |*list| list.deinit(a);
    }

    fn step(self: *Walk, budget: u64) !bool {
        var results: [2]engine.Error!engine.Outcome = undefined;
        for (self.machines, &results) |*machine, *result| result.* = machine.run(budget);
        const outcome = results[0] catch |err| return self.stopped(err, results[1]);
        const other = try results[1];
        if (std.meta.activeTag(outcome) != std.meta.activeTag(other)) return error.ExitMismatch;
        try self.frames();
        return switch (outcome) {
            .requested => |request| self.parked(request.effect),
            .yielded => self.yielded(),
            .failed => self.failed(),
            .completed => false,
        };
    }

    fn stopped(self: *Walk, err: anyerror, other: engine.Error!engine.Outcome) !bool {
        if (other) |_| return error.ExitMismatch else |mirror| {
            if (mirror != err) return error.ExitMismatch;
        }
        if (err != error.FuelExhausted) return false;
        try self.frames();
        const entering = try self.same("entering");
        try self.agree(self.machines[0].depth, self.derived.live[entering], &.{});
        self.exits.insert(.fuel);
        return false;
    }

    fn same(self: *Walk, comptime field: []const u8) !u32 {
        const value = @field(self.machines[0], field);
        if (value != @field(self.machines[1], field)) return error.ExitMismatch;
        return value;
    }

    fn frames(self: *Walk) !void {
        const depth = self.machines[0].depth;
        if (depth != self.machines[1].depth) return error.ExitMismatch;
        for (0..depth + 1) |index| {
            const frame = self.machines[0].frames[index];
            if (!std.meta.eql(frame, self.machines[1].frames[index])) return error.ExitMismatch;
            if (index == 0) continue;
            try self.agree(index - 1, self.derived.spills[frame.site], &.{});
            self.exits.insert(.call);
        }
    }

    fn parked(self: *Walk, effect: u32) !bool {
        const site = try self.same("site");
        try self.agree(self.machines[0].depth, self.derived.spills[site], &.{});
        self.exits.insert(.perform);
        const schema = self.compiled.program.effects[effect].result;
        self.bytes.clearRetainingCapacity();
        try generate.value(a, self.random, self.compiled.program.schemas, schema, &self.bytes);
        for (self.machines, self.heaps) |*machine, *heap| {
            var decoder: codec.Codec = .{ .catalog = &self.compiled.catalog, .heap = heap };
            defer decoder.deinit();
            const word = try decoder.decode(schema, self.bytes.items);
            try machine.reply(.{ .word = word, .schema = schema });
        }
        return true;
    }

    fn yielded(self: *Walk) !bool {
        const entering = try self.same("entering");
        try self.agree(self.machines[0].depth, self.derived.live[entering], &.{});
        self.exits.insert(.yield);
        for (self.machines) |*machine| try machine.resumeYield();
        return true;
    }

    fn failed(self: *Walk) !bool {
        const ip = try self.same("failed_at");
        const op = self.compiled.image.ops[ip];
        const drops = op.drops.of(kci.Drop, self.compiled.image.drops);
        const dropped: []const kci.Drop = if (op.code == .fail) drops else &.{};
        try self.agree(self.machines[0].depth, self.derived.stops[ip], dropped);
        self.exits.insert(if (op.code == .fail) .fail else .fault);
        return false;
    }

    fn agree(self: *Walk, index: usize, row: kci.Range, dropped: []const kci.Drop) !void {
        const function = self.machines[0].frames[index].function;
        const layout = self.compiled.program.functions[function].layout.slots;
        for (row.of(u32, self.derived.rows.items)) |slot| {
            const released = for (dropped) |item| {
                if (item.slot == slot) break true;
            } else false;
            if (released) continue;
            const words = [2]repr.Word{
                self.machines[0].registersOf(index).get(slot),
                self.machines[1].registersOf(index).get(slot),
            };
            self.slots += 1;
            if (words[0] == words[1]) continue;
            if (words[1] == ahead.trap_word) return error.ExitMismatch;
            for (&self.encoded, words) |*list, word| {
                list.clearRetainingCapacity();
                var encoder: codec.Encoder = .{ .catalog = &self.compiled.catalog, .allocator = a };
                defer encoder.deinit();
                try encoder.encode(layout[slot], word, list);
            }
            if (!std.mem.eql(u8, self.encoded[0].items, self.encoded[1].items))
                return error.ExitMismatch;
        }
    }
};

const Exits = struct { departures: std.EnumSet(ahead.Departure) = .empty, slots: u64 = 0 };

fn walked(seed: u64, run: engine.Engine.Ahead, budget: u64, exits: *Exits) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var case = try generate.case(a, prng.random(), .{});
    defer case.deinit(a);
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    const lowered = try lower.compile(a, admitted, .{});
    defer lowered.deinit();
    var derived = try plan.Derived.of(a, lowered);
    defer derived.deinit(a);
    var heaps: [2]repr.Heap = @splat(.{ .backing = a, .limit_words = 1 << 22 });
    defer for (&heaps) |*heap| heap.deinit();
    const limits = (fuzz.Limits{}).engine;
    var machines: [2]engine.Engine = undefined;
    machines[0] = try engine.Engine.init(a, lowered, &heaps[0], limits);
    defer machines[0].deinit();
    machines[1] = try engine.Engine.init(a, lowered, &heaps[1], limits);
    defer machines[1].deinit();
    machines[1].ahead = run;
    for (&machines, &heaps) |*machine, *heap| {
        var inputs: [8]repr.Native = undefined;
        const decoded = try fuzz.arguments(lowered, heap, case.arguments, &inputs);
        try machine.start(lowered.image.entry, decoded);
    }
    var walk: Walk = .{
        .compiled = lowered,
        .derived = &derived,
        .machines = &machines,
        .heaps = &heaps,
        .random = prng.random(),
    };
    defer walk.deinit();
    for (0..64) |_| if (!try walk.step(budget)) break;
    exits.departures.setUnion(walk.exits);
    exits.slots += walk.slots;
}

test "every exit leaves T's validated live rows in the window under ahead-of-time code" {
    var exits: Exits = .{};
    inline for (corpus) |*entry| {
        const run = ahead.Skeleton(&entry.tables, .trapped).run;
        for (budgets) |budget| try walked(entry.seed, run, budget, &exits);
    }
    std.debug.print("exit rows: {d} slots compared\n", .{exits.slots});
    inline for (.{ .fuel, .fault, .call, .perform, .fail, .yield }) |exit|
        try std.testing.expect(exits.departures.contains(exit));
}

const Resident = @import("../interpreter_v2/resident.zig").Resident;

fn residentDrive(resident: std.mem.Allocator, shared: *core.Prepared) !void {
    var publisher: w6.Publisher = .{
        .allocator = a,
        .resident = try Resident.restore(resident, shared, w6.state),
    };
    defer publisher.deinit();
    for (0..w6.publications_max) |_| {
        _ = try publisher.publish(a);
        if (publisher.finished) break;
    } else return error.Runaway;
    try Resident.close(&publisher.resident);
}

test "W6 on ahead-of-time code makes no code allocator request and T's resident requests" {
    var sentinel: fuzz.Sentinel = .{ .backing = a };
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    try shared.selectCompiled(sentinel.allocator());
    try std.testing.expect(shared.plan.?.code.?.ahead[0] != null);
    sentinel.armed = true;
    var meters: [2]fuzz.Meter = .{ .{ .parent = a }, .{ .parent = a } };
    for (&meters, [_]bool{ false, true }) |*meter, selected| {
        shared.ahead = selected;
        try residentDrive(meter.allocator(), &shared);
        try std.testing.expectEqual(0, meter.live);
    }
    try std.testing.expectEqual(0, sentinel.attempts);
    try std.testing.expectEqual(meters[0].requests, meters[1].requests);
    try std.testing.expectEqual(meters[0].peak, meters[1].peak);
}
