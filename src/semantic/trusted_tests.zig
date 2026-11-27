const std = @import("std");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const tenure = @import("../interpreter_v2/tenure.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const receipts = @import("../interpreter_v2/resident.zig");
const a = std.testing.allocator;

const kosmos_prefix = "src.";
const declarations_max = 200_000_000;

const Generic = struct { owner: type, function: []const u8 };

const listed_generic = [_]Generic{
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "advance" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "finish" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "finishObserved" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "finishPublication" },
    .{ .owner = @import("author.zig").Author, .function = "literal" },
    .{ .owner = @import("../interpreter_v2/store.zig").Store, .function = "collectWith" },
    .{ .owner = @import("../interpreter_v2/activation_frames.zig").Frames, .function = "apply" },
    .{
        .owner = @import("../interpreter_v2/activation_frames.zig").Frames,
        .function = "rebaseFrame",
    },
};

fn contains(comptime list: []const type, comptime T: type) bool {
    inline for (list) |Known| if (Known == T) return true;
    return false;
}

fn kosmos(comptime T: type) bool {
    return std.mem.startsWith(u8, @typeName(T), kosmos_prefix);
}

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
        else => &.{},
    };
}

const sealed = [_]type{ artifact.Core, artifact.Admitted, trusted.View };

const Exposure = struct { owner: []const u8, member: []const u8, sealed: []const u8 };

fn walkable(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => |info| info.is_tuple or kosmos(T),
        .@"union", .@"enum", .@"opaque" => kosmos(T),
        else => false,
    };
}

fn leaves(comptime T: type) []const type {
    comptime var pending: []const type = &.{T};
    comptime var found: []const type = &.{};
    inline for (0..64) |_| {
        if (pending.len == 0) return found;
        const Current = pending[0];
        pending = pending[1..];
        switch (@typeInfo(Current)) {
            .pointer => |info| pending = pending ++ &[_]type{info.child},
            .optional => |info| pending = pending ++ &[_]type{info.child},
            .array => |info| pending = pending ++ &[_]type{info.child},
            .vector => |info| pending = pending ++ &[_]type{info.child},
            .error_union => |info| pending = pending ++ &[_]type{info.payload},
            .@"fn" => |info| {
                for (info.param_types) |Parameter| if (Parameter) |P| {
                    pending = pending ++ &[_]type{P};
                };
                if (info.return_type) |R| pending = pending ++ &[_]type{R};
            },
            else => found = found ++ &[_]type{Current},
        }
    }
    @compileError("type nesting exceeds the walker's leaf bound");
}

fn generic(comptime Function: type) bool {
    const info = @typeInfo(Function).@"fn";
    if (info.return_type == null) return true;
    inline for (info.param_types) |Parameter| if (Parameter == null) return true;
    return false;
}

const Member = struct { name: []const u8, type: type };

fn members(comptime Owner: type) []const Member {
    return declared(Owner) ++ fields(Owner);
}

fn declared(comptime Owner: type) []const Member {
    comptime var found: []const Member = &.{};
    inline for (comptime declNames(Owner)) |name| {
        const value = @field(Owner, name);
        const Value = @TypeOf(value);
        found = found ++ &[_]Member{.{ .name = name, .type = if (Value == type) value else Value }};
    }
    return found;
}

fn fields(comptime Owner: type) []const Member {
    comptime var found: []const Member = &.{};
    switch (@typeInfo(Owner)) {
        inline .@"struct", .@"union" => |info| inline for (info.field_names, info.field_types) |
            name,
            Field,
        | {
            found = found ++ &[_]Member{.{ .name = name, .type = Field }};
        },
        else => {},
    }
    return found;
}

fn exposures(comptime roots: []const type, comptime listed: []const Generic) []const Exposure {
    @setEvalBranchQuota(declarations_max);
    comptime var found: []const Exposure = &.{};
    comptime var queue: []const type = roots;
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        const Owner = queue[index];
        inline for (comptime members(Owner)) |member| {
            if (@typeInfo(member.type) == .@"fn" and generic(member.type) and
                !isListed(listed, Owner, member.name)) found = found ++ &[_]Exposure{.{
                .owner = @typeName(Owner),
                .member = member.name,
                .sealed = "an unresolved generic signature",
            }};
            inline for (comptime leaves(member.type)) |Leaf| {
                if (comptime contains(&sealed, Leaf)) {
                    found = found ++ &[_]Exposure{.{
                        .owner = @typeName(Owner),
                        .member = member.name,
                        .sealed = @typeName(Leaf),
                    }};
                } else if (comptime walkable(Leaf) and !contains(queue, Leaf)) {
                    queue = queue ++ &[_]type{Leaf};
                }
            }
        }
    }
    return found;
}

fn isListed(
    comptime list: []const Generic,
    comptime Owner: type,
    comptime name: []const u8,
) bool {
    inline for (list) |entry|
        if (entry.owner == Owner and std.mem.eql(u8, entry.function, name)) return true;
    return false;
}

