// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const p = data.program;
const ir = data.activation;
const Id = p.Id;

pub const effect_identity = "kosmos.compiled.fuzz/1";

pub const Case = struct {
    image: []u8,
    arguments: []u8,

    pub fn deinit(self: *Case, allocator: std.mem.Allocator) void {
        allocator.free(self.image);
        allocator.free(self.arguments);
        self.* = undefined;
    }
};

pub const Settings = struct {
    statements_max: u32 = 16,
    compound_chance: u8 = 1,
    forward_chance: u8 = 1,
    branch_max: u32 = 3,
    helpers_max: u32 = 3,
    depth_mask: u64 = 7,
    sequence_max: u32 = 4,
    blob_kernel: bool = false,
    update_edges: bool = false,
};

pub const differential: Settings = .{ .blob_kernel = true };

const sequence_count_max = 6;

pub const Defect = enum {
    none,
    vector_maximum,
    count_bound,
    blob_maximum,
    boolean,
    enumeration,
    trailing,
    truncated,
};

pub fn value(
    allocator: std.mem.Allocator,
    random: std.Random,
    schemas: []const p.Schema,
    schema: Id,
    out: *std.ArrayList(u8),
) !void {
    var defect: Defect = .none;
    try emit(allocator, random, schemas, schema, out, &defect);
}

pub fn invalid(
    allocator: std.mem.Allocator,
    random: std.Random,
    schemas: []const p.Schema,
    schema: Id,
    out: *std.ArrayList(u8),
) !void {
    const drawn = random.enumValue(Defect);
    const defect: Defect = if (drawn == .none) .trailing else drawn;
    _ = try defective(allocator, random, schemas, schema, out, defect);
}

pub fn defective(
    allocator: std.mem.Allocator,
    random: std.Random,
    schemas: []const p.Schema,
    schema: Id,
    out: *std.ArrayList(u8),
    chosen: Defect,
) !bool {
    std.debug.assert(chosen != .none);
    var defect = chosen;
    const start = out.items.len;
    try emit(allocator, random, schemas, schema, out, &defect);
    switch (defect) {
        .none => return true,
        .truncated => if (out.items.len > start) {
            _ = out.pop();
        } else try out.append(allocator, 0),
        else => try out.append(allocator, random.int(u8)),
    }
    return defect == .trailing or defect == .truncated;
}

fn emit(
    allocator: std.mem.Allocator,
    random: std.Random,
    schemas: []const p.Schema,
    schema: Id,
    out: *std.ArrayList(u8),
    defect: *Defect,
) !void {
    var pending: std.ArrayList(Id) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, schema);
    while (pending.pop()) |next| {
        const shape = schemas[@intCast(next)];
        if (try malformed(allocator, random, shape, out, &pending, defect)) continue;
        switch (shape) {
            .unit => {},
            .boolean => try out.append(allocator, random.uintLessThan(u8, 2)),
            .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => {
                const bits = std.mem.toBytes(scalarBits(random));
                try out.appendSlice(allocator, bits[0..data.scalar.width(shape).?]);
            },
            .enumeration => |members| {
                const tag = members[random.uintLessThan(usize, members.len)];
                try out.appendSlice(allocator, &std.mem.toBytes(tag));
            },
            .bytes, .text, .bounded_bytes, .bounded_text => try blob(allocator, random, shape, out),
            .product => |children| try pushReversed(allocator, &pending, children),
            .sum => |children| {
                const tag = random.uintLessThan(usize, children.len);
                try natural(allocator, out, tag);
                try pending.append(allocator, children[tag]);
            },
            .seq, .vector, .array => try elements(allocator, random, shape, out, &pending),
            .internal => return error.UnsupportedBaseSchema,
        }
    }
}

fn malformed(
    allocator: std.mem.Allocator,
    random: std.Random,
    shape: p.Schema,
    out: *std.ArrayList(u8),
    pending: *std.ArrayList(Id),
    defect: *Defect,
) !bool {
    switch (defect.*) {
        .vector_maximum => if (shape == .vector) {
            const count = shape.vector.maximum + 1 + random.uintLessThan(u64, 2);
            try natural(allocator, out, count);
            for (0..@intCast(count)) |_| try pending.append(allocator, shape.vector.element);
        } else return false,
        .count_bound => switch (shape) {
            .seq, .vector, .bytes, .text, .bounded_bytes, .bounded_text => {
                try natural(allocator, out, (1 << 40) + random.uintLessThan(u64, 1 << 20));
                pending.clearRetainingCapacity();
            },
            else => return false,
        },
        .blob_maximum => switch (shape) {
            .bounded_bytes, .bounded_text => |maximum| {
                try natural(allocator, out, maximum + 1);
                try out.appendNTimes(allocator, 'a', @intCast(maximum + 1));
            },
            else => return false,
        },
        .boolean => if (shape == .boolean) {
            try out.append(allocator, 2 + random.uintLessThan(u8, 254));
        } else return false,
        .enumeration => if (shape == .enumeration) {
            var tag: u32 = 0;
            for (shape.enumeration) |member| tag = @max(tag, member +| 1);
            try out.appendSlice(allocator, &std.mem.toBytes(tag));
        } else return false,
        .none, .trailing, .truncated => return false,
    }
    defect.* = .none;
    return true;
}

fn scalarBits(random: std.Random) u64 {
    const interesting = [_]u64{ 0, 1, 2, 3, 7, 127, 128, 255, 256, 1 << 31, 1 << 32 };
    return switch (random.uintLessThan(u8, 16)) {
        0...3 => interesting[random.uintLessThan(usize, interesting.len)],
        4 => std.math.maxInt(u64) - random.uintLessThan(u64, 3),
        5 => random.int(u64),
        else => random.uintLessThan(u64, 1 << 12),
    };
}

fn pushReversed(allocator: std.mem.Allocator, pending: *std.ArrayList(Id), ids: []const Id) !void {
    var index = ids.len;
    while (index != 0) {
        index -= 1;
        try pending.append(allocator, ids[index]);
    }
}

