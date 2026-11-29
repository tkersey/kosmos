// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const g = data.graph;
const ps = data.process_state;
const base = @import("../base/session.zig");
const Store = @import("../interpreter_v2/store.zig").Store;
const compiled = @import("session.zig");
const engine = @import("engine.zig");
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const repr = @import("repr.zig");

pub const Bound = struct {
    frames: u64,
    registers: u64,
    words: u64,
    bytes: u64,

    pub fn fitting(self: Bound, limits: compiled.Limits) ?u64 {
        if (self.frames > limits.main.frames or self.registers > limits.main.registers or
            self.words > limits.heap_words) return null;
        return self.bytes;
    }
};

const Shape = struct {
    session: *const compiled.Session,
    frames: u64 = 0,
    registers: u64 = 0,
    heap_words: u64 = 0,
    cells: u64 = 0,
    encoded: u64 = 0,
    bindings: u64 = 0,
    blobs: u64 = 0,
    encoder_scratch: u64 = 0,
    payload: u64 = 0,

    fn frame(self: *Shape, block: u64) void {
        const p = self.session.program;
        const function = p.blocks[@intCast(block)].function;
        self.frames += 1;
        self.registers +|= p.functions[@intCast(function)].layout.slots.len;
    }

    fn value(self: *Shape, item: g.Value, blobs: []const g.Blob, store: ?*const Store) ?u64 {
        const schemas = self.session.program.schemas;
        const schema = schemas[@intCast(item.schema)];
        if (item.body == .scalar) return data.scalar.width(schema);
        const structural = item.body == .reference;
        var count: u64 = 0;
        var tag: u64 = 0;
        var wire: u64 = 0;
        if (structural) {
            const root = store orelse return null;
            const id = item.body.reference.id;
            const record = root.get(.{ .id = id }) catch return null;
            if (record != .aggregate) return null;
            const node = record.aggregate;
            const cursor = root.encoded_sequences.get(@intCast(id));
            count = if (cursor) |c| c.count else node.fields.len;
            tag = node.tag;
            if (cursor) |c| {
                wire = c.length;
            } else for (node.fields) |field| {
                if (field.body != .scalar) return null;
                wire +|= data.scalar.width(schemas[@intCast(field.schema)]) orelse return null;
            }
            wire +|= switch (schema) {
                .product, .array => 0,
                .sum => data.wire.naturalLength(tag),
                .seq, .vector => data.wire.naturalLength(count),
                else => return null,
            };
            self.encoded +|= wire +| 64;
            const fields = node.fields.len;
            self.encoder_scratch = @max(self.encoder_scratch, 6 *| (2048 +| 640 *| fields));
        } else {
            if (item.body != .blob) return null;
            const bytes = blobs[@intCast(item.body.blob.id)].bytes;
            wire = bytes.len;
            var reader: data.wire.Reader = .{ .input = bytes };
            switch (schema) {
                .bytes, .text, .bounded_bytes, .bounded_text => count = reader.natural() catch
                    return null,
                .sum => tag = reader.natural() catch return null,
                .seq, .vector => count = reader.natural() catch return null,
                .array => |array| count = array.length,
                else => {},
            }
        }
        if (count > std.math.maxInt(u32)) return null;
        const words = flatWords(schemas, item.schema, count, tag) orelse return null;
        self.blobs += 1;
        self.heap_words +|= words;
        self.cells += @intFromBool(words != 0);
        return wire;
    }

    fn bound(self: Shape, graph: u64) ?Bound {
        const limits = self.session.limits.main;
        const executor = @sizeOf(@TypeOf(self.session.executor.?.*));
        const files = @as(u64, limits.frames) * @sizeOf(engine.Frame) +
            @as(u64, limits.registers) * @sizeOf(repr.Word);
        const image = self.session.code.main.image;
        const moves = @max(image.moves_max, std.mem.alignForward(u64, image.slots_max, 8) / 8);
        const arguments = if (image.operands_max > kci.operands_max) image.operands_max else 0;
        const move_words = if (moves > lower.moves_max) moves else 0;
        const wide = @as(u64, arguments) * (@sizeOf(repr.Native) + @sizeOf(repr.Word)) +
            move_words * @sizeOf(repr.Word);
        const sites = self.frames *| @sizeOf(engine.Site);
        const heap = if (self.cells == 0) 0 else @sizeOf(repr.Word) *|
            (256 +| self.heap_words *| 5) +| 1024 +| self.cells *| 256;
        const codec: u64 = if (self.blobs == 0) 0 else 2 * 512;
        const output = 3 *| (self.payload +| 10) +| 2 * std.atomic.cache_line;
        const growth = (std.atomic.cache_line + 127) / 128;
        const bytes = executor +| files +| wide +| sites +| (graph +| heap +| codec) *| growth +|
            output;
        if (bytes >= std.math.maxInt(usize) or self.heap_words > std.math.maxInt(u32)) return null;
        return .{
            .frames = self.frames,
            .registers = self.registers,
            .words = self.heap_words,
            .bytes = bytes,
        };
    }
};