fn report(found: []const Exposure) void {
    for (found) |entry| std.debug.print("{s}.{s} exposes {s}\n", .{
        entry.owner,
        entry.member,
        entry.sealed,
    });
}

fn sealedPointer(comptime Handle: type) bool {
    const info = @typeInfo(Handle).@"struct";
    if (info.field_types.len != 2 or info.field_types[1] != tenure.Tenure) return false;
    const Pointer = @typeInfo(info.field_types[0]).optional.child;
    return @typeInfo(@typeInfo(Pointer).pointer.child) == .@"opaque";
}

test "no public declaration reaches an artifact core, admitted artifact or view" {
    const found = comptime exposures(&public_roots, &listed_generic);
    report(found);
    try std.testing.expectEqual(0, found.len);
    try std.testing.expect(@import("../root.zig").internal.RuntimeArtifact == trusted.Artifact);
    const recovery = @import("../recovery_root.zig");
    try std.testing.expect(recovery.internal.RuntimeArtifact == trusted.Artifact);
    try std.testing.expect(comptime sealedPointer(trusted.Artifact));
    try std.testing.expect(comptime sealedPointer(trusted.Retained));
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"admitted"}),
        @typeInfo(preparation.Core).@"opaque".decl_names,
    );
    try std.testing.expectEqual(0, @typeInfo(trusted.Retained).@"struct".decl_names.len);
}

fn reachable(comptime roots: []const type) []const type {
    return walk(roots, .fields);
}

fn contract(comptime roots: []const type) []const type {
    return walk(roots, .contract);
}

const Reach = enum { fields, contract };

fn crossed(comptime Owner: type, comptime reach: Reach) []const Member {
    return switch (reach) {
        .fields => members(Owner),
        .contract => if (kosmosOwned(Owner)) declared(Owner) else members(Owner),
    };
}

fn walk(comptime roots: []const type, comptime reach: Reach) []const type {
    @setEvalBranchQuota(declarations_max);
    comptime var queue: []const type = roots;
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        inline for (comptime crossed(queue[index], reach)) |member| {
            inline for (comptime leaves(member.type)) |Leaf| {
                if (comptime walkable(Leaf) and !contains(&sealed, Leaf) and !contains(queue, Leaf))
                    queue = queue ++ &[_]type{Leaf};
            }
        }
    }
    return queue;
}

fn holdsMemory(comptime T: type) bool {
    comptime var queue: []const type = &.{T};
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        switch (@typeInfo(queue[index])) {
            .pointer => |info| {
                if (!info.attrs.@"const" or @typeInfo(info.child) == .@"opaque") return true;
            },
            .optional => |info| queue = queue ++ &[_]type{info.child},
            .array => |info| if (info.len != 0) {
                queue = queue ++ &[_]type{info.child};
            },
            .error_union => |info| queue = queue ++ &[_]type{info.payload},
            .@"struct" => |info| queue = queue ++ info.field_types,
            .@"union" => |info| queue = queue ++ info.field_types,
            else => {},
        }
    }
    return false;
}

fn tenured(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasField(T, "tenure") and @FieldType(T, "tenure") == tenure.Tenure,
        else => false,
    };
}

fn kosmosOwned(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"opaque" => sealedStorage(T),
        else => tenured(T),
    };
}

fn returns(comptime Issuer: type, comptime Issued: type) bool {
    inline for (comptime declNames(Issuer)) |name| {
        const Function = @TypeOf(@field(Issuer, name));
        if (@typeInfo(Function) != .@"fn" or comptime generic(Function)) continue;
        const Result = @typeInfo(Function).@"fn".return_type.?;
        if (comptime contains(leaves(Result), Issued)) return true;
    }
    return false;
}

fn discharged(comptime T: type) bool {
    inline for (comptime declNames(T)) |name| {
        const Function = @TypeOf(@field(T, name));
        if (@typeInfo(Function) != .@"fn" or comptime generic(Function)) continue;
        const parameters = @typeInfo(Function).@"fn".param_types;
        inline for (parameters[@min(1, parameters.len)..]) |Parameter| {
            const info = @typeInfo(Parameter.?);
            if (info != .pointer or info.pointer.size != .one) continue;
            const Holder = info.pointer.child;
            if (Holder == T or !walkable(Holder)) continue;
            if (comptime (holdsMemory(Holder) or tenured(Holder)) and returns(Holder, T))
                return true;
        }
    }
    return false;
}

fn handled(comptime Handle: type) bool {
    inline for (comptime declNames(Handle)) |name| {
        const Function = @TypeOf(@field(Handle, name));
        if (@typeInfo(Function) != .@"fn") continue;
        const parameters = @typeInfo(Function).@"fn".param_types;
        if (parameters.len == 0) continue;
        const Receiver = parameters[0] orelse return true;
        if (Receiver == *Handle or Receiver == *const Handle) return true;
    }
    return false;
}

