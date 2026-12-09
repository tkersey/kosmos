// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Counter = std.atomic.Value(u64);
const root_exports = @import("../semantic/root_exports.zig");
const lineage_checks = @import("../semantic/lineage_checks.zig");
const plan_table = @import("../semantic/plans.zig");
const errors = @import("errors.zig");

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    records: u64,
    contended: u64,
    exports: ?root_exports.Statistics,
    lineages: ?lineage_checks.Statistics,
    plans: plan_table.Statistics,
};

pub const Checks = opaque {
    pub const Capacities = struct { plans: u16 };

    pub fn create(capacities: Capacities) Allocator.Error!*Checks {
        errors.enter();
        defer errors.leave();
        const owner = Ledger.sharing(process_memory, capacities) catch |err|
            return errors.record(err);
        return handle(owner);
    }

    pub fn retain(self: *Checks) error{Capacity}!*Checks {
        errors.enter();
        defer errors.leave();
        ledger(self).retain() catch |err| return errors.record(err);
        return self;
    }

    pub fn release(self: *Checks) void {
        errors.enter();
        defer errors.leave();
        ledger(self).release();
    }
};

const process_memory = if (builtin.single_threaded)
    std.heap.page_allocator
else
    std.heap.smp_allocator;

pub fn ledger(checks: *Checks) *Ledger {
    return @ptrCast(@alignCast(checks));
}

pub fn handle(owner: *Ledger) *Checks {
    return @ptrCast(owner);
}

pub fn statistics(checks: *Checks) Statistics {
    errors.enter();
    defer errors.leave();
    return ledger(checks).observe();
}

const Storage = @import("../semantic/shared_storage.zig").Storage;
const Exports = root_exports.Exports;
const Lineages = lineage_checks.Lineages;

pub const Ledger = struct {
    allocator: Allocator,
    storage: Storage,
    drop: ?*const fn (*Storage) void = null,
    exports: ?Exports = null,
    lineages: ?Lineages = null,
    plans: plan_table.Plans,
    references: std.atomic.Value(usize) = .init(1),
    lock: root_exports.Lock = .{},
    bindings: [capacity]Digest = undefined,
    count: usize = 0,
    next: usize = 0,
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    records: Counter = .init(0),
    contended: Counter = .init(0),

    pub const capacity = 64;

    pub fn create(allocator: Allocator, plans: u16) Allocator.Error!*Ledger {
        const self = try allocator.create(Ledger);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .storage = .{ .allocator = allocator, .bytes_max = 0 },
            .plans = try .init(allocator, plans, false),
        };
        return self;
    }

    pub fn sharing(allocator: Allocator, capacities: Checks.Capacities) Allocator.Error!*Ledger {
        return sharingBounded(allocator, Storage.bytes_default, capacities);
    }

    pub fn sharingBounded(
        allocator: Allocator,
        bytes_max: usize,
        capacities: Checks.Capacities,
    ) Allocator.Error!*Ledger {
        const self = try allocator.create(Ledger);
        errdefer allocator.destroy(self);
        const checker = root_exports.checker();
        self.* = .{
            .allocator = allocator,
            .storage = .{ .allocator = allocator, .bytes_max = bytes_max },
            .drop = Storage.clear,
            .exports = .{ .storage = &self.storage, .checker = checker },
            .lineages = .{ .storage = &self.storage, .checker = checker },
            .plans = try .init(allocator, capacities.plans, true),
        };
        return self;
    }

    pub fn retain(self: *Ledger) error{Capacity}!void {
        var current = self.references.load(.monotonic);
        while (true) { // tiger: event-loop
            assert(current != 0);
            const following = std.math.add(usize, current, 1) catch return error.Capacity;
            current = self.references.cmpxchgWeak(
                current,
                following,
                .monotonic,
                .monotonic,
            ) orelse return;
        }
    }

    pub fn shared(self: *Ledger) ?*Exports {
        return if (self.exports) |*exports| exports else null;
    }

    pub fn retained(self: *Ledger) ?*Lineages {
        return if (self.lineages) |*lineages| lineages else null;
    }

    pub fn release(self: *Ledger) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        assert(prior != 0);
        if (prior != 1) return;
        self.plans.deinit();
        if (self.drop) |drop| drop(&self.storage);
        self.allocator.destroy(self);
    }

    pub fn holds(self: *Ledger, binding: Digest) bool {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        const found = self.find(binding);
        _ = (if (found) &self.hits else &self.misses).fetchAdd(1, .monotonic);
        return found;
    }

    pub fn record(self: *Ledger, binding: Digest) void {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        if (self.find(binding)) return;
        self.bindings[self.next] = binding;
        self.next = (self.next + 1) % capacity;
        self.count = @min(self.count + 1, capacity);
        _ = self.records.fetchAdd(1, .monotonic);
    }

    fn find(self: *const Ledger, binding: Digest) bool {
        assert(self.count <= capacity and self.next < capacity);
        for (self.bindings[0..self.count]) |known| {
            if (std.mem.eql(u8, &known, &binding)) return true;
        }
        return false;
    }

    fn observe(self: *const Ledger) Statistics {
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .records = self.records.load(.monotonic),
            .contended = self.contended.load(.monotonic),
            .exports = if (self.exports) |*exports| exports.statistics() else null,
            .lineages = if (self.lineages) |*lineages| lineages.statistics() else null,
            .plans = self.plans.statistics(),
        };
    }
};
