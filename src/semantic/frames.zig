//! Guest activation operations over a sequence of blocks of sixteen slots. Wire
//! slot order and lexical owner order are recovered only when projecting the frame.
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const table = @import("table.zig");
const references = @import("references.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;
pub const Field = enum(usize) { position, scope, bindings, owners };
pub const Scalar = struct { schema: Id, bits: u64 };
pub const Slot = union(enum) { absent, value: data.graph.Value, scalar: Scalar };
pub const block_slots = 16;

pub const Definition = struct {
    schema: Id,
    public: Id,
    slot: Id,
    block: Id,
    blocks: Id,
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
    prune: Id,
    drop: Id,
    retain: Id,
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
        });
    }
};

const Context = struct {
    e: Author,
    d: Definition,
    owners: Id,
    width: Id,
    mask: Id,
    absent: Id,
    hollow: Id,
    lookup: Id,
    put: Id,
    erase: Id,
    held: Id,
    place: Id,
    grow: Id,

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
};

pub fn define(b: *source.Builder) Error!Definition {
    const cache = try b.specialization(Definition, "kosmos.semantic.frames/1", 0);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const owners = try projection.schema([]const data.process_state.Owner, b);
    const blocks = try projection.schema([]const []const Slot, b);
    const schema = try b.schema(.{ .product = &.{ e.integer, e.integer, blocks, owners } });
    const keys = try @import("sets.zig").define(b);
    const d = try defineD(e, schema, keys);
    const c: Context = .{
        .e = e,
        .d = d,
        .owners = owners,
        .width = try b.constant(u64, block_slots),
        .mask = try b.constant(u64, block_slots - 1),
        .absent = try e.literal(Slot, .absent),
        .hollow = try e.literal([]const Slot, &.{}),
        .lookup = try b.declare(&.{ blocks, e.integer }, d.slot, &.{}, &.{}),
        .put = try b.declare(&.{ blocks, e.integer, d.slot }, blocks, &.{}, &.{}),
        .erase = try b.declare(&.{ blocks, e.integer }, blocks, &.{}, &.{}),
        .held = try b.declare(&.{ owners, blocks }, owners, &.{}, &.{}),
        .place = try b.declare(&.{ d.block, e.integer, d.slot }, d.block, &.{}, &.{}),
        .grow = try b.declare(&.{ blocks, e.integer }, blocks, &.{}, &.{}),
    };
    try emitPlace(c);
    try emitPad(c, c.grow, c.hollow);
    try emitLookup(c);
    try emitPut(c);
    try emitErase(c);
    const pack = try emitScalars(c, try @import("scalar.zig").define(b));
    try emitProjection(c, pack);
    try emitSlotAccess(c);
    const without = try ownerWalk(c, .remove);
    const rescope = try ownerWalk(c, .scope);
    try emitHeld(c);
    try emitSlotUpdates(c, without, try emitEstablish(e));
    try emitCommon(e, owners, d, rescope);
    try emitPrune(c, keys);
    try emitLoop(e, owners, d);
    try emitAliases(c);
    try emitReferences(c);
    try emitValid(c);
    return cache.finish(b, d);
}

fn defineD(e: Author, schema: Id, keys: @import("sets.zig").Definition) Error!Definition {
    const b = e.b;
    const value = try projection.schema(data.graph.Value, b);
    const public = try projection.schema(data.process_state.Activation, b);
    const scopes = try projection.schema([]const data.activation.CustodyScope, b);
    const live = try projection.schema([]const Id, b);
    const scalar = try projection.schema(Scalar, b);
    const slot = try projection.schema(Slot, b);
    const refs = try references.define(data.graph.Value, b);
    return .{
        .schema = schema,
        .public = public,
        .slot = slot,
        .block = try projection.schema([]const Slot, b),
        .blocks = try projection.schema([]const []const Slot, b),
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
        .prune = try b.declare(&.{ schema, live }, schema, &.{}, &.{}),
        .drop = try b.declare(&.{ schema, live }, schema, &.{}, &.{}),
        .retain = try b.declare(&.{ schema, keys.map.tree }, schema, &.{}, &.{}),
        .discards = try b.declare(
            &.{schema},
            try projection.schema([]const data.graph.Value, b),
            &.{},
            &.{},
        ),
        .aliases = try b.declare(&.{ schema, e.integer }, e.boolean, &.{}, &.{}),
    };
}

