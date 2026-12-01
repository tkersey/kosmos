// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Counter = std.atomic.Value(u64);
const root_exports = @import("../semantic/root_exports.zig");

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    records: u64,
    contended: u64,
    exports: root_exports.Statistics,
};

pub const Checks = opaque {
    pub fn create(allocator: Allocator) Allocator.Error!*Checks {
        return @ptrCast(try Ledger.create(allocator));
    }

    pub fn retain(self: *Checks) *Checks {
        ledger(self).retain();
        return self;
    }

    pub fn release(self: *Checks) void {
        ledger(self).release();
    }
};

pub fn ledger(checks: *Checks) *Ledger {
    return @ptrCast(@alignCast(checks));
}

pub fn statistics(checks: *Checks) Statistics {
    return ledger(checks).observe();
}

pub const Ledger = struct {
    allocator: Allocator,
    exports: root_exports.Exports,
    references: std.atomic.Value(usize) = .init(1),
    lock: std.atomic.Mutex = .unlocked,
    bindings: [capacity]Digest = undefined,
    count: usize = 0,
    next: usize = 0,
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    records: Counter = .init(0),
    contended: Counter = .init(0),

    pub const capacity = 256;

    pub fn create(allocator: Allocator) Allocator.Error!*Ledger {
        const self = try allocator.create(Ledger);
        self.* = .{ .allocator = allocator, .exports = .init(allocator) };
        return self;
    }

    pub fn retain(self: *Ledger) void {
        const prior = self.references.fetchAdd(1, .monotonic);
        assert(prior != 0 and prior != std.math.maxInt(usize));
    }

    pub fn release(self: *Ledger) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        assert(prior != 0);
        if (prior != 1) return;
        self.exports.deinit();
        self.allocator.destroy(self);
    }

    pub fn holds(self: *Ledger, binding: Digest) bool {
        if (!self.lock.tryLock()) {
            _ = self.contended.fetchAdd(1, .monotonic);
            return false;
        }
        defer self.lock.unlock();
        const found = self.find(binding);
        _ = (if (found) &self.hits else &self.misses).fetchAdd(1, .monotonic);
        return found;
    }

    pub fn record(self: *Ledger, binding: Digest) void {
        if (!self.lock.tryLock()) {
            _ = self.contended.fetchAdd(1, .monotonic);
            return;
        }
        defer self.lock.unlock();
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
            .exports = self.exports.statistics(),
        };
    }
};
