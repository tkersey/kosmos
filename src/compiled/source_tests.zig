const std = @import("std");
const options = @import("compiler_options");
const Ast = std.zig.Ast;
const a = std.testing.allocator;

const Source = struct { path: []const u8, text: [:0]const u8 };

const path_sources = embed: {
    var result: [options.compiled_path.len]Source = undefined;
    for (options.compiled_path, &result) |path, *entry|
        entry.* = .{ .path = path, .text = @embedFile(path) };
    break :embed result;
};

const Range = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

const Function = struct { name: []const u8, range: Range };

const Unit = struct {
    file: []const u8,
    tree: Ast,
    tests: std.ArrayList(Range) = .empty,
    functions: std.ArrayList(Function) = .empty,
    report: bool = false,

    fn init(path: []const u8, text: [:0]const u8) !Unit {
        var unit: Unit = .{
            .file = std.fs.path.basenamePosix(path),
            .tree = try Ast.parse(a, text, .{}),
        };
        errdefer unit.deinit();
        if (unit.tree.errors.len != 0) return error.UnparsedSource;
        try unit.declarations();
        for (0..unit.tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            const range: Range = .{
                .first = unit.tree.firstToken(node),
                .last = unit.tree.lastToken(node),
            };
            switch (unit.tree.nodeTag(node)) {
                .test_decl => try unit.tests.append(a, range),
                .if_simple, .@"if" => {
                    const branch = unit.tree.fullIf(node).?.ast;
                    const condition = unit.tree.getNodeSource(branch.cond_expr);
                    if (std.mem.eql(u8, condition, "@import(\"builtin\").is_test")) {
                        try unit.tests.append(a, .{
                            .first = unit.tree.firstToken(branch.then_expr),
                            .last = unit.tree.lastToken(branch.then_expr),
                        });
                    }
                },
                .fn_decl => {
                    var buffer: [1]Ast.Node.Index = undefined;
                    const proto = unit.tree.fullFnProto(&buffer, node) orelse
                        return error.UnparsedSource;
                    const name = proto.name_token orelse return error.UnparsedSource;
                    try unit.functions.append(a, .{
                        .name = unit.tree.tokenSlice(name),
                        .range = range,
                    });
                },
                else => {},
            }
        }
        return unit;
    }

    fn declarations(self: *Unit) !void {
        var pending: std.ArrayList(Ast.Node.Index) = .empty;
        defer pending.deinit(a);
        try pending.appendSlice(a, self.tree.rootDecls());
        for (0..self.tree.nodes.len + 1) |_| {
            const member = pending.pop() orelse return;
            const declaration = self.tree.fullVarDecl(member) orelse continue;
            try self.functions.append(a, .{
                .name = self.tree.tokenSlice(declaration.ast.mut_token + 1),
                .range = .{
                    .first = self.tree.firstToken(member),
                    .last = self.tree.lastToken(member),
                },
            });
            const value = declaration.ast.init_node.unwrap() orelse continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const container = self.tree.fullContainerDecl(&buffer, value) orelse continue;
            try pending.appendSlice(a, container.ast.members);
        }
        return error.UnparsedSource;
    }

    fn deinit(self: *Unit) void {
        self.tests.deinit(a);
        self.functions.deinit(a);
        self.tree.deinit(a);
    }

    fn sequence(
        self: *const Unit,
        at: Ast.TokenIndex,
        end: Ast.TokenIndex,
        texts: []const []const u8,
    ) bool {
        if (at + texts.len > end) return false;
        for (texts, 0..) |text, offset| {
            if (!std.mem.eql(u8, self.tree.tokenSlice(@intCast(at + offset)), text)) return false;
        }
        return true;
    }

    fn inTest(self: *const Unit, token: Ast.TokenIndex) bool {
        for (self.tests.items) |range| {
            if (token >= range.first and token <= range.last) return true;
        }
        return false;
    }

    fn owner(self: *const Unit, token: Ast.TokenIndex) ?[]const u8 {
        var best: ?Function = null;
        for (self.functions.items) |candidate| {
            if (token < candidate.range.first or token > candidate.range.last) continue;
            const inner = best orelse {
                best = candidate;
                continue;
            };
            if (candidate.range.last - candidate.range.first < inner.range.last - inner.range.first)
                best = candidate;
        }
        return if (best) |found| found.name else null;
    }
};

