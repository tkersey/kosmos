// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const closure = @import("closure.zig");
const natives = @import("natives.zig");
const lower = @import("lower.zig");
const engine = @import("engine.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const generate = @import("generate.zig");
const images = @import("native_images.zig");
const p = data.program;
const ir = data.activation;
const Word = repr.Word;

pub const Failure = error{
    Outcome,
    Transitions,
    Words,
    Bytes,
    Counters,
    Retained,
    Heap,
    Fuel,
    Allocation,
    Decline,
    Faulting,
    Rank,
    Solve,
    Coverage,
    Unbound,
};

pub const Terminal = enum { completed, failed, fuel, depth, allocation };

pub const Observed = struct {
    terminal: Terminal,
    transitions: u64,
    bytes: []const u8 = &.{},
    words: []const u64 = &.{},
    entries: u64 = 0,
    returns: u64 = 0,
    live_cells: u64 = 0,
    held_cells: u64 = 0,
    retained: bool = true,
};

pub const Settings = struct {
    fuel: u64 = std.math.maxInt(u64),
    hard: bool = false,
    frames: u32 = 64,
    registers: u32 = 1 << 14,
    deny_backing: bool = false,
    spare_words: u64 = std.math.maxInt(u64),
    borrow: bool = false,
    protect: bool = false,
    held_cells: ?u64 = null,
};

pub const generated_inputs = 16;

pub const Subject = struct {
    arena: std.mem.Allocator,
    kind: natives.Kind,
    compiled: *lower.Compiled,
    function: u32,
    walked: closure.Closure,
    fingerprint: closure.Fingerprint,
    prepared: base.Prepared,
    bridge: profile.Bridge,
    members: []const p.Id,
    parameters: natives.Parameters,

    pub fn init(
        self: *Subject,
        arena: std.mem.Allocator,
        kind: natives.Kind,
        compiled: *lower.Compiled,
        function: u32,
    ) !bool {
        const function_record = compiled.program.functions[function];
        var signature_inputs: [natives.inputs_max]p.Id = undefined;
        const signature = natives.signatureOf(
            compiled.program,
            &compiled.catalog,
            function_record,
            &signature_inputs,
        ) orelse return false;
        self.parameters = natives.shape(kind, signature) orelse return false;
        var context = try closure.Context.init(arena, compiled.program);
        self.arena = arena;
        self.kind = kind;
        self.compiled = compiled;
        self.function = function;
        self.fingerprint = try context.fingerprint(function, &self.walked) orelse return false;
        const members = try arena.alloc(p.Id, self.walked.function_count);
        @memcpy(members, self.walked.members());
        self.members = members;
        var program = compiled.program;
        program.roots.entry = function;
        program.roots.result = program.functions[function].result;
        const bytes = try data.program_image.encodeAlloc(arena, .unhinted(program));
        self.prepared = try base.Prepared.init(arena, bytes);
        self.bridge = .{ .effects = program.effects };
        return true;
    }

    pub fn deinit(self: *Subject) void {
        self.prepared.deinit();
    }

    pub fn arguments(self: *const Subject, index: usize) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const count = images.corpusLength(self.kind);
        if (index < count) {
            try images.input(self.kind, index, self.arena, &out);
            return out.items;
        }
        var prng = std.Random.DefaultPrng.init(index);
        const function = self.compiled.program.functions[self.function];
        for (function.inputs) |slot| {
            const schema = function.layout.slots[@intCast(slot)];
            const schemas = self.compiled.program.schemas;
            try generate.value(self.arena, prng.random(), schemas, schema, &out);
        }
        return out.items;
    }

    pub fn inputs(self: *const Subject) usize {
        return images.corpusLength(self.kind) + generated_inputs;
    }
};

pub fn reference(subject: *const Subject, arguments: []const u8) !Observed {
    const prepared = &subject.prepared;
    var session = try base.Session.start(subject.arena, prepared, arguments, subject.bridge);
    defer session.deinit();
    const observation = try session.run(null);
    const value, const terminal: Terminal = switch (observation) {
        .completed => |value| .{ value, .completed },
        .failed => |value| .{ value, .failed },
        else => return error.Outcome,
    };
    return .{
        .terminal = terminal,
        .transitions = session.transitions,
        .bytes = try subject.arena.dupe(u8, try session.bytes(&value)),
    };
}