fn blob(
    allocator: std.mem.Allocator,
    random: std.Random,
    shape: p.Schema,
    out: *std.ArrayList(u8),
) !void {
    const limit: u64 = switch (shape) {
        .bounded_bytes, .bounded_text => |maximum| maximum,
        else => 6,
    };
    const count = random.uintLessThan(u64, @min(limit, 6) + 1);
    try natural(allocator, out, count);
    const text = shape == .text or shape == .bounded_text;
    for (0..@intCast(count)) |_| {
        const byte = if (text) random.intRangeAtMost(u8, 'a', 'e') else random.int(u8);
        try out.append(allocator, byte);
    }
}

fn elements(
    allocator: std.mem.Allocator,
    random: std.Random,
    shape: p.Schema,
    out: *std.ArrayList(u8),
    pending: *std.ArrayList(Id),
) !void {
    const element, const count = switch (shape) {
        .seq => |item| .{ item, random.uintLessThan(u64, sequence_count_max) },
        .vector => |vector| .{
            vector.element,
            random.uintLessThan(u64, @min(vector.maximum, sequence_count_max) + 1),
        },
        .array => |array| .{ array.element, array.length },
        else => unreachable,
    };
    if (shape != .array) try natural(allocator, out, count);
    for (0..@intCast(count)) |_| try pending.append(allocator, element);
}

fn natural(allocator: std.mem.Allocator, out: *std.ArrayList(u8), number: u64) !void {
    var remaining = number;
    for (0..data.wire.naturalLength(number)) |_| {
        const low: u8 = @intCast(remaining & 0x7f);
        remaining >>= 7;
        try out.append(allocator, if (remaining == 0) low else low | 0x80);
    }
}

const integer_count = 8;

const Universe = struct {
    unit: Id,
    boolean: Id,
    integers: [integer_count]Id,
    enumeration: Id,
    bytes: Id,
    text: Id,
    bounded_bytes: Id,
    bounded_text: Id,
    empty: Id,
    pair: Id,
    triple: Id,
    optional: Id,
    flags: Id,
    choice: Id,
    numbers: Id,
    pairs: Id,
    vector: Id,
    array: Id,
    failure: Id,
    types: []const Id,

    fn init(b: *source.Builder) !Universe {
        var u: Universe = undefined;
        u.unit = try b.scalar(void);
        u.boolean = try b.scalar(bool);
        inline for (.{ i8, i16, i32, i64, u8, u16, u32, u64 }, 0..) |T, i|
            u.integers[i] = try b.scalar(T);
        u.enumeration = try b.schema(.{ .enumeration = &.{ 0, 3, 9 } });
        u.bytes = try b.schema(.bytes);
        u.text = try b.schema(.text);
        u.bounded_bytes = try b.schema(.{ .bounded_bytes = 3 });
        u.bounded_text = try b.schema(.{ .bounded_text = 4 });
        u.empty = try b.schema(.{ .product = &.{} });
        u.pair = try b.schema(.{ .product = &.{ u.integers[7], u.bytes } });
        u.triple = try b.schema(.{ .product = &.{ u.integers[4], u.pair, u.boolean } });
        u.optional = try b.schema(.{ .sum = &.{ u.unit, u.integers[7] } });
        u.flags = try b.schema(.{ .sum = &.{ u.unit, u.empty, u.unit } });
        u.choice = try b.schema(.{ .sum = &.{ u.integers[7], u.pair, u.text } });
        u.numbers = try b.schema(.{ .seq = u.integers[7] });
        u.pairs = try b.schema(.{ .seq = u.pair });
        u.vector = try b.schema(.{ .vector = .{ .element = u.integers[7], .maximum = 3 } });
        u.array = try b.schema(.{ .array = .{ .element = u.integers[4], .length = 2 } });
        u.failure = u.integers[7];
        const types = try b.allocator().alloc(Id, 26);
        @memcpy(types[0..integer_count], &u.integers);
        @memcpy(types[integer_count..], &[_]Id{
            u.unit,         u.boolean, u.enumeration, u.bytes,  u.text,     u.bounded_bytes,
            u.bounded_text, u.empty,   u.pair,        u.triple, u.optional, u.flags,
            u.choice,       u.numbers, u.pairs,       u.vector, u.array,    u.integers[7],
        });
        u.types = types;
        return u;
    }

    fn integer(self: *const Universe, random: std.Random) Id {
        return self.integers[random.uintLessThan(usize, integer_count)];
    }

    fn any(self: *const Universe, random: std.Random) Id {
        return self.types[random.uintLessThan(usize, self.types.len)];
    }

    fn sequenceType(self: *const Universe, random: std.Random, growable: bool) Id {
        const choices = [_]Id{ self.numbers, self.pairs, self.vector, self.array };
        return choices[random.uintLessThan(usize, if (growable) 3 else choices.len)];
    }

    fn blobType(self: *const Universe, random: std.Random, text: bool) Id {
        const bounded = random.boolean();
        if (text) return if (bounded) self.bounded_text else self.text;
        return if (bounded) self.bounded_bytes else self.bytes;
    }

    fn byteString(self: *const Universe, random: std.Random) Id {
        const kinds = [_]Id{
            self.bytes,
            self.text,
            self.bounded_bytes,
            self.bounded_text,
            self.array,
        };
        return kinds[random.uintLessThan(usize, kinds.len)];
    }

    fn isText(self: *const Universe, schema: Id) bool {
        return schema == self.text or schema == self.bounded_text;
    }
};

pub const Binding = struct { variable: Id, schema: Id };

const Function = struct { id: Id, parameters: []const Id, result: Id, recursive: bool };

