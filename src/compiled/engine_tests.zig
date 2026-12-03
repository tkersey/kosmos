const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const core = @import("../semantic/session.zig");
const workloads = @import("../semantic_workloads.zig");
const Author = @import("../semantic/author.zig").Author;
const lower = @import("lower.zig");
const kci = @import("kci.zig");
const engine = @import("engine.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const ops = @import("../base/ops.zig");
const Store = @import("../interpreter_v2/store.zig").Store;
const Values = @import("../interpreter_v2/values.zig").Values;
const Code = @import("code.zig").Code;
const sessions = @import("session.zig");
const fuzz = @import("fuzz.zig");
const a = std.testing.allocator;

test "the packaged main and four helpers lower to nonempty op arrays" {
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    const selected = (try @import("../semantic/trusted.zig").view(&prepared.runtime)).core;
    var images: [5]*const data.program_image.Admitted = undefined;
    images[0] = selected.program;
    for (selected.helpers, images[1..]) |helper, *slot| slot.* = helper;
    for (images) |admitted| {
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        try std.testing.expect(compiled.image.ops.len != 0);
    }
}

fn encode(module: source.Module) ![]u8 {
    var lowered = try source.lower(a, module);
    defer lowered.deinit();
    return lowered.encode(a);
}

test "countdown from 300 completes with zero and the base transition count" {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const integer = try b.scalar(u64);
    const unit = try b.scalar(void);
    const entry = try b.declare(&.{integer}, integer, &.{}, &.{});
    const count = try e.param(entry, 0);
    try b.define(entry, try e.when(
        try e.binary(.equal, count, try b.constant(u64, 0)),
        try b.pure(count),
        try e.call(entry, &.{try e.binary(.integer_sub, count, try b.constant(u64, 1))}),
    ));
    const image = try encode(b.module(entry, unit));
    defer a.free(image);
    const input = std.mem.toBytes(@as(u64, 300));
    var reference = try base.Session.initImage(a, image, &input, .{});
    defer reference.deinit();
    const expected = try reference.run(null);
    try std.testing.expect(expected == .completed);
    const admitted = try data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(a, compiled, &heap, .{ .registers = 1 << 16 });
    defer machine.deinit();
    const program = compiled.program;
    const root = program.functions[@intCast(program.roots.entry)];
    const schema = root.layout.slots[@intCast(root.inputs[0])];
    var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = &heap };
    defer decoder.deinit();
    const argument = try decoder.decode(schema, &input);
    try machine.start(compiled.image.entry, &.{.{ .word = argument, .schema = schema }});
    const outcome = try machine.run(std.math.maxInt(u64));
    try std.testing.expect(outcome == .completed);
    try std.testing.expectEqual(reference.transitions, machine.transitions);
    try std.testing.expectEqual(@as(u64, 0), outcome.completed.word);
}

fn countdown() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const integer = try b.scalar(u64);
    const unit = try b.scalar(void);
    const entry = try b.declare(&.{integer}, integer, &.{}, &.{});
    const count = try e.param(entry, 0);
    const one = try b.constant(u64, 1);
    const rest = try e.call(entry, &.{try e.binary(.integer_sub, count, one)});
    const variable = try b.variable(integer);
    const plus = try b.bind(variable, rest, try b.pure(try e.binary(
        .integer_add,
        try b.reference(variable),
        one,
    )));
    try b.define(entry, try e.when(
        try e.binary(.equal, count, try b.constant(u64, 0)),
        try b.pure(count),
        plus,
    ));
    return encode(b.module(entry, unit));
}

const Run = struct {
    compiled: *lower.Compiled,
    heap: repr.Heap,
    machine: engine.Engine,

    fn init(self: *Run, admitted: *const data.program_image.Admitted, limits: engine.Limits) !void {
        self.compiled = try lower.compile(a, admitted, .{});
        self.heap = .{ .backing = a };
        self.machine = try engine.Engine.init(a, self.compiled, &self.heap, limits);
    }

    fn deinit(self: *Run) void {
        self.machine.deinit();
        self.heap.deinit();
        self.compiled.deinit();
    }

    fn start(self: *Run, value: u64) !void {
        const program = self.compiled.program;
        const root = program.functions[@intCast(program.roots.entry)];
        const schema = root.layout.slots[@intCast(root.inputs[0])];
        try self.machine.start(self.compiled.image.entry, &.{.{ .word = value, .schema = schema }});
    }
};

fn exhausted(run: *Run, fuel: u64) !engine.Cause {
    return switch (try repr.decide(.segment, engine.Engine.run, .{ &run.machine, fuel })) {
        .done => error.TestUnexpectedResult,
        .refused => |cause| cause,
    };
}

test "countdown reports depth at eight frames and fuel at half the base count" {
    const image = try countdown();
    defer a.free(image);
    const admitted = try data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const input = std.mem.toBytes(@as(u64, 40));
    var reference = try base.Session.initImage(a, image, &input, .{});
    defer reference.deinit();
    try std.testing.expect(try reference.run(null) == .completed);
    var full: Run = undefined;
    try full.init(admitted, .{ .registers = 1 << 12, .frames = 64 });
    defer full.deinit();
    try full.start(40);
    try std.testing.expect(try full.machine.run(std.math.maxInt(u64)) == .completed);
    try std.testing.expectEqual(reference.transitions, full.machine.transitions);
    var shallow: Run = undefined;
    try shallow.init(admitted, .{ .registers = 1 << 12, .frames = 8 });
    defer shallow.deinit();
    try shallow.start(40);
    try std.testing.expectEqual(.depth, try exhausted(&shallow, std.math.maxInt(u64)));
    try std.testing.expectError(error.InvalidState, shallow.machine.run(std.math.maxInt(u64)));
    var starved: Run = undefined;
    try starved.init(admitted, .{ .registers = 1 << 12, .frames = 64 });
    defer starved.deinit();
    try starved.start(40);
    const fuel = reference.transitions / 2;
    try std.testing.expectEqual(.fuel, try exhausted(&starved, fuel));
    try std.testing.expect(starved.machine.transitions < reference.transitions);
}