const Run = struct {
    backing: std.heap.ArenaAllocator,
    failing: std.testing.FailingAllocator,
    heap: repr.Heap,
    machine: engine.Engine,
    values: [natives.inputs_max]repr.Native = undefined,
    ranges: [natives.inputs_max][2]usize = undefined,
    count: usize = 0,

    fn deinit(self: *Run) void {
        self.machine.deinit();
        self.backing.deinit();
    }
};

fn prepare(
    run: *Run,
    subject: *const Subject,
    arguments: []const u8,
    settings: Settings,
    natives_on: bool,
) !void {
    run.backing = .init(std.heap.page_allocator);
    errdefer run.backing.deinit();
    run.failing = .init(run.backing.allocator(), .{});
    run.heap = .{ .backing = run.failing.allocator() };
    run.machine = try engine.Engine.init(run.backing.allocator(), subject.compiled, &run.heap, .{
        .registers = settings.registers,
        .frames = settings.frames,
        .natives = natives_on,
    });
    const function = subject.compiled.program.functions[subject.function];
    var decoder: codec.Codec = .{ .catalog = &subject.compiled.catalog, .heap = &run.heap };
    defer decoder.deinit();
    var reader: data.wire.Reader = .{ .input = arguments };
    for (function.inputs, 0..) |slot, k| {
        const schema = function.layout.slots[@intCast(slot)];
        const start = reader.position;
        const word = try decoder.read(schema, &reader);
        run.values[k] = .{ .word = word, .schema = schema, .owned = !settings.borrow };
        run.ranges[k] = .{ start, reader.position };
    }
    run.count = function.inputs.len;
    try reader.finish();
    run.heap.limit_words = run.heap.live_words +| settings.spare_words;
    if (settings.deny_backing) {
        run.heap.chunk = run.heap.chunk[0..0];
        run.failing.fail_index = run.failing.alloc_index;
        run.failing.resize_fail_index = run.failing.resize_index;
    }
}

pub fn execute(
    subject: *const Subject,
    arguments: []const u8,
    settings: Settings,
    natives_on: bool,
    visits: ?[]u64,
) !Observed {
    var run: Run = undefined;
    try prepare(&run, subject, arguments, settings, natives_on);
    defer run.deinit();
    const machine = &run.machine;
    machine.visits = visits;
    const listed: []const p.Id = if (settings.protect) subject.members else &.{};
    machine.count(listed, listed);
    try machine.start(subject.function, run.values[0..run.count]);
    const decision = if (settings.hard)
        try repr.decide(.segment, engine.Engine.runHard, .{ machine, settings.fuel })
    else
        try repr.decide(.segment, engine.Engine.run, .{ machine, settings.fuel });
    var observed: Observed = .{
        .terminal = undefined,
        .transitions = machine.transitions,
        .entries = machine.entries.count,
        .returns = machine.returns.count,
    };
    const value = switch (decision) {
        .refused => |cause| {
            observed.terminal = switch (cause) {
                .fuel => .fuel,
                .depth => .depth,
                .allocation => .allocation,
            };
            return observed;
        },
        .done => |outcome| switch (outcome) {
            .completed => |value| completed: {
                observed.terminal = .completed;
                break :completed value;
            },
            .failed => |value| failed: {
                observed.terminal = .failed;
                break :failed value;
            },
            else => return error.Outcome,
        },
    };
    try settle(subject, &run, arguments, value, settings.held_cells, &observed);
    return observed;
}

fn settle(
    subject: *const Subject,
    run: *Run,
    arguments: []const u8,
    value: repr.Native,
    held_cells: ?u64,
    observed: *Observed,
) !void {
    const catalog = &subject.compiled.catalog;
    observed.held_cells = run.heap.live_cells;
    observed.words = try words(subject.arena, catalog, value);
    observed.bytes = try encode(subject.arena, catalog, value);
    for (run.values[0..run.count], run.ranges[0..run.count]) |retained, range| {
        if (retained.owned) continue;
        const bytes = try encode(subject.arena, catalog, retained);
        observed.retained = observed.retained and
            std.mem.eql(u8, bytes, arguments[range[0]..range[1]]);
    }
    if (!observed.retained) return;
    if (held_cells) |expected| if (expected != observed.held_cells) return;
    for (run.values[0..run.count]) |retained| {
        if (!retained.owned) run.machine.values.release(retained);
    }
    run.machine.values.release(value);
    observed.live_cells = run.heap.live_cells;
}

