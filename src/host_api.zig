// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("root.zig");
const checked = @import("boundary/surface.zig").Surface(@import("semantic/recovery_compiler.zig"));
const handled = @import("boundary/sites.zig");
const values = @import("boundary/values.zig");

const header =
    \\# Kosmos host API
    \\
    \\This reference is generated from the public declarations of `src/root.zig` by
    \\`zig build generate-host-api`; `zig build check-host-api` fails when it differs from them.
    \\Struct fields show their defaults.
    \\
    \\The stable contract of Kosmos 10.0.0 is every declaration under `kosmos` except
    \\`kosmos.Diagnostics` and `kosmos.Programs`. Those two namespaces are outside the stable
    \\contract and may change in any 10.x release. The laws behind these declarations are in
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
    \\the last refusal reason, and the lockstep realization.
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
    \\type is a handle or optional handle, as `operation:parameter` with the Host at 0. Each simulated misuse event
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
    \\Kosmos 10.0.x binds Horos 9.0.0 by package hash. Consumers import the package's
    \\shared `horos` and `horos_data` modules. Kosmos 9.x moves the pin only when
    \\these declarations reachable through stable types and signatures stay unchanged.
    \\
    \\| Horos type | Kind | Fields |
    \\|---|---|---|
    \\
;

const Ordinary = Reference(kosmos, &.{}, false);
const Checked = Reference(checked, Ordinary.named, false);
const Stable = Reference(kosmos, &.{}, true);
const StableChecked = Reference(checked, Stable.named, true);

fn stableWalk(comptime Root: type) values.Walk {
    var policy = values.contract(kosmos);
    policy.host = Root.Host;
    policy.named = values.names(kosmos, &.{ kosmos.Diagnostics, kosmos.Programs });
    policy.omitted = &.{ Root.Diagnostics, kosmos.Programs };
    return values.walk(Root, policy);
}

comptime {
    @setEvalBranchQuota(200_000_000);
    var digest = std.hash.Fnv1a_128.init();
    for (.{ kosmos, checked }, .{ Stable, StableChecked }) |Root, Surface| {
        const types = stableWalk(Root).visited;
        for (Surface.ordered()) |entry| {
            digest.update(Surface.describe(entry));
            const value = @field(entry.owner, entry.name);
            const T = if (@TypeOf(value) == type) value else @TypeOf(value);
            bind(&digest, types, T);
        }
        for (types) |T| {
            switch (@typeInfo(T)) {
                inline .@"struct", .@"union" => |info| {
                    for (info.field_types) |Field| bind(&digest, types, Field);
                    if (@hasField(@TypeOf(info), "tag_type")) {
                        if (info.tag_type) |Tag| bind(&digest, types, Tag);
                    }
                },
                inline .pointer, .optional, .array, .vector => |info| {
                    bind(&digest, types, info.child);
                },
                .error_union => |info| bind(&digest, types, info.payload),
                else => {},
            }
            if (@typeInfo(T) == .error_union) {
                const Set = @typeInfo(T).error_union.error_set;
                if ((Set || kosmos.Error) != kosmos.Error)
                    @compileError("stable signature returns errors outside kosmos.Error: " ++
                        @typeName(Set));
            }
            if (T != std.mem.Allocator and container(T) and !anonymous(T)) {
                digest.update(@typeName(T));
                digest.update(Surface.render(T));
                digest.update(kind(T));
                digest.update(Surface.contents(T));
            }
        }
    }
    const expected: u128 = 0xde08fe6fc6c4a8ce1024f05f7051bdff;
    if (digest.final() != expected)
        @compileError(std.fmt.comptimePrint("stable host API changed: 0x{x}", .{digest.final()}));
}

fn bind(hash: *std.hash.Fnv1a_128, comptime types: []const type, comptime T: type) void {
    const Target = if (@typeInfo(T) == .pointer) @typeInfo(T).pointer.child else T;
    if (@typeInfo(Target) == .@"fn") {
        const info = @typeInfo(Target).@"fn";
        for (info.param_types) |param| if (param) |Param| hash.update(typeIndex(types, Param));
        if (info.return_type) |Result| hash.update(typeIndex(types, Result));
    } else hash.update(typeIndex(types, T));
}

