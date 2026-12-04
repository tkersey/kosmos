const std = @import("std");
const horos = @import("horos");
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const workloads = @import("../semantic_workloads.zig");
const Budget = @import("../interpreter_v2/allocation_budget.zig").Budget;
const a = std.testing.allocator;

fn holdingImage() ![]u8 {
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const unit = try b.scalar(void);
    const integer = try b.scalar(u64);
    const bytes = try b.schema(.bytes);
    const held = try b.effect(.{ .identity = "cut/held", .payload = unit, .result = unit });
    const entry = try b.declare(&.{bytes}, integer, &.{held}, &.{});
    const raised = try b.term(.{ .perform = .{
        .effect = held,
        .payload = try b.constant(void, {}),
    } });
    const length = try b.primitive(
        integer,
        .blob_length,
        &.{try b.reference(b.parameter(entry, 0))},
        0,
    );
    try b.define(entry, try b.bind(try b.variable(unit), raised, try b.pure(length)));
    var lowered = try horos.source.lower(a, b.module(entry, unit));
    defer lowered.deinit();
    return lowered.encode(a);
}

test "a base cut holds its helper argument once and leaves the cut guest as it found it" {
    const image = try holdingImage();
    defer a.free(image);
    var shared = try core.Prepared.initRealization(a, image, .core);
    defer shared.deinit();
    try std.testing.expect(shared.selection() == .base);
    const arguments = try workloads.arguments(a, .retained_bytes, 3);
    defer a.free(arguments);
    var budget: Budget = .{ .parent = a, .limit = std.math.maxInt(usize) };
    var owner = try driver.Driver.startOuter(
        budget.allocator(),
        &shared.guest,
        &shared.runtime,
        .{ .arguments = arguments },
        null,
    );
    defer owner.deinit();
    var pumped = try owner.pump(null);
    pumped.deinit();
    const before = budget.live;
    budget.resetObservation();
    const checkpoint = try owner.checkpoint(a);
    defer a.free(checkpoint);
    try std.testing.expectEqual(before, budget.live);
    try std.testing.expect(budget.peak - before < 7 * arguments.len + arguments.len / 2);
}
