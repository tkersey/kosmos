// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kci = @import("kci.zig");
const mutate = @import("mutate.zig");

const source_order = "source.order";
const edge_order = "edge.order";
const identical_edges = "edge.identical";
const operand_drop = "operand.owned_with_drop";
const consume_drop = "edge.consume_with_drop";
const no_result_schema = "edge.no_result_schema";
const empty_operands = "instruction.empty_operands_start";

pub const cases = .{
    source_order,                    edge_order,
    identical_edges,                 operand_drop,
    consume_drop,                    no_result_schema,
    empty_operands,                  "static_drop.jump",
    "static_drop.yield_value",       "static_drop.branch",
    "static_drop.switch_variant",    "static_drop.unpack_product",
    "static_drop.call",              "static_drop.perform",
    "sequence_get.plain_as_counted", "sequence_get.counted_as_plain",
    "sequence_length.as_generic",    "move.as_sequence_length",
    "sequence_get.false_pair",       "sequence_get.wrong_pair_ownership",
};

pub fn probe(p: anytype, m: *mutate.Mutable) !void {
    if (!p.fields.counts.contains(source_order)) try sources(p, m);
    try wrongDropRows(p, m);
    for (m.ops) |*op| {
        if (op.code == .sequence_get) try payloadPair(p, op);
        switch (op.handler) {
            .@"sequence_length.plain" => try wrongDispatch(
                p,
                op,
                .sequence_length,
                "sequence_length.as_generic",
            ),
            .move => try wrongDispatch(p, op, .@"sequence_length.plain", "move.as_sequence_length"),
            .@"sequence_get.plain" => try wrongDispatch(
                p,
                op,
                .@"sequence_get.counted",
                "sequence_get.plain_as_counted",
            ),
            .@"sequence_get.counted" => try wrongDispatch(
                p,
                op,
                .@"sequence_get.plain",
                "sequence_get.counted_as_plain",
            ),
            else => {},
        }
        if (op.code == .branch and !p.fields.counts.contains(identical_edges) and
            std.meta.eql(m.edges[op.target], m.edges[op.alternate]))
        {
            const target = op.target;
            op.target = op.alternate;
            defer op.target = target;
            try p.check(identical_edges);
        }
        if (op.code == .branch and !p.fields.counts.contains(edge_order)) {
            std.mem.swap(kci.Edge, &m.edges[op.target], &m.edges[op.alternate]);
            defer std.mem.swap(kci.Edge, &m.edges[op.target], &m.edges[op.alternate]);
            std.mem.swap(u32, &op.target, &op.alternate);
            defer std.mem.swap(u32, &op.target, &op.alternate);
            try p.check(edge_order);
        }
        if (!kci.terminates(op.code)) {
            if (!p.fields.counts.contains(operand_drop)) try compensateOperand(p, m, op);
            if (op.operands.len == 0 and m.operands.len != 0 and
                !p.fields.counts.contains(empty_operands))
            {
                const start = op.operands.start;
                op.operands.start = @intFromBool(start == 0);
                defer op.operands.start = start;
                try p.check(empty_operands);
            }
        }
        var pair: [2]u32 = undefined;
        for (m.edgesOf(op.*, &pair)) |id| {
            const edge = &m.edges[id];
            if (edge.consume and !p.fields.counts.contains(consume_drop))
                try compensateConsume(p, m, op.*, edge);
            if (op.code != .call and op.code != .perform and op.code != .switch_variant and
                !p.fields.counts.contains(no_result_schema))
            {
                edge.returned_schema = 1;
                defer edge.returned_schema = 0;
                try p.check(no_result_schema);
            }
        }
    }
}

fn payloadPair(p: anytype, op: *kci.Op) !void {
    const forged: kci.Class = switch (op.class) {
        .plain, .payload_counted => .payload_plain,
        .counted, .payload_plain => .payload_counted,
        else => return,
    };
    const name = switch (op.class) {
        .plain, .counted => "sequence_get.false_pair",
        else => "sequence_get.wrong_pair_ownership",
    };
    try wrongDispatch(p, op, kci.handler(.sequence_get, forged), name);
}

fn wrongDispatch(p: anytype, op: *kci.Op, handler: kci.Handler, name: []const u8) !void {
    if (p.fields.counts.contains(name)) return;
    const original = op.*;
    defer op.* = original;
    op.handler = handler;
    try p.checkReason(name, .handler);
    op.class = kci.handler_pairs[@backingInt(handler)].class;
    try p.checkReason(name, .class);
}

