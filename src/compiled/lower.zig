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
const literal_source = @import("literals.zig");

pub const Error = literal_source.Error || profile.Error || sets.Error ||
    data.program_image.Error || error{ UnsupportedBaseOperation, LivenessShape, LimitExceeded };

pub const moves_max = 256;

pub const Limits = struct {
    functions: u32 = 1 << 16,
    blocks: u32 = 1 << 20,
    slots: u32 = 1 << 16,
    ops: u32 = 1 << 22,
    moves: u32 = std.math.maxInt(u32),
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
    anchored: []const sets.Root,
    prepared_literals: *const literal_source.Prepared,
    work: kci.Work = .{},

    pub fn deinit(self: *Compiled) void {
        const owned: *Owned = @fieldParentPtr("compiled", self);
        const allocator = owned.arena.child_allocator;
        self.prepared_literals.destroy();
        owned.arena.deinit();
        allocator.destroy(owned);
    }

    pub fn spills(self: *const Compiled, block: u32) SpillRow {
        const source = self.image.terminator(block).spill;
        std.debug.assert(source == block + 1);
        return .{ .pool = self.facts.pool, .root = self.anchored[source - 1] };
    }

    pub fn representation(self: *const Compiled, heap: *repr.Heap) repr.Repr {
        return .{
            .schemas = self.program.schemas,
            .catalog = &self.catalog,
            .heap = heap,
            .literals = self.prepared_literals.entries,
        };
    }
};

pub fn compile(
    allocator: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    limits: Limits,
) Error!*Compiled {
    var block: ?p.Id = null;
    var extent: literal_source.Extent = .{};
    var index: ?p.Id = null;
    try literal_source.preflightImage(allocator, admitted, &extent, &index);
    const literals = try literal_source.Prepared.create(allocator, admitted);
    return compileAt(allocator, admitted, limits, &block, literals);
}

pub fn compileAt(
    allocator: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    limits: Limits,
    block: *?p.Id,
    literals: *const literal_source.Prepared,
) Error!*Compiled {
    errdefer literals.destroy();
    block.* = null;
    const program = admitted.program();
    _ = try profile.check(admitted, .{ .effects = program.effects });
    if (program.roots.entry >= program.functions.len) return error.LivenessShape;
    if (program.functions.len > limits.functions or program.blocks.len > limits.blocks)
        return error.LimitExceeded;
    const owned = try allocator.create(Owned);
    errdefer allocator.destroy(owned);
    owned.arena = .init(allocator);
    errdefer owned.arena.deinit();
    const arena = owned.arena.allocator();
    const self = &owned.compiled;
    self.* = .{
        .catalog = literals.catalog,
        .program = program,
        .facts = undefined,
        .image = undefined,
        .anchored = undefined,
        .prepared_literals = literals,
    };
    const analysis = try admitted.analysis(arena);
    self.facts = analysis.facts;
    self.anchored = try anchoredRows(arena, program, analysis.facts);
    self.image = try build(allocator, arena, self, limits, block);
    self.facts.pool.allocator = .failing;
    return self;
}

pub const SpillRow = struct {
    pool: *const sets.Pool,
    root: sets.Root,

    pub fn count(self: SpillRow) usize {
        return @intCast(self.pool.count(self.root));
    }

    pub fn contains(self: SpillRow, slot: p.Id) bool {
        return self.pool.contains(self.root, slot);
    }

    pub fn iterator(self: SpillRow) sets.Iterator {
        return self.pool.iterator(self.root);
    }
};

fn anchoredRows(
    arena: std.mem.Allocator,
    program: ir.Program,
    facts: data.activation_flow.View,
) Error![]const sets.Root {
    const rows = try arena.alloc(sets.Root, program.blocks.len);
    for (program.blocks, facts.live, rows) |block, live, *row| {
        row.* = sets.empty;
        if (live.len == 0) continue;
        const edge = ops.continuation(block.terminator) orelse continue;
        row.* = try ops.retained(facts.pool, facts.live, edge);
    }
    return rows;
}

const Owned = struct {
    arena: std.heap.ArenaAllocator,
    compiled: Compiled,
};

