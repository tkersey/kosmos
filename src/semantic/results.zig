// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const projection = @import("projection.zig");
const tenure = @import("../interpreter_v2/tenure.zig");

pub fn Owned(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,
        tenure: tenure.Result,

        pub fn deinit(self: *@This()) void {
            const live = tenure.released(self) orelse return;
            live.arena.deinit();
            tenure.retire(live);
        }
    };
}

pub fn adopt(comptime T: type, decoded: projection.Owned(T)) Owned(T) {
    return .{ .arena = decoded.arena, .value = decoded.value, .tenure = .issue() };
}

pub fn decode(comptime T: type, a: std.mem.Allocator, bytes: []const u8) projection.Error!Owned(T) {
    return adopt(T, try projection.decode(T, a, bytes));
}