fn flatWords(schemas: []const data.program.Schema, id: u64, count: u64, tag: u64) ?u64 {
    return switch (schemas[@intCast(id)]) {
        .bytes, .text, .bounded_bytes, .bounded_text => if (count == 0) 0 else 1 + (count +| 7) / 8,
        .product => |members| blk: {
            for (members) |member| if (data.scalar.width(schemas[@intCast(member)]) == null)
                return null;
            break :blk if (members.len == 0) 0 else 1 + @as(u64, members.len);
        },
        .sum => |members| blk: {
            if (tag >= members.len) return null;
            const selected = schemas[@intCast(members[@intCast(tag)])];
            if (data.scalar.width(selected) == null and
                !(selected == .product and selected.product.len == 0)) return null;
            for (members) |member| switch (schemas[@intCast(member)]) {
                .unit => {},
                .product => |fields| if (fields.len != 0) break :blk 2,
                else => break :blk 2,
            };
            break :blk 0;
        },
        inline .seq, .array, .vector => |sequence| blk: {
            const element = if (@TypeOf(sequence) == u64) sequence else sequence.element;
            if (data.scalar.width(schemas[@intCast(element)]) == null) return null;
            break :blk if (count == 0) 0 else 2 +| count;
        },
        else => null,
    };
}

fn fallbackBound(shape: *Shape, parked: *base.Session) !?Bound {
    const roots = parked.roots;
    if (roots.current != null or roots.evidence != null or
        roots.detached.len != 0 or roots.exit != null) return null;
    const request = try parked.request();
    const store = &parked.store;
    const blobs = store.blobs.items;
    shape.payload = shape.value(request.payload, blobs, store) orelse return null;
    var link: ?g.NodeRef = request.continuation;
    while (link) |reference| {
        if (shape.frames >= parked.frames.entries.count()) return null;
        const record = try store.get(reference);
        if (record != .continuation) return null;
        const site = record.continuation;
        if (site.evidence != null or site.region != null) return null;
        const frame = try parked.frames.get(reference.id);
        if (frame.custody.initialized) return null;
        shape.frame(site.source_block);
        var items = try parked.frames.slots.iterator(frame.view);
        while (try items.next()) |item| {
            _ = shape.value(item.value, blobs, store) orelse return null;
            shape.bindings += 1;
        }
        link = site.parent;
    }
    const nodes: u64 = @as(u64, parked.frames.entries.count()) + 1;
    const index_max = std.math.floorPowerOfTwo(u64, @min(
        std.math.maxInt(u32),
        std.math.maxInt(usize) / (3 * @sizeOf(u64)),
    ));
    if (nodes > index_max * std.hash_map.default_max_load_percentage / 100) return null;
    const buckets = std.math.ceilPowerOfTwo(u64, nodes * 100 /
        std.hash_map.default_max_load_percentage + 1) catch return null;
    const discovery = nodes * (@sizeOf(ps.Node) + @sizeOf(u64)) + 64 + 17 * @max(8, buckets);
    const lists = if (shape.blobs == 0) 0 else 1280 +| shape.blobs *| 256;
    const arena = 6 *| (shape.encoded +| shape.bindings *| (@sizeOf(ps.Binding) + 64));
    return shape.bound(discovery +| lists +| arena +| shape.encoder_scratch);
}

fn storedBound(shape: *Shape, state: ps.State, wire_bytes: u64) ?Bound {
    if (state.roots.current != null or state.roots.evidence != null or
        state.roots.detached.len != 0 or state.roots.exit != null) return null;
    for (state.nodes) |node| switch (node.record) {
        .pending => |pending| {
            shape.payload = shape.value(pending.payload, state.blobs, null) orelse return null;
        },
        .continuation => |site| {
            if (site.evidence != null or site.region != null) return null;
            shape.frame(site.source_block);
            const activation = node.activation orelse return null;
            if (activation.owners.len != 0) return null;
            shape.bindings +|= activation.bindings.len;
            for (activation.bindings) |binding| {
                _ = shape.value(binding.value, state.blobs, null) orelse return null;
            }
        },
        else => return null,
    };
    const storage = wire_bytes +| 192 +| state.nodes.len *| @sizeOf(ps.Node) +|
        state.blobs.len *| @sizeOf(g.Blob) +| shape.bindings *| (@sizeOf(ps.Binding) + 64);
    const references = 2 +| shape.frames +| shape.blobs;
    const discovery = 2048 +| 640 *| references +| 512 *| state.blobs.len;
    return shape.bound(6 *| (storage +| discovery));
}

pub fn estimate(allocator: std.mem.Allocator, session: *compiled.Session) !?Bound {
    if (session.executor != null or session.tainted) return null;
    var shape: Shape = .{ .session = session };
    return switch (session.phase) {
        .fallback => |*parked| fallbackBound(&shape, parked),
        .stored => |stored| blk: {
            var state = try data.state_image.decodeGraphBorrowed(allocator, stored.state, .{});
            defer state.deinit();
            break :blk storedBound(&shape, state.state, stored.state.len);
        },
        else => unreachable,
    };
}
