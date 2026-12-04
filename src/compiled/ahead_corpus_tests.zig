// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const kci = @import("kci.zig");
const engine = @import("engine.zig");
const tables = @import("tables.zig");
const plan = @import("ahead_plan.zig");
const ahead = @import("ahead.zig");
const a = std.testing.allocator;

const fuzz = @import("fuzz.zig");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const fixtures = @import("ahead_corpus.zig");
const cases: fixtures.Cases = @import("ahead_corpus");
const corpus = cases.seeds;

test "both generated payload handlers return the element and fault at the second record" {
    inline for (&cases.fixtures, fixtures.images) |*fixed, fixture| {
        if (comptime fixture != .payload) continue;
        const counted = fixture.payload;
        const image = try fixtures.payloadImage(a, counted);
        defer a.free(image);
        const admitted = try data.program_image.Admitted.decode(a, image);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        try std.testing.expect(plan.matches(fixed, compiled));
        const class: kci.Class = if (counted) .payload_counted else .payload_plain;
        try std.testing.expectEqual(kci.handler(.sequence_get, class), fixed.ops[1].handler);
        try std.testing.expectEqualSlices(u32, &.{5}, fixed.stops[2].of(u32, fixed.rows));
        const runs = [_]?engine.Engine.Ahead{
            null, ahead.Skeleton(fixed, .plain).run, ahead.Skeleton(fixed, .trapped).run,
        };
        for (runs) |run| for (0..2) |index| try checkPayload(compiled, run, counted, index);
    }
}

fn checkPayload(
    compiled: *const lower.Compiled,
    run: ?engine.Engine.Ahead,
    counted: bool,
    index: usize,
) !void {
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(a, compiled, &heap, .{});
    defer machine.deinit();
    machine.ahead = run;
    var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = &heap };
    defer decoder.deinit();
    const input: []const u8 = if (counted) &.{ 1, 1, 17 } else &.{ 1, 17 };
    const sequence = try decoder.decode(2, input);
    try machine.start(0, &.{ .{ .word = sequence, .schema = 2 }, .{ .word = index, .schema = 3 } });
    const before = heap.statistics.allocations;
    const outcome = try machine.run(5);
    const value = if (index == 0) outcome.completed else outcome.failed;
    defer machine.values.release(value);
    try std.testing.expectEqual(@intFromBool(index == 0), heap.statistics.allocations - before);
    try std.testing.expectEqual(@as(u64, if (index == 0) 5 else 3), machine.transitions);
    if (index != 0) {
        try std.testing.expectEqual(2, machine.failed_at);
        try std.testing.expectEqual(97, machine.registersOf(0).get(5));
    }
    var encoder: codec.Encoder = .{ .catalog = &compiled.catalog, .allocator = a };
    defer encoder.deinit();
    const encoded = try encoder.encodeAlloc(value.schema, value.word, a);
    defer a.free(encoded);
    const marker = [_]u8{ 97, 0, 0, 0, 0, 0, 0, 0 };
    const payload = if (index == 0) input[1..] else &.{};
    try std.testing.expectEqualSlices(u8, payload, encoded[0..payload.len]);
    try std.testing.expectEqualSlices(u8, &marker, encoded[payload.len..]);
}

