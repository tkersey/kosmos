const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const table = @import("table.zig");
const references = @import("references.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;
pub const Field = enum(usize) { position, scope, bindings, owners, masks, summary };
pub const Scalar = struct { schema: Id, bits: u64 };
pub const Slot = union(enum) { absent, value: data.graph.Value, scalar: Scalar };
pub const block_slots = 16;
pub const summary_blocks = 32;
const run_blocks = 64;
pub const empty_block: [block_slots]Slot = @splat(.absent);
const hollow_run: [run_blocks][]const Slot = @splat(&.{});
const zero_run: [run_blocks]u64 = @splat(0);
const summary_step: u64 = 1 << 32;
const bit_table: [block_slots]u64 = blk: {
    var bits: [block_slots]u64 = undefined;
    for (&bits, 0..) |*item, at| item.* = @as(u64, 1) << at;
    break :blk bits;
};
const hole_table: [block_slots]u64 = blk: {
    var holes: [block_slots]u64 = undefined;
    for (&holes, 0..) |*item, at| item.* = ~(@as(u64, 1) << at);
    break :blk holes;
};
const summary_bit_table: [summary_blocks]u64 = blk: {
    var bits: [summary_blocks]u64 = undefined;
    for (&bits, 0..) |*item, at| item.* = summary_step << at;
    break :blk bits;
};
const summary_hole_table: [summary_blocks]u64 = blk: {
    var holes: [summary_blocks]u64 = undefined;
    for (&holes, 0..) |*item, at| item.* = ~(summary_step << at);
    break :blk holes;
};
const ordinal_modulus = 67;
const ordinal_table: [ordinal_modulus]u64 = ordinals(block_slots, 0);
const summary_ordinal_table: [ordinal_modulus]u64 = ordinals(summary_blocks, 32);

fn ordinals(comptime count: usize, comptime shift: usize) [ordinal_modulus]u64 {
    var found: [ordinal_modulus]u64 = @splat(0);
    for (0..count) |at| {
        const below: u128 = ((@as(u128, 1) << (at + 1)) - 1) << shift;
        found[@intCast(below % ordinal_modulus)] = at;
    }
    return found;
}

pub const Definition = struct {
    schema: Id,
    public: Id,
    slot: Id,
    block: Id,
    blocks: Id,
    words: Id,
    store: Id,
    read_raw: Id,
    write_raw: Id,
    take: Id,
    put: Id,
    valid: Id,
    from_public: Id,
    to_public: Id,
    read: Id,
    write: Id,
    clear: Id,
    scope: Id,
    drop: Id,
    discards: Id,
    aliases: Id,
    walk_references: Id,
    rebase_references: Id,

    pub fn empty(d: Definition, e: Author) Error!Id {
        return e.tuple(d.schema, &.{
            e.zero,
            e.zero,
            try e.literal([]const []const Slot, &.{}),
            try e.literal([]const data.process_state.Owner, &.{}),
            try e.literal([]const u64, &.{}),
            try e.literal([]const u64, &.{}),
        });
    }
};

const Context = struct {
    e: Author,
    d: Definition,
    owners: Id,
    width: Id,
    mask: Id,
    summary_mask: Id,
    step: Id,
    low: Id,
    run: Id,
    modulus: Id,
    absent: Id,
    hollow: Id,
    full: Id,
    hollow_run: Id,
    zero_run: Id,
    bits: Id,
    holes: Id,
    ordinals: Id,
    summary_bits: Id,
    summary_holes: Id,
    summary_ordinals: Id,
    nothing: Id,
    remove: Id,
    held: Id,
    mark: Id,
    unmark: Id,
    mark_end: Id,
    grow_blocks: Id,
    grow_words: Id,

    fn index(c: Context, slot: Id) Error!Id {
        return c.e.binary(.integer_div, slot, c.width);
    }
    fn offset(c: Context, slot: Id) Error!Id {
        return c.e.binary(.integer_bit_and, slot, c.mask);
    }
    fn first(c: Context, at: Id) Error!Id {
        return c.e.binary(.integer_mul, at, c.width);
    }
    fn length(c: Context, sequence: Id) Error!Id {
        return c.e.b.primitive(c.e.integer, .sequence_length, &.{sequence}, 0);
    }
    fn set(c: Context, sequence: Id, at: Id, item: Id) Error!Id {
        const schema = c.e.b.values.items[@intCast(sequence)].schema;
        return c.e.checked(schema, .sequence_set, &.{ sequence, at, item }, &.{.invalid_index});
    }
    fn append(c: Context, sequence: Id, item: Id) Error!Id {
        const schema = c.e.b.values.items[@intCast(sequence)].schema;
        return c.e.b.primitive(schema, .sequence_append, &.{ sequence, item }, 0);
    }
    fn concat(c: Context, sequence: Id, items: Id) Error!Id {
        const schema = c.e.b.values.items[@intCast(sequence)].schema;
        return c.e.b.primitive(schema, .sequence_concat, &.{ sequence, items }, 0);
    }
    fn tag(c: Context, value: Id) Error!Id {
        return c.e.b.primitive(c.e.integer, .variant_tag, &.{value}, 0);
    }
    fn none(c: Context, sequence: Id) Error!Id {
        return c.e.binary(.equal, try c.length(sequence), c.e.zero);
    }
    fn position(c: Context, sequence: Id, remaining: Id) Error!Id {
        return c.e.binary(.integer_sub, try c.length(sequence), remaining);
    }
    fn fewer(c: Context, remaining: Id) Error!Id {
        return c.e.binary(.integer_sub, remaining, c.e.one);
    }
    fn done(c: Context, remaining: Id) Error!Id {
        return c.e.binary(.equal, remaining, c.e.zero);
    }
    fn bit(c: Context, at: Id) Error!Id {
        return c.e.required(c.bits, at);
    }
    fn ordinal(c: Context, low: Id, modulus: Id) Error!Id {
        return c.e.required(c.ordinals, try c.e.binary(.integer_rem, low, modulus));
    }
    fn summaryOrdinal(c: Context, low: Id, modulus: Id) Error!Id {
        return c.e.required(c.summary_ordinals, try c.e.binary(.integer_rem, low, modulus));
    }
    fn clear(c: Context, word: Id, low: Id) Error!Id {
        return c.e.binary(.integer_bit_xor, word, low);
    }
    fn store(c: Context, blocks: Id, masks: Id, summary: Id) Error!Id {
        return c.e.tuple(c.d.store, &.{ blocks, masks, summary });
    }
};

pub fn define(b: *source.Builder) Error!Definition {
    const cache = try b.specialization(Definition, "kosmos.semantic.frames/1", 0);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const owners = try projection.schema([]const data.process_state.Owner, b);
    const blocks = try projection.schema([]const []const Slot, b);
    const words = try projection.schema([]const u64, b);
    const schema = try b.schema(.{ .product = &.{
        e.integer, e.integer, blocks, owners, words, words,
    } });
    const d = try defineD(e, schema);
    const c = try defineContext(e, d, owners);
    try emitGrow(c, c.grow_blocks, c.hollow_run);
    try emitGrow(c, c.grow_words, c.zero_run);
    try emitMarks(c);
    try emitRemove(c);
    const pack = try emitScalars(c, try @import("scalar.zig").define(b));
    try emitProjection(c, pack);
    try emitSlotAccess(c);
    const without = try ownerWalk(c, .remove);
    const rescope = try ownerWalk(c, .scope);
    try emitHeld(c);
    try emitSlotUpdates(c, without, try emitEstablish(e));
    try emitCommon(c, rescope);
    try emitDrop(c);
    try emitLoop(e, owners, d);
    try emitAliases(c);
    try emitReferences(c);
    try emitValid(c);
    return cache.finish(b, d);
}

fn defineContext(e: Author, d: Definition, owners: Id) Error!Context {
    const b = e.b;
    return .{
        .e = e,
        .d = d,
        .owners = owners,
        .width = try b.constant(u64, block_slots),
        .mask = try b.constant(u64, block_slots - 1),
        .summary_mask = try b.constant(u64, summary_blocks - 1),
        .step = try b.constant(u64, summary_step),
        .low = try b.constant(u64, summary_step - 1),
        .run = try b.constant(u64, run_blocks + 1),
        .modulus = try b.constant(u64, ordinal_modulus),
        .absent = try e.literal(Slot, .absent),
        .hollow = try e.literal([]const Slot, &.{}),
        .full = try e.literal([]const Slot, &empty_block),
        .hollow_run = try e.literal([]const []const Slot, &hollow_run),
        .zero_run = try e.literal([]const u64, &zero_run),
        .bits = try e.literal([]const u64, &bit_table),
        .holes = try e.literal([]const u64, &hole_table),
        .ordinals = try e.literal([]const u64, &ordinal_table),
        .summary_bits = try e.literal([]const u64, &summary_bit_table),
        .summary_holes = try e.literal([]const u64, &summary_hole_table),
        .summary_ordinals = try e.literal([]const u64, &summary_ordinal_table),
        .nothing = try e.literal([]const u64, &.{}),
        .remove = try b.declare(&.{
            try projection.schema([]const Id, b), d.blocks, d.words, d.words,
        }, d.store, &.{}, &.{}),
        .held = try b.declare(&.{ owners, d.words }, owners, &.{}, &.{}),
        .mark = try b.declare(&.{ d.words, e.integer }, d.words, &.{}, &.{}),
        .mark_end = try b.declare(&.{ d.words, e.integer }, d.words, &.{}, &.{}),
        .unmark = try b.declare(&.{ d.words, e.integer }, d.words, &.{}, &.{}),
        .grow_blocks = try b.declare(&.{ d.blocks, e.integer }, d.blocks, &.{}, &.{}),
        .grow_words = try b.declare(&.{ d.words, e.integer }, d.words, &.{}, &.{}),
    };
}

fn defineD(e: Author, schema: Id) Error!Definition {
    const b = e.b;
    const value = try projection.schema(data.graph.Value, b);
    const public = try projection.schema(data.process_state.Activation, b);
    const scopes = try projection.schema([]const data.activation.CustodyScope, b);
    const slots = try projection.schema([]const Id, b);
    const scalar = try projection.schema(Scalar, b);
    const slot = try projection.schema(Slot, b);
    const refs = try references.define(data.graph.Value, b);
    const blocks = try projection.schema([]const []const Slot, b);
    const words = try projection.schema([]const u64, b);
    return .{
        .schema = schema,
        .public = public,
        .slot = slot,
        .block = try projection.schema([]const Slot, b),
        .blocks = blocks,
        .words = words,
        .store = try b.schema(.{ .product = &.{ blocks, words, words } }),
        .walk_references = try b.declare(
            &.{ schema, refs.refs.table },
            refs.refs.table,
            &.{},
            &.{},
        ),
        .rebase_references = try b.declare(&.{ schema, refs.map.tree }, schema, &.{}, &.{}),
        .read_raw = try b.declare(&.{ schema, e.integer }, e.integer, &.{}, &.{}),
        .write_raw = try b.declare(&.{ schema, e.integer, scalar }, schema, &.{}, &.{}),
        .take = try b.declare(&.{ schema, e.integer }, slot, &.{}, &.{}),
        .put = try b.declare(&.{ schema, e.integer, slot }, schema, &.{}, &.{}),
        .valid = try b.declare(&.{ schema, e.integer }, e.boolean, &.{}, &.{}),
        .from_public = try b.declare(&.{public}, schema, &.{}, &.{}),
        .to_public = try b.declare(&.{schema}, public, &.{}, &.{}),
        .read = try b.declare(&.{ schema, e.integer }, value, &.{}, &.{}),
        .write = try b.declare(&.{ schema, e.integer, value }, schema, &.{}, &.{}),
        .clear = try b.declare(&.{ schema, e.integer }, schema, &.{}, &.{}),
        .scope = try b.declare(&.{ schema, scopes, e.integer }, schema, &.{}, &.{}),
        .drop = try b.declare(&.{ schema, slots }, schema, &.{}, &.{}),
        .discards = try b.declare(
            &.{schema},
            try projection.schema([]const data.graph.Value, b),
            &.{},
            &.{},
        ),
        .aliases = try b.declare(&.{ schema, e.integer }, e.boolean, &.{}, &.{}),
    };
}

fn emitGrow(c: Context, grow: Id, run: Id) Error!void {
    const e = c.e;
    const b = e.b;
    const sequence = try e.param(grow, 0);
    const count = try e.param(grow, 1);
    const missing = try b.variable(e.integer);
    const short = try b.reference(missing);
    const schema = b.values.items[@intCast(run)].schema;
    try b.define(grow, try b.bind(missing, try b.pure(try e.binary(
        .integer_sub,
        count,
        try c.length(sequence),
    )), try e.when(
        try e.binary(.less, short, c.run),
        try b.pure(try c.concat(sequence, try b.primitive(schema, .sequence_take, &.{
            run, short,
        }, 0))),
        try e.call(grow, &.{ try c.concat(sequence, run), count }),
    )));
}

fn emitMarks(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const optional = try b.schema(.{ .sum = &.{ e.unit, e.integer } });
    const scans = [2]Id{ try emitShift(c, 0), try emitShift(c, 1) };
    try emitMarkEnd(c);
    inline for (.{ c.mark, c.unmark }, 0..) |function, kind| {
        const summary = try e.param(function, 0);
        const block = try e.param(function, 1);
        const nil = try b.variable(e.unit);
        const found = try b.variable(e.integer);
        const position = try b.variable(e.integer);
        const lowest = try b.variable(e.integer);
        const remaining = try b.variable(e.integer);
        const first = try b.reference(found);
        const at = try b.reference(position);
        const base = try b.reference(lowest);
        const cleared = try b.reference(remaining);
        const target = try e.binary(.integer_sub, block, at);
        const shifted = try e.call(scans[kind], &.{ summary, block });
        const bit = try e.required(c.summary_bits, at);
        const update = if (kind == 0)
            try b.pure(try c.set(summary, e.zero, try e.binary(.integer_bit_or, first, bit)))
        else
            try b.bind(remaining, try b.pure(try e.binary(
                .integer_bit_and,
                first,
                try e.required(c.summary_holes, at),
            )), try e.when(
                try e.binary(.equal, cleared, base),
                try e.when(
                    try e.binary(.equal, try c.length(summary), e.one),
                    try b.pure(c.nothing),
                    try withoutFirst(c, summary),
                ),
                try b.pure(try c.set(summary, e.zero, cleared)),
            ));
        const vacant = if (kind == 0) try created(c, summary, target, bit) else try b.pure(summary);
        const body = try b.bind(lowest, try b.pure(try e.binary(
            .integer_bit_and,
            first,
            c.low,
        )), try e.when(try e.binary(.equal, base, target), update, shifted));
        try b.define(function, try b.bind(position, try b.pure(try e.binary(
            .integer_bit_and,
            block,
            c.summary_mask,
        )), try b.term(.{ .match_sum = .{
            .value = try b.primitive(optional, .sequence_get, &.{ summary, e.zero }, 0),
            .cases = &.{
                .{ .variable = nil, .body = vacant },
                .{ .variable = found, .body = body },
            },
        } })));
    }
}

fn emitMarkEnd(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const summary = try e.param(c.mark_end, 0);
    const block = try e.param(c.mark_end, 1);
    const position = try b.variable(e.integer);
    const index = try b.variable(e.integer);
    const found = try b.variable(e.integer);
    const at = try b.reference(position);
    const last = try b.reference(found);
    const target = try e.binary(.integer_sub, block, at);
    const bit = try e.required(c.summary_bits, at);
    const count = try c.length(summary);
    const update = try b.bind(index, try b.pure(try c.fewer(count)), try b.bind(
        found,
        try b.pure(try e.required(summary, try b.reference(index))),
        try e.when(try e.binary(
            .equal,
            try e.binary(.integer_bit_and, last, c.low),
            target,
        ), try b.pure(try c.set(
            summary,
            try b.reference(index),
            try e.binary(.integer_bit_or, last, bit),
        )), try created(c, summary, target, bit)),
    ));
    try b.define(c.mark_end, try b.bind(position, try b.pure(try e.binary(
        .integer_bit_and,
        block,
        c.summary_mask,
    )), try e.when(try c.none(summary), try created(c, summary, target, bit), update)));
}

fn emitShift(c: Context, comptime kind: usize) Error!Id {
    const e = c.e;
    const b = e.b;
    const shift = try b.declare(&.{ c.d.words, e.integer }, c.d.words, &.{}, &.{});
    const summary = try e.param(shift, 0);
    const block = try e.param(shift, 1);
    const parts = try b.schema(.{ .product = &.{ e.integer, c.d.words } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair = try b.variable(parts);
    const position = try b.variable(e.integer);
    const lowest = try b.variable(e.integer);
    const remaining = try b.variable(e.integer);
    const nested = try b.variable(c.d.words);
    const head = try e.field(try b.reference(pair), 0);
    const tail = try e.field(try b.reference(pair), 1);
    const at = try b.reference(position);
    const base = try b.reference(lowest);
    const cleared = try b.reference(remaining);
    const target = try e.binary(.integer_sub, block, at);
    const bit = try e.required(c.summary_bits, at);
    const deeper = try b.bind(nested, try e.call(shift, &.{ tail, block }), try b.pure(
        try prepend(c, head, try b.reference(nested)),
    ));
    const same = if (kind == 0) try b.pure(try prepend(
        c,
        try e.binary(.integer_bit_or, head, bit),
        tail,
    )) else try b.bind(remaining, try b.pure(try e.binary(
        .integer_bit_and,
        head,
        try e.required(c.summary_holes, at),
    )), try e.when(
        try e.binary(.equal, cleared, base),
        try b.pure(tail),
        try b.pure(try prepend(c, cleared, tail)),
    ));
    const before = if (kind == 0) try e.when(
        try e.binary(.less, target, c.step),
        try b.pure(try prepend(c, try e.binary(.integer_bit_or, bit, target), summary)),
        try e.fail(),
    ) else try b.pure(summary);
    const vacant = if (kind == 0) try created(c, summary, target, bit) else try b.pure(summary);
    const visit = try b.bind(lowest, try b.pure(try e.binary(
        .integer_bit_and,
        head,
        c.low,
    )), try e.when(
        try e.binary(.equal, base, target),
        same,
        try e.when(try e.binary(.less, target, base), before, deeper),
    ));
    try b.define(shift, try b.bind(position, try b.pure(try e.binary(
        .integer_bit_and,
        block,
        c.summary_mask,
    )), try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{summary}, 0),
        .cases = &.{
            .{ .variable = nil, .body = vacant },
            .{ .variable = pair, .body = visit },
        },
    } })));
    return shift;
}

