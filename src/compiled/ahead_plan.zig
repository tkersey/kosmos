// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const repr = @import("repr.zig");
const tables = @import("tables.zig");

pub const Row = enum { live, stops, spills };

const FusedStop = struct {
    members: data.analysis_sets.Iterator,
    omitted: u32,

    fn next(self: *FusedStop) ?data.analysis_sets.Member {
        const slot = self.members.next() orelse return null;
        return if (slot == self.omitted) self.members.next() else slot;
    }
};

pub fn derive(compiled: *const lower.Compiled, sink: anytype) @TypeOf(sink.*).Error!void {
    const image = &compiled.image;
    const pool = compiled.facts.pool;
    std.debug.assert(compiled.program.blocks.len == image.blocks.len);
    var next: usize = 0;
    for (compiled.program.blocks, compiled.facts.live, 0..) |block, rows, bid| {
        const reachable = rows.len != 0;
        const lowered = image.blocks[bid];
        std.debug.assert(lowered.ip == next);
        next = lowered.terminator() + 1;
        try sink.block(bid, block.function, reachable);
        if (!reachable) {
            try sink.empty(.live, bid);
            for (lowered.ip..next) |ip| {
                try sink.fault(ip, false);
                try sink.empty(.stops, ip);
            }
            try sink.empty(.spills, bid);
            continue;
        }
        try sink.row(.live, bid, pool.iterator(rows[0]));
        for (lowered.ip..next, 0..) |ip, position| {
            const op = image.ops[ip];
            const fault = !kci.terminates(op.code) and
                image.sources[op.instruction].failures.len != 0;
            try sink.fault(ip, fault);
            if (!fault and op.code != .fail) {
                try sink.empty(.stops, ip);
                continue;
            }
            std.debug.assert(position < rows.len);
            const members = pool.iterator(rows[position]);
            if (position != 0 and kci.instructionWidth(image.ops[ip - 1].handler) == 2) {
                const stop: FusedStop = .{ .members = members, .omitted = image.ops[ip - 1].slot };
                try sink.row(.stops, ip, stop);
            } else {
                try sink.row(.stops, ip, members);
            }
        }
        const code = image.terminator(@intCast(bid)).code;
        if (code != .call and code != .perform) {
            try sink.empty(.spills, bid);
            continue;
        }
        try sink.row(.spills, bid, compiled.spills(@intCast(bid)).iterator());
    }
    std.debug.assert(next == image.ops.len);
}

pub const Derived = struct {
    homes: []u32,
    reachable: []bool,
    faults: []bool,
    rows: std.ArrayList(u32),
    live: []kci.Range,
    stops: []kci.Range,
    spills: []kci.Range,

    pub fn deinit(self: *Derived, allocator: std.mem.Allocator) void {
        allocator.free(self.homes);
        allocator.free(self.reachable);
        allocator.free(self.faults);
        self.rows.deinit(allocator);
        allocator.free(self.live);
        allocator.free(self.stops);
        allocator.free(self.spills);
        self.* = undefined;
    }

    pub fn of(allocator: std.mem.Allocator, compiled: *const lower.Compiled) !Derived {
        const image = &compiled.image;
        const blocks = image.blocks.len;
        var self: Derived = .{
            .homes = try allocator.alloc(u32, blocks),
            .reachable = &.{},
            .faults = &.{},
            .rows = .empty,
            .live = &.{},
            .stops = &.{},
            .spills = &.{},
        };
        errdefer allocator.free(self.homes);
        self.reachable = try allocator.alloc(bool, blocks);
        errdefer allocator.free(self.reachable);
        self.faults = try allocator.alloc(bool, image.ops.len);
        errdefer allocator.free(self.faults);
        self.live = try allocator.alloc(kci.Range, blocks);
        errdefer allocator.free(self.live);
        self.stops = try allocator.alloc(kci.Range, image.ops.len);
        errdefer allocator.free(self.stops);
        self.spills = try allocator.alloc(kci.Range, blocks);
        errdefer allocator.free(self.spills);
        errdefer self.rows.deinit(allocator);
        var building: Building = .{ .derived = &self, .allocator = allocator };
        try derive(compiled, &building);
        return self;
    }
};

const Building = struct {
    derived: *Derived,
    allocator: std.mem.Allocator,

    pub const Error = error{ OutOfMemory, LimitExceeded };

    pub fn block(self: *Building, bid: usize, home: p.Id, reachable: bool) Error!void {
        self.derived.homes[bid] = @intCast(home);
        self.derived.reachable[bid] = reachable;
    }

    pub fn fault(self: *Building, ip: usize, faults: bool) Error!void {
        self.derived.faults[ip] = faults;
    }

    pub fn empty(self: *Building, comptime table: Row, index: usize) Error!void {
        @field(self.derived, @tagName(table))[index] = .{};
    }

    pub fn row(self: *Building, comptime table: Row, index: usize, members: anytype) Error!void {
        var iterator = members;
        const rows = &self.derived.rows;
        const start = try kci.extent(rows.items.len, 0);
        while (iterator.next()) |slot| try rows.append(self.allocator, @intCast(slot));
        const len = try kci.extent(rows.items.len - start, 0);
        @field(self.derived, @tagName(table))[index] = .{ .start = start, .len = len };
    }
};