fn typeIndex(comptime types: []const type, comptime T: type) []const u8 {
    const at = std.mem.indexOfScalar(type, types, T) orelse return "[]";
    return std.fmt.comptimePrint("[{d}]", .{at});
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
        if (part.prefix) |prefix| {
            if (std.mem.eql(u8, path, prefix) or std.mem.startsWith(u8, path, prefix ++ "."))
                return index;
        }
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
        var found: []const type = &.{};
        for (stableWalk(kosmos).visited) |T| {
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
            const owner = switch (site.container) {
                kosmos.Host => "",
                kosmos.Diagnostics => "Diagnostics.",
                kosmos.Diagnostics.Certification => "Diagnostics.Certification.",
                else => @compileError("unknown handle namespace"),
            };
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

fn Reference(comptime Root: type, comptime shared: []const Entry, comptime stable: bool) type {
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
                        if (stable and partOf(at.path) != 0) continue;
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
                if (anonymous(T) or meteredResult(T)) return structure(T);
                return switch (@typeInfo(T)) {
                    .@"struct", .@"union", .@"enum", .@"opaque" => @typeName(T),
                    else => structure(T),
                };
            }
        }

        fn structure(comptime T: type) []const u8 {
            comptime {
                return switch (@typeInfo(T)) {
                    inline .pointer, .array, .vector => |info| derived(T, info.child),
                    .optional => |info| "?" ++ render(info.child),
                    .error_union => |info| render(info.error_set) ++ "!" ++ render(info.payload),
                    .error_set => errors(T),
                    .@"fn" => signature(T),
                    .@"struct", .@"union", .@"enum" => kind(T) ++ " " ++ contents(T),
                    else => @typeName(T),
                };
            }
        }

        fn derived(comptime T: type, comptime Child: type) []const u8 {
            const name = @typeName(T);
            const child = @typeName(Child);
            if (!std.mem.endsWith(u8, name, child)) return name;
            return name[0 .. name.len - child.len] ++ render(Child);
        }

        fn signature(comptime Function: type) []const u8 {
            comptime {
                const info = @typeInfo(Function).@"fn";
                var rest: []const u8 = @typeName(Function);
                var text: []const u8 = "";
                for (info.param_types) |parameter| {
                    const Param = parameter orelse return @typeName(Function);
                    const raw = @typeName(Param);
                    const at = std.mem.indexOf(u8, rest, raw) orelse return @typeName(Function);
                    text = text ++ rest[0..at] ++ render(Param);
                    rest = rest[at + raw.len ..];
                }
                const Result = info.return_type orelse return @typeName(Function);
                const raw = @typeName(Result);
                if (!std.mem.endsWith(u8, rest, raw)) return @typeName(Function);
                return text ++ rest[0 .. rest.len - raw.len] ++ render(Result);
            }
        }

        fn contents(comptime T: type) []const u8 {
            comptime {
                switch (@typeInfo(T)) {
                    .@"enum" => |info| {
                        var items: []const u8 = "";
                        for (info.field_names, info.field_values) |name, tag| {
                            items = items ++ name ++ std.fmt.comptimePrint(" = {d}, ", .{tag});
                        }
                        if (info.mode == .nonexhaustive) items = items ++ "_, ";
                        const end = items.len -| 2;
                        return "(" ++ render(info.tag_type) ++ ") { " ++ items[0..end] ++ " }";
                    },
                    .@"union" => |info| {
                        const tag = if (info.tag_type) |Tag| clause: {
                            const Int = @typeInfo(Tag).@"enum".tag_type;
                            if (implicitTag(T, Tag)) break :clause "enum(" ++ render(Int) ++ ")";
                            if (generatedTag(Tag)) break :clause @typeName(Tag);
                            break :clause render(Tag);
                        } else "";
                        const clause = if (tag.len == 0) "" else "(" ++ tag ++ ") ";
                        return clause ++ fields(T, info);
                    },
                    .@"struct" => |info| return fields(T, info),
                    .@"opaque" => return "",
                    else => return structure(T),
                }
            }
        }

        fn fields(comptime T: type, comptime info: anytype) []const u8 {
            comptime {
                if (info.field_names.len == 0) return "";
                var text: []const u8 = "";
                for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
                    const default = if (@hasField(@TypeOf(attrs), "default_value_ptr"))
                        fallback(Field, attrs)
                    else
                        "";
                    const comptime_field = @hasField(@TypeOf(attrs), "comptime") and
                        attrs.@"comptime";
                    const align_field = if (attrs.@"align") |alignment|
                        std.fmt.comptimePrint(" align({d})", .{alignment})
                    else
                        "";
                    const label = if (@hasField(@TypeOf(info), "is_tuple") and info.is_tuple)
                        ""
                    else
                        name ++ ": ";
                    const tag = if (@hasField(@TypeOf(info), "tag_type") and
                        info.tag_type != null and implicitTag(T, info.tag_type.?))
                    numbered: {
                        const number = @backingInt(@field(info.tag_type.?, name));
                        break :numbered std.fmt.comptimePrint(" = {d}", .{number});
                    } else "";
                    text = text ++ (if (text.len == 0) "" else ", ") ++
                        (if (comptime_field) "comptime " else "") ++ label ++ render(Field) ++
                        align_field ++ default ++ tag;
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
                    if (stable and partOf(at) != 0) continue;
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
                if (@typeInfo(Value) == .@"fn") {
                    const pointer = @typeName(@TypeOf(&value));
                    const attrs = pointer[0 .. pointer.len - @typeName(Value).len];
                    const shown = render(Value);
                    if (std.mem.eql(u8, attrs, "*const ")) return row(entry.path, "fn", shown);
                    const category = "fn (" ++ std.mem.trimEnd(u8, attrs, " ") ++ ")";
                    return row(entry.path, category, render(Value));
                }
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

fn meteredResult(comptime T: type) bool {
    if (@typeInfo(T) != .@"struct" or !@hasField(T, "remaining") or !@hasField(T, "result"))
        return false;
    return @FieldType(T, "remaining") == ?u64 and
        @typeInfo(@FieldType(T, "result")) == .error_union;
}

fn anonymous(comptime T: type) bool {
    const name = @typeName(T);
    return generatedTag(T) or std.mem.indexOf(u8, name, "__struct_") != null or
        std.mem.indexOf(u8, name, "__enum_") != null or
        std.mem.indexOf(u8, name, "__union_") != null;
}

fn implicitTag(comptime T: type, comptime Tag: type) bool {
    const name = "@typeInfo(" ++ @typeName(T) ++ ").@\"union\".tag_type.?";
    return std.mem.eql(u8, @typeName(Tag), name);
}

fn generatedTag(comptime T: type) bool {
    return std.mem.startsWith(u8, @typeName(T), "@typeInfo(");
}

fn depth(comptime path: []const u8) usize {
    return std.mem.count(u8, path, ".");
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
        .@"struct" => |info| if (info.field_names.len == 0 and info.layout == .auto and
            !info.is_tuple) "namespace" else containerKind(info, "struct"),
        .@"union" => |info| containerKind(info, "union"),
        .@"enum" => |info| if (info.mode == .nonexhaustive) "handle" else "enum",
        .@"opaque" => "opaque",
        .error_set => "error set",
        else => "type",
    };
}

fn containerKind(comptime info: anytype, comptime base: []const u8) []const u8 {
    return switch (info.layout) {
        .auto => base,
        .@"extern" => "extern " ++ base,
        .@"packed" => if (info.backing_integer) |Int|
            "packed " ++ base ++ "(" ++ @typeName(Int) ++ ")"
        else
            "packed " ++ base,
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