fn prepend(c: Context, item: Id, sequence: Id) Error!Id {
    return c.concat(try c.append(c.nothing, item), sequence);
}

fn created(c: Context, summary: Id, target: Id, bit: Id) Error!Id {
    const e = c.e;
    return e.when(
        try e.binary(.less, target, c.step),
        try e.b.pure(try c.append(summary, try e.binary(.integer_bit_or, bit, target))),
        try e.fail(),
    );
}

fn withoutFirst(c: Context, summary: Id) Error!Id {
    const e = c.e;
    const b = e.b;
    const parts = try b.schema(.{ .product = &.{ e.integer, c.d.words } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair = try b.variable(parts);
    return b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{summary}, 0),
        .cases = &.{
            .{ .variable = nil, .body = try e.fail() },
            .{ .variable = pair, .body = try b.pure(try e.field(try b.reference(pair), 1)) },
        },
    } });
}

fn putting(c: Context, held: [3]Id, slot: Id, item: Id, next: anytype) Error!Id {
    const e = c.e;
    const b = e.b;
    const blocks = held[0];
    const masks = held[1];
    const summary = held[2];
    const at = try b.variable(e.integer);
    const off = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const hollowed = try b.variable(c.d.blocks);
    const old = try b.variable(e.integer);
    const marked = try b.variable(c.d.words);
    const extended = try b.variable(c.d.words);
    const grown = try b.variable(c.d.blocks);
    const widened = try b.variable(c.d.words);
    const index = try b.reference(at);
    const offset = try b.reference(off);
    const bit = try c.bit(offset);
    const kept = try next.build(c, .{
        .blocks = try c.set(try b.reference(hollowed), index, try c.set(
            try b.reference(selected),
            offset,
            item,
        )),
        .masks = try c.set(masks, index, try e.binary(.integer_bit_or, try b.reference(old), bit)),
        .summary = summary,
    });
    const occupied = try b.bind(selected, try b.pure(try e.required(blocks, index)), try b.bind(
        hollowed,
        try b.pure(try c.set(blocks, index, c.hollow)),
        kept,
    ));
    const filled = try b.bind(marked, try e.call(c.mark, &.{ summary, index }), try next.build(c, .{
        .blocks = try c.set(blocks, index, try c.set(c.full, offset, item)),
        .masks = try c.set(masks, index, bit),
        .summary = try b.reference(marked),
    }));
    const replace = try b.bind(old, try b.pure(try e.required(masks, index)), try e.when(
        try e.binary(.equal, try b.reference(old), e.zero),
        filled,
        occupied,
    ));
    const placed: Placed = .{
        .summary = try b.reference(extended),
        .offset = offset,
        .item = item,
    };
    const extend = try b.bind(extended, try e.call(c.mark_end, &.{ summary, index }), try e.when(
        try e.binary(.equal, index, try c.length(blocks)),
        try placed.append(c, blocks, masks, next),
        try b.bind(grown, try e.call(c.grow_blocks, &.{ blocks, index }), try b.bind(
            widened,
            try e.call(c.grow_words, &.{ masks, index }),
            try placed.append(c, try b.reference(grown), try b.reference(widened), next),
        )),
    ));
    return b.bind(at, try b.pure(try c.index(slot)), try b.bind(
        off,
        try b.pure(try c.offset(slot)),
        try e.when(try e.binary(.less, index, try c.length(blocks)), replace, extend),
    ));
}

