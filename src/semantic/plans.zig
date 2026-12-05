// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const session = @import("session.zig");
const trusted = @import("trusted.zig");
const compiler = @import("../compiled/identity.zig");
const Counter = std.atomic.Value(usize);
const Digest = [32]u8;
const Plan = session.Plan;

pub const Key = struct {
    artifact: Digest,
    compiler: Digest,

    pub fn of(selected: trusted.View) Key {
        return .{ .artifact = selected.identity(), .compiler = compiler.digest() };
    }
};

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    builds: u64,
    evictions: u64,
};

pub const Plans = struct {
    allocator: Allocator,
    isolated: bool,
    entries: []Entry,
    count: usize = 0,
    next: usize = 0,
    lock: std.atomic.Mutex = .unlocked,
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    builds: Counter = .init(0),
    evictions: Counter = .init(0),

    const Entry = struct { key: Key, plan: *Plan };

    pub fn init(allocator: Allocator, capacity: u16, isolated: bool) Allocator.Error!Plans {
        return .{
            .allocator = allocator,
            .isolated = isolated,
            .entries = try allocator.alloc(Entry, capacity),
        };
    }

    pub fn deinit(self: *Plans) void {
        assert(self.count <= self.entries.len);
        for (self.entries[0..self.count]) |entry| entry.plan.release();
        self.allocator.free(self.entries);
        self.* = undefined;
    }

    pub fn adopt(self: *Plans, selected: trusted.View) Allocator.Error!*Plan {
        const key: Key = .of(selected);
        while (!self.lock.tryLock()) std.atomic.spinLoopHint(); // tiger: event-loop
        defer self.lock.unlock();
        if (self.find(key)) |plan| {
            _ = self.hits.fetchAdd(1, .monotonic);
            return plan.retain();
        }
        _ = self.misses.fetchAdd(1, .monotonic);
        const plan = try Plan.create(self.allocator);
        plan.isolated = self.isolated;
        plan.builds = &self.builds;
        if (self.entries.len == 0) return plan;
        if (self.count < self.entries.len) {
            self.entries[self.count] = .{ .key = key, .plan = plan };
            self.count += 1;
        } else {
            const evicted = &self.entries[self.next];
            evicted.plan.release();
            evicted.* = .{ .key = key, .plan = plan };
            self.next = (self.next + 1) % self.entries.len;
            _ = self.evictions.fetchAdd(1, .monotonic);
        }
        return plan.retain();
    }

    pub fn statistics(self: *const Plans) Statistics {
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .builds = self.builds.load(.monotonic),
            .evictions = self.evictions.load(.monotonic),
        };
    }

    fn find(self: *const Plans, key: Key) ?*Plan {
        assert(self.count <= self.entries.len and self.next < @max(self.entries.len, 1));
        for (self.entries[0..self.count]) |entry| {
            if (std.meta.eql(entry.key, key)) return entry.plan;
        }
        return null;
    }
};