fn code(comptime text: []const u8) []const u8 {
    @setEvalBranchQuota(declarations_max);
    var blank: [text.len]u8 = text[0..text.len].*;
    var index: usize = 0;
    while (index < text.len) : (index += 1) switch (text[index]) {
        '"', '\'' => |quote| {
            index += 1;
            while (text[index] != quote) : (index += 1) {
                if (text[index] == '\\') {
                    blank[index] = ' ';
                    index += 1;
                }
                blank[index] = ' ';
            }
        },
        '/', '\\' => |mark| if (text[index + 1] == mark) {
            while (text[index] != '\n') : (index += 1) blank[index] = ' ';
        },
        else => {},
    };
    const blanked = blank;
    return &blanked;
}

fn source(comptime Handle: type) []const u8 {
    const name = @typeName(Handle)[kosmos_prefix.len..];
    const split = std.mem.lastIndexOfScalar(u8, name, '.').?;
    comptime var path: []const u8 = "../";
    inline for (name[0..split]) |byte| path = path ++ &[_]u8{if (byte == '.') '/' else byte};
    return code(@embedFile(path ++ ".zig"));
}

fn handleName(comptime Handle: type) []const u8 {
    const name = @typeName(Handle);
    return name[std.mem.lastIndexOfScalar(u8, name, '.').? + 1 ..];
}

fn body(comptime Handle: type) []const u8 {
    @setEvalBranchQuota(declarations_max);
    const text = source(Handle);
    const opening = "pub const " ++ handleName(Handle) ++ " = opaque {";
    const found = std.mem.indexOf(u8, text, opening) orelse
        @compileError(@typeName(Handle) ++ " is not declared at the top of its file");
    const start = found + opening.len;
    var depth: usize = 1;
    var index: usize = start;
    while (depth != 0) : (index += 1) switch (text[index]) {
        '{' => depth += 1,
        '}' => depth -= 1,
        else => {},
    };
    return text[start .. index - 1];
}

const casts = [_][]const u8{ "@ptrCast", "@ptrFromInt" };
const wrappers = [_][]const u8{ "@alignCast", "@constCast", "@volatileCast", "@ptrCast" };
const spaces = " \t\r\n";

fn identifierByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn mentions(comptime destination: []const u8, comptime name: []const u8) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, destination, start, name)) |at| : (start = at + 1) {
        const end = at + name.len;
        if ((at == 0 or !identifierByte(destination[at - 1])) and
            (end == destination.len or !identifierByte(destination[end]))) return true;
    }
    return false;
}

fn writtenType(comptime text: []const u8) ?[]const u8 {
    const destination = std.mem.trim(u8, text, spaces);
    if (destination.len == 0 or std.mem.indexOfAny(u8, destination, ",@=;") != null) return null;
    return destination;
}

fn declaredType(comptime statement: []const u8) ?[]const u8 {
    const declaration = for ([_][]const u8{ "const ", "var " }) |keyword| {
        if (std.mem.startsWith(u8, statement, keyword)) break statement[keyword.len..];
    } else return null;
    const colon = std.mem.indexOfScalar(u8, declaration, ':') orelse return null;
    const name = std.mem.trim(u8, declaration[0..colon], spaces);
    if (name.len == 0) return null;
    for (name) |byte| if (!identifierByte(byte)) return null;
    return writtenType(declaration[colon + 1 ..]);
}

fn castDestination(comptime before: []const u8) ?[]const u8 {
    var rest = std.mem.trimEnd(u8, before, spaces);
    unwrap: while (std.mem.endsWith(u8, rest, "(")) {
        const callee = std.mem.trimEnd(u8, rest[0 .. rest.len - 1], spaces);
        for (wrappers) |wrapper| if (std.mem.endsWith(u8, callee, wrapper)) {
            rest = std.mem.trimEnd(u8, callee[0 .. callee.len - wrapper.len], spaces);
            continue :unwrap;
        };
        return null;
    }
    if (std.mem.endsWith(u8, rest, ",")) {
        const open = std.mem.lastIndexOf(u8, rest, "@as(") orelse return null;
        return writtenType(rest[open + "@as(".len .. rest.len - 1]);
    }
    if (!std.mem.endsWith(u8, rest, "=")) return null;
    const head = rest[0 .. rest.len - 1];
    const start = if (std.mem.lastIndexOfAny(u8, head, ";{}")) |end| end + 1 else 0;
    return declaredType(std.mem.trim(u8, head[start..], spaces));
}

fn castsAvoid(comptime text: []const u8, comptime name: []const u8) bool {
    @setEvalBranchQuota(declarations_max);
    for (casts) |cast| {
        var start: usize = 0;
        while (std.mem.indexOfPos(u8, text, start, cast)) |at| : (start = at + cast.len) {
            const written = castDestination(text[0..at]) orelse return false;
            if (mentions(written, name)) return false;
        }
    }
    return true;
}

fn sealedStorage(comptime Handle: type) bool {
    if (!@hasDecl(Handle, "Storage")) return false;
    const Storage = @field(Handle, "Storage");
    if (@TypeOf(Storage) != type or !tenured(Storage)) return false;
    for (casts) |cast| if (std.mem.indexOf(u8, body(Handle), cast) != null) return false;
    return castsAvoid(source(Handle), handleName(Handle));
}

