// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("root.zig");
const checked = @import("boundary/host.zig").Surface(@import("semantic/recovery_compiler.zig"));
const handled = @import("boundary/sites.zig");
const values = @import("boundary/values.zig");

const header =
    \\# Kosmos host API
    \\
    \\This reference is generated from the public declarations of `src/root.zig` by
    \\`zig build generate-host-api`; `zig build check-host-api` fails when it differs from them.
    \\Struct fields show their defaults.
    \\
    \\The stable contract of Kosmos 9.4.0 is every declaration under `kosmos` except
    \\`kosmos.Diagnostics` and `kosmos.Programs`. Those two namespaces are outside the stable
    \\contract and may change in any 9.x release. The laws behind these declarations are in
    \\[executable semantics](executable-semantics.md#host-algebra).
    \\
;

const table =
    \\
    \\| Declaration | Kind | Type |
    \\|---|---|---|
    \\
;

const Part = struct { heading: []const u8, prefix: ?[]const u8 };

const parts = [_]Part{
    .{ .heading = "## Stable contract\n", .prefix = null },
    .{ .heading = diagnostics_heading, .prefix = "kosmos.Diagnostics" },
    .{ .heading = programs_heading, .prefix = "kosmos.Programs" },
};

const diagnostics_heading =
    \\
    \\## kosmos.Diagnostics: unstable
    \\
    \\Observations and selections outside the semantic contract: registry census, statistics,
    \\and the lockstep realization.
    \\
;

const programs_heading =
    \\
    \\## kosmos.Programs: unstable
    \\
    \\Horos programs and program indexes that Kosmos ships as a library.
    \\
;

const recovery_header =
    \\
    \\## kosmos_recovery
    \\
    \\The checked module is `src/root.zig` built over the checked compiler, so it declares every
    \\name above. These are the declarations whose types differ.
    \\
;

const sites_header =
    \\
    \\## Handle positions
    \\
    \\Every parameter of a Host operation (a function whose first parameter is `*Host`) whose
    \\type is a handle, as `operation:parameter` with the Host at 0. Each simulated misuse event
    \\passes an invalid handle of every kind in every one of these positions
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
    \\These Kosmos types are reached by the boundary walk of the declarations above and have no
    \\public name. A host names them through the declaration that reaches them.
    \\
    \\| Type | Kind | Fields |
    \\|---|---|---|
    \\
;

const horos_header =
    \\
    \\## Horos declarations in stable positions
    \\
    \\Kosmos 9.4.x binds Horos 8.1.0 by package hash. Consumers import the package's
    \\shared `horos` and `horos_data` modules. Kosmos 9.x can move the pin when
    \\these declarations reachable through stable types and signatures stay unchanged.
    \\
    \\| Horos type | Kind | Fields |
    \\|---|---|---|
    \\
;

const Ordinary = Reference(kosmos, &.{});
const Checked = Reference(checked, Ordinary.named);

comptime {
    for (.{ Ordinary, Checked }) |Surface| {
        for (Surface.ordered()) |entry| {
            if (partOf(entry.path) != 0) continue;
            const member = @typeInfo(@TypeOf(@field(entry.owner, entry.name)));
            if (member != .@"fn") continue;
            const returned = @typeInfo(member.@"fn".return_type.?);
            if (returned != .error_union) continue;
            const Set = returned.error_union.error_set;
            if ((Set || kosmos.Error) != kosmos.Error)
                @compileError(entry.path ++ " returns errors outside kosmos.Error: " ++
                    @typeName(Set));
        }
    }
}

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &output.interface;
    try writer.writeAll(header);
    inline for (parts, 0..) |part, index| {
        try writer.writeAll(part.heading ++ table);
        inline for (comptime Ordinary.ordered()) |entry| {
            if (comptime partOf(entry.path) == index) {
                try writer.writeAll(comptime Ordinary.describe(entry));
            }
        }
    }
    try writer.writeAll(recovery_header ++ table);
    inline for (comptime differences()) |shown| try writer.writeAll(shown);
    try writer.writeAll(horos_header);
    inline for (comptime horosTypes()) |T| {
        try writer.writeAll(comptime row(@typeName(T), kind(T), Ordinary.contents(T)));
    }
    try writer.writeAll(sites_header);
    inline for (comptime handled.handles(kosmos)) |Handle| {
        try writer.writeAll(comptime row(Ordinary.render(Handle), std.fmt.comptimePrint("{d}", .{
            handled.count(kosmos, Handle),
        }), positions(Handle)));
    }
    try writer.writeAll(reached_header);
    inline for (comptime reached()) |T| {
        try writer.writeAll(comptime row(@typeName(T), kind(T), Ordinary.contents(T)));
    }
    try writer.flush();
}