pub fn encode(arena: std.mem.Allocator, catalog: *const repr.Catalog, value: repr.Native) ![]u8 {
    var encoder: codec.Encoder = .{ .catalog = catalog, .allocator = arena };
    defer encoder.deinit();
    var out: std.ArrayList(u8) = .empty;
    try encoder.encode(value.schema, value.word, &out);
    return out.items;
}

pub const words_max = 1 << 20;

pub fn words(arena: std.mem.Allocator, catalog: *const repr.Catalog, value: repr.Native) ![]u64 {
    const Item = struct { schema: p.Id, word: Word };
    var pending: std.ArrayList(Item) = .empty;
    var out: std.ArrayList(u64) = .empty;
    try pending.append(arena, .{ .schema = value.schema, .word = value.word });
    for (0..words_max) |_| {
        const item = pending.pop() orelse return out.items;
        const layout = catalog.layouts[@intCast(item.schema)];
        switch (layout.kind) {
            .scalar, .tag => try out.append(arena, item.word),
            .empty => try out.append(arena, 0),
            .product => {
                try out.append(arena, layout.children.len);
                var k = layout.children.len;
                while (k != 0) {
                    k -= 1;
                    const child = repr.fields(item.word)[k];
                    try pending.append(arena, .{ .schema = layout.children[k], .word = child });
                }
            },
            .sum => {
                const tag = repr.header(item.word).len;
                try out.append(arena, tag);
                const child = repr.fields(item.word)[0];
                try pending.append(arena, .{ .schema = layout.children[tag], .word = child });
            },
            .blob => {
                const bytes = repr.bytes(item.word);
                try out.append(arena, bytes.len);
                for (bytes) |byte| try out.append(arena, byte);
            },
            .sequence => {
                const length = repr.length(item.word);
                try out.append(arena, length);
                var k = length;
                while (k != 0) {
                    k -= 1;
                    const element = repr.elements(item.word)[k];
                    try pending.append(arena, .{ .schema = layout.element, .word = element });
                }
            },
        }
    }
    return error.Words;
}

pub fn agree(expected: Observed, actual: Observed) Failure!void {
    if (expected.terminal != actual.terminal) return error.Outcome;
    if (expected.transitions != actual.transitions) return error.Transitions;
    if (!std.mem.eql(u64, expected.words, actual.words)) return error.Words;
    if (!std.mem.eql(u8, expected.bytes, actual.bytes)) return error.Bytes;
    if (expected.entries != actual.entries or expected.returns != actual.returns)
        return error.Counters;
    if (!actual.retained) return error.Retained;
    if (expected.held_cells != actual.held_cells) return error.Heap;
    if (expected.live_cells != 0 or actual.live_cells != 0) return error.Heap;
}

pub fn agreeBase(expected: Observed, actual: Observed) Failure!void {
    if (expected.terminal != actual.terminal) return error.Outcome;
    if (expected.transitions != actual.transitions) return error.Transitions;
    if (!std.mem.eql(u8, expected.bytes, actual.bytes)) return error.Bytes;
}

pub const Sample = struct { events: natives.Events, visits: []const u64 };

pub fn planEvents(subject: *const Subject, arguments: []const u8) !?natives.Events {
    var run: Run = undefined;
    try prepare(&run, subject, arguments, .{}, false);
    defer run.deinit();
    const catalog = &subject.compiled.catalog;
    var inputs: [natives.inputs_max]Word = undefined;
    var counts: [natives.inputs_max]u32 = @splat(0);
    const values = run.values[0..run.count];
    for (values, inputs[0..run.count], counts[0..run.count]) |value, *input, *count| {
        input.* = value.word;
        if (catalog.counted(value.schema) and value.word != 0)
            count.* = repr.header(value.word).rc;
    }
    const cells = run.heap.live_cells;
    var context: natives.Context = .{
        .heap = &run.heap,
        .catalog = catalog,
        .inputs = inputs[0..run.count],
        .parameters = subject.parameters,
    };
    const planned = switch (subject.kind) {
        inline else => |kind| natives.Algorithm(kind).plan(&context),
    };
    if (run.heap.live_cells != cells) return error.Decline;
    for (run.values[0..run.count], counts[0..run.count]) |value, count| {
        if (count != 0 and repr.header(value.word).rc != count) return error.Decline;
    }
    return if (planned) |plan| plan.events else null;
}

