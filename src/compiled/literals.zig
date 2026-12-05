// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const encoding = @import("../interpreter_v2/value_encoding.zig");

pub const Error = codec.Error || error{LiteralExtent};
pub const Limit = enum { bytes, length, address };
pub const Test = if (@import("builtin").is_test) struct {
    pub threadlocal var decodes: usize = 0;
} else void;

pub const Extent = struct {
    bytes: u64 = 0,
    limit: u64 = 16 << 20,
    requested: u64 = 0,
    kind: Limit = .bytes,

    fn refuse(self: *Extent, kind: Limit, requested: u64) error{LiteralExtent} {
        self.kind = kind;
        self.requested = requested;
        return error.LiteralExtent;
    }

    fn length(self: *Extent, count: u64) Error!void {
        if (count > std.math.maxInt(u32)) return self.refuse(.length, count);
    }

    fn add(self: *Extent, bytes: u64) Error!void {
        const total = std.math.add(u64, self.bytes, bytes) catch
            return self.refuse(.bytes, std.math.maxInt(u64));
        if (total > std.math.maxInt(usize)) return self.refuse(.address, total);
        if (total > self.limit) return self.refuse(.bytes, total);
        self.bytes = total;
    }
};

const Frame = struct {
    schema: p.Id,
    children: []const p.Id = &.{},
    count: u64 = 0,
    at: u64 = 0,
    before: u64,
    repeat: u64,
};

const Scan = struct {
    a: std.mem.Allocator,
    catalog: *const repr.Catalog,
    extent: *Extent,
    zero: []?u64,
    stack: std.ArrayList(Frame) = .empty,

    fn init(a: std.mem.Allocator, catalog: *const repr.Catalog, extent: *Extent) Error!Scan {
        const zero = try a.alloc(?u64, catalog.layouts.len);
        @memset(zero, null);
        return .{ .a = a, .catalog = catalog, .extent = extent, .zero = zero };
    }

    fn deinit(self: *Scan) void {
        self.stack.deinit(self.a);
        self.a.free(self.zero);
    }

    fn value(self: *Scan, literal: p.Literal) Error!void {
        var reader: data.wire.Reader = .{ .input = literal.bytes };
        try self.enter(literal.schema, 1, &reader);
        while (self.stack.items.len != 0) {
            const frame = &self.stack.items[self.stack.items.len - 1];
            if (frame.at == frame.count) {
                const done = self.stack.pop().?;
                const size = self.extent.bytes - done.before;
                if (self.catalog.minimum[@intCast(done.schema)] == 0)
                    self.zero[@intCast(done.schema)] = size;
                try self.extent.add(size *| (done.repeat - 1));
                continue;
            }
            const uniform = frame.children.len == 1;
            const child = frame.children[if (uniform) 0 else @intCast(frame.at)];
            const repetitions = if (uniform and self.catalog.minimum[@intCast(child)] == 0)
                frame.count - frame.at
            else
                1;
            frame.at += repetitions;
            try self.enter(child, repetitions, &reader);
        }
        try reader.finish();
    }

    fn enter(self: *Scan, schema: p.Id, repeat: u64, r: *data.wire.Reader) Error!void {
        const id: usize = @intCast(schema);
        if (self.zero[id]) |size| return self.extent.add(size *| repeat);
        const shape = self.catalog.schemas[id];
        const layout = &self.catalog.layouts[id];
        var frame: Frame = .{ .schema = schema, .before = self.extent.bytes, .repeat = repeat };
        switch (layout.kind) {
            .scalar => _ = try r.take(data.scalar.width(shape).?),
            .empty => {},
            .tag => _ = try encoding.variantTag(layout.children.len, r),
            .blob => {
                const bytes = try r.bytes();
                try self.extent.length(bytes.len);
                if (bytes.len > 0) try self.extent.add(8 + std.mem.alignForward(u64, bytes.len, 8));
            },
            .product => {
                try self.extent.length(layout.children.len);
                try self.extent.add((1 + @as(u64, layout.children.len)) * 8);
                frame.children = layout.children;
                frame.count = layout.children.len;
            },
            .sum => {
                const tag = try encoding.variantTag(layout.children.len, r);
                try self.extent.add(16);
                frame.children = layout.children[@intCast(tag)..][0..1];
                frame.count = 1;
            },
            .sequence => {
                frame.count = try encoding.itemCount(shape, r);
                try self.extent.length(frame.count);
                if (frame.count != 0) try self.extent.add(16 + frame.count * 8);
                frame.children = (&layout.element)[0..1];
            },
        }
        if (frame.count != 0) return self.stack.append(self.a, frame);
        const size = self.extent.bytes - frame.before;
        if (self.catalog.minimum[id] == 0) self.zero[id] = size;
        try self.extent.add(size *| (repeat - 1));
    }
};

