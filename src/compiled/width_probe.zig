// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const Code = @import("code.zig").Code;
const compiled = @import("session.zig");
const codec = @import("codec.zig");
const repr = @import("repr.zig");

var storage: [2 << 20]u8 align(16) = undefined;

pub fn check() !void {
    var buffer = std.heap.FixedBufferAllocator.init(&storage);
    const allocator = buffer.allocator();
    try wideTags(allocator);
    try crossCounter(allocator, std.math.maxInt(u32));
    buffer.reset();
    try crossCounter(allocator, std.math.maxInt(u64));
}

fn wideTags(allocator: std.mem.Allocator) !void {
    const schemas = [_]data.program.Schema{ .unit, .{ .sum = &.{0} } };
    var catalog = try repr.Catalog.init(allocator, &schemas, &.{ 0, 1 });
    defer catalog.deinit(allocator);
    var encoder: codec.Encoder = .{ .catalog = &catalog, .allocator = allocator };
    defer encoder.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    if (encoder.encode(1, 1 << 32, &bytes)) |_| {
        return error.AcceptedWideTag;
    } else |err| if (err != error.InvalidValue) return err;
    var heap: repr.Heap = .{ .backing = allocator };
    defer heap.deinit();
    if (heap.sequence(0, std.math.maxInt(usize))) |_| {
        return error.AcceptedExtent;
    } else |err| if (err != error.OutOfMemory) return err;
    if (heap.live_words != 0) return error.ChangedHeap;
}

fn crossCounter(allocator: std.mem.Allocator, origin: u64) !void {
    var prepared = try base.Prepared.init(allocator, @embedFile("width_fixture"));
    defer prepared.deinit();
    const code = try Code.createImage(allocator, try prepared.admitted());
    defer code.release();
    const arguments = [8]u8{ 3, 0, 0, 0, 0, 0, 0, 0 };
    var reference = try base.Session.start(allocator, &prepared, &arguments, .{});
    defer reference.deinit();
    const limits: compiled.Limits = .{
        .main = .{ .registers = 256, .frames = 32 },
    };
    var candidate = try compiled.Session.start(
        allocator,
        code,
        &prepared,
        &arguments,
        .{},
        false,
        limits,
        .ahead,
    );
    defer candidate.deinit();
    reference.transitions = origin;
    candidate.transitions = origin;
    var bt = try reference.begin();
    var ct = try candidate.begin();
    const expected = try reference.run(null);
    const actual = try candidate.run(null);
    if (candidate.segments == 0 or reference.transitions == origin or
        candidate.transitions != reference.transitions or
        std.meta.activeTag(expected) != std.meta.activeTag(actual)) return error.CounterMismatch;
    bt.rollback();
    ct.rollback();
    if (candidate.transitions != origin or reference.transitions != origin)
        return error.RollbackMismatch;
    _ = try candidate.runBounded(1);
    if (candidate.transitions != origin +% 1 or candidate.fallbackSession() == null)
        return error.FallbackMismatch;
}
