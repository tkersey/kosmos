// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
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

pub fn returned(block: p.Id) ir.Edge {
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

pub const fixture: ir.Program = .{
    .roots = .{ .entry = 0, .result = 0, .failure = 0 },
    .schemas = &schemas,
    .constants = &constants,
    .effects = &.{},
    .functions = &functions,
    .blocks = &blocks,
};

pub fn fingerprint(program: ir.Program, root: p.Id) !?closure.Fingerprint {
    var context = try closure.Context.init(a, program);
    defer context.deinit();
    var walked: closure.Closure = undefined;
    return context.fingerprint(root, &walked);
}

pub const Mutable = struct {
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

    pub fn instruction(
        self: Mutable,
        arena: std.mem.Allocator,
        b: usize,
        i: usize,
    ) !*ir.Instruction {
        const copied = try arena.dupe(ir.Instruction, self.blocks[b].instructions);
        self.blocks[b].instructions = copied;
        return &copied[i];
    }
};

pub const Mutation = struct {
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

pub const inside = [_]Mutation{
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

pub fn mutated(mutation: Mutation) !?closure.Fingerprint {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const m = try Mutable.init(scratch.allocator());
    try mutation.apply(scratch.allocator(), m);
    return fingerprint(m.program(), 0);
}

pub fn rolesChange() !void {
    const original = (try fingerprint(fixture, 0)) orelse return error.RoleUnhashed;
    var covered: std.EnumSet(closure.Role) = .empty;
    for (inside) |mutation| {
        covered.insert(mutation.role);
        if (try mutated(mutation)) |digest| {
            if (std.mem.eql(u8, &original, &digest)) return error.RoleUnhashed;
        } else if (mutation.role != .absent and mutation.role != .function) {
            return error.RoleUnhashed;
        }
    }
    if (!covered.eql(.full)) return error.RoleUncovered;
}
