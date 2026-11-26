const std = @import("std");
const Ast = std.zig.Ast;
const artifact = @import("artifact.zig");
const compiler = @import("compiler.zig");
const construction = @import("construction.zig");
const a = std.testing.allocator;

const view_path = "src/semantic/trusted.zig";
const closure_list = "src/semantic/source_identity.zig";
const closure_directory = "src/semantic";
const public_roots = [_][]const u8{
    "src/root.zig",
    "src/recovery_root.zig",
    "src/runtime_sources.zig",
};
const permitted = [_][]const u8{ "clone", "deinit", "acquire", "encode" };
const source_bytes_max = 1 << 22;
const sources_max = 1024;

const Names = std.StringHashMapUnmanaged(void);

const Source = struct { path: []const u8, tree: Ast, aliases: Names, globals: Names };

const Violation = struct { path: []const u8, line: usize, field: []const u8 };

const Corpus = struct {
    arena: std.heap.ArenaAllocator,
    sources: std.ArrayList(Source) = .empty,
    fields: Names = .empty,
    returning: Names = .empty,

    fn init(backing: std.mem.Allocator) Corpus {
        return .{ .arena = .init(backing) };
    }

    fn deinit(self: *Corpus) void {
        self.arena.deinit();
        self.* = undefined;
    }

    fn add(self: *Corpus, path: []const u8, text: [:0]const u8) !*const Source {
        const arena = self.arena.allocator();
        const tree = try Ast.parse(arena, text, .{});
        if (tree.errors.len != 0) return error.UnparsedSource;
        var source: Source = .{ .path = path, .tree = tree, .aliases = .empty, .globals = .empty };
        try collectAliases(arena, &source);
        try collectGlobals(arena, &source);
        try self.sources.append(arena, source);
        return &self.sources.items[self.sources.items.len - 1];
    }

    fn load(self: *Corpus, io: std.Io, directory: std.Io.Dir) !Names {
        const arena = self.arena.allocator();
        const closure = try closureFiles(arena, io, directory);
        var queue: std.ArrayList([]const u8) = .empty;
        try queue.appendSlice(arena, &public_roots);
        var seen: Names = .empty;
        for (0..sources_max) |position| {
            if (position == queue.items.len) return seen;
            const path = queue.items[position];
            if (seen.contains(path)) continue;
            try seen.put(arena, path, {});
            const text = try read(arena, io, directory, path);
            const source = try self.add(path, text);
            try imports(arena, source, &queue);
            if (closure.contains(path)) _ = self.sources.pop();
        }
        return error.SourceLimit;
    }

    fn learn(self: *Corpus) !void {
        const arena = self.arena.allocator();
        for (self.sources.items) |*source| {
            const tree = &source.tree;
            for (0..tree.nodes.len) |index| {
                const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
                if (tree.fullContainerField(node)) |field| {
                    const typed = field.ast.type_expr.unwrap() orelse continue;
                    if (!admittedType(source, typed)) continue;
                    try self.fields.put(arena, tree.tokenSlice(field.ast.main_token), {});
                }
                var buffer: [1]Ast.Node.Index = undefined;
                const proto = tree.fullFnProto(&buffer, node) orelse continue;
                const returned = proto.ast.return_type.unwrap() orelse continue;
                const name = proto.name_token orelse continue;
                if (admittedType(source, returned))
                    try self.returning.put(arena, tree.tokenSlice(name), {});
            }
        }
    }

    fn violations(self: *Corpus, out: *std.ArrayList(Violation)) !void {
        for (self.sources.items) |*source| {
            if (std.mem.eql(u8, source.path, view_path)) continue;
            try self.scan(source, out);
        }
    }

    fn scan(self: *Corpus, source: *const Source, out: *std.ArrayList(Violation)) !void {
        const tree = &source.tree;
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const functions = try spans(arena, tree);
        const scopes = try arena.alloc(?Names, functions.len);
        @memset(scopes, null);
        const empty: Names = .empty;
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            if (tree.nodeTag(node) != .field_access) continue;
            const access = tree.nodeData(node).node_and_token;
            const field = tree.tokenSlice(access[1]);
            if (!writableMember(field)) continue;
            const names = if (innermost(functions, access[1])) |function| known: {
                if (scopes[function] == null)
                    scopes[function] = try self.bindings(arena, source, functions[function]);
                break :known &scopes[function].?;
            } else &empty;
            const scope: Scope = .{ .corpus = self, .source = source, .bindings = names };
            if (!scope.admitted(access[0])) continue;
            const line = tree.tokenLocation(0, access[1]).line + 1;
            try out.append(a, .{ .path = source.path, .line = line, .field = field });
        }
    }

    fn bindings(
        self: *const Corpus,
        arena: std.mem.Allocator,
        source: *const Source,
        function: Span,
    ) !Names {
        var result: Names = .empty;
        try parameters(arena, source, function.node, &result);
        try declarations(self, arena, source, function, &result);
        return result;
    }
};