pub fn preflight(
    a: std.mem.Allocator,
    catalog: *const repr.Catalog,
    literal: p.Literal,
    extent: *Extent,
) Error!void {
    var scan = try Scan.init(a, catalog, extent);
    defer scan.deinit();
    try scan.value(literal);
}

pub fn preflightImage(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    extent: *Extent,
    index: *?p.Id,
) Error!void {
    index.* = null;
    const program = admitted.program();
    var catalog = try repr.Catalog.forLiterals(a, admitted);
    defer catalog.deinit(a);
    var scan = try Scan.init(a, &catalog, extent);
    defer scan.deinit();
    for (program.constants, 0..) |literal, i| {
        std.debug.assert(admitted.schemaFacts().exportable[@intCast(literal.schema)]);
        index.* = i;
        try extent.add(@sizeOf(repr.Literal));
        try scan.value(literal);
    }
    index.* = null;
}

pub fn bound(entries: []const repr.Literal, admitted: *const data.program_image.Admitted) bool {
    const source = admitted.program().constants;
    if (entries.len != source.len) return false;
    for (entries, source) |entry, *literal| if (entry.source != literal) return false;
    return true;
}

pub fn prepareBase(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
) (std.mem.Allocator.Error || data.scalar.Error)![]const repr.Literal {
    const program = admitted.program();
    const entries = try a.alloc(repr.Literal, program.constants.len);
    errdefer a.free(entries);
    for (entries, program.constants) |*entry, *literal| {
        const shape = program.schemas[@intCast(literal.schema)];
        entry.* = .{
            .source = literal,
            .word = if (data.scalar.width(shape) != null)
                std.mem.readInt(u64, &try data.scalar.fromBytes(shape, literal.bytes), .little)
            else
                0,
        };
    }
    return entries;
}

pub fn prepare(
    arena: std.mem.Allocator,
    catalog: *const repr.Catalog,
    source: []const p.Literal,
) Error![]const repr.Literal {
    const result = try arena.alloc(repr.Literal, source.len);
    var heap: repr.Heap = .{ .backing = arena, .mortal = false };
    var decoder: codec.Codec = .{ .catalog = catalog, .heap = &heap };
    defer decoder.deinit();
    for (source, result) |*literal, *entry| {
        entry.* = .{
            .source = literal,
            .word = try decoder.decode(literal.schema, literal.bytes),
        };
        if (@import("builtin").is_test) Test.decodes += 1;
    }
    return result;
}

pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    catalog: repr.Catalog,
    entries: []const repr.Literal,

    pub fn create(
        allocator: std.mem.Allocator,
        admitted: *const data.program_image.Admitted,
    ) Error!*const Prepared {
        const self = try allocator.create(Prepared);
        errdefer allocator.destroy(self);
        self.arena = .init(allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        const program = admitted.program();
        const minimum = admitted.schemaFacts().minimum;
        self.catalog = try repr.Catalog.init(arena, program.schemas, minimum);
        self.entries = try prepare(arena, &self.catalog, program.constants);
        return self;
    }

    pub fn destroy(self: *const Prepared) void {
        const owned = @constCast(self);
        const a = self.arena.child_allocator;
        owned.arena.deinit();
        a.destroy(owned);
    }
};
