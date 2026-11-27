// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

pub const Site = struct { operation: []const u8, position: usize, handle: type };

pub fn handles(comptime Host: type) []const type {
    comptime {
        var found: []const type = &.{};
        for (@typeInfo(Host).@"opaque".decl_names) |name| {
            const value = @field(Host, name);
            if (@TypeOf(value) != type) continue;
            const info = @typeInfo(value);
            if (info == .@"enum" and info.@"enum".mode == .nonexhaustive)
                found = found ++ &[_]type{value};
        }
        return found;
    }
}

pub fn sites(comptime Host: type) []const Site {
    comptime {
        @setEvalBranchQuota(100_000);
        const known = handles(Host);
        var found: []const Site = &.{};
        for (@typeInfo(Host).@"opaque".decl_names) |name| {
            const Value = @TypeOf(@field(Host, name));
            if (@typeInfo(Value) != .@"fn") continue;
            for (@typeInfo(Value).@"fn".param_types, 0..) |Parameter, position| {
                for (known) |Handle| {
                    if (Parameter.? != Handle) continue;
                    found = found ++ &[_]Site{.{
                        .operation = name,
                        .position = position,
                        .handle = Handle,
                    }};
                }
            }
        }
        return found;
    }
}

pub fn count(comptime Host: type, comptime Handle: type) usize {
    comptime {
        var total: usize = 0;
        for (sites(Host)) |site| total += @intFromBool(site.handle == Handle);
        return total;
    }
}
