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
    source_order, edge_order,       identical_edges, operand_drop,
    consume_drop, no_result_schema, empty_operands,
};

pub fn probe(p: anytype, m: *mutate.Mutable) !void {
    if (!p.fields.counts.contains(source_order)) try sources(p, m);
    for (m.ops) |*op| {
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

fn shift(range: *kci.Range, target: *const kci.Range, after: *bool) void {
    if (range == target) {
        range.len += 1;
        after.* = true;
    } else if (after.*) range.start += 1;
}

fn withDrop(
    p: anytype,
    m: *mutate.Mutable,
    target: *kci.Range,
    drop: kci.Drop,
    name: []const u8,
) !void {
    const original = m.compiled.image;
    const expanded = try m.allocator.alloc(kci.Drop, original.drops.len + 1);
    defer m.allocator.free(expanded);
    var index: usize = target.start;
    for (target.of(kci.Drop, original.drops)) |item| {
        if (item.slot >= drop.slot) break;
        index += 1;
    }
    @memcpy(expanded[0..index], original.drops[0..index]);
    expanded[index] = drop;
    @memcpy(expanded[index + 1 ..], original.drops[index..]);
    const initial = p.image.drops;
    p.image.drops = expanded;
    defer p.image.drops = initial;
    defer @memcpy(m.ops, original.ops);
    defer @memcpy(m.edges, original.edges);
    defer @memcpy(m.functions, original.functions);
    var after = false;
    var pair: [2]u32 = undefined;
    for (m.ops) |*op| {
        switch (op.code) {
            .jump, .yield_value, .branch, .switch_variant, .unpack_product => {},
            else => shift(&op.drops, target, &after),
        }
        for (m.edgesOf(op.*, &pair)) |id| shift(&m.edges[id].drops, target, &after);
    }
    for (m.functions) |*function| shift(&function.input_drops, target, &after);
    std.debug.assert(after);
    try p.check(name);
}