const Placed = struct {
    summary: Id,
    offset: Id,
    item: Id,

    fn append(self: Placed, c: Context, blocks: Id, masks: Id, next: anytype) Error!Id {
        return next.build(c, .{
            .blocks = try c.append(blocks, try c.set(c.full, self.offset, self.item)),
            .masks = try c.append(masks, try c.bit(self.offset)),
            .summary = self.summary,
        });
    }
};

const Change = struct { blocks: Id, masks: Id, summary: Id };

fn erasing(c: Context, held: [3]Id, slot: Id, next: anytype) Error!Id {
    const e = c.e;
    const b = e.b;
    const at = try b.variable(e.integer);
    const off = try b.variable(e.integer);
    const rest = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const hollowed = try b.variable(c.d.blocks);
    const marked = try b.variable(c.d.words);
    const index = try b.reference(at);
    const offset = try b.reference(off);
    const unchanged = try next.build(c, .{
        .blocks = held[0],
        .masks = held[1],
        .summary = held[2],
    });
    const kept = try next.build(c, .{
        .blocks = try c.set(try b.reference(hollowed), index, try c.set(
            try b.reference(selected),
            offset,
            c.absent,
        )),
        .masks = try c.set(held[1], index, try b.reference(rest)),
        .summary = held[2],
    });
    const occupied = try b.bind(selected, try b.pure(try e.required(held[0], index)), try b.bind(
        hollowed,
        try b.pure(try c.set(held[0], index, c.hollow)),
        kept,
    ));
    const emptied = try b.bind(marked, try e.call(c.unmark, &.{ held[2], index }), try next.build(
        c,
        .{
            .blocks = try c.set(held[0], index, c.hollow),
            .masks = try c.set(held[1], index, try b.reference(rest)),
            .summary = try b.reference(marked),
        },
    ));
    const remove = try b.bind(rest, try b.pure(try e.binary(
        .integer_bit_and,
        try e.required(held[1], index),
        try e.required(c.holes, offset),
    )), try e.when(try e.binary(.equal, try b.reference(rest), e.zero), emptied, occupied));
    return b.bind(at, try b.pure(try c.index(slot)), try b.bind(
        off,
        try b.pure(try c.offset(slot)),
        try e.when(try e.binary(.less, index, try c.length(held[1])), remove, unchanged),
    ));
}

const Removed = struct {
    remove: Id,
    rest: Id,

    fn build(self: Removed, c: Context, change: Change) Error!Id {
        return c.e.call(self.remove, &.{ self.rest, change.blocks, change.masks, change.summary });
    }
};

fn emitRemove(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const ids = try projection.schema([]const Id, b);
    const parts = try b.schema(.{ .product = &.{ e.integer, ids } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(parts);
    const pair = try b.reference(pair_var);
    const held = [_]Id{
        try e.param(c.remove, 1), try e.param(c.remove, 2), try e.param(c.remove, 3),
    };
    const next: Removed = .{ .remove = c.remove, .rest = try e.field(pair, 1) };
    try b.define(c.remove, try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{try e.param(c.remove, 0)}, 0),
        .cases = &.{
            .{ .variable = nil, .body = try b.pure(try c.store(held[0], held[1], held[2])) },
            .{ .variable = pair_var, .body = try erasing(c, held, try e.field(pair, 0), next) },
        },
    } }));
}

