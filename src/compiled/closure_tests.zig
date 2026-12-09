const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
const closure = @import("closure.zig");
const shared = @import("closure_fixture.zig");
const fixture = shared.fixture;
const p = data.program;
const ir = data.activation;
const a = std.testing.allocator;
const Mutable = shared.Mutable;
const Mutation = shared.Mutation;
const mutated = shared.mutated;
const fingerprint = shared.fingerprint;
const returned = shared.returned;

test "one mutation of every closure field role changes the fingerprint" {
    try shared.rolesChange();
}

test "dropping any hashed role from the fingerprint fails the role mutation check" {
    defer closure.Test.skipped = null;
    for (std.meta.tags(closure.Role)) |role| {
        if (role == .absent) continue;
        errdefer std.debug.print("role {t}\n", .{role});
        closure.Test.skipped = role;
        try std.testing.expectError(error.RoleUnhashed, shared.rolesChange());
    }
}

fn outsideConstant(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 11, 0)).immediate = 1;
}

fn duplicateSchema(_: std.mem.Allocator, m: Mutable) !void {
    m.functions[0].layout = .{ .slots = &.{ 5, 0, 1, 3, 4, 0 } };
}

fn duplicateConstant(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 0, 0)).immediate = 2;
}

test "content-equal retargets and edits outside the closure keep the fingerprint" {
    const original = (try fingerprint(fixture, 0)).?;
    for ([_]Mutation{
        .{ .role = .immediate, .apply = outsideConstant },
        .{ .role = .schemas, .apply = duplicateSchema },
        .{ .role = .immediate, .apply = duplicateConstant },
    }) |mutation| {
        const kept = (try mutated(mutation)).?;
        try std.testing.expectEqualSlices(u8, &original, &kept);
    }
}

fn unit(entry: p.Id, comptime schema: p.Id) ir.Function {
    const slots = comptime &[_]p.Id{schema};
    return .{ .entry = entry, .inputs = &.{}, .layout = .{ .slots = slots }, .result = schema };
}

fn shiftEdge(edge: ir.Edge) ir.Edge {
    return .{ .block = edge.block + 1, .assignments = edge.assignments };
}

fn shiftTerminator(arena: std.mem.Allocator, terminator: ir.Terminator) !ir.Terminator {
    return switch (terminator) {
        .branch => |branch| .{ .branch = .{
            .condition = branch.condition,
            .when_true = shiftEdge(branch.when_true),
            .when_false = shiftEdge(branch.when_false),
        } },
        .switch_variant => |selected| cases: {
            const cases = try arena.alloc(ir.Edge, selected.cases.len);
            for (cases, selected.cases) |*item, case| item.* = shiftEdge(case);
            break :cases .{ .switch_variant = .{ .value = selected.value, .cases = cases } };
        },
        .unpack_product => |unpack| .{ .unpack_product = .{
            .value = unpack.value,
            .destinations = unpack.destinations,
            .next = shiftEdge(unpack.next),
        } },
        .call => |call| .{ .call = .{
            .function = call.function + 1,
            .arguments = call.arguments,
            .next = shiftEdge(call.next),
        } },
        .jump => |next| .{ .jump = shiftEdge(next) },
        else => terminator,
    };
}

fn shifted(arena: std.mem.Allocator) !ir.Program {
    const moved_functions = try arena.alloc(ir.Function, fixture.functions.len + 1);
    moved_functions[0] = unit(0, 6);
    for (moved_functions[1..], fixture.functions) |*item, function| {
        item.* = function;
        item.entry += 1;
    }
    const moved_blocks = try arena.alloc(ir.Block, fixture.blocks.len + 1);
    moved_blocks[0] = .{ .function = 0, .instructions = &.{}, .terminator = .{
        .return_value = 0,
    } };
    for (moved_blocks[1..], fixture.blocks) |*item, block| {
        item.* = block;
        item.function += 1;
        item.terminator = try shiftTerminator(arena, block.terminator);
    }
    var result = fixture;
    result.functions = moved_functions;
    result.blocks = moved_blocks;
    return result;
}

test "renumbering functions and blocks outside a closure keeps its fingerprint" {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const moved = try shifted(scratch.allocator());
    for ([_]p.Id{ 0, 1, 3 }) |root| {
        const original = (try fingerprint(fixture, root)).?;
        const renumbered = (try fingerprint(moved, root + 1)).?;
        try std.testing.expectEqualSlices(u8, &original, &renumbered);
    }
    const recursive = (try fingerprint(fixture, 1)).?;
    const partner = (try fingerprint(fixture, 3)).?;
    try std.testing.expect(!std.mem.eql(u8, &recursive, &partner));
}

fn chain(arena: std.mem.Allocator, count: usize, last_blocks: usize) !ir.Program {
    const chained = try arena.alloc(ir.Function, count);
    const chained_blocks = try arena.alloc(ir.Block, 2 * (count - 1) + last_blocks);
    for (chained[0 .. count - 1], 0..) |*function, index| {
        function.* = unit(2 * index, 0);
        chained_blocks[2 * index] = .{ .function = index, .instructions = &.{}, .terminator = .{
            .call = .{ .function = index + 1, .arguments = &.{}, .next = returned(2 * index + 1) },
        } };
        chained_blocks[2 * index + 1] = .{
            .function = index,
            .instructions = &.{},
            .terminator = .{ .return_value = 0 },
        };
    }
    const first = 2 * (count - 1);
    chained[count - 1] = unit(first, 0);
    for (chained_blocks[first..], first..) |*block, index| block.* = .{
        .function = count - 1,
        .instructions = &.{},
        .terminator = if (index + 1 == chained_blocks.len)
            .{ .return_value = 0 }
        else
            .{ .jump = .{ .block = index + 1 } },
    };
    var result = fixture;
    result.functions = chained;
    result.blocks = chained_blocks;
    return result;
}

test "closures beyond the function or block bound have no fingerprint" {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const functions_max = closure.functions_max;
    const long = try chain(arena, functions_max + 2, 1);
    try std.testing.expect(try fingerprint(long, 1) == null);
    try std.testing.expect(try fingerprint(long, 2) != null);
    const wide = try chain(arena, 1, closure.blocks_max + 1);
    try std.testing.expect(try fingerprint(wide, 0) == null);
    const fitting = try chain(arena, 1, closure.blocks_max);
    try std.testing.expect(try fingerprint(fitting, 0) != null);
}

fn fingerprints(arena: std.mem.Allocator, program: ir.Program) !std.AutoHashMapUnmanaged(
    closure.Fingerprint,
    void,
) {
    var result: std.AutoHashMapUnmanaged(closure.Fingerprint, void) = .empty;
    var context = try closure.Context.init(arena, program);
    var walked: closure.Closure = undefined;
    for (0..program.functions.len) |function| {
        const digest = try context.fingerprint(function, &walked) orelse continue;
        try result.put(arena, digest, {});
    }
    return result;
}

test "some packaged helper closures recur with equal fingerprints in packaged main" {
    var artifact = try core.builtin(a);
    defer artifact.deinit();
    const view = try trusted.view(&artifact);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const main = try fingerprints(arena, view.program().program());
    const helper = try fingerprints(arena, view.helpers()[0].program());
    var common: usize = 0;
    var keys = helper.keyIterator();
    while (keys.next()) |key| common += @intFromBool(main.contains(key.*));
    try std.testing.expect(helper.count() != 0);
    try std.testing.expect(common != 0);
}
