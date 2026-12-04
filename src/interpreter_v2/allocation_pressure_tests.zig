// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const pressure = @import("allocation_budget.zig");
const Budget = pressure.Budget;
const Owner = pressure.Owner;

const Idle = struct {
    budget: *Budget,
    bytes: ?[]u8,
    owner: Owner = .{ .release_fn = release },
    calls: usize = 0,

    fn release(owner: *Owner) bool {
        const self: *Idle = @fieldParentPtr("owner", owner);
        self.calls += 1;
        std.debug.assert(!self.budget.domain.release());
        const bytes = self.bytes orelse return false;
        self.budget.allocator().free(bytes);
        self.bytes = null;
        return true;
    }
};

test "true_shortage_retries_once with bytes freed and zero times without" {
    for ([_]usize{ 0, 24 }) |cached| {
        var budget: Budget = .{ .parent = std.testing.allocator, .limit = 64 };
        const a = budget.allocator();
        var idle: Idle = .{
            .budget = &budget,
            .bytes = if (cached != 0) try a.alloc(u8, cached) else null,
        };
        defer if (idle.bytes) |bytes| a.free(bytes);
        budget.domain.register(&idle.owner);
        defer budget.domain.unregister(&idle.owner);
        try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 65));
        try std.testing.expectEqual(1, idle.calls);
        try std.testing.expectEqual(@intFromBool(cached != 0), budget.retries);
        try std.testing.expectEqual(65, budget.required);
        try std.testing.expect(budget.failed);
    }
}

test "backing refusal matches release immediately before the same request" {
    for ([_]bool{ true, false }) |forced| {
        var buffer: [64]u8 = undefined;
        var backing = std.heap.FixedBufferAllocator.init(&buffer);
        var budget: Budget = .{ .parent = backing.allocator(), .limit = 1024 };
        const a = budget.allocator();
        var idle: Idle = .{ .budget = &budget, .bytes = try a.alloc(u8, 40) };
        defer if (idle.bytes) |bytes| a.free(bytes);
        budget.domain.register(&idle.owner);
        defer budget.domain.unregister(&idle.owner);
        if (forced) try std.testing.expect(budget.domain.release());
        const bytes = try a.alloc(u8, 60);
        defer a.free(bytes);
        try std.testing.expectEqual(1, idle.calls);
        try std.testing.expectEqual(@intFromBool(!forced), budget.retries);
        try std.testing.expectEqual(60, budget.required);
        try std.testing.expectEqual(60, budget.peak);
        try std.testing.expect(!budget.failed);
    }
}

test "handled backing pressure retracts only the provisional refusal" {
    const Observation = struct {
        var discarded: usize = 0;
        fn discard() void {
            discarded += 1;
        }
    };
    var buffer: [64]u8 = undefined;
    var backing = std.heap.FixedBufferAllocator.init(&buffer);
    var budget: Budget = .{
        .parent = backing.allocator(),
        .limit = 128,
        .discard_backing_refusal = Observation.discard,
    };
    const a = budget.allocator();
    var idle: Idle = .{ .budget = &budget, .bytes = try a.alloc(u8, 48) };
    defer if (idle.bytes) |bytes| a.free(bytes);
    budget.domain.register(&idle.owner);
    defer budget.domain.unregister(&idle.owner);
    Observation.discarded = 0;
    try std.testing.expectError(error.OutOfMemory, pressure.optional(a).alloc(u8, 64));
    try std.testing.expectEqual(1, Observation.discarded);
    const bytes = try a.alloc(u8, 64);
    defer a.free(bytes);
    try std.testing.expectEqual(2, Observation.discarded);
    try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 1));
    try std.testing.expectEqual(2, Observation.discarded);
    try std.testing.expect(!budget.failed);
}

test "true_shortage_retries_once at the backing allocator" {
    const Refusing = struct {
        calls: usize = 0,
        denied: bool = false,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{
                .alloc = allocate,
                .resize = std.mem.Allocator.noResize,
                .remap = std.mem.Allocator.noRemap,
                .free = free,
            } };
        }

        fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.denied) return null;
            return std.testing.allocator.rawAlloc(len, alignment, ra);
        }

        fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            std.testing.allocator.rawFree(bytes, alignment, ra);
        }
    };
    for ([_]bool{ false, true }) |retained| {
        var parent: Refusing = .{};
        var budget: Budget = .{ .parent = parent.allocator(), .limit = 64 };
        const a = budget.allocator();
        var idle: Idle = .{
            .budget = &budget,
            .bytes = if (retained) try a.alloc(u8, 24) else null,
        };
        defer if (idle.bytes) |bytes| a.free(bytes);
        budget.domain.register(&idle.owner);
        defer budget.domain.unregister(&idle.owner);
        parent.calls = 0;
        parent.denied = true;
        try std.testing.expectError(error.OutOfMemory, a.alloc(u8, 32));
        try std.testing.expectEqual(@as(usize, if (retained) 2 else 1), parent.calls);
        try std.testing.expectEqual(32, budget.required);
        try std.testing.expect(!budget.failed);
    }
}

test "a caller retaining its own allocator table selects its own release domain" {
    var budget: Budget = .{ .parent = std.testing.allocator, .limit = 128 };
    const original = budget.allocator();
    var forwarding = original.vtable.*;
    std.mem.doNotOptimizeAway(&forwarding);
    const wrapper: std.mem.Allocator = .{ .ptr = original.ptr, .vtable = &forwarding };
    try std.testing.expect(pressure.domainOf(wrapper) == null);
    try std.testing.expect(pressure.optional(wrapper).vtable == &forwarding);
    try std.testing.expect(pressure.domainOf(original) == &budget.domain);
}