const Comparing = struct {
    expected: *const tables.Tables,
    cursor: usize = 0,
    blocks: usize = 0,
    ops: usize = 0,

    pub const Error = error{Mismatch};

    pub fn block(self: *Comparing, bid: usize, home: p.Id, reachable: bool) Error!void {
        if (bid != self.blocks) return error.Mismatch;
        self.blocks += 1;
        if (self.expected.homes[bid] != home) return error.Mismatch;
        if (self.expected.reachable[bid] != reachable) return error.Mismatch;
    }

    pub fn fault(self: *Comparing, ip: usize, faults: bool) Error!void {
        if (ip != self.ops) return error.Mismatch;
        self.ops += 1;
        if (self.expected.faults[ip] != faults) return error.Mismatch;
    }

    pub fn empty(self: *Comparing, comptime table: Row, index: usize) Error!void {
        const range = @field(self.expected, @tagName(table))[index];
        if (range.start != 0 or range.len != 0) return error.Mismatch;
    }

    pub fn row(self: *Comparing, comptime table: Row, index: usize, members: anytype) Error!void {
        const range = @field(self.expected, @tagName(table))[index];
        const rows = self.expected.rows;
        if (range.start != self.cursor or range.len > rows.len - self.cursor) return error.Mismatch;
        var iterator = members;
        for (rows[self.cursor..][0..range.len]) |slot| {
            const member = iterator.next() orelse return error.Mismatch;
            if (member != slot) return error.Mismatch;
        }
        if (iterator.next() != null) return error.Mismatch;
        self.cursor += range.len;
    }
};

const Origin = enum { image, layouts, blocks, ops, rows };

fn origin(comptime name: []const u8) Origin {
    if (@hasField(kci.Image, name)) return .image;
    if (std.mem.eql(u8, name, "layouts")) return .layouts;
    if (std.mem.eql(u8, name, "rows")) return .rows;
    for ([_][]const u8{ "homes", "reachable", "live", "spills" }) |table| {
        if (std.mem.eql(u8, name, table)) return .blocks;
    }
    for ([_][]const u8{ "faults", "stops" }) |table| {
        if (std.mem.eql(u8, name, table)) return .ops;
    }
    @compileError("compiled-in table without a local origin: " ++ name);
}

pub fn matches(expected: *const tables.Tables, compiled: *const lower.Compiled) bool {
    const image = &compiled.image;
    inline for (@typeInfo(tables.Tables).@"struct".field_names) |name| {
        const table = @field(expected, name);
        const agrees = switch (comptime origin(name)) {
            .image => equal(table, @field(image, name)),
            .layouts => sameLayouts(table, compiled.catalog.layouts),
            .blocks => table.len == image.blocks.len,
            .ops => table.len == image.ops.len,
            .rows => true,
        };
        if (!agrees) return false;
    }
    var comparing: Comparing = .{ .expected = expected };
    derive(compiled, &comparing) catch |err| switch (err) {
        error.Mismatch => return false,
    };
    return comparing.cursor == expected.rows.len and
        comparing.blocks == expected.homes.len and
        comparing.ops == expected.faults.len;
}

fn sameLayouts(expected: tables.Layouts, catalog: []const repr.Layout) bool {
    if (expected.kinds.len != catalog.len or expected.children.len != catalog.len) return false;
    for (expected.kinds, expected.children, catalog) |kind, children, layout| {
        if (kind != layout.kind or !std.mem.eql(p.Id, children, layout.children)) return false;
    }
    return true;
}

pub fn layouts(
    allocator: std.mem.Allocator,
    compiled: *const lower.Compiled,
) !tables.Layouts {
    const source = compiled.catalog.layouts;
    const kinds = try allocator.alloc(repr.Kind, source.len);
    errdefer allocator.free(kinds);
    const children = try allocator.alloc([]const p.Id, source.len);
    for (source, kinds, children) |layout, *kind, *child| {
        kind.* = layout.kind;
        child.* = layout.children;
    }
    return .{ .kinds = kinds, .children = children };
}

pub fn tablesOf(
    compiled: *const lower.Compiled,
    layout: tables.Layouts,
    derived: *const Derived,
) tables.Tables {
    const image = &compiled.image;
    return .{
        .ops = image.ops,
        .blocks = image.blocks,
        .functions = image.functions,
        .edges = image.edges,
        .moves = image.moves,
        .drops = image.drops,
        .operands = image.operands,
        .indices = image.indices,
        .entry = image.entry,
        .slots_max = image.slots_max,
        .moves_max = image.moves_max,
        .operands_max = image.operands_max,
        .layouts = layout,
        .homes = derived.homes,
        .reachable = derived.reachable,
        .faults = derived.faults,
        .rows = derived.rows.items,
        .live = derived.live,
        .stops = derived.stops,
        .spills = derived.spills,
    };
}

fn equal(left: anytype, right: anytype) bool {
    if (@typeInfo(@TypeOf(left)) != .pointer) return left == right;
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!std.meta.eql(a, b)) return false;
    return true;
}
