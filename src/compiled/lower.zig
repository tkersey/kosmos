// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const sets = data.analysis_sets;
const ops = @import("../base/ops.zig");
const profile = @import("../base/profile.zig");
const kci = @import("kci.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");

pub const Error = codec.Error || profile.Error || sets.Error ||
    data.program_image.Error || error{ UnsupportedBaseOperation, LivenessShape, LimitExceeded };

pub const moves_max = 256;

pub const Limits = struct {
    functions: u32 = 1 << 16,
    blocks: u32 = 1 << 20,
    slots: u32 = 1 << 16,
    ops: u32 = 1 << 22,
    moves: u32 = moves_max,
};

pub const positions: [kci.operands_max]p.Id = identity: {
    var result: [kci.operands_max]p.Id = undefined;
    for (&result, 0..) |*position, index| position.* = index;
    break :identity result;
};

pub const Compiled = struct {
    catalog: repr.Catalog,
    program: ir.Program,
    facts: data.activation_flow.View,
    image: kci.Image,
    constants: []const repr.Word,

    pub fn deinit(self: *Compiled) void {
        const owned: *Owned = @fieldParentPtr("compiled", self);
        const allocator = owned.arena.child_allocator;
        owned.arena.deinit();
        allocator.destroy(owned);
    }

    pub fn representation(self: *const Compiled, heap: *repr.Heap) repr.Repr {
        return .{
            .schemas = self.program.schemas,
            .catalog = &self.catalog,
            .heap = heap,
            .constants = self.constants,
            .literals = self.program.constants,
        };
    }
};

pub fn compile(
    allocator: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    limits: Limits,
) Error!*Compiled {
    var block: ?p.Id = null;
    return compileAt(allocator, admitted, limits, &block);
}

pub fn compileAt(
    allocator: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    limits: Limits,
    block: *?p.Id,
) Error!*Compiled {
    block.* = null;
    const program = admitted.program();
    _ = try profile.check(admitted, .{ .effects = program.effects });
    if (program.roots.entry >= program.functions.len) return error.LivenessShape;
    const entry = program.functions[@intCast(program.roots.entry)];
    if (entry.inputs.len > kci.operands_max) {
        block.* = entry.entry;
        return error.LimitExceeded;
    }
    if (program.functions.len > limits.functions or program.blocks.len > limits.blocks)
        return error.LimitExceeded;
    const owned = try allocator.create(Owned);
    errdefer allocator.destroy(owned);
    owned.arena = .init(allocator);
    errdefer owned.arena.deinit();
    const arena = owned.arena.allocator();
    const self = &owned.compiled;
    self.* = .{
        .catalog = try repr.Catalog.init(arena, program.schemas, admitted.schemaFacts().minimum),
        .program = program,
        .facts = undefined,
        .image = undefined,
        .constants = &.{},
    };
    const analysis = try admitted.analysis(arena);
    self.facts = analysis.facts;
    self.image = try build(allocator, arena, program, analysis.facts, &self.catalog, limits, block);
    self.constants = try constants(arena, self);
    self.facts.pool.allocator = .failing;
    return self;
}

const Owned = struct { arena: std.heap.ArenaAllocator, compiled: Compiled };

fn constants(arena: std.mem.Allocator, compiled: *const Compiled) Error![]const repr.Word {
    const literals = compiled.program.constants;
    const result = try arena.alloc(repr.Word, literals.len);
    var heap: repr.Heap = .{ .backing = arena, .mortal = false };
    var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = &heap };
    defer decoder.deinit();
    for (literals, result) |literal, *word| {
        if (literal.schema >= compiled.catalog.layouts.len) return error.LivenessShape;
        word.* = try decoder.decode(literal.schema, literal.bytes);
    }
    return result;
}

