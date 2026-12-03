// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");

const kci = @import("kci.zig");
const lower = @import("lower.zig");

pub const Class = enum {
    operand_swap,
    dropped_spill,
    wrong_dup,
    wrong_drop,
    wrong_charge,
    missing_guard,
    wrong_summary,
    consumed_read,
    wrong_class,
    wrong_immediate,
    wrong_handler,
    forged_plain_pair,
    forged_counted_pair,
    forged_update_class,
};

const attempts_max = 64;

pub const Forward = struct { edge: u32, move: u32 };

pub const Mutable = struct {
    allocator: std.mem.Allocator,
    compiled: *const lower.Compiled,
    ops: []kci.Op,
    blocks: []kci.Block,
    functions: []kci.Function,
    edges: []kci.Edge,
    moves: []kci.Move,
    operands: []kci.Operand,
    drops: std.ArrayList(kci.Drop),
    indices: std.ArrayList(u32),
    reachable: []u32,
    suspensions: []u32,
    forwards: []Forward,

    pub fn init(allocator: std.mem.Allocator, compiled: *const lower.Compiled) !Mutable {
        const original = compiled.image;
        var self: Mutable = .{
            .allocator = allocator,
            .compiled = compiled,
            .ops = try allocator.dupe(kci.Op, original.ops),
            .blocks = try allocator.dupe(kci.Block, original.blocks),
            .functions = try allocator.dupe(kci.Function, original.functions),
            .edges = try allocator.dupe(kci.Edge, original.edges),
            .moves = try allocator.dupe(kci.Move, original.moves),
            .operands = try allocator.dupe(kci.Operand, original.operands),
            .drops = .empty,
            .indices = .empty,
            .reachable = &.{},
            .suspensions = &.{},
            .forwards = &.{},
        };
        try self.drops.appendSlice(allocator, original.drops);
        try self.indices.appendSlice(allocator, original.indices);
        var reachable: std.ArrayList(u32) = .empty;
        var suspensions: std.ArrayList(u32) = .empty;
        for (compiled.facts.live, 0..) |rows, id| {
            if (rows.len == 0) continue;
            try reachable.append(allocator, @intCast(id));
            const code = self.ops[self.blocks[@intCast(id)].terminator()].code;
            if (code == .call or code == .perform) try suspensions.append(allocator, @intCast(id));
        }
        self.reachable = try reachable.toOwnedSlice(allocator);
        self.suspensions = try suspensions.toOwnedSlice(allocator);
        self.forwards = try self.forwarded();
        return self;
    }

    pub fn deinit(self: *Mutable) void {
        const allocator = self.allocator;
        inline for (.{ "ops", "blocks", "functions", "edges", "moves", "operands" }) |name|
            allocator.free(@field(self, name));
        allocator.free(self.reachable);
        allocator.free(self.suspensions);
        allocator.free(self.forwards);
        self.drops.deinit(allocator);
        self.indices.deinit(allocator);
        self.* = undefined;
    }

    fn forwarded(self: *Mutable) ![]Forward {
        var result: std.ArrayList(Forward) = .empty;
        errdefer result.deinit(self.allocator);
        var out: [2]u32 = undefined;
        for (self.reachable) |block| {
            const op = self.ops[self.blocks[block].terminator()];
            if (op.code != .switch_variant and op.code != .unpack_product) continue;
            if (!self.counted(op.schema)) continue;
            for (self.edgesOf(op, &out)) |index| {
                const edge = self.edges[index];
                if (edge.consume) continue;
                for (edge.moves.start..edge.moves.start + edge.moves.len) |at| {
                    const move = self.moves[at];
                    if (move.source != op.slot or move.dup) continue;
                    try result.append(self.allocator, .{ .edge = index, .move = @intCast(at) });
                }
            }
        }
        return result.toOwnedSlice(self.allocator);
    }

    pub fn image(self: *const Mutable) kci.Image {
        var result = self.compiled.image;
        result.ops = self.ops;
        result.blocks = self.blocks;
        result.functions = self.functions;
        result.edges = self.edges;
        result.moves = self.moves;
        result.operands = self.operands;
        result.drops = self.drops.items;
        result.indices = self.indices.items;
        return result;
    }

    fn counted(self: *const Mutable, schema: u64) bool {
        return self.compiled.catalog.counted(schema);
    }

    fn layoutOf(self: *const Mutable, block: u32) []const data.program.Id {
        const function = self.compiled.program.blocks[block].function;
        return self.compiled.program.functions[@intCast(function)].layout.slots;
    }

    fn opIn(self: *const Mutable, random: std.Random) struct { block: u32, index: u32 } {
        const block = self.reachable[random.uintLessThan(usize, self.reachable.len)];
        const lowered = self.blocks[block];
        return .{ .block = block, .index = lowered.ip + random.uintLessThan(u32, lowered.charge) };
    }

    pub fn edgesOf(self: *const Mutable, op: kci.Op, out: *[2]u32) []const u32 {
        return switch (op.code) {
            .jump, .yield_value, .unpack_product => blk: {
                out[0] = op.target;
                break :blk out[0..1];
            },
            .branch => blk: {
                out.* = .{ op.target, op.alternate };
                break :blk out;
            },
            .call, .perform => blk: {
                out[0] = op.alternate;
                break :blk out[0..1];
            },
            .switch_variant => op.list.of(u32, self.indices.items),
            else => &.{},
        };
    }
};

