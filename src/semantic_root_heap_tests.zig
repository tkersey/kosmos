const std = @import("std");
const fuel = @import("semantic_root_fuel_tests.zig");
const roots = @import("semantic_root_tests.zig");
const a = std.testing.allocator;

test "the packaged core as an authored root collects a growing heap over a large quantum" {
    const image = try fuel.deepImage();
    defer a.free(image);
    var root = try roots.compileEdited(fuel.unchanged);
    defer root.deinit();
    var prepared = try fuel.approvedPrepared(&root, image);
    defer prepared.deinit();
    const depth = std.mem.toBytes(@as(u64, 1 << 11));
    var fueled = try roots.start(&prepared, &depth);
    defer fueled.deinit();
    try std.testing.expect(try roots.complete(&fueled, 1 << 13) == .completed);
    var pumped = try roots.start(&prepared, &depth);
    defer pumped.deinit();
    for (0..1 << 20) |_| {
        if (pumped.isTerminal()) break;
        try fuel.expectPumpedCompletion(&pumped, 1 << 13);
    } else return error.TestUnexpectedResult;
    const expected = try roots.driverCheckpoint(&fueled.driver);
    defer a.free(expected);
    const actual = try roots.driverCheckpoint(&pumped.driver);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
}
