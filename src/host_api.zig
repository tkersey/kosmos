// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("root.zig");
const handled = @import("boundary/sites.zig");

const Entry = struct { type: type, path: []const u8 };

const header =
    \\# Kosmos host API
    \\
    \\This reference is generated from the public declarations of `src/root.zig` by
    \\`zig build generate-host-api`; `zig build check-host-api` fails when it differs from them.
    \\`kosmos_recovery` declares the same names: its `Host` and `Compiler` run the checked
    \\compiler, and its `Compiler.Options` adds `scalar_field_reuse: bool = false`. The checked
    \\root refuses to compile when its names differ (`requireSurface` in
    \\`src/boundary/functions.zig`). The laws behind these declarations are in
    \\[executable semantics](executable-semantics.md#ownership-boundary).
    \\
    \\| Declaration | Kind | Type |
    \\|---|---|---|
    \\
;

const sites_header =
    \\
    \\## Handle positions
    \\
    \\Every Host parameter whose type is a handle, as `operation:parameter` with the Host at 0. Each
    \\simulated misuse event passes an invalid handle of every kind in every one of these positions
    \\(`src/boundary/sites.zig`, `src/direct/simulation.zig`), and each call must be refused with
    \\`InvalidHandle` without changing a live object.
    \\
    \\| Handle | Positions | Sites |
    \\|---|---|---|
    \\
;

const reached_header =
    \\
    \\## Types reached without a public name
    \\
    \\These Kosmos types appear in the declarations above. A host names them through the
    \\declaration that reaches them, for example `@FieldType(kosmos.Pump, "cut")`.
    \\
    \\| Type | Kind | Fields |
    \\|---|---|---|
    \\
;

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &output.interface;
    try writer.writeAll(header);
    inline for (comptime ordered()) |entry| try writer.writeAll(comptime describe(entry));
    try writer.writeAll(sites_header);
    inline for (comptime handled.handles(kosmos.Host)) |Handle| {
        try writer.writeAll(comptime row(render(Handle), std.fmt.comptimePrint("{d}", .{
            handled.count(kosmos.Host, Handle),
        }), positions(Handle)));
    }
    try writer.writeAll(reached_header);
    inline for (comptime reached()) |T| {
        try writer.writeAll(comptime row(@typeName(T), kind(T), contents(T)));
    }
    try writer.flush();
}

const named = collect("kosmos", kosmos);

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
        else => &.{},
    };
}

fn container(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => true,
        else => false,
    };
}

fn native(comptime T: type) bool {
    const name = @typeName(T);
    const roots = .{ "root.", "boundary.", "semantic.", "interpreter_v2.", "base.", "direct." };
    inline for (roots) |at| {
        if (std.mem.startsWith(u8, name, at)) return container(T);
    }
    return false;
}

fn anonymous(comptime T: type) bool {
    const name = @typeName(T);
    return std.mem.indexOf(u8, name, "__struct_") != null or
        std.mem.indexOf(u8, name, "__enum_") != null or
        std.mem.indexOf(u8, name, "__union_") != null;
}

const owners_max = 256;

fn collect(comptime path: []const u8, comptime Root: type) []const Entry {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var pending: []const Entry = &.{.{ .type = Root, .path = path }};
        var found: []const Entry = &.{};
        for (0..owners_max) |_| {
            if (pending.len == 0) return found;
            const owner = pending[0];
            pending = pending[1..];
            for (declNames(owner.type)) |name| {
                const value = @field(owner.type, name);
                if (@TypeOf(value) != type) continue;
                const at: Entry = .{ .type = value, .path = owner.path ++ "." ++ name };
                if (native(value) and !reachedFirst(found, value)) pending = pending ++ .{at};
                found = found ++ .{at};
            }
        }
        @compileError("the public surface has more than owners_max namespaces");
    }
}

fn reachedFirst(comptime found: []const Entry, comptime T: type) bool {
    for (found) |entry| if (entry.type == T) return true;
    return false;
}

fn publicName(comptime T: type) ?[]const u8 {
    comptime {
        var best: ?[]const u8 = null;
        for (named) |entry| {
            if (entry.type != T) continue;
            if (best == null or depth(entry.path) < depth(best.?)) best = entry.path;
        }
        return best;
    }
}