fn custodial(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => holdsMemory(T) or tenured(T) or discharged(T),
        .@"opaque" => handled(T),
        else => false,
    };
}

fn held(comptime Self: type, comptime roots: []const type) []const type {
    comptime var queue: []const type = roots;
    comptime var found: []const type = &.{};
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        const Current = queue[index];
        if (Current != Self and kosmos(Current)) {
            if (!contains(found, Current)) found = found ++ &[_]type{Current};
            continue;
        }
        const next: []const type = switch (@typeInfo(Current)) {
            .pointer => |info| if (info.attrs.@"const" and @typeInfo(info.child) != .@"opaque")
                &.{}
            else switch (@typeInfo(info.child)) {
                .pointer, .optional => &.{info.child},
                else => if (kosmos(info.child)) &.{info.child} else &.{},
            },
            .optional => |info| &.{info.child},
            .array => |info| if (info.len == 0) &.{} else &.{info.child},
            .error_union => |info| &.{info.payload},
            .@"struct" => |info| info.field_types,
            .@"union" => |info| info.field_types,
            else => &.{},
        };
        inline for (next) |Next| if (!contains(queue, Next)) {
            queue = queue ++ &[_]type{Next};
        };
    }
    return found;
}

fn plain(comptime T: type) bool {
    return @typeInfo(T) != .@"opaque" and !custodial(T);
}

const Kind = enum { result, borrowed, host_allocator, host };
const Category = enum { kosmos_owned, result, borrowed, host_allocator, host, outside };
const Listed = struct { owner: []const u8, kind: Kind };

const classified = [_]Listed{
    .{ .owner = "src.boundary.host.Host", .kind = .host },
    .{ .owner = "src.semantic.session.Prepared", .kind = .result },
    .{ .owner = "src.interpreter_v2.resident.Publication", .kind = .result },
    .{ .owner = "src.interpreter_v2.resident.Published", .kind = .result },
    .{ .owner = "src.interpreter_v2.resident.RuntimeObservation", .kind = .result },
    .{ .owner = "src.interpreter_v2.resident.Checkpoint", .kind = .result },
    .{ .owner = "src.interpreter_v2.resident.CapsuleReceipt", .kind = .result },
    .{ .owner = "src.interpreter_v2.invocation.Outcome", .kind = .result },
    .{ .owner = "src.interpreter_v2.invocation.Finished", .kind = .result },
    .{ .owner = "src.base.session.Pending", .kind = .result },
    .{ .owner = "src.semantic.driver.Pump", .kind = .result },
    .{ .owner = "src.semantic.experiment.Pump", .kind = .result },
    .{ .owner = "src.semantic.experiment.Segment", .kind = .result },
    .{ .owner = "src.semantic.capsule.OuterInspection", .kind = .result },
    .{ .owner = "src.semantic.views.Detailed", .kind = .result },
    .{ .owner = "src.semantic.source_references.Owned", .kind = .result },
    .{ .owner = "src.semantic.results.Owned(", .kind = .result },
    .{ .owner = "src.interpreter_v2.resident.Destination", .kind = .borrowed },
    .{ .owner = "src.interpreter_v2.resident.Publish", .kind = .borrowed },
    .{ .owner = "src.semantic.capsule.Verifier", .kind = .borrowed },
    .{ .owner = "src.semantic.capsule.SwitchOwner", .kind = .borrowed },
    .{ .owner = "src.semantic.compiler.Options", .kind = .borrowed },
    .{ .owner = "src.semantic.recovery_compiler.Options", .kind = .borrowed },
    .{ .owner = "src.semantic.author.Author", .kind = .borrowed },
    .{ .owner = "src.interpreter_v2.allocation_budget.Budget", .kind = .host_allocator },
    .{ .owner = "src.interpreter_v2.arena.Arena", .kind = .host_allocator },
    .{ .owner = "src.interpreter_v2.arena.Arena.Block", .kind = .host_allocator },
};

fn listing(comptime list: []const Listed, comptime T: type) ?usize {
    const name = @typeName(T);
    inline for (list, 0..) |entry, position| {
        const generic_owner = comptime std.mem.endsWith(u8, entry.owner, "(");
        if (comptime if (generic_owner)
            std.mem.startsWith(u8, name, entry.owner)
        else
            std.mem.eql(u8, name, entry.owner)) return position;
    }
    return null;
}

fn listedAs(comptime list: []const Listed, comptime T: type, comptime kind: Kind) bool {
    const position = comptime listing(list, T) orelse return false;
    return list[position].kind == kind;
}

fn receives(comptime Parameter: type, comptime T: type) bool {
    return Parameter == T or Parameter == *T or Parameter == *const T;
}

fn takesOnlyResults(comptime list: []const Listed, comptime T: type) bool {
    inline for (comptime declNames(T)) |name| {
        const Function = @TypeOf(@field(T, name));
        if (@typeInfo(Function) != .@"fn") continue;
        inline for (@typeInfo(Function).@"fn".param_types, 0..) |Parameter, position| {
            const Taken = Parameter orelse continue;
            if (position == 0 and receives(Taken, T)) continue;
            inline for (comptime held(T, &.{Taken})) |Part|
                if (!plain(Part) and !listedAs(list, Part, .result)) return false;
        }
    }
    return true;
}

