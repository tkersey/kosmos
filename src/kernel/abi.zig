// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

pub const version: u32 = 7;

pub const Fixed = struct { name: []const u8, Signature: type };

pub const fixed = [_]Fixed{
    .{ .name = "world_abi_version", .Signature = fn () callconv(.c) u32 },
    .{ .name = "world_initialize", .Signature = fn (u64) callconv(.c) u32 },
    .{ .name = "world_set_limits", .Signature = fn (u64, u64, u64, u64) callconv(.c) u32 },
    .{ .name = "world_prepare_input", .Signature = fn (u64, u64) callconv(.c) u32 },
    .{ .name = "world_input_ptr", .Signature = fn () callconv(.c) u32 },
    .{ .name = "world_input_capacity", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_output_ptr", .Signature = fn () callconv(.c) u32 },
    .{ .name = "world_output_len", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_error_ptr", .Signature = fn () callconv(.c) u32 },
    .{ .name = "world_error_len", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_refusal_ptr", .Signature = fn () callconv(.c) u32 },
    .{ .name = "world_refusal_len", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_handle", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_fingerprint", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_working_live", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_working_peak", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_invoke", .Signature = fn (u64, u64) callconv(.c) u32 },
    .{ .name = "world_prepare_allowance", .Signature = fn (u64, u64) callconv(.c) u32 },
    .{ .name = "world_remainder", .Signature = fn () callconv(.c) u64 },
    .{ .name = "world_work", .Signature = fn () callconv(.c) u64 },
};

pub const operations = [_][]const u8{
    "prepare",
    "releasePrepared",
    "start",
    "restore",
    "drive",
    "checkpoint",
    "takeCheckpoint",
    "close",
    "discard",
    "prepareRuntime",
    "runtimeInfo",
    "attachOwner",
    "arm",
    "evidence",
    "adopt",
    "replay",
    "fence",
};

pub fn exportName(comptime operation: []const u8) []const u8 {
    comptime {
        var name: []const u8 = "world_";
        for (operation) |letter| {
            name = name ++ if (std.ascii.isUpper(letter))
                &[_]u8{ '_', std.ascii.toLower(letter) }
            else
                &[_]u8{letter};
        }
        return name;
    }
}

pub const export_names: [fixed.len + operations.len][]const u8 = names: {
    var names: [fixed.len + operations.len][]const u8 = undefined;
    for (fixed, 0..) |entry, index| names[index] = entry.name;
    for (operations, fixed.len..) |operation, index| names[index] = exportName(operation);
    break :names names;
};

comptime {
    @setEvalBranchQuota(10_000);
    for (export_names, 0..) |name, index| {
        for (export_names[index + 1 ..]) |other| {
            if (std.mem.eql(u8, name, other)) @compileError("duplicate export " ++ name);
        }
    }
}
