const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const p = data.program;
const ir = data.activation;
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const lower = @import("lower.zig");
const engine = @import("engine.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const lockstep = @import("lockstep.zig");
const core = @import("../semantic/session.zig");
const direct = @import("../direct/session.zig");
const projection = @import("../semantic/projection.zig");
const machines = @import("../semantic/machine.zig");
const steps = @import("../semantic/step.zig");
const Author = @import("../semantic/author.zig").Author;
const cases = @import("typing_cases.zig");
const a = std.testing.allocator;

const fuel = 1 << 20;
const cut_max = 64;
const catalog = cases.catalog;
const Typing = cases.Typing;
const Enumeration = cases.Enumeration;

const blob_samples = [_][]const u8{
    "",
    "a",
    "\xff",
    "ab",
    "abc",
    "\xc3\xa9",
    "\xc3",
    "a\xc3\xa9\xe2\x82\xac",
    "\xf0\x9d\x84\x9ez",
};

fn words(shape: p.Schema) []const u64 {
    return switch (shape) {
        .i8, .u8 => &.{ 0, 1, 0x7f, 0x80, 0xff },
        .i16, .u16 => &.{ 0, 1, 0x7fff, 0x8000, 0xffff },
        .i32, .u32 => &.{ 0, 1, 0xd800, 0x10ffff, 0x110000, 0x7fffffff, 0x80000000, 0xffffffff },
        .i64 => &.{ 0, 1, std.math.maxInt(i64), @as(u64, 1) << 63, std.math.maxInt(u64) },
        else => &.{ 0, 1, 2, 3, 5, 1 << 32, std.math.maxInt(u64) },
    };
}

fn blobAt(shape: p.Schema, index: usize) []const u8 {
    var seen: usize = 0;
    const wanted = index % sampleCount(shape);
    for (blob_samples) |bytes| {
        if (!cases.blobAdmits(shape, bytes)) continue;
        if (seen == wanted) return bytes;
        seen += 1;
    }
    unreachable;
}

fn sampleCount(shape: p.Schema) usize {
    return switch (shape) {
        .unit => 1,
        .boolean => 2,
        .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => words(shape).len,
        .bytes, .text, .bounded_bytes, .bounded_text => blk: {
            var count: usize = 0;
            for (blob_samples) |bytes| count += @intFromBool(cases.blobAdmits(shape, bytes));
            break :blk count;
        },
        .enumeration => |members| members.len,
        .sum => |children| children.len * 2,
        .array => |array| if (array.length == 0) 1 else 3,
        else => 3,
    };
}

const Pending = struct { schema: p.Id, index: usize };

fn sample(out: *std.ArrayList(u8), schema: p.Id, index: usize) !void {
    var pending: std.ArrayList(Pending) = .empty;
    defer pending.deinit(a);
    try pending.append(a, .{ .schema = schema, .index = index });
    while (pending.pop()) |next| try emit(out, &pending, next);
}

fn emit(out: *std.ArrayList(u8), pending: *std.ArrayList(Pending), next: Pending) !void {
    const shape = catalog[@intCast(next.schema)];
    const index = next.index;
    switch (shape) {
        .unit => {},
        .boolean => try out.append(a, @intCast(index % 2)),
        .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => {
            const width = data.scalar.width(shape).?;
            const choices = words(shape);
            const bytes = std.mem.toBytes(choices[index % choices.len]);
            try out.appendSlice(a, bytes[0..width]);
        },
        .bytes, .text, .bounded_bytes, .bounded_text => {
            const bytes = blobAt(shape, index);
            try cases.natural(a, out, bytes.len);
            try out.appendSlice(a, bytes);
        },
        .enumeration => |members| {
            try out.appendSlice(a, &std.mem.toBytes(members[index % members.len]));
        },
        .product => |children| {
            var position = children.len;
            while (position != 0) {
                position -= 1;
                try pending.append(a, .{ .schema = children[position], .index = index });
            }
        },
        .sum => |children| {
            const tag = index % children.len;
            try cases.natural(a, out, tag);
            try pending.append(a, .{ .schema = children[tag], .index = index / children.len });
        },
        .seq, .vector, .array => try elements(out, pending, shape, index),
        .internal => unreachable,
    }
}

fn elements(
    out: *std.ArrayList(u8),
    pending: *std.ArrayList(Pending),
    shape: p.Schema,
    index: usize,
) !void {
    const element, const count = switch (shape) {
        .seq => |item| .{ item, index % 3 },
        .vector => |vector| .{ vector.element, index % (@min(vector.maximum, 2) + 1) },
        .array => |array| .{ array.element, array.length },
        else => unreachable,
    };
    if (shape != .array) try cases.natural(a, out, count);
    var position = count;
    while (position != 0) {
        position -= 1;
        try pending.append(a, .{ .schema = element, .index = index * 3 + position });
    }
}

const Exit = struct {
    kind: enum { completed, failed, refused, exhausted },
    work: u64,
    digest: [32]u8,
    failure: ?anyerror = null,

    fn of(kind: @FieldType(Exit, "kind"), bytes: []const u8, work: u64) Exit {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
        return .{ .kind = kind, .work = work, .digest = digest };
    }

    fn refused(err: anyerror) Exit {
        var result = of(.refused, @errorName(err), 0);
        result.failure = err;
        return result;
    }

    fn same(self: Exit, other: Exit) bool {
        return self.kind == other.kind and std.mem.eql(u8, &self.digest, &other.digest);
    }
};

fn baseExit(
    prepared: *const base.Prepared,
    arguments: []const u8,
    copy: ?*std.ArrayList(u8),
) Exit {
    var session = base.Session.start(a, prepared, arguments, .{}) catch |err|
        return .refused(err);
    defer session.deinit();
    const observation = session.run(null) catch |err| return .refused(err);
    const kind: @FieldType(Exit, "kind"), const value = switch (observation) {
        .completed => |value| .{ .completed, value },
        .failed => |value| .{ .failed, value },
        else => return .refused(error.UnexpectedObservation),
    };
    const bytes = session.bytes(&value) catch |err| return .refused(err);
    if (copy) |out| out.appendSlice(a, bytes) catch |err| return .refused(err);
    return .of(kind, bytes, session.transitions);
}

fn decodeArguments(
    compiled: *const lower.Compiled,
    heap: *repr.Heap,
    bytes: []const u8,
    out: []repr.Native,
) ![]repr.Native {
    const program = compiled.program;
    const entry = program.functions[@intCast(program.roots.entry)];
    if (entry.inputs.len > out.len) return error.LimitExceeded;
    var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = heap };
    defer decoder.deinit();
    var reader: data.wire.Reader = .{ .input = bytes };
    for (entry.inputs, out[0..entry.inputs.len]) |slot, *native| {
        const schema = entry.layout.slots[@intCast(slot)];
        native.* = .{ .word = try decoder.read(schema, &reader), .schema = schema };
    }
    try reader.finish();
    return out[0..entry.inputs.len];
}