test "register and frame growth commits both reservations after the depth check" {
    const bytes = try countdown();
    defer a.free(bytes);
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    const code = try lower.compile(a, admitted, .{});
    defer code.deinit();
    var allocations: std.testing.FailingAllocator = .init(a, .{ .fail_index = 1 });
    var budget: repr.Metered = .{ .parent = allocations.allocator() };
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(budget.allocator(), code, &heap, .{});
    defer machine.deinit();
    const entry = code.program.functions[code.image.entry];
    const inputs = [_]repr.Native{.{
        .schema = entry.layout.slots[@intCast(entry.inputs[0])],
        .word = 40,
    }};
    const run = .{ &machine, code.image.entry, &inputs };
    const denied = try repr.decide(.segment, engine.Engine.start, run);
    try std.testing.expectEqual(.allocation, denied.refused);
    try std.testing.expectEqual(0, machine.frames.len);
    try std.testing.expectEqual(0, machine.registers.len);
    allocations.fail_index = std.math.maxInt(usize);
    try machine.start(code.image.entry, &inputs);
    try std.testing.expectEqual(1, machine.frames.len);
    try std.testing.expectEqual(entry.layout.slots.len, machine.registers.len);
    const stack = machine.frames;
    const file = machine.registers;
    allocations.fail_index = allocations.alloc_index + 1;
    const tick = .{ &machine, std.math.maxInt(u64) };
    const refused = try repr.decide(.segment, engine.Engine.run, tick);
    try std.testing.expectEqual(.allocation, refused.refused);
    try std.testing.expectEqual(stack, machine.frames);
    try std.testing.expectEqual(file, machine.registers);
    try std.testing.expectEqual(0, machine.depth);
    machine.reset();
    allocations.fail_index = std.math.maxInt(usize);
    try machine.start(code.image.entry, &inputs);
    const result = try machine.run(std.math.maxInt(u64));
    try std.testing.expectEqual(40, result.completed.word);
    try std.testing.expect(machine.frames.len >= 41 and machine.frames.len < machine.limits.frames);
    try std.testing.expect(machine.registers.len < machine.limits.registers);
}

test "building a three-element sequence with three heap words reports allocation" {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const integer = try b.scalar(u64);
    const numbers = try b.schema(.{ .seq = integer });
    const entry = try b.declare(&.{integer}, numbers, &.{}, &.{});
    const count = try e.param(entry, 0);
    try b.define(
        entry,
        try b.pure(try b.primitive(numbers, .sequence, &.{ count, count, count }, 0)),
    );
    const image = try encode(b.module(entry, try b.scalar(void)));
    defer a.free(image);
    const admitted = try data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    var run: Run = undefined;
    try run.init(admitted, .{ .registers = 1 << 12, .frames = 8 });
    defer run.deinit();
    run.heap.limit_words = 3;
    try run.start(7);
    try std.testing.expectEqual(.allocation, try exhausted(&run, std.math.maxInt(u64)));
}

const compiled_session = @import("session.zig");
const driver = @import("../semantic/driver.zig");
const realization = @import("../semantic/realization.zig");

fn ErrorsOf(comptime function: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.error_set;
}

fn Tripping(comptime E: type, comptime trips: []const engine.Cause) type {
    return struct {
        fn fail(err: E) E!void {
            absorb();
            return err;
        }

        fn absorb() void {
            inline for (trips) |cause| switch (repr.exhaust(cause)) {
                else => {},
            };
        }

        fn absorbing() E!void {
            absorb();
        }
    };
}

const every = std.enums.values(engine.Cause);

fn except(comptime cause: engine.Cause) []const engine.Cause {
    comptime var result: []const engine.Cause = &.{};
    inline for (every) |other| {
        if (other != cause) result = result ++ &[_]engine.Cause{other};
    }
    return result;
}

fn decides(comptime E: type) !usize {
    @setEvalBranchQuota(1 << 16);
    repr.decision_hook.strict = false;
    defer repr.decision_hook.strict = true;
    var causes: usize = 0;
    inline for (@typeInfo(E).error_set.error_names.?) |name| {
        const err: E = @field(E, name);
        const expected: ?engine.Cause = comptime if (std.mem.eql(u8, name, "FuelExhausted"))
            .fuel
        else if (std.mem.eql(u8, name, "DepthExhausted"))
            .depth
        else if (std.mem.eql(u8, name, "OutOfMemory"))
            .allocation
        else
            null;
        if (repr.decide(.segment, Tripping(E, every).fail, .{err})) |decided| {
            try std.testing.expectEqual(expected.?, decided.refused);
            causes += 1;
        } else |propagated| {
            try std.testing.expectEqual(null, expected);
            try std.testing.expectEqual(err, propagated);
        }
        try std.testing.expectError(err, repr.decide(.segment, Tripping(E, &.{}).fail, .{err}));
        if (comptime expected != null) {
            const others = Tripping(E, except(expected.?));
            try std.testing.expectError(err, repr.decide(.segment, others.fail, .{err}));
            const earlier = try repr.decide(.segment, Tripping(E, every).absorbing, .{});
            try std.testing.expect(earlier == .done);
            try std.testing.expectError(err, repr.decide(.segment, Tripping(E, &.{}).fail, .{err}));
        }
    }
    return causes;
}

test "synthetic trips classify matching capacity errors in the four sampled error sets" {
    try std.testing.expectEqual(3, try decides(engine.Error));
    try std.testing.expectEqual(3, try decides(compiled_session.Error));
    try std.testing.expectEqual(1, try decides(ErrorsOf(driver.CompiledCode.create)));
    try std.testing.expectEqual(3, try decides(ErrorsOf(realization.guestCut)));
}

const Nested = struct {
    fn inner() error{OutOfMemory}!void {
        return repr.exhaust(.allocation);
    }

    fn outer() error{OutOfMemory}!void {
        const decided = try repr.decide(.segment, inner, .{});
        std.debug.assert(decided.refused == .allocation);
        return error.OutOfMemory;
    }

    fn after() error{OutOfMemory}!void {
        _ = try repr.decide(.segment, inner, .{});
        return repr.exhaust(.allocation);
    }
};

test "an inner allocation trip leaves the outer error unwitnessed until the outer trips" {
    repr.decision_hook.strict = false;
    defer repr.decision_hook.strict = true;
    try std.testing.expectError(error.OutOfMemory, repr.decide(.segment, Nested.outer, .{}));
    const decided = try repr.decide(.segment, Nested.after, .{});
    try std.testing.expectEqual(engine.Cause.allocation, decided.refused);
}

fn expectBinary(
    comptime opcode: data.program.Opcode,
    shape: data.program.Schema,
    left: [8]u8,
    right: [8]u8,
) !void {
    const actual = ops.checkedBinary(opcode, shape, left, right);
    const expected = data.scalar.binary(opcode, shape, left, right) catch |err|
        return std.testing.expectError(err, actual);
    try std.testing.expectEqualDeep(@as(ops.Scalar, switch (expected) {
        .fault => |fault| .{ .fault = fault },
        .value => |bits| .{ .value = ops.index(bits) },
    }), try actual);
}

fn expectTag(from: data.program.Schema, to: data.program.Schema, input: [8]u8) !void {
    const actual = ops.checkedTag(from, to, input);
    const expected = data.scalar.unary(.enum_tag, from, to, input) catch |err|
        return std.testing.expectError(err, actual);
    try std.testing.expectEqual(ops.index(expected.value), try actual);
}

fn expectUnary(
    comptime opcode: data.program.Opcode,
    values: *Values,
    from: data.program.Id,
    to: data.program.Id,
    input: [8]u8,
) !void {
    const operand = [_]data.graph.Value{values.word(from, input)};
    const instruction: data.activation.Instruction = .{
        .destination = 0,
        .opcode = opcode,
        .operands = &.{0},
    };
    const actual = ops.execute(values, instruction, to, &operand);
    const shapes = values.schemas;
    const expected = data.scalar.unary(opcode, shapes[from], shapes[to], input) catch |err|
        return std.testing.expectError(err, actual);
    try std.testing.expectEqualDeep(@as(ops.Outcome(data.graph.Value), switch (expected) {
        .fault => |fault| .{ .fault = fault },
        .value => |bits| .{ .value = values.word(to, bits) },
    }), try actual);
}