pub const Generator = struct {
    b: *source.Builder,
    random: std.Random,
    settings: Settings,
    u: Universe,
    effect: Id,
    payload: Id,
    answer: Id,
    helpers: std.ArrayList(Function) = .empty,
    env: std.ArrayList(Binding) = .empty,
    site: u64 = 0,

    fn allocator(self: *Generator) std.mem.Allocator {
        return self.b.allocator();
    }

    fn schemas(self: *Generator) []const p.Schema {
        return self.b.schemas.items;
    }

    fn shape(self: *Generator, schema: Id) p.Schema {
        return self.b.schemas.items[@intCast(schema)];
    }

    fn chance(self: *Generator, numerator: u8, denominator: u8) bool {
        return self.random.uintLessThan(u8, denominator) < numerator;
    }

    fn literal(self: *Generator, schema: Id) !Id {
        var bytes: std.ArrayList(u8) = .empty;
        try value(self.allocator(), self.random, self.schemas(), schema, &bytes);
        return self.b.literal(.{ .schema = schema, .bytes = bytes.items });
    }

    fn small(self: *Generator) !Id {
        if (self.chance(1, 3)) if (try self.variableOf(self.u.integers[7])) |found| return found;
        return self.b.constant(u64, self.random.uintLessThan(u64, 5));
    }

    fn variableOf(self: *Generator, schema: Id) !?Id {
        var matches: usize = 0;
        for (self.env.items) |binding| matches += @intFromBool(binding.schema == schema);
        if (matches == 0) return null;
        var pick = if (self.random.boolean()) matches - 1 else self.random.uintLessThan(
            usize,
            matches,
        );
        for (self.env.items) |binding| if (binding.schema == schema) {
            if (pick == 0) return try self.b.reference(binding.variable);
            pick -= 1;
        };
        unreachable;
    }

    fn consume(self: *Generator, schema: Id) !Id {
        var index = self.env.items.len;
        while (index != 0) {
            index -= 1;
            const binding = self.env.items[index];
            if (binding.schema != schema) continue;
            _ = self.env.orderedRemove(index);
            return self.b.reference(binding.variable);
        }
        return self.literal(schema);
    }

    fn operand(self: *Generator, schema: Id) !Id {
        if (self.chance(3, 4)) if (try self.variableOf(schema)) |found| return found;
        return self.literal(schema);
    }

    fn failureValue(self: *Generator) !Id {
        self.site += 1;
        const literal_value = try self.b.constant(u64, 1000 + self.site);
        return self.b.failureLiteral(literal_value);
    }

    fn failures(self: *Generator, kinds: []const p.Fault) ![]const p.InstructionFailure {
        const result = try self.allocator().alloc(p.InstructionFailure, kinds.len);
        for (result, kinds) |*failure, kind|
            failure.* = .{ .kind = kind, .value = try self.failureValue() };
        return result;
    }

    fn primitive(
        self: *Generator,
        schema: Id,
        opcode: p.Opcode,
        operands: []const Id,
        immediate: Id,
        kinds: []const p.Fault,
    ) !Id {
        return self.b.value(.{ .schema = schema, .expression = .{ .primitive = .{
            .opcode = opcode,
            .operands = try self.allocator().dupe(Id, operands),
            .immediate = immediate,
            .failures = try self.failures(kinds),
        } } });
    }
};

const Produced = struct { schema: Id, value: Id };

const Statement = struct { variable: Id, term: Id };

const instruction_opcodes = [_]p.Opcode{
    .constant,        .move,              .integer_add,     .integer_sub,
    .integer_mul,     .integer_div,       .equal,           .less,
    .boolean_not,     .product,           .field,           .variant,
    .variant_tag,     .variant_payload,   .sequence,        .sequence_length,
    .sequence_get,    .sequence_append,   .sequence_concat, .sequence_pop,
    .integer_rem,     .integer_bit_not,   .integer_bit_and, .integer_bit_or,
    .integer_bit_xor, .integer_convert,   .enum_tag,        .blob_length,
    .blob_concat,     .blob_slice,        .blob_compare,    .blob_byte,
    .text_scalar,     .text_integer,      .sequence_set,    .sequence_take,
    .blob_from_byte,  .sequence_pop_last, .select,          .blob_span,
};

const total_opcodes = [_]p.Opcode{
    .constant,        .move,              .integer_add,     .integer_sub,
    .equal,           .less,              .boolean_not,     .product,
    .field,           .variant,           .variant_tag,     .sequence,
    .sequence_length, .sequence_get,      .sequence_append, .sequence_concat,
    .sequence_pop,    .integer_bit_not,   .integer_bit_and, .integer_bit_or,
    .integer_bit_xor, .enum_tag,          .blob_length,     .blob_concat,
    .blob_compare,    .blob_byte,         .text_integer,    .sequence_take,
    .blob_from_byte,  .sequence_pop_last, .select,          .blob_span,
};

fn arithmeticFaults(opcode: p.Opcode) []const p.Fault {
    return switch (opcode) {
        .integer_add, .integer_sub, .integer_mul => &.{.arithmetic_overflow},
        .integer_div, .integer_rem => &.{ .arithmetic_overflow, .division_by_zero },
        else => &.{},
    };
}