pub const Undo = struct {
    op: ?struct { index: u32, value: kci.Op } = null,
    block: ?struct { index: u32, value: kci.Block } = null,
    function: ?struct { index: u32, value: kci.Function } = null,
    edge: ?struct { index: u32, value: kci.Edge } = null,
    move: ?struct { index: u32, value: kci.Move } = null,
    operands: [2]?struct { index: u32, value: kci.Operand } = .{ null, null },
    drop: ?struct { index: u32, value: kci.Drop } = null,
    index: ?struct { index: u32, value: u32 } = null,
    site: ?kci.Op = null,
    drops_len: usize,
    indices_len: usize,

    pub fn revert(self: Undo, m: *Mutable) void {
        if (self.op) |item| m.ops[item.index] = item.value;
        if (self.block) |item| m.blocks[item.index] = item.value;
        if (self.function) |item| m.functions[item.index] = item.value;
        if (self.edge) |item| m.edges[item.index] = item.value;
        if (self.move) |item| m.moves[item.index] = item.value;
        for (self.operands) |entry| if (entry) |item| {
            m.operands[item.index] = item.value;
        };
        if (self.drop) |item| m.drops.items[item.index] = item.value;
        if (self.index) |item| m.indices.items[item.index] = item.value;
        m.drops.shrinkRetainingCapacity(self.drops_len);
        m.indices.shrinkRetainingCapacity(self.indices_len);
    }
};

pub fn apply(m: *Mutable, class: Class, random: std.Random) !?Undo {
    var undo: Undo = .{ .drops_len = m.drops.items.len, .indices_len = m.indices.items.len };
    for (0..attempts_max) |_| {
        const applied = switch (class) {
            .operand_swap => operandSwap(m, random, &undo),
            .dropped_spill => try droppedSpill(m, random, &undo),
            .wrong_dup => wrongDup(m, random, &undo),
            .wrong_drop => try wrongDrop(m, random, &undo),
            .wrong_charge => wrongCharge(m, random, &undo),
            .missing_guard => missingGuard(m, random, &undo),
            .wrong_summary => try wrongSummary(m, random, &undo),
            .consumed_read => consumedRead(m, random, &undo),
            .wrong_class => wrongClass(m, random, &undo),
            .wrong_immediate => wrongImmediate(m, random, &undo),
            .wrong_handler => wrongHandler(m, random, &undo),
            .forged_plain_pair, .forged_counted_pair, .forged_update_class => {
                return forgeClass(m, random, class, undo);
            },
        };
        if (applied) return undo;
    }
    return null;
}