const Span = struct { node: Ast.Node.Index, first: u32, last: u32 };

fn spans(arena: std.mem.Allocator, tree: *const Ast) ![]const Span {
    var result: std.ArrayList(Span) = .empty;
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        if (tree.nodeTag(node) != .fn_decl) continue;
        try result.append(arena, .{
            .node = node,
            .first = tree.firstToken(node),
            .last = tree.lastToken(node),
        });
    }
    return result.items;
}

fn innermost(functions: []const Span, token: u32) ?usize {
    var best: ?usize = null;
    var best_span: u32 = std.math.maxInt(u32);
    for (functions, 0..) |function, index| {
        if (token < function.first or token > function.last) continue;
        if (function.last - function.first >= best_span) continue;
        best = index;
        best_span = function.last - function.first;
    }
    return best;
}

const Scope = struct {
    corpus: *const Corpus,
    source: *const Source,
    bindings: *const Names,

    fn admitted(self: Scope, start: Ast.Node.Index) bool {
        const tree = &self.source.tree;
        var node = start;
        for (0..tree.nodes.len) |_| {
            switch (tree.nodeTag(node)) {
                .@"try", .address_of, .deref => node = tree.nodeData(node).node,
                .grouped_expression, .unwrap_optional => {
                    node = tree.nodeData(node).node_and_token[0];
                },
                .@"orelse", .@"catch" => node = tree.nodeData(node).node_and_node[0],
                .identifier => {
                    const name = tree.tokenSlice(tree.nodeMainToken(node));
                    return self.bindings.contains(name) or self.source.globals.contains(name);
                },
                .field_access => {
                    const name = tree.tokenSlice(tree.nodeData(node).node_and_token[1]);
                    return self.corpus.fields.contains(name);
                },
                .call_one, .call_one_comma, .call, .call_comma => {
                    var buffer: [1]Ast.Node.Index = undefined;
                    const callee = tree.fullCall(&buffer, node).?.ast.fn_expr;
                    const name = calleeName(tree, callee) orelse return false;
                    if (!std.mem.eql(u8, name, "clone"))
                        return self.corpus.returning.contains(name);
                    if (tree.nodeTag(callee) != .field_access) return false;
                    node = tree.nodeData(callee).node_and_token[0];
                },
                else => return false,
            }
        }
        return false;
    }
};

fn calleeName(tree: *const Ast, callee: Ast.Node.Index) ?[]const u8 {
    return switch (tree.nodeTag(callee)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => null,
    };
}

fn writableMember(field: []const u8) bool {
    for (permitted) |name| if (std.mem.eql(u8, name, field)) return false;
    const info = @typeInfo(artifact.Admitted).@"struct";
    inline for (info.field_names ++ info.decl_names) |name|
        if (std.mem.eql(u8, name, field)) return true;
    return false;
}

