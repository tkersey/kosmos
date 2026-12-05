// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const repr = @import("repr.zig");
const ops = @import("../base/ops.zig");
const encoding = @import("../interpreter_v2/value_encoding.zig");
const Word = repr.Word;

pub const Error = repr.Error || data.wire.Error;

fn Cursor(comptime Base: type) type {
    return struct {
        children: []const p.Id,
        uniform: bool,
        base: Base,
        index: usize,
        count: usize,

        fn child(self: @This()) p.Id {
            return if (self.uniform) self.children[0] else self.children[self.index];
        }
    };
}

const Frame = Cursor([*]Word);
const Pending = Cursor([*]const Word);

pub const Codec = struct {
    catalog: *const repr.Catalog,
    heap: *repr.Heap,
    frames: std.ArrayList(Frame) = .empty,

    pub fn deinit(self: *Codec) void {
        self.frames.deinit(self.heap.backing);
        self.* = undefined;
    }

    pub fn decode(self: *Codec, schema: p.Id, input: []const u8) Error!Word {
        var reader: data.wire.Reader = .{ .input = input };
        const root = try self.read(schema, &reader);
        try reader.finish();
        return root;
    }

    pub fn read(self: *Codec, schema: p.Id, reader: *data.wire.Reader) Error!Word {
        var root: Word = 0;
        self.frames.clearRetainingCapacity();
        try self.place(schema, &root, reader);
        while (self.frames.items.len != 0) {
            const top = &self.frames.items[self.frames.items.len - 1];
            if (top.index == top.count) {
                _ = self.frames.pop();
                continue;
            }
            const child = top.child();
            const destination = &top.base[top.index];
            top.index += 1;
            try self.place(child, destination, reader);
        }
        return root;
    }

    fn place(
        self: *Codec,
        schema: p.Id,
        destination: *Word,
        reader: *data.wire.Reader,
    ) Error!void {
        const layout = self.catalog.layouts[@intCast(schema)];
        const shape = self.catalog.schemas[@intCast(schema)];
        switch (layout.kind) {
            .scalar => {
                const encoded = try reader.take(data.scalar.width(shape).?);
                destination.* = ops.index(try data.scalar.fromBytes(shape, encoded));
            },
            .empty => destination.* = repr.empty,
            .tag => destination.* = repr.tagged(
                try encoding.variantTag(layout.children.len, reader),
            ),
            .blob => destination.* = try self.blob(shape, reader),
            .product => {
                const cell = try self.heap.product(layout.children.len);
                destination.* = cell;
                try self.push(layout.children, false, repr.fields(cell), layout.children.len);
            },
            .sum => {
                const selected = try encoding.variantTag(layout.children.len, reader);
                const cell = try self.heap.sum(@intCast(selected), 0);
                destination.* = cell;
                const child = layout.children[@intCast(selected)..][0..1];
                try self.push(child, true, repr.fields(cell), 1);
            },
            .sequence => {
                const count = try encoding.itemCount(shape, reader);
                if (!ops.fits(shape, count, 0)) return error.InvalidValue;
                if (count == 0) {
                    destination.* = 0;
                    return;
                }
                const least = self.catalog.minimum[@intCast(layout.element)];
                if (least != 0 and count > (reader.input.len -| reader.position) / least)
                    return error.Truncated;
                const size: usize = try self.heap.extent(count);
                const repeat = !self.heap.mortal and least == 0;
                const cell = if (repeat)
                    try self.heap.repeatedSequence(@intCast(size))
                else
                    try self.heap.sequence(size, size);
                destination.* = cell;
                const element = (&self.catalog.layouts[@intCast(schema)].element)[0..1];
                try self.push(element, true, repr.elements(cell), if (repeat) 1 else size);
            },
        }
    }

    fn push(
        self: *Codec,
        children: []const p.Id,
        uniform: bool,
        base: [*]Word,
        count: usize,
    ) Error!void {
        try self.frames.append(self.heap.backing, .{
            .children = children,
            .uniform = uniform,
            .base = base,
            .index = 0,
            .count = count,
        });
    }

    fn blob(self: *Codec, shape: p.Schema, reader: *data.wire.Reader) Error!Word {
        const encoded = try reader.bytes();
        if (ops.blobFault(shape, encoded)) |fault| return switch (fault) {
            .invalid_utf8 => error.InvalidUtf8,
            else => error.InvalidValue,
        };
        return self.heap.filled(&.{encoded});
    }
};