fn keepsKosmosWhole(comptime list: []const Listed, comptime T: type) bool {
    inline for (comptime held(T, &.{T})) |Part| {
        if (!kosmosOwned(Part) and !plain(Part) and !listedAs(list, Part, .result)) return false;
    }
    return true;
}

fn mutated(comptime T: type) bool {
    inline for (comptime declNames(T)) |name| {
        const Function = @TypeOf(@field(T, name));
        if (@typeInfo(Function) != .@"fn") continue;
        const parameters = @typeInfo(Function).@"fn".param_types;
        if (parameters.len != 0 and parameters[0] == *T) return true;
    }
    return false;
}

fn holdsOnlyHost(comptime T: type) bool {
    inline for (comptime held(T, &.{T})) |Part| if (!plain(Part)) return false;
    return true;
}

fn allocates(comptime T: type) bool {
    if (!@hasDecl(T, "allocator")) return false;
    return @TypeOf(@field(T, "allocator")) == fn (*T) std.mem.Allocator;
}

fn allocatorPart(
    comptime list: []const Listed,
    comptime reached: []const type,
    comptime T: type,
) bool {
    if (allocates(T)) return true;
    inline for (reached) |Allocator| {
        if (allocates(Allocator) and listedAs(list, Allocator, .host_allocator) and
            contains(held(Allocator, &.{Allocator}), T)) return true;
    }
    return false;
}

fn allocatorShape(
    comptime list: []const Listed,
    comptime reached: []const type,
    comptime T: type,
) bool {
    inline for (comptime held(T, &.{T})) |Part|
        if (!plain(Part) and !listedAs(list, Part, .host_allocator)) return false;
    return allocatorPart(list, reached, T);
}

fn satisfies(
    comptime list: []const Listed,
    comptime reached: []const type,
    comptime T: type,
    comptime kind: Kind,
) bool {
    return switch (kind) {
        .result => keepsKosmosWhole(list, T) and takesOnlyResults(list, T),
        .borrowed => holdsOnlyHost(T) and !mutated(T),
        .host_allocator => allocatorShape(list, reached, T),
        .host => createdAndDestroyed(T),
    };
}

fn createdAndDestroyed(comptime T: type) bool {
    if (@typeInfo(T) != .@"opaque" or !@hasDecl(T, "create") or !@hasDecl(T, "destroy"))
        return false;
    const created = @typeInfo(@TypeOf(T.create)).@"fn".return_type.?;
    const Created = switch (@typeInfo(created)) {
        .error_union => |info| info.payload,
        else => created,
    };
    return Created == *T and @TypeOf(T.destroy) == fn (*T) void;
}

const Names = []const []const u8;
const Inventory = struct {
    categories: std.enums.EnumArray(Category, Names),
    untenured: Names,
    failing: Names,
    misplaced: Names,
    unreached: Names,

    fn of(self: Inventory, category: Category) Names {
        return self.categories.get(category);
    }
};

fn inventory(comptime roots: []const type, comptime list: []const Listed) Inventory {
    comptime var found: Inventory = .{
        .categories = .initFill(&.{}),
        .untenured = &.{},
        .failing = &.{},
        .misplaced = &.{},
        .unreached = &.{},
    };
    comptime var seen: [list.len]bool = @splat(false);
    const surface = comptime contract(roots);
    const reached = comptime reachable(roots);
    inline for (reached) |T| if (comptime custodial(T)) {
        const name = &[_][]const u8{@typeName(T)};
        const position = comptime listing(list, T);
        if (position) |index| seen[index] = true;
        const category: ?Category = comptime if (kosmosOwned(T))
            .kosmos_owned
        else if (!contains(surface, T))
            .outside
        else
            null;
        if (category) |settled| {
            if (position != null) found.misplaced = found.misplaced ++ name;
            found.categories.set(settled, found.categories.get(settled) ++ name);
        } else if (position) |index| {
            const kind = list[index].kind;
            if (comptime satisfies(list, reached, T, kind)) {
                const settled = @field(Category, @tagName(kind));
                found.categories.set(settled, found.categories.get(settled) ++ name);
            } else found.failing = found.failing ++ name;
        } else found.untenured = found.untenured ++ name;
    };
    inline for (list, seen) |entry, reached_entry| if (!reached_entry) {
        found.unreached = found.unreached ++ &[_][]const u8{entry.owner};
    };
    return found;
}

const public_roots = [_]type{ @import("../root.zig"), @import("../recovery_root.zig") };

fn reportInventory(found: Inventory) void {
    for (found.untenured) |name| std.debug.print("{s} holds Kosmos custody untenured\n", .{name});
    for (found.failing) |name| std.debug.print("{s} fails its listed category\n", .{name});
    for (found.misplaced) |name| std.debug.print("{s} is listed but owned or outside\n", .{name});
    for (found.unreached) |name| std.debug.print("{s} is listed but unreachable\n", .{name});
}

