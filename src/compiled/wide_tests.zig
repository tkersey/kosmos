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
    if (width + 2 > kci.inline_slots) {
        try std.testing.expect(compiled.work.live_members <= 2);
        try std.testing.expect(report.work.live_members <= 2);
        const edge = &@constCast(compiled.image.edges)[0];
        try std.testing.expectEqual(1, edge.drop_block);
        edge.drop_block = 0;
        const altered = verify.validate(a, .of(compiled), &at);
        try std.testing.expectError(error.InvalidTranslation, altered);
        edge.drop_block = 1;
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

test "edges expand within eight live slots of the fewest assignments and count at most nine past" {
    var pool: data.analysis_sets.Pool = .{ .allocator = a, .limit = kci.inline_slots };
    defer pool.deinit();
    const assignment: ir.Assignment = .{ .destination = 0, .source = .{ .slot = 1 } };
    const three: [3]ir.Assignment = @splat(assignment);
    const branch: ir.Terminator = .{ .branch = .{
        .condition = 0,
        .when_true = .{ .block = 1, .assignments = &three },
        .when_false = .{ .block = 2, .assignments = three[0..2] },
    } };
    const cases = [_]struct { live: u64, slots: usize, expanded: bool, visits: u64 }{
        .{ .live = 10, .slots = kci.inline_slots, .expanded = true, .visits = 10 },
        .{ .live = 11, .slots = kci.inline_slots, .expanded = false, .visits = 11 },
        .{ .live = 200, .slots = kci.inline_slots, .expanded = false, .visits = 11 },
        .{ .live = 2, .slots = kci.inline_slots + 1, .expanded = false, .visits = 0 },
    };
    for (cases) |case| {
        var work: kci.Work = .{};
        const live = try pool.run(0, case.live);
        try std.testing.expectEqual(
            case.expanded,
            lower.expandEdges(branch, case.slots, &pool, live, &work),
        );
        try std.testing.expectEqual(case.visits, work.live_members);
    }
    var returned: kci.Work = .{};
    const wide = try pool.run(0, 200);
    try std.testing.expect(lower.expandEdges(.{ .return_value = 0 }, 200, &pool, wide, &returned));
    try std.testing.expectEqual(0, returned.live_members);
}

test "compiled table extents check the final u32 entry before addition" {
    const max = std.math.maxInt(u32);
    try std.testing.expectEqual(max, try kci.extent(max - 1, 1));
    try std.testing.expectError(error.LimitExceeded, kci.extent(max, 1));
    try std.testing.expectError(error.DepthExhausted, engine.Engine.within(1, 1, 1 << 32, max));
}

test "a wide branch releases exactly the untaken predecessor values" {
    const width = kci.inline_slots + 1;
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
