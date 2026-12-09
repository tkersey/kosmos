// Copyright (c) 2026 World contributors. MIT license.
const natives = @import("natives.zig");
const repr = @import("repr.zig");
const own = @import("own.zig");
const Word = repr.Word;

pub const nodes_max = 64;

pub const Reverse = struct {
    pub const Event = enum { finish, step };
    pub const arity = 1;
    pub const declines = true;

    pub fn shape(signature: natives.Signature) ?natives.Parameters {
        const list = signature.inputs[0];
        if (signature.result != list) return null;
        const cases = switch (signature.schemas[@intCast(list)]) {
            .sum => |children| children,
            else => return null,
        };
        if (cases.len != 2 or signature.schemas[@intCast(cases[0])] != .unit) return null;
        const fields = switch (signature.schemas[@intCast(cases[1])]) {
            .product => |children| children,
            else => return null,
        };
        if (fields.len != 2 or fields[1] != list) return null;
        if (signature.schemas[@intCast(fields[0])] != .u8) return null;
        if (signature.catalog.kind(list) != .sum) return null;
        if (signature.catalog.kind(cases[1]) != .product) return null;
        return .{ @intCast(list), @intCast(cases[1]), 0, 0 };
    }

    pub fn plan(context: *const natives.Context) ?natives.Plan {
        var node = context.inputs[0];
        var result: natives.Plan = .{};
        for (0..nodes_max + 1) |count| {
            if (repr.header(node).len == 0) {
                if (natives.faulty(.impure_decline) and count == 0) {
                    repr.dup(node);
                    return null;
                }
                result.events[@backingInt(Event.finish)] = 1;
                result.events[@backingInt(Event.step)] = count;
                return result;
            }
            node = repr.fields(repr.fields(node)[0])[1];
        }
        return null;
    }

    pub fn commit(context: *natives.Context, plan_: natives.Plan) repr.Error!Word {
        const heap = context.heap;
        const list = context.parameters[0];
        var reversed = try heap.sum(0, repr.empty);
        var node = own.Cursor.owned(context.inputs[0]);
        const steps: usize = @intCast(plan_.events[@backingInt(Event.step)]);
        for (0..steps) |_| {
            const cell = node.child(0);
            const head = cell.read(0);
            const tail = cell.read(1);
            if (cell.writable()) |inner| {
                inner.set(1, reversed);
                reversed = node.word;
                node = own.Cursor.owned(tail);
                continue;
            }
            if (!natives.faulty(.missing_dup)) repr.dup(tail);
            heap.dropCounted(context.catalog, list, node.word);
            if (natives.faulty(.structure)) reversed = try prepend(heap, head, reversed);
            reversed = try prepend(heap, head, reversed);
            node = own.Cursor.owned(tail);
        }
        heap.dropCounted(context.catalog, list, node.word);
        return reversed;
    }

    fn prepend(heap: *repr.Heap, head: Word, rest: Word) repr.Error!Word {
        const cell = heap.product(2) catch |err| {
            if (natives.faulty(.absorb)) return rest;
            return err;
        };
        const stored = if (natives.faulty(.canonical)) head | 1 << 40 else head;
        repr.fields(cell)[0..2].* = .{ stored, rest };
        return heap.sum(1, cell);
    }
};
