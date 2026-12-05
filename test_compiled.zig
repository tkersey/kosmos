const std = @import("std");
const handoff = @import("src/compiled/handoff_probe.zig");
const identity = @import("src/compiled/identity.zig");
const metering = @import("src/compiled/metering.zig");

pub const emitHandoff = handoff.produce;
pub const compilerDigest = identity.digest;

test {
    _ = @import("src/compiled/tests.zig");
    _ = @import("src/compiled/metering_tests.zig");
}

comptime {
    if (@import("builtin").cpu.arch.isWasm()) {
        @export(&meteredPublication, .{ .name = "metered_publication" });
        @export(&handoffBuffer, .{ .name = "handoff_buffer" });
        @export(&receiveHandoff, .{ .name = "receive_handoff" });
    }
}

fn failure(err: anyerror) u64 {
    const name = @errorName(err);
    return @as(u64, name.len) << 32 | @intFromPtr(name.ptr);
}

fn meteredPublication() callconv(.c) u64 {
    const compiler = identity.digest();
    metering.matchedPublication(std.heap.wasm_allocator, compiler) catch |err| return failure(err);
    return 0;
}

fn handoffBuffer(length: usize) callconv(.c) usize {
    const bytes = std.heap.wasm_allocator.alloc(u8, length) catch return 0;
    return @intFromPtr(bytes.ptr);
}

fn receiveHandoff(pointer: [*]u8, length: usize) callconv(.c) u64 {
    const packet = pointer[0..length];
    defer std.heap.wasm_allocator.free(packet);
    if (length <= 64) return failure(error.TruncatedHandoff);
    if (std.mem.eql(u8, packet[0..32], &identity.digest())) return failure(error.SameCompiler);
    const actual = handoff.receive(std.heap.wasm_allocator, packet[64..]) catch |err|
        return failure(err);
    return if (std.mem.eql(u8, packet[32..64], &actual)) 0 else failure(error.ContinuationMismatch);
}
