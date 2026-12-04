// Copyright (c) 2026 World contributors. MIT license.
//! Live requested-byte budgets. Allocator backing/metadata is accounted separately.
const std = @import("std");
const testing_build = @import("builtin").is_test;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Owner = struct {
    previous: ?*Owner = null,
    next: ?*Owner = null,
    release_fn: *const fn (*Owner) bool,
};

pub const Domain = struct {
    first: ?*Owner = null,
    releasing: bool = false,
    releases: if (testing_build) usize else void = if (testing_build) 0 else {},

    pub fn register(self: *Domain, owner: *Owner) void {
        owner.next = self.first;
        if (self.first) |first| first.previous = owner;
        self.first = owner;
    }

    pub fn unregister(self: *Domain, owner: *Owner) void {
        if (owner.previous) |previous| previous.next = owner.next else self.first = owner.next;
        if (owner.next) |next| next.previous = owner.previous;
        owner.previous = null;
        owner.next = null;
    }

    pub fn release(self: *Domain) bool {
        if (self.releasing) return false;
        self.releasing = true;
        defer self.releasing = false;
        var current = self.first;
        var freed = false;
        while (current) |owner| : (current = owner.next) {
            if (owner.release_fn(owner)) freed = true;
        }
        if (testing_build and freed) self.releases += 1;
        return freed;
    }
};

pub fn domainOf(a: Allocator) ?*Domain {
    if (Budget.fromAllocator(a)) |budget| return &budget.domain;
    if (Backing.fromAllocator(a)) |backing| return &backing.domain;
    return null;
}

pub fn optional(a: Allocator) Allocator {
    if (Budget.fromAllocator(a)) |budget| return budget.view(.optional);
    if (Backing.fromAllocator(a)) |backing| return backing.parent;
    return a;
}

pub const Backing = struct {
    parent: Allocator,
    domain: Domain = .{},
    const methods: Allocator.VTable = .{
        .alloc = allocate,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn forResident(parent: Allocator) error{OutOfMemory}!?*Backing {
        if (domainOf(parent) != null) return null;
        const self = try parent.create(Backing);
        self.* = .{ .parent = parent };
        return self;
    }

    pub fn destroy(self: *Backing) void {
        std.debug.assert(self.domain.first == null);
        self.parent.destroy(self);
    }

    fn fromAllocator(a: Allocator) ?*Backing {
        return if (a.vtable == &methods) @ptrCast(@alignCast(a.ptr)) else null;
    }

    pub fn allocator(self: *Backing) Allocator {
        return .{ .ptr = self, .vtable = &methods };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Backing = @ptrCast(@alignCast(ctx));
        return self.parent.rawAlloc(len, alignment, ra) orelse {
            if (!self.domain.release()) return null;
            return self.parent.rawAlloc(len, alignment, ra);
        };
    }

    fn resize(ctx: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        const self: *Backing = @ptrCast(@alignCast(ctx));
        return self.parent.rawResize(bytes, alignment, len, ra);
    }

    fn remap(ctx: *anyopaque, bytes: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *Backing = @ptrCast(@alignCast(ctx));
        return self.parent.rawRemap(bytes, alignment, len, ra);
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
        const self: *Backing = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(bytes, alignment, ra);
    }
};

pub const Budget = struct {
    parent: Allocator,
    limit: usize,
    live: usize = 0,
    peak: usize = 0,
    required: u64 = 0,
    failed: bool = false,
    domain: Domain = .{},
    discard_backing_refusal: ?*const fn () void = null,
    retries: if (testing_build) usize else void = if (testing_build) 0 else {},
    before_request: if (testing_build) ?*const fn (*Budget, usize) void else void =
        if (testing_build) null else {},

    const Kind = enum { mandatory, optional };
    const Pressure = error{ Quota, BackingRefusal };
    const mandatory_methods: Allocator.VTable = .{
        .alloc = allocate,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = free,
    };
    const optional_methods: Allocator.VTable = .{
        .alloc = allocateOptional,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = free,
    };

    pub fn resetObservation(self: *Budget) void {
        self.peak = self.live;
        self.required = self.live;
        self.failed = false;
    }

    pub fn allocator(self: *Budget) Allocator {
        return self.view(.mandatory);
    }

    fn fromAllocator(a: Allocator) ?*Budget {
        return if (a.vtable == &mandatory_methods) @ptrCast(@alignCast(a.ptr)) else null;
    }

    fn view(self: *Budget, comptime kind: Kind) Allocator {
        return .{ .ptr = self, .vtable = if (kind == .mandatory)
            &mandatory_methods
        else
            &optional_methods };
    }

    fn allocate(ctx: *anyopaque, length: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        if (testing_build) if (self.before_request) |hook| hook(self, length);
        return self.request(length, alignment, ra) catch |initial| {
            if (!self.domain.release()) return self.refuse(length, initial);
            self.discard(initial);
            if (testing_build) self.retries += 1;
            return self.request(length, alignment, ra) catch |final| self.refuse(length, final);
        };
    }

    fn refuse(self: *Budget, length: usize, failure: Pressure) ?[*]u8 {
        self.required = @max(self.required, @as(u64, self.live) +| length);
        if (failure == error.Quota) self.failed = true;
        return null;
    }

    fn discard(self: *Budget, failure: Pressure) void {
        if (failure == error.BackingRefusal) if (self.discard_backing_refusal) |clear| clear();
    }

    fn allocateOptional(ctx: *anyopaque, length: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        return self.request(length, alignment, ra) catch |failure| {
            self.discard(failure);
            return null;
        };
    }

    fn request(self: *Budget, length: usize, alignment: Alignment, ra: usize) Pressure![*]u8 {
        if (length > self.limit -| self.live) return error.Quota;
        const bytes = self.parent.rawAlloc(length, alignment, ra) orelse
            return error.BackingRefusal;
        self.live += length;
        self.peak = @max(self.peak, self.live);
        self.required = @max(self.required, self.live);
        return bytes;
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(bytes, alignment, ra);
        self.live -= bytes.len;
    }
};

test "budget failure preserves live allocations and freed capacity is reusable" {
    var budget: Budget = .{ .parent = std.testing.allocator, .limit = 64 };
    const allocator = budget.allocator();
    const first = try allocator.alloc(u8, 32);
    @memset(first, 0xa5);
    try std.testing.expectError(error.OutOfMemory, allocator.alloc(u8, 40));
    try std.testing.expectEqual(32, budget.live);
    try std.testing.expectEqual(72, budget.required);
    try std.testing.expect(budget.failed and std.mem.allEqual(u8, first, 0xa5));
    allocator.free(first);
    const whole = try allocator.alloc(u8, 64);
    allocator.free(whole);
    budget.resetObservation();
    try std.testing.expectEqual(0, budget.live);
    try std.testing.expect(!budget.failed);
}