const Instructions = struct {
    fn conversionTypes(g: *Generator) [2]Id {
        const u = &g.u;
        if (!g.settings.update_edges or g.random.boolean()) {
            const from = u.integer(g.random);
            return .{ from, u.integer(g.random) };
        }
        const pairs = [_][2]Id{
            .{ u.integers[4], u.integers[7] },
            .{ u.integers[6], u.integers[7] },
            .{ u.integers[7], u.integers[4] },
        };
        return pairs[g.random.uintLessThan(usize, pairs.len)];
    }

    fn conversionOperand(g: *Generator, from: Id, to: Id) !Id {
        if (!g.settings.update_edges or g.random.boolean()) return g.operand(from);
        const width = data.scalar.width(g.shape(to)).?;
        const high = @as(u64, 1) << @intCast(width * 8 - 1);
        const limits = [_]u64{ 0, high - 1, 0 -% high, high +% high -% 1 };
        const limit = limits[g.random.uintLessThan(usize, limits.len)];
        const bits = limit +% g.random.uintLessThan(u64, 3) -% 1;
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, bits, .little);
        return g.b.literal(.{
            .schema = from,
            .bytes = bytes[0..data.scalar.width(g.shape(from)).?],
        });
    }

    fn scalar(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        switch (opcode) {
            .boolean_not => {
                const source_value = try g.operand(u.boolean);
                return .{ .schema = u.boolean, .value = try g.primitive(
                    u.boolean,
                    .boolean_not,
                    &.{source_value},
                    0,
                    &.{},
                ) };
            },
            .integer_bit_not => {
                const t = u.integer(g.random);
                const operand = try g.operand(t);
                return .{ .schema = t, .value = try g.primitive(t, opcode, &.{operand}, 0, &.{}) };
            },
            .integer_convert => {
                const from, const to = conversionTypes(g);
                const operand = try conversionOperand(g, from, to);
                const fallible = data.scalar.conversionCanFail(g.shape(from), g.shape(to));
                const kinds: []const p.Fault = if (fallible) &.{.arithmetic_overflow} else &.{};
                return .{
                    .schema = to,
                    .value = try g.primitive(to, opcode, &.{operand}, 0, kinds),
                };
            },
            .enum_tag => {
                const operand = try g.operand(u.enumeration);
                const result = u.integers[6];
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{operand}, 0, &.{}),
                };
            },
            else => return binary(g, opcode),
        }
    }

    fn binary(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        const comparison = opcode == .equal or opcode == .less;
        const operand_type = if (opcode == .equal and g.chance(1, 4)) u.boolean else u.integer(
            g.random,
        );
        const left = try g.operand(operand_type);
        const right = try g.operand(operand_type);
        const result = if (comparison) u.boolean else operand_type;
        return .{ .schema = result, .value = try g.primitive(
            result,
            opcode,
            &.{ left, right },
            0,
            arithmeticFaults(opcode),
        ) };
    }

    fn aggregate(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        switch (opcode) {
            .product => {
                const choices = [_]Id{ u.empty, u.pair, u.triple };
                const t = choices[g.random.uintLessThan(usize, choices.len)];
                const children = g.shape(t).product;
                const operands = try g.allocator().alloc(Id, children.len);
                for (operands, children) |*item, child| item.* = try g.operand(child);
                return .{ .schema = t, .value = try g.primitive(t, .product, operands, 0, &.{}) };
            },
            .field => {
                const t = if (g.random.boolean()) u.pair else u.triple;
                const children = g.shape(t).product;
                const index = g.random.uintLessThan(usize, children.len);
                const operand = try g.operand(t);
                const result = children[index];
                return .{
                    .schema = result,
                    .value = try g.primitive(result, .field, &.{operand}, index, &.{}),
                };
            },
            .select => {
                const t = u.any(g.random);
                const condition = try g.operand(u.boolean);
                const left = try g.operand(t);
                const right = try g.operand(t);
                return .{
                    .schema = t,
                    .value = try g.primitive(t, .select, &.{ condition, left, right }, 0, &.{}),
                };
            },
            else => return variant(g, opcode),
        }
    }

    fn variant(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        const choices = [_]Id{ u.optional, u.flags, u.choice };
        const t = choices[g.random.uintLessThan(usize, choices.len)];
        const children = g.shape(t).sum;
        const tag = g.random.uintLessThan(usize, children.len);
        switch (opcode) {
            .variant => {
                const payload = try g.operand(children[tag]);
                return .{
                    .schema = t,
                    .value = try g.primitive(t, .variant, &.{payload}, tag, &.{}),
                };
            },
            .variant_tag => {
                const operand = try g.operand(t);
                const result = u.integers[7];
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{operand}, 0, &.{}),
                };
            },
            else => {
                const operand = try g.operand(t);
                const result = children[tag];
                return .{ .schema = result, .value = try g.primitive(
                    result,
                    .variant_payload,
                    &.{operand},
                    tag,
                    &.{.invalid_variant},
                ) };
            },
        }
    }

    fn element(g: *Generator, container: Id) Id {
        return switch (g.shape(container)) {
            .seq => |item| item,
            .vector => |vector| vector.element,
            .array => |array| array.element,
            else => unreachable,
        };
    }

    fn optional(g: *Generator, item: Id) !Id {
        return g.b.schema(.{ .sum = &.{ g.u.unit, item } });
    }

    fn sequence(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        switch (opcode) {
            .sequence => {
                const t = u.sequenceType(g.random, false);
                const count: usize = switch (g.shape(t)) {
                    .array => |array| @intCast(array.length),
                    .vector => |vector| g.random.uintLessThan(usize, @intCast(vector.maximum + 1)),
                    else => g.random.uintLessThan(usize, g.settings.sequence_max),
                };
                const operands = try g.allocator().alloc(Id, count);
                for (operands) |*item| item.* = try g.operand(element(g, t));
                return .{ .schema = t, .value = try g.primitive(t, .sequence, operands, 0, &.{}) };
            },
            .sequence_length => {
                const t = u.sequenceType(g.random, false);
                const narrow = g.shape(t) != .seq and g.random.boolean();
                const result = if (narrow) u.integers[6] else u.integers[7];
                const operand = try g.operand(t);
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{operand}, 0, &.{}),
                };
            },
            .sequence_get => {
                const t = u.sequenceType(g.random, false);
                const result = try optional(g, element(g, t));
                const operand = try g.operand(t);
                const index = try g.small();
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{ operand, index }, 0, &.{}),
                };
            },
            else => return update(g, opcode),
        }
    }

    fn updateType(g: *Generator, opcode: p.Opcode) !Id {
        const growable = opcode != .sequence_set;
        if (!g.settings.update_edges or g.random.boolean()) return g.u.sequenceType(
            g.random,
            growable,
        );
        const choices = [_]Id{ g.u.unit, g.u.bytes, g.u.pair, g.u.integers[4] };
        const item = choices[g.random.uintLessThan(usize, choices.len)];
        const lengths = [_]u64{ 0, 1, 9 };
        const length = lengths[g.random.uintLessThan(usize, lengths.len)];
        return g.b.schema(switch (g.random.uintLessThan(u8, if (growable) 2 else 3)) {
            0 => .{ .seq = item },
            1 => .{ .vector = .{ .element = item, .maximum = length } },
            else => .{ .array = .{ .element = item, .length = length } },
        });
    }

    fn updateIndex(g: *Generator, schema: Id, operand: Id) !Id {
        if (!g.settings.update_edges) return g.small();
        return switch (g.random.uintLessThan(u8, 4)) {
            0 => g.b.constant(u64, 0),
            1 => g.b.constant(u64, std.math.maxInt(u64)),
            2 => g.primitive(g.u.integers[7], .sequence_length, &.{operand}, 0, &.{}),
            else => if (g.shape(schema) == .array)
                g.b.constant(u64, g.shape(schema).array.length -| 1)
            else
                g.small(),
        };
    }

    fn updateOperand(g: *Generator, schema: Id) !Id {
        if (!g.settings.update_edges or g.random.boolean()) return g.operand(schema);
        const lengths = [_]usize{ 0, 1, 9 };
        const length = lengths[g.random.uintLessThan(usize, lengths.len)];
        const count = switch (g.shape(schema)) {
            .array => |array| array.length,
            .vector => |vector| @min(vector.maximum, length),
            .seq => length,
            else => unreachable,
        };
        const items = try g.allocator().alloc(Id, @intCast(count));
        const item = element(g, schema);
        if (g.random.boolean()) {
            @memset(items, try g.operand(item));
        } else for (items) |*slot| slot.* = try g.operand(item);
        return g.primitive(schema, .sequence, items, 0, &.{});
    }

    fn update(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        const t = try updateType(g, opcode);
        const bounded = g.shape(t) == .vector;
        const operand = try updateOperand(g, t);
        switch (opcode) {
            .sequence_append, .sequence_concat => {
                const other = if (opcode == .sequence_append) try g.operand(
                    element(g, t),
                ) else try g.operand(t);
                const kinds: []const p.Fault = if (bounded) &.{.capacity_exceeded} else &.{};
                return .{
                    .schema = t,
                    .value = try g.primitive(t, opcode, &.{ operand, other }, 0, kinds),
                };
            },
            .sequence_set => {
                const index = try updateIndex(g, t, operand);
                const item = try g.operand(element(g, t));
                return .{ .schema = t, .value = try g.primitive(
                    t,
                    opcode,
                    &.{ operand, index, item },
                    0,
                    &.{.invalid_index},
                ) };
            },
            .sequence_take => {
                const count = try g.small();
                return .{
                    .schema = t,
                    .value = try g.primitive(t, opcode, &.{ operand, count }, 0, &.{}),
                };
            },
            .sequence_pop => {
                const pair = try g.b.schema(.{ .product = &.{ element(g, t), t } });
                const result = try g.b.schema(.{ .sum = &.{ u.unit, pair } });
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{operand}, 0, &.{}),
                };
            },
            else => {
                const last = try optional(g, element(g, t));
                const result = try g.b.schema(.{ .product = &.{ t, last } });
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{operand}, 0, &.{}),
                };
            },
        }
    }

    fn blobs(g: *Generator, opcode: p.Opcode) !Produced {
        const u = &g.u;
        const text = g.random.boolean();
        const t = u.blobType(g.random, text);
        switch (opcode) {
            .blob_length => {
                const narrow = (t == u.bounded_bytes or t == u.bounded_text) and g.random.boolean();
                const result = if (narrow) u.integers[6] else u.integers[7];
                const operand = try g.operand(t);
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{operand}, 0, &.{}),
                };
            },
            .blob_concat => {
                const left = try g.operand(t);
                const right = try g.operand(u.blobType(g.random, text));
                const result = u.blobType(g.random, text);
                return .{ .schema = result, .value = try g.primitive(
                    result,
                    opcode,
                    &.{ left, right },
                    0,
                    &.{.capacity_exceeded},
                ) };
            },
            .blob_slice => {
                const retyped = g.settings.blob_kernel;
                const origin = if (retyped) u.byteString(g.random) else t;
                const operand = try g.operand(origin);
                const start = try g.small();
                const end = try g.small();
                const result = if (retyped) u.byteString(g.random) else u.blobType(g.random, text);
                const kinds: []const p.Fault = if (u.isText(result))
                    &.{ .capacity_exceeded, .invalid_utf8 }
                else
                    &.{.capacity_exceeded};
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{ operand, start, end }, 0, kinds),
                };
            },
            .blob_span => {
                const operand = try g.operand(t);
                const start = try g.small();
                const limit = try g.small();
                const class = try g.operand(u.blobType(g.random, false));
                const result = u.integers[7];
                return .{ .schema = result, .value = try g.primitive(
                    result,
                    opcode,
                    &.{ operand, start, limit, class },
                    0,
                    &.{},
                ) };
            },
            else => return blobAccess(g, opcode, t, text),
        }
    }

    fn blobAccess(g: *Generator, opcode: p.Opcode, t: Id, text: bool) !Produced {
        const u = &g.u;
        switch (opcode) {
            .blob_compare => {
                const left = try g.operand(t);
                const right = try g.operand(u.blobType(g.random, text));
                const result = u.integers[0];
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{ left, right }, 0, &.{}),
                };
            },
            .blob_byte => {
                const result = try optional(g, u.integers[4]);
                const operand = try g.operand(t);
                const index = try g.small();
                return .{
                    .schema = result,
                    .value = try g.primitive(result, opcode, &.{ operand, index }, 0, &.{}),
                };
            },
            .text_scalar => {
                const scalars = [_]u32{ 'a', 0xe9, 0x4e2d, 0x1f600, 0xd800, 0x110000 };
                const raw = scalars[g.random.uintLessThan(usize, scalars.len)];
                const operand = if (g.random.boolean())
                    try g.b.constant(u32, raw)
                else
                    try g.operand(u.integers[6]);
                return .{
                    .schema = u.text,
                    .value = try g.primitive(u.text, opcode, &.{operand}, 0, &.{.invalid_utf8}),
                };
            },
            .text_integer => {
                const operand = try g.operand(u.integer(g.random));
                return .{
                    .schema = u.text,
                    .value = try g.primitive(u.text, opcode, &.{operand}, 0, &.{}),
                };
            },
            else => {
                const operand = try g.operand(u.integers[4]);
                return .{
                    .schema = u.bytes,
                    .value = try g.primitive(u.bytes, .blob_from_byte, &.{operand}, 0, &.{}),
                };
            },
        }
    }

    fn any(g: *Generator) !Produced {
        if (g.settings.update_edges and g.random.boolean()) {
            const codes = [_]p.Opcode{
                .integer_convert, .sequence_set, .sequence_pop_last, .sequence_pop,
            };
            const selected = codes[g.random.uintLessThan(usize, codes.len)];
            return if (selected == .integer_convert) scalar(g, selected) else update(g, selected);
        }
        const pool: []const p.Opcode = if (g.chance(1, 4)) &instruction_opcodes else &total_opcodes;
        const offered = pool.len - @intFromBool(!g.settings.blob_kernel);
        const opcode = pool[g.random.uintLessThan(usize, offered)];
        switch (opcode) {
            .constant => {
                const t = g.u.any(g.random);
                return .{ .schema = t, .value = try g.literal(t) };
            },
            .move => {
                const t = g.u.any(g.random);
                const operand = try g.operand(t);
                return .{ .schema = t, .value = try g.primitive(t, .move, &.{operand}, 0, &.{}) };
            },
            .product, .field, .select, .variant, .variant_tag, .variant_payload => return aggregate(
                g,
                opcode,
            ),
            .sequence,
            .sequence_length,
            .sequence_get,
            .sequence_append,
            .sequence_concat,
            .sequence_pop,
            .sequence_set,
            .sequence_take,
            .sequence_pop_last,
            => return sequence(g, opcode),
            .blob_length,
            .blob_concat,
            .blob_slice,
            .blob_compare,
            .blob_byte,
            .text_scalar,
            .text_integer,
            .blob_from_byte,
            .blob_span,
            => return blobs(g, opcode),
            else => return scalar(g, opcode),
        }
    }
};

