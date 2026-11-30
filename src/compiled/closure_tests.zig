const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
const closure = @import("closure.zig");
const p = data.program;
const ir = data.activation;
const a = std.testing.allocator;

fn word(comptime value: u64) []const u8 {
    return comptime &std.mem.toBytes(value);
}

const schemas = [_]p.Schema{
    .u64,
    .boolean,
    .unit,
    .{ .product = &.{ 0, 0 } },
    .{ .sum = &.{ 2, 0 } },
    .u64,
    .i64,
};

const constants = [_]p.Literal{
    .{ .schema = 0, .bytes = word(0) },
    .{ .schema = 0, .bytes = word(1) },
    .{ .schema = 0, .bytes = word(0) },
    .{ .schema = 0, .bytes = word(2) },
};

const functions = [_]ir.Function{
    .{
        .entry = 0,
        .inputs = &.{0},
        .layout = .{ .slots = &.{ 0, 0, 1, 3, 4, 0 } },
        .custody = &.{ .{}, .{ .parent = 0 } },
        .result = 0,
    },
    .{ .entry = 6, .inputs = &.{0}, .layout = .{ .slots = &.{ 0, 0, 1 } }, .result = 0 },
    .{ .entry = 11, .inputs = &.{}, .layout = .{ .slots = &.{0} }, .result = 0 },
    .{ .entry = 9, .inputs = &.{0}, .layout = .{ .slots = &.{0} }, .result = 0 },
};

fn returned(block: p.Id) ir.Edge {
    return .{ .block = block, .assignments = &.{.{ .destination = 0, .source = .returned }} };
}

const blocks = [_]ir.Block{
    .{ .function = 0, .instructions = &.{
        .{ .destination = 1, .opcode = .constant, .immediate = 0 },
        .{ .destination = 2, .opcode = .equal, .operands = &.{ 0, 1 } },
    }, .terminator = .{ .branch = .{
        .condition = 2,
        .when_true = .{
            .block = 1,
            .assignments = &.{.{ .destination = 0, .source = .{ .slot = 1 } }},
        },
        .when_false = .{ .block = 2 },
    } } },
    .{ .function = 0, .instructions = &.{
        .{ .destination = 3, .opcode = .product, .operands = &.{ 0, 1 } },
    }, .terminator = .{ .unpack_product = .{
        .value = 3,
        .destinations = &.{ 0, 1 },
        .next = .{ .block = 3 },
    } } },
    .{ .function = 0, .custody = 1, .instructions = &.{.{
        .destination = 0,
        .opcode = .integer_div,
        .operands = &.{ 0, 1 },
        .failures = &.{.{ .kind = .division_by_zero, .value = 1 }},
    }}, .terminator = .{ .call = .{ .function = 1, .arguments = &.{0}, .next = returned(13) } } },
    .{ .function = 0, .instructions = &.{
        .{ .destination = 4, .opcode = .variant, .operands = &.{0}, .immediate = 1 },
    }, .terminator = .{ .switch_variant = .{
        .value = 4,
        .cases = &.{ .{ .block = 4 }, .{ .block = 5 } },
    } } },
    .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
    .{ .function = 0, .instructions = &.{}, .terminator = .{ .fail = 0 } },
    .{ .function = 1, .instructions = &.{
        .{ .destination = 1, .opcode = .constant, .immediate = 1 },
        .{ .destination = 2, .opcode = .less, .operands = &.{ 1, 0 } },
    }, .terminator = .{ .branch = .{
        .condition = 2,
        .when_true = .{ .block = 7 },
        .when_false = .{ .block = 12 },
    } } },
    .{ .function = 1, .instructions = &.{}, .terminator = .{ .call = .{
        .function = 3,
        .arguments = &.{0},
        .next = returned(8),
    } } },
    .{ .function = 1, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
    .{ .function = 3, .instructions = &.{}, .terminator = .{ .call = .{
        .function = 1,
        .arguments = &.{0},
        .next = returned(10),
    } } },
    .{ .function = 3, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
    .{ .function = 2, .instructions = &.{
        .{ .destination = 0, .opcode = .constant, .immediate = 3 },
    }, .terminator = .{ .return_value = 0 } },
    .{ .function = 1, .instructions = &.{}, .terminator = .{ .call = .{
        .function = 1,
        .arguments = &.{0},
        .next = returned(8),
    } } },
    .{ .function = 0, .instructions = &.{}, .terminator = .{ .call = .{
        .function = 3,
        .arguments = &.{0},
        .next = returned(3),
    } } },
};

const fixture: ir.Program = .{
    .roots = .{ .entry = 0, .result = 0, .failure = 0 },
    .schemas = &schemas,
    .constants = &constants,
    .effects = &.{},
    .functions = &functions,
    .blocks = &blocks,
};

fn fingerprint(program: ir.Program, root: p.Id) !?closure.Fingerprint {
    var context = try closure.Context.init(a, program);
    defer context.deinit();
    var walked: closure.Closure = undefined;
    return context.fingerprint(root, &walked);
}

const Mutable = struct {
    functions: []ir.Function,
    blocks: []ir.Block,

    fn init(arena: std.mem.Allocator) !Mutable {
        return .{
            .functions = try arena.dupe(ir.Function, fixture.functions),
            .blocks = try arena.dupe(ir.Block, fixture.blocks),
        };
    }

    fn program(self: Mutable) ir.Program {
        var result = fixture;
        result.functions = self.functions;
        result.blocks = self.blocks;
        return result;
    }

    fn instruction(self: Mutable, arena: std.mem.Allocator, b: usize, i: usize) !*ir.Instruction {
        const copied = try arena.dupe(ir.Instruction, self.blocks[b].instructions);
        self.blocks[b].instructions = copied;
        return &copied[i];
    }
};

const Mutation = struct {
    role: closure.Role,
    apply: *const fn (std.mem.Allocator, Mutable) anyerror!void,
};

fn setLocal(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 0, 0)).destination = 5;
}

