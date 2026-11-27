// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

pub const Reason = enum { hidden_pointer, function_pointer, state_pointer, generic_function };
pub const Crossing = struct { path: []const u8, pointee: []const u8, reason: Reason };

pub const Policy = struct {
    host: type,
    lent: []const type,
    outside: []const []const u8 = &.{"internal"},
};

const walk_max = 1 << 14;
const quota = 200_000_000;

const Pending = struct { type: type, path: []const u8 };

fn contains(comptime list: []const type, comptime T: type) bool {
    inline for (list) |Known| if (Known == T) return true;
    return false;
}

fn named(comptime list: []const []const u8, comptime name: []const u8) bool {
    inline for (list) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
        else => &.{},
    };
}

fn capability(comptime T: type) bool {
    return T == std.mem.Allocator;
}

fn atomic(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "fetchAdd") and @hasField(T, "raw");
}

pub fn data(comptime T: type) bool {
    @setEvalBranchQuota(quota);
    comptime var pending: []const type = &.{T};
    comptime var seen: []const type = &.{};
    inline for (0..walk_max) |_| {
        if (pending.len == 0) return true;
        const Current = pending[0];
        pending = pending[1..];
        if (comptime contains(seen, Current)) continue;
        seen = seen ++ &[_]type{Current};
        if (comptime capability(Current) or atomic(Current)) return false;
        switch (@typeInfo(Current)) {
            .@"opaque", .@"fn", .frame, .@"anyframe" => return false,
            .pointer => |info| pending = pending ++ &[_]type{info.child},
            .optional => |info| pending = pending ++ &[_]type{info.child},
            .array => |info| pending = pending ++ &[_]type{info.child},
            .vector => |info| pending = pending ++ &[_]type{info.child},
            .error_union => |info| pending = pending ++ &[_]type{info.payload},
            .@"struct" => |info| pending = pending ++ info.field_types,
            .@"union" => |info| pending = pending ++ info.field_types,
            else => {},
        }
    }
    @compileError("data nesting exceeds the boundary walk bound at " ++ @typeName(T));
}

fn pointerReason(comptime Child: type, comptime policy: Policy) ?Reason {
    if (Child == policy.host) return null;
    return switch (@typeInfo(Child)) {
        .@"opaque" => .hidden_pointer,
        .@"fn" => .function_pointer,
        else => if (data(Child)) null else .state_pointer,
    };
}

fn receiver(comptime Owner: type, comptime Parameter: type) bool {
    return Parameter == Owner or Parameter == *Owner or Parameter == *const Owner;
}

fn signature(
    comptime Function: type,
    comptime path: []const u8,
    comptime Owner: ?type,
    comptime skipped: usize,
) []const Pending {
    const info = @typeInfo(Function).@"fn";
    comptime var found: []const Pending = &.{};
    inline for (info.param_types, 0..) |Parameter, position| {
        const P = Parameter orelse return &.{};
        if (position < skipped) continue;
        if (Owner) |O| if (position == 0 and receiver(O, P)) continue;
        found = found ++ &[_]Pending{.{ .type = P, .path = path ++ "(" }};
    }
    const Returned = info.return_type orelse return &.{};
    return found ++ &[_]Pending{.{ .type = Returned, .path = path ++ ")" }};
}

fn generic(comptime Function: type) bool {
    const info = @typeInfo(Function).@"fn";
    if (info.return_type == null) return true;
    inline for (info.param_types) |Parameter| if (Parameter == null) return true;
    return false;
}

fn lentFields(comptime T: type, comptime path: []const u8) []const Pending {
    comptime var found: []const Pending = &.{};
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |
        name,
        Field,
    | {
        const info = @typeInfo(Field);
        if (info == .pointer and @typeInfo(info.pointer.child) == .@"fn") {
            found = found ++ signature(info.pointer.child, path ++ "." ++ name, null, 1);
        } else if (!(info == .pointer and @typeInfo(info.pointer.child) == .@"opaque")) {
            found = found ++ &[_]Pending{.{ .type = Field, .path = path ++ "." ++ name }};
        }
    }
    return found;
}

