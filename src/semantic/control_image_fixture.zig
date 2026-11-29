const std = @import("std");
const data = @import("horos_data");
const a = std.testing.allocator;

pub fn imageBytes() ![]u8 {
    const image = try a.alloc(u8, try data.program_image.encodedLength(control_program));
    errdefer a.free(image);
    _ = try data.program_image.encode(a, control_program, image);
    return image;
}

const control_continuation: data.activation.Edge = .{ .block = 4, .assignments = &.{
    .{ .destination = 3, .source = .returned },
    .{ .destination = 4, .source = .{ .slot = 0 } },
} };

const control_program: data.activation.Program = .{
    .roots = .{ .entry = 0, .result = 1, .failure = 0 },
    .schemas = &.{ .unit, .u64, .boolean },
    .constants = &.{},
    .effects = &.{},
    .functions = &.{
        .{
            .entry = 0,
            .inputs = &.{ 0, 1, 2 },
            .layout = .{ .slots = &.{ 1, 1, 2, 1, 1, 1 } },
            .result = 1,
        },
        .{
            .entry = 5,
            .inputs = &.{ 0, 1 },
            .layout = .{ .slots = &.{ 1, 1, 1 } },
            .result = 1,
        },
        .{
            .entry = 6,
            .inputs = &.{ 0, 1 },
            .layout = .{ .slots = &.{ 1, 1, 1 } },
            .result = 1,
        },
    },
    .blocks = &.{
        .{
            .function = 0,
            .instructions = &.{},
            .terminator = .{
                .jump = .{
                    .block = 1,
                    .assignments = &.{
                        .{ .destination = 0, .source = .{ .slot = 1 } },
                        .{ .destination = 1, .source = .{ .slot = 0 } },
                    },
                },
            },
        },
        .{ .function = 0, .instructions = &.{}, .terminator = .{ .branch = .{
            .condition = 2,
            .when_true = .{ .block = 2 },
            .when_false = .{ .block = 3 },
        } } },
        .{ .function = 0, .instructions = &.{}, .terminator = .{ .call = .{
            .function = 1,
            .arguments = &.{ 0, 1 },
            .next = control_continuation,
        } } },
        .{ .function = 0, .instructions = &.{}, .terminator = .{ .call = .{
            .function = 2,
            .arguments = &.{ 0, 1 },
            .next = control_continuation,
        } } },
        .{ .function = 0, .instructions = &.{.{
            .destination = 5,
            .opcode = .integer_bit_xor,
            .operands = &.{ 3, 4 },
        }}, .terminator = .{ .return_value = 5 } },
        .{ .function = 1, .instructions = &.{.{
            .destination = 2,
            .opcode = .integer_bit_xor,
            .operands = &.{ 0, 1 },
        }}, .terminator = .{ .return_value = 2 } },
        .{
            .function = 2,
            .instructions = &.{},
            .terminator = .{
                .call = .{
                    .function = 1,
                    .arguments = &.{ 1, 0 },
                    .next = .{
                        .block = 7,
                        .assignments = &.{.{
                            .destination = 2,
                            .source = .returned,
                        }},
                    },
                },
            },
        },
        .{ .function = 2, .instructions = &.{}, .terminator = .{ .return_value = 2 } },
    },
};