const Faults = enum { leave_inputs, unchecked };

fn compiledExit(
    compiled: *const lower.Compiled,
    arguments: []const u8,
    copy: ?*std.ArrayList(u8),
    budget: u64,
    faults: Faults,
) Exit {
    var heap: repr.Heap = .{ .backing = a, .limit_words = 1 << 24 };
    defer heap.deinit();
    var machine = engine.Engine.init(a, compiled, &heap, .{
        .registers = 1 << 16,
        .frames = 1 << 10,
    }) catch |err| return .refused(err);
    defer machine.deinit();
    var inputs: [8]repr.Native = undefined;
    const decoded = repr.decide(.segment, decodeArguments, .{
        compiled,
        &heap,
        arguments,
        &inputs,
    }) catch |err| return .refused(err);
    if (decoded == .refused) return .refused(error.Refused);
    machine.start(compiled.image.entry, decoded.done) catch |err| return .refused(err);
    const run = repr.decide(.segment, engine.Engine.run, .{ &machine, budget }) catch |err|
        return .refused(err);
    if (run == .refused) {
        if (run.refused != .fuel) return .refused(error.Refused);
        machine.discardCut();
        if (heap.live_words != 0) return .refused(error.LiveWordsRemain);
        return .of(.exhausted, "", machine.transitions);
    }
    const kind: @FieldType(Exit, "kind"), const native = switch (run.done) {
        .completed => |native| .{ .completed, native },
        .failed => |native| .{ .failed, native },
        else => return .refused(error.UnexpectedObservation),
    };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    var encoder: codec.Encoder = .{ .catalog = &compiled.catalog, .allocator = a };
    defer encoder.deinit();
    encoder.encode(native.schema, native.word, &bytes) catch |err| return .refused(err);
    heap.drop(&compiled.catalog, native.schema, native.word);
    const balanced = switch (kind) {
        .completed => true,
        .failed => faults == .leave_inputs,
        else => unreachable,
    };
    if (balanced and kind == .failed) for (decoded.done) |input|
        heap.drop(&compiled.catalog, input.schema, input.word);
    if (balanced and heap.live_words != 0) return .refused(error.LiveWordsRemain);
    if (copy) |out| out.appendSlice(a, bytes.items) catch |err| return .refused(err);
    return .of(kind, bytes.items, machine.transitions);
}