fn fail(unit: *const Unit, token: Ast.TokenIndex, err: anytype) @TypeOf(err) {
    if (!unit.report) return err;
    const location = unit.tree.tokenLocation(0, token);
    std.debug.print("{s}:{d}:{d}: {t} at '{s}'\n", .{
        unit.file,
        location.line + 1,
        location.column + 1,
        err,
        unit.tree.tokenSlice(token),
    });
    return err;
}

const Owner = struct { name: []const u8, file: []const u8, owner: []const u8 };

const owners = [_]Owner{
    .{ .name = "trips", .file = "repr.zig", .owner = "Witness" },
    .{ .name = "trips", .file = "repr.zig", .owner = "decide" },
    .{ .name = "trips", .file = "repr.zig", .owner = "exhaust" },
    .{ .name = "Witness", .file = "repr.zig", .owner = "Witness" },
    .{ .name = "Witness", .file = "repr.zig", .owner = "armed" },
    .{ .name = "Witness", .file = "repr.zig", .owner = "decide" },
    .{ .name = "armed", .file = "repr.zig", .owner = "armed" },
    .{ .name = "armed", .file = "repr.zig", .owner = "decide" },
    .{ .name = "armed", .file = "repr.zig", .owner = "exhaust" },
    .{ .name = "decision_hook", .file = "repr.zig", .owner = "decision_hook" },
    .{ .name = "decision_hook", .file = "repr.zig", .owner = "decide" },
    .{ .name = "exhaust", .file = "repr.zig", .owner = "exhaust" },
    .{ .name = "exhaust", .file = "repr.zig", .owner = "refuse" },
    .{ .name = "exhaust", .file = "engine.zig", .owner = "outOfFuel" },
    .{ .name = "exhaust", .file = "engine.zig", .owner = "outOfDepth" },
};

const private = [_][]const u8{ "trips", "Witness", "armed" };
const public = [_][]const u8{ "decision_hook", "exhaust" };

const Sites = struct { counts: [owners.len]usize = @splat(0) };

fn named(text: []const u8, tag: std.zig.Token.Tag, name: []const u8) bool {
    return switch (tag) {
        .identifier => std.mem.eql(u8, text, name),
        .string_literal, .multiline_string_literal_line => std.mem.indexOf(u8, text, name) != null,
        else => false,
    };
}

fn recorded(unit: *const Unit, sites: *Sites) error{RecordOutsideMeter}!void {
    const tree = &unit.tree;
    const repr = std.mem.eql(u8, unit.file, "repr.zig");
    for (0..tree.tokens.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (unit.inTest(token)) continue;
        const text = tree.tokenSlice(token);
        const tag = tree.tokenTag(token);
        const name = for (public ++ private, 0..) |candidate, at| {
            if (at >= public.len and !repr) break null;
            if (named(text, tag, candidate)) break candidate;
        } else null;
        const guarded = name orelse continue;
        const owner = unit.owner(token) orelse return fail(unit, token, error.RecordOutsideMeter);
        const site = for (owners, 0..) |entry, at| {
            if (std.mem.eql(u8, entry.name, guarded) and std.mem.eql(u8, entry.file, unit.file) and
                std.mem.eql(u8, entry.owner, owner)) break at;
        } else return fail(unit, token, error.RecordOutsideMeter);
        sites.counts[site] += 1;
    }
}

const Reviewed = struct { file: []const u8, function: []const u8 };

const reviewed = [_]Reviewed{
    .{ .file = "repr.zig", .function = "allocator" },
    .{ .file = "allocation_budget.zig", .function = "allocator" },
    .{ .file = "allocation_budget.zig", .function = "fromAllocator" },
    .{ .file = "allocation_budget.zig", .function = "view" },
    .{ .file = "profile.zig", .function = "admit" },
    .{ .file = "activation_slots.zig", .function = "packedGrowthFailure" },
    .{ .file = "frame_layouts.zig", .function = "allocationAttempt" },
    .{ .file = "frame_layouts.zig", .function = "pairAllocationAttempt" },
    .{ .file = "shared_storage.zig", .function = "work" },
    .{ .file = "shared_storage.zig", .function = "Workspace" },
    .{ .file = "projection.zig", .function = "allocator" },
};

