// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

const extension = "scalar_field_reuse";

pub fn require(comptime Ordinary: type, comptime Checked: type) void {
    comptime {
        @setEvalBranchQuota(1_000_000);
        const hosts: Hosts = .{
            .ordinary = &.{ *Ordinary.Host, Ordinary.Compiler.Options },
            .checked = &.{ *Checked.Host, Checked.Compiler.Options },
        };
        same(Ordinary, Checked, hosts, "kosmos");
    }
}

const Hosts = struct { ordinary: []const type, checked: []const type };

fn same(
    comptime Ordinary: type,
    comptime Checked: type,
    comptime hosts: Hosts,
    comptime path: []const u8,
) void {
    const names = declNames(Ordinary);
    if (names.len != declNames(Checked).len)
        @compileError("the checked root declares other names in " ++ path);
    for (names) |name| {
        const at = path ++ "." ++ name;
        if (!@hasDecl(Checked, name)) @compileError("the checked root lacks " ++ at);
        declaration(@field(Ordinary, name), @field(Checked, name), hosts, at);
    }
}

fn declaration(
    comptime ordinary: anytype,
    comptime checked: anytype,
    comptime hosts: Hosts,
    comptime path: []const u8,
) void {
    const Value = @TypeOf(ordinary);
    if (Value == type) {
        if (@TypeOf(checked) != type) @compileError(path ++ " is not a type in the checked root");
        if (ordinary == checked) return;
        if (std.mem.endsWith(u8, path, ".Options")) return options(ordinary, checked, path);
        if (namespace(ordinary) and namespace(checked)) return same(ordinary, checked, hosts, path);
        @compileError("the checked root declares " ++ path ++ " as another type");
    }
    if (@typeInfo(Value) == .@"fn") return function(Value, @TypeOf(checked), hosts, path);
    if (Value != @TypeOf(checked) or !std.meta.eql(ordinary, checked))
        @compileError("the checked root declares " ++ path ++ " with another value");
}

fn namespace(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"opaque" => true,
        .@"struct" => |info| info.field_names.len == 0,
        else => false,
    };
}

fn function(
    comptime Ordinary: type,
    comptime Checked: type,
    comptime hosts: Hosts,
    comptime path: []const u8,
) void {
    if (@typeInfo(Checked) != .@"fn")
        @compileError(path ++ " is not a function in the checked root");
    const left = @typeInfo(Ordinary).@"fn";
    const right = @typeInfo(Checked).@"fn";
    if (left.param_types.len != right.param_types.len)
        @compileError(path ++ " takes other parameters in the checked root");
    for (left.param_types, right.param_types) |Left, Right| {
        if (!hosted(Left.?, Right.?, hosts))
            @compileError(path ++ " takes another parameter type in the checked root");
    }
    const Returned = left.return_type.?;
    const Other = right.return_type.?;
    switch (@typeInfo(Returned)) {
        .error_union => |info| {
            if (@typeInfo(Other) != .error_union)
                @compileError(path ++ " returns no error union in the checked root");
            const wider = @typeInfo(Other).error_union;
            if (!hosted(info.payload, wider.payload, hosts))
                @compileError(path ++ " returns another type in the checked root");
            if (!includes(wider.error_set, info.error_set))
                @compileError(path ++ " drops errors in the checked root");
        },
        else => if (!hosted(Returned, Other, hosts))
            @compileError(path ++ " returns another type in the checked root"),
    }
}

fn hosted(comptime Ordinary: type, comptime Checked: type, comptime hosts: Hosts) bool {
    if (Ordinary == Checked) return true;
    for (hosts.ordinary, hosts.checked) |Left, Right| {
        if (Ordinary == Left and Checked == Right) return true;
    }
    return false;
}

fn includes(comptime Wider: type, comptime Narrower: type) bool {
    const wider = @typeInfo(Wider).error_set.error_names orelse return true;
    const narrower = @typeInfo(Narrower).error_set.error_names orelse return false;
    for (narrower) |name| {
        for (wider) |other| {
            if (std.mem.eql(u8, name, other)) break;
        } else return false;
    }
    return true;
}

fn options(comptime Ordinary: type, comptime Checked: type, comptime path: []const u8) void {
    const left = @typeInfo(Ordinary).@"struct";
    const right = @typeInfo(Checked).@"struct";
    if (right.field_names.len != left.field_names.len + 1 or
        !std.mem.eql(u8, right.field_names[left.field_names.len], extension))
        @compileError(path ++ " differs beyond " ++ extension ++ " in the checked root");
    for (left.field_names, left.field_types, left.field_attrs, 0..) |name, Field, attrs, index| {
        if (!std.mem.eql(u8, name, right.field_names[index]) or Field != right.field_types[index] or
            !std.meta.eql(attrs.defaultValue(Field), right.field_attrs[index].defaultValue(Field)))
            @compileError(path ++ "." ++ name ++ " differs in the checked root");
    }
}

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"opaque" => |info| info.decl_names,
        else => unreachable,
    };
}