pub const Encoder = struct {
    catalog: *const repr.Catalog,
    allocator: std.mem.Allocator,
    frames: std.ArrayList(Pending) = .empty,

    pub fn deinit(self: *Encoder) void {
        self.frames.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn encode(self: *Encoder, schema: p.Id, word: Word, out: *std.ArrayList(u8)) Error!void {
        const length = try self.measure(schema, word);
        try out.ensureTotalCapacityPrecise(self.allocator, out.items.len + length);
        var writer: data.wire.Writer = .{ .output = out.unusedCapacitySlice()[0..length] };
        try self.write(schema, word, &writer);
        std.debug.assert(writer.position == length);
        out.items.len += length;
    }

    pub fn encodeAlloc(
        self: *Encoder,
        schema: p.Id,
        word: Word,
        a: std.mem.Allocator,
    ) Error![]u8 {
        const bytes = try a.alloc(u8, try self.measure(schema, word));
        errdefer a.free(bytes);
        var writer: data.wire.Writer = .{ .output = bytes };
        try self.write(schema, word, &writer);
        std.debug.assert(writer.position == bytes.len);
        return bytes;
    }

    fn measure(self: *Encoder, schema: p.Id, word: Word) Error!usize {
        var writer: data.wire.Writer = .{};
        try self.write(schema, word, &writer);
        return writer.position;
    }

    fn write(self: *Encoder, schema: p.Id, word: Word, writer: *data.wire.Writer) Error!void {
        self.frames.clearRetainingCapacity();
        try self.emit(schema, word, writer);
        while (self.frames.items.len != 0) {
            const top = &self.frames.items[self.frames.items.len - 1];
            if (top.index == top.count) {
                _ = self.frames.pop();
                continue;
            }
            const child = top.child();
            const value = top.base[top.index];
            top.index += 1;
            try self.emit(child, value, writer);
        }
    }

    fn emit(self: *Encoder, schema: p.Id, word: Word, writer: *data.wire.Writer) Error!void {
        const layout = self.catalog.layouts[@intCast(schema)];
        const shape = self.catalog.schemas[@intCast(schema)];
        if (layout.kind == .scalar) {
            const bits = ops.bitsOf(word);
            return writer.put(bits[0..data.scalar.width(shape).?]);
        }
        if (layout.kind == .blob) return writer.bytes(repr.bytes(word));
        const tagged = layout.kind == .tag or layout.kind == .sum;
        const tag = if (tagged) repr.discriminant(word, layout.kind) else 0;
        if (tagged and tag >= layout.children.len) return error.InvalidValue;
        const count = if (layout.kind == .sequence) repr.length(word) else layout.children.len;
        try encoding.prefix(writer, shape, tag, count);
        switch (layout.kind) {
            .product => try self.push(layout.children, false, repr.fields(word), count),
            .sum => {
                const child = layout.children[@intCast(tag)..][0..1];
                try self.push(child, true, repr.fields(word), 1);
            },
            .sequence => if (count != 0 and !repr.repeated(word)) try self.push(
                (&self.catalog.layouts[@intCast(schema)].element)[0..1],
                true,
                repr.elements(word),
                count,
            ),
            .scalar, .empty, .tag, .blob => {},
        }
    }

    fn push(
        self: *Encoder,
        children: []const p.Id,
        uniform: bool,
        base: [*]const Word,
        count: usize,
    ) Error!void {
        try self.frames.append(self.allocator, .{
            .children = children,
            .uniform = uniform,
            .base = base,
            .index = 0,
            .count = count,
        });
    }
};
