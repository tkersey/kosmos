// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");

pub const sources = [_][]const u8{
    "base",
    "boundary",
    "compiled",
    "diagnostic_replay",
    "direct",
    "embedding",
    "host_api",
    "interpreter_v2",
    "kernel",
    "node",
    "root",
    "runtime_sources",
    "semantic",
};

pub fn native(comptime T: type) bool {
    const name = @typeName(T);
    inline for (sources) |source| if (std.mem.startsWith(u8, name, source)) return true;
    return false;
}

pub const Reason = enum { pointer, slice, capability, lent, state, function, generic };
pub const Crossing = struct { path: []const u8, pointee: []const u8, reason: Reason };

pub const Policy = struct {
    host: type,
    shared: []const type = &.{},
    lent: []const type,
    decoded: []const type = &.{},
    named: []const type = &.{},
    records: []const type = &.{},
    static_text: ?*const fn () [:0]const u8 = null,
    omitted: []const type = &.{},
};

pub fn contract(comptime Root: type) Policy {
    return .{
        .host = Root.Host,
        .shared = &.{ Root.Checks, Root.Diagnostics.Certification.Fences },
        .static_text = Root.Diagnostics.refusal,
        .lent = &.{
            Root.Capsule.Verifier,
            Root.Capsule.SwitchOwner,
            Root.Diagnostics.Certification.ReplayAuthority,
        },
        .decoded = &.{
            Root.Capsule.Envelope,
            Root.Capsule.Command,
            Root.Compiler.ExportedSource,
            Root.Compiler.Source,
            Root.Compiler.SourceReferences,
            @FieldType(Root.Compiler.SourceModule, "module"),
        },
        .records = &.{Root.Diagnostics.Certification.Measured},
    };
}

pub const Position = enum { declared, borrowed, lent, callback, owned, decoded, tree };

const walk_max = 1 << 14;
const quota = 200_000_000;

const Pending = struct { type: type, path: []const u8, position: Position };
const Seen = struct { type: type, position: Position };
const Found = struct { pending: []const Pending = &.{}, crossings: []const Crossing = &.{} };

fn contains(comptime list: []const type, comptime T: type) bool {
    inline for (list) |Known| if (Known == T) return true;
    return false;
}

fn seen(comptime list: []const Seen, comptime T: type, comptime position: Position) bool {
    inline for (list) |entry| if (entry.type == T and entry.position == position) return true;
    return false;
}

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
        else => &.{},
    };
}

fn atomic(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "fetchAdd") and @hasField(T, "raw");
}

fn literal(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer or !info.pointer.attrs.@"const" or info.pointer.size != .one) return false;
    const child = @typeInfo(info.pointer.child);
    return child == .array and child.array.child == u8;
}

fn permitted(
    comptime info: std.builtin.Type.Pointer,
    comptime position: Position,
    comptime policy: Policy,
) bool {
    if (info.size != .slice) return false;
    if (position != .callback and contains(policy.records, info.child)) return true;
    return switch (position) {
        .declared, .borrowed, .lent => info.attrs.@"const" or info.child == u8,
        .callback => info.attrs.@"const" and
            (info.child == u8 or contains(policy.named, info.child)),
        .owned, .decoded => info.child == u8 and !info.attrs.@"const",
        .tree => true,
    };
}

fn crossing(comptime current: Pending, comptime Pointee: type, comptime reason: Reason) Found {
    return .{ .crossings = &.{.{
        .path = current.path,
        .pointee = @typeName(Pointee),
        .reason = reason,
    }} };
}

fn next(comptime T: type, comptime path: []const u8, comptime position: Position) Found {
    return .{ .pending = &.{.{ .type = T, .path = path, .position = position }} };
}

fn generic(comptime Function: type) bool {
    const info = @typeInfo(Function).@"fn";
    if (info.return_type == null) return true;
    inline for (info.param_types) |Parameter| if (Parameter == null) return true;
    return false;
}

fn hosted(comptime Function: type, comptime Host: type) bool {
    const parameters = @typeInfo(Function).@"fn".param_types;
    if (parameters.len == 0) return false;
    const First = parameters[0].?;
    return First == *Host or First == *const Host or First == ?*Host;
}

fn firstParameter(comptime Function: type) type {
    return @typeInfo(Function).@"fn".param_types[0].?;
}

fn receiver(comptime Owner: type, comptime Parameter: type) bool {
    return Parameter == Owner or Parameter == *Owner or Parameter == *const Owner;
}

const Flow = struct { parameters: Position, result: Position, first: ?type };