pub fn eventCount(kind: natives.Kind) usize {
    return switch (kind) {
        inline else => |selected| std.meta.tags(natives.Algorithm(selected).Event).len,
    };
}

fn declines(kind: natives.Kind) bool {
    return switch (kind) {
        inline else => |selected| natives.Algorithm(selected).declines,
    };
}

pub fn derive(subject: *const Subject) !natives.Row {
    const arena = subject.arena;
    const order = subject.walked.order();
    var samples: std.ArrayList(Sample) = .empty;
    const covered = try arena.alloc(bool, order.len);
    @memset(covered, false);
    var declined: usize = 0;
    for (0..subject.inputs()) |index| {
        const arguments = try subject.arguments(index);
        const visits = try arena.alloc(u64, subject.compiled.image.blocks.len);
        @memset(visits, 0);
        const plain = try execute(subject, arguments, .{}, false, visits);
        for (order, covered) |block, *seen| seen.* = seen.* or visits[@intCast(block)] != 0;
        const events = try planEvents(subject, arguments) orelse {
            declined += 1;
            continue;
        };
        if (plain.terminal != .completed) return error.Faulting;
        const local = try arena.alloc(u64, order.len);
        for (order, local) |block, *count| count.* = visits[@intCast(block)];
        try samples.append(arena, .{ .events = events, .visits = local });
    }
    const reached = try reachable(arena, &subject.compiled.image, &subject.walked);
    for (covered, reached) |seen, needed| if (needed and !seen) return error.Coverage;
    if (samples.items.len == 0 or (declines(subject.kind) and declined == 0))
        return error.Coverage;
    const solved = try solve(arena, samples.items, eventCount(subject.kind), order.len);
    return .{ .kind = subject.kind, .fingerprint = subject.fingerprint, .visits = solved };
}

fn reachable(
    arena: std.mem.Allocator,
    image: *const @import("kci.zig").Image,
    walked: *const closure.Closure,
) ![]bool {
    const order = walked.order();
    const reached = try arena.alloc(bool, order.len);
    @memset(reached, false);
    var pending: std.ArrayList(u32) = .empty;
    for (walked.members()) |function| {
        try pending.append(arena, image.functions[@intCast(function)].entry);
    }
    for (0..order.len + walked.function_count + 1) |_| {
        const block = pending.pop() orelse return reached;
        const ordinal = std.mem.indexOfScalar(u64, order, block) orelse return error.Coverage;
        if (reached[ordinal]) continue;
        reached[ordinal] = true;
        const op = image.terminator(block);
        const edges: []const u32 = switch (op.code) {
            .jump, .unpack_product => &.{op.target},
            .branch => &.{ op.target, op.alternate },
            .call, .perform => &.{op.alternate},
            .switch_variant => op.list.of(u32, image.indices),
            else => &.{},
        };
        for (edges) |edge| try pending.append(arena, image.edges[edge].block);
    }
    return reached;
}

const Vector = [natives.events_max]i128;
const Square = [natives.events_max]Vector;

fn vector(events: natives.Events) Vector {
    var result: Vector = undefined;
    for (&result, events) |*item, count| item.* = count;
    return result;
}

fn reduce(row: *Vector) void {
    var divisor: u128 = 0;
    for (row) |item| {
        if (item != 0) divisor = std.math.gcd(divisor, @abs(item));
    }
    if (divisor <= 1) return;
    for (row) |*item| item.* = @divTrunc(item.*, @as(i128, @intCast(divisor)));
}

fn rank(rows: []const Vector) usize {
    var m: Square = @splat(@splat(0));
    @memcpy(m[0..rows.len], rows);
    var found: usize = 0;
    for (0..natives.events_max) |column| {
        const pivot = for (found..rows.len) |i| {
            if (m[i][column] != 0) break i;
        } else continue;
        std.mem.swap(Vector, &m[found], &m[pivot]);
        for (found + 1..rows.len) |i| {
            const factor = m[i][column];
            const lead = m[found][column];
            for (&m[i], m[found]) |*item, upper| item.* = item.* * lead - upper * factor;
            reduce(&m[i]);
        }
        found += 1;
    }
    return found;
}