const scalar_shapes = [_]data.program.Schema{
    .boolean, .i8,  .i16, .i32,  .i64,                              .u8,
    .u16,     .u32, .u64, .unit, .{ .enumeration = &.{ 0, 3, 9 } }, .bytes,
};

fn little(word: u64) [8]u8 {
    var result: [8]u8 = undefined;
    std.mem.writeInt(u64, &result, word, .little);
    return result;
}

const boundaries = boundaries: {
    var words: [33][8]u8 = undefined;
    for ([_]u64{ 0, 1, 2, 3, 7 }, 0..) |word, k| words[k] = little(word);
    for ([_]u6{ 56, 48, 32, 0 }, 0..) |shift, k| {
        const ones = @as(u64, std.math.maxInt(u64)) >> shift;
        const half = ones >> 1;
        const edges = [_]u64{ half - 1, half, half + 1, half + 2, ones - 1, ones, ones +% 1 };
        for (edges, 0..) |word, j| words[5 + 7 * k + j] = little(word);
    }
    break :boundaries words;
};

const octets = octets: {
    var words: [256 + boundaries.len][8]u8 = undefined;
    for (words[0..256], 0..) |*word, low| word.* = little(low);
    @memcpy(words[256..], &boundaries);
    break :octets words;
};

test "sampled scalar results and errors agree with the Horos oracle" {
    inline for (ops.checked_scalars) |opcode| {
        for (scalar_shapes) |shape| if (opcode == .enum_tag) {
            for (scalar_shapes) |to| for (octets) |input| try expectTag(shape, to, input);
        } else {
            const narrow = (data.scalar.width(shape) orelse 8) <= 1;
            const values: []const [8]u8 = if (narrow) &octets else &boundaries;
            for (values) |left| for (values) |right| try expectBinary(opcode, shape, left, right);
        };
    }
    var store: Store = .{ .allocator = a };
    defer store.deinit();
    var values: Values = .{ .allocator = a, .schemas = &scalar_shapes, .store = &store };
    inline for (ops.unary_scalars) |opcode| {
        for (scalar_shapes, 0..) |shape, from| {
            const narrow = (data.scalar.width(shape) orelse 8) <= 1;
            const inputs: []const [8]u8 = if (narrow) &octets else &boundaries;
            for (0..scalar_shapes.len) |to| for (inputs) |input|
                try expectUnary(opcode, &values, @intCast(from), @intCast(to), input);
        }
    }
}

const corpus = @import("ahead_corpus.zig");
const SequenceElement = corpus.Element;

const SequenceRead = struct {
    element: SequenceElement,
    items: []const u8,
    index: u64,
    replacement: ?[]const u8 = null,
    alias_element: ?usize = null,
    empty_cell: bool = false,

    fn start(case: SequenceRead, machine: *engine.Engine) !void {
        var decoder: codec.Codec = .{ .catalog = machine.catalog, .heap = machine.heap };
        defer decoder.deinit();
        const sequence = if (case.element == .repeated)
            machine.values.literal(0)
        else if (case.empty_cell)
            try machine.heap.sequence(0, 1)
        else
            try decoder.decode(2, case.items);
        var args = [_]repr.Native{
            .{ .schema = 2, .word = sequence }, .{ .schema = 3, .word = case.index }, undefined,
        };
        if (case.replacement) |bytes| {
            args[2] = if (case.alias_element) |slot|
                .{ .schema = 1, .word = repr.borrowedElement(sequence, slot), .owned = false }
            else
                .{ .schema = 1, .word = try decoder.decode(1, bytes) };
        }
        const count: usize = if (case.replacement != null) 3 else 2;
        try machine.start(machine.image.entry, args[0..count]);
    }

    fn compare(case: SequenceRead) !void {
        const image = try corpus.readImage(a, .{ .element = case.element, .split = false });
        defer a.free(image);
        const admitted = try data.program_image.Admitted.decode(a, image);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        const get: kci.Handler = if (case.element == .plain)
            .@"sequence_get.plain"
        else
            .@"sequence_get.counted";
        for (compiled.image.ops[0..5], [_]kci.Handler{
            .@"sequence_length.plain", get, .@"variant.counted", .@"variant.counted",
            .@"product.counted",
        }) |op, handler| try std.testing.expectEqual(handler, op.handler);

        const input = try std.mem.concat(a, u8, &.{ case.items, &ops.bitsOf(case.index) });
        defer a.free(input);
        var reference = try base.Session.initImage(a, image, input, .{});
        defer reference.deinit();
        const outcome = try reference.run(null);
        try std.testing.expect(outcome == .completed);
        const bytes = try reference.bytes(&outcome.completed);
        for ([_]u64{ 1, 3, 5, 12, 13 }, 0..) |budget, completed_allocations| {
            const transitions = try case.run(
                compiled,
                budget,
                completed_allocations,
                bytes,
                reference.transitions,
            );
            const base_transitions = if (completed_allocations == 4)
                reference.transitions
            else
                try baseRefusal(image, input, completed_allocations + 1);
            try std.testing.expectEqual(base_transitions, transitions);
        }
    }

    fn baseRefusal(image: []const u8, input: []const u8, before: usize) !u64 {
        var backing: std.testing.FailingAllocator = .init(a, .{});
        var reference = try base.Session.initImage(backing.allocator(), image, input, .{});
        defer reference.deinit();
        for (0..before) |_| try reference.step();
        backing.fail_index = backing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, reference.step());
        return reference.transitions;
    }

    fn refusedGenericGet(case: SequenceRead, values: *repr.Repr, sequence: repr.Word) !void {
        const items = try values.collection(.{ .schema = 2, .word = sequence, .owned = false });
        const result = ops.sequenceGet(values, 4, items, case.index);
        try std.testing.expectError(error.OutOfMemory, result);
    }

    fn run(
        case: SequenceRead,
        compiled: *const lower.Compiled,
        budget: u64,
        completed_allocations: usize,
        expected: []const u8,
        transitions: u64,
    ) !u64 {
        var heap: repr.Heap = .{ .backing = a };
        defer heap.deinit();
        var machine = try engine.Engine.init(a, compiled, &heap, .{});
        defer machine.deinit();
        var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = &heap };
        defer decoder.deinit();
        const sequence = if (case.element == .repeated)
            machine.values.literal(0)
        else
            try decoder.decode(2, case.items);
        try std.testing.expectEqual(case.element == .repeated, repr.repeated(sequence));
        try machine.start(compiled.image.entry, &.{
            .{ .word = sequence, .schema = 2 },
            .{ .word = case.index, .schema = 3 },
        });
        heap.release(try heap.product(6), 7);
        heap.release(try heap.sum(1, 37), 2);
        const before = heap.statistics;
        const cells = heap.live_cells;
        const words = heap.live_words;
        heap.limit_words = words + budget;
        if (completed_allocations == 0) try case.refusedGenericGet(&machine.values, sequence);
        const run_result = try repr.decide(.segment, engine.Engine.run, .{ &machine, transitions });
        const added: u64 = if (completed_allocations == 4) 13 else 2 * completed_allocations;
        try std.testing.expectEqual(words + added, heap.live_words);
        try std.testing.expectEqual(cells + completed_allocations, heap.live_cells);
        var statistics = before;
        statistics.peak_words = @max(statistics.peak_words, words + added);
        statistics.allocations += completed_allocations;
        statistics.reused += @intFromBool(completed_allocations > 0);
        statistics.reused += @intFromBool(completed_allocations == 4);
        try std.testing.expectEqualDeep(statistics, heap.statistics);

        if (case.element == .counted and case.index < repr.length(sequence)) {
            const selected = repr.elements(sequence)[@intCast(case.index)];
            const rc: u32 = if (completed_allocations == 0) 1 else 2;
            try std.testing.expectEqual(rc, repr.header(selected).rc);
        }
        if (completed_allocations != 4) {
            try std.testing.expect(run_result == .refused);
            try std.testing.expectEqual(engine.Cause.allocation, run_result.refused);
            if (completed_allocations != 0) try std.testing.expectEqual(
                @as(u32, if (completed_allocations == 1) 1 else 2),
                repr.header(machine.registers[3]).rc,
            );
            return machine.transitions;
        }
        try std.testing.expect(run_result == .done and run_result.done == .completed);
        const value = run_result.done.completed;
        try std.testing.expectEqual(3, repr.header(repr.fields(value.word)[1]).rc);
        var encoder: codec.Encoder = .{ .catalog = &compiled.catalog, .allocator = a };
        defer encoder.deinit();
        const actual = try encoder.encodeAlloc(value.schema, value.word, a);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
        machine.values.release(value);
        try std.testing.expectEqual(0, heap.live_cells);
        return machine.transitions;
    }
};