fn build(
    scratch: std.mem.Allocator,
    arena: std.mem.Allocator,
    program: ir.Program,
    facts: data.activation_flow.View,
    catalog: *const repr.Catalog,
    limits: Limits,
    refused: *?p.Id,
) Error!kci.Image {
    var slots_max: usize = 0;
    for (program.functions) |function| {
        errdefer refused.* = function.entry;
        slots_max = @max(slots_max, function.layout.slots.len);
        if (slots_max > limits.slots) return error.LimitExceeded;
    }
    var b: Builder = .{
        .allocator = scratch,
        .program = program,
        .pool = facts.pool,
        .live = facts.live,
        .catalog = catalog,
        .limits = limits,
        .uses = try arena.alloc(u32, slots_max),
    };
    defer b.deinit();
    const bitsets = .{ "before", "after", "target", "assigned", "keep", "taken", "extended" };
    inline for (bitsets ++ .{"marks"}) |name|
        @field(b, name) = try .initEmpty(arena, slots_max);
    try b.reserve();
    const blocks = try arena.alloc(kci.Block, program.blocks.len);
    for (program.blocks, blocks, 0..) |block, *lowered, id| {
        errdefer refused.* = id;
        lowered.* = .{
            .ip = @intCast(b.ops.items.len),
            .charge = @intCast(block.instructions.len + 1),
        };
        try b.lowerBlock(id, block);
        if (b.ops.items.len > limits.ops) return error.LimitExceeded;
    }
    try guard(program, facts.live, blocks, refused);
    const functions = try arena.alloc(kci.Function, program.functions.len);
    for (program.functions, functions) |function, *lowered| {
        errdefer refused.* = function.entry;
        lowered.* = try b.entry(function);
    }
    return .{
        .ops = try arena.dupe(kci.Op, b.ops.items),
        .blocks = blocks,
        .functions = functions,
        .edges = try arena.dupe(kci.Edge, b.edges.items),
        .moves = try arena.dupe(kci.Move, b.moves.items),
        .drops = try arena.dupe(kci.Drop, b.drops.items),
        .operands = try arena.dupe(kci.Operand, b.operands.items),
        .indices = try arena.dupe(u32, b.indices.items),
        .sources = try arena.dupe(*const ir.Instruction, b.sources.items),
        .entry = @intCast(program.roots.entry),
        .slots_max = @intCast(slots_max),
        .moves_max = b.moves_max,
    };
}

const Bits = std.DynamicBitSetUnmanaged;

pub fn successors(terminator: ir.Terminator, pair: *[2]ir.Edge) []const ir.Edge {
    switch (terminator) {
        .jump, .yield_value => |next| pair[0] = next,
        .branch => |branch| {
            pair.* = .{ branch.when_true, branch.when_false };
            return pair;
        },
        .switch_variant => |selected| return selected.cases,
        .unpack_product => |unpack| pair[0] = unpack.next,
        .call => |call| pair[0] = call.next,
        .perform => |perform| pair[0] = perform.next,
        else => return &.{},
    }
    return pair[0..1];
}

fn guard(
    program: ir.Program,
    live: []const []const sets.Root,
    blocks: []kci.Block,
    refused: *?p.Id,
) Error!void {
    for (program.functions) |function| {
        errdefer refused.* = function.entry;
        if (function.entry >= blocks.len) return error.LivenessShape;
        blocks[@intCast(function.entry)].guard = true;
    }
    var scratch: [2]ir.Edge = undefined;
    for (program.blocks, 0..) |block, id| {
        errdefer refused.* = id;
        if (live[id].len == 0) continue;
        for (successors(block.terminator, &scratch)) |next| {
            if (next.block >= blocks.len) return error.LivenessShape;
            if (next.block <= id) blocks[@intCast(next.block)].guard = true;
        }
    }
}