fn bound(comptime entry: *const tables.Corpus) !void {
    var prng = std.Random.DefaultPrng.init(entry.seed);
    var case = try generate.case(a, prng.random(), generate.differential);
    defer case.deinit(a);
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    const lowered = try lower.compile(a, admitted, .{});
    defer lowered.deinit();
    try std.testing.expect(plan.matches(&entry.tables, lowered));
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
        _ = try self.same("transitions");
        const entering = self.machines[1].entering;
        try self.agree(self.machines[0].depth, self.derived.live[entering], &.{});
        self.exits.insert(.fuel);
        return false;
    }

    fn same(self: *Walk, comptime field: []const u8) !@FieldType(engine.Engine, field) {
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
    var case = try generate.case(a, prng.random(), generate.differential);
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

test "the shipped plain form agrees with base on the compiled fuzz corpus" {
    var tally: fuzz.Tally = .{};
    inline for (corpus) |*entry| {
        const run = ahead.Skeleton(&entry.tables, .plain).run;
        try fuzz.differential(a, entry.seed, .{}, .{ .ahead = run }, &tally);
    }
    try std.testing.expectEqual(corpus.len, tally.programs);
}

const Resumed = struct {
    compiled: *const lower.Compiled,
    machines: *[2]engine.Engine,
    heaps: *[2]repr.Heap,
    random: std.Random,
    bytes: std.ArrayList(u8) = .empty,
    encoded: [2]std.ArrayList(u8) = .{ .empty, .empty },
    resumes: u64 = 0,

    fn deinit(self: *Resumed) void {
        self.bytes.deinit(a);
        for (&self.encoded) |*list| list.deinit(a);
    }

    fn step(self: *Resumed, budget: u64) !bool {
        const reference = self.machines[0].run(1 << 24);
        const stopped = self.afterStop(budget);
        if (self.machines[0].transitions != self.machines[1].transitions)
            return error.ResumeMismatch;
        const outcome = reference catch |err| {
            if (stopped) |_| return error.ResumeMismatch else |mirror| {
                if (mirror != err) return error.ResumeMismatch;
            }
            return false;
        };
        const other = try stopped;
        if (std.meta.activeTag(outcome) != std.meta.activeTag(other)) return error.ResumeMismatch;
        switch (outcome) {
            .requested => |request| {
                try self.same(request.payload, other.requested.payload);
                try self.reply(request.effect);
                return true;
            },
            .yielded => {
                for (self.machines) |*machine| try machine.resumeYield();
                return true;
            },
            .completed => |value| try self.same(value, other.completed),
            .failed => |value| try self.same(value, other.failed),
        }
        return false;
    }

    fn afterStop(self: *Resumed, budget: u64) engine.Error!engine.Outcome {
        return self.machines[1].runHard(budget) catch |err| {
            if (err != error.FuelExhausted) return err;
            self.machines[1].state = .ready;
            self.resumes += 1;
            return self.machines[1].run(1 << 24);
        };
    }

    fn same(self: *Resumed, left: repr.Native, right: repr.Native) !void {
        if (left.schema != right.schema) return error.ResumeMismatch;
        for (&self.encoded, [2]repr.Word{ left.word, right.word }) |*list, word| {
            list.clearRetainingCapacity();
            var encoder: codec.Encoder = .{ .catalog = &self.compiled.catalog, .allocator = a };
            defer encoder.deinit();
            try encoder.encode(left.schema, word, list);
        }
        if (!std.mem.eql(u8, self.encoded[0].items, self.encoded[1].items))
            return error.ResumeMismatch;
    }

    fn reply(self: *Resumed, effect: u32) !void {
        const schema = self.compiled.program.effects[effect].result;
        self.bytes.clearRetainingCapacity();
        try generate.value(a, self.random, self.compiled.program.schemas, schema, &self.bytes);
        for (self.machines, self.heaps) |*machine, *heap| {
            var decoder: codec.Codec = .{ .catalog = &self.compiled.catalog, .heap = heap };
            defer decoder.deinit();
            const word = try decoder.decode(schema, self.bytes.items);
            try machine.reply(.{ .word = word, .schema = schema });
        }
    }
};

fn resumedFrom(seed: u64, run: engine.Engine.Ahead, budget: u64) !u64 {
    var prng = std.Random.DefaultPrng.init(seed);
    var case = try generate.case(a, prng.random(), generate.differential);
    defer case.deinit(a);
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    const lowered = try lower.compile(a, admitted, .{});
    defer lowered.deinit();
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
    var resumed: Resumed = .{
        .compiled = lowered,
        .machines = &machines,
        .heaps = &heaps,
        .random = prng.random(),
    };
    defer resumed.deinit();
    for (0..64) |_| if (!try resumed.step(budget)) break;
    return resumed.resumes;
}

test "an ahead-of-time fuel stop at any block resumes to T's outcome and transitions" {
    var resumes: u64 = 0;
    inline for (corpus) |*entry| {
        const run = ahead.Skeleton(&entry.tables, .trapped).run;
        for (budgets[0 .. budgets.len - 1]) |budget|
            resumes += try resumedFrom(entry.seed, run, budget);
    }
    std.debug.print("resumed fuel stops: {d}\n", .{resumes});
    try std.testing.expect(resumes > 0);
}

test "get and pop fixtures refuse every forced allocation cut under ahead-of-time code as T does" {
    inline for (&cases.fixtures, fixtures.images) |*fixed, fixture| {
        const image = try fixture.encode(a);
        defer a.free(image);
        const admitted = try data.program_image.Admitted.decode(a, image);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        try std.testing.expect(plan.matches(fixed, compiled));
        const runs = [_]engine.Engine.Ahead{
            ahead.Skeleton(fixed, .plain).run, ahead.Skeleton(fixed, .trapped).run,
        };
        var refusals: u64 = 0;
        for (Cut.inputs(fixture.element())) |items| for (Cut.indexes) |index| {
            const cut: Cut = .{
                .compiled = compiled,
                .element = fixture.element(),
                .items = items,
                .index = index,
            };
            refusals += try cut.sweep(&runs);
        };
        try std.testing.expect(refusals > 0);
    }
}

const Cut = struct {
    compiled: *const lower.Compiled,
    element: fixtures.Element,
    items: []const u8,
    index: u64,

    const indexes = [_]u64{ 0, 1, std.math.maxInt(u64) };

    const Seen = struct {
        refused: ?repr.Cause,
        exit: ?std.meta.Tag(engine.Outcome),
        transitions: u64,
        ip: u32,
        failed_at: u32,
        allocations: u64,
        live_cells: u64,
        live_words: u64,
        digest: u64,
    };

    fn inputs(element: fixtures.Element) []const []const u8 {
        return switch (element) {
            .plain => &.{ &.{ 2, 65, 66 }, &.{ 1, 65 }, &.{0} },
            .counted => &.{ &.{ 2, 1, 65, 1, 66 }, &.{ 1, 1, 65 }, &.{0} },
            .repeated => &.{&.{3}},
        };
    }

    fn sweep(cut: Cut, runs: []const engine.Engine.Ahead) !u64 {
        const full = try cut.run(null, std.math.maxInt(u64), null);
        try std.testing.expect(full.refused == null);
        var refusals: u64 = 0;
        const transitions: usize = @intCast(full.transitions);
        const allocations: usize = @intCast(full.allocations);
        for (1..transitions + 2) |fuel| for (0..allocations + 1) |ordinal| {
            const at: ?u64 = if (ordinal == allocations) null else ordinal;
            const expected = try cut.run(null, fuel, at);
            if (at != null and fuel >= full.transitions)
                try std.testing.expectEqual(repr.Cause.allocation, expected.refused.?);
            if (expected.refused == .allocation) refusals += 1;
            for (runs) |generated| {
                try std.testing.expectEqualDeep(expected, try cut.run(generated, fuel, at));
            }
        };
        return refusals;
    }

    fn run(cut: Cut, generated: ?engine.Engine.Ahead, fuel: u64, at: ?u64) !Seen {
        var heap: repr.Heap = .{ .backing = a };
        defer heap.deinit();
        var machine = try engine.Engine.init(a, cut.compiled, &heap, .{});
        defer machine.deinit();
        machine.ahead = generated;
        var decoder: codec.Codec = .{ .catalog = &cut.compiled.catalog, .heap = &heap };
        defer decoder.deinit();
        const sequence = if (cut.element == .repeated)
            machine.values.literal(0)
        else
            try decoder.decode(2, cut.items);
        try machine.start(cut.compiled.image.entry, &.{
            .{ .word = sequence, .schema = 2 }, .{ .word = cut.index, .schema = 3 },
        });
        const before = heap.statistics.allocations;
        if (at) |ordinal| heap.refuse_allocation = before + ordinal;
        const result = try repr.decide(.segment, engine.Engine.run, .{ &machine, fuel });
        var seen: Seen = .{
            .refused = if (result == .refused) result.refused else null,
            .exit = if (result == .done) std.meta.activeTag(result.done) else null,
            .transitions = machine.transitions,
            .ip = if (result == .refused) machine.ip else 0,
            .failed_at = machine.failed_at,
            .allocations = heap.statistics.allocations - before,
            .live_cells = heap.live_cells,
            .live_words = heap.live_words,
            .digest = 0,
        };
        if (result == .done) {
            const value = switch (result.done) {
                .completed, .failed => |value| value,
                .requested, .yielded => return error.UnexpectedExit,
            };
            var encoder: codec.Encoder = .{ .catalog = &cut.compiled.catalog, .allocator = a };
            defer encoder.deinit();
            const encoded = try encoder.encodeAlloc(value.schema, value.word, a);
            defer a.free(encoded);
            seen.digest = std.hash.Wyhash.hash(0, encoded);
            machine.values.release(value);
            try std.testing.expectEqual(0, heap.live_cells);
        }
        return seen;
    }
};

test "two registry entries with equal tables bind one set of functions" {
    const first = comptime ahead.functions(twin(1));
    const second = comptime ahead.functions(twin(2));
    try std.testing.expect(first.main == second.main);
    try std.testing.expect(first.projector == second.projector);
    try std.testing.expect(first.main != first.projector);
}

fn twin(comptime artifact: u8) tables.Entry {
    return .{
        .artifact = @splat(artifact),
        .plan = @splat(0),
        .main = corpus[0].tables,
        .projector = corpus[1].tables,
    };
}
