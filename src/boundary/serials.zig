// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

pub const Error = error{HandleExhausted};
pub const bits = 48;
pub const limit: u64 = 1 << bits;
const seed_bits = bits - 1;

const Counter = if (builtin.single_threaded) struct {
    issued: u64 = 0,

    fn after(issued: u64) @This() {
        return .{ .issued = issued };
    }
    fn next(self: *@This()) u64 {
        self.issued +%= 1;
        return self.issued;
    }
    fn raise(self: *@This(), floor: u64) void {
        self.issued = @max(self.issued, floor);
    }
} else struct {
    issued: std.atomic.Value(u64) = .init(0),

    fn after(issued: u64) @This() {
        return .{ .issued = .init(issued) };
    }
    fn next(self: *@This()) u64 {
        return self.issued.fetchAdd(1, .monotonic) +% 1;
    }
    fn raise(self: *@This(), floor: u64) void {
        _ = self.issued.fetchMax(floor, .monotonic);
    }
};

var counter: Counter = .{};

pub fn issue() Error!u64 {
    const serial = counter.next();
    if (serial == 0 or serial >= limit) return error.HandleExhausted;
    return serial;
}

pub fn seed(entropy: u64) void {
    const floor = scatter(entropy) >> (64 - seed_bits);
    assert(floor < limit / 2);
    counter.raise(floor);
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
    const saved = simulation.exhaustAfter(1);
    defer simulation.restore(saved);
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