const SequenceHeap = struct {
    arena: std.mem.Allocator,
    ids: std.AutoHashMapUnmanaged(repr.Word, u64) = .empty,
    pending: std.ArrayList(repr.Native) = .empty,
    words: std.ArrayList(u64) = .empty,

    fn value(self: *SequenceHeap, catalog: *const repr.Catalog, v: repr.Native) !void {
        try self.words.append(self.arena, v.schema);
        if (v.word == 0 or !catalog.counted(v.schema)) return self.words.append(self.arena, v.word);
        const id = try self.ids.getOrPut(self.arena, v.word);
        if (!id.found_existing) {
            id.value_ptr.* = self.ids.count();
            try self.pending.append(self.arena, v);
        }
        try self.words.append(self.arena, id.value_ptr.*);
    }

    fn cell(self: *SequenceHeap, catalog: *const repr.Catalog, v: repr.Native) !void {
        const layout = catalog.layouts[@intCast(v.schema)];
        const header = repr.header(v.word);
        try self.words.appendSlice(self.arena, &.{ header.rc, header.len });
        switch (layout.kind) {
            .blob => for (repr.bytes(v.word)) |byte| try self.words.append(self.arena, byte),
            .product => for (layout.children, 0..) |schema, i| try self.value(catalog, .{
                .schema = schema,
                .word = repr.fields(v.word)[i],
            }),
            .sum => try self.value(catalog, .{
                .schema = layout.children[header.len],
                .word = repr.fields(v.word)[0],
            }),
            .sequence => {
                const shape = repr.sequenceHeader(v.word);
                try self.words.appendSlice(self.arena, &.{ shape.capacity, shape.offset });
                const count = if (repr.repeated(v.word)) 1 else shape.len;
                for (repr.elements(v.word)[0..count]) |item| try self.value(catalog, .{
                    .schema = layout.element,
                    .word = item,
                });
            },
            else => unreachable,
        }
    }

    fn capture(
        self: *SequenceHeap,
        machine: *const engine.Engine,
        reference: ?*base.Session,
        result: ?repr.Native,
    ) !void {
        if (reference) |prefix| {
            try std.testing.expectEqual(0, machine.depth);
            const point = try @import("refusal_check.zig").Point.read(prefix);
            const frame = try prefix.frames.get(prefix.roots.current.?.id);
            const reader = try prefix.frames.slots.reader(frame.view);
            const facts = machine.compiled.facts;
            const row: lower.SpillRow = .{
                .pool = facts.pool,
                .root = facts.live[point.block][point.position],
            };
            var slots = row.iterator();
            while (slots.next()) |slot| {
                const expected = try reader.at(@intCast(slot));
                const v: repr.Native = .{
                    .schema = expected.schema,
                    .word = machine.registers[@intCast(slot)],
                };
                try CellTrial.checkBytes(machine.compiled, v, try prefix.bytes(&expected));
                try self.value(machine.catalog, v);
            }
        } else try self.value(machine.catalog, result.?);
        while (self.pending.pop()) |v| try self.cell(machine.catalog, v);
    }
};