fn partOf(comptime path: []const u8) usize {
    inline for (parts, 0..) |part, index| {
        if (part.prefix) |prefix| if (std.mem.startsWith(u8, path, prefix)) return index;
    }
    return 0;
}

fn differences() []const []const u8 {
    comptime {
        @setEvalBranchQuota(100_000_000);
        const ordinary = Ordinary.ordered();
        var found: []const []const u8 = &.{};
        for (Checked.ordered()) |entry| {
            const shown = Checked.describe(entry);
            for (ordinary) |other| {
                if (!std.mem.eql(u8, other.path, entry.path)) continue;
                if (!std.mem.eql(u8, Ordinary.describe(other), shown)) found = found ++ .{shown};
                break;
            } else found = found ++ .{shown};
        }
        return found;
    }
}

fn reached() []const type {
    comptime {
        const walk = values.walk(kosmos, values.contract(kosmos));
        var found: []const type = &.{};
        for (walk.unnamed) |T| {
            if (native(T) and !anonymous(T)) found = found ++ &[_]type{T};
        }
        return found;
    }
}

fn horosTypes() []const type {
    comptime {
        @setEvalBranchQuota(200_000_000);
        var stable = values.contract(kosmos);
        stable.omitted = &.{ kosmos.Diagnostics, kosmos.Programs };
        var found: []const type = &.{};
        for (values.walk(kosmos, stable).visited) |T| {
            if (container(T) and !values.native(T) and !anonymous(T) and T != std.mem.Allocator)
                found = found ++ &[_]type{T};
        }
        return found;
    }
}

fn positions(comptime Handle: type) []const u8 {
    comptime {
        var text: []const u8 = "";
        for (handled.sites(kosmos)) |site| {
            if (site.handle != Handle) continue;
            const separator = if (text.len == 0) "" else ", ";
            const owner = if (site.container == kosmos.Host) "" else "Diagnostics.";
            const shown = .{ owner, site.operation, site.position };
            const at = std.fmt.comptimePrint("{s}{s}:{d}", shown);
            text = text ++ separator ++ at;
        }
        return text;
    }
}

const Entry = struct { type: type, path: []const u8 };
const Declaration = struct { owner: type, name: []const u8, path: []const u8 };
const Frame = struct { owner: type, path: []const u8, next: usize };
const owners_max = 256;
const declarations_max = 4096;

