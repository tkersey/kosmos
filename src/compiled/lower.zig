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
const natives = @import("natives.zig");

pub const Error = literal_source.Error || profile.Error || sets.Error ||
    data.program_image.Error || error{ UnsupportedBaseOperation, LivenessShape, LimitExceeded };

pub const moves_max = 256;

pub const Limits = struct {
    functions: u32 = 1 << 16,
    blocks: u32 = 1 << 20,
    slots: u32 = 1 << 16,
    ops: u32 = 1 << 22,
    drops: u32 = 1 << 22,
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
    natives: natives.Seam(natives.Bound) = natives.absent(natives.Bound),

    pub fn deinit(self: *Compiled) void {
        const owned: *Owned = @fieldParentPtr("compiled", self);
        const allocator = owned.arena.child_allocator;
        self.prepared_literals.destroy();
        owned.arena.deinit();
        allocator.destroy(owned);
    }

    pub fn bindNatives(
        self: *Compiled,
        scratch: std.mem.Allocator,
        rows: []const natives.Row,
    ) Error!void {
        if (comptime !natives.seam) return;
        const owned: *Owned = @fieldParentPtr("compiled", self);
        self.natives = try natives.bind(owned.arena.allocator(), scratch, .{
            .program = self.program,
            .image = &self.image,
            .catalog = &self.catalog,
        }, rows);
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
    const visits_before = self.facts.pool.visits;
    self.anchored = try anchoredRows(arena, program, analysis.facts);
    self.image = try build(allocator, arena, self, limits, block);
    self.work.set_visits += self.facts.pool.visits - visits_before;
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
    const multiplicity = try arena.alloc(u8, slots_max);
    var b: Builder = .{
        .allocator = scratch,
        .program = program,
        .pool = facts.pool,
        .live = facts.live,
        .catalog = &compiled.catalog,
        .anchored = compiled.anchored,
        .limits = limits,
        .rows = .overlay(scratch, facts.pool.base.?),
        .plain_roots = try scratch.alloc(?sets.Root, program.functions.len),
        .multiplicity = multiplicity,
    };
    defer b.deinit();
    @memset(b.plain_roots, null);
    @memset(b.multiplicity, 0);
    inline for (.{ "resume_assigned", "resume_read", "taken", "marks" }) |name|
        @field(b, name) = try .initEmpty(arena, slots_max);
    try b.reserve(arena, refused);
    defer {
        compiled.work = b.work;
        compiled.work.set_visits += b.rows.visits;
    }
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
    rows: sets.Pool,
    plain_roots: []?sets.Root,
    differences: kci.EdgeDifferences = .{},
    drop_ranges: std.AutoHashMapUnmanaged([2]u32, kci.Range) = .empty,
    catalog: *const repr.Catalog,
    limits: Limits,
    multiplicity: []u8,
    operands_max: u32 = 0,
    layout: []const p.Id = &.{},
    function: usize = 0,
    moves_max: u32 = 0,
    work: kci.Work = .{},
    resume_assigned: Bits = .{},
    resume_read: Bits = .{},
    taken: Bits = .{},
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
        if (comptime std.mem.eql(u8, name, "drops")) {
            if (list.items.len == self.limits.drops) return error.LimitExceeded;
        }
        _ = try kci.extent(list.items.len, 1);
        try list.append(self.allocator, value);
    }

    fn deinit(self: *Builder) void {
        self.allocator.free(self.plain_roots);
        self.rows.deinit();
        self.differences.rows.deinit(self.allocator);
        self.drop_ranges.deinit(self.allocator);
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
        var terminator = try self.lowerTerminator(block.terminator);
        terminator.block = @intCast(id);
        self.ops.appendAssumeCapacity(terminator);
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

    fn operand(self: *const Builder, slot_id: u32, owned: bool) kci.Operand {
        return .{
            .slot = slot_id,
            .schema = self.schema(slot_id),
            .owned = owned,
            .dup = !owned and self.counted(slot_id),
        };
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
            self.operands.appendAssumeCapacity(self.operand(slot_id, owned));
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
        const class = kci.classify(
            self.catalog,
            self.program.constants.len,
            code,
            lowered,
            self.schema(destination),
            .{
                .instructions = self.program.blocks[block].instructions[position..],
                .live = self.live[block][position..],
                .pool = self.pool,
            },
        );
        self.sources.appendAssumeCapacity(source);
        self.ops.appendAssumeCapacity(.{
            .code = code,
            .class = class,
            .handler = kci.handler(code, class),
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
            .jump => |e| .{
                .code = .jump,
                .handler = kci.handler(.jump, .generic),
                .target = try self.edge(self.before_row, e, null, null),
            },
            .yield_value => |e| .{
                .code = .yield_value,
                .handler = kci.handler(.yield_value, .generic),
                .target = try self.edge(self.before_row, e, null, null),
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
        if (try self.rows.remove(self.before_row, s) != sets.empty) return error.LivenessShape;
        return .{
            .code = code,
            .handler = kci.handler(code, .generic),
            .slot = s,
            .schema = self.schema(s),
            .drops = range(self.drops.items.len, self.drops.items.len),
        };
    }

    fn branching(self: *Builder, branch: @FieldType(ir.Terminator, "branch")) Error!kci.Op {
        const condition = try self.read(branch.condition);
        return .{
            .code = .branch,
            .handler = kci.handler(.branch, .generic),
            .slot = condition,
            .schema = self.schema(condition),
            .target = try self.edge(self.before_row, branch.when_true, null, null),
            .alternate = try self.edge(self.before_row, branch.when_false, null, null),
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
                try self.edge(self.before_row, case, child, scrutinee),
            );
        const start = self.indices.items.len;
        _ = try kci.extent(self.indices.items.len, self.cases.items.len);
        try self.indices.appendSlice(self.allocator, self.cases.items);
        return .{
            .code = .switch_variant,
            .handler = kci.handler(.switch_variant, .generic),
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
        var available = self.before_row;
        const start = self.indices.items.len;
        for (unpack.destinations) |raw| {
            self.work.edge_visits += 1;
            const destination = try self.slot(raw);
            const extended = try self.rows.insert(available, destination);
            if (extended == available) return error.LivenessShape;
            available = extended;
            try self.append("indices", destination);
        }
        const scrutinee: ?u32 = if (layout.kind == .product) s else null;
        return .{
            .code = .unpack_product,
            .handler = kci.handler(.unpack_product, .generic),
            .slot = s,
            .schema = self.schema(s),
            .list = range(start, self.indices.items.len),
            .target = try self.edge(available, unpack.next, null, scrutinee),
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
            self.operands.appendAssumeCapacity(self.operand(s, take));
        }
        defer for (call.arguments) |raw| {
            self.work.operand_visits += 1;
            self.taken.unset(@intCast(raw));
        };
        const tail = ops.isTail(self.program, call.next);
        const code: kci.Code = if (tail) .tail_call else .call;
        return .{
            .code = code,
            .handler = kci.handler(code, .generic),
            .guard = true,
            .target = @intCast(call.function),
            .operands = range(start, self.operands.items.len),
            .drops = range(self.drops.items.len, self.drops.items.len),
            .alternate = if (tail) 0 else try self.edge(null, call.next, callee.result, null),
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
            .handler = kci.handler(.perform, .generic),
            .slot = payload,
            .schema = self.schema(payload),
            .drops = range(drop_start, self.drops.items.len),
            .target = @intCast(perform.effect),
            .alternate = try self.edge(null, perform.next, effect.result, null),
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

    fn plainRoot(self: *Builder) Error!sets.Root {
        const cached = &self.plain_roots[self.function];
        if (cached.*) |root| return root;
        var root = sets.empty;
        var first: usize = 0;
        for (self.layout, 0..) |schema_id, index| {
            self.work.edge_visits += 1;
            if (!self.catalog.counted(schema_id)) continue;
            if (first < index) root = try self.rows.unite(root, try self.rows.run(first, index));
            first = index + 1;
        }
        if (first < self.layout.len) {
            root = try self.rows.unite(root, try self.rows.run(first, self.layout.len));
        }
        cached.* = root;
        return root;
    }

    fn dropRoot(
        self: *Builder,
        available: ?sets.Root,
        live: sets.Root,
        moves: []const kci.Move,
        consumed: ?u32,
    ) Error!sets.Root {
        const before = available orelse return sets.empty;
        var unused = try self.differences.subtract(&self.rows, before, live);
        if (unused != sets.empty) {
            unused = try self.differences.subtract(&self.rows, unused, try self.plainRoot());
        }
        self.work.edge_visits += moves.len;
        for (moves) |move| {
            if (move.source != kci.returned) unused = try self.rows.remove(unused, move.source);
            const dest = move.destination;
            if (self.resume_read.isSet(dest) or !self.counted(dest)) continue;
            if (self.rows.contains(before, dest)) unused = try self.rows.insert(unused, dest);
        }
        if (consumed) |s| unused = try self.rows.remove(unused, s);
        return unused;
    }

    fn dropRange(self: *Builder, root: sets.Root) Error!kci.Range {
        const first = self.drops.items.len;
        if (root == sets.empty) return range(first, first);
        const entry_range = try self.drop_ranges.getOrPut(
            self.allocator,
            .{ @intCast(self.function), root },
        );
        if (entry_range.found_existing) return entry_range.value_ptr.*;
        var members = self.rows.iterator(root);
        while (members.next()) |member| {
            self.work.live_members += 1;
            const s = try self.slot(member);
            try self.append("drops", .{ .slot = s, .schema = self.schema(s) });
        }
        entry_range.value_ptr.* = range(first, self.drops.items.len);
        return entry_range.value_ptr.*;
    }

    fn edge(
        self: *Builder,
        available: ?sets.Root,
        next: ir.Edge,
        result: ?p.Id,
        scrutinee: ?u32,
    ) Error!u32 {
        const block = try self.successor(next.block);
        const live = self.live[block][0];
        const first = self.moves.items.len;
        self.work.edge_visits += 3 * @as(u64, next.assignments.len);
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
        const consume = if (scrutinee) |s| self.counted(s) and !self.resume_read.isSet(s) and
            (self.resume_assigned.isSet(s) or !self.pool.contains(live, s)) else false;
        const moves = self.moves.items[first..];
        self.work.edge_visits += 4 * @as(u64, moves.len) + 1;
        const drops = try self.dropRoot(available, live, moves, if (consume) scrutinee else null);
        for (moves) |move| if (move.source != kci.returned) self.resume_read.unset(move.source);
        self.moves_max = @max(self.moves_max, @as(u32, @intCast(moves.len)));
        try self.append("edges", .{
            .block = @intCast(block),
            .moves = range(first, self.moves.items.len),
            .drops = try self.dropRange(drops),
            .consume = consume,
            .returned_schema = @intCast(result orelse 0),
            .returned_drop = !has_returned and result != null and self.catalog.counted(result.?),
            .straight = kci.straight(moves, &self.rows, drops, &self.marks),
        });
        return @intCast(self.edges.items.len - 1);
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