fn build(
    scratch: std.mem.Allocator,
    arena: std.mem.Allocator,
    compiled: *Compiled,
    limits: Limits,
    refused: *?p.Id,
) Error!kci.Image {
    const program = compiled.program;
    const facts = compiled.facts;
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
        .catalog = &compiled.catalog,
        .anchored = compiled.anchored,
        .limits = limits,
        .uses = try arena.alloc(u32, @min(slots_max, kci.inline_slots)),
        .multiplicity = try arena.alloc(u8, slots_max),
    };
    defer b.deinit();
    @memset(b.multiplicity, 0);
    inline for (.{ "before", "target", "assigned", "extended" }) |name|
        @field(b, name) = try .initEmpty(arena, @min(slots_max, kci.inline_slots));
    inline for (.{ "resume_assigned", "resume_read", "taken", "marks" }) |name|
        @field(b, name) = try .initEmpty(arena, slots_max);
    try b.reserve(arena, refused);
    defer compiled.work = b.work;
    const blocks = try arena.alloc(kci.Block, program.blocks.len);
    for (program.blocks, blocks, 0..) |block, *lowered, id| {
        errdefer refused.* = id;
        lowered.* = .{
            .ip = @intCast(b.ops.items.len),
            .charge = try kci.extent(block.instructions.len, 1),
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
        .ops = b.ops.items,
        .blocks = blocks,
        .functions = functions,
        .edges = try arena.dupe(kci.Edge, b.edges.items),
        .moves = try arena.dupe(kci.Move, b.moves.items),
        .drops = try arena.dupe(kci.Drop, b.drops.items),
        .operands = b.operands.items,
        .indices = try arena.dupe(u32, b.indices.items),
        .sources = b.sources.items,
        .entry = @intCast(program.roots.entry),
        .slots_max = @intCast(slots_max),
        .moves_max = b.moves_max,
        .operands_max = b.operands_max,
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

pub fn expandEdges(
    terminator: ir.Terminator,
    slots: usize,
    pool: *const sets.Pool,
    live: sets.Root,
    work: *kci.Work,
) bool {
    if (slots > kci.inline_slots or ops.continuation(terminator) != null) return false;
    var pair: [2]ir.Edge = undefined;
    const edges = successors(terminator, &pair);
    if (edges.len == 0) return true;
    var live_max = edges[0].assignments.len + 8;
    for (edges[1..]) |next| live_max = @min(live_max, next.assignments.len + 8);
    var members = pool.iterator(live);
    var count: usize = 0;
    while (members.next()) |_| {
        work.live_members += 1;
        count += 1;
        if (count > live_max) return false;
    }
    return true;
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
    anchored: []const sets.Root,
    current: u32 = 0,
    before_row: sets.Root = sets.empty,
    expanded: bool = false,
    catalog: *const repr.Catalog,
    limits: Limits,
    uses: []u32,
    multiplicity: []u8,
    operands_max: u32 = 0,
    layout: []const p.Id = &.{},
    function: usize = 0,
    moves_max: u32 = 0,
    before: Bits = .{},
    work: kci.Work = .{},
    target: Bits = .{},
    assigned: Bits = .{},
    resume_assigned: Bits = .{},
    resume_read: Bits = .{},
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

    fn append(
        self: *Builder,
        comptime name: []const u8,
        value: std.meta.Elem(@FieldType(@FieldType(Builder, name), "items")),
    ) Error!void {
        const list = &@field(self, name);
        _ = try kci.extent(list.items.len, 1);
        try list.append(self.allocator, value);
    }

    fn deinit(self: *Builder) void {
        inline for (.{ "edges", "moves", "drops", "indices", "cases" }) |name|
            @field(self, name).deinit(self.allocator);
    }

    fn reserve(self: *Builder, arena: std.mem.Allocator, refused: *?p.Id) Error!void {
        var instructions: u32 = 0;
        var operands: u32 = 0;
        var ops_total: u32 = 0;
        for (self.program.blocks, self.live, 0..) |block, rows, id| {
            errdefer refused.* = id;
            const charge = try kci.extent(block.instructions.len, 1);
            if (rows.len == 0) continue;
            ops_total = try kci.extent(ops_total, charge);
            if (ops_total > self.limits.ops) return error.LimitExceeded;
            instructions = try kci.extent(instructions, block.instructions.len);
            for (block.instructions) |instruction|
                operands = try kci.extent(operands, instruction.operands.len);
            if (block.terminator == .call)
                operands = try kci.extent(operands, block.terminator.call.arguments.len);
        }
        self.ops = .initBuffer(try arena.alloc(kci.Op, ops_total));
        self.sources = .initBuffer(try arena.alloc(*const ir.Instruction, instructions));
        self.operands = .initBuffer(try arena.alloc(kci.Operand, operands));
    }

    fn lowerBlock(self: *Builder, id: usize, block: ir.Block) Error!void {
        if (block.function >= self.program.functions.len) return error.LivenessShape;
        self.function = @intCast(block.function);
        self.current = @intCast(id);
        self.layout = self.program.functions[self.function].layout.slots;
        if (id >= self.live.len) return error.LivenessShape;
        if (self.live[id].len == 0) return;
        if (self.live[id].len != block.instructions.len + 1) return error.LivenessShape;
        for (block.instructions, 0..) |*instruction, position|
            try self.lowerInstruction(id, position, instruction, block.instructions.len);
        self.before_row = self.live[id][block.instructions.len];
        self.expanded = expandEdges(
            block.terminator,
            self.layout.len,
            self.pool,
            self.before_row,
            &self.work,
        );
        if (self.expanded) try self.load(&self.before, self.before_row);
        var terminator = try self.lowerTerminator(block.terminator);
        terminator.block = @intCast(id);
        self.ops.appendAssumeCapacity(terminator);
    }

    fn load(self: *Builder, bits: *Bits, root: sets.Root) Error!void {
        bits.unsetAll();
        var members = self.pool.iterator(root);
        while (members.next()) |member| {
            self.work.live_members += 1;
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
        if (!self.pool.contains(self.before_row, result)) return error.LivenessShape;
        return result;
    }

    fn schema(self: *const Builder, s: u32) u32 {
        return @intCast(self.layout[s]);
    }

    fn slotLayout(self: *const Builder, s: u32) Error!repr.Layout {
        const id = self.layout[s];
        if (id >= self.catalog.layouts.len) return error.LivenessShape;
        return self.catalog.layouts[@intCast(id)];
    }

    fn counted(self: *const Builder, s: u32) bool {
        return self.catalog.counted(self.layout[s]);
    }

    fn drop(self: *Builder, s: u32) Error!void {
        if (!self.counted(s)) return;
        try self.append("drops", .{ .slot = s, .schema = self.schema(s) });
    }

    fn range(start: usize, end: usize) kci.Range {
        return .{ .start = @intCast(start), .len = @intCast(end - start) };
    }

    fn instructionOperands(
        self: *Builder,
        source: *const ir.Instruction,
        code: kci.Code,
        after: sets.Root,
        destination: u32,
    ) Error!void {
        for (source.operands) |raw| {
            self.work.operand_visits += 1;
            const slot_id = try self.slot(raw);
            self.multiplicity[slot_id] +|= 1;
        }
        for (source.operands, 0..) |raw, k| {
            self.work.operand_visits += 1;
            const slot_id = try self.slot(raw);
            const dies = slot_id == destination or !self.pool.contains(after, slot_id);
            const owned = dies and kci.consumes(code, k) and self.multiplicity[slot_id] == 1;
            self.operands.appendAssumeCapacity(.{
                .slot = slot_id,
                .schema = self.schema(slot_id),
                .owned = owned,
            });
            if (!owned and dies and !self.taken.isSet(slot_id)) try self.drop(slot_id);
            self.taken.set(slot_id);
        }
        for (source.operands) |raw| {
            self.work.operand_visits += 1;
            self.multiplicity[@intCast(raw)] = 0;
            self.taken.unset(@intCast(raw));
        }
    }

    fn lowerInstruction(
        self: *Builder,
        block: usize,
        position: usize,
        source: *const ir.Instruction,
        length: usize,
    ) Error!void {
        const code = kci.fromOpcode(source.opcode) orelse return error.UnsupportedBaseOperation;
        try self.width(source.operands.len);
        const after = self.live[block][position + 1];
        const destination = try self.slot(source.destination);
        const start = self.operands.items.len;
        const drop_start = self.drops.items.len;
        try self.instructionOperands(source, code, after, destination);
        const lowered = self.operands.items[start..];
        self.sources.appendAssumeCapacity(source);
        self.ops.appendAssumeCapacity(.{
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
            .dead = !self.pool.contains(after, destination),
            .slot = destination,
            .schema = self.schema(destination),
            .operands = range(start, self.operands.items.len),
            .drops = range(drop_start, self.drops.items.len),
            .instruction = @intCast(self.sources.items.len - 1),
            .refund = @intCast(length - position),
        });
    }

    fn width(self: *Builder, count: usize) Error!void {
        const size = std.math.cast(u32, count) orelse return error.LimitExceeded;
        self.operands_max = @max(self.operands_max, size);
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
        if (self.expanded) {
            while (members.next()) |member| if (member != s) try self.drop(@intCast(member));
        }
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
        const layout = try self.slotLayout(s);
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
        _ = try kci.extent(self.indices.items.len, self.cases.items.len);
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
        const layout = try self.slotLayout(s);
        if (layout.kind != .product and layout.kind != .empty) return error.LivenessShape;
        if (unpack.destinations.len != layout.children.len) return error.LivenessShape;
        if (self.expanded) {
            self.extended.unsetAll();
            self.extended.setUnion(self.before);
        }
        const start = self.indices.items.len;
        for (unpack.destinations) |raw| {
            const destination = try self.slot(raw);
            if (self.expanded) {
                if (self.extended.isSet(destination)) return error.LivenessShape;
                self.extended.set(destination);
            }
            try self.append("indices", destination);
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
        try self.width(call.arguments.len);
        const anchor = self.anchored[self.current];
        const start = self.operands.items.len;
        for (call.arguments) |raw| {
            self.work.operand_visits += 1;
            const s = try self.slot(raw);
            const take = !self.pool.contains(anchor, raw) and !self.taken.isSet(s);
            if (take) self.taken.set(s);
            self.operands.appendAssumeCapacity(.{
                .slot = s,
                .schema = self.schema(s),
                .owned = take,
            });
        }
        defer for (call.arguments) |raw| {
            self.work.operand_visits += 1;
            self.taken.unset(@intCast(raw));
        };
        const tail = ops.isTail(self.program, call.next);
        return .{
            .code = if (tail) .tail_call else .call,
            .guard = true,
            .target = @intCast(call.function),
            .operands = range(start, self.operands.items.len),
            .drops = range(self.drops.items.len, self.drops.items.len),
            .alternate = if (tail) 0 else try self.mappedEdge(call.next, callee.result, null, 0),
            .spill = if (tail) 0 else self.current + 1,
        };
    }

    fn performing(self: *Builder, perform: ir.Perform) Error!kci.Op {
        if (perform.effect >= self.program.effects.len) return error.LivenessShape;
        const effect = self.program.effects[@intCast(perform.effect)];
        const payload = try self.slot(perform.payload);
        const drop_start = self.drops.items.len;
        if (!self.pool.contains(self.anchored[self.current], payload)) try self.drop(payload);
        return .{
            .code = .perform,
            .slot = payload,
            .schema = self.schema(payload),
            .drops = range(drop_start, self.drops.items.len),
            .target = @intCast(perform.effect),
            .alternate = try self.mappedEdge(perform.next, effect.result, null, 0),
            .spill = self.current + 1,
        };
    }

    fn successor(self: *Builder, raw: p.Id) Error!usize {
        if (raw >= self.program.blocks.len) return error.LivenessShape;
        const block: usize = @intCast(raw);
        if (self.program.blocks[block].function != self.function) return error.LivenessShape;
        if (self.live[block].len == 0) return error.LivenessShape;
        return block;
    }

    fn mappedEdge(
        self: *Builder,
        next: ir.Edge,
        result: ?p.Id,
        scrutinee: ?u32,
        drop_block: u32,
    ) Error!u32 {
        const block = try self.successor(next.block);
        const live = self.live[block][0];
        const first = self.moves.items.len;
        for (next.assignments) |arg| self.resume_assigned.set(try self.slot(arg.destination));
        defer for (next.assignments) |arg| self.resume_assigned.unset(@intCast(arg.destination));
        var has_returned = false;
        for (next.assignments) |arg| {
            if (!self.pool.contains(live, arg.destination)) continue;
            const source = switch (arg.source) {
                .slot => |slot_id| try self.slot(slot_id),
                .returned => kci.returned,
            };
            const duplicate = if (source == kci.returned) has_returned else blk: {
                const assigned = self.resume_assigned.isSet(source);
                const kept = !assigned and self.pool.contains(live, source);
                break :blk self.resume_read.isSet(source) or kept;
            };
            if (source == kci.returned) has_returned = true else self.resume_read.set(source);
            if (self.moves.items.len - first == self.limits.moves) return error.LimitExceeded;
            try self.append("moves", .{
                .destination = @intCast(arg.destination),
                .source = source,
                .dup = duplicate and self.catalog.counted(if (source == kci.returned)
                    result orelse return error.LivenessShape
                else
                    self.layout[source]),
            });
        }
        const consume = if (scrutinee) |slot_id| self.counted(slot_id) and
            !self.resume_read.isSet(slot_id) and (self.resume_assigned.isSet(slot_id) or
            !self.pool.contains(live, slot_id)) else false;
        for (self.moves.items[first..]) |move| {
            if (move.source != kci.returned) self.resume_read.unset(move.source);
        }
        const moves = self.moves.items[first..];
        self.moves_max = @max(self.moves_max, @as(u32, @intCast(moves.len)));
        try self.append("edges", .{
            .block = @intCast(block),
            .moves = range(first, self.moves.items.len),
            .drops = range(self.drops.items.len, self.drops.items.len),
            .drop_block = drop_block,
            .consume = consume,
            .returned_schema = @intCast(result orelse 0),
            .returned_drop = !has_returned and result != null and self.catalog.counted(result.?),
            .straight = drop_block == 0 and kci.straight(moves, &.{}, &self.marks),
        });
        return @intCast(self.edges.items.len - 1);
    }

    fn edge(
        self: *Builder,
        available: *const Bits,
        next: ir.Edge,
        result: ?p.Id,
        scrutinee: ?u32,
    ) Error!u32 {
        if (!self.expanded)
            return self.mappedEdge(next, result, scrutinee, self.current + 1);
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
        self.moves_max = @max(self.moves_max, @as(u32, @intCast(moved)));
        const drop_start = self.drops.items.len;
        var consume = false;
        var members = available.iterator(.{});
        while (members.next()) |member| {
            const s: u32 = @intCast(member);
            if (self.uses[s] != 0 or !self.counted(s)) continue;
            if (scrutinee == s) consume = true else try self.drop(s);
        }
        try self.append("edges", .{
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
        const first = self.moves.items.len;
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
            if (self.moves.items.len - first == self.limits.moves) return error.LimitExceeded;
            try self.append("moves", move);
        }
        return returned_uses;
    }

    fn entry(self: *Builder, function: ir.Function) Error!kci.Function {
        if (function.entry >= self.program.blocks.len) return error.LivenessShape;
        try self.width(function.inputs.len);
        self.layout = function.layout.slots;
        const reachable = self.live[@intCast(function.entry)];
        const entry_row = if (reachable.len == 0) sets.empty else reachable[0];
        const start = self.indices.items.len;
        const drop_start = self.drops.items.len;
        for (function.inputs, 0..) |raw, k| {
            const s = try self.slot(raw);
            try self.append("indices", s);
            if (!self.pool.contains(entry_row, s) and self.counted(s))
                try self.append(
                    "drops",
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