const Walk = enum { remove, scope };

fn ownerWalk(c: Context, comptime kind: Walk) Error!Id {
    const e = c.e;
    const b = e.b;
    const owner = try projection.schema(data.process_state.Owner, b);
    const output = try table.define(b, owner);
    const entry = try b.declare(&.{ c.owners, e.integer }, c.owners, &.{}, &.{});
    const loop = try b.declare(&.{ c.owners, e.integer, output.table }, output.table, &.{}, &.{});
    const parts = try b.schema(.{ .product = &.{ owner, c.owners } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(parts);
    const pair = try b.reference(pair_var);
    const head = try e.field(pair, 0);
    const tail = try e.field(pair, 1);
    const argument = try e.param(loop, 1);
    const prior = try e.param(loop, 2);
    const next = try b.variable(output.table);
    const rewritten = if (kind == .scope) try e.replace(head, 0, argument) else head;
    const append = try b.bind(next, try e.call(output.append, &.{ prior, rewritten }), try e.call(
        loop,
        &.{ tail, argument, try b.reference(next) },
    ));
    const skip = try e.call(loop, &.{ tail, argument, prior });
    const kept = try b.bind(next, try e.call(output.append, &.{ prior, head }), try e.call(
        loop,
        &.{ tail, argument, try b.reference(next) },
    ));
    const visit = switch (kind) {
        .remove => try e.when(try e.binary(.equal, try e.field(head, 1), argument), skip, kept),
        .scope => try e.when(try e.binary(.less, argument, try e.field(head, 0)), append, kept),
    };
    try b.define(loop, try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{try e.param(loop, 0)}, 0),
        .cases = &.{
            .{ .variable = nil, .body = try b.pure(prior) },
            .{ .variable = pair_var, .body = visit },
        },
    } }));
    const collected = try b.variable(output.table);
    try b.define(entry, try b.bind(collected, try e.call(loop, &.{
        try e.param(entry, 0), try e.param(entry, 1), try output.empty(b),
    }), try e.call(output.to_sequence, &.{try b.reference(collected)})));
    return entry;
}

fn emitHeld(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const owner = try projection.schema(data.process_state.Owner, b);
    const output = try table.define(b, owner);
    const loop = try b.declare(&.{ c.owners, c.d.words, output.table }, output.table, &.{}, &.{});
    const parts = try b.schema(.{ .product = &.{ owner, c.owners } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(parts);
    const pair = try b.reference(pair_var);
    const head = try e.field(pair, 0);
    const tail = try e.field(pair, 1);
    const masks = try e.param(loop, 1);
    const prior = try e.param(loop, 2);
    const next = try b.variable(output.table);
    const at = try b.variable(e.integer);
    const slot = try e.field(head, 1);
    const skip = try e.call(loop, &.{ tail, masks, prior });
    const kept = try b.bind(next, try e.call(output.append, &.{ prior, head }), try e.call(
        loop,
        &.{ tail, masks, try b.reference(next) },
    ));
    const bound = try e.when(try e.binary(.equal, try e.binary(
        .integer_bit_and,
        try e.required(masks, try b.reference(at)),
        try c.bit(try c.offset(slot)),
    ), e.zero), skip, kept);
    const visit = try b.bind(at, try b.pure(try c.index(slot)), try e.when(
        try e.binary(.less, try b.reference(at), try c.length(masks)),
        bound,
        skip,
    ));
    try b.define(loop, try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{try e.param(loop, 0)}, 0),
        .cases = &.{
            .{ .variable = nil, .body = try b.pure(prior) },
            .{ .variable = pair_var, .body = visit },
        },
    } }));
    const collected = try b.variable(output.table);
    const owners = try e.param(c.held, 0);
    try b.define(c.held, try e.when(try c.none(owners), try b.pure(owners), try b.bind(
        collected,
        try e.call(loop, &.{ owners, try e.param(c.held, 1), try output.empty(b) }),
        try e.call(output.to_sequence, &.{try b.reference(collected)}),
    )));
}

const Unpacked = struct {
    position: Id,
    scope: Id,
    blocks: Id,
    owners: Id,
    masks: Id,
    summary: Id,

    fn init(c: Context) Error!Unpacked {
        const b = c.e.b;
        return .{
            .position = try b.variable(c.e.integer),
            .scope = try b.variable(c.e.integer),
            .blocks = try b.variable(c.d.blocks),
            .owners = try b.variable(c.owners),
            .masks = try b.variable(c.d.words),
            .summary = try b.variable(c.d.words),
        };
    }
    fn unpack(self: Unpacked, c: Context, frame: Id, body: Id) Error!Id {
        return c.e.b.term(.{ .unpack_product = .{
            .value = frame,
            .variables = &.{
                self.position, self.scope, self.blocks, self.owners, self.masks, self.summary,
            },
            .body = body,
        } });
    }
    fn rebuild(self: Unpacked, c: Context, change: Change, owners: Id) Error!Id {
        const b = c.e.b;
        return c.e.tuple(c.d.schema, &.{
            try b.reference(self.position),
            try b.reference(self.scope),
            change.blocks,
            owners,
            change.masks,
            change.summary,
        });
    }
    fn held(self: Unpacked) Stored {
        return .{ .blocks = self.blocks, .masks = self.masks, .summary = self.summary };
    }
};

const Stored = struct {
    blocks: Id,
    masks: Id,
    summary: Id,

    fn init(c: Context) Error!Stored {
        const b = c.e.b;
        return .{
            .blocks = try b.variable(c.d.blocks),
            .masks = try b.variable(c.d.words),
            .summary = try b.variable(c.d.words),
        };
    }
    fn unpack(self: Stored, c: Context, store: Id, body: Id) Error!Id {
        return c.e.b.term(.{ .unpack_product = .{
            .value = store,
            .variables = &.{ self.blocks, self.masks, self.summary },
            .body = body,
        } });
    }
    fn change(self: Stored, c: Context) Error!Change {
        const held = try self.arguments(c);
        return .{ .blocks = held[0], .masks = held[1], .summary = held[2] };
    }
    fn arguments(self: Stored, c: Context) Error![3]Id {
        const b = c.e.b;
        return .{
            try b.reference(self.blocks),
            try b.reference(self.masks),
            try b.reference(self.summary),
        };
    }
};

const Rebuilt = struct {
    parts: Unpacked,
    owners: Id,

    fn build(self: Rebuilt, c: Context, change: Change) Error!Id {
        return c.e.b.pure(try self.parts.rebuild(c, change, self.owners));
    }
};

fn emitSlotUpdates(c: Context, without: Id, establish: Id) Error!void {
    const e = c.e;
    const b = e.b;
    inline for (.{ c.d.write, c.d.write_raw, c.d.clear }, 0..) |function, kind| {
        const slot = try e.param(function, 1);
        const parts = try Unpacked.init(c);
        const held = try parts.held().arguments(c);
        const prior = try b.reference(parts.owners);
        const update: Update = .{
            .parts = parts,
            .held = held,
            .slot = slot,
            .item = if (kind == 2) null else try e.variant(c.d.slot, kind + 1, try e.param(
                function,
                2,
            )),
        };
        const removed = try b.variable(c.owners);
        const changed = try b.variable(c.owners);
        const established = try b.variable(c.owners);
        const unowned = try e.when(
            try c.none(prior),
            try update.build(c, prior),
            try b.bind(removed, try e.call(without, &.{ prior, slot }), try update.build(
                c,
                try b.reference(removed),
            )),
        );
        const body = if (kind == 0) try e.when(try e.binary(
            .equal,
            try c.tag(try e.field(try e.param(function, 2), 1)),
            try b.constant(u64, @backingInt(data.graph.ValueTag.owned)),
        ), try b.bind(changed, try e.when(
            try c.none(prior),
            try b.pure(prior),
            try e.call(without, &.{ prior, slot }),
        ), try b.bind(established, try e.call(establish, &.{
            try b.reference(changed), try b.reference(parts.scope), slot,
        }), try update.build(c, try b.reference(established)))), unowned) else unowned;
        try b.define(function, try parts.unpack(c, try e.param(function, 0), body));
    }
}

const Update = struct {
    parts: Unpacked,
    held: [3]Id,
    slot: Id,
    item: ?Id,

    fn build(self: Update, c: Context, owners: Id) Error!Id {
        const next: Rebuilt = .{ .parts = self.parts, .owners = owners };
        return if (self.item) |item|
            putting(c, self.held, self.slot, item, next)
        else
            erasing(c, self.held, self.slot, next);
    }
};

