const std = @import("std");
const data = @import("horos_data");
const ir = data.activation;
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const verify = @import("verify.zig");
const engine = @import("engine.zig");
const repr = @import("repr.zig");
const base = @import("../base/session.zig");
const a = std.testing.allocator;

const Inputs = enum { distinct, repeated, mixed };

fn chain(arena: std.mem.Allocator, blocks: []ir.Block, suspensions: usize, unit: usize) !void {
    const instruction = try arena.alloc(ir.Instruction, 1);
    instruction[0] = .{ .opcode = .constant, .destination = unit };
    for (0..suspensions) |i| {
        const site = 1 + 2 * i;
        const next: ir.Edge = .{ .block = site + 1 };
        blocks[site] = .{
            .function = 0,
            .instructions = instruction,
            .terminator = if (i % 2 == 0)
                .{ .call = .{ .function = 1, .arguments = &.{}, .next = next } }
            else
                .{ .perform = .{ .effect = 0, .payload = unit, .next = next } },
        };
        blocks[site + 1] = .{ .function = 0, .instructions = &.{}, .terminator = .{
            .jump = .{ .block = site + 2 },
        } };
    }
}

fn fixture(
    arena: std.mem.Allocator,
    width: usize,
    suspensions: usize,
    shape: Inputs,
) ![]const u8 {
    const inputs = try arena.alloc(ir.Id, width);
    const operands = try arena.alloc(ir.Id, width);
    const slots = try arena.alloc(ir.Id, width + 2);
    const moves = try arena.alloc(ir.Assignment, width);
    @memset(slots[0..width], 1);
    slots[width] = 2;
    slots[width + 1] = 0;
    for (inputs, operands, moves, 0..) |*input, *operand, *move, index| {
        input.* = index;
        operand.* = switch (shape) {
            .distinct => index,
            .repeated => 0,
            .mixed => if (index % 3 == 0) 0 else index,
        };
        move.* = .{ .destination = index, .source = .{ .slot = (index + 1) % width } };
    }
    const last = suspensions * 2 + 1;
    const blocks = try arena.alloc(ir.Block, last + 4);
    blocks[0] = .{ .function = 0, .instructions = &.{}, .terminator = .{
        .jump = .{ .block = 1, .assignments = moves },
    } };
    try chain(arena, blocks, suspensions, width + 1);
    blocks[last] = .{ .function = 0, .instructions = &.{}, .terminator = .{ .call = .{
        .function = 2,
        .arguments = inputs,
        .next = .{ .block = last + 1, .assignments = &.{.{
            .destination = width,
            .source = .returned,
        }} },
    } } };
    blocks[last + 1] = .{ .function = 0, .instructions = &.{}, .terminator = .{
        .return_value = width,
    } };
    blocks[last + 2] = .{ .function = 1, .instructions = &.{.{
        .opcode = .constant,
        .destination = 0,
    }}, .terminator = .{ .return_value = 0 } };
    blocks[last + 3] = .{ .function = 2, .instructions = &.{.{
        .opcode = .product,
        .destination = width,
        .operands = operands,
    }}, .terminator = .{ .return_value = width } };
    const layout: ir.Layout = .{ .slots = slots };
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = 2, .failure = 0 },
        .schemas = &.{ .unit, .{ .product = &.{3} }, .{ .product = slots[0..width] }, .u8 },
        .constants = &.{.{ .schema = 0, .bytes = &.{} }},
        .effects = &.{.{ .identity = "wide", .payload = 0, .result = 0 }},
        .functions = &.{
            .{ .entry = 0, .inputs = inputs, .layout = layout, .result = 2, .effects = &.{0} },
            .{ .entry = last + 2, .inputs = &.{}, .layout = .{ .slots = &.{0} }, .result = 0 },
            .{ .entry = last + 3, .inputs = inputs, .layout = layout, .result = 2 },
        },
        .blocks = blocks,
    };
    return data.program_image.encodeAlloc(arena, .unhinted(program));
}