test "every public custody holder falls in exactly one category by its predicate" {
    const found = comptime inventory(&public_roots, &classified);
    reportInventory(found);
    try std.testing.expectEqual(0, found.untenured.len);
    try std.testing.expectEqual(0, found.failing.len);
    try std.testing.expectEqual(0, found.misplaced.len);
    try std.testing.expectEqual(0, found.unreached.len);
}

const host_surface = [_][]const u8{
    "package_version", "internal",            "Host",
    "Prepared",        "Resident",            "RuntimeArtifact",
    "Realization",     "default_realization", "Statistics",
    "Control",         "Drive",               "Publish",
    "Destination",     "CheckpointMode",      "Publication",
    "Published",       "Checkpoint",          "CapsuleReceipt",
    "Ticket",          "RuntimeObservation",  "Pump",
    "Capsule",         "Digest",
};

test "the public roots export the host surface and reach no engine" {
    var beyond: usize = 0;
    inline for (public_roots) |root| {
        const names: []const []const u8 = @typeInfo(root).@"struct".decl_names;
        for (names) |name| {
            for (host_surface) |allowed| {
                if (std.mem.eql(u8, name, allowed)) break;
            } else {
                std.debug.print("{s} is exported beyond the host surface\n", .{name});
                beyond += 1;
            }
        }
        try std.testing.expectEqual(host_surface.len, names.len);
    }
    try std.testing.expectEqual(0, beyond);
    const found = comptime reachable(&public_roots);
    const engines = [_]type{
        @import("../interpreter_v2/execution.zig").Execution,
        @import("../direct/session.zig").Session,
        @import("../direct/lockstep.zig").Lockstep,
    };
    var reached: usize = 0;
    inline for (engines) |Engine| if (comptime contains(found, Engine)) {
        std.debug.print("{s} is reachable from a public root\n", .{@typeName(Engine)});
        reached += 1;
    };
    try std.testing.expectEqual(0, reached);
    const surface = comptime contract(&public_roots);
    const internal = [_]type{ @import("../base/session.zig").Session, preparation.Core };
    var exposed: usize = 0;
    inline for (internal) |Internal| if (comptime contains(surface, Internal)) {
        std.debug.print("{s} is reachable through the host contract\n", .{@typeName(Internal)});
        exposed += 1;
    };
    try std.testing.expectEqual(0, exposed);
}

const fixture = @import("custody_fixture.zig");

fn fixtureEntry(comptime name: []const u8, comptime kind: Kind) Listed {
    return .{ .owner = "src.semantic.custody_fixture." ++ name, .kind = kind };
}

const fixture_listed = [_]Listed{
    fixtureEntry("Result", .result),
    fixtureEntry("Composed", .result),
    fixtureEntry("Plain", .result),
    fixtureEntry("Releasing", .result),
    fixtureEntry("Parted", .result),
    fixtureEntry("Options", .borrowed),
    fixtureEntry("Lent", .borrowed),
    fixtureEntry("Pool", .host_allocator),
    fixtureEntry("Pool.Block", .host_allocator),
};

fn expectNames(comptime expected: []const type, found: Names) !void {
    errdefer for (found) |name| std.debug.print("found {s}\n", .{name});
    try std.testing.expectEqual(expected.len, found.len);
    inline for (expected) |T| {
        for (found) |name| {
            if (std.mem.eql(u8, name, @typeName(T))) break;
        } else {
            std.debug.print("{s} is not classified as expected\n", .{@typeName(T)});
            return error.TestExpectedEqual;
        }
    }
}

test "the custody rule classifies every holder by predicate and refuses each misfit" {
    const found = comptime inventory(&.{fixture}, &fixture_listed);
    try expectNames(&.{
        fixture.Holder,
        fixture.Sealed,
        fixture.Sealed.Storage,
        fixture.Forged.Storage,
        fixture.Minted.Storage,
        fixture.Addressed.Storage,
    }, found.of(.kosmos_owned));
    try expectNames(&.{ fixture.Result, fixture.Composed, fixture.Plain }, found.of(.result));
    try expectNames(&.{fixture.Options}, found.of(.borrowed));
    try expectNames(&.{ fixture.Pool, fixture.Pool.Block }, found.of(.host_allocator));
    try expectNames(&.{@FieldType(fixture.Holder, "journal")}, found.of(.outside));
    try expectNames(&.{
        fixture.Transaction,
        fixture.Lease,
        fixture.Receipt,
        fixture.Forged,
        fixture.Minted,
        fixture.Addressed,
        fixture.Closable,
        fixture.Viewed,
        fixture.Released,
        preparation.Core,
    }, found.untenured);
    try expectNames(&.{ fixture.Releasing, fixture.Parted, fixture.Lent }, found.failing);
    try std.testing.expectEqual(0, found.misplaced.len);
    try std.testing.expectEqual(0, found.unreached.len);
    const misfits = comptime inventory(&.{fixture}, &.{
        fixtureEntry("Holder", .result),
        fixtureEntry("Journal", .borrowed),
        fixtureEntry("Absent", .host_allocator),
    });
    try expectNames(&.{ fixture.Holder, @FieldType(fixture.Holder, "journal") }, misfits.misplaced);
    try std.testing.expectEqual(1, misfits.unreached.len);
    try std.testing.expect(comptime !kosmosOwned(receipts.Checkpoint));
    try std.testing.expect(comptime !kosmosOwned(receipts.CapsuleReceipt));
    const transactions = [_]type{
        @import("session.zig").Session.Transaction,
        @import("driver.zig").Driver.Transaction,
        @import("../base/session.zig").Session.Transaction,
        @import("../interpreter_v2/execution.zig").Execution.Transaction,
        @import("../direct/lockstep.zig").Lockstep.Transaction,
        @import("../direct/session.zig").Session.Transaction,
        preparation.Prepared,
    };
    inline for (transactions) |T| try std.testing.expect(comptime kosmosOwned(T));
}