const Body = struct {
    statements: std.ArrayList(Statement) = .empty,
    mark: usize,

    fn open(g: *Generator) Body {
        return .{ .mark = g.env.items.len };
    }

    fn bindValue(self: *Body, g: *Generator, produced: Produced) !void {
        try self.bindTerm(g, produced.schema, try g.b.pure(produced.value));
    }

    fn bindTerm(self: *Body, g: *Generator, schema: Id, term: Id) !void {
        const variable = try g.b.variable(schema);
        try self.statements.append(g.allocator(), .{ .variable = variable, .term = term });
        try g.env.append(g.allocator(), .{ .variable = variable, .schema = schema });
    }

    fn close(self: *Body, g: *Generator, last: Id) !Id {
        var term = last;
        var index = self.statements.items.len;
        while (index != 0) {
            index -= 1;
            const statement = self.statements.items[index];
            term = try g.b.bind(statement.variable, statement.term, term);
        }
        g.env.shrinkRetainingCapacity(self.mark);
        return term;
    }
};

const Control = struct {
    fn simple(g: *Generator, body: *Body) !void {
        switch (g.random.uintLessThan(u8, 10)) {
            0 => if (g.helpers.items.len != 0) try call(g, body) else try body.bindValue(
                g,
                try Instructions.any(g),
            ),
            1 => {
                const payload = try g.operand(g.payload);
                const term = try g.b.term(
                    .{ .perform = .{ .effect = g.effect, .payload = payload } },
                );
                try body.bindTerm(g, g.answer, term);
            },
            else => try body.bindValue(g, try Instructions.any(g)),
        }
    }

    fn call(g: *Generator, body: *Body) !void {
        const chosen = g.helpers.items[g.random.uintLessThan(usize, g.helpers.items.len)];
        const arguments = try g.allocator().alloc(Id, chosen.parameters.len);
        for (arguments, chosen.parameters) |*argument, parameter| argument.* = try g.operand(
            parameter,
        );
        const term = try g.b.term(.{ .call = .{ .function = chosen.id, .arguments = arguments } });
        try body.bindTerm(g, chosen.result, term);
    }

    fn straight(g: *Generator, result: Id) !Id {
        var body = Body.open(g);
        const count = g.random.uintLessThan(u32, g.settings.branch_max + 1);
        for (0..count) |_| try simple(g, &body);
        if (g.chance(1, 24)) return body.close(
            g,
            try g.b.term(.{ .fail = try g.operand(g.u.failure) }),
        );
        return body.close(g, try g.b.pure(try g.operand(result)));
    }

    fn chain(g: *Generator, body: *Body) !void {
        const t = g.u.sequenceType(g.random, true);
        const item = Instructions.element(g, t);
        const fresh = try g.primitive(t, .sequence, &.{try g.operand(item)}, 0, &.{});
        try body.bindValue(g, .{ .schema = t, .value = fresh });
        const bounded = g.shape(t) == .vector;
        for (0..1 + g.random.uintLessThan(u32, 6)) |_| {
            const current = try g.consume(t);
            const next = switch (g.random.uintLessThan(u8, 4)) {
                0 => try g.primitive(
                    t,
                    .sequence_append,
                    &.{ current, try g.operand(item) },
                    0,
                    if (bounded) &.{.capacity_exceeded} else &.{},
                ),
                1 => try g.primitive(
                    t,
                    .sequence_set,
                    &.{ current, try g.small(), try g.operand(item) },
                    0,
                    &.{.invalid_index},
                ),
                2 => try g.primitive(t, .sequence_take, &.{ current, try g.small() }, 0, &.{}),
                else => try g.primitive(
                    t,
                    .sequence_concat,
                    &.{ current, try g.operand(t) },
                    0,
                    if (bounded) &.{.capacity_exceeded} else &.{},
                ),
            };
            try body.bindValue(g, .{ .schema = t, .value = next });
        }
    }

    fn compound(g: *Generator, body: *Body) !void {
        if (g.chance(1, 3)) return chain(g, body);
        const result = g.u.any(g.random);
        var kept: ?Binding = null;
        const term = switch (g.random.uintLessThan(u8, 4)) {
            0 => try g.b.term(.{ .conditional = .{
                .condition = try g.operand(g.u.boolean),
                .when_true = try straight(g, result),
                .when_false = try straight(g, result),
            } }),
            1 => try match(g, result, &kept),
            2 => try unpack(g, result, &kept),
            else => try g.b.term(.{ .yield_then = try straight(g, result) }),
        };
        try body.bindTerm(g, result, term);
        const binding = kept orelse return;
        try body.bindValue(g, .{
            .schema = binding.schema,
            .value = try g.b.reference(binding.variable),
        });
    }

    fn scrutinee(g: *Generator, t: Id, kept: *?Binding, fresh: Id) !Id {
        switch (g.random.uintLessThan(u8, 4)) {
            0 => return g.operand(t),
            1 => return g.consume(t),
            2 => {
                for (g.env.items) |binding| if (binding.schema == t) {
                    kept.* = binding;
                    return g.b.reference(binding.variable);
                };
                return fresh;
            },
            else => return fresh,
        }
    }

    fn match(g: *Generator, result: Id, kept: *?Binding) !Id {
        const choices = [_]Id{ g.u.optional, g.u.flags, g.u.choice };
        const t = choices[g.random.uintLessThan(usize, choices.len)];
        const children = g.shape(t).sum;
        const tag = g.random.uintLessThan(usize, children.len);
        const payload = try g.operand(children[tag]);
        const fresh = try g.primitive(t, .variant, &.{payload}, tag, &.{});
        const value_id = try scrutinee(g, t, kept, fresh);
        const Cases = @FieldType(@FieldType(source.ast.Term, "match_sum"), "cases");
        const cases = try g.allocator().alloc(std.meta.Elem(Cases), children.len);
        for (cases, children) |*arm, child| {
            const variable = try g.b.variable(child);
            try g.env.append(g.allocator(), .{ .variable = variable, .schema = child });
            arm.* = .{ .variable = variable, .body = try straight(g, result) };
            _ = g.env.pop();
        }
        return g.b.term(.{ .match_sum = .{ .value = value_id, .cases = cases } });
    }

    fn unpack(g: *Generator, result: Id, kept: *?Binding) !Id {
        const choices = [_]Id{ g.u.empty, g.u.pair, g.u.triple };
        const t = choices[g.random.uintLessThan(usize, choices.len)];
        const children = g.shape(t).product;
        const fields = try g.allocator().alloc(Id, children.len);
        for (fields, children) |*field, child| field.* = try g.operand(child);
        const fresh = try g.primitive(t, .product, fields, 0, &.{});
        const value_id = try scrutinee(g, t, kept, fresh);
        const variables = try g.allocator().alloc(Id, children.len);
        const mark = g.env.items.len;
        for (variables, children) |*variable, child| {
            variable.* = try g.b.variable(child);
            try g.env.append(g.allocator(), .{ .variable = variable.*, .schema = child });
        }
        const body = try straight(g, result);
        g.env.shrinkRetainingCapacity(mark);
        return g.b.term(.{ .unpack_product = .{
            .value = value_id,
            .variables = variables,
            .body = body,
        } });
    }

    fn tail(g: *Generator, result: Id) !Id {
        if (g.chance(1, 32)) return g.b.term(.{ .fail = try g.operand(g.u.failure) });
        for (g.helpers.items) |candidate| if (candidate.result == result and g.chance(1, 3)) {
            const arguments = try g.allocator().alloc(Id, candidate.parameters.len);
            for (arguments, candidate.parameters) |*argument, parameter|
                argument.* = try g.operand(parameter);
            return g.b.term(.{ .call = .{ .function = candidate.id, .arguments = arguments } });
        };
        return g.b.pure(try g.operand(result));
    }

    fn statements(g: *Generator, body: *Body) !void {
        const count = g.random.uintLessThan(u32, g.settings.statements_max + 1);
        const weight = g.settings.compound_chance;
        for (0..count) |_| {
            if (g.chance(weight, 5)) try compound(g, body) else try simple(g, body);
        }
    }
};

