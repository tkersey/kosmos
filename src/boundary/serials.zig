// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{HandleExhausted};
pub const bits = 48;
pub const limit: u64 = 1 << bits;

const Counter = if (builtin.single_threaded) struct {
    issued: u64 = 0,

    fn after(issued: u64) @This() {
        return .{ .issued = issued };
    }
    fn next(self: *@This()) u64 {
        self.issued +%= 1;
        return self.issued;
    }
} else struct {
    issued: std.atomic.Value(u64) = .init(0),

    fn after(issued: u64) @This() {
        return .{ .issued = .init(issued) };
    }
    fn next(self: *@This()) u64 {
        return self.issued.fetchAdd(1, .monotonic) +% 1;
    }
};

var counter: Counter = .{};

pub fn issue() Error!u64 {
    const serial = counter.next();
    if (serial == 0 or serial >= limit) return error.HandleExhausted;
    return serial;
}

pub const simulation = if (builtin.is_test) struct {
    pub const Saved = Counter;

    pub fn exhaustAfter(remaining: u64) Saved {
        std.debug.assert(remaining < limit);
        const saved = counter;
        counter = .after(limit - 1 - remaining);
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