test "a sealed handle's file casts only to written destinations not naming it" {
    try std.testing.expect(comptime castsAvoid("const s: *State = @ptrCast(&self.b);", "H"));
    try std.testing.expect(comptime castsAvoid("f(@as(*S, @alignCast(@ptrCast(p))));", "H"));
    const refused = [_][]const u8{
        "return @ptrCast(storage);",
        "h = @ptrCast(storage);",
        "const h: *H = @ptrCast(storage);",
        "const s: *H.Storage = @ptrCast(@alignCast(handle));",
        "const h: *H = @ptrFromInt(location);",
        "f(@as(*S, s), @ptrCast(storage));",
        "const h: *@TypeOf(handle.*) = @ptrCast(storage);",
    };
    inline for (refused) |text| try std.testing.expect(comptime !castsAvoid(text, "H"));
}

test "every engine transaction settles only on the issuer that began it" {
    const issuers = [_]type{
        @import("session.zig").Session,
        @import("driver.zig").Driver,
        @import("../base/session.zig").Session,
        @import("../interpreter_v2/execution.zig").Execution,
        @import("../direct/lockstep.zig").Lockstep,
        @import("../direct/session.zig").Session,
    };
    inline for (issuers) |Issuer| {
        const Transaction = Issuer.Transaction;
        try std.testing.expect(@FieldType(Transaction, "issuer") == *Issuer);
        try std.testing.expect(@FieldType(Transaction, "issuer_identity") == tenure.Identity);
        try std.testing.expect(@typeInfo(@TypeOf(Issuer.begin)).@"fn".param_types[0] == *Issuer);
        inline for (.{ Transaction.commit, Transaction.rollback }) |settle| {
            const parameters = @typeInfo(@TypeOf(settle)).@"fn".param_types;
            try std.testing.expectEqual(1, parameters.len);
            try std.testing.expect(parameters[0] == *Transaction);
        }
    }
}

const Fixture = struct {
    pub const Holder = struct { runtime: artifact.Admitted };
    pub const Pointed = struct { core: *artifact.Core };
    pub const Optional = struct { core: ?*const artifact.Core };
    pub const Sliced = struct { cores: []const ?*artifact.Core };
    pub const Choice = union(enum) { label: *const artifact.Admitted, none };
    pub const Callback = struct { read: *const fn (*artifact.Core) void };
    pub const Nested = struct { inner: [2]Pointed };
    pub const Hidden = opaque {
        pub fn core(_: *Hidden) *artifact.Core {
            unreachable;
        }
    };
    pub const constant: ?trusted.View = null;
    pub fn viewed() trusted.View {
        unreachable;
    }
    pub fn failing() error{InvalidState}!artifact.Admitted {
        return error.InvalidState;
    }
    pub fn direct(_: *const artifact.Admitted) void {}
    pub fn generic(_: anytype) void {}
    pub fn handled(_: *const trusted.Artifact) trusted.Error!artifact.Digest {
        return error.InvalidState;
    }
};

test "the exposure rule finds every form that reaches a sealed artifact type" {
    const found = comptime exposures(&.{Fixture}, &.{});
    const expected = [_][]const u8{
        "constant", "viewed", "failing", "direct", "generic", "runtime",
        "core",     "core",   "cores",   "label",  "read",    "core",
    };
    errdefer report(found);
    try std.testing.expectEqual(expected.len, found.len);
    for (expected, found) |name, entry| try std.testing.expectEqualStrings(name, entry.member);
}

test "an artifact handle reads identity, bundle and program from the executing core" {
    const bytes = @import("packaged_runtime").bytes;
    var runtime = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer runtime.deinit();
    var copy = try runtime.clone();
    defer copy.deinit();
    try std.testing.expectEqual(runtime.sealed, copy.sealed);
    try std.testing.expectEqualSlices(u8, &artifact.digest(bytes), &try runtime.identity());
    try std.testing.expectEqual(bytes.len, try runtime.encodedLength());
    const borrowed = (try trusted.view(&runtime)).borrow();
    try std.testing.expectEqual(try runtime.program(), borrowed.program);
    try std.testing.expectEqual(try runtime.identity(), borrowed.identity);
    const encoded = try runtime.encode(a);
    defer a.free(encoded);
    try std.testing.expectEqualSlices(u8, bytes, encoded);
    try std.testing.expectError(
        error.ArtifactIdentityMismatch,
        trusted.Artifact.init(a, bytes, @splat(0)),
    );
}