fn declarations(
    comptime T: type,
    comptime path: []const u8,
    comptime outside: []const []const u8,
) Found {
    comptime var found: Found = .{};
    inline for (comptime declNames(T)) |name| {
        if (comptime named(outside, name)) continue;
        const value = @field(T, name);
        const Value = @TypeOf(value);
        const at = path ++ "." ++ name;
        if (Value == type) {
            found.pending = found.pending ++ &[_]Pending{.{ .type = value, .path = at }};
        } else if (@typeInfo(Value) == .@"fn") {
            if (comptime generic(Value)) {
                found.crossings = found.crossings ++ &[_]Crossing{.{
                    .path = at,
                    .pointee = @typeName(Value),
                    .reason = .generic_function,
                }};
            } else found.pending = found.pending ++ signature(Value, at, T, 0);
        } else found.pending = found.pending ++ &[_]Pending{.{ .type = Value, .path = at }};
    }
    return found;
}

const Found = struct { pending: []const Pending = &.{}, crossings: []const Crossing = &.{} };

fn next(comptime T: type, comptime path: []const u8) Found {
    return .{ .pending = &.{.{ .type = T, .path = path }} };
}

fn step(comptime current: Pending, comptime policy: Policy) Found {
    const T = current.type;
    if (comptime contains(policy.lent, T)) return .{ .pending = lentFields(T, current.path) };
    return switch (@typeInfo(T)) {
        .pointer => |info| if (comptime pointerReason(info.child, policy)) |reason| .{
            .crossings = &.{.{
                .path = current.path,
                .pointee = @typeName(info.child),
                .reason = reason,
            }},
        } else next(info.child, current.path ++ ".*"),
        .optional => |info| next(info.child, current.path ++ ".?"),
        .array => |info| next(info.child, current.path ++ "[]"),
        .error_union => |info| next(info.payload, current.path),
        .@"fn" => .{ .crossings = &.{.{
            .path = current.path,
            .pointee = @typeName(T),
            .reason = .function_pointer,
        }} },
        .@"struct", .@"union" => members(T, current.path),
        .@"enum", .@"opaque" => declarations(T, current.path, &.{}),
        else => .{},
    };
}

fn members(comptime T: type, comptime path: []const u8) Found {
    var found = declarations(T, path, &.{});
    switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |info| inline for (info.field_names, info.field_types) |
            name,
            Field,
        | {
            found.pending = found.pending ++ next(Field, path ++ "." ++ name).pending;
        },
        else => unreachable,
    }
    return found;
}

pub const Walk = struct { visited: []const type, crossings: []const Crossing };

pub fn walk(comptime Contract: type, comptime policy: Policy) Walk {
    @setEvalBranchQuota(quota);
    const root = declarations(Contract, @typeName(Contract), policy.outside);
    comptime var pending: []const Pending = root.pending;
    comptime var visited: []const type = &.{Contract};
    comptime var crossings: []const Crossing = root.crossings;
    inline for (0..walk_max) |_| {
        if (pending.len == 0) return .{ .visited = visited, .crossings = crossings };
        const current = pending[0];
        pending = pending[1..];
        if (comptime contains(visited, current.type) or capability(current.type)) continue;
        visited = visited ++ &[_]type{current.type};
        const found = comptime step(current, policy);
        pending = pending ++ found.pending;
        crossings = crossings ++ found.crossings;
    }
    @compileError("the host contract exceeds the boundary walk bound at " ++ @typeName(Contract));
}

pub fn require(comptime Contract: type, comptime policy: Policy) void {
    comptime {
        var message: []const u8 = "";
        for (walk(Contract, policy).crossings, 0..) |crossing, position| {
            const separator = if (position == 0) " " else "; ";
            message = message ++ separator ++ crossing.path ++ " -> " ++ crossing.pointee ++
                " (" ++ @tagName(crossing.reason) ++ ")";
        }
        if (message.len != 0) @compileError("Kosmos state crosses the host boundary:" ++ message);
    }
}
