const std = @import("std");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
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
    if (info.field_types.len != 1) return false;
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
    @setEvalBranchQuota(declarations_max);
    comptime var queue: []const type = roots;
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        inline for (comptime members(queue[index])) |member| {
            inline for (comptime leaves(member.type)) |Leaf| {
                if (comptime walkable(Leaf) and !contains(&sealed, Leaf) and !contains(queue, Leaf))
                    queue = queue ++ &[_]type{Leaf};
            }
        }
    }
    return queue;
}

const public_roots = [_]type{ @import("../root.zig"), @import("../recovery_root.zig") };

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
    const absent: trusted.Artifact = .{ .sealed = null };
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
        @import("../base/session.zig").Session,
        preparation.Core,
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