fn exempt(unit: *const Unit, token: Ast.TokenIndex) bool {
    const function = unit.owner(token) orelse return false;
    for (reviewed) |entry| {
        if (std.mem.eql(u8, entry.file, unit.file) and std.mem.eql(u8, entry.function, function))
            return true;
    }
    return false;
}

const ambient = [_][]const u8{
    "page_allocator", "c_allocator", "raw_c_allocator", "smp_allocator", "wasm_allocator",
    "brk_allocator",  "testing",     "vtable",          "mmap",
};

const wrapping = [_][]const u8{ "ArenaAllocator", "page_size_min", "page_size_max" };

fn contained(unit: *const Unit) error{AmbientAllocator}!void {
    const tree = &unit.tree;
    const end: Ast.TokenIndex = @intCast(tree.tokens.len);
    for (0..tree.tokens.len) |index| {
        const token: Ast.TokenIndex = @intCast(index);
        if (unit.inTest(token) or exempt(unit, token)) continue;
        const text = tree.tokenSlice(token);
        const after: Ast.TokenIndex = switch (tree.tokenTag(token)) {
            .identifier => identifier: {
                for (ambient) |name| if (std.mem.eql(u8, text, name))
                    return fail(unit, token, error.AmbientAllocator);
                if (!std.mem.eql(u8, text, "std")) continue;
                break :identifier token + 1;
            },
            .builtin => builtin: {
                if (!std.mem.eql(u8, text, "@import")) continue;
                if (!unit.sequence(token + 1, end, &.{ "(", "\"std\"", ")" })) continue;
                if (tree.tokenTag(token + 4) == .semicolon and token >= 2 and
                    unit.sequence(token - 2, token, &.{ "std", "=" })) continue;
                break :builtin token + 4;
            },
            else => continue,
        };
        if (tree.tokenTag(token) == .builtin and !unit.sequence(after, end, &.{"."}))
            return fail(unit, token, error.AmbientAllocator);
        if (!unit.sequence(after, end, &.{ ".", "heap" })) continue;
        for (wrapping) |name| {
            if (unit.sequence(after + 2, end, &.{ ".", name })) break;
        } else return fail(unit, token, error.AmbientAllocator);
    }
}

test "compiled-path token scans pass and find the expected capacity owners and sites" {
    var sites: Sites = .{};
    for (path_sources) |source| {
        var unit = try Unit.init(source.path, source.text);
        defer unit.deinit();
        unit.report = true;
        try contained(&unit);
        try recorded(&unit, &sites);
        for (owners) |entry| {
            if (!std.mem.eql(u8, entry.file, unit.file)) continue;
            var declared: usize = 0;
            for (unit.functions.items) |function|
                declared += @intFromBool(std.mem.eql(u8, function.name, entry.owner));
            const expected: usize = if (std.mem.eql(u8, entry.owner, "refuse")) 2 else 1;
            try std.testing.expectEqual(expected, declared);
        }
    }
    for (sites.counts) |count| try std.testing.expect(count != 0);
    try std.testing.expectEqual(2, sites.counts[12]);
    try std.testing.expect(path_sources.len >= 60);
}

fn check(comptime file: []const u8, text: [:0]const u8) !void {
    var unit = try Unit.init(file, text);
    defer unit.deinit();
    var sites: Sites = .{};
    try contained(&unit);
    try recorded(&unit, &sites);
}

