// Copyright (c) 2026 World contributors. MIT license.
const natives = @import("natives.zig");

pub const rows = [_]natives.Row{
    .{
        .kind = .highest_bit,
        .fingerprint = natives.hex(
            "a8584055f524c02d0eba4df07f59bf8cf5d7c24fb1e16226a9eeaea9bfefce37",
        ),
        .visits = &.{
            .{ .event = 0, .block = 0, .count = 1 },
            .{ .event = 1, .block = 0, .count = 1 },
            .{ .event = 0, .block = 1, .count = 1 },
            .{ .event = 1, .block = 2, .count = 1 },
            .{ .event = 1, .block = 4, .count = 1 },
            .{ .event = 2, .block = 4, .count = 1 },
            .{ .event = 2, .block = 5, .count = 1 },
            .{ .event = 1, .block = 7, .count = 1 },
        },
    },
    .{
        .kind = .highest_bit_loop,
        .fingerprint = natives.hex(
            "d5399111ef2db01c76624c5f99d79b20b309690df9848cca58eed82836b6c089",
        ),
        .visits = &.{
            .{ .event = 0, .block = 0, .count = 1 },
            .{ .event = 1, .block = 0, .count = 1 },
            .{ .event = 0, .block = 1, .count = 1 },
            .{ .event = 1, .block = 3, .count = 1 },
        },
    },
    .{
        .kind = .list_reverse,
        .fingerprint = natives.hex(
            "cd267441cf61c06616b3e7cc1c48b5f5a2c83c00dcbe35429717858202854d3e",
        ),
        .visits = &.{
            .{ .event = 0, .block = 0, .count = 1 },
            .{ .event = 0, .block = 2, .count = 1 },
            .{ .event = 1, .block = 2, .count = 1 },
            .{ .event = 0, .block = 3, .count = 1 },
            .{ .event = 1, .block = 4, .count = 1 },
        },
    },
};