fn parameters(g: *Generator, function: Id, types: []const Id) !void {
    for (types, 0..) |schema, index|
        try g.env.append(
            g.allocator(),
            .{ .variable = g.b.parameter(function, index), .schema = schema },
        );
}

fn helper(g: *Generator) !Function {
    const recursive = g.random.boolean();
    const count = 1 + g.random.uintLessThan(usize, 3);
    const types = try g.allocator().alloc(Id, count);
    for (types) |*schema| schema.* = g.u.any(g.random);
    if (recursive) types[0] = g.u.integers[7];
    const result = g.u.any(g.random);
    const id = try g.b.declare(types, result, &.{g.effect}, &.{});
    const function: Function = .{
        .id = id,
        .parameters = types,
        .result = result,
        .recursive = recursive,
    };
    g.env.clearRetainingCapacity();
    try parameters(g, id, types);
    const body = if (recursive) try recursion(g, function) else plain: {
        var block = Body.open(g);
        try Control.statements(g, &block);
        break :plain try block.close(g, try Control.tail(g, result));
    };
    try g.b.define(id, body);
    return function;
}

fn recursion(g: *Generator, function: Function) !Id {
    const u = &g.u;
    var block = Body.open(g);
    const counter = try g.b.reference(g.b.parameter(function.id, 0));
    const mask = try g.b.constant(u64, g.settings.depth_mask);
    const bounded = try g.primitive(u.integers[7], .integer_bit_and, &.{ counter, mask }, 0, &.{});
    try block.bindValue(g, .{ .schema = u.integers[7], .value = bounded });
    const remaining = block.statements.items[0].variable;
    const zero = try g.b.constant(u64, 0);
    const done = try g.primitive(
        u.boolean,
        .equal,
        &.{ try g.b.reference(remaining), zero },
        0,
        &.{},
    );
    var step = Body.open(g);
    const one = try g.b.constant(u64, 1);
    const next = try g.primitive(
        u.integers[7],
        .integer_sub,
        &.{ try g.b.reference(remaining), one },
        0,
        &.{.arithmetic_overflow},
    );
    try step.bindValue(g, .{ .schema = u.integers[7], .value = next });
    const lowered = step.statements.items[0].variable;
    for (0..g.random.uintLessThan(u32, 4)) |_| try Control.simple(g, &step);
    const arguments = try g.allocator().alloc(Id, function.parameters.len);
    arguments[0] = try g.b.reference(lowered);
    for (arguments[1..], function.parameters[1..]) |*argument, parameter|
        argument.* = try g.operand(parameter);
    const recurse = try g.b.term(.{ .call = .{ .function = function.id, .arguments = arguments } });
    const repeat = if (g.random.boolean()) try step.close(g, recurse) else again: {
        try step.bindTerm(g, function.result, recurse);
        break :again try step.close(g, try g.b.pure(try g.operand(function.result)));
    };
    const condition = try g.b.term(.{ .conditional = .{
        .condition = done,
        .when_true = try Control.straight(g, function.result),
        .when_false = repeat,
    } });
    return block.close(g, condition);
}

