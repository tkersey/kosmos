// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const base = @import("../base/session.zig");
const engine = @import("engine.zig");
const lower = @import("lower.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");

const References = std.AutoHashMapUnmanaged(repr.Word, u32);

const Graph = struct {
    allocator: std.mem.Allocator,
    counts: References = .empty,
    pending: std.ArrayList(repr.Native) = .empty,
    encoded: bool = false,
    rows: std.ArrayList(u8) = .empty,

    fn deinit(self: *Graph) void {
        self.counts.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.rows.deinit(self.allocator);
    }

    fn encodeRow(self: *Graph, machine: *const engine.Engine, schema: u64, word: repr.Word) !void {
        var encoder: codec.Encoder = .{ .catalog = machine.catalog, .allocator = self.allocator };
        defer encoder.deinit();
        try encoder.encode(@intCast(schema), word, &self.rows);
    }

    fn reference(
        self: *Graph,
        machine: *const engine.Engine,
        schema: u64,
        word: repr.Word,
    ) !void {
        if (word == 0 or !machine.catalog.counted(schema)) return;
        if (repr.header(word).rc == repr.immortal) return;
        const entry = try self.counts.getOrPut(self.allocator, word);
        if (entry.found_existing) {
            entry.value_ptr.* += 1;
            return;
        }
        entry.value_ptr.* = 1;
        try self.pending.append(self.allocator, .{ .schema = schema, .word = word });
    }

    fn children(self: *Graph, machine: *const engine.Engine, value: repr.Native) !void {
        const layout = machine.catalog.layouts[@intCast(value.schema)];
        const word = value.word;
        switch (layout.kind) {
            .product => for (layout.children, 0..) |schema, index|
                try self.reference(machine, schema, repr.fields(word)[index]),
            .sum => {
                const child = layout.children[repr.header(word).len];
                try self.reference(machine, child, repr.fields(word)[0]);
            },
            .sequence => if (machine.catalog.counted(layout.element)) {
                for (repr.elements(word)[0..repr.length(word)]) |child|
                    try self.reference(machine, layout.element, child);
            },
            .blob => {},
            else => unreachable,
        }
    }

    fn roots(
        self: *Graph,
        machine: *const engine.Engine,
        depth: usize,
        row: lower.SpillRow,
    ) !void {
        const function = machine.frames[depth].function;
        const slots = machine.compiled.program.functions[function].layout.slots;
        const registers = machine.registersOf(depth);
        var iter = row.iterator();
        while (iter.next()) |slot| {
            const at: usize = @intCast(slot);
            try self.reference(machine, slots[at], registers.get(at));
            if (self.encoded) try self.encodeRow(machine, slots[at], registers.get(at));
        }
    }

    fn capture(self: *Graph, machine: *const engine.Engine, ip: u32) !void {
        self.counts.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        self.rows.clearRetainingCapacity();
        const block = machine.image.ops[ip + machine.image.ops[ip].refund].block;
        const position = ip - machine.image.blocks[block].ip;
        for (0..machine.depth) |depth| {
            const caller = machine.frames[depth + 1].site;
            try self.roots(machine, depth, machine.compiled.spills(caller));
        }
        const facts = machine.compiled.facts;
        try self.roots(machine, machine.depth, .{
            .pool = facts.pool,
            .root = facts.live[block][position],
        });
        while (self.pending.pop()) |value| try self.children(machine, value);
        if (self.counts.count() != machine.heap.live_cells) {
            std.debug.print("heap at {d}: {d} reachable, {d} live\n", .{
                ip, self.counts.count(), machine.heap.live_cells,
            });
            return error.Leak;
        }
        var refs = self.counts.iterator();
        while (refs.next()) |entry| {
            if (repr.header(entry.key_ptr.*).rc != entry.value_ptr.*) {
                std.debug.print("heap at {d}: {d} incoming, RC {d}\n", .{
                    ip, entry.value_ptr.*, repr.header(entry.key_ptr.*).rc,
                });
                return error.Leak;
            }
        }
    }
};

pub const Observer = struct {
    previous: Graph,
    failure: ?anyerror = null,
    ip: ?u32 = null,

    pub fn init(allocator: std.mem.Allocator) Observer {
        return .{ .previous = .{ .allocator = allocator, .encoded = true } };
    }

    pub fn deinit(self: *Observer) void {
        self.previous.deinit();
    }

    pub fn before(self: *Observer, machine: *engine.Engine, ip: u32) void {
        if (self.failure != null) return;
        self.ip = ip;
        self.previous.capture(machine, ip) catch |err| {
            self.failure = err;
        };
    }

    pub fn unchanged(self: *const Observer, machine: *const engine.Engine) !void {
        if (self.failure) |err| return err;
        if (self.ip != machine.ip) return error.Mismatch;
        var current: Graph = .{ .allocator = self.previous.allocator, .encoded = true };
        defer current.deinit();
        try current.capture(machine, machine.ip);
        if (self.previous.counts.count() != current.counts.count()) return error.Leak;
        var entries = self.previous.counts.iterator();
        while (entries.next()) |entry| {
            if (entry.value_ptr.* != current.counts.get(entry.key_ptr.*)) return error.Leak;
        }
        if (!std.mem.eql(u8, self.previous.rows.items, current.rows.items)) return error.Mismatch;
    }
};

pub fn check(
    allocator: std.mem.Allocator,
    machine: *const engine.Engine,
    reference: *base.Session,
    cause: repr.Cause,
    segment_start: u64,
    budget: u64,
) !void {
    if (reference.transitions > machine.transitions) return error.Mismatch;
    const run = try reference.run(machine.transitions - reference.transitions);
    if (run != .progressed or reference.transitions != machine.transitions) return error.Mismatch;
    try checkPoint(allocator, machine, try Point.read(reference), cause, segment_start, budget);
}

pub const Point = struct {
    block: u32,
    position: u32,
    function: u32,

    pub fn read(reference: *base.Session) !Point {
        const current = reference.roots.current orelse return error.Mismatch;
        const control = (try reference.store.get(current)).control;
        const frame = try reference.frames.get(current.id);
        return .{
            .function = @intCast(frame.function),
            .block = @intCast(control.block),
            .position = @intCast(frame.position),
        };
    }
};

pub fn checkPoint(
    allocator: std.mem.Allocator,
    machine: *const engine.Engine,
    point: Point,
    cause: repr.Cause,
    segment_start: u64,
    budget: u64,
) !void {
    const block = machine.image.blocks[point.block];
    if (point.function != machine.frames[machine.depth].function or
        block.ip + point.position != machine.ip) return error.Mismatch;
    const charged = machine.transitions - segment_start;
    const remaining = if (cause == .fuel) fuel: {
        if (point.position != 0 or !(block.guard or machine.hard_limit)) return error.Mismatch;
        const left = budget -| charged;
        if (left >= block.charge) return error.Mismatch;
        break :fuel left;
    } else budget -| (charged + block.charge - point.position);
    if (machine.fuel != remaining) return error.Mismatch;
    var graph: Graph = .{ .allocator = allocator };
    defer graph.deinit();
    try graph.capture(machine, machine.ip);
}