fn parameters(
    arena: std.mem.Allocator,
    source: *const Source,
    function: Ast.Node.Index,
    result: *Names,
) !void {
    const tree = &source.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const prototype = tree.nodeData(function).node_and_node[0];
    const proto = tree.fullFnProto(&buffer, prototype).?;
    var iterator = proto.iterate(tree);
    while (iterator.next()) |parameter| {
        const typed = parameter.type_expr orelse continue;
        const name = parameter.name_token orelse continue;
        if (admittedType(source, typed)) try result.put(arena, tree.tokenSlice(name), {});
    }
}

fn declarations(
    corpus: *const Corpus,
    arena: std.mem.Allocator,
    source: *const Source,
    function: Span,
    result: *Names,
) !void {
    const tree = &source.tree;
    var pending: std.ArrayList(Ast.full.VarDecl) = .empty;
    for (0..tree.nodes.len) |index| {
        const declaration = tree.fullVarDecl(@fromBackingInt(@intCast(index))) orelse continue;
        const token = declaration.ast.mut_token;
        if (token > function.first and token < function.last)
            try pending.append(arena, declaration);
    }
    for (0..pending.items.len + 1) |_| {
        var learned = false;
        for (pending.items) |declaration| {
            const name = tree.tokenSlice(declaration.ast.mut_token + 1);
            if (result.contains(name)) continue;
            const scope: Scope = .{ .corpus = corpus, .source = source, .bindings = result };
            const typed = if (declaration.ast.type_node.unwrap()) |node|
                admittedType(source, node)
            else
                false;
            const initialized = if (declaration.ast.init_node.unwrap()) |node|
                scope.admitted(node)
            else
                false;
            if (!typed and !initialized) continue;
            try result.put(arena, name, {});
            learned = true;
        }
        if (!learned) return;
    }
}

fn read(
    arena: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
    path: []const u8,
) ![:0]const u8 {
    const limit: std.Io.Limit = .limited(source_bytes_max);
    return directory.readFileAllocOptions(io, path, arena, limit, .of(u8), 0);
}

fn closureFiles(arena: std.mem.Allocator, io: std.Io, directory: std.Io.Dir) !Names {
    const tree = try Ast.parse(arena, try read(arena, io, directory, closure_list), .{});
    var result: Names = .empty;
    for (0..tree.tokens.len) |token| {
        if (tree.tokenTag(@intCast(token)) != .string_literal) continue;
        const literal = tree.tokenSlice(@intCast(token));
        const name = literal[1 .. literal.len - 1];
        if (!std.mem.endsWith(u8, name, ".zig")) continue;
        try result.put(arena, try resolve(arena, closure_directory, name), {});
    }
    return result;
}

fn imports(
    arena: std.mem.Allocator,
    source: *const Source,
    queue: *std.ArrayList([]const u8),
) !void {
    const tree = &source.tree;
    const directory = std.fs.path.dirnamePosix(source.path) orelse ".";
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        var buffer: [2]Ast.Node.Index = undefined;
        const arguments = tree.builtinCallParams(&buffer, node) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) continue;
        if (arguments.len != 1 or tree.nodeTag(arguments[0]) != .string_literal) continue;
        const literal = tree.tokenSlice(tree.nodeMainToken(arguments[0]));
        const name = literal[1 .. literal.len - 1];
        if (!std.mem.endsWith(u8, name, ".zig")) continue;
        try queue.append(arena, try resolve(arena, directory, name));
    }
}

fn resolve(arena: std.mem.Allocator, directory: []const u8, name: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var components = std.mem.tokenizeScalar(u8, directory, '/');
    while (components.next()) |part| try parts.append(arena, part);
    var relative = std.mem.tokenizeScalar(u8, name, '/');
    while (relative.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (!std.mem.eql(u8, part, "..")) {
            try parts.append(arena, part);
        } else if (parts.pop() == null) return error.SourceOutsideRoot;
    }
    return std.mem.join(arena, "/", parts.items);
}

fn collectAliases(arena: std.mem.Allocator, source: *Source) !void {
    const tree = &source.tree;
    for (0..tree.nodes.len) |index| {
        const declaration = tree.fullVarDecl(@fromBackingInt(@intCast(index))) orelse continue;
        const initial = declaration.ast.init_node.unwrap() orelse continue;
        const text = tree.getNodeSource(initial);
        if (!std.mem.endsWith(u8, text, "artifact.zig\")") and
            !std.mem.endsWith(u8, text, ".artifact")) continue;
        try source.aliases.put(arena, tree.tokenSlice(declaration.ast.mut_token + 1), {});
    }
}

