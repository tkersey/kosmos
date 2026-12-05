const std = @import("std");
const data = @import("horos_data");
const core = @import("semantic/session.zig");
const direct = @import("direct/session.zig");
const a = std.testing.allocator;

test "overwritten and distant frame slots survive single step checkpoints" {
    const distant = 1024;
    const slots: [distant + 1]data.program.Id = @splat(1);
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .u64 },
        .constants = &.{},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{0},
            .layout = .{ .slots = &slots },
            .result = 1,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &.{
                .{ .opcode = .integer_bit_not, .operands = &.{0}, .destination = 0 },
                .{ .opcode = .integer_bit_not, .operands = &.{0}, .destination = distant },
            },
            .terminator = .{ .return_value = distant },
        }},
    };
    const image = try data.program_image.encodeAlloc(a, data.program_image.Image.unhinted(program));
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    try std.testing.expectEqual(.compiled, prepared.selection());
    var reference = try core.Prepared.initRealization(a, image, .direct);
    defer reference.deinit();
    const input = [8]u8{ 37, 0, 0, 0, 0, 0, 0, 0 };
    var session = try core.Session.start(a, &prepared, &input);
    defer session.deinit();
    var other = try direct.Session.start(a, &reference, &input);
    defer other.deinit();
    for (0..16) |step| {
        const actual = try session.run(1);
        const expected = try other.run(1);
        try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
        const left = try session.checkpoint(a);
        defer a.free(left);
        const right = try other.checkpoint(a);
        defer a.free(right);
        try std.testing.expectEqualSlices(u8, right, left);
        switch (actual) {
            .progressed => {},
            .completed => |value| {
                try std.testing.expect(step >= 2);
                try std.testing.expectEqualSlices(u8, &input, try session.bytes(&value));
                return;
            },
            else => return error.TestUnexpectedResult,
        }
    } else return error.TestUnexpectedResult;
}
