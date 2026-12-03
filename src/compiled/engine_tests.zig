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

const SequenceElement = enum {
    plain,
    counted,
    repeated,

    fn image(element: SequenceElement) ![]u8 {
        const shape: data.program.Schema = switch (element) {
            .plain => .u8,
            .counted => .bytes,
            .repeated => .{ .product = &.{0} },
        };
        const program: data.activation.Program = .{
            .roots = .{ .entry = 0, .result = 6, .failure = 0 },
            .schemas = &.{
                .unit,
                shape,
                .{ .seq = 1 },
                .u64,
                .{ .sum = &.{ 0, 1 } },
                .{ .sum = &.{ 3, 4 } },
                .{ .product = &.{ 2, 4, 4, 5, 5, 3 } },
            },
            .constants = if (element == .repeated) &.{.{ .schema = 2, .bytes = &.{3} }} else &.{},
            .effects = &.{},
            .functions = &.{.{
                .entry = 0,
                .inputs = &.{ 0, 1 },
                .layout = .{ .slots = &.{ 2, 3, 3, 4, 5, 5, 6 } },
                .result = 6,
            }},
            .blocks = &.{.{
                .function = 0,
                .instructions = &.{
                    .{ .opcode = .sequence_length, .destination = 2, .operands = &.{0} },
                    .{ .opcode = .sequence_get, .destination = 3, .operands = &.{ 0, 1 } },
                    .{ .opcode = .variant, .destination = 4, .operands = &.{3}, .immediate = 1 },
                    .{ .opcode = .variant, .destination = 5, .operands = &.{2} },
                    .{ .opcode = .product, .destination = 6, .operands = &.{ 0, 3, 3, 4, 5, 2 } },
                },
                .terminator = .{ .return_value = 6 },
            }},
        };
        return data.program_image.encodeAlloc(a, .unhinted(program));
    }
};

const SequenceRead = struct {
    element: SequenceElement,
    items: []const u8,
    index: u64,

    fn compare(case: SequenceRead) !void {
        const image = try case.element.image();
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
    }) |case| try case.compare();
}