const Guest = struct {
    reference: core.Prepared,
    compiled: core.Prepared,

    fn init(image: []const u8) !Guest {
        var reference = try core.Prepared.initRealization(a, image, .core);
        errdefer reference.deinit();
        var compiled = try reference.clone();
        errdefer compiled.deinit();
        try compiled.selectCompiled(a);
        return .{ .reference = reference, .compiled = compiled };
    }

    fn deinit(self: *Guest) void {
        self.compiled.deinit();
        self.reference.deinit();
    }

    fn exit(self: *const Guest, arguments: []const u8) Exit {
        var execution = lockstep.Triple.start(a, .{
            .reference = &self.reference,
            .compiled = &self.compiled,
        }, arguments) catch |err| return .refused(err);
        defer execution.deinit();
        const observation = execution.run(null) catch |err| return .refused(err);
        if (!execution.native().complete()) return .refused(error.CompiledLaneNotNative);
        const kind: @FieldType(Exit, "kind"), const value = switch (observation) {
            .completed => |value| .{ .completed, value },
            .failed => |value| .{ .failed, value },
            else => return .refused(error.UnexpectedObservation),
        };
        const bytes = execution.reference.bytes(&value) catch |err| return .refused(err);
        return .of(kind, bytes, execution.reference.transitions);
    }

    fn cuts(self: *const Guest, arguments: []const u8) !void {
        var execution = try lockstep.Triple.start(a, .{
            .reference = &self.reference,
            .compiled = &self.compiled,
        }, arguments);
        defer execution.deinit();
        for (0..cut_max) |_| switch (try execution.run(1)) {
            .completed, .failed => return,
            .progressed => {},
            else => return error.UnexpectedObservation,
        };
        return error.TestUnexpectedResult;
    }
};

const Output = struct { state: data.process_state.State, work: u64 };