fn emitCommon(c: Context, rescope: Id) Error!void {
    const e = c.e;
    const d = c.d;
    const scopes = try projection.schema([]const data.activation.CustodyScope, e.b);
    const common = try e.b.declare(&.{ scopes, e.integer, e.integer }, e.integer, &.{}, &.{});
    const definitions = try e.param(common, 0);
    const old = try e.param(common, 1);
    const target = try e.param(common, 2);
    const old_parent = try e.payload(try e.field(try e.required(definitions, old), 0), 1);
    const new_parent = try e.payload(try e.field(try e.required(definitions, target), 0), 1);
    try e.b.define(common, try e.when(
        try e.binary(.equal, old, target),
        try e.b.pure(old),
        try e.when(
            try e.binary(.less, old, target),
            try e.call(common, &.{ definitions, old, new_parent }),
            try e.call(common, &.{ definitions, old_parent, target }),
        ),
    ));
    const destination = try e.param(d.scope, 2);
    const parts = try Unpacked.init(c);
    const ancestor = try e.b.variable(e.integer);
    const changed = try e.b.variable(c.owners);
    const rescoped = try e.tuple(d.schema, &.{
        try e.b.reference(parts.position),
        destination,
        try e.b.reference(parts.blocks),
        try e.b.reference(changed),
        try e.b.reference(parts.masks),
        try e.b.reference(parts.summary),
    });
    try e.b.define(d.scope, try parts.unpack(c, try e.param(d.scope, 0), try e.b.bind(
        ancestor,
        try e.call(common, &.{
            try e.param(d.scope, 1), try e.b.reference(parts.scope), destination,
        }),
        try e.b.bind(changed, try e.call(rescope, &.{
            try e.b.reference(parts.owners), try e.b.reference(ancestor),
        }), try e.b.pure(rescoped)),
    )));
}

fn emitDrop(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const parts = try Unpacked.init(c);
    const changed = try b.variable(c.d.store);
    const stored = try Stored.init(c);
    const owners = try b.variable(c.owners);
    const held = try parts.held().arguments(c);
    const selected = try e.param(c.d.drop, 1);
    const removal = try e.call(c.remove, &.{ selected, held[0], held[1], held[2] });
    const body = try b.bind(changed, removal, try stored.unpack(
        c,
        try b.reference(changed),
        try b.bind(owners, try e.call(c.held, &.{
            try b.reference(parts.owners), try b.reference(stored.masks),
        }), try b.pure(try parts.rebuild(c, try stored.change(c), try b.reference(owners)))),
    ));
    try b.define(c.d.drop, try e.when(
        try c.none(selected),
        try b.pure(try e.param(c.d.drop, 0)),
        try parts.unpack(c, try e.param(c.d.drop, 0), body),
    ));
}

const Scan = struct {
    taken: Id,
    masks: Id,

    fn init(c: Context, acc: Id, result: Id) Error!Scan {
        const e = c.e;
        const b = e.b;
        const shared = [_]Id{ c.d.blocks, c.d.words, c.d.words, e.integer, e.integer, e.integer };
        return .{
            .taken = try b.declare(&(shared ++ [_]Id{acc}), result, &.{}, &.{}),
            .masks = try b.declare(
                &(shared ++ [_]Id{ e.integer, e.integer, acc }),
                result,
                &.{},
                &.{},
            ),
        };
    }
    fn start(self: Scan, c: Context, held: [3]Id, acc: Id, visitor: anytype) Error!Id {
        const e = c.e;
        const b = e.b;
        const nil = try b.variable(e.unit);
        const first = try b.variable(e.integer);
        const word = try b.reference(first);
        const optional = try b.schema(.{ .sum = &.{ e.unit, e.integer } });
        return b.term(.{ .match_sum = .{
            .value = try b.primitive(optional, .sequence_get, &.{ held[2], e.zero }, 0),
            .cases = &.{
                .{ .variable = nil, .body = try visitor.finish(c, acc) },
                .{ .variable = first, .body = try e.call(self.taken, &.{
                    held[0],
                    held[1],
                    held[2],
                    try c.length(held[2]),
                    try e.binary(.integer_bit_and, word, c.low),
                    word,
                    acc,
                }) },
            },
        } });
    }
};

const Cursor = struct {
    scan: Scan,
    blocks: Id,
    masks: Id,
    summary: Id,
    remaining: Id,
    base: Id,
    word: Id,
    acc: Id,

    fn of(c: Context, scan: Scan, function: Id, extra: usize) Error!Cursor {
        const e = c.e;
        return .{
            .scan = scan,
            .blocks = try e.param(function, 0),
            .masks = try e.param(function, 1),
            .summary = try e.param(function, 2),
            .remaining = try e.param(function, 3),
            .base = try e.param(function, 4),
            .word = try e.param(function, 5),
            .acc = try e.param(function, 6 + extra),
        };
    }
};

fn Visit(comptime Visitor: type) type {
    return struct {
        cursor: Cursor,
        visitor: Visitor,
        slot: Id,
        number: Id,
        block: Id,
        offset: Id,
        word: Id,
        mask: Id,
        zero: Id,
        one: Id,

        const Self = @This();

        fn accumulator(self: Self) Id {
            return self.cursor.acc;
        }
        fn next(self: Self, c: Context, acc: Id) Error!Id {
            const e = c.e;
            const s = self.cursor;
            const words = try e.call(s.scan.taken, &.{
                s.blocks, s.masks, s.summary, s.remaining, s.base, self.word, acc,
            });
            const masks = try e.call(s.scan.masks, &.{
                s.blocks,  s.masks,    s.summary, s.remaining, s.base,
                self.word, self.block, self.mask, acc,
            });
            const exhausted = try e.when(
                try e.binary(.equal, self.word, s.base),
                try advance(c, s, self.visitor, acc, self.one),
                words,
            );
            return e.when(try e.binary(.equal, self.mask, self.zero), exhausted, masks);
        }
    };
}

fn advance(c: Context, cursor: Cursor, visitor: anytype, acc: Id, one: Id) Error!Id {
    const e = c.e;
    const b = e.b;
    const entry = try b.variable(e.integer);
    const word = try b.reference(entry);
    const later = try e.binary(.integer_sub, cursor.remaining, one);
    const next = try c.position(cursor.summary, later);
    const last = try e.binary(.equal, cursor.remaining, one);
    return e.when(last, try visitor.finish(c, acc), try b.bind(
        entry,
        try b.pure(try e.required(cursor.summary, next)),
        try e.call(cursor.scan.taken, &.{
            cursor.blocks,
            cursor.masks,
            cursor.summary,
            later,
            try e.binary(.integer_bit_and, word, c.low),
            word,
            acc,
        }),
    ));
}

fn visitLowest(
    c: Context,
    cursor: Cursor,
    visitor: anytype,
    block: Id,
    mask: Id,
    word: Id,
    modulus: Id,
) Error!Id {
    const e = c.e;
    const b = e.b;
    const below = try b.variable(e.integer);
    const at = try b.variable(e.integer);
    const zero = try b.variable(e.integer);
    const one = try b.variable(e.integer);
    const offset = try b.reference(at);
    const visited = try visitor.visit(c, Visit(@TypeOf(visitor)){
        .cursor = cursor,
        .visitor = visitor,
        .slot = try e.required(try e.required(cursor.blocks, block), offset),
        .number = try e.binary(.integer_add, try c.first(block), offset),
        .block = block,
        .offset = offset,
        .word = word,
        .mask = try e.binary(.integer_bit_and, mask, try b.reference(below)),
        .zero = try b.reference(zero),
        .one = try b.reference(one),
    });
    return b.bind(one, try b.pure(e.one), try b.bind(zero, try b.pure(e.zero), try b.bind(
        below,
        try b.pure(try e.binary(.integer_sub, mask, try b.reference(one))),
        try b.bind(at, try b.pure(try c.ordinal(try e.binary(
            .integer_bit_xor,
            mask,
            try b.reference(below),
        ), modulus)), visited),
    )));
}