fn Reference(comptime Root: type, comptime shared: []const Entry) type {
    return struct {
        const named = collect("kosmos", Root) ++ shared;

        fn collect(comptime path: []const u8, comptime Owner: type) []const Entry {
            comptime {
                @setEvalBranchQuota(1_000_000);
                var pending: []const Entry = &.{.{ .type = Owner, .path = path }};
                var found: []const Entry = &.{};
                for (0..owners_max) |_| {
                    if (pending.len == 0) return found;
                    const owner = pending[0];
                    pending = pending[1..];
                    for (declNames(owner.type)) |name| {
                        const value = @field(owner.type, name);
                        if (@TypeOf(value) != type) continue;
                        const at: Entry = .{ .type = value, .path = owner.path ++ "." ++ name };
                        if (native(value) and !reachedFirst(found, value))
                            pending = pending ++ .{at};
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
                    .array => |info| std.fmt.comptimePrint("[{d}]", .{info.len}) ++
                        render(info.child),
                    .error_union => |info| render(info.error_set) ++ "!" ++ render(info.payload),
                    .error_set => errors(T),
                    .@"fn" => signature(T),
                    .@"struct", .@"union", .@"enum" => kind(T) ++ " " ++ contents(T),
                    else => @typeName(T),
                };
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
                switch (@typeInfo(T)) {
                    .@"enum" => |info| return "{ " ++ join(info.field_names) ++
                        (if (info.mode == .nonexhaustive) "_" else "") ++ " }",
                    .@"union" => |info| return fields(info.field_names, info.field_types, null),
                    .@"struct" => |info| return fields(
                        info.field_names,
                        info.field_types,
                        info.field_attrs,
                    ),
                    .@"opaque" => return "",
                    else => return structure(T),
                }
            }
        }

        fn fields(
            comptime names: []const [:0]const u8,
            comptime types: []const type,
            comptime attrs: ?[]const std.builtin.Type.Struct.FieldAttributes,
        ) []const u8 {
            comptime {
                if (names.len == 0) return "";
                var text: []const u8 = "";
                for (names, types, 0..) |name, Field, index| {
                    const default = if (attrs) |all| fallback(Field, all[index]) else "";
                    const separator = if (index == 0) "" else ", ";
                    text = text ++ separator ++ name ++ ": " ++ render(Field) ++ default;
                }
                return "{ " ++ text ++ " }";
            }
        }

        fn ordered() []const Declaration {
            comptime {
                @setEvalBranchQuota(10_000_000);
                var stack: []const Frame = &.{.{ .owner = Root, .path = "kosmos", .next = 0 }};
                var found: []const Declaration = &.{};
                for (0..declarations_max) |_| {
                    if (stack.len == 0) return found;
                    const top = stack[stack.len - 1];
                    const names = declNames(top.owner);
                    stack = stack[0 .. stack.len - 1];
                    if (top.next == names.len) continue;
                    const name = names[top.next];
                    const at = top.path ++ "." ++ name;
                    const rest: Frame = .{
                        .owner = top.owner,
                        .path = top.path,
                        .next = top.next + 1,
                    };
                    stack = stack ++ .{rest};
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
    };
}

fn fallback(
    comptime Field: type,
    comptime attrs: std.builtin.Type.Struct.FieldAttributes,
) []const u8 {
    comptime {
        const value = attrs.defaultValue(Field) orelse return "";
        return " = " ++ literal(value);
    }
}

fn literal(comptime value: anytype) []const u8 {
    comptime {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .optional => return if (value) |inner| scalar(inner) else "null",
            .pointer => |info| if (info.size == .slice and info.child != u8) {
                var text: []const u8 = "";
                for (value, 0..) |element, index| {
                    text = text ++ (if (index == 0) "" else ", ") ++ scalar(element);
                }
                return "&.{" ++ text ++ "}";
            },
            .@"struct" => |info| {
                var text: []const u8 = "";
                for (info.field_names) |name| {
                    const separator = if (text.len == 0) "" else ", ";
                    text = text ++ separator ++ "." ++ name ++ " = " ++ scalar(@field(value, name));
                }
                return if (text.len == 0) ".{}" else ".{ " ++ text ++ " }";
            },
            .@"union" => {
                const tag = @tagName(std.meta.activeTag(value));
                if (@FieldType(T, tag) == void) return "." ++ tag;
                return ".{ ." ++ tag ++ " = " ++ scalar(@field(value, tag)) ++ " }";
            },
            else => {},
        }
        return scalar(value);
    }
}

fn scalar(comptime value: anytype) []const u8 {
    return switch (@typeInfo(@TypeOf(value))) {
        .@"enum" => "." ++ @tagName(value),
        .pointer => |info| if (info.size == .slice and info.child == u8 or
            info.size == .one and @typeInfo(info.child) == .array)
            "\"" ++ value ++ "\""
        else
            std.fmt.comptimePrint("{any}", .{value}),
        else => std.fmt.comptimePrint("{any}", .{value}),
    };
}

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
    return values.native(T) and container(T);
}

fn anonymous(comptime T: type) bool {
    const name = @typeName(T);
    return std.mem.indexOf(u8, name, "__struct_") != null or
        std.mem.indexOf(u8, name, "__enum_") != null or
        std.mem.indexOf(u8, name, "__union_") != null;
}

fn depth(comptime path: []const u8) usize {
    return std.mem.count(u8, path, ".");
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

fn kind(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| if (info.field_names.len == 0) "namespace" else "struct",
        .@"union" => "union",
        .@"enum" => |info| if (info.mode == .nonexhaustive) "handle" else "enum",
        .@"opaque" => "opaque",
        .error_set => "error set",
        else => "type",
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
