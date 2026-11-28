// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const Error = error{HandleExhausted};
pub const bits = 48;
pub const limit: u64 = 1 << bits;
const seed_bits = bits - 1;

const Atomic = std.atomic.Value(u64);
const Counter = struct {
    claimed: Atomic = .init(0),
    issued: Atomic = .init(0),

    fn after(issued: u64) Counter {
        return .{ .claimed = .init(issued), .issued = .init(issued) };
    }

    fn claim(self: *Counter) Error!void {
        if (builtin.single_threaded) {
            if (self.claimed.raw == limit - 1) return error.HandleExhausted;
            self.claimed.raw += 1;
            return;
        }
        var prior = self.claimed.load(.monotonic);
        while (prior < limit - 1) {
            prior = self.claimed.cmpxchgWeak(prior, prior + 1, .monotonic, .monotonic) orelse
                return;
        }
        return error.HandleExhausted;
    }
};

var counter: Counter = .{};

pub const Reservation = struct {
    pub fn cancel(_: Reservation) void {
        if (builtin.single_threaded) {
            counter.claimed.raw -= 1;
        } else {
            _ = counter.claimed.fetchSub(1, .monotonic);
        }
    }

    pub fn issue(_: Reservation) u64 {
        const serial = if (builtin.single_threaded) blk: {
            counter.issued.raw += 1;
            break :blk counter.issued.raw;
        } else counter.issued.fetchAdd(1, .monotonic) + 1;
        assert(serial != 0 and serial < limit);
        return serial;
    }
};

pub fn reserve() Error!Reservation {
    try counter.claim();
    return .{};
}

fn issue() Error!u64 {
    return (try reserve()).issue();
}

pub fn seed(entropy: u64) void {
    if (!builtin.single_threaded and !builtin.is_test)
        @compileError("only a single-threaded instance can seed serials");
    assert(counter.claimed.raw == counter.issued.raw);
    const floor = scatter(entropy) >> (64 - seed_bits);
    counter = .after(@max(counter.issued.raw, floor));
}

fn scatter(value: u64) u64 {
    var mixed = value +% 0x9e3779b97f4a7c15;
    mixed = (mixed ^ (mixed >> 30)) *% 0xbf58476d1ce4e5b9;
    mixed = (mixed ^ (mixed >> 27)) *% 0x94d049bb133111eb;
    return mixed ^ (mixed >> 31);
}

pub const simulation = if (builtin.is_test) struct {
    pub const Saved = Counter;

    pub fn exhaustAfter(remaining: u64) Saved {
        assert(remaining < limit);
        const saved = counter;
        counter = .after(limit - 1 - remaining);
        return saved;
    }
    pub fn fresh() Saved {
        const saved = counter;
        counter = .after(0);
        return saved;
    }
    pub fn restore(saved: Saved) void {
        counter = saved;
    }
} else struct {};

test "serials are never reused and refuse every issue past the limit" {
    const first = try issue();
    const second = try issue();
    try std.testing.expect(second > first);
    const saved = simulation.exhaustAfter(2);
    defer simulation.restore(saved);
    const pending = try reserve();
    try std.testing.expectEqual(limit - 2, try issue());
    try std.testing.expectError(error.HandleExhausted, reserve());
    pending.cancel();
    try std.testing.expectEqual(limit - 1, try issue());
    try std.testing.expectError(error.HandleExhausted, issue());
    try std.testing.expectError(error.HandleExhausted, issue());
}

test "a seed separates adjacent identities and never lowers the counter" {
    const saved = simulation.fresh();
    defer simulation.restore(saved);
    seed(1);
    const first = try issue();
    _ = simulation.fresh();
    seed(2);
    const second = try issue();
    try std.testing.expect(first != second);
    try std.testing.expect(@max(first, second) - @min(first, second) > 1 << 32);
    try std.testing.expect(@max(first, second) <= limit / 2);
    seed(1);
    const third = try issue();
    try std.testing.expect(third > second);
    seed(0);
    try std.testing.expect(try issue() > third);
}
