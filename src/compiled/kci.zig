// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const profile = @import("../base/profile.zig");
const ops = @import("../base/ops.zig");
const repr = @import("repr.zig");

pub const returned: u32 = std.math.maxInt(u32);
pub const operands_max = 64;

pub const Work = struct {
    operand_visits: u64 = 0,
    live_members: u64 = 0,
    set_visits: u64 = 0,
    edge_visits: u64 = 0,
};

pub const EdgeDifferences = struct {
    const sets = data.analysis_sets;
    rows: std.AutoHashMapUnmanaged([2]sets.Root, sets.Root) = .empty,

    pub fn subtract(
        self: *EdgeDifferences,
        pool: *sets.Pool,
        left: sets.Root,
        right: sets.Root,
    ) sets.Error!sets.Root {
        if (left == right or left == sets.empty) return sets.empty;
        if (right == sets.empty) return left;
        const row = try self.rows.getOrPut(pool.allocator, .{ left, right });
        if (!row.found_existing) row.value_ptr.* = try pool.difference(left, right);
        return row.value_ptr.*;
    }
};

pub fn extent(count: usize, extra: usize) error{LimitExceeded}!u32 {
    const limit = std.math.maxInt(u32);
    if (count > limit or extra > limit - count) return error.LimitExceeded;
    return @intCast(count + extra);
}

pub const Range = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub fn of(self: Range, comptime T: type, items: []const T) []const T {
        return items[self.start..][0..self.len];
    }
};

pub const Code = enum(u8) {
    constant,
    move,
    integer_add,
    integer_sub,
    integer_mul,
    integer_div,
    equal,
    less,
    boolean_not,
    product,
    field,
    variant,
    variant_tag,
    variant_payload,
    sequence,
    sequence_length,
    sequence_get,
    sequence_append,
    sequence_concat,
    sequence_pop,
    integer_rem,
    integer_bit_not,
    integer_bit_and,
    integer_bit_or,
    integer_bit_xor,
    integer_convert,
    enum_tag,
    blob_length,
    blob_concat,
    blob_slice,
    blob_compare,
    blob_byte,
    text_scalar,
    text_integer,
    sequence_set,
    sequence_take,
    blob_from_byte,
    sequence_pop_last,
    select,
    blob_span,
    return_value,
    jump,
    branch,
    switch_variant,
    unpack_product,
    call,
    tail_call,
    perform,
    yield_value,
    fail,
};

pub const instruction_codes = 40;

comptime {
    var permitted = 0;
    for (std.meta.tags(p.Opcode)) |candidate| {
        if (!profile.permitsOpcode(candidate)) continue;
        permitted += 1;
        std.debug.assert(@hasField(Code, @tagName(candidate)));
    }
    std.debug.assert(permitted == instruction_codes);
    for (std.meta.tags(Code)[0..instruction_codes]) |code|
        std.debug.assert(profile.permitsOpcode(@field(p.Opcode, @tagName(code))));
}

pub fn fromOpcode(candidate: p.Opcode) ?Code {
    return switch (candidate) {
        inline else => |known| if (comptime profile.permitsOpcode(known))
            @field(Code, @tagName(known))
        else
            null,
    };
}

pub fn terminates(code: Code) bool {
    return @backingInt(code) >= instruction_codes;
}

pub fn opcode(comptime code: Code) p.Opcode {
    return @field(p.Opcode, @tagName(code));
}

pub fn consumes(code: Code, position: usize) bool {
    return switch (code) {
        .move, .sequence_concat, .sequence_take, .sequence_pop, .sequence_pop_last => position == 0,
        .product, .variant, .sequence => true,
        .sequence_append => position <= 1,
        .sequence_set => position == 0 or position == 2,
        else => false,
    };
}

pub const Operand = struct { slot: u32, schema: u32, owned: bool };
pub const Drop = struct { slot: u32, schema: u32 };
pub const Move = struct { destination: u32, source: u32, dup: bool };

pub const Edge = struct {
    block: u32,
    moves: Range = .{},
    drops: Range = .{},
    returned_schema: u32 = 0,
    returned_drop: bool = false,
    consume: bool = false,
    straight: bool = false,
};

pub fn straight(
    moves: []const Move,
    pool: *const data.analysis_sets.Pool,
    drops: data.analysis_sets.Root,
    marks: *std.DynamicBitSetUnmanaged,
) bool {
    for (moves) |move| marks.set(move.destination);
    defer for (moves) |move| marks.unset(move.destination);
    for (moves) |move| {
        if (move.source != returned and marks.isSet(move.source)) return false;
        if (pool.contains(drops, move.destination)) return false;
    }
    return true;
}

pub const Effect = enum { consume, read, release, drop, write };

pub const edge_effects = [_]Effect{ .consume, .read, .release, .drop, .write };

pub fn transfer(
    edge: Edge,
    moves: []const Move,
    drops: []const Drop,
    machine: anytype,
) @TypeOf(machine.*).Failure!u32 {
    std.debug.assert(moves.len == edge.moves.len and drops.len == edge.drops.len);
    inline for (edge_effects) |effect| switch (effect) {
        .consume => if (edge.consume) try machine.consume(),
        .read => for (moves, 0..) |move, k| try machine.read(k, move),
        .release => if (edge.returned_drop) try machine.release(edge.returned_schema),
        .drop => for (drops) |item| try machine.drop(item),
        .write => for (moves, 0..) |move, k| try machine.write(k, move),
    };
    return edge.block;
}