fn depth(comptime path: []const u8) usize {
    return std.mem.count(u8, path, ".");
}

fn render(comptime T: type) []const u8 {
    comptime {
        @setEvalBranchQuota(1_000_000);
        if (T == std.mem.Allocator) return "Allocator";
        if (publicName(T)) |path| return path["kosmos.".len..];
        if (anonymous(T)) return structure(T);
        return switch (@typeInfo(T)) {
            .@"struct", .@"union", .@"enum", .@"opaque" => @typeName(T),
            else => structure(T),
        };
    }
}

fn structure(comptime T: type) []const u8 {
    comptime {
        return switch (@typeInfo(T)) {
            .pointer => |info| pointer(info) ++ render(info.child),
            .optional => |info| "?" ++ render(info.child),
            .array => |info| std.fmt.comptimePrint("[{d}]", .{info.len}) ++ render(info.child),
            .error_union => |info| errors(info.error_set) ++ "!" ++ render(info.payload),
            .error_set => errors(T),
            .@"fn" => signature(T),
            .@"struct", .@"union", .@"enum" => kind(T) ++ " " ++ contents(T),
            else => @typeName(T),
        };
    }
}

fn pointer(comptime info: std.builtin.Type.Pointer) []const u8 {
    const constant = if (info.attrs.@"const") "const " else "";
    return switch (info.size) {
        .one => "*" ++ constant,
        .slice => "[]" ++ constant,
        .many => "[*]" ++ constant,
        .c => "[*c]" ++ constant,
    };
}

fn errors(comptime Set: type) []const u8 {
    comptime {
        const names = @typeInfo(Set).error_set.error_names orelse return "anyerror";
        var sorted: [names.len][]const u8 = undefined;
        for (names, &sorted) |name, *slot| slot.* = name;
        std.mem.sortUnstable([]const u8, &sorted, {}, lessThan);
        return "error{" ++ join(&sorted) ++ "}";
    }
}

fn lessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.order(u8, left, right) == .lt;
}

fn join(comptime names: []const []const u8) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (names, 0..) |name, index| text = text ++ (if (index == 0) "" else ", ") ++ name;
        return text;
    }
}

fn signature(comptime Function: type) []const u8 {
    comptime {
        const info = @typeInfo(Function).@"fn";
        var text: []const u8 = "fn (";
        for (info.param_types, 0..) |Parameter, index| {
            text = text ++ (if (index == 0) "" else ", ") ++ render(Parameter.?);
        }
        return text ++ ") " ++ render(info.return_type.?);
    }
}

fn contents(comptime T: type) []const u8 {
    comptime {
        const info = switch (@typeInfo(T)) {
            inline .@"struct", .@"union" => |info| info,
            .@"enum" => |info| return "{ " ++ join(info.field_names) ++
                (if (info.mode == .nonexhaustive) "_" else "") ++ " }",
            .@"opaque" => return "",
            else => return structure(T),
        };
        if (info.field_names.len == 0) return "";
        var text: []const u8 = "";
        for (info.field_names, info.field_types, 0..) |name, Field, index| {
            text = text ++ (if (index == 0) "" else ", ") ++ name ++ ": " ++ render(Field);
        }
        return "{ " ++ text ++ " }";
    }
}

fn kind(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| if (info.field_names.len == 0) "namespace" else "struct",
        .@"union" => "union",
        .@"enum" => |info| if (info.mode == .nonexhaustive) "handle" else "enum",
        .@"opaque" => "opaque",
        else => "type",
    };
}

fn reached() []const type {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var pending: []const type = &.{};
        for (named) |entry| pending = pending ++ &[_]type{entry.type};
        for (named) |entry| pending = pending ++ functions(entry.type);
        pending = pending ++ functions(kosmos);
        var seen: []const type = &.{};
        var found: []const type = &.{};
        while (pending.len != 0) {
            const T = pending[0];
            pending = pending[1..];
            if (contains(seen, T)) continue;
            seen = seen ++ &[_]type{T};
            if (native(T) and !anonymous(T) and publicName(T) == null) found = found ++ &[_]type{T};
            pending = pending ++ children(T);
        }
        return found;
    }
}

