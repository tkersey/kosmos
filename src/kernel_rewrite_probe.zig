// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const refusal = @import("rewrite_refusal.zig");
const allocator = std.heap.wasm_allocator;
var input: []u8 = &.{};
var output: [1024]u8 = undefined;

comptime {
    _ = @import("kernel.zig");
}

export fn probe_buffer(length: u32) u32 {
    if (length == 0 or input.len != 0) return 0;
    input = allocator.alloc(u8, length) catch return 0;
    return @intFromPtr(input.ptr);
}

export fn probe_refusal(guest_length: u32) u32 {
    if (guest_length >= input.len) return 0;
    defer {
        allocator.free(input);
        input = &.{};
    }
    var writer: std.Io.Writer = .fixed(&output);
    refusal.report(allocator, input[0..guest_length], input[guest_length..], &writer) catch
        return 0;
    writer.writeByte(0) catch return 0;
    return @intFromPtr(&output);
}