fn refusesEveryAccessor(handle: *const trusted.Artifact) !usize {
    var checked: usize = 0;
    inline for (comptime declNames(trusted.Artifact)) |name| {
        const value = @field(trusted.Artifact, name);
        if (@TypeOf(value) == type) continue;
        const parameters = @typeInfo(@TypeOf(value)).@"fn".param_types;
        if (parameters.len == 0 or parameters[0] != *const trusted.Artifact) continue;
        const result = if (comptime parameters.len == 1) value(handle) else value(handle, a);
        try std.testing.expectError(error.InvalidState, result);
        checked += 1;
    }
    return checked;
}

test "a released or null artifact handle refuses every accessor with InvalidState" {
    const bytes = @import("packaged_runtime").bytes;
    var released = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    released.deinit();
    released.deinit();
    try std.testing.expectEqual(12, try refusesEveryAccessor(&released));
    const absent: trusted.Artifact = .{ .sealed = null, .tenure = .issue() };
    try std.testing.expectEqual(12, try refusesEveryAccessor(&absent));
    try std.testing.expectError(error.InvalidState, trusted.view(&absent));
}

test "every listed generic entry point remains public, generic and reachable" {
    const found = comptime reachable(&public_roots);
    var unreached: usize = 0;
    inline for (listed_generic) |entry| {
        const Function = @TypeOf(@field(entry.owner, entry.function));
        comptime var unresolved = false;
        inline for (@typeInfo(Function).@"fn".param_types) |Parameter| {
            if (Parameter == null) unresolved = true;
        }
        try std.testing.expect(unresolved);
        if (comptime !contains(found, entry.owner)) {
            std.debug.print("{s}.{s} is listed but unreachable\n", .{
                @typeName(entry.owner),
                entry.function,
            });
            unreached += 1;
        }
    }
    try std.testing.expectEqual(0, unreached);
}

const values = @import("../boundary/values.zig");

fn contractPolicy(comptime Root: type) values.Policy {
    return .{ .host = Root.Host, .lent = &.{ Root.Capsule.Verifier, Root.Capsule.SwitchOwner } };
}

test "the host contract passes no pointer to Kosmos state but the Host" {
    const objects = [_]type{
        @import("session.zig").Session,
        @import("session.zig").Prepared,
        receipts.Resident,
        trusted.Artifact,
        @import("../interpreter_v2/execution.zig").Execution,
    };
    inline for (public_roots) |root| {
        const policy = comptime contractPolicy(root);
        comptime values.require(root, policy);
        const found = comptime values.walk(root, policy);
        try std.testing.expect(comptime contains(found.visited, root.Host));
        try std.testing.expect(comptime contains(found.visited, root.Checkpoint));
        try std.testing.expect(comptime contains(found.visited, root.Publication));
        try std.testing.expect(comptime !contains(found.visited, root.internal.Session));
        inline for (objects) |Object| {
            try std.testing.expect(comptime !contains(found.visited, Object));
        }
    }
}

const BoundaryFixture = struct {
    pub const Host = opaque {
        pub fn create() *Host {
            unreachable;
        }
        pub fn read(_: *Host, _: Lent, _: []const u8) Receipt {
            unreachable;
        }
    };
    const Identity = struct {
        allocator: std.mem.Allocator,
        references: std.atomic.Value(usize),
    };
    pub const Receipt = struct { state: []u8, issuer: *const Identity };
    pub const Lent = struct {
        context: *anyopaque,
        claim: *const fn (*anyopaque, Receipt) void,
    };
    pub const Hidden = struct { sealed: ?*anyopaque };
    pub const Called = struct { callback: *const fn () void };
    pub fn generic(_: anytype) void {}
    pub const internal = struct {
        pub const Leaked = struct { issuer: *Identity };
    };
};

test "the boundary walk names every pointer to state outside the Host and lent callbacks" {
    const found = comptime values.walk(BoundaryFixture, .{
        .host = BoundaryFixture.Host,
        .lent = &.{BoundaryFixture.Lent},
    });
    const expected = [_]struct { []const u8, values.Reason }{
        .{ "Receipt.issuer", .state_pointer },
        .{ "Hidden.sealed.?", .hidden_pointer },
        .{ "Called.callback", .function_pointer },
        .{ "generic", .generic_function },
    };
    errdefer for (found.crossings) |crossing| std.debug.print("{s} {s}\n", .{
        crossing.path,
        @tagName(crossing.reason),
    });
    try std.testing.expectEqual(expected.len, found.crossings.len);
    for (expected) |entry| {
        for (found.crossings) |crossing| {
            const at = std.mem.endsWith(u8, crossing.path, entry[0]);
            if (at and crossing.reason == entry[1]) break;
        } else return error.TestExpectedCrossing;
    }
}
