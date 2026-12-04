// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const pressure = @import("allocation_budget.zig");
const ElementOffsets = @import("element_offsets.zig").ElementOffsets;
const heap = @import("store.zig");
const Arena = std.heap.ArenaAllocator;

pub const Storage = struct {
    owner: pressure.Owner = .{ .release_fn = release },
    offsets: ElementOffsets,
    scratch: Arena.State = .init,
    data_projections: heap.Projections = .empty,
    projection_heads: std.AutoHashMapUnmanaged(u64, heap.DataProjection) = .empty,
    projections_borrowed: bool = false,
    projection_retirements: usize = 0,
    head_retirements: usize = 0,

    pub fn create(allocator: std.mem.Allocator) ?*Storage {
        const self = pressure.optional(allocator).create(Storage) catch return null;
        self.* = .{ .offsets = .{ .allocator = allocator } };
        if (pressure.domainOf(allocator)) |domain| domain.register(&self.owner);
        return self;
    }

    pub fn destroy(self: *Storage) void {
        const allocator = self.offsets.allocator;
        if (pressure.domainOf(allocator)) |domain| domain.unregister(&self.owner);
        self.scratch.promote(allocator).deinit();
        self.offsets.deinit();
        self.data_projections.deinit(allocator);
        self.projection_heads.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn releaseProjections(self: *Storage) bool {
        if (self.projections_borrowed) return false;
        if (self.data_projections.capacity() == 0 and self.projection_heads.capacity() == 0)
            return false;
        self.projections_borrowed = true;
        defer self.projections_borrowed = false;
        const allocator = self.offsets.allocator;
        self.data_projections.clearAndFree(allocator);
        self.projection_heads.clearAndFree(allocator);
        self.projection_retirements = 0;
        self.head_retirements = 0;
        return true;
    }

    fn release(owner: *pressure.Owner) bool {
        const self: *Storage = @alignCast(@fieldParentPtr("owner", owner));
        const offsets = self.offsets.release();
        const projections = self.releaseProjections();
        const scratch = self.scratch.used_list != null or self.scratch.free_list != null;
        if (scratch) {
            const idle = self.scratch;
            self.scratch = .init;
            idle.promote(self.offsets.allocator).deinit();
        }
        return offsets or projections or scratch;
    }
};