const StepCore = struct {
    image: []u8,
    prepared: base.Prepared,
    admitted: *data.program_image.Admitted,
    compiled: *lower.Compiled,

    fn init() !StepCore {
        const image = try stepImage();
        errdefer a.free(image);
        var prepared = try base.Prepared.init(a, image);
        errdefer prepared.deinit();
        const admitted = try data.program_image.Admitted.decode(a, image);
        errdefer admitted.deinit();
        return .{
            .image = image,
            .prepared = prepared,
            .admitted = admitted,
            .compiled = try lower.compile(a, admitted, .{}),
        };
    }

    fn deinit(self: *StepCore) void {
        self.compiled.deinit();
        self.admitted.deinit();
        self.prepared.deinit();
        a.free(self.image);
    }

    fn stepImage() ![]u8 {
        var b = source.Builder.init(a);
        defer b.deinit();
        const e = try Author.init(&b);
        const machine = try machines.define(&b);
        const step = try steps.define(&b, machine);
        const output = try projection.schema(Output, &b);
        const entry = try b.declare(&.{ machine.program, machine.state }, output, &.{}, &.{});
        const hydrated = try b.variable(machine.schema);
        const advanced = try b.variable(step.result);
        const projected = try b.variable(machine.state);
        const result = try e.payload(try b.reference(advanced), 0);
        const body = try b.bind(projected, try e.call(machine.project, &.{result}), try b.pure(
            try e.tuple(output, &.{
                try b.reference(projected),
                try machine.field(e, result, .work),
            }),
        ));
        try b.define(entry, try b.bind(hydrated, try e.call(machine.hydrate, &.{
            try e.param(entry, 0), try e.param(entry, 1),
        }), try b.bind(advanced, try e.call(step.active, &.{try b.reference(hydrated)}), body)));
        var diagnostic: source.Diagnostic = .{};
        var lowered = try source.lowerObserved(a, b.module(entry, e.unit), .{
            .diagnostic = &diagnostic,
        });
        defer lowered.deinit();
        return lowered.encode(a);
    }

    fn expect(
        self: *const StepCore,
        guest: *const core.Prepared,
        admitted: *const data.program_image.Admitted,
        program: []const u8,
        arguments: []const u8,
    ) !void {
        var oracle = try direct.Session.start(a, guest, arguments);
        defer oracle.deinit();
        const before = try oracle.checkpoint(a);
        defer a.free(before);
        var decoded = try data.state_image.decodeGraph(a, before);
        defer decoded.deinit();
        const state = try projection.stateBytes(a, admitted, decoded.state);
        defer a.free(state);
        const input = try std.mem.concat(a, u8, &.{ program, state });
        defer a.free(input);
        var on_base: std.ArrayList(u8) = .empty;
        defer on_base.deinit(a);
        var on_compiled: std.ArrayList(u8) = .empty;
        defer on_compiled.deinit(a);
        const base_exit = baseExit(&self.prepared, input, &on_base);
        const compiled_exit = compiledExit(self.compiled, input, &on_compiled, fuel, .unchecked);
        try std.testing.expect(base_exit.kind == .completed and base_exit.same(compiled_exit) and
            base_exit.work == compiled_exit.work);
        try oracle.step();
        const expected = try oracle.checkpoint(a);
        defer a.free(expected);
        var result = try projection.decode(Output, a, on_base.items);
        defer result.deinit();
        try std.testing.expectEqual(@as(u64, 1), result.value.work);
        var canonical = try data.state_image.canonicalize(a, result.value.state);
        defer canonical.deinit();
        try data.state_admission.validateAdmitted(a, admitted, canonical.state);
        const actual = try data.state_image.emit(a, canonical.state);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
};

const exhaustive_max = 256;
const diagonal_max = 8;
const scattered = 8;

fn combinations(typing: *const Typing) usize {
    var product: usize = 1;
    for (typing.slots()) |schema| product *|= sampleCount(catalog[@intCast(schema)]);
    return product;
}

fn tupleCount(typing: *const Typing) usize {
    const all = combinations(typing);
    if (all <= exhaustive_max) return all;
    var widest: usize = 1;
    for (typing.slots()) |schema| widest = @max(widest, sampleCount(catalog[@intCast(schema)]));
    const diagonal: usize = @min(widest, diagonal_max);
    return diagonal + scattered;
}

fn encodeTuple(out: *std.ArrayList(u8), typing: *const Typing, tuple: usize) !void {
    var prng = std.Random.DefaultPrng.init(@as(u64, tuple) << 32 | typing.arity);
    const random = prng.random();
    const exhaustive = combinations(typing) <= exhaustive_max;
    const diagonal = !exhaustive and tuple < tupleCount(typing) - scattered;
    var rest = tuple;
    for (typing.slots(), 0..) |schema, position| {
        const count = sampleCount(catalog[@intCast(schema)]);
        const index = if (exhaustive) rest % count else if (diagonal)
            tuple + position
        else
            random.uintLessThan(usize, 64);
        rest /= count;
        try sample(out, schema, index);
    }
}

fn describe(subject: ?*const Typing, tuple: usize, lanes: []const Exit) void {
    if (subject) |typing| std.debug.print(
        "typing {s} result {d} operands {any} immediate {d} failures {any} tuple {d}\n",
        .{
            @tagName(typing.opcode), typing.result, typing.slots(), typing.immediate,
            typing.failures,         tuple,
        },
    ) else std.debug.print("fixture case {d}\n", .{tuple});
    for (lanes, [_][]const u8{ "base", "tier T", "guest lanes" }) |lane, name|
        std.debug.print("  {s}: {s} work {d} {?}\n", .{
            name,
            @tagName(lane.kind),
            lane.work,
            lane.failure,
        });
}

const Subject = struct {
    typing: ?*const Typing,
    image: []u8,
    admitted: *data.program_image.Admitted,
    prepared: base.Prepared,
    compiled: *lower.Compiled,
    guest: Guest,
    program: []u8,

    fn init(typing: *const Typing) !Subject {
        var built: cases.Image = .{};
        return initImage(typing, try built.encode(a, typing));
    }

    fn initImage(typing: ?*const Typing, image: []u8) !Subject {
        errdefer a.free(image);
        const admitted = try data.program_image.Admitted.decode(a, image);
        errdefer admitted.deinit();
        _ = try profile.check(admitted, .{});
        var prepared = try base.Prepared.init(a, image);
        errdefer prepared.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        errdefer compiled.deinit();
        var guest = try Guest.init(image);
        errdefer guest.deinit();
        return .{
            .typing = typing,
            .image = image,
            .admitted = admitted,
            .prepared = prepared,
            .compiled = compiled,
            .guest = guest,
            .program = try projection.plannedBytes(a, admitted),
        };
    }

    fn deinit(self: *Subject) void {
        a.free(self.program);
        self.guest.deinit();
        self.compiled.deinit();
        self.prepared.deinit();
        self.admitted.deinit();
        a.free(self.image);
    }

    fn check(self: *const Subject, step_core: *const StepCore, tuple: usize) !void {
        var arguments: std.ArrayList(u8) = .empty;
        defer arguments.deinit(a);
        try encodeTuple(&arguments, self.typing.?, tuple);
        _ = try self.agree(step_core, arguments.items, tuple);
    }

    fn agree(
        self: *const Subject,
        step_core: *const StepCore,
        arguments: []const u8,
        tuple: usize,
    ) !Exit {
        const lanes = [_]Exit{
            baseExit(&self.prepared, arguments, null),
            compiledExit(self.compiled, arguments, null, fuel, self.faults()),
            self.guest.exit(arguments),
        };
        const agreed = lanes[0].kind != .refused and lanes[0].work == lanes[1].work and
            lanes[0].same(lanes[1]) and lanes[0].same(lanes[2]);
        if (!agreed) describe(self.typing, tuple, &lanes);
        try std.testing.expect(agreed);
        step_core.expect(
            &self.guest.reference,
            self.admitted,
            self.program,
            arguments,
        ) catch |err| {
            describe(self.typing, tuple, &lanes);
            return err;
        };
        return lanes[0];
    }

    fn faults(self: *const Subject) Faults {
        return if (self.typing == null) .unchecked else .leave_inputs;
    }

    fn cuts(self: *const Subject, arguments: []const u8, complete: Exit) !void {
        var stepped = try base.Session.start(a, &self.prepared, arguments, .{});
        defer stepped.deinit();
        const stopped = for (0..cut_max) |_| switch (try stepped.run(1)) {
            .completed, .failed => break true,
            .progressed => {},
            else => return error.UnexpectedObservation,
        } else false;
        try std.testing.expect(stopped);
        try std.testing.expectEqual(complete.work, stepped.transitions);
        for (0..complete.work + 2) |budget| {
            const exit = compiledExit(self.compiled, arguments, null, budget, self.faults());
            if (exit.failure) |err| return err;
            const finished = exit.same(complete) and exit.work == complete.work;
            if (self.typing == null) {
                try std.testing.expect(exit.kind == .exhausted or finished);
            } else if (budget < complete.work) {
                try std.testing.expect(exit.kind == .exhausted);
            } else if (budget > complete.work) {
                try std.testing.expect(finished);
            } else try std.testing.expect(exit.kind == .exhausted or finished);
        }
        try self.guest.cuts(arguments);
    }
};

test "admitted one-instruction typings agree on base, tier T, direct and the core" {
    var enumeration: Enumeration = try .init(a);
    defer enumeration.deinit();
    try enumeration.run();
    for (std.meta.tags(p.Opcode)) |opcode| {
        if (!profile.permitsOpcode(opcode)) continue;
        if (enumeration.counts.get(opcode) == 0) std.debug.print(
            "no admitted typing for {s}\n",
            .{@tagName(opcode)},
        );
        try std.testing.expect(enumeration.counts.get(opcode) != 0);
    }
    var step_core = try StepCore.init();
    defer step_core.deinit();
    for (enumeration.typings.items) |*typing| {
        var subject = try Subject.init(typing);
        defer subject.deinit();
        for (0..tupleCount(typing)) |tuple| try subject.check(&step_core, tuple);
    }
}

const Integer = struct {
    schema: p.Id,
    width: usize,
    min: i128,
    max: i128,

    fn contains(self: Integer, value: i128) bool {
        return self.min <= value and value <= self.max;
    }
};

const integers = table: {
    var table: [8]Integer = undefined;
    for (.{ i8, i16, i32, i64, u8, u16, u32, u64 }, 0..) |T, index| {
        const schema = for (catalog, 0..) |shape, id| {
            if (std.meta.activeTag(shape) == @field(p.SchemaTag, @typeName(T))) break id;
        } else @compileError("missing integer schema");
        table[index] = .{
            .schema = schema,
            .width = @sizeOf(T),
            .min = std.math.minInt(T),
            .max = std.math.maxInt(T),
        };
    }
    break :table table;
};

test "all integer conversions agree at both type boundaries and every block budget" {
    for (integers) |from| for (integers) |to| try checkConversion(from, to);
}

fn checkConversion(from: Integer, to: Integer) !void {
    const fallible = !to.contains(from.min) or !to.contains(from.max);
    const typing: Typing = .{
        .opcode = .integer_convert,
        .operands = .{ from.schema, 0, 0, 0 },
        .arity = 1,
        .result = to.schema,
        .immediate = 0,
        .failures = if (fallible) &.{.arithmetic_overflow} else &.{},
    };
    var built: cases.Image = .{};
    const image = try built.encode(a, &typing);
    defer a.free(image);
    var prepared = try base.Prepared.init(a, image);
    defer prepared.deinit();
    const code = try lower.compile(a, try prepared.admitted(), .{});
    defer code.deinit();
    const op = code.image.ops[code.image.blocks[0].ip];
    const expected_class: @TypeOf(op.class) = switch (catalog[@intCast(from.schema)]) {
        .u8 => if (catalog[@intCast(to.schema)] == .u64) .u8_to_u64 else .generic,
        .u32 => if (catalog[@intCast(to.schema)] == .u64) .u32_to_u64 else .generic,
        .u64 => if (catalog[@intCast(to.schema)] == .u8) .u64_to_u8 else .generic,
        else => .generic,
    };
    try std.testing.expectEqual(.integer_convert, op.code);
    try std.testing.expectEqual(expected_class, op.class);
    const generic_ops = try @import("fuzz.zig").genericOps(a, code.image.ops);
    defer a.free(generic_ops);
    var generic = code.*;
    generic.image.ops = generic_ops;
    const values = [_]i128{
        from.min,   from.max, -1, 0, 1, to.min - 1, to.min, to.min + 1, to.max - 1, to.max,
        to.max + 1,
    };
    for (values, 0..) |value, index| {
        if (!from.contains(value) or std.mem.indexOfScalar(i128, values[0..index], value) != null)
            continue;
        var bytes: [16]u8 = undefined;
        std.mem.writeInt(i128, &bytes, value, .little);
        const args = bytes[0..from.width];
        const expected: Exit = if (to.contains(value))
            .of(.completed, bytes[0..to.width], 0)
        else
            .of(.failed, &.{@backingInt(p.Fault.arithmetic_overflow)}, 0);
        const reference = baseExit(&prepared, args, null);
        try std.testing.expect(reference.same(expected));
        for (0..code.image.blocks[0].charge + 2) |budget| {
            const actual = compiledExit(code, args, null, budget, .leave_inputs);
            const plain = compiledExit(&generic, args, null, budget, .leave_inputs);
            try std.testing.expectEqualDeep(plain, actual);
            if (budget < code.image.blocks[0].charge) {
                try std.testing.expectEqual(.exhausted, actual.kind);
                try std.testing.expectEqual(0, actual.work);
            } else try std.testing.expectEqualDeep(reference, actual);
        }
    }
}

const Crafted = struct {
    subject: *const Subject,
    step_core: *const StepCore,
    cases: usize = 0,

    pub fn case(self: *Crafted, arguments: []const u8, expected: cases.Outcome) !void {
        const exit = try self.subject.agree(self.step_core, arguments, self.cases);
        try self.subject.cuts(arguments, exit);
        self.cases += 1;
        const kind: @FieldType(Exit, "kind") = if (expected.failed) .failed else .completed;
        try std.testing.expect(exit.same(.of(kind, expected.bytes, 0)));
    }
};

fn kindIndex(shape: p.Schema) usize {
    return switch (shape) {
        .bytes => 0,
        .text => 1,
        .bounded_bytes => 2,
        .bounded_text => 3,
        .array => 4,
        else => unreachable,
    };
}

fn previouslyAdmitted(origin: p.Schema, target: p.Schema) bool {
    const text = [_]bool{ false, true, false, true, false };
    const bytes = [_]bool{ true, false, true, false, false };
    const s = kindIndex(origin);
    const t = kindIndex(target);
    return text[s] == text[t] and bytes[s] == bytes[t] and s != 4 and t != 4;
}

test "blob_span and blob_slice typings agree on crafted inputs, Horos fault order and every cut" {
    var enumeration: Enumeration = try .init(a);
    defer enumeration.deinit();
    try enumeration.run();
    var pairs: [5][5]bool = @splat(@splat(false));
    var step_core = try StepCore.init();
    defer step_core.deinit();
    var count: usize = 0;
    for (enumeration.typings.items) |*typing| {
        if (typing.opcode != .blob_slice and typing.opcode != .blob_span) continue;
        var subject = try Subject.init(typing);
        defer subject.deinit();
        var visitor: Crafted = .{ .subject = &subject, .step_core = &step_core };
        var crafted: cases.Crafted(*Crafted) = .{
            .allocator = a,
            .typing = typing,
            .visitor = &visitor,
        };
        defer crafted.deinit();
        if (typing.opcode == .blob_slice) {
            const origin = catalog[@intCast(typing.operands[0])];
            const target = catalog[@intCast(typing.result)];
            pairs[kindIndex(origin)][kindIndex(target)] = true;
        }
        try crafted.run();
        count += visitor.cases;
    }
    var admitted: usize = 0;
    var new: usize = 0;
    const shapes = [_]p.Schema{ .bytes, .text, .{ .bounded_bytes = 1 }, .{ .bounded_text = 1 }, .{
        .array = .{ .element = 6, .length = 1 },
    } };
    for (shapes, 0..) |origin, s| for (shapes, 0..) |target, t| {
        if (!pairs[s][t]) continue;
        admitted += 1;
        new += @intFromBool(!previouslyAdmitted(origin, target));
    };
    try std.testing.expectEqual(@as(usize, 25), admitted);
    try std.testing.expectEqual(@as(usize, 17), new);
    try std.testing.expect(count != 0);
}

const blob_fixtures = @import("horos_blob_fixtures");
const horos = @import("horos");

const FixtureCase = struct {
    bytes: []const u8,
    start: u64,
    end: u64,
    failure: ?u8,
    value: []const u8 = &.{},
};

const abcd = "abcd";
const emoji = "\xf0\x9f\x98\x80a";

const byte_array_kinds = [_]FixtureCase{
    .{ .bytes = abcd, .start = 0, .end = 4, .failure = null, .value = abcd },
    .{ .bytes = emoji[0..4], .start = 0, .end = 4, .failure = null, .value = emoji[0..4] },
    .{ .bytes = "\xc3\xa9\xe2\x82", .start = 0, .end = 4, .failure = 5 },
    .{ .bytes = "\xed\xa0\x80a", .start = 0, .end = 4, .failure = 5 },
    .{ .bytes = "\xc0\x80ab", .start = 0, .end = 4, .failure = 5 },
    .{ .bytes = abcd, .start = 0, .end = 3, .failure = 1 },
    .{ .bytes = abcd, .start = 1, .end = 4, .failure = 1 },
    .{ .bytes = abcd, .start = 3, .end = 2, .failure = 1 },
    .{ .bytes = abcd, .start = 0, .end = 5, .failure = 1 },
};

const byte_text_kinds = [_]FixtureCase{
    .{ .bytes = "a\xc3\xa9", .start = 0, .end = 3, .failure = null, .value = "a\xc3\xa9" },
    .{ .bytes = emoji, .start = 0, .end = 4, .failure = null, .value = emoji[0..4] },
    .{ .bytes = emoji, .start = 0, .end = 5, .failure = 3 },
    .{ .bytes = "", .start = 0, .end = 0, .failure = null, .value = "" },
    .{ .bytes = "a\xc3\xa9", .start = 0, .end = 2, .failure = 2 },
    .{ .bytes = "\xed\xa0\x80", .start = 0, .end = 3, .failure = 2 },
    .{ .bytes = "\xc0\x80", .start = 0, .end = 2, .failure = 2 },
    .{ .bytes = "\xf4\x90\x80\x80", .start = 0, .end = 4, .failure = 2 },
    .{ .bytes = "a", .start = 2, .end = 1, .failure = 1 },
    .{ .bytes = "a", .start = 0, .end = 2, .failure = 1 },
};

fn fixtureImage(comptime module: anytype) ![]u8 {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    var compiled = try horos.program.compile(a, try module(&builder));
    defer compiled.deinit();
    return compiled.encode(a);
}

fn runFixture(image: []u8, sized: bool, table: []const FixtureCase) !void {
    var subject = try Subject.initImage(null, image);
    defer subject.deinit();
    var step_core = try StepCore.init();
    defer step_core.deinit();
    var arguments: std.ArrayList(u8) = .empty;
    defer arguments.deinit(a);
    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(a);
    for (table, 0..) |case, index| {
        arguments.clearRetainingCapacity();
        expected.clearRetainingCapacity();
        if (sized) try cases.natural(a, &arguments, case.bytes.len);
        try arguments.appendSlice(a, case.bytes);
        try cases.putWord(a, &arguments, case.start);
        try cases.putWord(a, &arguments, case.end);
        if (case.failure) |value| try expected.append(a, value) else {
            if (sized) try cases.natural(a, &expected, case.value.len);
            try expected.appendSlice(a, case.value);
        }
        const exit = try subject.agree(&step_core, arguments.items, index);
        try subject.cuts(arguments.items, exit);
        const kind: @FieldType(Exit, "kind") = if (case.failure == null) .completed else .failed;
        try std.testing.expect(exit.same(.of(kind, expected.items, 0)));
    }
}

test "Horos byte-array-kinds and byte-text-kinds fixtures meet the source oracle's expectations" {
    try runFixture(try fixtureImage(blob_fixtures.byteArrayKinds), false, &byte_array_kinds);
    try runFixture(try fixtureImage(blob_fixtures.byteTextKinds), true, &byte_text_kinds);
}
