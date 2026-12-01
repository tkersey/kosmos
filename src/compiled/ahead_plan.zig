// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");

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
        const blocks = compiled.program.blocks.len;
        if (blocks != image.blocks.len) return error.InvalidState;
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
        @memset(self.faults, false);
        @memset(self.stops, .{});
        @memset(self.spills, .{});
        @memset(self.live, .{});
        for (0..blocks) |bid| try self.block(allocator, compiled, @intCast(bid));
        return self;
    }

    fn block(
        self: *Derived,
        allocator: std.mem.Allocator,
        compiled: *const lower.Compiled,
        bid: u32,
    ) !void {
        const image = &compiled.image;
        const rows = compiled.facts.live[bid];
        self.homes[bid] = @intCast(compiled.program.blocks[bid].function);
        self.reachable[bid] = rows.len != 0;
        if (rows.len == 0) return;
        const pool = compiled.facts.pool;
        self.live[bid] = try self.row(allocator, pool.iterator(rows[0]));
        const lowered = image.blocks[bid];
        for (lowered.ip..lowered.terminator() + 1, 0..) |ip, position| {
            const op = image.ops[ip];
            const fault = !kci.terminates(op.code) and
                image.sources[op.instruction].failures.len != 0;
            self.faults[ip] = fault;
            if (!fault and op.code != .fail) continue;
            if (position >= rows.len) return error.InvalidState;
            self.stops[ip] = try self.row(allocator, pool.iterator(rows[position]));
        }
        const terminator = image.terminator(bid);
        if (terminator.code != .call and terminator.code != .perform) return;
        self.spills[bid] = try self.row(allocator, compiled.spills(bid).iterator());
    }

    fn row(self: *Derived, allocator: std.mem.Allocator, members: anytype) !kci.Range {
        var iterator = members;
        const start = try kci.extent(self.rows.items.len, 0);
        while (iterator.next()) |slot| try self.rows.append(allocator, @intCast(slot));
        return .{ .start = start, .len = try kci.extent(self.rows.items.len - start, 0) };
    }
};

pub fn layouts(
    allocator: std.mem.Allocator,
    compiled: *const lower.Compiled,
) !tables.Layouts {
    const source = compiled.catalog.layouts;
    const kinds = try allocator.alloc(@import("repr.zig").Kind, source.len);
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

pub fn same(compiled: *const tables.Tables, local: *const tables.Tables) bool {
    inline for (@typeInfo(tables.Tables).@"struct".field_names) |name| {
        if (!equal(@field(compiled, name), @field(local, name))) return false;
    }
    return true;
}

fn equal(left: anytype, right: @TypeOf(left)) bool {
    const T = @TypeOf(left);
    if (T == tables.Layouts) {
        if (!items(left.kinds, right.kinds) or left.children.len != right.children.len)
            return false;
        for (left.children, right.children) |a, b| if (!std.mem.eql(p.Id, a, b)) return false;
        return true;
    }
    if (@typeInfo(T) != .pointer) return std.meta.eql(left, right);
    return items(left, right);
}

fn items(left: anytype, right: @TypeOf(left)) bool {
    if (left.len != right.len) return false;
    for (left, right) |a, b| if (!std.meta.eql(a, b)) return false;
    return true;
}