comptime {
    std.debug.assert(natives.events_max == 4);
}

const permutations = permute: {
    @setEvalBranchQuota(100_000);
    const Entry = struct { order: [natives.events_max]usize, sign: i128 };
    var result: [24]Entry = undefined;
    var count: usize = 0;
    for (0..4) |a| for (0..4) |b| for (0..4) |c| for (0..4) |d| {
        const order = [_]usize{ a, b, c, d };
        var distinct = true;
        var inversions = 0;
        for (0..4) |i| for (i + 1..4) |j| {
            if (order[i] == order[j]) distinct = false;
            if (order[i] > order[j]) inversions += 1;
        };
        if (!distinct) continue;
        result[count] = .{ .order = order, .sign = if (inversions % 2 == 0) 1 else -1 };
        count += 1;
    };
    break :permute result;
};

fn determinant(m: Square) i128 {
    var total: i128 = 0;
    for (permutations) |entry| {
        var product: i128 = entry.sign;
        for (entry.order, 0..) |column, row| product *= m[row][column];
        total += product;
    }
    return total;
}

fn solve(
    arena: std.mem.Allocator,
    samples: []const Sample,
    events: usize,
    blocks: usize,
) ![]const natives.Visit {
    var square: Square = @splat(@splat(0));
    var chosen: [natives.events_max]usize = undefined;
    var found: usize = 0;
    for (samples, 0..) |sample, index| {
        if (found == events) break;
        square[found] = vector(sample.events);
        if (rank(square[0 .. found + 1]) == found + 1) {
            chosen[found] = index;
            found += 1;
        }
    }
    if (found != events) return error.Rank;
    for (events..natives.events_max) |k| {
        square[k] = @splat(0);
        square[k][k] = 1;
    }
    const whole = determinant(square);
    std.debug.assert(whole != 0);
    var result: std.ArrayList(natives.Visit) = .empty;
    const solved = try arena.alloc(u64, events * blocks);
    for (0..blocks) |block| {
        for (0..events) |event| {
            var replaced = square;
            for (chosen[0..events], 0..) |index, row|
                replaced[row][event] = samples[index].visits[block];
            const part = determinant(replaced);
            if (@rem(part, whole) != 0 or @divTrunc(part, whole) < 0) return error.Solve;
            const count = std.math.cast(u32, @divTrunc(part, whole)) orelse return error.Solve;
            solved[event * blocks + block] = count;
            if (count != 0) try result.append(arena, .{
                .event = @intCast(event),
                .block = @intCast(block),
                .count = count,
            });
        }
    }
    try residual(samples, solved, events, blocks);
    return result.items;
}

fn residual(samples: []const Sample, solved: []const u64, events: usize, blocks: usize) !void {
    for (samples) |sample| {
        for (0..blocks) |block| {
            var total: u64 = 0;
            for (0..events) |event| total += sample.events[event] * solved[event * blocks + block];
            if (total != sample.visits[block]) return error.Solve;
        }
    }
}

pub fn qualify(subject: *const Subject) !natives.Row {
    const row = try derive(subject);
    const rows = try subject.arena.dupe(natives.Row, &.{row});
    try subject.compiled.bindNatives(subject.arena, rows);
    const slot = subject.compiled.natives.slot(subject.function) orelse return error.Unbound;
    if (subject.compiled.natives.bindings[slot].kind != subject.kind) return error.Unbound;
    for (0..subject.inputs()) |index| try compare(subject, try subject.arguments(index));
    return row;
}

pub fn compare(subject: *const Subject, arguments: []const u8) !void {
    const expected = try reference(subject, arguments);
    try agreeBase(expected, try paired(subject, arguments, .{}));
    _ = try paired(subject, arguments, .{ .borrow = true });
    const plain = try paired(subject, arguments, .{ .protect = true });
    try sweepFuel(subject, arguments, plain.transitions);
    try physical(subject, arguments, expected);
}

pub fn paired(subject: *const Subject, arguments: []const u8, settings: Settings) !Observed {
    const plain = try execute(subject, arguments, settings, false, null);
    var checked = settings;
    checked.held_cells = plain.held_cells;
    const native = try execute(subject, arguments, checked, true, null);
    try agree(plain, native);
    return native;
}