const Builder = struct {
    allocator: std.mem.Allocator,
    program: ir.Program,
    pool: *sets.Pool,
    live: []const []const sets.Root,
    catalog: *const repr.Catalog,
    limits: Limits,
    uses: []u32,
    layout: []const p.Id = &.{},
    function: usize = 0,
    moves_max: u32 = 0,
    before: Bits = .{},
    after: Bits = .{},
    target: Bits = .{},
    assigned: Bits = .{},
    keep: Bits = .{},
    taken: Bits = .{},
    extended: Bits = .{},
    marks: Bits = .{},
    ops: std.ArrayList(kci.Op) = .empty,
    edges: std.ArrayList(kci.Edge) = .empty,
    moves: std.ArrayList(kci.Move) = .empty,
    drops: std.ArrayList(kci.Drop) = .empty,
    operands: std.ArrayList(kci.Operand) = .empty,
    indices: std.ArrayList(u32) = .empty,
    sources: std.ArrayList(*const ir.Instruction) = .empty,
    cases: std.ArrayList(u32) = .empty,

    fn deinit(self: *Builder) void {
        inline for (.{
            "ops",
            "edges",
            "moves",
            "drops",
            "operands",
            "indices",
            "sources",
            "cases",
        }) |name|
            @field(self, name).deinit(self.allocator);
    }

    fn reserve(self: *Builder) Error!void {
        var instructions: usize = 0;
        var operands: usize = 0;
        for (self.program.blocks) |block| {
            instructions += block.instructions.len;
            for (block.instructions) |instruction| operands += instruction.operands.len;
        }
        try self.ops.ensureTotalCapacityPrecise(
            self.allocator,
            instructions + self.program.blocks.len,
        );
        try self.sources.ensureTotalCapacityPrecise(self.allocator, instructions);
        try self.operands.ensureTotalCapacity(self.allocator, operands);
    }

    fn lowerBlock(self: *Builder, id: usize, block: ir.Block) Error!void {
        if (block.function >= self.program.functions.len) return error.LivenessShape;
        self.function = @intCast(block.function);
        self.layout = self.program.functions[self.function].layout.slots;
        if (id >= self.live.len) return error.LivenessShape;
        if (self.live[id].len == 0) return;
        if (self.live[id].len != block.instructions.len + 1) return error.LivenessShape;
        for (block.instructions, 0..) |*instruction, position|
            try self.lowerInstruction(id, position, instruction, block.instructions.len);
        try self.load(&self.before, self.live[id][block.instructions.len]);
        var terminator = try self.lowerTerminator(block.terminator);
        terminator.block = @intCast(id);
        try self.ops.append(self.allocator, terminator);
    }

    fn load(self: *Builder, bits: *Bits, root: sets.Root) Error!void {
        bits.unsetAll();
        var members = self.pool.iterator(root);
        while (members.next()) |member| {
            if (member >= self.layout.len) return error.LivenessShape;
            bits.set(@intCast(member));
        }
    }

    fn slot(self: *const Builder, raw: p.Id) Error!u32 {
        if (raw >= self.layout.len) return error.LivenessShape;
        return @intCast(raw);
    }

    fn read(self: *const Builder, raw: p.Id) Error!u32 {
        const result = try self.slot(raw);
        if (!self.before.isSet(result)) return error.LivenessShape;
        return result;
    }

    fn schema(self: *const Builder, s: u32) u32 {
        return @intCast(self.layout[s]);
    }

    fn counted(self: *const Builder, s: u32) bool {
        return self.catalog.counted(self.layout[s]);
    }

    fn drop(self: *Builder, s: u32) Error!void {
        if (!self.counted(s)) return;
        try self.drops.append(self.allocator, .{ .slot = s, .schema = self.schema(s) });
    }

    fn range(start: usize, end: usize) kci.Range {
        return .{ .start = @intCast(start), .len = @intCast(end - start) };
    }

    fn dying(self: *const Builder, s: u32, destination: u32) bool {
        return self.before.isSet(s) and (!self.after.isSet(s) or s == destination);
    }

    fn lowerInstruction(
        self: *Builder,
        block: usize,
        position: usize,
        source: *const ir.Instruction,
        length: usize,
    ) Error!void {
        const code = kci.fromOpcode(source.opcode) orelse return error.UnsupportedBaseOperation;
        if (source.operands.len > kci.operands_max) return error.LimitExceeded;
        try self.load(&self.before, self.live[block][position]);
        try self.load(&self.after, self.live[block][position + 1]);
        const destination = try self.slot(source.destination);
        const start = self.operands.items.len;
        for (source.operands, 0..) |raw, k| {
            const s = try self.read(raw);
            const owned = kci.consumes(code, k) and self.dying(s, destination) and
                std.mem.count(p.Id, source.operands, &.{raw}) == 1;
            try self.operands.append(self.allocator, .{
                .slot = s,
                .schema = self.schema(s),
                .owned = owned,
            });
        }
        const lowered = self.operands.items[start..];
        const drop_start = self.drops.items.len;
        var members = self.before.iterator(.{});
        while (members.next()) |member| {
            const s: u32 = @intCast(member);
            if (!self.dying(s, destination) or ownedIn(lowered, s)) continue;
            try self.drop(s);
        }
        try self.sources.append(self.allocator, source);
        try self.ops.append(self.allocator, .{
            .code = code,
            .class = kci.classify(
                self.catalog,
                self.program.constants.len,
                code,
                lowered,
                self.schema(destination),
                source.immediate,
            ),
            .immediate = source.immediate,
            .dead = !self.after.isSet(destination),
            .slot = destination,
            .schema = self.schema(destination),
            .operands = range(start, self.operands.items.len),
            .drops = range(drop_start, self.drops.items.len),
            .instruction = @intCast(self.sources.items.len - 1),
            .refund = @intCast(length - position),
        });
    }

    fn ownedIn(lowered: []const kci.Operand, s: u32) bool {
        for (lowered) |operand| if (operand.owned and operand.slot == s) return true;
        return false;
    }

    fn lowerTerminator(self: *Builder, terminator: ir.Terminator) Error!kci.Op {
        return switch (terminator) {
            .return_value => |s| self.returning(.return_value, s),
            .fail => |s| self.returning(.fail, s),
            .jump => |e| .{ .code = .jump, .target = try self.edge(&self.before, e, null, null) },
            .yield_value => |e| .{
                .code = .yield_value,
                .target = try self.edge(&self.before, e, null, null),
            },
            .branch => |branch| self.branching(branch),
            .switch_variant => |selected| self.switching(selected),
            .unpack_product => |unpack| self.unpacking(unpack),
            .call => |call| self.calling(call),
            .perform => |perform| self.performing(perform),
            else => error.UnsupportedBaseOperation,
        };
    }

    fn returning(self: *Builder, code: kci.Code, raw: p.Id) Error!kci.Op {
        const s = try self.read(raw);
        const drop_start = self.drops.items.len;
        var members = self.before.iterator(.{});
        while (members.next()) |member| if (member != s) try self.drop(@intCast(member));
        return .{
            .code = code,
            .slot = s,
            .schema = self.schema(s),
            .drops = range(drop_start, self.drops.items.len),
        };
    }

    fn branching(self: *Builder, branch: @FieldType(ir.Terminator, "branch")) Error!kci.Op {
        const condition = try self.read(branch.condition);
        return .{
            .code = .branch,
            .slot = condition,
            .schema = self.schema(condition),
            .target = try self.edge(&self.before, branch.when_true, null, null),
            .alternate = try self.edge(&self.before, branch.when_false, null, null),
        };
    }

    fn switching(
        self: *Builder,
        selected: @FieldType(ir.Terminator, "switch_variant"),
    ) Error!kci.Op {
        const s = try self.read(selected.value);
        const layout = self.catalog.layouts[self.layout[s]];
        if (layout.kind != .sum and layout.kind != .tag) return error.LivenessShape;
        if (selected.cases.len != layout.children.len) return error.LivenessShape;
        const scrutinee: ?u32 = if (layout.kind == .sum) s else null;
        self.cases.clearRetainingCapacity();
        for (selected.cases, layout.children) |case, child|
            try self.cases.append(
                self.allocator,
                try self.edge(&self.before, case, child, scrutinee),
            );
        const start = self.indices.items.len;
        try self.indices.appendSlice(self.allocator, self.cases.items);
        return .{
            .code = .switch_variant,
            .slot = s,
            .schema = self.schema(s),
            .list = range(start, self.indices.items.len),
        };
    }

    fn unpacking(
        self: *Builder,
        unpack: @FieldType(ir.Terminator, "unpack_product"),
    ) Error!kci.Op {
        const s = try self.read(unpack.value);
        const layout = self.catalog.layouts[self.layout[s]];
        if (layout.kind != .product and layout.kind != .empty) return error.LivenessShape;
        if (unpack.destinations.len != layout.children.len) return error.LivenessShape;
        self.extended.unsetAll();
        self.extended.setUnion(self.before);
        const start = self.indices.items.len;
        for (unpack.destinations) |raw| {
            const destination = try self.slot(raw);
            if (self.extended.isSet(destination)) return error.LivenessShape;
            self.extended.set(destination);
            try self.indices.append(self.allocator, destination);
        }
        const scrutinee: ?u32 = if (layout.kind == .product) s else null;
        return .{
            .code = .unpack_product,
            .slot = s,
            .schema = self.schema(s),
            .list = range(start, self.indices.items.len),
            .target = try self.edge(&self.extended, unpack.next, null, scrutinee),
        };
    }

    fn calling(self: *Builder, call: @FieldType(ir.Terminator, "call")) Error!kci.Op {
        if (call.function >= self.program.functions.len) return error.LivenessShape;
        const callee = self.program.functions[@intCast(call.function)];
        if (call.arguments.len != callee.inputs.len) return error.LivenessShape;
        if (call.arguments.len > kci.operands_max) return error.LimitExceeded;
        try self.retain(call.next);
        self.taken.unsetAll();
        const start = self.operands.items.len;
        for (call.arguments) |raw| {
            const s = try self.read(raw);
            const take = !self.keep.isSet(s) and !self.taken.isSet(s);
            if (take) self.taken.set(s);
            try self.operands.append(self.allocator, .{
                .slot = s,
                .schema = self.schema(s),
                .owned = take,
            });
        }
        const drop_start = self.drops.items.len;
        var members = self.before.iterator(.{});
        while (members.next()) |member| {
            if (self.keep.isSet(member) or self.taken.isSet(member)) continue;
            try self.drop(@intCast(member));
        }
        const tail = ops.isTail(self.program, call.next);
        return .{
            .code = if (tail) .tail_call else .call,
            .guard = true,
            .target = @intCast(call.function),
            .operands = range(start, self.operands.items.len),
            .drops = range(drop_start, self.drops.items.len),
            .alternate = if (tail) 0 else try self.edge(&self.keep, call.next, callee.result, null),
            .list = if (tail) .{} else try self.spills(),
        };
    }

    fn performing(self: *Builder, perform: ir.Perform) Error!kci.Op {
        if (perform.effect >= self.program.effects.len) return error.LivenessShape;
        const effect = self.program.effects[@intCast(perform.effect)];
        const payload = try self.read(perform.payload);
        try self.retain(perform.next);
        const drop_start = self.drops.items.len;
        var members = self.before.iterator(.{});
        while (members.next()) |member| {
            if (!self.keep.isSet(member)) try self.drop(@intCast(member));
        }
        return .{
            .code = .perform,
            .slot = payload,
            .schema = self.schema(payload),
            .drops = range(drop_start, self.drops.items.len),
            .target = @intCast(perform.effect),
            .alternate = try self.edge(&self.keep, perform.next, effect.result, null),
            .list = try self.spills(),
        };
    }

    fn spills(self: *Builder) Error!kci.Range {
        const start = self.indices.items.len;
        var members = self.keep.iterator(.{});
        while (members.next()) |member| try self.indices.append(self.allocator, @intCast(member));
        return range(start, self.indices.items.len);
    }

    fn successor(self: *Builder, raw: p.Id) Error!usize {
        if (raw >= self.program.blocks.len) return error.LivenessShape;
        const block: usize = @intCast(raw);
        if (self.program.blocks[block].function != self.function) return error.LivenessShape;
        if (self.live[block].len == 0) return error.LivenessShape;
        return block;
    }

    fn retain(self: *Builder, next: ir.Edge) Error!void {
        _ = try self.successor(next.block);
        try self.load(&self.keep, try ops.retained(self.pool, self.live, next));
    }

    fn edge(
        self: *Builder,
        available: *const Bits,
        next: ir.Edge,
        result: ?p.Id,
        scrutinee: ?u32,
    ) Error!u32 {
        const block = try self.successor(next.block);
        try self.load(&self.target, self.live[block][0]);
        @memset(self.uses[0..self.layout.len], 0);
        self.assigned.unsetAll();
        for (next.assignments) |assignment| self.assigned.set(
            try self.slot(assignment.destination),
        );
        var live = self.target.iterator(.{});
        while (live.next()) |member| {
            if (self.assigned.isSet(member)) continue;
            if (!available.isSet(member)) return error.LivenessShape;
            self.uses[member] = 1;
        }
        const move_start = self.moves.items.len;
        const returned_uses = try self.assign(available, next.assignments, result);
        const moved = self.moves.items.len - move_start;
        if (moved > self.limits.moves) return error.LimitExceeded;
        self.moves_max = @max(self.moves_max, @as(u32, @intCast(moved)));
        const drop_start = self.drops.items.len;
        var consume = false;
        var members = available.iterator(.{});
        while (members.next()) |member| {
            const s: u32 = @intCast(member);
            if (self.uses[s] != 0 or !self.counted(s)) continue;
            if (scrutinee == s) consume = true else try self.drop(s);
        }
        try self.edges.append(self.allocator, .{
            .block = @intCast(block),
            .moves = range(move_start, self.moves.items.len),
            .drops = range(drop_start, self.drops.items.len),
            .returned_schema = if (result) |schema_id| @intCast(schema_id) else 0,
            .returned_drop = if (result) |schema_id|
                returned_uses == 0 and self.catalog.counted(schema_id)
            else
                false,
            .consume = consume,
            .straight = kci.straight(
                self.moves.items[move_start..],
                self.drops.items[drop_start..],
                &self.marks,
            ),
        });
        return @intCast(self.edges.items.len - 1);
    }

    fn assign(
        self: *Builder,
        available: *const Bits,
        assignments: []const ir.Assignment,
        result: ?p.Id,
    ) Error!u32 {
        var returned_uses: u32 = 0;
        for (assignments) |assignment| {
            const destination = try self.slot(assignment.destination);
            if (!self.target.isSet(destination)) continue;
            const move: kci.Move = switch (assignment.source) {
                .slot => |raw| move: {
                    const s = try self.slot(raw);
                    if (!available.isSet(s)) return error.LivenessShape;
                    defer self.uses[s] += 1;
                    break :move .{
                        .destination = destination,
                        .source = s,
                        .dup = self.uses[s] != 0 and self.counted(s),
                    };
                },
                .returned => move: {
                    const schema_id = result orelse return error.LivenessShape;
                    defer returned_uses += 1;
                    break :move .{
                        .destination = destination,
                        .source = kci.returned,
                        .dup = returned_uses != 0 and self.catalog.counted(schema_id),
                    };
                },
            };
            try self.moves.append(self.allocator, move);
        }
        return returned_uses;
    }

    fn entry(self: *Builder, function: ir.Function) Error!kci.Function {
        if (function.entry >= self.program.blocks.len) return error.LivenessShape;
        self.layout = function.layout.slots;
        const reachable = self.live[@intCast(function.entry)];
        if (reachable.len == 0) self.target.unsetAll() else try self.load(
            &self.target,
            reachable[0],
        );
        const start = self.indices.items.len;
        const drop_start = self.drops.items.len;
        for (function.inputs, 0..) |raw, k| {
            const s = try self.slot(raw);
            try self.indices.append(self.allocator, s);
            if (!self.target.isSet(s) and self.counted(s))
                try self.drops.append(
                    self.allocator,
                    .{ .slot = @intCast(k), .schema = self.schema(s) },
                );
        }
        return .{
            .entry = @intCast(function.entry),
            .slots = @intCast(function.layout.slots.len),
            .inputs = range(start, self.indices.items.len),
            .input_drops = range(drop_start, self.drops.items.len),
        };
    }
};