fn signature(
    comptime Function: type,
    comptime path: []const u8,
    comptime Owner: ?type,
    comptime flow: Flow,
) []const Pending {
    const info = @typeInfo(Function).@"fn";
    const result = flow.result;
    comptime var found: []const Pending = &.{};
    inline for (info.param_types, 0..) |Parameter, position| {
        const P = Parameter.?;
        if (flow.first) |First| if (position == 0 and P == First) continue;
        if (Owner) |O| if (position == 0 and receiver(O, P)) continue;
        const at = path ++ "(";
        found = found ++ &[_]Pending{.{ .type = P, .path = at, .position = flow.parameters }};
    }
    const Returned = info.return_type.?;
    return found ++ &[_]Pending{.{ .type = Returned, .path = path ++ ")", .position = result }};
}

fn lentFields(comptime T: type, comptime path: []const u8) []const Pending {
    comptime var found: []const Pending = &.{};
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |name, Field| {
        const field = @typeInfo(Field);
        const at = path ++ "." ++ name;
        if (field == .pointer and @typeInfo(field.pointer.child) == .@"fn") {
            const flow: Flow = .{
                .parameters = .callback,
                .result = .lent,
                .first = *anyopaque,
            };
            found = found ++ signature(field.pointer.child, at, null, flow);
        } else if (Field != *anyopaque) {
            found = found ++ &[_]Pending{.{ .type = Field, .path = at, .position = .lent }};
        }
    }
    return found;
}

fn declarations(comptime T: type, comptime path: []const u8, comptime policy: Policy) Found {
    comptime var found: Found = .{};
    inline for (comptime declNames(T)) |name| {
        const value = @field(T, name);
        const Value = @TypeOf(value);
        const at = path ++ "." ++ name;
        if (Value == type) {
            if (comptime contains(policy.omitted, value)) continue;
            const decoded = comptime contains(policy.decoded, value);
            found.pending = found.pending ++ &[_]Pending{.{
                .type = value,
                .path = at,
                .position = if (decoded) .tree else .declared,
            }};
        } else if (@typeInfo(Value) == .@"fn") {
            if (comptime generic(Value)) {
                found.crossings = found.crossings ++ &[_]Crossing{.{
                    .path = at,
                    .pointee = @typeName(Value),
                    .reason = .generic,
                }};
            } else {
                const flow: Flow = if (comptime hosted(Value, policy.host)) .{
                    .parameters = .borrowed,
                    .result = .owned,
                    .first = firstParameter(Value),
                } else .{
                    .parameters = .lent,
                    .result = if (Value == fn () [:0]const u8 and
                        policy.static_text == &value) .lent else .decoded,
                    .first = null,
                };
                found.pending = found.pending ++ signature(Value, at, T, flow);
            }
        } else if (!comptime literal(Value)) {
            found.pending = found.pending ++ &[_]Pending{.{
                .type = Value,
                .path = at,
                .position = .lent,
            }};
        }
    }
    return found;
}

fn members(
    comptime T: type,
    comptime path: []const u8,
    comptime position: Position,
    comptime policy: Policy,
) Found {
    var found: Found = if (comptime governed(T, policy)) declarations(T, path, policy) else .{};
    if (@typeInfo(T) == .@"union") {
        if (@typeInfo(T).@"union".tag_type) |Tag|
            found.pending = found.pending ++ next(Tag, path, position).pending;
    }
    switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |info| inline for (info.field_names, info.field_types) |
            name,
            Field,
        | {
            const at = path ++ "." ++ name;
            found.pending = found.pending ++ next(Field, at, inner(position)).pending;
        },
        else => unreachable,
    }
    return found;
}

fn step(comptime current: Pending, comptime policy: Policy) Found {
    const T = current.type;
    const position = current.position;
    if (comptime contains(policy.lent, T)) return switch (position) {
        .declared, .borrowed => lent: {
            var found = declarations(T, current.path, policy);
            found.pending = found.pending ++ lentFields(T, current.path);
            break :lent found;
        },
        else => crossing(current, T, .lent),
    };
    if (T == std.mem.Allocator) return switch (position) {
        .declared, .borrowed, .lent => .{},
        else => crossing(current, T, .capability),
    };
    if (comptime atomic(T)) return crossing(current, T, .state);
    if (position == .decoded and comptime contains(policy.decoded, T))
        return next(T, current.path, .tree);
    return switch (@typeInfo(T)) {
        .pointer => |info| if (comptime permitted(info, position, policy))
            next(info.child, current.path ++ "[]", element(info.child, position, policy))
        else if (position == .decoded and info.size == .one and info.child == policy.host)
            .{}
        else if (info.size == .one and handed(position) and contains(policy.shared, info.child))
            .{}
        else
            crossing(current, info.child, if (info.size == .slice) .slice else .pointer),
        .optional => |info| next(info.child, current.path ++ ".?", position),
        .array => |info| next(info.child, current.path ++ "[]", inner(position)),
        .vector => |info| next(info.child, current.path ++ "[]", inner(position)),
        .error_union => |info| next(info.payload, current.path, position),
        .@"fn" => crossing(current, T, .function),
        .@"opaque" => if (T == policy.host or contains(policy.shared, T))
            declarations(T, current.path, policy)
        else
            crossing(current, T, .state),
        .@"struct", .@"union" => members(T, current.path, position, policy),
        .@"enum" => if (comptime governed(T, policy))
            declarations(T, current.path, policy)
        else
            .{},
        else => .{},
    };
}