fn compare(arena: std.mem.Allocator, compiled: *lower.Compiled, image: []const u8, n: usize) !void {
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(a, compiled, &heap, .{ .registers = 2048, .frames = 4 });
    defer machine.deinit();
    const inputs = try arena.alloc(repr.Native, n);
    const bytes = try arena.alloc(u8, n);
    for (inputs, bytes, 0..) |*input, *byte, index| {
        byte.* = @truncate(index);
        input.* = .{
            .schema = 1,
            .word = try machine.values.product(&.{.{ .schema = 3, .word = byte.* }}),
        };
    }
    if (n > kci.operands_max) {
        try std.testing.expectEqual(n, machine.word_scratch.overflow.len);
        try std.testing.expectEqual(n, machine.operand_scratch.overflow.len);
    } else {
        try std.testing.expectEqual(kci.operands_max, machine.word_scratch.common.len);
        try std.testing.expectEqual(kci.operands_max, machine.operand_scratch.common.len);
    }
    if (n > lower.moves_max) {
        try std.testing.expectEqual(n, machine.move_scratch.overflow.len);
    } else try std.testing.expectEqual(lower.moves_max, machine.move_scratch.common.len);
    try machine.start(0, inputs);
    var reference = try base.Session.initImage(a, image, bytes, .{
        .effects = compiled.program.effects,
    });
    defer reference.deinit();
    var native = try machine.run(1024);
    var outcome = try reference.run(null);
    while (outcome == .requested) {
        try std.testing.expect(native == .requested);
        const request = outcome.requested;
        try std.testing.expectEqual(request.effect, native.requested.effect);
        const parked = machine.spillsAt(machine.depth);
        try std.testing.expectEqual(n, parked.count());
        for (0..n) |slot| try std.testing.expect(parked.contains(slot));
        try reference.replyBridge(reference.program_identity, request.effect, &.{});
        try machine.reply(.{ .schema = 0, .word = 0 });
        native = try machine.run(1024);
        outcome = try reference.run(null);
    }
    try std.testing.expect(native == .completed and outcome == .completed);
    const expected = try reference.bytes(&outcome.completed);
    try std.testing.expectEqual(n, expected.len);
    for (expected, 0..) |byte, i| try std.testing.expectEqual(
        byte,
        repr.member(repr.member(native.completed.word, i, false), 0, false),
    );
    try std.testing.expectEqual(reference.transitions, machine.transitions);
    machine.values.release(native.completed);
    try std.testing.expectEqual(0, heap.live_cells);
}

fn qualify(width: usize, shape: Inputs) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const sites = 24;
    const bytes = try fixture(arena.allocator(), width, sites, shape);
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    if (width > 256) try std.testing.expectError(
        error.LimitExceeded,
        lower.compile(a, admitted, .{ .moves = 256 }),
    );
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var at: verify.Diagnostic = .{};
    const report = try verify.validate(a, .of(compiled), &at);
    try std.testing.expectEqual(width, compiled.image.operands_max);
    try std.testing.expectEqual(width, compiled.image.moves_max);
    try std.testing.expectEqual(width * 2, compiled.image.indices.len);
    try std.testing.expectEqual(width * 2, compiled.image.operands.len);
    const drops: usize = switch (shape) {
        .distinct => 0,
        .repeated => width,
        .mixed => (width - 1) / 3 + 1,
    };
    try std.testing.expectEqual(drops, compiled.image.drops.len);
    try std.testing.expectEqual(width * 5, compiled.work.operand_visits);
    try std.testing.expectEqual(width * 5, report.work.operand_visits);
    try std.testing.expect(compiled.work.live_members <= width * 3 + sites * 9 + 3);
    try std.testing.expect(report.work.live_members <= width * 3 + sites * 9 + 3);
    if (width + 2 > 256) {
        try std.testing.expect(compiled.work.live_members <= 2);
        try std.testing.expect(report.work.live_members <= 2);
        for (compiled.image.edges) |edge| try std.testing.expectEqual(0, edge.drops.len);
    }
    try std.testing.expectEqual(width, compiled.image.moves.len);
    for (0..sites) |site| {
        const block: u32 = @intCast(1 + site * 2);
        const row = compiled.spills(block);
        try std.testing.expectEqual(width, row.count());
        try std.testing.expectEqual(compiled.anchored[1], row.root);
        try std.testing.expectEqual(block + 1, compiled.image.terminator(block).spill);
    }
    const term = compiled.image.blocks[3].terminator();
    @constCast(compiled.image.ops)[term].spill = 2;
    try std.testing.expectError(error.InvalidTranslation, verify.validate(a, .of(compiled), &at));
    try std.testing.expectEqual(.spill, at.reason);
    @constCast(compiled.image.ops)[term].spill = 4;
    try compare(arena.allocator(), compiled, bytes, width);
}

