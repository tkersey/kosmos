const std = @import("std");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const a = std.testing.allocator;

const kosmos_prefix = "src.";
const declarations_max = 200_000_000;

const Acceptance = struct { owner: []const u8, function: []const u8, parameter: usize };
const Generic = struct { owner: type, function: []const u8 };

const session_generic = [_]Generic{
    .{ .owner = @import("../direct/session.zig").Session, .function = "continuation" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "advance" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "finish" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "finishObserved" },
    .{ .owner = @import("../interpreter_v2/invocation.zig"), .function = "finishPublication" },
};

fn unwrap(comptime T: type) type {
    comptime var current = T;
    inline for (0..16) |_| {
        current = switch (@typeInfo(current)) {
            .pointer => |info| info.child,
            .optional => |info| info.child,
            .array => |info| info.child,
            .vector => |info| info.child,
            .error_union => |info| info.payload,
            else => return current,
        };
    }
    @compileError("type nesting exceeds the walker's unwrap depth");
}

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

fn fieldTypes(comptime T: type) []const type {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union" => |info| info.field_types,
        else => &.{},
    };
}

fn reaches(comptime T: type) bool {
    @setEvalBranchQuota(declarations_max);
    comptime var queue: []const type = &.{unwrap(T)};
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        const Current = queue[index];
        if (Current == artifact.Admitted) return true;
        if (!kosmos(Current)) continue;
        inline for (comptime fieldTypes(Current)) |Field| {
            const Next = unwrap(Field);
            if (!comptime contains(queue, Next)) queue = queue ++ &[_]type{Next};
        }
    }
    return false;
}

fn exempt(comptime name: []const u8, comptime position: usize) bool {
    return position == 0 and std.mem.eql(u8, name, "deinit");
}

fn listed(
    comptime generic: []const Generic,
    comptime Owner: type,
    comptime name: []const u8,
) bool {
    inline for (generic) |entry|
        if (entry.owner == Owner and std.mem.eql(u8, entry.function, name)) return true;
    return false;
}

fn acceptances(comptime roots: []const type, comptime generic: []const Generic) []const Acceptance {
    @setEvalBranchQuota(declarations_max);
    comptime var found: []const Acceptance = &.{};
    comptime var queue: []const type = roots;
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        const Owner = queue[index];
        inline for (comptime declNames(Owner)) |name| {
            const value = @field(Owner, name);
            const Value = @TypeOf(value);
            if (Value == type) {
                if (kosmos(value) and !comptime contains(queue, value) and
                    value != artifact.Admitted) queue = queue ++ &[_]type{value};
            } else if (@typeInfo(Value) == .@"fn") {
                inline for (@typeInfo(Value).@"fn".param_types, 0..) |Parameter, position| {
                    const accepted = if (Parameter) |P|
                        reaches(P)
                    else
                        !listed(generic, Owner, name);
                    if (accepted and !exempt(name, position)) found = found ++ &[_]Acceptance{.{
                        .owner = @typeName(Owner),
                        .function = name,
                        .parameter = position,
                    }};
                }
            }
        }
    }
    return found;
}

fn report(found: []const Acceptance) void {
    for (found) |entry| std.debug.print("{s}.{s} parameter {d} accepts an admitted artifact\n", .{
        entry.owner,
        entry.function,
        entry.parameter,
    });
}

test "no public function accepts an admitted artifact from its caller" {
    const roots = [_]type{ @import("../root.zig"), @import("../recovery_root.zig") };
    const found = comptime acceptances(&roots, &session_generic);
    report(found);
    try std.testing.expectEqual(0, found.len);
    try std.testing.expect(@import("../root.zig").RuntimeArtifact == trusted.Artifact);
    try std.testing.expect(@import("../recovery_root.zig").RuntimeArtifact == trusted.Artifact);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"core"}),
        @as([]const []const u8, @typeInfo(trusted.Artifact).@"struct".field_names),
    );
}

const Fixture = struct {
    pub const Holder = struct { runtime: artifact.Admitted };
    pub const Choice = union(enum) { label: *const artifact.Admitted, none };
    pub const Nested = struct {
        pub fn sliced(_: ?*const []const Holder) void {}
    };
    pub const Record = struct {
        runtime: artifact.Admitted,

        pub fn deinit(_: *Record) void {}
        pub fn read(_: *const Record) void {}
    };
    pub fn direct(_: *const artifact.Admitted) void {}
    pub fn optional(_: ?artifact.Admitted) void {}
    pub fn held(_: Holder) void {}
    pub fn chosen(_: Choice) void {}
    pub fn generic(_: anytype) void {}
    pub fn handled(_: *const trusted.Artifact, _: trusted.View) void {}
};

test "the public-signature rule finds every parameter form that reaches an admitted artifact" {
    const found = comptime acceptances(&.{Fixture}, &.{});
    const expected = [_][]const u8{
        "sliced", "read", "direct", "optional", "held", "chosen", "generic",
    };
    errdefer report(found);
    try std.testing.expectEqual(expected.len, found.len);
    for (expected) |name| {
        for (found) |entry| {
            if (std.mem.eql(u8, entry.function, name)) break;
        } else return error.MissedForm;
    }
}

test "an artifact handle reads identity, bundle and program from the executing core" {
    const bytes = @import("packaged_runtime").bytes;
    var runtime = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer runtime.deinit();
    var copy = try runtime.clone();
    defer copy.deinit();
    try std.testing.expectEqual(runtime.core, copy.core);
    try std.testing.expectEqualSlices(u8, &artifact.digest(bytes), &runtime.identity());
    try std.testing.expectEqual(bytes.len, runtime.encodedLength());
    const borrowed = runtime.borrow();
    try std.testing.expectEqual(runtime.core, borrowed.core);
    try std.testing.expectEqual(runtime.program(), borrowed.program);
    const encoded = try runtime.encode(a);
    defer a.free(encoded);
    try std.testing.expectEqualSlices(u8, bytes, encoded);
    try std.testing.expectError(
        error.ArtifactIdentityMismatch,
        trusted.Artifact.init(a, bytes, @splat(0)),
    );
}

test "every listed session-generic entry point remains public and generic" {
    inline for (session_generic) |entry| {
        const Function = @TypeOf(@field(entry.owner, entry.function));
        comptime var generic = false;
        inline for (@typeInfo(Function).@"fn".param_types) |Parameter| {
            if (Parameter == null) generic = true;
        }
        try std.testing.expect(generic);
    }
}