fn setLocals(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 0, 1)).operands = &.{ 1, 0 };
}

fn setParent(_: std.mem.Allocator, m: Mutable) !void {
    m.functions[0].custody = &.{ .{}, .{} };
}

fn setResult(_: std.mem.Allocator, m: Mutable) !void {
    m.functions[0].result = 6;
}

fn setSlotSchema(_: std.mem.Allocator, m: Mutable) !void {
    m.functions[0].layout = .{ .slots = &.{ 6, 0, 1, 3, 4, 0 } };
}

fn addScope(_: std.mem.Allocator, m: Mutable) !void {
    m.functions[0].custody = &.{ .{}, .{ .parent = 0 }, .{ .parent = 1 } };
}

fn addEffect(_: std.mem.Allocator, m: Mutable) !void {
    m.functions[1].effects = &.{0};
}

fn moveBlock(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[0].function = 2;
}

fn setCallee(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[7].terminator.call.function = 1;
}

fn setEdgeBlock(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[12].terminator.call.next.block = 7;
}

fn dropInstruction(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[1].instructions = &.{};
}

fn setTerminator(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[5].terminator = .{ .return_value = 0 };
}

fn setOpcode(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 0, 1)).opcode = .less;
}

fn setImmediate(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 3, 0)).immediate = 0;
}

fn setConstantImmediate(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 0, 0)).immediate = 3;
}

fn dropFailures(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 2, 0)).failures = &.{};
}

fn setFault(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 2, 0)).failures = &.{.{ .kind = .arithmetic_overflow, .value = 1 }};
}

fn setFailureValue(arena: std.mem.Allocator, m: Mutable) !void {
    (try m.instruction(arena, 2, 0)).failures = &.{.{ .kind = .division_by_zero, .value = 3 }};
}

fn assignOnEdge(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[0].terminator.branch.when_false.assignments =
        &.{.{ .destination = 1, .source = .{ .slot = 0 } }};
}

fn assignOnCase(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[3].terminator.switch_variant.cases = &.{
        .{ .block = 4 },
        .{ .block = 5, .assignments = &.{.{ .destination = 1, .source = .{ .slot = 0 } }} },
    };
}

fn dropAssignments(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[0].terminator.branch.when_true.assignments = &.{};
}

fn setSource(_: std.mem.Allocator, m: Mutable) !void {
    m.blocks[2].terminator.call.next.assignments =
        &.{.{ .destination = 0, .source = .{ .slot = 1 } }};
}

const inside = [_]Mutation{
    .{ .role = .local, .apply = setLocal },
    .{ .role = .locals, .apply = setLocals },
    .{ .role = .optional_local, .apply = setParent },
    .{ .role = .schema, .apply = setResult },
    .{ .role = .schemas, .apply = setSlotSchema },
    .{ .role = .layout, .apply = setSlotSchema },
    .{ .role = .scopes, .apply = addScope },
    .{ .role = .absent, .apply = addEffect },
    .{ .role = .function, .apply = setCallee },
    .{ .role = .function, .apply = moveBlock },
    .{ .role = .block, .apply = setEdgeBlock },
    .{ .role = .instructions, .apply = dropInstruction },
    .{ .role = .terminator, .apply = setTerminator },
    .{ .role = .opcode, .apply = setOpcode },
    .{ .role = .immediate, .apply = setImmediate },
    .{ .role = .immediate, .apply = setConstantImmediate },
    .{ .role = .failures, .apply = dropFailures },
    .{ .role = .fault, .apply = setFault },
    .{ .role = .constant, .apply = setFailureValue },
    .{ .role = .edge, .apply = assignOnEdge },
    .{ .role = .edges, .apply = assignOnCase },
    .{ .role = .assignments, .apply = dropAssignments },
    .{ .role = .source, .apply = setSource },
};

fn mutated(mutation: Mutation) !?closure.Fingerprint {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const m = try Mutable.init(scratch.allocator());
    try mutation.apply(scratch.allocator(), m);
    return fingerprint(m.program(), 0);
}

test "one mutation of every closure field role changes the fingerprint" {
    const original = (try fingerprint(fixture, 0)).?;
    var covered: std.EnumSet(closure.Role) = .empty;
    for (inside) |mutation| {
        errdefer std.debug.print("role {t}\n", .{mutation.role});
        covered.insert(mutation.role);
        const changed = try mutated(mutation);
        if (changed) |digest| {
            try std.testing.expect(!std.mem.eql(u8, &original, &digest));
        } else try std.testing.expect(mutation.role == .absent or mutation.role == .function);
    }
    try std.testing.expect(covered.eql(.full));
}

test "dropping any hashed role from the fingerprint lets its mutation through" {
    defer closure.Test.skipped = null;
    for (inside) |mutation| {
        if (mutation.role == .absent or mutation.apply == &moveBlock) continue;
        errdefer std.debug.print("role {t}\n", .{mutation.role});
        closure.Test.skipped = mutation.role;
        const original = (try fingerprint(fixture, 0)).?;
        const changed = (try mutated(mutation)).?;
        try std.testing.expectEqualSlices(u8, &original, &changed);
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
    var shared: usize = 0;
    var keys = helper.keyIterator();
    while (keys.next()) |key| shared += @intFromBool(main.contains(key.*));
    try std.testing.expect(helper.count() != 0);
    try std.testing.expect(shared != 0);
}