test "wide products calls and cyclic moves share suspension rows and execute the base result" {
    for ([_]usize{ 64, 65, 128, 256, 384 }) |width| {
        for (std.enums.values(Inputs)) |shape| try qualify(width, shape);
    }
}

fn switchImage(arena: std.mem.Allocator, width: usize, cases: usize) ![]const u8 {
    const slots = try arena.alloc(ir.Id, width + 2);
    @memset(slots[0..width], 1);
    slots[width..][0..2].* = .{ 2, 3 };
    const inputs = try arena.alloc(ir.Id, width + 1);
    for (inputs, 0..) |*input, i| input.* = i;
    const variants = try arena.alloc(ir.Id, cases);
    @memset(variants, 0);
    const edges = try arena.alloc(ir.Edge, cases);
    for (edges, 0..) |*edge, i| edge.* = .{ .block = 1 + i % 3 };
    var blocks: [4]ir.Block = undefined;
    blocks[0] = .{ .function = 0, .instructions = &.{}, .terminator = .{ .switch_variant = .{
        .value = width,
        .cases = edges,
    } } };
    for (blocks[1..], 0..) |*block, arm| {
        const args = try arena.dupe(ir.Id, inputs[0..width]);
        for (args, 0..) |*slot, i| {
            if (arm == 0 and i % 4 == 3) slot.* = 0;
            if (arm == 1 and i % 4 == 1) slot.* = 2;
        }
        const inst = try arena.alloc(ir.Instruction, 1);
        inst[0] = .{ .opcode = .product, .destination = width + 1, .operands = args };
        block.* = .{ .function = 0, .instructions = inst, .terminator = .{
            .return_value = width + 1,
        } };
    }
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = 3, .failure = 0 },
        .schemas = &.{ .unit, .bytes, .{ .sum = variants }, .{ .product = slots[0..width] } },
        .constants = &.{},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = inputs,
            .result = 3,
            .layout = .{ .slots = slots },
        }},
        .blocks = &blocks,
    };
    return data.program_image.encodeAlloc(arena, .unhinted(program));
}

fn switchFan(arena: std.mem.Allocator, width: usize, cases: usize) ![2]kci.Work {
    const bytes = try switchImage(arena, width, cases);
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    const quarter = width / 4;
    const drop_count: u32 = @intCast(2 * quarter + 2);
    try std.testing.expectError(
        error.LimitExceeded,
        lower.compile(a, admitted, .{ .drops = drop_count - 1 }),
    );
    const compiled = try lower.compile(a, admitted, .{ .drops = drop_count });
    defer compiled.deinit();
    var diagnostic: verify.Diagnostic = .{};
    const checked = try verify.validate(a, .of(compiled), &diagnostic);
    const image = compiled.image;
    try std.testing.expectEqual(cases, image.edges.len);
    try std.testing.expectEqual(drop_count, image.drops.len);
    for (image.edges, 0..) |edge, i| {
        const arm = i % 3;
        const expected: usize = if (arm == 2) 0 else quarter;
        try std.testing.expectEqual(expected, edge.drops.len);
        if (expected == 0) continue;
        try std.testing.expectEqual(image.edges[arm].drops, edge.drops);
        const offset: usize = if (arm == 0) 3 else 1;
        for (edge.drops.of(kci.Drop, image.drops), 0..) |drop, j| {
            try std.testing.expectEqual(j * 4 + offset, drop.slot);
            try std.testing.expectEqual(1, drop.schema);
        }
    }
    const results = [2]kci.Work{ compiled.work, checked.work };
    for (results) |work| {
        try std.testing.expect(work.live_members <= 2 * quarter + 3);
        try std.testing.expect(work.edge_visits <= 8 * (width + cases + image.drops.len));
        try std.testing.expect(work.set_visits <= 24 * (width + cases + image.drops.len));
    }
    try corruptFan(compiled);
    return results;
}