test "capacity token fixtures outside their permitted owners are rejected" {
    const Case = struct { file: []const u8, text: [:0]const u8 };
    for ([_]Case{
        .{
            .file = "ops.zig",
            .text = "pub fn f() error{OutOfMemory} { return repr.exhaust(.allocation); }",
        },
        .{
            .file = "session.zig",
            .text = "pub fn f() void { _ = @field(repr, \"exhaust\")(.fuel); }",
        },
        .{
            .file = "engine.zig",
            .text = "fn enter() error{FuelExhausted} { return repr.exhaust(.fuel); }",
        },
        .{
            .file = "session.zig",
            .text = "pub fn f() void { repr.decision_hook.strict = false; }",
        },
        .{ .file = "repr.zig", .text = "const forged: Witness = .{ .trips = .full };" },
        .{
            .file = "repr.zig",
            .text = "fn swap(w: *Witness, o: *Witness) void { std.mem.swap(Witness, w, o); }",
        },
        .{ .file = "repr.zig", .text = "fn rearm(w: anytype) void { armed = w; }" },
        .{ .file = "repr.zig", .text = "fn copy(o: anytype) void { armed.?.* = o.*; }" },
        .{ .file = "repr.zig", .text = "fn refuse() void { armed.?.trips = .full; }" },
        .{ .file = "repr.zig", .text = "fn f() void { @field(@This(), \"armed\") = null; }" },
        .{ .file = "repr.zig", .text = "const S = struct { fn decide() void {} }; var x = armed;" },
    }) |case| {
        var unit = try Unit.init(case.file, case.text);
        defer unit.deinit();
        var sites: Sites = .{};
        try std.testing.expectError(error.RecordOutsideMeter, recorded(&unit, &sites));
    }
    try check("engine.zig", "fn outOfFuel() error{FuelExhausted} { return repr.exhaust(.fuel); }");
    try check("repr.zig", "fn decide() void { var witness: Witness = .{}; armed = &witness; }");
    try check("repr.zig", "threadlocal var armed: ?*Witness = null;");
    try check("session.zig", "pub fn run(armed: bool, trips: u8) void { _ = .{ armed, trips }; }");
}

test "the listed allocator spellings are rejected in session functions" {
    const test_branch = "const Journal = if (@import(\"builtin\").is_test) ";
    const journal = "struct { const metadata = std.heap.page_allocator; }";
    try check("session.zig", test_branch ++ journal ++ " else struct {};");
    try std.testing.expectError(error.AmbientAllocator, check(
        "session.zig",
        test_branch ++ "struct {} else " ++ journal ++ ";",
    ));
    for ([_][:0]const u8{
        "pub fn f() void { heap.backing = std.heap.page_allocator; }",
        "pub fn f() void { var g = std.heap.DebugAllocator(.{}){}; _ = &g; }",
        "pub fn f() void { const h = std.heap; _ = h; }",
        "pub fn f() void { _ = @import(\"std\").heap.smp_allocator; }",
        "pub fn f() void { _ = std.testing.allocator; }",
        "pub fn f() void { _ = c_allocator; }",
        "pub fn f() std.mem.Allocator { return .{ .ptr = undefined, .vtable = undefined }; }",
        "pub fn f(b: []u8) void { var s = std.heap.FixedBufferAllocator.init(b); _ = &s; }",
        "fn h() void { _ = std.testing.allocator; } test \"t\" { h(); }",
    }) |text| try std.testing.expectError(error.AmbientAllocator, check("session.zig", text));
    try check(
        "session.zig",
        "pub fn f(r: Allocator) void { var s = std.heap.ArenaAllocator.init(r); s.deinit(); }",
    );
    try check("session.zig", "test \"t\" { _ = std.testing.allocator; }");
}

test "the listed indirect allocation and computed field spellings pass the scan" {
    for ([_][:0]const u8{
        "const s = std; pub fn f() void { var g = s.heap.DebugAllocator(.{}){}; _ = &g; }",
        "pub fn f() void { _ = std.@\"heap\".@\"page_allocator\"; }",
        "pub fn f() void { _ = std.c.malloc(16); }",
        "extern \"c\" fn malloc(usize) ?*anyopaque;",
        "var pool: [1 << 16]u8 = undefined;",
        "pub fn f() void { _ = @field(repr, \"exh\" ++ \"aust\")(.fuel); }",
    }) |text| try check("session.zig", text);
    try check("repr.zig", "fn f() void { @field(@This(), \"arm\" ++ \"ed\") = null; }");
}
