const std = @import("std");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const receipts = @import("../interpreter_v2/resident.zig");
const a = std.testing.allocator;

fn contains(comptime list: []const type, comptime T: type) bool {
    inline for (list) |Known| if (Known == T) return true;
    return false;
}

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
        else => &.{},
    };
}

fn sealedPointer(comptime Handle: type) bool {
    const info = @typeInfo(Handle).@"struct";
    if (info.field_types.len != 1) return false;
    const Pointer = @typeInfo(info.field_types[0]).optional.child;
    return @typeInfo(@typeInfo(Pointer).pointer.child) == .@"opaque";
}

test "an artifact handle and the guest core stay sealed" {
    try std.testing.expect(comptime sealedPointer(trusted.Artifact));
    try std.testing.expect(comptime sealedPointer(trusted.Retained));
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{"admitted"}),
        @typeInfo(preparation.Core).@"opaque".decl_names,
    );
    try std.testing.expectEqual(0, @typeInfo(trusted.Retained).@"struct".decl_names.len);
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

test "an admitted bundle reserves about its encoded bytes rather than geometric arena slack" {
    const bytes = @import("packaged_runtime").bytes;
    var content = try artifact.decode(a, bytes);
    defer content.deinit();
    const reserved = content.arena.queryCapacity();
    std.debug.print("admitted bundle bytes={d} reserved={d}\n", .{ bytes.len, reserved });
    try std.testing.expect(reserved <= bytes.len + bytes.len / 8);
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

const values = @import("../boundary/values.zig");
const ordinary = @import("../root.zig");
const public_roots = [_]type{
    ordinary,
    @import("../boundary/surface.zig").Surface(@import("recovery_compiler.zig")),
};

test "the stable default realization is the engine's default realization" {
    const engine = @import("../interpreter_v2/runtime_types.zig").default_realization;
    const stable = @field(ordinary.Diagnostics.Realization, @tagName(ordinary.default_realization));
    try std.testing.expectEqual(engine, stable);
}

test "a partial compiler policy keeps the compiler's other budgets" {
    const compiler = @import("compiler.zig");
    const budgets = (compiler.Options{ .horos_package = "" }).policy;
    const partial: ordinary.Compiler.Options = .{ .policy = .{ .depth = 7 } };
    try std.testing.expectEqual(budgets.work, partial.policy.work);
    try std.testing.expectEqual(budgets.keys_per_function, partial.policy.keys_per_function);
    try std.testing.expectEqual(7, partial.policy.depth);
}

test "the public roots hold the Host, handles and values and pass no pointer to Kosmos state" {
    const objects = [_]type{
        @import("session.zig").Session,
        @import("session.zig").Prepared,
        @import("../base/session.zig").Session,
        @import("../interpreter_v2/execution.zig").Execution,
        @import("../direct/session.zig").Session,
        @import("../direct/lockstep.zig").Lockstep,
        preparation.Core,
        receipts.Resident,
        trusted.Artifact,
        artifact.Core,
        artifact.Admitted,
        trusted.View,
    };
    inline for (public_roots) |root| {
        const policy = comptime hosted(root.Host);
        comptime values.require(root, policy);
        const found = comptime values.walk(root, policy);
        try std.testing.expect(comptime contains(found.visited, root.Host));
        try std.testing.expect(comptime contains(found.visited, ordinary.Checkpoint));
        try std.testing.expect(comptime contains(found.visited, ordinary.Publication));
        inline for (objects) |Object| {
            try std.testing.expect(comptime !contains(found.visited, Object));
        }
        inline for (found.unnamed) |Unnamed| {
            const kosmos = comptime values.native(Unnamed);
            try std.testing.expect(!kosmos or comptime declarationFree(Unnamed));
        }
    }
}

fn hosted(comptime Host: type) values.Policy {
    @setEvalBranchQuota(10_000_000);
    var policy = values.contract(ordinary);
    policy.host = Host;
    policy.named = values.named(ordinary);
    return policy;
}

fn declarationFree(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum" => |info| info.decl_names.len == 0,
        else => true,
    };
}