pub inline fn transferFixed(
    comptime edge: Edge,
    comptime moves: []const Move,
    comptime drops: []const Drop,
    machine: anytype,
) @TypeOf(machine.*).Failure!u32 {
    @setEvalBranchQuota(1 << 20);
    inline for (edge_effects) |effect| switch (effect) {
        .consume => if (edge.consume) try machine.consume(),
        .read => inline for (moves, 0..) |move, k| try machine.read(k, move),
        .release => if (edge.returned_drop) try machine.release(edge.returned_schema),
        .drop => inline for (drops) |item| try machine.drop(item),
        .write => inline for (moves, 0..) |move, k| try machine.write(k, move),
    };
    return edge.block;
}

pub const Class = enum(u8) {
    generic,
    u8,
    u16,
    u32,
    u64,
    i8,
    i16,
    i32,
    i64,
    boolean,
    enumeration,
    plain,
    counted,
    tag,
};

pub fn classify(
    catalog: *const repr.Catalog,
    constants: usize,
    code: Code,
    operands: []const Operand,
    result: u32,
    immediate: u64,
) Class {
    return switch (code) {
        .constant => if (immediate < constants) .plain else .generic,
        .enum_tag => if (operands.len == 1 and
            ops.acceptsTag(catalog.schemas[operands[0].schema], catalog.schemas[result]))
            .enumeration
        else
            .generic,
        .field => member(catalog, operands, immediate),
        .variant_tag, .variant_payload => alternative(catalog, code, operands, immediate),
        .product, .variant => construction(catalog, code, operands.len, result, immediate),
        inline else => |known| if (comptime ops.checked(known))
            scalar(catalog, opcode(known), operands)
        else
            .generic,
    };
}

fn scalar(catalog: *const repr.Catalog, code: p.Opcode, operands: []const Operand) Class {
    if (operands.len != 2 or operands[0].schema != operands[1].schema) return .generic;
    const shape = catalog.schemas[operands[0].schema];
    if (!ops.acceptsBinary(code, shape)) return .generic;
    return switch (shape) {
        inline .u8, .u16, .u32, .u64, .i8, .i16, .i32, .i64, .boolean => |_, tag| @field(
            Class,
            @tagName(tag),
        ),
        else => unreachable,
    };
}

fn member(catalog: *const repr.Catalog, operands: []const Operand, immediate: u64) Class {
    if (operands.len != 1) return .generic;
    const layout = catalog.layouts[operands[0].schema];
    if (layout.kind != .product or immediate >= layout.children.len) return .generic;
    return if (catalog.counted(layout.children[@intCast(immediate)])) .counted else .plain;
}

fn alternative(
    catalog: *const repr.Catalog,
    code: Code,
    operands: []const Operand,
    immediate: u64,
) Class {
    if (operands.len != 1) return .generic;
    const layout = catalog.layouts[operands[0].schema];
    if (code == .variant_tag) return switch (layout.kind) {
        .tag => .tag,
        .sum => .counted,
        else => .generic,
    };
    if (immediate >= layout.children.len) return .generic;
    return switch (layout.kind) {
        .tag => .tag,
        .sum => if (catalog.counted(layout.children[@intCast(immediate)])) .counted else .plain,
        else => .generic,
    };
}

fn construction(
    catalog: *const repr.Catalog,
    code: Code,
    count: usize,
    result: u32,
    immediate: u64,
) Class {
    const layout = catalog.layouts[result];
    return switch (code) {
        .product => switch (layout.kind) {
            .product => if (count == layout.children.len) .counted else .generic,
            .empty => if (count == 0) .plain else .generic,
            else => .generic,
        },
        .variant => if (immediate >= layout.children.len) .generic else switch (layout.kind) {
            .sum => if (count == 1) .counted else .generic,
            .tag => .tag,
            else => .generic,
        },
        else => unreachable,
    };
}

pub const Op = struct {
    code: Code,
    class: Class = .generic,
    dead: bool = false,
    guard: bool = false,
    slot: u32 = 0,
    schema: u32 = 0,
    operands: Range = .{},
    drops: Range = .{},
    instruction: u32 = 0,
    immediate: u64 = 0,
    refund: u32 = 0,
    target: u32 = 0,
    alternate: u32 = 0,
    list: Range = .{},
    spill: u32 = 0,
    block: u32 = 0,
};

pub const Block = struct {
    ip: u32,
    charge: u32,
    guard: bool = false,

    pub fn terminator(self: Block) u32 {
        return self.ip + self.charge - 1;
    }
};

pub const Function = struct {
    entry: u32,
    slots: u32,
    inputs: Range,
    input_drops: Range,
};

pub const Image = struct {
    ops: []const Op,
    blocks: []const Block,
    functions: []const Function,
    edges: []const Edge,
    moves: []const Move,
    drops: []const Drop,
    operands: []const Operand,
    indices: []const u32,
    sources: []const *const ir.Instruction,
    entry: u32,
    slots_max: u32,
    moves_max: u32,
    operands_max: u32,

    pub fn terminator(self: *const Image, block: u32) Op {
        return self.ops[self.blocks[block].terminator()];
    }
};