fn emitLookup(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const blocks = try e.param(c.lookup, 0);
    const slot = try e.param(c.lookup, 1);
    const at = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const offset = try c.offset(slot);
    const block = try b.reference(selected);
    const found = try e.when(
        try e.binary(.less, offset, try c.length(block)),
        try b.pure(try e.required(block, offset)),
        try b.pure(c.absent),
    );
    const index = try b.reference(at);
    try b.define(c.lookup, try b.bind(at, try b.pure(try c.index(slot)), try e.when(
        try e.binary(.less, index, try c.length(blocks)),
        try b.bind(selected, try b.pure(try e.required(blocks, index)), found),
        try b.pure(c.absent),
    )));
}

fn emitPad(c: Context, pad: Id, element: Id) Error!void {
    const e = c.e;
    const sequence = try e.param(pad, 0);
    const count = try e.param(pad, 1);
    try e.b.define(pad, try e.when(
        try e.binary(.less, try c.length(sequence), count),
        try e.call(pad, &.{ try c.append(sequence, element), count }),
        try e.b.pure(sequence),
    ));
}

fn emitPlace(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const place = c.place;
    const pad = try b.declare(&.{ c.d.block, e.integer }, c.d.block, &.{}, &.{});
    try emitPad(c, pad, c.absent);
    const block = try e.param(place, 0);
    const offset = try e.param(place, 1);
    const item = try e.param(place, 2);
    const padded = try b.variable(c.d.block);
    try b.define(place, try e.when(
        try e.binary(.less, offset, try c.length(block)),
        try b.pure(try c.set(block, offset, item)),
        try b.bind(padded, try e.call(pad, &.{ block, offset }), try b.pure(
            try c.append(try b.reference(padded), item),
        )),
    ));
}

fn emitPut(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const place = c.place;
    const grow = c.grow;
    const blocks = try e.param(c.put, 0);
    const slot = try e.param(c.put, 1);
    const item = try e.param(c.put, 2);
    const at = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const hollow = try b.variable(c.d.blocks);
    const placed = try b.variable(c.d.block);
    const grown = try b.variable(c.d.blocks);
    const started = try b.variable(c.d.block);
    const index = try b.reference(at);
    const offset = try c.offset(slot);
    const replace = try b.bind(selected, try b.pure(try e.required(blocks, index)), try b.bind(
        hollow,
        try b.pure(try c.set(blocks, index, c.hollow)),
        try b.bind(placed, try e.call(place, &.{
            try b.reference(selected), offset, item,
        }), try b.pure(
            try c.set(try b.reference(hollow), index, try b.reference(placed)),
        )),
    ));
    const extend = try b.bind(grown, try e.call(grow, &.{ blocks, index }), try b.bind(
        started,
        try e.call(place, &.{ c.hollow, offset, item }),
        try b.pure(try c.append(try b.reference(grown), try b.reference(started))),
    ));
    try b.define(c.put, try b.bind(at, try b.pure(try c.index(slot)), try e.when(
        try e.binary(.less, index, try c.length(blocks)),
        replace,
        extend,
    )));
}