pub fn case(allocator: std.mem.Allocator, random: std.Random, settings: Settings) !Case {
    var b = source.Builder.init(allocator);
    defer b.deinit();
    var g: Generator = .{
        .b = &b,
        .random = random,
        .settings = settings,
        .u = try Universe.init(&b),
        .effect = undefined,
        .payload = undefined,
        .answer = undefined,
    };
    g.payload = g.u.any(random);
    g.answer = g.u.any(random);
    g.effect = try b.effect(
        .{ .identity = effect_identity, .payload = g.payload, .result = g.answer },
    );
    for (0..random.uintLessThan(u32, settings.helpers_max + 1)) |_|
        try g.helpers.append(b.allocator(), try helper(&g));
    const types = try b.allocator().alloc(Id, 1 + random.uintLessThan(usize, 3));
    for (types) |*schema| schema.* = g.u.any(random);
    const result = g.u.any(random);
    const entry = try b.declare(types, result, &.{g.effect}, &.{});
    g.env.clearRetainingCapacity();
    try parameters(&g, entry, types);
    var block = Body.open(&g);
    try Control.statements(&g, &block);
    try b.define(entry, try block.close(&g, try Control.tail(&g, result)));
    var lowered = try source.lower(allocator, b.module(entry, g.u.failure));
    defer lowered.deinit();
    var arguments: std.ArrayList(u8) = .empty;
    defer arguments.deinit(allocator);
    for (types) |schema| try value(allocator, random, b.schemas.items, schema, &arguments);
    const program = try forward(b.allocator(), random, settings.forward_chance, lowered.program);
    const image = try data.program_image.encodeAlloc(
        allocator,
        data.program_image.Image.unhinted(program),
    );
    errdefer allocator.free(image);
    return .{ .image = image, .arguments = try arguments.toOwnedSlice(allocator) };
}