fn sweepFuel(subject: *const Subject, arguments: []const u8, charge: u64) !void {
    const fuels = [_]u64{ 0, 1, charge -| 1, charge, charge +| 1 };
    for (fuels) |fuel| for ([_]bool{ false, true }) |hard| {
        const settings: Settings = .{ .fuel = fuel, .hard = hard };
        _ = paired(subject, arguments, settings) catch |err| {
            if (isFailure(err)) return error.Fuel;
            return err;
        };
    };
}

fn physical(subject: *const Subject, arguments: []const u8, expected: Observed) !void {
    const limited = [_]Settings{
        .{ .frames = 1 },
        .{ .deny_backing = true, .borrow = true },
        .{ .spare_words = 0, .borrow = true },
        .{ .spare_words = 3, .borrow = true },
    };
    const strict = if (builtin.is_test) repr.decision_hook.strict else {};
    if (builtin.is_test) repr.decision_hook.strict = false;
    defer if (builtin.is_test) {
        repr.decision_hook.strict = strict;
    };
    for (limited) |settings| {
        const native = try execute(subject, arguments, settings, true, null);
        if (native.terminal == .depth or native.terminal == .allocation) continue;
        agreeBase(expected, native) catch return error.Allocation;
        if (!native.retained) return error.Retained;
        if (native.live_cells != 0) return error.Heap;
    }
}

fn binds(image: *const lower.Compiled, kind: natives.Kind) bool {
    for (image.natives.bindings) |binding| {
        if (binding.kind == kind) return true;
    }
    return false;
}

pub fn presence(
    shipped: []const *const lower.Compiled,
    kinds: []const natives.Kind,
) error{NoBinding}!void {
    for (kinds) |kind| {
        for (shipped) |image| {
            if (binds(image, kind)) break;
        } else return error.NoBinding;
    }
}

pub fn isFailure(err: anyerror) bool {
    inline for (@typeInfo(Failure).error_set.error_names.?) |name| {
        if (err == @field(anyerror, name)) return true;
    }
    return false;
}

pub fn discover(arena: std.mem.Allocator) ![]const natives.Row {
    var found: std.ArrayList(natives.Row) = .empty;
    for (std.meta.tags(natives.Kind)) |kind| {
        const bytes = try images.image(arena, kind);
        const admitted = try data.program_image.Admitted.decode(arena, bytes);
        defer admitted.deinit();
        const compiled = try lower.compile(arena, admitted, .{});
        defer compiled.deinit();
        for (0..compiled.program.functions.len) |function| {
            var subject: Subject = undefined;
            if (!try subject.init(arena, kind, compiled, @intCast(function))) continue;
            defer subject.deinit();
            const row = qualify(&subject) catch |err| {
                if (isFailure(err)) continue;
                return err;
            };
            if (natives.find(found.items, row.kind, row.fingerprint) == null)
                try found.append(arena, row);
        }
    }
    std.mem.sortUnstable(natives.Row, found.items, {}, earlier);
    return found.items;
}

fn earlier(_: void, left: natives.Row, right: natives.Row) bool {
    if (left.kind != right.kind) return @backingInt(left.kind) < @backingInt(right.kind);
    return std.mem.order(u8, &left.fingerprint, &right.fingerprint) == .lt;
}

pub fn render(arena: std.mem.Allocator, rows: []const natives.Row) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll(
        \\// Copyright (c) 2026 World contributors. MIT license.
        \\const natives = @import("natives.zig");
        \\
        \\pub const rows = [_]natives.Row{
        \\
    );
    for (rows) |row| {
        try w.print("    .{{\n        .kind = .{t},\n", .{row.kind});
        const digest = std.fmt.bytesToHex(row.fingerprint, .lower);
        try w.print(
            "        .fingerprint = natives.hex(\n            \"{s}\",\n        ),\n",
            .{&digest},
        );
        try w.writeAll("        .visits = &.{\n");
        for (row.visits) |visit| try w.print(
            "            .{{ .event = {d}, .block = {d}, .count = {d} }},\n",
            .{ visit.event, visit.block, visit.count },
        );
        try w.writeAll("        },\n    },\n");
    }
    try w.writeAll("};\n");
    return out.written();
}

pub fn manifest(arena: std.mem.Allocator) ![]u8 {
    return render(arena, try discover(arena));
}