const CellTrial = struct {
    const refusal = @import("refusal_check.zig");
    arena: std.mem.Allocator,
    case: SequenceRead,
    image: []const u8,
    input: []const u8,
    output: []const u8,
    transitions: u64,
    failed: bool,

    const Result = struct {
        transitions: u64,
        refused: ?engine.Cause,
        live_cells: u64,
        live_words: u64,
        statistics: repr.Statistics,
        allocations: u64,
        heap: []const u64,
    };

    fn compare(case: SequenceRead, image: []const u8, update: ?SequenceUpdate) !void {
        const input = try std.mem.concat(a, u8, &.{
            case.items, &ops.bitsOf(case.index), case.replacement orelse &.{},
        });
        defer a.free(input);
        var reference = try base.Session.initImage(a, image, input, .{});
        defer reference.deinit();
        const outcome = try reference.run(null);
        var reader: data.wire.Reader = .{ .input = case.items };
        const failed = case.replacement != null and case.index >= try reader.natural();
        try std.testing.expect(if (failed) outcome == .failed else outcome == .completed);
        const expected = if (failed) outcome.failed else outcome.completed;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const trial: CellTrial = .{
            .arena = scratch.allocator(),
            .case = case,
            .image = image,
            .input = input,
            .output = try reference.bytes(&expected),
            .transitions = reference.transitions,
            .failed = failed,
        };
        const admitted = try data.program_image.Admitted.decode(a, image);
        defer admitted.deinit();
        const code = try lower.compile(a, admitted, .{});
        defer code.deinit();
        const generic_ops = try @import("fuzz.zig").genericOps(a, code.image.ops);
        defer a.free(generic_ops);
        if (update) |site| {
            const ip = code.image.blocks[1].ip;
            try site.checkDispatch(code.image.ops[ip], generic_ops[ip]);
        }
        var generic = code.*;
        generic.image.ops = generic_ops;
        var charge: u64 = 0;
        for (code.image.blocks) |block| charge += block.charge;
        const full = try trial.run(code, null, charge);
        try std.testing.expect(full.refused == null);
        const last = code.image.blocks[code.image.blocks.len - 1];
        const reached = charge - @intFromBool(last.charge == 1);
        for (0..@intCast(charge + 1)) |fuel|
            try trial.budget(code, &generic, full.allocations, fuel, .{ reached, charge });
        if (!failed) try std.testing.expectEqual(trial.transitions, charge);
    }

    fn budget(
        trial: CellTrial,
        code: *const lower.Compiled,
        generic: *const lower.Compiled,
        allocations: u64,
        fuel: u64,
        bounds: struct { u64, u64 },
    ) !void {
        const reached, const charge = bounds;
        for (0..@intCast(allocations + 1)) |index| {
            const cut: ?usize = if (index == allocations) null else index;
            const actual = try trial.run(code, cut, fuel);
            try std.testing.expectEqualDeep(actual, try trial.run(generic, cut, fuel));
            if (cut != null and fuel >= reached)
                try std.testing.expectEqual(engine.Cause.allocation, actual.refused.?);
            if (fuel == charge) {
                const cause: ?engine.Cause = if (cut != null) .allocation else null;
                try std.testing.expectEqual(cause, actual.refused);
            }
        }
    }

    fn run(trial: CellTrial, code: *const lower.Compiled, cut: ?usize, fuel: u64) !Result {
        var heap: repr.Heap = .{ .backing = a };
        defer heap.deinit();
        var machine = try engine.Engine.init(a, code, &heap, .{});
        defer machine.deinit();
        try trial.case.start(&machine);
        const before = heap.statistics.allocations;
        if (cut) |index| heap.refuse_allocation = before + index;
        var memory: SequenceHeap = .{ .arena = trial.arena };
        const result = try repr.decide(.segment, engine.Engine.runHard, .{ &machine, fuel });
        switch (result) {
            .refused => |cause| {
                var base_prefix = try base.Session.initImage(a, trial.image, trial.input, .{});
                defer base_prefix.deinit();
                try refusal.check(a, &machine, &base_prefix, cause, 0, fuel);
                try memory.capture(&machine, &base_prefix, null);
            },
            .done => |outcome| {
                try std.testing.expect(if (trial.failed)
                    outcome == .failed
                else
                    outcome == .completed);
                const value = if (trial.failed) outcome.failed else outcome.completed;
                try std.testing.expectEqual(trial.transitions, machine.transitions);
                try checkBytes(code, value, trial.output);
                try memory.capture(&machine, null, value);
                if (trial.failed and !trial.case.empty_cell) {
                    var prefix = try base.Session.initImage(a, trial.image, trial.input, .{});
                    defer prefix.deinit();
                    try std.testing.expect(try prefix.run(machine.transitions - 1) == .progressed);
                    const fault = try refusal.Point.read(&prefix);
                    const ip = code.image.blocks[fault.block].ip + fault.position;
                    try std.testing.expectEqual(ip, machine.failed_at);
                    try memory.capture(&machine, &prefix, null);
                }
                machine.values.release(value);
                if (!trial.failed) try std.testing.expectEqual(0, heap.live_cells);
            },
        }
        return .{
            .refused = if (result == .refused) result.refused else null,
            .transitions = machine.transitions,
            .live_cells = heap.live_cells,
            .live_words = heap.live_words,
            .statistics = heap.statistics,
            .allocations = heap.statistics.allocations - before,
            .heap = memory.words.items,
        };
    }

    fn checkBytes(code: *const lower.Compiled, value: repr.Native, expected: []const u8) !void {
        var encoder: codec.Encoder = .{ .catalog = &code.catalog, .allocator = a };
        defer encoder.deinit();
        const actual = try encoder.encodeAlloc(value.schema, value.word, a);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
};

test "generic and classified sequence pops agree with base at every result cell and block budget" {
    for ([_]SequenceRead{
        .{ .element = .plain, .items = &.{ 2, 65, 66 }, .index = 0 },
        .{ .element = .counted, .items = &.{ 2, 1, 65, 1, 66 }, .index = 0 },
        .{ .element = .counted, .items = &.{0}, .index = 0 },
        .{ .element = .repeated, .items = &.{3}, .index = 0 },
    }) |case| for ([_]data.program.Opcode{ .sequence_pop, .sequence_pop_last }) |opcode| {
        for ([_]bool{ false, true }) |kept| {
            const pop: corpus.Pop = .{ .element = case.element, .opcode = opcode, .kept = kept };
            const image = try corpus.popImage(a, pop);
            defer a.free(image);
            try CellTrial.compare(case, image, null);
        }
    };
}

const SequenceUpdate = struct {
    const Ownership = enum { unique, shared, borrowed };
    const ir = data.activation;

    element: SequenceElement,
    opcode: data.program.Opcode,
    ownership: Ownership,

    fn checkDispatch(case: SequenceUpdate, op: kci.Op, generic: kci.Op) !void {
        const code = kci.fromOpcode(case.opcode).?;
        try std.testing.expectEqual(code, op.code);
        try std.testing.expectEqual(code, generic.code);
        try std.testing.expectEqual(kci.Class.generic, generic.class);
        try std.testing.expectEqual(kci.handler(code, .generic), generic.handler);
        if (case.ownership == .borrowed or code == .sequence_pop_last) {
            try std.testing.expectEqual(generic.class, op.class);
            try std.testing.expectEqual(generic.handler, op.handler);
            return;
        }
        try std.testing.expect(op.handler != generic.handler);
        try std.testing.expect(op.class != .generic);
        try std.testing.expectEqual(kci.handler(code, op.class), op.handler);
        if (code == .sequence_set) {
            const expected: kci.Class = if (case.element == .plain) .plain else .counted;
            try std.testing.expectEqual(expected, op.class);
        } else try std.testing.expectEqual(kci.Class.owned, op.class);
    }

    fn image(case: SequenceUpdate) ![]u8 {
        const set = case.opcode == .sequence_set;
        const result: u64 = switch (case.opcode) {
            .sequence_set => 2,
            .sequence_pop => 6,
            .sequence_pop_last => 7,
            else => unreachable,
        };
        const keep = case.ownership != .unique;
        const original: u64 = if (case.ownership == .shared) 3 else 0;
        const pair: []const u64 = if (set) &.{ result, 2, 1 } else &.{ result, 2 };
        const first = [_]ir.Instruction{.{ .opcode = .move, .destination = 3, .operands = &.{0} }};
        const operations = [_]ir.Instruction{
            .{
                .opcode = case.opcode,
                .destination = 4,
                .operands = if (set) &.{ 0, 1, 2 } else &.{0},
                .failures = if (set) &.{.{ .kind = .invalid_index, .value = 0 }} else &.{},
            },
            .{ .opcode = .move, .destination = 6, .operands = &.{1} },
            .{
                .opcode = .product,
                .destination = 5,
                .operands = if (set) &.{ 4, original, 2 } else &.{ 4, original },
            },
        };
        const output: u64 = if (keep) 8 else result;
        const program: ir.Program = .{
            .roots = .{ .entry = 0, .result = output, .failure = 3 },
            .schemas = &.{
                .unit,                  case.element.shape(),       .{ .seq = 1 },
                .u64,                   .{ .sum = &.{ 0, 1 } },     .{ .product = &.{ 1, 2 } },
                .{ .sum = &.{ 0, 5 } }, .{ .product = &.{ 2, 4 } }, .{ .product = pair },
            },
            .effects = &.{},
            .constants = &.{.{ .schema = 3, .bytes = &ops.bitsOf(97) }},
            .functions = &.{.{
                .entry = 0,
                .inputs = if (set) &.{ 0, 1, 2 } else &.{ 0, 1 },
                .layout = .{ .slots = &.{ 2, 3, 1, 2, result, 8, 3 } },
                .result = output,
            }},
            .blocks = &.{ .{
                .function = 0,
                .instructions = if (case.ownership == .shared) &first else &.{},
                .terminator = .{ .jump = .{ .block = 1 } },
            }, .{
                .function = 0,
                .instructions = if (keep) &operations else operations[0..2],
                .terminator = .{ .jump = .{ .block = 2 } },
            }, .{
                .function = 0,
                .instructions = &.{},
                .terminator = .{ .return_value = if (keep) 5 else 4 },
            } },
        };
        return data.program_image.encodeAlloc(a, .unhinted(program));
    }
};

test "pop and pop last preserve unique, shared and borrowed sequence contents at every cut" {
    var long = [_]u8{ 0x81, 1 } ++ @as([129]u8, @splat(0));
    var blobs = [_]u8{ 0x81, 1 } ++ @as([258]u8, @splat(1));
    for (long[2..], 0..) |*item, i| {
        item.* = @intCast(i);
        blobs[3 + 2 * i] = item.*;
    }
    for ([_]SequenceRead{
        .{ .element = .plain, .items = &.{0}, .index = 0 },
        .{ .element = .plain, .items = &.{0}, .index = 0, .empty_cell = true },
        .{ .element = .plain, .items = &.{ 1, 9 }, .index = 0 },
        .{ .element = .plain, .items = &long, .index = 0 },
        .{ .element = .counted, .items = &.{0}, .index = 0 },
        .{ .element = .counted, .items = &.{0}, .index = 0, .empty_cell = true },
        .{ .element = .counted, .items = &.{ 1, 1, 'a' }, .index = 0 },
        .{ .element = .counted, .items = &blobs, .index = 0 },
    }) |case| for (std.enums.values(SequenceUpdate.Ownership)) |ownership| {
        for ([_]data.program.Opcode{ .sequence_pop, .sequence_pop_last }) |opcode| {
            const update: SequenceUpdate = .{
                .element = case.element,
                .ownership = ownership,
                .opcode = opcode,
            };
            const image = try update.image();
            defer a.free(image);
            try CellTrial.compare(case, image, update);
        }
    };
}

test "sequence set agrees at allocation, fuel and index boundaries while preserving aliases" {
    for ([_]SequenceElement{ .plain, .counted }) |element| {
        const counted = element == .counted;
        const items: []const u8 = if (counted)
            &.{ 3, 1, 'a', 1, 'b', 1, 'c' }
        else
            &.{ 3, 7, 8, 9 };
        const replacement: []const u8 = if (counted) &.{ 1, 'z' } else &.{42};
        for (std.enums.values(SequenceUpdate.Ownership)) |ownership| {
            const update: SequenceUpdate = .{
                .element = element,
                .ownership = ownership,
                .opcode = .sequence_set,
            };
            const image = try update.image();
            defer a.free(image);
            var case: SequenceRead = .{
                .element = element,
                .items = &.{0},
                .index = 0,
                .replacement = replacement,
            };
            try CellTrial.compare(case, image, update);
            case.empty_cell = true;
            try CellTrial.compare(case, image, update);
            case.empty_cell = false;
            case.items = items;
            for ([_]u64{ 0, 2, 3, std.math.maxInt(u64) }) |index| {
                case.index = index;
                try CellTrial.compare(case, image, update);
            }
            case.replacement = if (counted) &.{ 1, 'c' } else &.{9};
            case.alias_element = 2;
            for ([_]u64{ 0, 2 }) |index| {
                case.index = index;
                try CellTrial.compare(case, image, update);
            }
        }
    }
}

test "sequence reads and aggregate ownership agree with base and exhaust at each result cell" {
    for ([_]SequenceRead{
        .{ .element = .plain, .items = &.{ 2, 65, 66 }, .index = 1 },
        .{ .element = .plain, .items = &.{ 2, 65, 66 }, .index = 2 },
        .{ .element = .plain, .items = &.{0}, .index = 0 },
        .{ .element = .counted, .items = &.{ 2, 1, 65, 1, 66 }, .index = 1 },
        .{ .element = .counted, .items = &.{ 2, 1, 65, 1, 66 }, .index = std.math.maxInt(u64) },
        .{ .element = .counted, .items = &.{0}, .index = 0 },
        .{ .element = .repeated, .items = &.{3}, .index = 2 },
        .{ .element = .repeated, .items = &.{3}, .index = 3 },
    }) |case| {
        try case.compare();
        const image = try corpus.readImage(a, .{ .element = case.element, .split = true });
        defer a.free(image);
        try CellTrial.compare(case, image, null);
    }
}

const PairUse = enum {
    adjacent,
    dead_payload,
    twice,
    live_out,
    absent_tag,
    split,
    intervening,
    other_operand,
};

const PayloadCase = struct {
    read: SequenceRead,
    use: PairUse = .adjacent,

    fn image(case: PayloadCase) ![]u8 {
        const use = case.use;
        const ir = data.activation;
        const get: ir.Instruction = .{
            .opcode = .sequence_get,
            .destination = 2,
            .operands = &.{ 0, 1 },
        };
        const payload: ir.Instruction = .{
            .opcode = .variant_payload,
            .destination = 3,
            .operands = if (use == .other_operand) &.{6} else &.{2},
            .immediate = @intFromBool(use != .absent_tag),
            .failures = &.{.{ .kind = .invalid_variant, .value = 0 }},
        };
        var buffer: [8]ir.Instruction = undefined;
        var code: std.ArrayList(ir.Instruction) = .initBuffer(&buffer);
        if (use == .other_operand) {
            var other = get;
            other.destination = 6;
            code.appendAssumeCapacity(other);
        }
        code.appendAssumeCapacity(get);
        if (use == .intervening) code.appendAssumeCapacity(.{
            .opcode = .move,
            .operands = &.{1},
            .destination = 5,
        });
        const before_payload = code.items.len;
        code.appendAssumeCapacity(payload);
        const after_payload = code.items.len;
        const reused = use == .twice or use == .live_out;
        if (reused) {
            var again = payload;
            again.destination = 4;
            code.appendAssumeCapacity(again);
        }
        const boundary = switch (use) {
            .split => before_payload,
            .live_out => after_payload,
            else => code.items.len,
        };
        code.appendAssumeCapacity(.{
            .opcode = .product,
            .destination = 7,
            .operands = switch (use) {
                .dead_payload => &.{ 1, 1 },
                .twice, .live_out => &.{ 3, 4 },
                else => &.{ 3, 3 },
            },
        });
        code.appendAssumeCapacity(.{ .opcode = .product, .operands = &.{7}, .destination = 8 });
        return case.encodeImage(code.items, boundary);
    }

    fn encodeImage(case: PayloadCase, code: []const data.activation.Instruction, cut: usize) ![]u8 {
        const element = case.read.element.shape();
        const result: data.program.Id = if (case.use == .absent_tag) 0 else 1;
        const member = if (case.use == .dead_payload) 3 else result;
        const literals = [_]data.program.Literal{
            .{ .schema = 3, .bytes = &.{ 97, 0, 0, 0, 0, 0, 0, 0 } },
            .{ .schema = 2, .bytes = &.{3} },
        };
        const program: data.activation.Program = .{
            .roots = .{ .entry = 0, .result = 6, .failure = 3 },
            .schemas = &.{
                .unit,
                element,
                .{ .seq = 1 },
                .u64,
                .{ .sum = &.{ 0, 1 } },
                .{ .product = &.{ member, member } },
                .{ .product = &.{5} },
            },
            .effects = &.{},
            .constants = if (case.read.element == .repeated) &literals else literals[0..1],
            .functions = &.{.{
                .entry = 0,
                .inputs = &.{ 0, 1 },
                .layout = .{ .slots = &.{ 2, 3, 4, result, result, 3, 4, 5, 6 } },
                .result = 6,
            }},
            .blocks = &.{
                .{
                    .function = 0,
                    .instructions = code[0..cut],
                    .terminator = .{ .jump = .{ .block = 1 } },
                },
                .{
                    .function = 0,
                    .instructions = code[cut..],
                    .terminator = .{ .return_value = 8 },
                },
            },
        };
        return data.program_image.encodeAlloc(a, .unhinted(program));
    }

    fn compare(case: PayloadCase) !void {
        const bytes = try case.image();
        defer a.free(bytes);
        const admitted = try data.program_image.Admitted.decode(a, bytes);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        const fused = case.use == .adjacent or case.use == .dead_payload;
        const plain = case.read.element == .plain;
        const class: kci.Class = if (fused)
            (if (plain) .payload_plain else .payload_counted)
        else if (plain) .plain else .counted;
        for (compiled.image.ops) |op| {
            if (op.code == .sequence_get) try std.testing.expectEqual(class, op.class);
            if (op.code == .variant_payload and case.use == .dead_payload)
                try std.testing.expect(op.dead);
        }
        const encoded_index = ops.bitsOf(case.read.index);
        const input = try std.mem.concat(a, u8, &.{ case.read.items, &encoded_index });
        defer a.free(input);
        var reference = try base.Session.initImage(a, bytes, input, .{});
        defer reference.deinit();
        const observation = try reference.run(null);
        const failed = observation == .failed;
        const result = if (failed) &observation.failed else &observation.completed;
        const expected = try reference.bytes(result);
        const entry = compiled.program.blocks[0].instructions.len + 1;
        const full = entry + compiled.program.blocks[1].instructions.len + 1;
        if (case.read.element == .counted and !failed and
            (case.use == .adjacent or case.use == .intervening))
            try case.cellCuts(compiled, bytes, input, expected, entry);
        const options: u64 = if (fused) 0 else if (case.use == .other_operand) 2 else 1;
        const allocations = options + @as(u64, if (failed) 0 else 2);
        const words: u64 = if (fused and failed) 0 else std.math.maxInt(u64);
        for (0..full + 1) |fuel| for ([_]bool{ false, true }) |hard| {
            const transitions = if (fuel < entry) 0 else if (hard and fuel < full)
                @min(reference.transitions, entry)
            else
                reference.transitions;
            const limit: ?engine.Cause = if (transitions < reference.transitions) .fuel else null;
            try case.run(compiled, .{ .fuel = fuel, .hard = hard, .words = words }, .{
                .transitions = transitions,
                .refusal = limit,
                .failed = failed,
                .bytes = expected,
                .allocations = if (limit == null) allocations else null,
            });
        };
    }

    fn cellCuts(
        case: PayloadCase,
        code: *const lower.Compiled,
        bytes: []const u8,
        input: []const u8,
        expected: []const u8,
        entry: usize,
    ) !void {
        const option = case.use == .intervening;
        const full = entry + 3;
        for (0..6) |words| {
            const cell = if (option and words < 2) 0 else if (words < 3)
                entry
            else if (words < 5) entry + 1 else full;
            if (cell < full) try std.testing.expectEqual(
                cell,
                try SequenceRead.baseRefusal(bytes, input, cell),
            );
            for (0..full + 1) |fuel| for ([_]bool{ false, true }) |hard| {
                const block = if (fuel < entry) 0 else if (hard and fuel < full) entry else full;
                const cut = @min(block, cell);
                const cause: ?engine.Cause = if (cut == full) null else if (block <= cell)
                    .fuel
                else
                    .allocation;
                const products: u64 = @as(u64, @intFromBool(cut > entry)) +
                    @intFromBool(cut == full);
                try case.run(code, .{ .fuel = fuel, .hard = hard, .words = words }, .{
                    .transitions = cut,
                    .refusal = cause,
                    .bytes = expected,
                    .allocations = products + @intFromBool(option and cut > 0),
                    .element_rc = if (cut == 0) 1 else if (cut == entry) 2 else 3,
                });
            };
        }
    }

    const Grant = struct {
        fuel: u64 = std.math.maxInt(u64),
        hard: bool = false,
        words: u64 = std.math.maxInt(u64),
    };

    const Expected = struct {
        transitions: u64,
        refusal: ?engine.Cause = null,
        failed: bool = false,
        bytes: []const u8 = &.{},
        allocations: ?u64 = null,
        element_rc: ?u32 = null,
    };

    fn run(case: PayloadCase, code: *const lower.Compiled, grant: Grant, expected: Expected) !void {
        var heap: repr.Heap = .{ .backing = a };
        defer heap.deinit();
        var machine = try engine.Engine.init(a, code, &heap, .{});
        defer machine.deinit();
        var decoder: codec.Codec = .{ .catalog = &code.catalog, .heap = &heap };
        defer decoder.deinit();
        const sequence = if (case.read.element == .repeated)
            machine.values.literal(1)
        else
            try decoder.decode(2, case.read.items);
        try std.testing.expectEqual(case.read.element == .repeated, repr.repeated(sequence));
        try machine.start(code.image.entry, &.{
            .{ .word = sequence, .schema = 2, .owned = expected.element_rc == null },
            .{ .word = case.read.index, .schema = 3 },
        });
        heap.limit_words = heap.live_words +| grant.words;
        const before = heap.statistics.allocations;
        const args = .{ &machine, grant.fuel };
        const actual = if (grant.hard)
            try repr.decide(.segment, engine.Engine.runHard, args)
        else
            try repr.decide(.segment, engine.Engine.run, args);
        try std.testing.expectEqual(expected.transitions, machine.transitions);
        if (expected.allocations) |value|
            try std.testing.expectEqual(value, heap.statistics.allocations - before);
        if (expected.element_rc) |rc| {
            const element = repr.borrowedElement(sequence, case.read.index);
            try std.testing.expectEqual(rc, repr.header(element).rc);
            heap.drop(&code.catalog, 2, sequence);
        }
        if (expected.refusal) |cause| return std.testing.expectEqual(cause, actual.refused);
        try std.testing.expectEqual(expected.failed, actual.done == .failed);
        const value = if (expected.failed) actual.done.failed else actual.done.completed;
        var encoder: codec.Encoder = .{ .catalog = &code.catalog, .allocator = a };
        defer encoder.deinit();
        const encoded = try encoder.encodeAlloc(value.schema, value.word, a);
        defer a.free(encoded);
        try std.testing.expectEqualSlices(u8, expected.bytes, encoded);
        machine.values.release(value);
        if (!expected.failed) try std.testing.expectEqual(0, heap.live_cells);
    }
};

test "a refusal observer rejects a plain list shortened in place under unchanged counts" {
    const read: SequenceRead = .{ .element = .plain, .items = &.{ 2, 7, 9 }, .index = 1 };
    const bytes = try (PayloadCase{ .read = read }).image();
    defer a.free(bytes);
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    const code = try lower.compile(a, admitted, .{});
    defer code.deinit();
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(a, code, &heap, .{});
    defer machine.deinit();
    var decoder: codec.Codec = .{ .catalog = &code.catalog, .heap = &heap };
    defer decoder.deinit();
    const sequence = try decoder.decode(2, read.items);
    try machine.start(code.image.entry, &.{
        .{ .word = sequence, .schema = 2, .owned = true },
        .{ .word = read.index, .schema = 3 },
    });
    const cut = try repr.decide(.segment, engine.Engine.runHard, .{ &machine, 0 });
    try std.testing.expectEqual(engine.Cause.fuel, cut.refused);
    var observer = @import("refusal_check.zig").Observer.init(a);
    defer observer.deinit();
    observer.before(&machine, machine.ip);
    try observer.unchanged(&machine);
    repr.header(sequence).len -= 1;
    try std.testing.expectError(error.Mismatch, observer.unchanged(&machine));
    repr.header(sequence).len += 1;
    try observer.unchanged(&machine);
    machine.discardCut();
    try std.testing.expectEqual(0, heap.live_cells);
}

test "fused, forced-generic and base sessions agree through bounded runs across quanta and heaps" {
    const reads = [_]SequenceRead{
        .{ .element = .counted, .items = &.{ 2, 1, 65, 1, 66 }, .index = 1 },
        .{ .element = .plain, .items = &.{ 2, 7, 9 }, .index = 1 },
        .{ .element = .plain, .items = &.{0}, .index = 0 },
        .{ .element = .counted, .items = &.{0}, .index = 0 },
    };
    for (reads) |read| {
        const bytes = try (PayloadCase{ .read = read }).image();
        defer a.free(bytes);
        const index = ops.bitsOf(read.index);
        const input = try std.mem.concat(a, u8, &.{ read.items, &index });
        defer a.free(input);
        var prepared = try base.Prepared.init(a, bytes);
        defer prepared.deinit();
        const admitted = try prepared.admitted();
        const fused = try Code.createImage(a, admitted);
        defer fused.release();
        const generic = try Code.createImage(a, admitted);
        defer generic.release();
        const generic_ops = try fuzz.genericOps(a, generic.main.image.ops);
        defer a.free(generic_ops);
        const lowered_ops = generic.main.image.ops;
        generic.main.image.ops = generic_ops;
        defer generic.main.image.ops = lowered_ops;
        var classes: [2]usize = @splat(0);
        for (fused.main.image.ops, generic_ops) |left, right| {
            classes[0] += @intFromBool(kci.instructionWidth(left.handler) == 2);
            classes[1] += @intFromBool(right.class != .generic);
        }
        try std.testing.expectEqual([2]usize{ 1, 0 }, classes);
        const row: SessionRow = .{ .prepared = &prepared, .input = input };
        for ([_]u64{ 1, 2, 3, 5, 64 }) |quantum| {
            for ([_]u64{ 0, 1, 2, 3, 4, 6, 8, 1 << 27 }) |words| {
                try row.compare(.{ fused, generic }, quantum, words);
            }
        }
    }
}

const SessionRow = struct {
    prepared: *base.Prepared,
    input: []const u8,

    fn compare(row: SessionRow, codes: [2]*Code, quantum: u64, words: u64) !void {
        const admitted = try row.prepared.admitted();
        const effects: profile.Bridge = .{ .effects = admitted.program().effects };
        var reference = try base.Session.start(a, row.prepared, row.input, effects);
        defer reference.deinit();
        var limits: sessions.Limits = .{};
        limits.heap_words = words;
        var fused = try sessions.Session.start(
            a,
            codes[0],
            row.prepared,
            row.input,
            effects,
            false,
            limits,
            .compiled,
        );
        defer fused.deinit();
        var generic = try sessions.Session.start(
            a,
            codes[1],
            row.prepared,
            row.input,
            effects,
            false,
            limits,
            .compiled,
        );
        defer generic.deinit();
        for (0..64) |_| {
            const expected = try reference.run(quantum);
            try agree(&reference, expected, &fused, try fused.runBounded(quantum));
            try agree(&reference, expected, &generic, try generic.runBounded(quantum));
            if (expected != .progressed) return;
        }
        return error.UnexpectedEnd;
    }

    fn agree(
        reference: *base.Session,
        expected: base.Observation,
        candidate: *sessions.Session,
        actual: base.Observation,
    ) !void {
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
        try std.testing.expectEqual(reference.transitions, candidate.transitions);
        const values: [2]data.graph.Value = switch (expected) {
            .completed => |value| .{ value, actual.completed },
            .failed => |value| .{ value, actual.failed },
            .progressed => {
                const left = try reference.checkpoint(a);
                defer a.free(left);
                const right = try candidate.checkpoint(a);
                defer a.free(right);
                return std.testing.expectEqualSlices(u8, left, right);
            },
            .requested, .yielded => return error.UnexpectedObservation,
        };
        try std.testing.expectEqualSlices(
            u8,
            try reference.bytes(&values[0]),
            try candidate.bytes(&values[1]),
        );
    }
};

test "sequence payload selection agrees with base across eligibility and fuel boundaries" {
    const counted: SequenceRead = .{
        .element = .counted,
        .items = &.{ 2, 1, 65, 1, 66 },
        .index = 1,
    };
    for (std.enums.values(PairUse)) |use| {
        try (PayloadCase{ .read = counted, .use = use }).compare();
    }
    try (PayloadCase{
        .read = .{ .element = .counted, .items = &.{0}, .index = 0 },
        .use = .absent_tag,
    }).compare();
    for ([_]SequenceRead{
        .{ .element = .plain, .items = &.{ 1, 17 }, .index = 0 },
        .{ .element = .plain, .items = &.{0}, .index = 0 },
        .{ .element = .counted, .items = &.{ 1, 1, 65 }, .index = std.math.maxInt(u64) },
        .{ .element = .repeated, .items = &.{3}, .index = 2 },
    }) |read| try (PayloadCase{ .read = read }).compare();
}