fn collectGlobals(arena: std.mem.Allocator, source: *Source) !void {
    const tree = &source.tree;
    const functions = try spans(arena, tree);
    for (0..tree.nodes.len) |index| {
        const declaration = tree.fullVarDecl(@fromBackingInt(@intCast(index))) orelse continue;
        const typed = declaration.ast.type_node.unwrap() orelse continue;
        if (innermost(functions, declaration.ast.mut_token) != null) continue;
        if (!admittedType(source, typed)) continue;
        try source.globals.put(arena, tree.tokenSlice(declaration.ast.mut_token + 1), {});
    }
}

fn admittedType(source: *const Source, node: Ast.Node.Index) bool {
    const text = source.tree.getNodeSource(node);
    if (std.mem.indexOf(u8, text, "artifact.zig\").Admitted") != null) return true;
    var aliases = source.aliases.keyIterator();
    while (aliases.next()) |alias| {
        var start: usize = 0;
        for (0..text.len) |_| {
            const found = std.mem.indexOfPos(u8, text, start, alias.*) orelse break;
            start = found + 1;
            const boundary = found == 0 or !isIdentifier(text[found - 1]);
            const rest = text[found + alias.len ..];
            if (boundary and std.mem.startsWith(u8, rest, ".Admitted")) return true;
        }
    }
    return false;
}

