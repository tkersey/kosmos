// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const Error = @import("runtime_types.zig").Error;
const EncodedOrigin = @import("store.zig").EncodedOrigin;
const allocation = @import("allocation_budget.zig");

pub const ElementOffsets = struct {
    pub const Key = struct { blob: u64, container_offset: usize, element: p.Id };
    pub const View = struct { origin: EncodedOrigin, byte_offset: usize, element: p.Id };
    allocator: std.mem.Allocator,
    positions: std.AutoArrayHashMapUnmanaged(Key, std.ArrayList(usize)) = .empty,
    scans: u64 = 0,
    borrowed: bool = false,

    pub fn deinit(self: *ElementOffsets) void {
        self.clear();
        self.positions.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *ElementOffsets) void {
        self.borrowed = true;
        defer self.borrowed = false;
        self.clearLists();
    }

    fn clearLists(self: *ElementOffsets) void {
        for (self.positions.values()) |*list| list.deinit(self.allocator);
        self.positions.clearRetainingCapacity();
    }

    pub fn release(self: *ElementOffsets) bool {
        if (self.borrowed or self.positions.capacity() == 0) return false;
        self.borrowed = true;
        defer self.borrowed = false;
        self.clearLists();
        self.positions.clearAndFree(self.allocator);
        return true;
    }

    pub fn prune(self: *ElementOffsets, alive: []const bool) void {
        self.borrowed = true;
        defer self.borrowed = false;
        var i = self.positions.count();
        while (i > 0) {
            i -= 1;
            const blob = self.positions.keys()[i].blob;
            if (blob < alive.len and alive[@intCast(blob)]) continue;
            self.positions.values()[i].deinit(self.allocator);
            self.positions.swapRemoveAt(i);
        }
    }

    pub fn seek(
        self: *ElementOffsets,
        view: View,
        blob: []const u8,
        index: u64,
        reader_context: anytype,
    ) Error!usize {
        const origin = view.origin;
        std.debug.assert(origin.container_offset <= view.byte_offset);
        std.debug.assert(view.byte_offset <= blob.len);
        if (index == 0) return 0;
        const key: Key = .{
            .blob = origin.blob.id,
            .container_offset = origin.container_offset,
            .element = view.element,
        };
        const target = std.math.add(u64, origin.container_index, index) catch
            return error.InvalidLength;
        const container = blob[origin.container_offset..];
        const base = view.byte_offset - origin.container_offset;
        if (try self.locate(key, container, target, reader_context)) |located| {
            std.debug.assert(located >= base);
            return located - base;
        }
        var reader: data.wire.Reader = .{ .input = container, .position = base };
        var remaining = index;
        if (self.positions.get(key)) |list| {
            const last = list.items.len - 1;
            if (last > origin.container_index) {
                reader.position = list.items[last];
                remaining = target - last;
            }
        }
        while (remaining > 0) : (remaining -= 1) {
            _ = try reader_context.readElement(view.element, &reader, null);
            self.scans +|= 1;
        }
        return reader.position - base;
    }

    fn locate(
        self: *ElementOffsets,
        key: Key,
        encoded: []const u8,
        target: u64,
        reader_context: anytype,
    ) Error!?usize {
        const wanted = std.math.cast(usize, target) orelse return null;
        const capacity = std.math.add(usize, wanted, 1) catch return null;
        if (self.positions.get(key)) |list| {
            if (wanted < list.items.len) return list.items[wanted];
        }
        const optional = allocation.optional(self.allocator);
        self.borrowed = true;
        defer self.borrowed = false;
        const entry = self.positions.getOrPut(optional, key) catch return null;
        const list = entry.value_ptr;
        if (!entry.found_existing) list.* = .empty;
        list.ensureTotalCapacity(optional, capacity) catch {
            if (!entry.found_existing) self.positions.swapRemoveAt(entry.index);
            return null;
        };
        if (!entry.found_existing) list.appendAssumeCapacity(0);
        var reader: data.wire.Reader = .{ .input = encoded, .position = list.getLast() };
        while (list.items.len <= wanted) {
            _ = reader_context.readElement(key.element, &reader, optional) catch |err|
                return if (err == error.OutOfMemory) null else err;
            self.scans +|= 1;
            list.appendAssumeCapacity(reader.position);
        }
        return reader.position;
    }
};