const Forwarding = struct {
    arena: std.mem.Allocator,
    random: std.Random,
    chance: u8,
    blocks: std.ArrayList(ir.Block) = .empty,
    layouts: [][]Id,

    fn edge(self: *Forwarding, from: ir.Block, scrutinee: Id, next: ir.Edge) !ir.Edge {
        if (self.random.uintLessThan(u8, 2) >= self.chance) return next;
        for (next.assignments) |assignment| {
            if (assignment.destination == scrutinee) return next;
        }
        const function: usize = @intCast(from.function);
        const layout = self.layouts[function];
        const carried: Id = layout.len;
        const grown = try self.arena.alloc(Id, layout.len + 2);
        @memcpy(grown[0..layout.len], layout);
        grown[layout.len] = layout[@intCast(scrutinee)];
        grown[layout.len + 1] = layout[@intCast(scrutinee)];
        self.layouts[function] = grown;
        const read = try self.arena.dupe(ir.Instruction, &.{.{
            .destination = carried + 1,
            .opcode = .move,
            .operands = try self.arena.dupe(Id, &.{carried}),
        }});
        const target = self.blocks.items[@intCast(next.block)];
        try self.blocks.append(self.arena, .{
            .function = from.function,
            .custody = target.custody,
            .instructions = read,
            .terminator = .{ .jump = .{ .block = next.block } },
        });
        const assignments = try self.arena.alloc(ir.Assignment, next.assignments.len + 1);
        @memcpy(assignments[0..next.assignments.len], next.assignments);
        assignments[next.assignments.len] = .{
            .destination = carried,
            .source = .{ .slot = scrutinee },
        };
        return .{ .block = self.blocks.items.len - 1, .assignments = assignments };
    }

    fn block(self: *Forwarding, index: usize) !void {
        const from = self.blocks.items[index];
        switch (from.terminator) {
            .switch_variant => |selected| {
                const cases = try self.arena.dupe(ir.Edge, selected.cases);
                for (cases) |*case_edge|
                    case_edge.* = try self.edge(from, selected.value, case_edge.*);
                self.blocks.items[index].terminator.switch_variant.cases = cases;
            },
            .unpack_product => |unpack| {
                for (unpack.destinations) |destination| if (destination == unpack.value) return;
                const next = try self.edge(from, unpack.value, unpack.next);
                self.blocks.items[index].terminator.unpack_product.next = next;
            },
            else => {},
        }
    }
};

fn forward(
    arena: std.mem.Allocator,
    random: std.Random,
    chance: u8,
    program: ir.Program,
) !ir.Program {
    var forwarding: Forwarding = .{
        .arena = arena,
        .random = random,
        .chance = chance,
        .layouts = try arena.alloc([]Id, program.functions.len),
    };
    for (forwarding.layouts, program.functions) |*layout, function|
        layout.* = try arena.dupe(Id, function.layout.slots);
    try forwarding.blocks.appendSlice(arena, program.blocks);
    for (0..program.blocks.len) |index| try forwarding.block(index);
    const functions = try arena.dupe(ir.Function, program.functions);
    for (functions, forwarding.layouts) |*function, layout| function.layout = .{ .slots = layout };
    var result = program;
    result.functions = functions;
    result.blocks = forwarding.blocks.items;
    return result;
}