fn operandSwap(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    const operands = op.operands;
    switch (random.uintLessThan(u8, 3)) {
        0 => {
            if (operands.len < 2) return false;
            const i = operands.start + random.uintLessThan(u32, operands.len);
            const j = operands.start + random.uintLessThan(u32, operands.len);
            if (m.operands[i].slot == m.operands[j].slot) return false;
            undo.operands = .{ .{ .index = i, .value = m.operands[i] }, .{
                .index = j,
                .value = m.operands[j],
            } };
            std.mem.swap(kci.Operand, &m.operands[i], &m.operands[j]);
        },
        1 => {
            const slots = m.functions[functionOf(m, site.block)].slots;
            const shift = if (slots < 2) 1 else 1 + random.uintLessThan(u32, slots - 1);
            if (operands.len != 0 and random.boolean()) {
                const i = operands.start + random.uintLessThan(u32, operands.len);
                undo.operands[0] = .{ .index = i, .value = m.operands[i] };
                m.operands[i].slot = if (slots < 2) 1 else (m.operands[i].slot + shift) % slots;
            } else {
                undo.op = .{ .index = site.index, .value = op };
                m.ops[site.index].slot = if (slots < 2) 1 else (op.slot + shift) % slots;
            }
        },
        else => return moveSource(m, random, site, undo),
    }
    return true;
}

fn functionOf(m: *const Mutable, block: u32) usize {
    return @intCast(m.compiled.program.blocks[block].function);
}

fn moveSource(
    m: *Mutable,
    random: std.Random,
    site: anytype,
    undo: *Undo,
) bool {
    var out: [2]u32 = undefined;
    const edges = m.edgesOf(m.ops[m.blocks[site.block].terminator()], &out);
    if (edges.len == 0) return false;
    const edge = m.edges[edges[random.uintLessThan(usize, edges.len)]];
    if (edge.moves.len == 0) return false;
    const index = edge.moves.start + random.uintLessThan(u32, edge.moves.len);
    const slots = m.functions[functionOf(m, site.block)].slots;
    const move = m.moves[index];
    undo.move = .{ .index = index, .value = move };
    m.moves[index].source = if (move.source == kci.returned)
        0
    else if (slots < 2)
        kci.returned
    else
        (move.source + 1 + random.uintLessThan(u32, slots - 1)) % slots;
    return true;
}

fn droppedSpill(m: *Mutable, random: std.Random, undo: *Undo) !bool {
    if (m.suspensions.len == 0) return false;
    const block = m.suspensions[random.uintLessThan(usize, m.suspensions.len)];
    const index = m.blocks[block].terminator();
    const op = m.ops[index];
    const row = m.compiled.spills(block);
    const count = row.count();
    if (count == 0) return false;
    var members = row.iterator();
    const skip = random.uintLessThan(usize, count);
    for (0..skip) |_| _ = members.next();
    const slot: u32 = @intCast(members.next().?);
    const schema = m.layoutOf(block)[slot];
    undo.op = .{ .index = index, .value = op };
    if (random.boolean()) {
        const start: u32 = @intCast(m.drops.items.len);
        try m.drops.appendSlice(m.allocator, op.drops.of(kci.Drop, m.compiled.image.drops));
        try m.drops.append(m.allocator, .{ .slot = slot, .schema = @intCast(schema) });
        m.ops[index].drops = .{ .start = start, .len = op.drops.len + 1 };
        return true;
    }
    m.ops[index].spill = 0;
    return true;
}

fn wrongDup(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    undo.site = op;
    if (op.operands.len != 0 and (!kci.terminates(op.code) or random.boolean())) {
        const i = op.operands.start + random.uintLessThan(u32, op.operands.len);
        const operand = m.operands[i];
        undo.operands[0] = .{ .index = i, .value = operand };
        m.operands[i].owned = !operand.owned;
        return true;
    }
    var out: [2]u32 = undefined;
    const edges = m.edgesOf(op, &out);
    if (edges.len == 0) return false;
    const index = edges[random.uintLessThan(usize, edges.len)];
    const edge = m.edges[index];
    switch (random.uintLessThan(u8, 3)) {
        0 => {
            if (edge.moves.len == 0) return false;
            const at = edge.moves.start + random.uintLessThan(u32, edge.moves.len);
            undo.move = .{ .index = at, .value = m.moves[at] };
            m.moves[at].dup = !m.moves[at].dup;
        },
        1 => {
            undo.edge = .{ .index = index, .value = edge };
            m.edges[index].consume = !edge.consume;
        },
        else => {
            undo.edge = .{ .index = index, .value = edge };
            m.edges[index].returned_drop = !edge.returned_drop;
        },
    }
    return true;
}