fn handed(comptime position: Position) bool {
    return switch (position) {
        .borrowed, .lent, .decoded => true,
        .declared, .callback, .owned, .tree => false,
    };
}

fn governed(comptime T: type, comptime policy: Policy) bool {
    return contains(policy.named, T) or contains(policy.decoded, T);
}

fn element(comptime Child: type, comptime position: Position, comptime policy: Policy) Position {
    if (position != .tree and contains(policy.records, Child)) return .lent;
    return inner(position);
}

fn inner(comptime position: Position) Position {
    return switch (position) {
        .declared, .borrowed => .lent,
        .decoded => .owned,
        else => position,
    };
}

pub const Walk = struct {
    visited: []const type,
    crossings: []const Crossing,
    unnamed: []const type,
};

pub fn named(comptime Contract: type) []const type {
    return names(Contract, &.{});
}

pub fn names(comptime Contract: type, comptime omitted: []const type) []const type {
    comptime var found: []const type = &.{Contract};
    comptime var at: usize = 0;
    inline while (at < found.len) : (at += 1) {
        if (at == walk_max) @compileError("the host contract names more than walk_max types");
        inline for (comptime declNames(found[at])) |name| {
            const value = @field(found[at], name);
            if (@TypeOf(value) == type and !comptime contains(omitted, value) and
                !contains(found, value))
                found = found ++ &[_]type{value};
        }
    }
    return found;
}

pub fn walk(comptime Contract: type, comptime declared: Policy) Walk {
    @setEvalBranchQuota(quota);
    const policy: Policy = .{
        .host = declared.host,
        .shared = declared.shared,
        .omitted = declared.omitted,
        .lent = declared.lent,
        .decoded = declared.decoded,
        .records = declared.records,
        .named = declared.named ++ comptime names(Contract, declared.omitted),
        .static_text = declared.static_text,
    };
    const root = declarations(Contract, @typeName(Contract), policy);
    comptime var pending: []const Pending = root.pending;
    comptime var visited: []const type = &.{Contract};
    comptime var reached: []const Seen = &.{};
    comptime var crossings: []const Crossing = root.crossings;
    inline for (0..walk_max) |_| {
        if (pending.len == 0) return .{
            .visited = visited,
            .crossings = crossings,
            .unnamed = unnamed(visited, policy),
        };
        const current = pending[0];
        pending = pending[1..];
        if (comptime seen(reached, current.type, current.position)) continue;
        reached = reached ++ &[_]Seen{.{ .type = current.type, .position = current.position }};
        if (comptime !contains(visited, current.type)) visited = visited ++ &[_]type{current.type};
        const found = comptime step(current, policy);
        pending = pending ++ found.pending;
        crossings = crossings ++ found.crossings;
    }
    @compileError("the host contract exceeds the boundary walk bound at " ++ @typeName(Contract));
}

fn unnamed(comptime visited: []const type, comptime policy: Policy) []const type {
    comptime var found: []const type = &.{};
    inline for (visited) |T| {
        if (comptime governed(T, policy)) continue;
        switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum" => found = found ++ &[_]type{T},
            else => {},
        }
    }
    return found;
}

pub fn require(comptime Contract: type, comptime policy: Policy) void {
    comptime {
        var message: []const u8 = "";
        for (walk(Contract, policy).crossings, 0..) |found, position| {
            const separator = if (position == 0) " " else "; ";
            message = message ++ separator ++ found.path ++ " -> " ++ found.pointee ++
                " (" ++ @tagName(found.reason) ++ ")";
        }
        if (message.len != 0) @compileError("Kosmos state crosses the host boundary:" ++ message);
    }
}
