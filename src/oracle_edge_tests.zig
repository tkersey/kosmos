const std = @import("std");
const data = @import("horos_data");
const oracle = @import("oracle.zig");
const core = @import("semantic/session.zig");
const direct = @import("direct/session.zig");
const a = std.testing.allocator;
const ir = data.activation;

const Kind = enum { branch, switch_variant };
const arms = [_]ir.Edge{
    .{ .block = 1, .assignments = &.{.{ .destination = 3, .source = .{ .slot = 1 } }} },
    .{ .block = 1, .assignments = &.{
        .{ .destination = 3, .source = .{ .slot = 2 } },
        .{ .destination = 4, .source = .{ .slot = 1 } },
    } },
};

fn imageFor(kind: Kind) ![]u8 {
    const terminator: ir.Terminator = switch (kind) {
        .branch => .{ .branch = .{ .condition = 0, .when_true = arms[0], .when_false = arms[1] } },
        .switch_variant => .{ .switch_variant = .{ .value = 0, .cases = &arms } },
    };
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = 2, .failure = 0 },
        .schemas = &.{
            .unit,
            if (kind == .branch) .boolean else .{ .sum = &.{ 0, 0 } },
            .i32,
        },
        .constants = &.{
            .{ .schema = 2, .bytes = &.{ 0xf9, 0xff, 0xff, 0xff } },
            .{ .schema = 2, .bytes = &.{ 0x2b, 0, 0, 0 } },
        },
        .effects = &.{},
        .functions = &.{.{ .entry = 0, .inputs = &.{0}, .result = 2, .layout = .{
            .slots = &.{ 1, 2, 2, 2, 2 },
        } }},
        .blocks = &.{
            .{ .function = 0, .instructions = &.{
                .{ .destination = 1, .opcode = .constant, .immediate = 0 },
                .{ .destination = 2, .opcode = .constant, .immediate = 1 },
            }, .terminator = terminator },
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 3 } },
        },
    };
    return data.program_image.encodeAlloc(a, data.program_image.Image.unhinted(program));
}

fn compareArm(prepared: *core.Prepared, reference: *core.Prepared, input: u8, expected: i32) !void {
    var session = try core.Session.start(a, prepared, &.{input});
    defer session.deinit();
    var other = try direct.Session.start(a, reference, &.{input});
    defer other.deinit();
    for (0..4) |_| {
        const actual = try session.run(1);
        const direct_event = try other.run(1);
        try std.testing.expectEqualStrings(@tagName(direct_event), @tagName(actual));
        const left = try session.checkpoint(a);
        defer a.free(left);
        const right = try other.checkpoint(a);
        defer a.free(right);
        try std.testing.expectEqualSlices(u8, right, left);
        if (actual == .completed) {
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(i32, &bytes, expected, .little);
            try std.testing.expectEqualSlices(u8, &bytes, try session.bytes(&actual.completed));
            return;
        }
    }
    return error.MissingReturn;
}

fn argument(kind: Kind, ordinal: usize) u8 {
    return @intCast(if (kind == .branch) 1 - ordinal else ordinal);
}

test "only the selected branch or switch arm earns coverage" {
    for (std.enums.values(Kind)) |kind| {
        const image = try imageFor(kind);
        defer a.free(image);
        for (0..arms.len) |ordinal| {
            var coverage: oracle.Coverage = .{};
            try oracle.coverDirect(a, .{
                .name = @tagName(kind),
                .image = image,
                .origin = .{ .arguments = &.{argument(kind, ordinal)} },
                .replies = .{ .generated = 0 },
            }, &coverage);
            try std.testing.expectEqual(ordinal, coverage.dead_destination);
        }
    }
}

test "branch and switch arms carry distinguishable signed values through each selected edge" {
    var runtime = try oracle.buildRuntime(a, .{});
    defer runtime.deinit();
    for (std.enums.values(Kind)) |kind| {
        const image = try imageFor(kind);
        defer a.free(image);
        var prepared = try core.Prepared.initWithRuntime(a, image, &runtime);
        defer prepared.deinit();
        try prepared.selectCompiled(a);
        try std.testing.expectEqual(.compiled, prepared.selection());
        var reference = try core.Prepared.initRealization(a, image, .direct);
        defer reference.deinit();
        for ([_]i32{ -7, 43 }, 0..) |expected, ordinal|
            try compareArm(&prepared, &reference, argument(kind, ordinal), expected);
    }
}