fn wrongDrop(m: *Mutable, random: std.Random, undo: *Undo) !bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    if (!kci.terminates(op.code) and random.uintLessThan(u8, 4) == 0) {
        undo.op = .{ .index = site.index, .value = op };
        m.ops[site.index].dead = !op.dead;
        return true;
    }
    var out: [2]u32 = undefined;
    const edges = m.edgesOf(op, &out);
    const on_edge = edges.len != 0 and random.boolean();
    const index = if (on_edge) edges[random.uintLessThan(usize, edges.len)] else 0;
    const range = if (on_edge) m.edges[index].drops else op.drops;
    if (range.len == 0) return false;
    if (on_edge and random.boolean()) {
        const at = range.start + random.uintLessThan(u32, range.len);
        undo.drop = .{ .index = at, .value = m.drops.items[at] };
        if (range.len >= 2 and random.boolean()) {
            const next = range.start + (at - range.start + 1) % range.len;
            m.drops.items[at] = m.drops.items[next];
        } else m.drops.items[at].slot ^= 1;
        return true;
    }
    const start: u32 = @intCast(m.drops.items.len);
    const removed = random.boolean();
    const chosen = range.start + random.uintLessThan(u32, range.len);
    for (range.of(kci.Drop, m.compiled.image.drops), range.start..) |item, at| {
        if (!(removed and at == chosen)) try m.drops.append(m.allocator, item);
    }
    if (!removed) try m.drops.append(m.allocator, m.drops.items[chosen]);
    const replaced: kci.Range = .{
        .start = start,
        .len = if (removed) range.len - 1 else range.len + 1,
    };
    if (on_edge) {
        undo.edge = .{ .index = index, .value = m.edges[index] };
        m.edges[index].drops = replaced;
    } else {
        undo.op = .{ .index = site.index, .value = op };
        m.ops[site.index].drops = replaced;
    }
    return true;
}

fn wrongCharge(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const deltas = [_]i64{ -2, -1, 1, 2, 7 };
    const delta = deltas[random.uintLessThan(usize, deltas.len)];
    const op = m.ops[site.index];
    if (random.boolean()) {
        const refund = @as(i64, op.refund) + delta;
        if (refund < 0) return false;
        undo.op = .{ .index = site.index, .value = op };
        m.ops[site.index].refund = @intCast(refund);
        return true;
    }
    const block = m.blocks[site.block];
    const charge = @as(i64, block.charge) + delta;
    if (charge < 0) return false;
    undo.block = .{ .index = site.block, .value = block };
    m.blocks[site.block].charge = @intCast(charge);
    return true;
}

fn missingGuard(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    if ((op.code == .call or op.code == .tail_call) and op.guard) {
        undo.op = .{ .index = site.index, .value = op };
        m.ops[site.index].guard = false;
        return true;
    }
    const block = m.blocks[site.block];
    undo.block = .{ .index = site.block, .value = block };
    m.blocks[site.block].guard = !block.guard;
    return true;
}

fn wrongSummary(m: *Mutable, random: std.Random, undo: *Undo) !bool {
    const index = random.uintLessThan(u32, @intCast(m.functions.len));
    const function = m.functions[index];
    undo.function = .{ .index = index, .value = function };
    switch (random.uintLessThan(u8, 4)) {
        0 => {
            if (function.slots == 0) return false;
            m.functions[index].slots = function.slots - 1;
        },
        1 => {
            if (function.inputs.len == 0) return false;
            const at = function.inputs.start + random.uintLessThan(u32, function.inputs.len);
            const slots = function.slots;
            if (slots < 2) return false;
            undo.index = .{ .index = at, .value = m.indices.items[at] };
            m.indices.items[at] = (m.indices.items[at] + 1) % slots;
        },
        2 => {
            const range = function.input_drops;
            if (range.len != 0 and random.boolean()) {
                m.functions[index].input_drops.len -= 1;
            } else {
                if (function.inputs.len == 0) return false;
                const ordinal = random.uintLessThan(u32, function.inputs.len);
                const slot = m.indices.items[function.inputs.start + ordinal];
                const program = m.compiled.program.functions[index];
                const schema = program.layout.slots[slot];
                const start: u32 = @intCast(m.drops.items.len);
                try m.drops.appendSlice(m.allocator, range.of(kci.Drop, m.compiled.image.drops));
                try m.drops.append(m.allocator, .{ .slot = ordinal, .schema = @intCast(schema) });
                m.functions[index].input_drops = .{ .start = start, .len = range.len + 1 };
            }
        },
        else => {
            if (m.reachable.len < 2) return false;
            const other = m.reachable[random.uintLessThan(usize, m.reachable.len)];
            if (other == function.entry) return false;
            m.functions[index].entry = other;
        },
    }
    return true;
}