fn emitErase(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const blocks = try e.param(c.erase, 0);
    const slot = try e.param(c.erase, 1);
    const at = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const hollow = try b.variable(c.d.blocks);
    const index = try b.reference(at);
    const offset = try c.offset(slot);
    const block = try b.reference(selected);
    const cleared = try b.bind(hollow, try b.pure(try c.set(blocks, index, c.hollow)), try b.pure(
        try c.set(try b.reference(hollow), index, try c.set(block, offset, c.absent)),
    ));
    const unchanged = try b.pure(blocks);
    const present = try e.when(
        try e.binary(.equal, try c.tag(try e.required(block, offset)), e.zero),
        unchanged,
        cleared,
    );
    const within = try e.when(
        try e.binary(.less, offset, try c.length(block)),
        present,
        unchanged,
    );
    try b.define(c.erase, try b.bind(at, try b.pure(try c.index(slot)), try e.when(
        try e.binary(.less, index, try c.length(blocks)),
        try b.bind(selected, try b.pure(try e.required(blocks, index)), within),
        try b.pure(blocks),
    )));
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
    const loop = try b.declare(&.{ c.owners, c.d.blocks, output.table }, output.table, &.{}, &.{});
    const parts = try b.schema(.{ .product = &.{ owner, c.owners } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(parts);
    const pair = try b.reference(pair_var);
    const head = try e.field(pair, 0);
    const tail = try e.field(pair, 1);
    const blocks = try e.param(loop, 1);
    const prior = try e.param(loop, 2);
    const next = try b.variable(output.table);
    const found = try b.variable(c.d.slot);
    const kept = try b.bind(next, try e.call(output.append, &.{ prior, head }), try e.call(
        loop,
        &.{ tail, blocks, try b.reference(next) },
    ));
    const lookup = try e.call(c.lookup, &.{ blocks, try e.field(head, 1) });
    const visit = try b.bind(found, lookup, try e.when(
        try e.binary(.equal, try c.tag(try b.reference(found)), e.zero),
        try e.call(loop, &.{ tail, blocks, prior }),
        kept,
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

const Unpacked = struct {
    position: Id,
    scope: Id,
    blocks: Id,
    owners: Id,

    fn init(c: Context) Error!Unpacked {
        const b = c.e.b;
        return .{
            .position = try b.variable(c.e.integer),
            .scope = try b.variable(c.e.integer),
            .blocks = try b.variable(c.d.blocks),
            .owners = try b.variable(c.owners),
        };
    }
    fn unpack(self: Unpacked, c: Context, frame: Id, body: Id) Error!Id {
        return c.e.b.term(.{ .unpack_product = .{
            .value = frame,
            .variables = &.{ self.position, self.scope, self.blocks, self.owners },
            .body = body,
        } });
    }
    fn rebuild(self: Unpacked, c: Context, blocks: Id, owners: Id) Error!Id {
        const b = c.e.b;
        return c.e.tuple(c.d.schema, &.{
            try b.reference(self.position), try b.reference(self.scope), blocks, owners,
        });
    }
};

fn emitSlotUpdates(c: Context, without: Id, establish: Id) Error!void {
    const e = c.e;
    const b = e.b;
    inline for (.{ c.d.write, c.d.write_raw, c.d.clear }, 0..) |function, kind| {
        const slot = try e.param(function, 1);
        const parts = try Unpacked.init(c);
        const changed_blocks = try b.variable(c.d.blocks);
        const changed_owners = try b.variable(c.owners);
        const established = try b.variable(c.owners);
        const blocks = try b.reference(changed_blocks);
        var finish = try b.pure(try parts.rebuild(c, blocks, try b.reference(changed_owners)));
        if (kind == 0) {
            const written = try e.param(function, 2);
            finish = try e.when(try e.binary(
                .equal,
                try c.tag(try e.field(written, 1)),
                try b.constant(u64, @backingInt(data.graph.ValueTag.owned)),
            ), try b.bind(established, try e.call(establish, &.{
                try b.reference(changed_owners), try b.reference(parts.scope), slot,
            }), try b.pure(try parts.rebuild(c, blocks, try b.reference(established)))), finish);
        }
        const prior = try b.reference(parts.owners);
        finish = try b.bind(changed_owners, try e.when(
            try c.none(prior),
            try b.pure(prior),
            try e.call(without, &.{ prior, slot }),
        ), finish);
        const held = try b.reference(parts.blocks);
        const updated = if (kind == 2) try e.call(c.erase, &.{ held, slot }) else try e.call(
            c.put,
            &.{ held, slot, try e.variant(c.d.slot, kind + 1, try e.param(function, 2)) },
        );
        try b.define(function, try parts.unpack(
            c,
            try e.param(function, 0),
            try b.bind(changed_blocks, updated, finish),
        ));
    }
}

fn emitCommon(e: Author, owners: Id, d: Definition, rescope: Id) Error!void {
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
    const input = try e.param(d.scope, 0);
    const destination = try e.param(d.scope, 2);
    const ancestor = try e.b.variable(e.integer);
    const changed = try e.b.variable(owners);
    try e.b.define(d.scope, try e.b.bind(ancestor, try e.call(common, &.{
        try e.param(d.scope, 1), try e.field(input, 1), destination,
    }), try e.b.bind(changed, try e.call(rescope, &.{
        try e.field(input, 3), try e.b.reference(ancestor),
    }), try e.b.pure(try e.replace(
        try e.replace(input, 1, destination),
        3,
        try e.b.reference(changed),
    )))));
}

fn emitPrune(c: Context, sets: @import("sets.zig").Definition) Error!void {
    const e = c.e;
    const b = e.b;
    const remove = try emitRemoveAll(c);
    const keep = try emitKeepBlocks(c, sets);
    inline for (.{ c.d.retain, c.d.drop }, 0..) |function, which| {
        const parts = try Unpacked.init(c);
        const changed = try b.variable(c.d.blocks);
        const owners = try b.variable(c.owners);
        const held = try b.reference(parts.blocks);
        const selected = try e.param(function, 1);
        const blocks = if (which == 0)
            try e.call(keep, &.{ held, selected, try c.length(held) })
        else
            try e.call(remove, &.{ selected, held });
        const body = try parts.unpack(c, try e.param(function, 0), try b.bind(
            changed,
            blocks,
            try b.bind(owners, try e.call(c.held, &.{
                try b.reference(parts.owners), try b.reference(changed),
            }), try b.pure(try parts.rebuild(
                c,
                try b.reference(changed),
                try b.reference(owners),
            ))),
        ));
        try b.define(function, if (which == 0) body else try e.when(
            try c.none(selected),
            try b.pure(try e.param(function, 0)),
            body,
        ));
    }
    const mask = try b.variable(sets.map.tree);
    try b.define(c.d.prune, try b.bind(mask, try e.call(
        sets.from_sequence,
        &.{try e.param(c.d.prune, 1)},
    ), try e.call(c.d.retain, &.{ try e.param(c.d.prune, 0), try b.reference(mask) })));
}

fn emitRemoveAll(c: Context) Error!Id {
    const e = c.e;
    const b = e.b;
    const ids = try projection.schema([]const Id, b);
    const remove = try b.declare(&.{ ids, c.d.blocks }, c.d.blocks, &.{}, &.{});
    const parts = try b.schema(.{ .product = &.{ e.integer, ids } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(parts);
    const pair = try b.reference(pair_var);
    const prior = try e.param(remove, 1);
    const next = try b.variable(c.d.blocks);
    try b.define(remove, try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{try e.param(remove, 0)}, 0),
        .cases = &.{
            .{ .variable = nil, .body = try b.pure(prior) },
            .{ .variable = pair_var, .body = try b.bind(next, try e.call(c.erase, &.{
                prior, try e.field(pair, 0),
            }), try e.call(remove, &.{ try e.field(pair, 1), try b.reference(next) })) },
        },
    } }));
    return remove;
}

fn emitKeepBlocks(c: Context, sets: @import("sets.zig").Definition) Error!Id {
    const e = c.e;
    const b = e.b;
    const keep = try b.declare(&.{ c.d.blocks, sets.map.tree, e.integer }, c.d.blocks, &.{}, &.{});
    const entries = try emitKeepEntries(c, sets);
    const blocks = try e.param(keep, 0);
    const allowed = try e.param(keep, 1);
    const remaining = try e.param(keep, 2);
    const at = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const kept = try b.variable(c.d.blocks);
    const index = try b.reference(at);
    const block = try b.reference(selected);
    const visit = try b.bind(kept, try e.call(entries, &.{
        blocks,
        block,
        allowed,
        index,
        try c.length(block),
        try b.constant(bool, false),
    }), try e.call(keep, &.{ try b.reference(kept), allowed, try c.fewer(remaining) }));
    try b.define(keep, try e.when(try c.done(remaining), try b.pure(blocks), try b.bind(
        at,
        try b.pure(try c.position(blocks, remaining)),
        try b.bind(selected, try b.pure(try e.required(blocks, index)), visit),
    )));
    return keep;
}

fn emitKeepEntries(c: Context, sets: @import("sets.zig").Definition) Error!Id {
    const e = c.e;
    const b = e.b;
    const entries = try b.declare(&.{
        c.d.blocks, c.d.block, sets.map.tree, e.integer, e.integer, e.boolean,
    }, c.d.blocks, &.{}, &.{});
    const blocks = try e.param(entries, 0);
    const block = try e.param(entries, 1);
    const allowed = try e.param(entries, 2);
    const index = try e.param(entries, 3);
    const remaining = try e.param(entries, 4);
    const taken = try e.param(entries, 5);
    const found = try b.variable(e.boolean);
    const hollow = try b.variable(c.d.blocks);
    const at = try b.variable(e.integer);
    const offset = try b.reference(at);
    const after = try c.fewer(remaining);
    const keep = try e.call(entries, &.{ blocks, block, allowed, index, after, taken });
    const cleared = try c.set(block, offset, c.absent);
    const yes = try b.constant(bool, true);
    const remove = try e.when(taken, try e.call(entries, &.{
        blocks, cleared, allowed, index, after, yes,
    }), try b.bind(hollow, try b.pure(try c.set(blocks, index, c.hollow)), try e.call(entries, &.{
        try b.reference(hollow), cleared, allowed, index, after, yes,
    })));
    const slot = try e.binary(.integer_add, try c.first(index), offset);
    const present = try b.bind(found, try e.call(sets.contains, &.{ allowed, slot }), try e.when(
        try b.reference(found),
        keep,
        remove,
    ));
    const visit = try e.when(try e.binary(
        .equal,
        try c.tag(try e.required(block, offset)),
        e.zero,
    ), keep, present);
    try b.define(entries, try e.when(
        try c.done(remaining),
        try e.when(taken, try b.pure(try c.set(blocks, index, block)), try b.pure(blocks)),
        try b.bind(at, try b.pure(try c.position(block, remaining)), visit),
    ));
    return entries;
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

fn emitProjection(c: Context, pack: Id) Error!void {
    const e = c.e;
    const b = e.b;
    const binding = try projection.schema(data.process_state.Binding, b);
    const bindings = try projection.schema([]const data.process_state.Binding, b);
    const output = try table.define(b, binding);
    try emitFill(c, bindings);
    const entries = try b.declare(&.{
        c.d.block, e.integer, e.integer, output.table,
    }, output.table, &.{}, &.{});
    try emitCollectEntries(c, pack, binding, output, entries);
    const collect = try b.declare(
        &.{ c.d.blocks, e.integer, output.table },
        output.table,
        &.{},
        &.{},
    );
    const blocks = try e.param(collect, 0);
    const remaining = try e.param(collect, 1);
    const gathered = try b.variable(output.table);
    const at = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const index = try b.reference(at);
    const block = try b.reference(selected);
    const visit = try b.bind(gathered, try e.call(entries, &.{
        block, try c.first(index), try c.length(block), try e.param(collect, 2),
    }), try e.call(collect, &.{
        blocks, try c.fewer(remaining), try b.reference(gathered),
    }));
    try b.define(collect, try e.when(
        try c.done(remaining),
        try b.pure(try e.param(collect, 2)),
        try b.bind(at, try b.pure(try c.position(blocks, remaining)), try b.bind(
            selected,
            try b.pure(try e.required(blocks, index)),
            visit,
        )),
    ));
    const input = try e.param(c.d.to_public, 0);
    const collected = try b.variable(output.table);
    const published = try b.variable(bindings);
    const projected_blocks = try e.field(input, @backingInt(Field.bindings));
    try b.define(c.d.to_public, try b.bind(collected, try e.call(collect, &.{
        projected_blocks, try c.length(projected_blocks), try output.empty(b),
    }), try b.bind(published, try e.call(
        output.to_sequence,
        &.{try b.reference(collected)},
    ), try b.pure(try e.tuple(c.d.public, &.{
        try e.field(input, 0),
        try e.field(input, 1),
        try b.reference(published),
        try e.field(input, 3),
    })))));
}

fn emitCollectEntries(
    c: Context,
    pack: Id,
    binding: Id,
    output: table.Definition,
    entries: Id,
) Error!void {
    const e = c.e;
    const b = e.b;
    const block = try e.param(entries, 0);
    const base = try e.param(entries, 1);
    const remaining = try e.param(entries, 2);
    const prior = try e.param(entries, 3);
    const cases = try SlotCases.init(c);
    const converted = try b.variable(try projection.schema(data.graph.Value, b));
    const appended = try b.variable(output.table);
    const later = try b.variable(output.table);
    const at = try b.variable(e.integer);
    const after = try c.fewer(remaining);
    const slot = try e.binary(.integer_add, base, try b.reference(at));
    const skip = try e.call(entries, &.{ block, base, after, prior });
    const value = try b.bind(appended, try e.call(output.append, &.{
        prior, try e.tuple(binding, &.{ slot, try b.reference(cases.value) }),
    }), try e.call(entries, &.{ block, base, after, try b.reference(appended) }));
    const scalar = try b.bind(converted, try e.call(pack, &.{
        try b.reference(cases.scalar),
    }), try b.bind(later, try e.call(output.append, &.{
        prior, try e.tuple(binding, &.{ slot, try b.reference(converted) }),
    }), try e.call(entries, &.{ block, base, after, try b.reference(later) })));
    const selected = try e.required(block, try b.reference(at));
    try b.define(entries, try e.when(
        try c.done(remaining),
        try b.pure(prior),
        try b.bind(at, try b.pure(try c.position(block, remaining)), try cases.match(
            c,
            selected,
            skip,
            value,
            scalar,
        )),
    ));
}

fn emitFill(c: Context, bindings: Id) Error!void {
    const e = c.e;
    const b = e.b;
    const place = c.place;
    const grow = c.grow;
    const flush = try b.declare(&.{ c.d.blocks, c.d.block, e.integer }, c.d.blocks, &.{}, &.{});
    const grown = try b.variable(c.d.blocks);
    try b.define(flush, try e.when(
        try c.none(try e.param(flush, 1)),
        try b.pure(try e.param(flush, 0)),
        try b.bind(grown, try e.call(grow, &.{
            try e.param(flush, 0), try e.param(flush, 2),
        }), try b.pure(
            try c.append(try b.reference(grown), try e.param(flush, 1)),
        )),
    ));
    const fill = try b.declare(&.{
        bindings, e.integer, c.d.blocks, c.d.block, e.integer,
    }, c.d.blocks, &.{}, &.{});
    try emitFillLoop(c, fill, flush, place);
    const input = try e.param(c.d.from_public, 0);
    const filled = try b.variable(c.d.blocks);
    const bindings_input = try e.field(input, 2);
    try b.define(c.d.from_public, try b.bind(filled, try e.call(fill, &.{
        bindings_input,
        try c.length(bindings_input),
        try e.literal([]const []const Slot, &.{}),
        c.hollow,
        e.zero,
    }), try b.pure(try e.tuple(c.d.schema, &.{
        try e.field(input, 0),
        try e.field(input, 1),
        try b.reference(filled),
        try e.field(input, 3),
    }))));
}

fn emitFillLoop(c: Context, fill: Id, flush: Id, place: Id) Error!void {
    const e = c.e;
    const b = e.b;
    const bindings = try e.param(fill, 0);
    const remaining = try e.param(fill, 1);
    const blocks = try e.param(fill, 2);
    const block = try e.param(fill, 3);
    const index = try e.param(fill, 4);
    const binding = try e.required(bindings, try c.position(bindings, remaining));
    const slot = try e.field(binding, 0);
    const item = try e.variant(c.d.slot, 1, try e.field(binding, 1));
    const at = try b.variable(e.integer);
    const placed = try b.variable(c.d.block);
    const flushed = try b.variable(c.d.blocks);
    const started = try b.variable(c.d.block);
    const after = try c.fewer(remaining);
    const target = try b.reference(at);
    const put = try e.call(place, &.{ block, try c.offset(slot), item });
    const same = try b.bind(placed, put, try e.call(
        fill,
        &.{ bindings, after, blocks, try b.reference(placed), index },
    ));
    const later = try b.bind(flushed, try e.call(flush, &.{ blocks, block, index }), try b.bind(
        started,
        try e.call(place, &.{ c.hollow, try c.offset(slot), item }),
        try e.call(fill, &.{
            bindings, after, try b.reference(flushed), try b.reference(started), target,
        }),
    ));
    const visit = try b.bind(at, try b.pure(try c.index(slot)), try e.when(
        try e.binary(.equal, target, index),
        same,
        try e.when(try e.binary(.less, target, index), try e.fail(), later),
    ));
    try b.define(fill, try e.when(
        try c.done(remaining),
        try e.call(flush, &.{ blocks, block, index }),
        visit,
    ));
}

fn emitAliases(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const entries = try b.declare(&.{ c.d.block, e.integer, e.integer }, e.boolean, &.{}, &.{});
    const block = try e.param(entries, 0);
    const remaining = try e.param(entries, 1);
    const wanted = try e.param(entries, 2);
    const cases = try SlotCases.init(c);
    const body = try e.field(try b.reference(cases.value), 1);
    const blob = @backingInt(data.graph.ValueTag.blob);
    const skip = try e.call(entries, &.{ block, try c.fewer(remaining), wanted });
    const yes = try b.pure(try b.constant(bool, true));
    const no = try b.pure(try b.constant(bool, false));
    const same = try e.when(try e.binary(
        .equal,
        try e.field(try e.payload(body, blob), 0),
        wanted,
    ), yes, skip);
    const value = try e.when(
        try e.binary(.equal, try c.tag(body), try b.constant(u64, blob)),
        same,
        skip,
    );
    const slot = try e.required(block, try c.position(block, remaining));
    try b.define(entries, try e.when(
        try c.done(remaining),
        no,
        try cases.match(c, slot, skip, value, skip),
    ));
    const scan = try b.declare(&.{ c.d.blocks, e.integer, e.integer }, e.boolean, &.{}, &.{});
    const blocks = try e.param(scan, 0);
    const left = try e.param(scan, 1);
    const target = try e.param(scan, 2);
    const found = try b.variable(e.boolean);
    const selected = try b.variable(c.d.block);
    const current = try b.reference(selected);
    const visit = try b.bind(found, try e.call(entries, &.{
        current, try c.length(current), target,
    }), try e.when(try b.reference(found), yes, try e.call(scan, &.{
        blocks, try c.fewer(left), target,
    })));
    try b.define(scan, try e.when(try c.done(left), no, try b.bind(selected, try b.pure(
        try e.required(blocks, try c.position(blocks, left)),
    ), visit)));
    const frame_blocks = try e.field(try e.param(c.d.aliases, 0), @backingInt(Field.bindings));
    try b.define(c.d.aliases, try e.call(scan, &.{
        frame_blocks,
        try c.length(frame_blocks),
        try e.param(c.d.aliases, 1),
    }));
}

fn emitReferences(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const values = try references.define(data.graph.Value, b);
    const changes = try references.defineValueRebase(b);
    try emitReferenceWalk(c, values);
    const outcome = try b.schema(.{ .product = &.{ c.d.blocks, e.boolean } });
    const rebase = try emitBlockRebase(c, changes, outcome);
    const frame = try e.param(c.d.rebase_references, 0);
    const mapping = try e.param(c.d.rebase_references, 1);
    const changed = try b.variable(outcome);
    const result = try b.reference(changed);
    const frame_blocks = try e.field(frame, @backingInt(Field.bindings));
    const apply = try b.bind(changed, try e.call(rebase, &.{
        frame_blocks,
        mapping,
        try c.length(frame_blocks),
        try b.constant(bool, false),
    }), try e.when(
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

fn emitReferenceWalk(c: Context, values: references.Definition) Error!void {
    const e = c.e;
    const b = e.b;
    const refs = values.refs.table;
    const entries = try b.declare(&.{ c.d.block, e.integer, refs }, refs, &.{}, &.{});
    const block = try e.param(entries, 0);
    const remaining = try e.param(entries, 1);
    const prior = try e.param(entries, 2);
    const cases = try SlotCases.init(c);
    const walked = try b.variable(refs);
    const after = try c.fewer(remaining);
    const skip = try e.call(entries, &.{ block, after, prior });
    const value = try b.bind(walked, try e.call(values.walk, &.{
        try b.reference(cases.value), prior,
    }), try e.call(entries, &.{ block, after, try b.reference(walked) }));
    const slot = try e.required(block, try c.position(block, remaining));
    try b.define(entries, try e.when(
        try c.done(remaining),
        try b.pure(prior),
        try cases.match(c, slot, skip, value, skip),
    ));
    const walk = try b.declare(&.{ c.d.blocks, e.integer, refs }, refs, &.{}, &.{});
    const blocks = try e.param(walk, 0);
    const left = try e.param(walk, 1);
    const gathered = try b.variable(refs);
    const selected = try b.variable(c.d.block);
    const current = try b.reference(selected);
    const visit = try b.bind(gathered, try e.call(entries, &.{
        current, try c.length(current), try e.param(walk, 2),
    }), try e.call(walk, &.{ blocks, try c.fewer(left), try b.reference(gathered) }));
    try b.define(walk, try e.when(
        try c.done(left),
        try b.pure(try e.param(walk, 2)),
        try b.bind(selected, try b.pure(try e.required(
            blocks,
            try c.position(blocks, left),
        )), visit),
    ));
    const frame_blocks = try e.field(
        try e.param(c.d.walk_references, 0),
        @backingInt(Field.bindings),
    );
    try b.define(c.d.walk_references, try e.call(walk, &.{
        frame_blocks,
        try c.length(frame_blocks),
        try e.param(c.d.walk_references, 1),
    }));
}

fn emitBlockRebase(
    c: Context,
    changes: references.ValueRebaseDefinition,
    outcome: Id,
) Error!Id {
    const e = c.e;
    const b = e.b;
    const rebased = try b.schema(.{ .product = &.{ c.d.block, e.boolean } });
    const entries = try emitEntryRebase(c, changes, rebased);
    const rebase = try b.declare(&.{
        c.d.blocks, changes.map.tree, e.integer, e.boolean,
    }, outcome, &.{}, &.{});
    const blocks = try e.param(rebase, 0);
    const mapping = try e.param(rebase, 1);
    const remaining = try e.param(rebase, 2);
    const changed = try e.param(rebase, 3);
    const result = try b.variable(rebased);
    const at = try b.variable(e.integer);
    const selected = try b.variable(c.d.block);
    const index = try b.reference(at);
    const current = try b.reference(selected);
    const moved = try b.reference(result);
    const after = try c.fewer(remaining);
    const visit = try b.bind(result, try e.call(entries, &.{
        current, mapping, try c.length(current), try b.constant(bool, false),
    }), try e.when(try e.field(moved, 1), try e.call(rebase, &.{
        try c.set(blocks, index, try e.field(moved, 0)),
        mapping,
        after,
        try b.constant(bool, true),
    }), try e.call(rebase, &.{ blocks, mapping, after, changed })));
    try b.define(rebase, try e.when(
        try c.done(remaining),
        try b.pure(try e.tuple(outcome, &.{ blocks, changed })),
        try b.bind(at, try b.pure(try c.position(blocks, remaining)), try b.bind(
            selected,
            try b.pure(try e.required(blocks, index)),
            visit,
        )),
    ));
    return rebase;
}

fn emitEntryRebase(
    c: Context,
    changes: references.ValueRebaseDefinition,
    rebased: Id,
) Error!Id {
    const e = c.e;
    const b = e.b;
    const entries = try b.declare(&.{
        c.d.block, changes.map.tree, e.integer, e.boolean,
    }, rebased, &.{}, &.{});
    const block = try e.param(entries, 0);
    const mapping = try e.param(entries, 1);
    const remaining = try e.param(entries, 2);
    const changed = try e.param(entries, 3);
    const cases = try SlotCases.init(c);
    const result = try b.variable(changes.result);
    const unchanged = try b.variable(e.unit);
    const replacement = try b.variable(try projection.schema(data.graph.Value, b));
    const at = try b.variable(e.integer);
    const offset = try b.reference(at);
    const after = try c.fewer(remaining);
    const skip = try e.call(entries, &.{ block, mapping, after, changed });
    const moved = try c.set(block, offset, try e.variant(
        c.d.slot,
        1,
        try b.reference(replacement),
    ));
    const value = try b.bind(result, try e.call(changes.rebase, &.{
        try b.reference(cases.value), mapping,
    }), try b.term(.{ .match_sum = .{ .value = try b.reference(result), .cases = &.{
        .{ .variable = unchanged, .body = skip },
        .{ .variable = replacement, .body = try e.call(entries, &.{
            moved, mapping, after, try b.constant(bool, true),
        }) },
    } } }));
    try b.define(entries, try e.when(
        try c.done(remaining),
        try b.pure(try e.tuple(rebased, &.{ block, changed })),
        try b.bind(at, try b.pure(try c.position(block, remaining)), try cases.match(
            c,
            try e.required(block, offset),
            skip,
            value,
            skip,
        )),
    ));
    return entries;
}

fn emitValid(c: Context) Error!void {
    const e = c.e;
    const b = e.b;
    const check = try b.declare(&.{ c.d.blocks, e.integer, e.integer }, e.boolean, &.{}, &.{});
    const blocks = try e.param(check, 0);
    const remaining = try e.param(check, 1);
    const width = try e.param(check, 2);
    const size = try b.variable(e.integer);
    const count = try b.reference(size);
    const no = try b.pure(try b.constant(bool, false));
    const next = try e.call(check, &.{ blocks, try c.fewer(remaining), width });
    const index = try c.position(blocks, remaining);
    const bounded = try e.when(try e.binary(
        .less,
        width,
        try e.binary(.integer_add, try c.first(index), count),
    ), no, next);
    const sized = try e.when(try e.binary(.less, c.width, count), no, try e.when(
        try e.binary(.equal, count, e.zero),
        next,
        bounded,
    ));
    try b.define(check, try e.when(
        try c.done(remaining),
        try b.pure(try b.constant(bool, true)),
        try b.bind(size, try b.pure(try c.length(try e.required(blocks, index))), sized),
    ));
    const frame_blocks = try e.field(try e.param(c.d.valid, 0), @backingInt(Field.bindings));
    const slots = try e.param(c.d.valid, 1);
    const limit = try e.binary(.integer_div, try e.binary(
        .integer_add,
        slots,
        try b.constant(u64, block_slots - 1),
    ), c.width);
    try b.define(c.d.valid, try e.when(
        try e.binary(.less, limit, try c.length(frame_blocks)),
        no,
        try e.call(check, &.{ frame_blocks, try c.length(frame_blocks), slots }),
    ));
}
