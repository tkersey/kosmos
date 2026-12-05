// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

pub const Site = struct { container: type, operation: []const u8, position: usize, handle: type };

pub fn handles(comptime Root: type) []const type {
    comptime {
        var found: []const type = &.{};
        for (@typeInfo(Root).@"struct".decl_names) |name| {
            const value = @field(Root, name);
            if (@TypeOf(value) != type) continue;
            const info = @typeInfo(value);
            if (info == .@"enum" and info.@"enum".mode == .nonexhaustive)
                found = found ++ &[_]type{value};
        }
        return found ++ &[_]type{Root.Diagnostics.Certification.Replay};
    }
}

pub fn containers(comptime Root: type) []const type {
    comptime {
        var found: []const type = &.{Root.Host};
        for (@typeInfo(Root).@"struct".decl_names) |name| {
            const value = @field(Root, name);
            if (@TypeOf(value) != type or value == Root.Host) continue;
            if (@typeInfo(value) != .@"struct") continue;
            for (@typeInfo(value).@"struct".decl_names) |member| {
                const Member = @TypeOf(@field(value, member));
                if (@typeInfo(Member) != .@"fn") continue;
                const parameters = @typeInfo(Member).@"fn".param_types;
                if (parameters.len != 0 and parameters[0] == *Root.Host) {
                    found = found ++ &[_]type{value};
                    break;
                }
            }
        }
        return found ++ &[_]type{Root.Diagnostics.Certification};
    }
}

pub fn sites(comptime Root: type) []const Site {
    comptime {
        @setEvalBranchQuota(200_000);
        const known = handles(Root);
        var found: []const Site = &.{};
        for (containers(Root)) |Container| {
            for (declNames(Container)) |name| {
                const Value = @TypeOf(@field(Container, name));
                if (@typeInfo(Value) != .@"fn") continue;
                for (@typeInfo(Value).@"fn".param_types, 0..) |Parameter, position| {
                    for (known) |Handle| {
                        if (Parameter.? != Handle and Parameter.? != ?Handle) continue;
                        found = found ++ &[_]Site{.{
                            .container = Container,
                            .operation = name,
                            .position = position,
                            .handle = Handle,
                        }};
                    }
                }
            }
        }
        return found;
    }
}

pub fn count(comptime Root: type, comptime Handle: type) usize {
    comptime {
        var total: usize = 0;
        for (sites(Root)) |site| total += @intFromBool(site.handle == Handle);
        return total;
    }
}

fn declNames(comptime T: type) []const [:0]const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"opaque" => |info| info.decl_names,
        else => unreachable,
    };
}