fn emitTake(c: Context, words: Cursor, visitor: anytype) Error!Id {
    const e = c.e;
    const b = e.b;
    const below = try b.variable(e.integer);
    const block = try b.variable(e.integer);
    const mask = try b.variable(e.integer);
    const modulus = try b.variable(e.integer);
    const index = try e.binary(.integer_add, words.base, try c.summaryOrdinal(try e.binary(
        .integer_bit_xor,
        words.word,
        try b.reference(below),
    ), try b.reference(modulus)));
    return b.bind(modulus, try b.pure(c.modulus), try b.bind(below, try b.pure(try e.binary(
        .integer_sub,
        words.word,
        c.step,
    )), try b.bind(block, try b.pure(index), try b.bind(mask, try b.pure(try e.required(
        words.masks,
        try b.reference(block),
    )), try visitLowest(
        c,
        words,
        visitor,
        try b.reference(block),
        try b.reference(mask),
        try e.binary(.integer_bit_and, words.word, try b.reference(below)),
        try b.reference(modulus),
    )))));
}

fn emitScan(c: Context, scan: Scan, visitor: anytype) Error!void {
    const e = c.e;
    const b = e.b;
    try b.define(scan.taken, try emitTake(c, try Cursor.of(c, scan, scan.taken, 0), visitor));
    const masks = try Cursor.of(c, scan, scan.masks, 2);
    try b.define(scan.masks, try visitLowest(
        c,
        masks,
        visitor,
        try e.param(scan.masks, 6),
        try e.param(scan.masks, 7),
        masks.word,
        c.modulus,
    ));
}

fn emitEstablish(e: Author) Error!Id {
    const b = e.b;
    const owner = try projection.schema(data.process_state.Owner, b);
    const owners = try projection.schema([]const data.process_state.Owner, b);
    const output = try table.define(b, owner);
    const entry = try b.declare(&.{ owners, e.integer, e.integer }, owners, &.{}, &.{});
    const loop = try b.declare(&.{
        owners, owner, e.boolean, output.table,
    }, output.table, &.{}, &.{});
    const parts = try b.schema(.{ .product = &.{ owner, owners } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(parts);
    const pair = try b.reference(pair_var);
    const head = try e.field(pair, 0);
    const tail = try e.field(pair, 1);
    const new = try e.param(loop, 1);
    const pending = try e.param(loop, 2);
    const prior = try e.param(loop, 3);
    const next = try b.variable(output.table);
    const inserted = try b.variable(output.table);
    const append_head = try b.bind(next, try e.call(output.append, &.{ prior, head }), try e.call(
        loop,
        &.{ tail, new, pending, try b.reference(next) },
    ));
    const first = try e.call(output.append, &.{ prior, new });
    const insert_first = try b.bind(inserted, first, try b.bind(
        next,
        try e.call(output.append, &.{ try b.reference(inserted), head }),
        try e.call(loop, &.{ tail, new, try b.constant(bool, false), try b.reference(next) }),
    ));
    try b.define(loop, try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{try e.param(loop, 0)}, 0),
        .cases = &.{
            .{ .variable = nil, .body = try e.when(
                pending,
                try e.call(output.append, &.{ prior, new }),
                try b.pure(prior),
            ) },
            .{ .variable = pair_var, .body = try e.when(pending, try e.when(try e.binary(
                .equal,
                try e.field(head, 0),
                try e.field(new, 0),
            ), append_head, insert_first), append_head) },
        },
    } }));
    const collected = try b.variable(output.table);
    try b.define(entry, try b.bind(collected, try e.call(loop, &.{
        try e.param(entry, 0),
        try e.tuple(owner, &.{ try e.param(entry, 1), try e.param(entry, 2) }),
        try b.constant(bool, true),
        try output.empty(b),
    }), try e.call(output.to_sequence, &.{try b.reference(collected)})));
    return entry;
}

fn emitLoop(e: Author, owners: Id, d: Definition) Error!void {
    const value = try projection.schema(data.graph.Value, e.b);
    const output = try table.define(e.b, value);
    const loop = try e.b.declare(&.{ d.schema, owners, output.table }, output.table, &.{}, &.{});
    const frame = try e.param(loop, 0);
    const prior = try e.param(loop, 2);
    const pair_type = try e.b.schema(.{ .product = &.{
        try projection.schema(data.process_state.Owner, e.b), owners,
    } });
    const popped = try e.b.schema(.{ .sum = &.{ e.unit, pair_type } });
    const nil = try e.b.variable(e.unit);
    const pair_var = try e.b.variable(pair_type);
    const pair = try e.b.reference(pair_var);
    const selected = try e.b.variable(value);
    const appended = try e.b.variable(output.table);
    try e.b.define(loop, try e.b.term(.{ .match_sum = .{ .value = try e.b.primitive(
        popped,
        .sequence_pop,
        &.{try e.param(loop, 1)},
        0,
    ), .cases = &.{
        .{ .variable = nil, .body = try e.b.pure(prior) },
        .{ .variable = pair_var, .body = try e.b.bind(selected, try e.call(d.read, &.{
            frame, try e.field(try e.field(pair, 0), 1),
        }), try e.b.bind(appended, try e.call(
            output.append,
            &.{ prior, try e.b.reference(selected) },
        ), try e.call(loop, &.{ frame, try e.field(pair, 1), try e.b.reference(appended) }))) },
    } } }));
    const collected = try e.b.variable(output.table);
    const input = try e.param(d.discards, 0);
    try e.b.define(d.discards, try e.b.bind(collected, try e.call(loop, &.{
        input, try e.field(input, 3), try output.empty(e.b),
    }), try e.call(output.to_sequence, &.{try e.b.reference(collected)})));
}

const SlotCases = struct {
    absent: Id,
    value: Id,
    scalar: Id,

    fn init(c: Context) Error!SlotCases {
        const b = c.e.b;
        return .{
            .absent = try b.variable(c.e.unit),
            .value = try b.variable(try projection.schema(data.graph.Value, b)),
            .scalar = try b.variable(try projection.schema(Scalar, b)),
        };
    }
    fn match(self: SlotCases, c: Context, slot: Id, absent: Id, value: Id, scalar: Id) Error!Id {
        return c.e.b.term(.{ .match_sum = .{ .value = slot, .cases = &.{
            .{ .variable = self.absent, .body = absent },
            .{ .variable = self.value, .body = value },
            .{ .variable = self.scalar, .body = scalar },
        } } });
    }
};

fn emitScalars(c: Context, scalar: @import("scalar.zig").Definition) Error!Id {
    const e = c.e;
    const b = e.b;
    const value = try projection.schema(data.graph.Value, b);
    const raw_type = try projection.schema(Scalar, b);
    const body_schema = b.schemas.items[@intCast(value)].product[1];
    const pack = try b.declare(&.{raw_type}, value, &.{}, &.{});
    const bytes = try b.variable(try projection.schema([8]u8, b));
    const raw = try e.param(pack, 0);
    try b.define(pack, try b.bind(bytes, try e.call(
        scalar.encode,
        &.{try e.field(raw, 1)},
    ), try b.pure(try e.tuple(value, &.{ try e.field(raw, 0), try e.variant(
        body_schema,
        0,
        try b.reference(bytes),
    ) }))));
    inline for (.{ c.d.read, c.d.read_raw }, 0..) |function, kind| {
        const cases = try SlotCases.init(c);
        const generic = try b.reference(cases.value);
        const retained = try b.reference(cases.scalar);
        const ordinary = if (kind == 1) try e.call(scalar.decode, &.{
            try e.payload(try e.field(generic, 1), 0),
        }) else try b.pure(generic);
        const direct = if (kind == 1)
            try b.pure(try e.field(retained, 1))
        else
            try e.call(pack, &.{retained});
        const at = try e.param(function, 1);
        const slot = try e.required(try e.required(
            try e.field(try e.param(function, 0), @backingInt(Field.bindings)),
            try c.index(at),
        ), try c.offset(at));
        try b.define(function, try cases.match(c, slot, try e.fail(), ordinary, direct));
    }
    return pack;
}

fn emitSlotAccess(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const at = try e.param(c.d.take, 1);
    const found = try b.variable(c.d.slot);
    const slot = try b.reference(found);
    try b.define(c.d.take, try b.bind(found, try b.pure(try e.required(try e.required(
        try e.field(try e.param(c.d.take, 0), @backingInt(Field.bindings)),
        try c.index(at),
    ), try c.offset(at))), try e.when(
        try e.binary(.equal, try c.tag(slot), e.zero),
        try e.fail(),
        try b.pure(slot),
    )));
    const cases = try SlotCases.init(c);
    const frame = try e.param(c.d.put, 0);
    const target = try e.param(c.d.put, 1);
    try b.define(c.d.put, try cases.match(
        c,
        try e.param(c.d.put, 2),
        try e.fail(),
        try e.call(c.d.write, &.{ frame, target, try b.reference(cases.value) }),
        try e.call(c.d.write_raw, &.{ frame, target, try b.reference(cases.scalar) }),
    ));
}