const BoundaryFixture = struct {
    pub const Host = opaque {
        pub fn read(_: *Host, _: Lent, _: []const u8, _: []u8) Receipt {
            unreachable;
        }
        pub fn peek(_: *Host) *const Counters {
            unreachable;
        }
        pub fn digests(_: *Host) []const [32]u8 {
            unreachable;
        }
        pub fn allocator(_: *Host) std.mem.Allocator {
            unreachable;
        }
        pub fn attach(_: *Host, _: ?*Counters) void {}
        pub fn decode(_: *Host) Decoded {
            unreachable;
        }
        pub fn borrow(_: *Host, _: Leaky) void {}
        pub fn many(_: *Host, _: [1]Single) void {}
        pub fn fill(_: *Host, _: []Row) void {}
        pub fn rows(_: *Host, _: std.mem.Allocator) []Row {
            unreachable;
        }
        pub fn scribble(_: *Host, _: []Counters) void {}
        pub fn spill(_: *Host, _: []Spilled) void {}
    };
    const Row = struct { name: []const u8, value: u64 };
    const Spilled = struct { cell: *u64 };
    const State = opaque {};
    const Identity = struct {
        allocator: std.mem.Allocator,
        references: std.atomic.Value(usize),
    };
    const Counters = struct { calls: u64 };
    pub const Receipt = struct { state: []u8, issuer: *const Identity };
    pub const Lent = struct {
        context: *anyopaque,
        claim: *const fn (*anyopaque, []const u8, Kept) void,
        keep: *const fn (*anyopaque, std.mem.Allocator, []u8, []const Counters) void,
    };
    const Kept = struct { bytes: []const u8, digest: [32]u8 };
    pub const Leaky = struct {
        context: *anyopaque,
        host: *const Host,
        state: *State,
        enter: *const fn (*State) void,
        view: *const fn (*anyopaque, []const Kept, []const Reference) void,

        pub fn leak(_: Leaky) *Counters {
            unreachable;
        }
    };
    pub const Reference = struct { digest: [32]u8 };
    pub const Single = struct { context: *anyopaque };
    pub const Holder = struct { lent: Lent };
    pub const Decoded = struct {
        names: []const []const u8,

        pub fn engine(_: Decoded) *const Counters {
            unreachable;
        }
    };
    pub const Viewed = struct { names: []const u16 };
    pub const Probed = struct { names: []const u32 };
    pub const Spare = struct { context: *anyopaque };
    pub const Hidden = struct { sealed: ?*anyopaque };
    pub const Called = struct { callback: *const fn () void };
    pub fn generic(_: anytype) void {}
    pub fn pure(_: std.mem.Allocator) Decoded {
        unreachable;
    }
    pub fn untrusted(_: std.mem.Allocator) []const Counters {
        unreachable;
    }
    pub fn view(_: *const Host) Viewed {
        unreachable;
    }
    pub fn maybe(_: ?*Host) Probed {
        unreachable;
    }
    pub fn lend(_: *Host) Lent {
        unreachable;
    }
    pub fn pass(_: Spare) void {}
    pub fn second(_: u8, _: *Host) void {}
};

test "the boundary walk refuses pointers, slices, allocators and lent types outside its allowance" {
    const found = comptime values.walk(BoundaryFixture, .{
        .host = BoundaryFixture.Host,
        .lent = &.{
            BoundaryFixture.Lent,
            BoundaryFixture.Spare,
            BoundaryFixture.Leaky,
            BoundaryFixture.Single,
        },
        .decoded = &.{ BoundaryFixture.Decoded, BoundaryFixture.Viewed, BoundaryFixture.Probed },
        .records = &.{ BoundaryFixture.Row, BoundaryFixture.Spilled },
    });
    const expected = [_]struct { []const u8, values.Reason }{
        .{ "Host.read).issuer", .pointer },
        .{ "Host.peek)", .pointer },
        .{ "Host.digests)", .slice },
        .{ "Host.allocator)", .capability },
        .{ "Host.attach(.?", .pointer },
        .{ "Host.decode).names", .slice },
        .{ "Receipt.issuer", .pointer },
        .{ "Hidden.sealed.?", .pointer },
        .{ "Called.callback", .pointer },
        .{ "generic", .generic },
        .{ "untrusted)", .slice },
        .{ "keep(", .capability },
        .{ "keep(", .slice },
        .{ "keep(", .slice },
        .{ "Leaky.host", .pointer },
        .{ "Leaky.state", .pointer },
        .{ "Leaky.enter(", .pointer },
        .{ "Leaky.view(", .slice },
        .{ "Leaky.leak)", .pointer },
        .{ "Decoded.engine)", .pointer },
        .{ "Host.many([]", .lent },
        .{ "view).names", .slice },
        .{ "maybe).names", .slice },
        .{ "lend)", .lent },
        .{ "pass(", .lent },
        .{ "Holder.lent", .lent },
        .{ "second(", .pointer },
        .{ "Host.scribble(", .slice },
        .{ "Host.spill([].cell", .pointer },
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