fn wrongDropRows(p: anytype, m: *mutate.Mutable) !void {
    const donor = for (m.edges) |edge| {
        if (edge.drops.len != 0) break edge.drops;
    } else return;
    for (m.ops) |op| switch (op.code) {
        inline .jump,
        .yield_value,
        .branch,
        .switch_variant,
        .unpack_product,
        .call,
        .perform,
        => |code| {
            const name = "static_drop." ++ @tagName(code);
            if (p.fields.counts.contains(name)) continue;
            var pair: [2]u32 = undefined;
            for (m.edgesOf(op, &pair)) |id| {
                const field = &m.edges[id].drops;
                const original = field.*;
                if (original.len == donor.len and std.meta.eql(
                    m.drops.items[original.start],
                    m.drops.items[donor.start],
                )) continue;
                field.* = donor;
                defer field.* = original;
                try p.check(name);
                break;
            }
        },
        else => {},
    };
}

fn sources(p: anytype, m: *mutate.Mutable) !void {
    if (p.image.sources.len < 2) return;
    const initial = p.image.sources;
    const reordered = try m.allocator.dupe(@TypeOf(initial[0]), initial);
    defer m.allocator.free(reordered);
    std.mem.swap(@TypeOf(initial[0]), &reordered[0], &reordered[1]);
    p.image.sources = reordered;
    defer p.image.sources = initial;
    var first: ?*kci.Op = null;
    for (m.ops) |*op| {
        if (kci.terminates(op.code)) continue;
        if (first) |preceding| {
            std.mem.swap(u32, &op.instruction, &preceding.instruction);
            defer std.mem.swap(u32, &op.instruction, &preceding.instruction);
            try p.check(source_order);
            return;
        }
        first = op;
    }
}

fn compensateOperand(p: anytype, m: *mutate.Mutable, op: *kci.Op) !void {
    for (m.operands[op.operands.start..][0..op.operands.len]) |*operand| {
        if (!operand.owned or !m.compiled.catalog.counted(operand.schema)) continue;
        operand.owned = false;
        defer operand.owned = true;
        operand.dup = true;
        defer operand.dup = false;
        const item: kci.Drop = .{ .slot = operand.slot, .schema = operand.schema };
        try withDrop(p, m, &op.drops, item, operand_drop);
        return;
    }
}

fn compensateConsume(p: anytype, m: *mutate.Mutable, op: kci.Op, edge: *kci.Edge) !void {
    for (edge.moves.of(kci.Move, m.moves)) |move| if (move.destination == op.slot) return;
    edge.consume = false;
    defer edge.consume = true;
    try withDrop(p, m, &edge.drops, .{ .slot = op.slot, .schema = op.schema }, consume_drop);
}

const DropEdit = struct {
    allocator: std.mem.Allocator,
    drops: []const kci.Drop,
    target: *const kci.Range,
    addition: kci.Drop,
    table: std.ArrayList(kci.Drop) = .empty,
    shared: std.AutoHashMapUnmanaged(u32, kci.Range) = .empty,

    fn copy(self: *DropEdit, range: *kci.Range, edge: bool) !void {
        const old = range.*;
        if (edge and old.len != 0 and range != self.target) {
            if (self.shared.get(old.start)) |prior| {
                range.* = prior;
                return;
            }
        }
        const initial = old.of(kci.Drop, self.drops);
        range.start = @intCast(self.table.items.len);
        if (range == self.target) {
            var offset: usize = 0;
            for (initial) |item| {
                if (item.slot >= self.addition.slot) break;
                offset += 1;
            }
            try self.table.appendSlice(self.allocator, initial[0..offset]);
            try self.table.append(self.allocator, self.addition);
            try self.table.appendSlice(self.allocator, initial[offset..]);
            range.len += 1;
        } else {
            try self.table.appendSlice(self.allocator, initial);
            if (edge and old.len != 0) try self.shared.put(self.allocator, old.start, range.*);
        }
    }
};

fn withDrop(
    p: anytype,
    m: *mutate.Mutable,
    target: *kci.Range,
    drop: kci.Drop,
    name: []const u8,
) !void {
    const original = m.compiled.image;
    var edit: DropEdit = .{
        .allocator = m.allocator,
        .drops = original.drops,
        .target = target,
        .addition = drop,
    };
    defer edit.table.deinit(m.allocator);
    defer edit.shared.deinit(m.allocator);
    defer @memcpy(m.ops, original.ops);
    defer @memcpy(m.edges, original.edges);
    defer @memcpy(m.functions, original.functions);
    var pair: [2]u32 = undefined;
    for (m.ops) |*op| {
        switch (op.code) {
            .jump, .yield_value, .branch, .switch_variant, .unpack_product => {},
            else => try edit.copy(&op.drops, false),
        }
        for (m.edgesOf(op.*, &pair)) |id| try edit.copy(&m.edges[id].drops, true);
    }
    for (m.functions) |*function| try edit.copy(&function.input_drops, false);
    const initial = p.image.drops;
    p.image.drops = edit.table.items;
    defer p.image.drops = initial;
    try p.check(name);
}