const Projected = struct {
    pack: Id,
    binding: Id,

    fn visit(self: Projected, c: Context, at: anytype) Error!Id {
        const e = c.e;
        const b = e.b;
        const cases = try SlotCases.init(c);
        const converted = try b.variable(try projection.schema(data.graph.Value, b));
        const value = try at.next(c, try c.append(at.accumulator(), try e.tuple(self.binding, &.{
            at.number, try b.reference(cases.value),
        })));
        const scalar = try b.bind(converted, try e.call(self.pack, &.{
            try b.reference(cases.scalar),
        }), try at.next(c, try c.append(at.accumulator(), try e.tuple(self.binding, &.{
            at.number, try b.reference(converted),
        }))));
        return cases.match(c, at.slot, try e.fail(), value, scalar);
    }
    fn finish(_: Projected, c: Context, acc: Id) Error!Id {
        return c.e.b.pure(acc);
    }
};

fn emitProjection(c: Context, pack: Id) Error!void {
    const e = c.e;
    const b = e.b;
    const binding = try projection.schema(data.process_state.Binding, b);
    const bindings = try projection.schema([]const data.process_state.Binding, b);
    try emitFill(c, bindings);
    const visitor: Projected = .{ .pack = pack, .binding = binding };
    const scan = try Scan.init(c, bindings, bindings);
    try emitScan(c, scan, visitor);
    const parts = try Unpacked.init(c);
    const collected = try b.variable(bindings);
    try b.define(c.d.to_public, try parts.unpack(c, try e.param(c.d.to_public, 0), try b.bind(
        collected,
        try scan.start(
            c,
            try parts.held().arguments(c),
            try e.literal([]const data.process_state.Binding, &.{}),
            visitor,
        ),
        try b.pure(try e.tuple(c.d.public, &.{
            try b.reference(parts.position),
            try b.reference(parts.scope),
            try b.reference(collected),
            try b.reference(parts.owners),
        })),
    )));
}

fn emitFlush(c: Context) Error!Id {
    const e = c.e;
    const b = e.b;
    const flush = try b.declare(&.{
        c.d.store, e.integer, c.d.block, e.integer,
    }, c.d.store, &.{}, &.{});
    const index = try e.param(flush, 1);
    const mask = try e.param(flush, 3);
    const stored = try Stored.init(c);
    const grown = try b.variable(c.d.blocks);
    const widened = try b.variable(c.d.words);
    const marked = try b.variable(c.d.words);
    const placed = try c.store(
        try c.append(try b.reference(grown), try e.param(flush, 2)),
        try c.append(try b.reference(widened), mask),
        try b.reference(marked),
    );
    const held = try stored.arguments(c);
    const grow = try b.bind(marked, try e.call(c.mark_end, &.{ held[2], index }), try b.bind(
        grown,
        try e.call(c.grow_blocks, &.{ held[0], index }),
        try b.bind(widened, try e.call(c.grow_words, &.{ held[1], index }), try b.pure(placed)),
    ));
    try b.define(flush, try e.when(
        try e.binary(.equal, mask, e.zero),
        try b.pure(try e.param(flush, 0)),
        try stored.unpack(c, try e.param(flush, 0), grow),
    ));
    return flush;
}

fn emitFill(c: Context, bindings: Id) Error!void {
    const e = c.e;
    const b = e.b;
    const flush = try emitFlush(c);
    const fill = try b.declare(&.{
        bindings, e.integer, c.d.store, e.integer, c.d.block, e.integer,
    }, c.d.store, &.{}, &.{});
    const list = try e.param(fill, 0);
    const remaining = try e.param(fill, 1);
    const store = try e.param(fill, 2);
    const current = try e.param(fill, 3);
    const block = try e.param(fill, 4);
    const mask = try e.param(fill, 5);
    const selected = try b.variable(try projection.schema(data.process_state.Binding, b));
    const at = try b.variable(e.integer);
    const flushed = try b.variable(c.d.store);
    const binding = try b.reference(selected);
    const slot = try e.field(binding, 0);
    const offset = try c.offset(slot);
    const item = try e.variant(c.d.slot, 1, try e.field(binding, 1));
    const after = try c.fewer(remaining);
    const widened = try e.binary(.integer_bit_or, mask, try c.bit(offset));
    const same = try e.call(fill, &.{
        list, after, store, current, try c.set(block, offset, item), widened,
    });
    const restarted = try e.call(fill, &.{
        list,
        after,
        try b.reference(flushed),
        try b.reference(at),
        try c.set(c.full, offset, item),
        try c.bit(offset),
    });
    const started = try b.bind(flushed, try e.call(flush, &.{
        store, current, block, mask,
    }), restarted);
    const visit = try b.bind(at, try b.pure(try c.index(slot)), try e.when(
        try e.binary(.equal, try b.reference(at), current),
        same,
        try e.when(try e.binary(.less, try b.reference(at), current), try e.fail(), started),
    ));
    try b.define(fill, try e.when(
        try c.done(remaining),
        try e.call(flush, &.{ store, current, block, mask }),
        try b.bind(selected, try b.pure(try e.required(list, try c.position(
            list,
            remaining,
        ))), visit),
    ));
    const input = try e.param(c.d.from_public, 0);
    const filled = try b.variable(c.d.store);
    const result = try Stored.init(c);
    const listed = try e.field(input, 2);
    const empty = try c.store(
        try e.literal([]const []const Slot, &.{}),
        try e.literal([]const u64, &.{}),
        try e.literal([]const u64, &.{}),
    );
    try b.define(c.d.from_public, try b.bind(filled, try e.call(fill, &.{
        listed, try c.length(listed), empty, e.zero, c.full, e.zero,
    }), try result.unpack(c, try b.reference(filled), try b.pure(try e.tuple(c.d.schema, &.{
        try e.field(input, 0),
        try e.field(input, 1),
        try b.reference(result.blocks),
        try e.field(input, 3),
        try b.reference(result.masks),
        try b.reference(result.summary),
    })))));
}

const Aliased = struct {
    fn visit(_: Aliased, c: Context, at: anytype) Error!Id {
        const e = c.e;
        const b = e.b;
        const cases = try SlotCases.init(c);
        const body = try e.field(try b.reference(cases.value), 1);
        const blob = @backingInt(data.graph.ValueTag.blob);
        const skip = try at.next(c, at.accumulator());
        const same = try e.when(try e.binary(
            .equal,
            try e.field(try e.payload(body, blob), 0),
            at.accumulator(),
        ), try b.pure(try b.constant(bool, true)), skip);
        const value = try e.when(
            try e.binary(.equal, try c.tag(body), try b.constant(u64, blob)),
            same,
            skip,
        );
        return cases.match(c, at.slot, try e.fail(), value, skip);
    }
    fn finish(_: Aliased, c: Context, _: Id) Error!Id {
        return c.e.b.pure(try c.e.b.constant(bool, false));
    }
};

fn emitAliases(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const scan = try Scan.init(c, e.integer, e.boolean);
    try emitScan(c, scan, Aliased{});
    const parts = try Unpacked.init(c);
    try b.define(c.d.aliases, try parts.unpack(c, try e.param(c.d.aliases, 0), try scan.start(
        c,
        try parts.held().arguments(c),
        try e.param(c.d.aliases, 1),
        Aliased{},
    )));
}

const Walked = struct {
    walk: Id,
    refs: Id,

    fn visit(self: Walked, c: Context, at: anytype) Error!Id {
        const e = c.e;
        const b = e.b;
        const cases = try SlotCases.init(c);
        const walked = try b.variable(self.refs);
        const skip = try at.next(c, at.accumulator());
        const value = try b.bind(walked, try e.call(self.walk, &.{
            try b.reference(cases.value), at.accumulator(),
        }), try at.next(c, try b.reference(walked)));
        return cases.match(c, at.slot, try e.fail(), value, skip);
    }
    fn finish(_: Walked, c: Context, acc: Id) Error!Id {
        return c.e.b.pure(acc);
    }
};