fn isIdentifier(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn earlier(_: void, left: Violation, right: Violation) bool {
    return left.line < right.line;
}

fn report(found: []const Violation) void {
    for (found) |violation| std.debug.print("{s}:{d}: reads {s} outside the trusted view\n", .{
        violation.path,
        violation.line,
        violation.field,
    });
}

test "public modules outside the semantic closure read artifacts only through the trusted view" {
    var corpus = Corpus.init(a);
    defer corpus.deinit();
    const reached = try corpus.load(std.testing.io, std.Io.Dir.cwd());
    try corpus.learn();
    var found: std.ArrayList(Violation) = .empty;
    defer found.deinit(a);
    try corpus.violations(&found);
    report(found.items);
    try std.testing.expectEqual(0, found.items.len);
    for ([_][]const u8{
        view_path,
        "src/semantic/experiment.zig",
        "src/semantic/capsule.zig",
        "src/semantic/runtime_compiler.zig",
        "src/semantic/recovery_compiler.zig",
        "src/semantic/recovery_backend.zig",
        "src/semantic/realization.zig",
        "src/direct/qualification.zig",
        "src/interpreter_v2/execution.zig",
    }) |path| try std.testing.expect(reached.contains(path));
    for (corpus.sources.items) |source|
        try std.testing.expect(!std.mem.eql(u8, source.path, "src/semantic/artifact.zig"));
    try std.testing.expect(corpus.fields.contains("runtime"));
    try std.testing.expect(corpus.fields.contains("retained"));
}

const forged_source =
    \\const artifact = @import("artifact.zig");
    \\const art = runtime.artifact;
    \\const Holder = struct { runtime: artifact.Admitted };
    \\fn guest(runtime: *const artifact.Admitted) ?artifact.Digest {
    \\    return runtime.content.value.guest;
    \\}
    \\fn bridge(runtime: *const art.Admitted) void {
    \\    _ = runtime.bridge();
    \\}
    \\fn label(holder: *const Holder) void {
    \\    _ = holder.runtime.identity;
    \\}
    \\fn fallback(selected: *const @import("../semantic/artifact.zig").Admitted) void {
    \\    _ = selected.core orelse return;
    \\}
    \\fn copied(selected: *const artifact.Admitted) !void {
    \\    var owned = try selected.clone();
    \\    defer owned.deinit();
    \\    const alias = &owned;
    \\    _ = alias.program;
    \\}
    \\fn returned() !void {
    \\    var owned = try forged();
    \\    defer owned.deinit();
    \\    _ = owned.helpers;
    \\}
    \\fn forged() !artifact.Admitted {
    \\    return error.Unavailable;
    \\}
    \\fn unwrapped(maybe: ?*const artifact.Admitted) void {
    \\    _ = maybe.?.identity;
    \\}
    \\fn executing(core: *artifact.Core, view: View) void {
    \\    _ = core.content;
    \\    _ = view.identity();
    \\}
    \\var labelled: *const artifact.Admitted = undefined;
    \\fn global() void {
    \\    _ = labelled.content;
    \\}
    \\const Record = struct { runtime: artifact.Digest, origin: Origin };
    \\fn unrelated(record: *const Record) void {
    \\    _ = record.runtime.len;
    \\    _ = record.origin.blob;
    \\}
;

test "the trusted view rule finds every form of a writable artifact read" {
    var corpus = Corpus.init(a);
    defer corpus.deinit();
    _ = try corpus.add("src/semantic/forged.zig", forged_source);
    try corpus.learn();
    var found: std.ArrayList(Violation) = .empty;
    defer found.deinit(a);
    try corpus.violations(&found);
    std.mem.sortUnstable(Violation, found.items, {}, earlier);
    const expected = [_]Violation{
        .{ .path = "src/semantic/forged.zig", .line = 5, .field = "content" },
        .{ .path = "src/semantic/forged.zig", .line = 8, .field = "bridge" },
        .{ .path = "src/semantic/forged.zig", .line = 11, .field = "identity" },
        .{ .path = "src/semantic/forged.zig", .line = 14, .field = "core" },
        .{ .path = "src/semantic/forged.zig", .line = 20, .field = "program" },
        .{ .path = "src/semantic/forged.zig", .line = 25, .field = "helpers" },
        .{ .path = "src/semantic/forged.zig", .line = 31, .field = "identity" },
        .{ .path = "src/semantic/forged.zig", .line = 39, .field = "content" },
    };
    errdefer report(found.items);
    try std.testing.expectEqual(expected.len, found.items.len);
    for (expected, found.items) |wanted, observed| {
        try std.testing.expectEqual(wanted.line, observed.line);
        try std.testing.expectEqualStrings(wanted.field, observed.field);
    }
}

fn takesAdmitted(comptime Function: type) bool {
    inline for (@typeInfo(Function).@"fn".param_types) |parameter| {
        const T = parameter orelse continue;
        if (T == artifact.Admitted or T == *const artifact.Admitted or T == *artifact.Admitted)
            return true;
    }
    return false;
}

fn closureFunction(comptime pointer: anytype) bool {
    inline for (.{ compiler, construction }) |Namespace| {
        inline for (@typeInfo(Namespace).@"struct".decl_names) |name| {
            const Candidate = @TypeOf(@field(Namespace, name));
            if (Candidate != @TypeOf(pointer.*)) continue;
            if (&@field(Namespace, name) == pointer) return true;
        }
    }
    return false;
}

fn exposedClosure(comptime Namespace: type) ?[]const u8 {
    @setEvalBranchQuota(200_000);
    inline for (@typeInfo(Namespace).@"struct".decl_names) |name| {
        const Value = @TypeOf(@field(Namespace, name));
        if (@typeInfo(Value) == .@"fn" and takesAdmitted(Value) and
            closureFunction(&@field(Namespace, name))) return name;
    }
    return null;
}

test "no public namespace exposes a closure function that takes an admitted artifact" {
    inline for (.{ @import("../root.zig"), @import("../recovery_root.zig") }) |Root| {
        inline for (@typeInfo(Root).@"struct".decl_names) |namespace| {
            const value = @field(Root, namespace);
            if (@TypeOf(value) != type or @typeInfo(value) != .@"struct") continue;
            if (comptime exposedClosure(value)) |name| {
                std.debug.print("{s}.{s} reads labels\n", .{ namespace, name });
                return error.ClosureExposed;
            }
        }
    }
}