fn wrongClass(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    var out: [2]u32 = undefined;
    const edges = m.edgesOf(op, &out);
    if (edges.len != 0 and random.boolean()) {
        const index = edges[random.uintLessThan(usize, edges.len)];
        undo.edge = .{ .index = index, .value = m.edges[index] };
        m.edges[index].straight = !m.edges[index].straight;
        return true;
    }
    const classes = std.meta.tags(kci.Class);
    const shift = 1 + random.uintLessThan(usize, classes.len - 1);
    undo.op = .{ .index = site.index, .value = op };
    m.ops[site.index].class = classes[(@backingInt(op.class) + shift) % classes.len];
    return true;
}

fn wrongImmediate(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    undo.op = .{ .index = site.index, .value = op };
    m.ops[site.index].immediate = if (op.immediate != 0 and random.boolean())
        op.immediate - 1
    else
        op.immediate +% 1;
    return true;
}

fn wrongHandler(m: *Mutable, random: std.Random, undo: *Undo) bool {
    const site = m.opIn(random);
    const op = m.ops[site.index];
    const other = random.enumValue(kci.Handler);
    if (other == op.handler) return false;
    undo.op = .{ .index = site.index, .value = op };
    m.ops[site.index].handler = other;
    return true;
}

fn forgedClass(kind: Class, op: kci.Op) ?kci.Class {
    return switch (kind) {
        .forged_plain_pair => if (op.code == .sequence_get) .payload_plain else null,
        .forged_counted_pair => if (op.code == .sequence_get) .payload_counted else null,
        .forged_update_class => switch (op.code) {
            .integer_convert, .sequence_set, .sequence_pop, .sequence_pop_last => blk: {
                for (kci.handler_pairs) |pair| {
                    if (pair.code == op.code and pair.class != .generic and pair.class != op.class)
                        break :blk pair.class;
                }
                break :blk if (op.class != .generic) .generic else null;
            },
            else => null,
        },
        else => unreachable,
    };
}

fn forgeClass(m: *Mutable, random: std.Random, kind: Class, initial: Undo) ?Undo {
    var index = random.uintLessThan(usize, m.ops.len);
    for (0..m.ops.len) |_| {
        const op = &m.ops[index];
        if (forgedClass(kind, op.*)) |class| if (op.class != class) {
            var undo = initial;
            undo.op = .{ .index = @intCast(index), .value = op.* };
            op.class = class;
            op.handler = kci.handler(op.code, class);
            return undo;
        };
        index = (index + 1) % m.ops.len;
    }
    return null;
}

fn consumedRead(m: *Mutable, random: std.Random, undo: *Undo) bool {
    if (m.forwards.len == 0) return false;
    consume(m, m.forwards[random.uintLessThan(usize, m.forwards.len)], undo);
    return true;
}

pub fn consumedReadAt(m: *Mutable, index: usize) Undo {
    var undo: Undo = .{ .drops_len = m.drops.items.len, .indices_len = m.indices.items.len };
    consume(m, m.forwards[index], &undo);
    return undo;
}

fn consume(m: *Mutable, forward: Forward, undo: *Undo) void {
    undo.edge = .{ .index = forward.edge, .value = m.edges[forward.edge] };
    undo.move = .{ .index = forward.move, .value = m.moves[forward.move] };
    m.edges[forward.edge].consume = true;
    m.moves[forward.move].dup = true;
}