const Rebased = struct {
    rebase: Id,
    result: Id,
    outcome: Id,

    fn visit(self: Rebased, c: Context, at: anytype) Error!Id {
        const e = c.e;
        const b = e.b;
        const cases = try SlotCases.init(c);
        const result = try b.variable(self.result);
        const unchanged = try b.variable(e.unit);
        const replacement = try b.variable(try projection.schema(data.graph.Value, b));
        const skip = try at.next(c, at.accumulator());
        const blocks = try e.field(at.accumulator(), 0);
        const moved = try e.tuple(self.outcome, &.{
            try c.set(blocks, at.block, try c.set(
                try e.required(try e.field(at.accumulator(), 0), at.block),
                at.offset,
                try e.variant(c.d.slot, 1, try b.reference(replacement)),
            )),
            try b.constant(bool, true),
            try e.field(at.accumulator(), 2),
        });
        const value = try b.bind(result, try e.call(self.rebase, &.{
            try b.reference(cases.value), try e.field(at.accumulator(), 2),
        }), try b.term(.{ .match_sum = .{ .value = try b.reference(result), .cases = &.{
            .{ .variable = unchanged, .body = skip },
            .{ .variable = replacement, .body = try at.next(c, moved) },
        } } }));
        return cases.match(c, at.slot, try e.fail(), value, skip);
    }
    fn finish(_: Rebased, c: Context, acc: Id) Error!Id {
        return c.e.b.pure(acc);
    }
};

fn emitReferences(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const values = try references.define(data.graph.Value, b);
    const changes = try references.defineValueRebase(b);
    const refs = values.refs.table;
    const walker: Walked = .{ .walk = values.walk, .refs = refs };
    const walk = try Scan.init(c, refs, refs);
    try emitScan(c, walk, walker);
    const walked = try Unpacked.init(c);
    try b.define(c.d.walk_references, try walked.unpack(
        c,
        try e.param(c.d.walk_references, 0),
        try walk.start(
            c,
            try walked.held().arguments(c),
            try e.param(c.d.walk_references, 1),
            walker,
        ),
    ));
    const outcome = try b.schema(.{ .product = &.{ c.d.blocks, e.boolean, changes.map.tree } });
    const rebaser: Rebased = .{
        .rebase = changes.rebase,
        .result = changes.result,
        .outcome = outcome,
    };
    const rebase = try Scan.init(c, outcome, outcome);
    try emitScan(c, rebase, rebaser);
    const frame = try e.param(c.d.rebase_references, 0);
    const mapping = try e.param(c.d.rebase_references, 1);
    const changed = try b.variable(outcome);
    const result = try b.reference(changed);
    const frame_blocks = try e.field(frame, @backingInt(Field.bindings));
    const held = [_]Id{
        frame_blocks,
        try e.field(frame, @backingInt(Field.masks)),
        try e.field(frame, @backingInt(Field.summary)),
    };
    const apply = try b.bind(changed, try rebase.start(c, held, try e.tuple(
        outcome,
        &.{ frame_blocks, try b.constant(bool, false), mapping },
    ), rebaser), try e.when(
        try e.field(result, 1),
        try b.pure(try e.replace(frame, @backingInt(Field.bindings), try e.field(result, 0))),
        try b.pure(frame),
    ));
    try b.define(c.d.rebase_references, try e.when(
        try e.binary(.equal, try c.tag(mapping), e.zero),
        try b.pure(frame),
        apply,
    ));
}

fn emitOccupancy(c: Context) Error!Id {
    const e = c.e;
    const b = e.b;
    const occupancy = try b.declare(&.{ c.d.block, e.integer, e.integer }, e.integer, &.{}, &.{});
    const block = try e.param(occupancy, 0);
    const at = try e.param(occupancy, 1);
    const prior = try e.param(occupancy, 2);
    const counted = try b.variable(e.integer);
    try b.define(occupancy, try e.when(
        try e.binary(.equal, at, c.width),
        try b.pure(prior),
        try b.bind(counted, try e.when(
            try e.binary(.equal, try c.tag(try e.required(block, at)), e.zero),
            try b.pure(prior),
            try b.pure(try e.binary(.integer_bit_or, prior, try c.bit(at))),
        ), try e.call(occupancy, &.{
            block, try e.binary(.integer_add, at, e.one), try b.reference(counted),
        })),
    ));
    return occupancy;
}

const Validity = struct { check: Id, refused: Id };

fn emitSame(c: Context) Error!Id {
    const e = c.e;
    const b = e.b;
    const same = try b.declare(&.{ c.d.words, c.d.words, e.integer }, e.boolean, &.{}, &.{});
    const left = try e.param(same, 0);
    const right = try e.param(same, 1);
    const remaining = try e.param(same, 2);
    const at = try c.position(left, remaining);
    try b.define(same, try e.when(
        try c.done(remaining),
        try b.pure(try b.constant(bool, true)),
        try e.when(try e.binary(
            .equal,
            try e.required(left, at),
            try e.required(right, at),
        ), try e.call(same, &.{ left, right, try c.fewer(remaining) }), try b.pure(
            try b.constant(bool, false),
        )),
    ));
    return same;
}

fn emitValidBlocks(c: Context) Error!Validity {
    const e = c.e;
    const b = e.b;
    const occupancy = try emitOccupancy(c);
    const same = try emitSame(c);
    const check = try b.declare(&.{
        c.d.blocks, c.d.words, c.d.words, e.integer, e.integer, c.d.words,
    }, e.boolean, &.{}, &.{});
    const blocks = try e.param(check, 0);
    const masks = try e.param(check, 1);
    const summary = try e.param(check, 2);
    const width = try e.param(check, 3);
    const remaining = try e.param(check, 4);
    const expected = try e.param(check, 5);
    const index = try b.variable(e.integer);
    const at = try b.reference(index);
    const occupied = try b.variable(e.integer);
    const found = try b.reference(occupied);
    const marked = try b.variable(c.d.words);
    const no = try b.pure(try b.constant(bool, false));
    const fewer = try c.fewer(remaining);
    const skip = try e.call(check, &.{ blocks, masks, summary, width, fewer, expected });
    const extended = try e.call(c.mark_end, &.{ expected, at });
    const next = try b.bind(marked, extended, try e.call(check, &.{
        blocks, masks, summary, width, fewer, try b.reference(marked),
    }));
    const start = try c.first(at);
    const narrow = try e.binary(.less, width, try e.binary(.integer_add, start, c.width));
    const bounded = try e.when(narrow, try e.when(try e.binary(
        .less,
        found,
        try c.bit(try e.binary(.integer_sub, width, start)),
    ), next, no), next);
    const block = try e.required(blocks, at);
    const mask = try e.required(masks, at);
    const exact = try e.when(try e.binary(.equal, found, e.zero), no, try e.when(
        try e.binary(.equal, found, mask),
        bounded,
        no,
    ));
    const filled = try e.when(try e.binary(.equal, try c.length(block), c.width), try b.bind(
        occupied,
        try e.call(occupancy, &.{ block, e.zero, e.zero }),
        exact,
    ), no);
    const visit = try e.when(try c.none(block), try e.when(
        try e.binary(.equal, mask, e.zero),
        skip,
        no,
    ), filled);
    const count = try c.length(expected);
    const closed = try e.when(
        try e.binary(.equal, count, try c.length(summary)),
        try e.call(same, &.{ expected, summary, count }),
        no,
    );
    try b.define(check, try e.when(try c.done(remaining), closed, try b.bind(
        index,
        try b.pure(try c.position(blocks, remaining)),
        visit,
    )));
    return .{ .check = check, .refused = no };
}

fn emitValid(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const validity = try emitValidBlocks(c);
    const check = validity.check;
    const no = validity.refused;
    const frame = try e.param(c.d.valid, 0);
    const slots = try e.param(c.d.valid, 1);
    const frame_blocks = try e.field(frame, @backingInt(Field.bindings));
    const frame_masks = try e.field(frame, @backingInt(Field.masks));
    const frame_summary = try e.field(frame, @backingInt(Field.summary));
    const blocks_count = try c.length(frame_blocks);
    const limit = try e.binary(.integer_div, try e.binary(
        .integer_add,
        slots,
        try b.constant(u64, block_slots - 1),
    ), c.width);
    const oversized = try e.binary(.less, limit, blocks_count);
    try b.define(c.d.valid, try e.when(oversized, no, try e.when(
        try e.binary(.less, c.step, blocks_count),
        no,
        try e.when(
            try e.binary(.equal, try c.length(frame_masks), blocks_count),
            try e.call(check, &.{
                frame_blocks,
                frame_masks,
                frame_summary,
                slots,
                blocks_count,
                try e.literal([]const u64, &.{}),
            }),
            no,
        ),
    )));
}
