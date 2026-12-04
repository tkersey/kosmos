// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const Budget = @import("allocation_budget.zig").Budget;
const DataProjection = @import("store.zig").DataProjection;
const Store = @import("store.zig").Store;
const Backing = @import("allocation_budget.zig").Backing;

pub const Poison = struct {
    memory: std.heap.FixedBufferAllocator,

    pub fn allocator(self: *Poison) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn allocate(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Poison = @ptrCast(@alignCast(ptr));
        return self.memory.allocator().rawAlloc(len, alignment, ra);
    }

    fn free(ptr: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Poison = @ptrCast(@alignCast(ptr));
        @memset(bytes, 0xdb);
        self.memory.allocator().rawFree(bytes, alignment, ra);
    }
};

fn warmScratch(storage: *Store) !void {
    var scratch = storage.takeScratch();
    defer storage.retainScratch(&scratch);
    const bytes = try scratch.allocator().alloc(u8, 1024);
    @memset(bytes, 0x5e);
}

fn useActiveScratch(forced: bool) ![64]u8 {
    var memory: [32 * 1024]u8 align(16) = undefined;
    var poison: Poison = .{ .memory = .init(&memory) };
    var budget: Budget = .{ .parent = poison.allocator(), .limit = memory.len };
    var parked: Store = .{ .allocator = budget.allocator() };
    defer parked.deinit();
    var active: Store = .{ .allocator = budget.allocator() };
    defer active.deinit();
    try warmScratch(&parked);
    try warmScratch(&active);
    var scratch = active.takeScratch();
    defer active.retainScratch(&scratch);
    const bytes = try scratch.allocator().create([64]u8);
    for (bytes, 0..) |*byte, i| byte.* = @intCast(i);
    budget.limit = budget.live;
    if (forced) try std.testing.expect(budget.domain.release());
    const work = try active.allocator.alloc(u8, 256);
    defer active.allocator.free(work);
    @memset(work, 0x34);
    for (bytes, 0..) |byte, i| {
        if (byte == i) continue;
        scratch.state = .init;
        return error.ActiveScratchReleased;
    }
    try std.testing.expect(!budget.failed);
    return bytes.*;
}

test "active_scratch_survives pressure with another resident parked" {
    const forced = try useActiveScratch(true);
    const pressured = try useActiveScratch(false);
    try std.testing.expectEqualSlices(u8, &forced, &pressured);
}

test "mandatory allocation releases idle owners on a shared budget" {
    const Warm = enum { offsets, projections, scratch, all };
    inline for (std.meta.tags(Warm)) |warm| {
        var budget: Budget = .{ .parent = std.testing.allocator, .limit = std.math.maxInt(usize) };
        var store: Store = .{ .allocator = budget.allocator() };
        defer store.deinit();
        const storage = store.ensureCache() orelse return error.OutOfMemory;
        const live = budget.live;
        if (warm == .offsets or warm == .all) {
            const entry = try storage.offsets.positions.getOrPut(storage.offsets.allocator, .{
                .blob = 0,
                .container_offset = 0,
                .element = 0,
            });
            entry.value_ptr.* = .empty;
            try entry.value_ptr.append(storage.offsets.allocator, 0);
        }
        if (warm == .projections or warm == .all) {
            const key: DataProjection = .{ .blob = 0, .schema = 0, .field = 0 };
            try std.testing.expect(store.rememberProjection(key, .{
                .schema = 0,
                .body = .{ .blob = .{ .id = 1 } },
            }));
            try std.testing.expect(storage.projection_heads.count() == 1);
        }
        if (warm == .scratch or warm == .all) try warmScratch(&store);
        const retained = budget.live - live;
        try std.testing.expect(retained > 0);
        budget.limit = budget.live;
        const request = try budget.allocator().alloc(u8, retained);
        defer budget.allocator().free(request);
        try std.testing.expectEqual(live + retained, budget.live);
        try std.testing.expect(!budget.failed);
    }
}

test "native backing pressure releases scratch without a caller budget" {
    for ([_]bool{ true, false }) |forced| {
        var buffer: [12288]u8 align(16) = undefined;
        var memory = std.heap.FixedBufferAllocator.init(&buffer);
        var backing: Backing = .{ .parent = memory.allocator() };
        var subject: Store = .{ .allocator = backing.allocator() };
        defer subject.deinit();
        _ = subject.ensureCache() orelse return error.OutOfMemory;
        const available = buffer.len - memory.end_index;
        try warmScratch(&subject);
        if (forced) try std.testing.expect(backing.domain.release());
        const result = try subject.allocator.alloc(u8, available);
        defer subject.allocator.free(result);
        @memset(result, 0x35);
        try std.testing.expectEqual(buffer.len, memory.end_index);
        try std.testing.expect(!backing.domain.release());
    }
}

test "a cacheless store consumes no registration or optional fill budget" {
    var budget: Budget = .{ .parent = std.testing.allocator, .limit = 0 };
    var store: Store = .{ .allocator = budget.allocator() };
    defer store.deinit();
    const key: DataProjection = .{ .blob = 0, .schema = 0, .field = 0 };
    try std.testing.expect(store.lookupProjection(key) == null);
    var scratch = store.takeScratch();
    store.retainScratch(&scratch);
    try std.testing.expectEqual(0, store.projectionCount());
    try std.testing.expect(!store.rememberProjection(key, .{
        .schema = 0,
        .body = .{ .scalar = @splat(0) },
    }));
    try std.testing.expect(store.cache == null and budget.domain.first == null);
    try std.testing.expectEqual(0, budget.live);
    try std.testing.expectEqual(0, budget.required);
    try std.testing.expect(!budget.failed);
}
