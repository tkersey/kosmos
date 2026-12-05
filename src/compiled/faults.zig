// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");

comptime {
    if (builtin.omit_frame_pointer) @compileError("the fault injector walks frame pointers");
}

pub const frames_max = 1024;

pub const Sites = struct {
    keys: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *Sites, ledger: std.mem.Allocator) void {
        var keys = self.keys.keyIterator();
        while (keys.next()) |key| ledger.free(key.*);
        self.keys.deinit(ledger);
        self.* = undefined;
    }

    pub fn add(self: *Sites, ledger: std.mem.Allocator, site: []const u8) !bool {
        if (self.keys.contains(site)) return false;
        try self.keys.ensureUnusedCapacity(ledger, 1);
        self.keys.putAssumeCapacityNoClobber(try ledger.dupe(u8, site), {});
        return true;
    }

    pub fn contains(self: *const Sites, site: []const u8) bool {
        return self.keys.contains(site);
    }

    pub fn count(self: *const Sites) usize {
        return self.keys.count();
    }

    pub fn iterator(self: *const Sites) std.StringHashMapUnmanaged(void).KeyIterator {
        return self.keys.keyIterator();
    }
};

pub const Faults = struct {
    backing: std.mem.Allocator,
    ledger: std.mem.Allocator,
    boundary: usize = 0,
    sites: Sites = .{},
    failed: Sites = .{},
    allocations: usize = 0,
    fail_at: ?usize = null,
    by_site: bool = false,
    failures: usize = 0,

    pub fn deinit(self: *Faults) void {
        self.sites.deinit(self.ledger);
        self.failed.deinit(self.ledger);
        self.* = undefined;
    }

    pub fn allocator(self: *Faults) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn injected(self: *Faults, site: []const u8) bool {
        defer self.allocations += 1;
        if (self.fail_at) |index| if (index == self.allocations) return true;
        _ = self.sites.add(self.ledger, site) catch return false;
        if (!self.by_site) return false;
        return self.failed.add(self.ledger, site) catch false;
    }

    fn alloc(context: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Faults = @ptrCast(@alignCast(context));
        var chain: [frames_max]usize = undefined;
        const depth = stack(@frameAddress(), self.boundary, &chain);
        std.debug.assert(depth != 0 and chain[0] == @returnAddress());
        if (self.injected(std.mem.sliceAsBytes(chain[0..depth]))) {
            self.failures += 1;
            return null;
        }
        return self.backing.rawAlloc(n, alignment, ra);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Faults = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ra);
    }
};

fn stack(frame: usize, boundary: usize, chain: *[frames_max]usize) usize {
    var at = frame;
    for (chain, 0..) |*address, depth| {
        if (at == 0 or !std.mem.isAligned(at, @alignOf(usize))) return depth;
        if (boundary != 0 and at >= boundary) return depth;
        const record: *const [2]usize = @ptrFromInt(at);
        address.* = record[1];
        if (record[0] <= at) return depth + 1;
        at = record[0];
    }
    @panic("an allocation's call chain exceeds the fault injector's frame bound");
}