fn rejectsDrop(compiled: *lower.Compiled, field: anytype, replacement: @TypeOf(field.*)) !void {
    const old = field.*;
    field.* = replacement;
    defer field.* = old;
    var diagnostic: verify.Diagnostic = .{};
    try std.testing.expectError(
        error.InvalidTranslation,
        verify.validate(a, .of(compiled), &diagnostic),
    );
    try std.testing.expectEqual(0, diagnostic.block);
}

fn corruptFan(compiled: *lower.Compiled) !void {
    const edges = @constCast(compiled.image.edges);
    const drops = @constCast(compiled.image.drops);
    const first = edges[0].drops;
    const drop = &drops[first.start];
    try rejectsDrop(compiled, &drop.slot, drop.slot - 1);
    try rejectsDrop(compiled, &drop.schema, 0);
    try rejectsDrop(compiled, drop, drops[first.start + 1]);
    try rejectsDrop(compiled, &edges[3].drops.len, first.len - 1);
    try rejectsDrop(compiled, &edges[2].drops, first);
    try rejectsDrop(compiled, &edges[3].drops, edges[1].drops);
}

test "wide switch fans share drop lists and bound work independently of pass-through slots" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try switchFan(arena.allocator(), 128, 128);
    const extra = 192;
    const few = try switchFan(arena.allocator(), 1024, 24);
    const many = try switchFan(arena.allocator(), 1024, 24 + extra);
    for (few, many) |base_work, fan_work| {
        try std.testing.expectEqual(base_work.operand_visits, fan_work.operand_visits);
        try std.testing.expectEqual(base_work.live_members, fan_work.live_members);
        try std.testing.expect(fan_work.set_visits <= base_work.set_visits + 6 * extra);
        try std.testing.expect(fan_work.edge_visits <= base_work.edge_visits + 8 * extra);
    }
}

test "compiled table extents check the final u32 entry before addition" {
    const max = std.math.maxInt(u32);
    try std.testing.expectEqual(max, try kci.extent(max - 1, 1));
    try std.testing.expectError(error.LimitExceeded, kci.extent(max, 1));
    try std.testing.expectError(error.DepthExhausted, engine.Engine.within(1, 1, 1 << 32, max));
}

test "a wide branch releases exactly the untaken predecessor values" {
    const width = 257;
    var slots: [width]ir.Id = @splat(2);
    slots[0..3].* = .{ 0, 1, 1 };
    const program: ir.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 2 },
        .schemas = &.{ .boolean, .{ .product = &.{3} }, .unit, .u8 },
        .constants = &.{},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{ 0, 1, 2 },
            .layout = .{ .slots = &slots },
            .result = 1,
        }},
        .blocks = &.{
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .branch = .{
                .condition = 0,
                .when_true = .{ .block = 1 },
                .when_false = .{ .block = 2 },
            } } },
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 1 } },
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 2 } },
        },
    };
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const image = try data.program_image.encodeAlloc(arena.allocator(), .unhinted(program));
    const admitted = try data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var at: verify.Diagnostic = .{};
    _ = try verify.validate(a, .of(compiled), &at);
    for ([_]u8{ 0, 1 }) |condition| {
        var heap: repr.Heap = .{ .backing = a };
        defer heap.deinit();
        const limits: engine.Limits = .{ .registers = width, .frames = 1 };
        var machine = try engine.Engine.init(a, compiled, &heap, limits);
        defer machine.deinit();
        const left = try machine.values.product(&.{.{ .schema = 3, .word = 42 }});
        const right = try machine.values.product(&.{.{ .schema = 3, .word = 8 }});
        try machine.start(0, &.{
            .{ .schema = 0, .word = condition },
            .{ .schema = 1, .word = left },
            .{ .schema = 1, .word = right },
        });
        const value = (try machine.run(8)).completed;
        var reference = try base.Session.initImage(a, image, &.{ condition, 42, 8 }, .{});
        defer reference.deinit();
        const expected = (try reference.run(null)).completed;
        const encoded = try reference.bytes(&expected);
        try std.testing.expectEqual(encoded[0], repr.member(value.word, 0, false));
        try std.testing.expectEqual(1, heap.live_cells);
        machine.values.release(value);
        try std.testing.expectEqual(0, heap.live_words);
    }
}