fn functions(comptime T: type) []const type {
    comptime {
        var found: []const type = &.{};
        for (declNames(T)) |name| {
            const Value = @TypeOf(@field(T, name));
            if (@typeInfo(Value) == .@"fn") found = found ++ &[_]type{Value};
        }
        return found;
    }
}

fn children(comptime T: type) []const type {
    comptime {
        if (!native(T) and container(T)) return &.{};
        return switch (@typeInfo(T)) {
            .pointer => |info| &.{info.child},
            .optional => |info| &.{info.child},
            .array => |info| &.{info.child},
            .error_union => |info| &.{info.payload},
            .@"fn" => |info| params: {
                var found: []const type = &.{info.return_type.?};
                for (info.param_types) |Parameter| found = found ++ &[_]type{Parameter.?};
                break :params found;
            },
            inline .@"struct", .@"union" => |info| info.field_types,
            else => &.{},
        };
    }
}

fn contains(comptime list: []const type, comptime T: type) bool {
    for (list) |known| if (known == T) return true;
    return false;
}

const Declaration = struct { owner: type, name: []const u8, path: []const u8 };
const Frame = struct { owner: type, path: []const u8, next: usize };
const declarations_max = 4096;

fn ordered() []const Declaration {
    comptime {
        @setEvalBranchQuota(10_000_000);
        var stack: []const Frame = &.{.{ .owner = kosmos, .path = "kosmos", .next = 0 }};
        var found: []const Declaration = &.{};
        for (0..declarations_max) |_| {
            if (stack.len == 0) return found;
            const top = stack[stack.len - 1];
            const names = declNames(top.owner);
            stack = stack[0 .. stack.len - 1];
            if (top.next == names.len) continue;
            const name = names[top.next];
            const at = top.path ++ "." ++ name;
            stack = stack ++ .{Frame{ .owner = top.owner, .path = top.path, .next = top.next + 1 }};
            found = found ++ .{Declaration{ .owner = top.owner, .name = name, .path = at }};
            const value = @field(top.owner, name);
            if (@TypeOf(value) == type and native(value) and primary(value, at))
                stack = stack ++ .{Frame{ .owner = value, .path = at, .next = 0 }};
        }
        @compileError("the public surface has more than declarations_max declarations");
    }
}

fn primary(comptime T: type, comptime path: []const u8) bool {
    return std.mem.eql(u8, publicName(T).?, path);
}

fn describe(comptime entry: Declaration) []const u8 {
    comptime {
        const value = @field(entry.owner, entry.name);
        const Value = @TypeOf(value);
        if (Value == type) {
            const alias = "= " ++ render(value);
            const shown = if (primary(value, entry.path)) contents(value) else alias;
            return row(entry.path, kind(value), shown);
        }
        if (@typeInfo(Value) == .@"fn") return row(entry.path, "fn", render(Value));
        return row(entry.path, "value", render(Value) ++ " = " ++ literal(value));
    }
}

fn positions(comptime Handle: type) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (handled.sites(kosmos.Host)) |site| {
            if (site.handle != Handle) continue;
            const separator = if (text.len == 0) "" else ", ";
            const at = std.fmt.comptimePrint("{s}:{d}", .{ site.operation, site.position });
            text = text ++ separator ++ at;
        }
        return text;
    }
}

fn literal(comptime value: anytype) []const u8 {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"enum" => "." ++ @tagName(value),
        .pointer => "\"" ++ value ++ "\"",
        else => std.fmt.comptimePrint("{any}", .{value}),
    };
}

fn row(
    comptime path: []const u8,
    comptime category: []const u8,
    comptime shown: []const u8,
) []const u8 {
    comptime {
        const cell = if (shown.len == 0) "" else "`" ++ shown ++ "`";
        var escaped: []const u8 = "";
        for (cell) |byte| escaped = escaped ++ if (byte == '|') "\\|" else &[_]u8{byte};
        return "| `" ++ path ++ "` | " ++ category ++ " | " ++ escaped ++ " |\n";
    }
}
