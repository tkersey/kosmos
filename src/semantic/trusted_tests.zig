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
    try std.testing.expect(@import("../root.zig").RuntimeArtifact == trusted.Artifact);
    try std.testing.expect(@import("../recovery_root.zig").RuntimeArtifact == trusted.Artifact);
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
    if (T == tenure.Result) return false;
    return switch (@typeInfo(T)) {
        .@"struct" => @hasField(T, "tenure") and (@FieldType(T, "tenure") == tenure.Tenure or
            @FieldType(T, "tenure") == tenure.Result),
        else => false,
    };
}

fn kosmosOwned(comptime T: type) bool {
    return tenured(T) and @FieldType(T, "tenure") == tenure.Tenure;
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

fn yieldsNothing(comptime Result: ?type) bool {
    const Returned = Result orelse return true;
    return switch (@typeInfo(Returned)) {
        .void => true,
        .error_union => |info| info.payload == void,
        else => false,
    };
}

fn releases(comptime Handle: type) bool {
    inline for (comptime declNames(Handle)) |name| {
        const Function = @TypeOf(@field(Handle, name));
        if (@typeInfo(Function) != .@"fn") continue;
        const info = @typeInfo(Function).@"fn";
        if (info.param_types.len == 0) continue;
        const Receiver = info.param_types[0] orelse return true;
        if (Receiver == *Handle) return true;
        if (Receiver == *const Handle and yieldsNothing(info.return_type)) return true;
    }
    return false;
}

fn sealedStorage(comptime Handle: type) bool {
    if (!@hasDecl(Handle, "Storage")) return false;
    const Storage = @field(Handle, "Storage");
    return @TypeOf(Storage) == type and tenured(Storage);
}

fn operable(comptime T: type) bool {
    inline for (comptime declNames(T)) |name|
        if (@typeInfo(@TypeOf(@field(T, name))) == .@"fn") return true;
    return false;
}

const Parts = enum { tenured, kosmos };

fn part(comptime T: type, comptime parts: Parts) bool {
    return switch (parts) {
        .tenured => tenured(T),
        .kosmos => tenured(T) or (walkable(T) and @typeInfo(T) != .@"opaque"),
    };
}

fn plain(comptime T: type) bool {
    return @typeInfo(T) != .@"opaque" and !walkable(T) and !holdsMemory(T);
}

fn holdsBeyond(comptime T: type, comptime parts: Parts) bool {
    comptime var queue: []const type = &.{T};
    comptime var index = 0;
    inline while (index < queue.len) : (index += 1) {
        const Current = queue[index];
        if (index != 0 and part(Current, parts)) continue;
        switch (@typeInfo(Current)) {
            .pointer => |info| {
                if (@typeInfo(info.child) == .@"opaque") return true;
                if (!info.attrs.@"const" and !(parts == .kosmos and plain(info.child)))
                    return true;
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

fn carried(comptime T: type) bool {
    if (discharged(T)) return false;
    if (!holdsBeyond(T, .tenured)) return true;
    return !operable(T) and !holdsBeyond(T, .kosmos);
}

fn custodial(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"union" => holdsMemory(T) or tenured(T) or discharged(T),
        .@"opaque" => releases(T),
        else => false,
    };
}

const Reviewed = struct { owner: []const u8, reason: []const u8 };

const outside_contract = "reachable only through fields, outside the host contract";
const borrowed_input = "a caller-owned input or callback that Kosmos borrows for one call";
const host_allocator = "a host-owned allocator that holds no Kosmos state";

const reviewed = [_]Reviewed{
    .{ .owner = "src.interpreter_v2.store.Store", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.store.Backing", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.activation_frames.Frames", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.activation_slots.Slots(", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.activation_slots.SlotIterator(", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.activation_slots.SlotLayout(", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.custody.Custody", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.frame_layouts.Layouts", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.resident.Identity", .reason = outside_contract },
    .{ .owner = "src.semantic.session.View", .reason = outside_contract },
    .{ .owner = "src.semantic.compiler.SourceDefinition", .reason = outside_contract },
    .{ .owner = "src.interpreter_v2.resident.Destination", .reason = borrowed_input },
    .{ .owner = "src.semantic.capsule.Verifier", .reason = borrowed_input },
    .{ .owner = "src.semantic.capsule.SwitchOwner", .reason = borrowed_input },
    .{ .owner = "src.semantic.compiler.Options", .reason = borrowed_input },
    .{ .owner = "src.semantic.recovery_compiler.Options", .reason = borrowed_input },
    .{ .owner = "src.semantic.author.Author", .reason = borrowed_input },
    .{ .owner = "src.interpreter_v2.allocation_budget.Budget", .reason = host_allocator },
    .{ .owner = "src.interpreter_v2.arena.Arena", .reason = host_allocator },
    .{ .owner = "src.interpreter_v2.arena.Arena.Block", .reason = host_allocator },
};

fn reviewOf(comptime list: []const Reviewed, comptime T: type) ?usize {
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

const Names = []const []const u8;
const Inventory = struct {
    tenured: Names,
    carried: Names,
    unlisted: Names,
    unreached: Names,
    misplaced: Names,
};

fn inventory(comptime roots: []const type, comptime list: []const Reviewed) Inventory {
    comptime var found: Inventory = .{
        .tenured = &.{},
        .carried = &.{},
        .unlisted = &.{},
        .unreached = &.{},
        .misplaced = &.{},
    };
    comptime var reached: [list.len]bool = @splat(false);
    const surface = comptime contract(roots);
    inline for (comptime reachable(roots)) |T| if (comptime custodial(T)) {
        const name = &[_][]const u8{@typeName(T)};
        if (comptime @typeInfo(T) == .@"opaque") {
            if (comptime sealedStorage(T)) {
                found.tenured = found.tenured ++ name;
            } else found.unlisted = found.unlisted ++ name;
        } else if (comptime tenured(T)) {
            found.tenured = found.tenured ++ name;
        } else if (comptime carried(T)) {
            found.carried = found.carried ++ name;
        } else if (comptime reviewOf(list, T)) |position| {
            reached[position] = true;
            const outside = comptime std.mem.eql(u8, list[position].reason, outside_contract);
            if (outside == comptime contains(surface, T)) found.misplaced = found.misplaced ++ name;
        } else found.unlisted = found.unlisted ++ name;
    };
    inline for (list, reached) |entry, seen| if (!seen) {
        found.unreached = found.unreached ++ &[_][]const u8{entry.owner};
    };
    return found;
}

const public_roots = [_]type{ @import("../root.zig"), @import("../recovery_root.zig") };

test "every public custody holder is tenured, carried or reviewed with a reason" {
    const found = comptime inventory(&public_roots, &reviewed);
    for (found.unlisted) |name| std.debug.print("{s} holds custody outside the ledger\n", .{name});
    for (found.unreached) |name| std.debug.print("{s} is reviewed but unreachable\n", .{name});
    for (found.misplaced) |name| std.debug.print("{s} is reviewed against its reach\n", .{name});
    try std.testing.expectEqual(0, found.unlisted.len);
    try std.testing.expectEqual(0, found.unreached.len);
    try std.testing.expectEqual(0, found.misplaced.len);
}

const host_surface = [_][]const u8{
    "package_version",        "Session",           "Prepared",
    "Resident",               "Realization",       "default_realization",
    "Checkpoint",             "Publication",       "RuntimeObservation",
    "CapsuleReceipt",         "RuntimeArtifact",   "RuntimeCapsule",
    "RuntimeCompiler",        "RuntimeViews",      "RuntimeAnalysis",
    "RuntimeInstrumentation", "RuntimeExperiment", "RuntimeTransformation",
    "invocation",             "Workspace",         "AllocationBudget",
    "Statistics",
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

const CustodyFixture = struct {
    pub const Holder = struct {
        bytes: []u8,
        tenure: tenure.Tenure,

        pub fn begin(_: *Holder) Transaction {
            unreachable;
        }
        pub fn lease(_: *Holder) Lease {
            unreachable;
        }
        pub fn receipt(_: *Holder) *Receipt {
            unreachable;
        }
        pub fn sealed(_: *Holder) *Sealed {
            unreachable;
        }
        pub fn closable(_: *Holder) *Closable {
            unreachable;
        }
        pub fn viewed(_: *Holder) *Viewed {
            unreachable;
        }
        pub fn released(_: *Holder) Released {
            unreachable;
        }
        pub fn result(_: *Holder) Result {
            unreachable;
        }
        pub fn composed(_: *Holder) Composed {
            unreachable;
        }
        pub fn plain(_: *Holder) Plain {
            unreachable;
        }
    };
    pub const Transaction = struct {
        mark: usize,

        pub fn commit(_: *Transaction, _: *Holder) void {}
    };
    pub const Lease = struct { core: *preparation.Core };
    pub const Receipt = opaque {
        pub const Storage = struct { length: usize };

        pub fn deinit(_: *Receipt) void {}
    };
    pub const Sealed = opaque {
        pub const Storage = struct { bytes: []u8, tenure: tenure.Tenure };

        pub fn deinit(_: *Sealed) void {}
    };
    pub const Closable = opaque {
        pub fn close(_: *const Closable) void {}
    };
    pub const Viewed = opaque {
        pub fn view(_: *const Viewed) u8 {
            unreachable;
        }
    };
    pub const Released = struct {
        bytes: []u8,

        pub fn deinit(_: *Released) void {}
    };
    pub const Result = struct {
        bytes: []u8,
        tenure: tenure.Result,

        pub fn deinit(_: *Result) void {}
    };
    pub const Composed = union(enum) {
        result: Result,
        none,

        pub fn deinit(_: *Composed) void {}
    };
    pub const Plain = union(enum) { result: Result, bytes: []u8 };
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

test "the custody rule selects every holder by what it holds and releases" {
    const found = comptime inventory(&.{CustodyFixture}, &.{});
    try expectNames(&.{
        CustodyFixture.Transaction,
        CustodyFixture.Lease,
        CustodyFixture.Receipt,
        CustodyFixture.Closable,
        CustodyFixture.Released,
    }, found.unlisted);
    try expectNames(&.{
        CustodyFixture.Holder,
        CustodyFixture.Sealed,
        CustodyFixture.Sealed.Storage,
        CustodyFixture.Result,
    }, found.tenured);
    try expectNames(&.{ CustodyFixture.Composed, CustodyFixture.Plain }, found.carried);
    try std.testing.expect(comptime !custodial(CustodyFixture.Viewed));
    try std.testing.expect(comptime custodial(receipts.Checkpoint));
    try std.testing.expect(comptime custodial(receipts.CapsuleReceipt));
    try std.testing.expect(comptime sealedStorage(receipts.Checkpoint));
    try std.testing.expect(comptime sealedStorage(receipts.CapsuleReceipt));
    try std.testing.expect(comptime !custodial(preparation.Core));
    const results = [_]type{
        receipts.Publication,
        receipts.RuntimeObservation,
        @import("../base/session.zig").Pending,
        @import("../interpreter_v2/invocation.zig").Outcome,
        @import("experiment.zig").Segment,
        @import("capsule.zig").OuterInspection,
        @import("source_references.zig").Owned,
        @import("views.zig").Detailed,
        @import("views.zig").Owned,
        @import("driver.zig").Event,
    };
    inline for (results) |T| try std.testing.expect(comptime tenured(T) and !kosmosOwned(T));
    const transactions = [_]type{
        @import("session.zig").Session.Transaction,
        @import("driver.zig").Driver.Transaction,
        @import("../base/session.zig").Session.Transaction,
        @import("../interpreter_v2/execution.zig").Execution.Transaction,
        @import("../direct/lockstep.zig").Lockstep.Transaction,
        @import("../direct/session.zig").Session.Transaction,
        preparation.Prepared,
    };
    inline for (transactions) |T| try std.testing.expect(comptime holdsMemory(T) or discharged(T));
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
