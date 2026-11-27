// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const abi = @import("kernel/abi.zig");
const wire = @import("kernel/wire.zig");

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    try output.interface.writeAll(module);
    try output.interface.flush();
}

const module = render();

fn word(comptime T: type) []const u8 {
    return switch (T) {
        u32 => "\"i32\"",
        u64 => "\"i64\"",
        else => @compileError("no wasm value type for " ++ @typeName(T)),
    };
}

fn vector(comptime types: []const type) []const u8 {
    comptime {
        var text: []const u8 = "[";
        for (types, 0..) |T, index| text = text ++ (if (index == 0) "" else ", ") ++ word(T);
        return text ++ "]";
    }
}

fn strings(comptime values: []const []const u8) []const u8 {
    comptime {
        var text: []const u8 = "Object.freeze([";
        for (values, 0..) |value, index| {
            text = text ++ (if (index == 0) "" else ", ") ++ "\"" ++ value ++ "\"";
        }
        return text ++ "])";
    }
}

fn row(
    comptime name: []const u8,
    comptime parameters: []const type,
    comptime Result: type,
) []const u8 {
    const results = vector(&.{Result});
    return "  [\"" ++ name ++ "\", " ++ vector(parameters) ++ ", " ++ results ++ "],\n";
}

fn render() []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var text: []const u8 = std.fmt.comptimePrint(
            "export const KERNEL_ABI_VERSION = {d};\n" ++
                "export const KERNEL_EXPORTS = Object.freeze([\n",
            .{abi.version},
        );
        for (abi.fixed) |entry| {
            const info = @typeInfo(entry.Signature).@"fn";
            var parameters: []const type = &.{};
            for (info.param_types) |Parameter| parameters = parameters ++ &[_]type{Parameter.?};
            text = text ++ row(entry.name, parameters, info.return_type.?);
        }
        for (abi.operations) |operation| {
            text = text ++ row(abi.exportName(operation), wire.Parameters(operation), u32);
        }
        text = text ++ "]);\nexport const KERNEL_ROLES = Object.freeze({\n";
        for (abi.operations) |operation| {
            const roles = strings(wire.roles(operation));
            text = text ++ "  " ++ abi.exportName(operation) ++ ": " ++ roles ++ ",\n";
        }
        text = text ++ "});\nexport const KERNEL_CONTROLS = Object.freeze([\n";
        for (wire.controls()) |control| {
            const carries = if (control.carries) "true" else "false";
            text = text ++ "  [\"" ++ control.name ++ "\", " ++ carries ++ "],\n";
        }
        return text ++ "]);\n";
    }
}
