// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const sets = data.analysis_sets;
const ops = @import("../base/ops.zig");
const kci = @import("kci.zig");
const repr = @import("repr.zig");
const lower = @import("lower.zig");

pub const Reason = enum {
    image,
    bounds,
    summary,
    charge,
    guard,
    code,
    source,
    refund,
    operand,
    owned,
    drop,
    destination,
    dead,
    ownership,
    terminator,
    edge,
    move,
    dup,
    spill,
    effect,
    released,
    class,
    immediate,
    handler,
};

pub const Diagnostic = struct {
    function: u32 = 0,
    block: u32 = 0,
    position: u32 = 0,
    reason: Reason = .image,
};

pub const Error = error{ OutOfMemory, InvalidTranslation };

pub const Subject = struct {
    program: ir.Program,
    facts: data.activation_flow.View,
    catalog: *const repr.Catalog,
    image: *const kci.Image,
    anchored: []const sets.Root,

    pub fn of(compiled: *const lower.Compiled) Subject {
        return .{
            .program = compiled.program,
            .facts = compiled.facts,
            .catalog = &compiled.catalog,
            .image = &compiled.image,
            .anchored = compiled.anchored,
        };
    }
};

pub const Report = struct { functions: u32, blocks: u32, ops: u32, work: kci.Work = .{} };

pub fn validate(
    allocator: std.mem.Allocator,
    subject: Subject,
    diagnostic: *Diagnostic,
) Error!Report {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var validator = try Validator.init(arena.allocator(), subject, diagnostic);
    try validator.image();
    for (subject.program.functions, 0..) |function, id| try validator.entryGuard(function, id);
    var blocks: u32 = 0;
    for (subject.program.blocks, 0..) |block, id| {
        try validator.header(block, id);
        if (subject.facts.live[id].len == 0) continue;
        try validator.block(block, @intCast(id));
        blocks += 1;
    }
    for (subject.program.functions, 0..) |function, id| try validator.summary(function, id);
    try validator.finish();
    validator.work.set_visits = @as(u64, validator.overlay.visits) + validator.anchor_pool.visits;
    return .{
        .functions = @intCast(subject.program.functions.len),
        .blocks = blocks,
        .work = validator.work,
        .ops = @intCast(subject.image.ops.len),
    };
}

const Bits = std.DynamicBitSetUnmanaged;

pub fn straight(
    moves: []const kci.Move,
    pool: *const sets.Pool,
    drops: sets.Root,
    reads: *const Bits,
) bool {
    for (moves) |move| {
        if (reads.isSet(move.destination) or pool.contains(drops, move.destination)) return false;
    }
    return true;
}

const Counts = struct {
    ops: usize = 0,
    sources: usize = 0,
    edges: usize = 0,
    moves: usize = 0,
    drops: usize = 0,
    operands: usize = 0,
    indices: usize = 0,
};

fn usesFields(op: kci.Op, comptime fields: anytype) bool {
    var expected: kci.Op = .{
        .code = op.code,
        .class = op.class,
        .immediate = op.immediate,
        .handler = op.handler,
    };
    inline for (fields) |name| @field(expected, name) = @field(op, name);
    return std.meta.eql(expected, op);
}

const Validator = struct {
    program: ir.Program,
    pool: *const sets.Pool,
    anchored: []const sets.Root,
    overlay: sets.Pool,
    anchor_pool: sets.Pool,
    plain_rows: []?sets.Root,
    differences: kci.EdgeDifferences = .{},
    drop_ranges: std.AutoHashMapUnmanaged([2]u32, kci.Range) = .empty,
    resume_assigned: Bits,
    resume_read: Bits,
    live: []const []const sets.Root,
    catalog: *const repr.Catalog,
    kci: *const kci.Image,
    diagnostic: *Diagnostic,
    cursor: Counts = .{},
    moves_max: u32 = 0,
    operands_max: u32 = 0,
    multiplicity: []u8,
    guards: Bits,
    layout: []const p.Id = &.{},
    function: u32 = 0,
    current: u32 = 0,
    position: u32 = 0,
    before: sets.Root = sets.empty,
    work: kci.Work = .{},

    fn init(arena: std.mem.Allocator, subject: Subject, diagnostic: *Diagnostic) Error!Validator {
        var slots: usize = 0;
        for (subject.program.functions) |function|
            slots = @max(slots, function.layout.slots.len);
        const base = subject.facts.pool.base orelse return error.InvalidTranslation;
        const result: Validator = .{
            .program = subject.program,
            .pool = subject.facts.pool,
            .anchored = subject.anchored,
            .overlay = .overlay(arena, base),
            .anchor_pool = .overlay(arena, base),
            .plain_rows = try arena.alloc(?sets.Root, subject.program.functions.len),
            .resume_assigned = try .initEmpty(arena, slots),
            .resume_read = try .initEmpty(arena, slots),
            .live = subject.facts.live,
            .catalog = subject.catalog,
            .kci = subject.image,
            .diagnostic = diagnostic,
            .multiplicity = try arena.alloc(u8, slots),
            .guards = try .initEmpty(arena, subject.program.blocks.len),
        };
        @memset(result.plain_rows, null);
        @memset(result.multiplicity, 0);
        return result;
    }

    fn fail(self: *Validator, reason: Reason) Error {
        self.diagnostic.* = .{
            .function = self.function,
            .block = self.current,
            .position = self.position,
            .reason = reason,
        };
        return error.InvalidTranslation;
    }

    fn rangeItems(
        self: *Validator,
        comptime name: []const u8,
        range: kci.Range,
    ) Error!@FieldType(kci.Image, name) {
        const all = @field(self.kci, name);
        const cursor = &@field(self.cursor, name);
        if (range.start != cursor.* or range.start > all.len or range.len > all.len - range.start)
            return self.fail(.bounds);
        cursor.* += range.len;
        return all[range.start..][0..range.len];
    }

    fn items(
        self: *Validator,
        comptime name: []const u8,
        range: kci.Range,
    ) Error!@FieldType(kci.Image, name) {
        const section = try self.rangeItems(name, range);
        if (comptime std.mem.eql(u8, name, "drops")) {
            for (section, 0..) |item, i| {
                if (i > 0 and section[i - 1].slot >= item.slot) return self.fail(.drop);
            }
        }
        return section;
    }

    fn entryGuard(self: *Validator, function: ir.Function, id: usize) Error!void {
        self.function = @intCast(id);
        self.current = @intCast(function.entry);
        self.position = 0;
        if (function.entry >= self.program.blocks.len) return self.fail(.image);
        if (!self.kci.blocks[self.current].guard) return self.fail(.guard);
        self.guards.set(self.current);
    }

    fn header(self: *Validator, source: ir.Block, id: usize) Error!void {
        self.function = @intCast(source.function);
        self.current = @intCast(id);
        self.position = 0;
        const lowered = self.kci.blocks[id];
        if (lowered.charge != source.instructions.len + 1) return self.fail(.charge);
        if (lowered.ip != self.cursor.ops) return self.fail(.bounds);
        if (self.live[id].len != 0) self.cursor.ops += lowered.charge;
    }

    fn finish(self: *Validator) Error!void {
        inline for (@typeInfo(Counts).@"struct".field_names) |name| {
            if (@field(self.cursor, name) != @field(self.kci, name).len)
                return self.fail(.bounds);
        }
        if (self.kci.moves_max != self.moves_max or self.kci.operands_max != self.operands_max)
            return self.fail(.summary);
        for (self.kci.blocks, 0..) |item, id| {
            if (item.guard == self.guards.isSet(id)) continue;
            self.function = @intCast(self.program.blocks[id].function);
            self.current = @intCast(id);
            self.position = 0;
            return self.fail(.guard);
        }
    }

    fn image(self: *Validator) Error!void {
        const program = self.program;
        if (self.kci.blocks.len != program.blocks.len or
            self.kci.functions.len != program.functions.len or
            self.anchored.len != program.blocks.len or self.live.len != program.blocks.len)
            return self.fail(.image);
        if (self.kci.slots_max != self.multiplicity.len) return self.fail(.summary);
        if (self.kci.entry != program.roots.entry or
            program.roots.entry >= program.functions.len) return self.fail(.image);
        const entry = program.functions[@intCast(program.roots.entry)].entry;
        if (entry >= program.blocks.len or self.live[@intCast(entry)].len == 0)
            return self.fail(.image);
    }

    fn summary(self: *Validator, function: ir.Function, id: usize) Error!void {
        self.function = @intCast(id);
        self.current = @intCast(function.entry);
        self.position = 0;
        self.layout = function.layout.slots;
        const lowered = self.kci.functions[id];
        if (lowered.entry != function.entry or lowered.slots != self.layout.len)
            return self.fail(.summary);
        const inputs = try self.items("indices", lowered.inputs);
        if (inputs.len != function.inputs.len) return self.fail(.summary);
        self.operands_max = @max(self.operands_max, lowered.inputs.len);
        for (inputs, function.inputs) |actual, expected| {
            if (actual != expected or actual >= self.layout.len) return self.fail(.summary);
        }
        const rows = self.live[@intCast(function.entry)];
        const row = if (rows.len == 0) sets.empty else rows[0];
        const drops = try self.items("drops", lowered.input_drops);
        var dropped: usize = 0;
        for (inputs, 0..) |slot, ordinal| {
            if (!self.counted(slot) or self.pool.contains(row, slot)) continue;
            if (dropped >= drops.len or drops[dropped].slot != ordinal or
                drops[dropped].schema != self.layout[slot]) return self.fail(.summary);
            dropped += 1;
        }
        if (dropped != drops.len) return self.fail(.summary);
    }

    fn root(self: *Validator, value: sets.Error!sets.Root) Error!sets.Root {
        return value catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => self.fail(.image),
        };
    }

    fn counted(self: *const Validator, slot: u64) bool {
        return self.catalog.counted(self.layout[@intCast(slot)]);
    }

    fn register(self: *Validator, raw: u32) Error!u32 {
        if (raw >= self.layout.len) return self.fail(.bounds);
        return raw;
    }

    fn reads(self: *Validator, raw: u32, slot: p.Id, schema: u32, reason: Reason) Error!void {
        const r = try self.register(raw);
        const row = self.live[self.current][self.position];
        if (r != slot or !self.pool.contains(row, slot) or schema != self.layout[r])
            return self.fail(reason);
    }

    fn block(self: *Validator, code: ir.Block, id: u32) Error!void {
        if (code.function >= self.program.functions.len) return self.fail(.image);
        self.function = @intCast(code.function);
        self.current = id;
        self.position = 0;
        self.layout = self.program.functions[@intCast(code.function)].layout.slots;
        const rows = self.live[id];
        const length = code.instructions.len;
        if (rows.len != length + 1) return self.fail(.image);
        const lowered = self.kci.blocks[id];
        if (lowered.ip > self.kci.ops.len or length >= self.kci.ops.len - lowered.ip)
            return self.fail(.bounds);
        for (code.instructions, 0..) |*source, position| {
            self.position = @intCast(position);
            const op = self.kci.ops[lowered.ip + position];
            try self.instruction(op, source, length - position);
        }
        self.position = @intCast(length);
        self.before = rows[length];
        try self.terminator(self.kci.terminator(id), code.terminator, id);
    }

    fn instruction(
        self: *Validator,
        op: kci.Op,
        source: *const ir.Instruction,
        refund: usize,
    ) Error!void {
        const code = kci.fromOpcode(source.opcode) orelse return self.fail(.code);
        if (op.code != code) return self.fail(.code);
        if (op.instruction != self.cursor.sources or op.instruction >= self.kci.sources.len or
            self.kci.sources[op.instruction] != source) return self.fail(.source);
        self.cursor.sources += 1;
        if (!usesFields(op, .{
            "dead", "slot", "schema", "operands", "drops", "instruction", "refund",
        })) return self.fail(.code);
        if (op.refund != refund) return self.fail(.refund);
        if (op.immediate != source.immediate) return self.fail(.immediate);
        const destination = source.destination;
        if (destination >= self.layout.len) return self.fail(.image);
        const operands = try self.items("operands", op.operands);
        if (operands.len != source.operands.len) return self.fail(.operand);
        self.operands_max = @max(self.operands_max, op.operands.len);
        const after = self.live[self.current][self.position + 1];
        try self.instructionOwnership(code, operands, source.*, after, op.drops);
        if (op.slot != destination or op.schema != self.layout[@intCast(destination)])
            return self.fail(.destination);
        if (op.dead == self.pool.contains(after, destination)) return self.fail(.dead);
        const literals = self.program.constants.len;
        const class = kci.classify(self.catalog, literals, code, operands, op.schema, .{
            .instructions = self.program.blocks[self.current].instructions[self.position..],
            .live = self.live[self.current][self.position..],
            .pool = self.pool,
        });
        if (op.class != class) return self.fail(.class);
        if (op.handler != kci.handler(code, class)) return self.fail(.handler);
    }

    fn instructionOwnership(
        self: *Validator,
        code: kci.Code,
        operands: []const kci.Operand,
        source: ir.Instruction,
        after: sets.Root,
        range: kci.Range,
    ) Error!void {
        for (operands, source.operands) |operand, slot| {
            self.work.operand_visits += 1;
            try self.reads(operand.slot, slot, operand.schema, .operand);
            self.multiplicity[operand.slot] +|= 1;
        }
        const drops = try self.rangeItems("drops", range);
        var dropped: usize = 0;
        for (operands, 0..) |operand, position| {
            self.work.operand_visits += 1;
            const slot = operand.slot;
            const dies = slot == source.destination or !self.pool.contains(after, slot);
            const take = dies and self.multiplicity[slot] == 1 and kci.consumes(code, position);
            if (operand.owned != take) return self.fail(.owned);
            if (operand.dup != (!take and self.counted(slot))) return self.fail(.dup);
            if (!dies or take or !self.counted(slot) or self.resume_read.isSet(slot)) continue;
            if (dropped >= drops.len or drops[dropped].slot != slot or
                drops[dropped].schema != self.layout[slot]) return self.fail(.drop);
            dropped += 1;
            self.resume_read.set(slot);
        }
        if (dropped != drops.len) return self.fail(.drop);
        for (operands) |operand| {
            self.work.operand_visits += 1;
            self.multiplicity[operand.slot] = 0;
            self.resume_read.unset(operand.slot);
        }
    }

    fn terminator(self: *Validator, op: kci.Op, code: ir.Terminator, id: u32) Error!void {
        if (!kci.terminates(op.code) or op.block != id) return self.fail(.terminator);
        if (op.immediate != 0) return self.fail(.immediate);
        if (op.class != .generic) return self.fail(.class);
        const shared = .{"block"};
        const value = shared ++ .{ "slot", "schema" };
        const call_fields = shared ++ .{ "slot", "guard", "target", "operands", "drops" };
        const used = switch (op.code) {
            .return_value, .fail => usesFields(op, value ++ .{"drops"}),
            .jump, .yield_value => usesFields(op, shared ++ .{ "slot", "target" }),
            .branch => usesFields(op, value ++ .{ "target", "alternate" }),
            .switch_variant => usesFields(op, value ++ .{"list"}),
            .unpack_product => usesFields(op, value ++ .{ "list", "target" }),
            .call => usesFields(op, call_fields ++ .{ "alternate", "spill" }),
            .tail_call => usesFields(op, call_fields),
            .perform => usesFields(op, value ++ .{ "drops", "target", "alternate", "spill" }),
            else => false,
        };
        if (!used) return self.fail(.terminator);
        switch (code) {
            .return_value => |slot| try self.returning(op, .return_value, slot),
            .fail => |slot| try self.returning(op, .fail, slot),
            .jump => |next| try self.jumping(op, .jump, next),
            .yield_value => |next| try self.jumping(op, .yield_value, next),
            .branch => |branch| try self.branching(op, branch),
            .switch_variant => |selected| try self.switching(op, selected),
            .unpack_product => |unpack| try self.unpacking(op, unpack),
            .call => |call| try self.calling(op, call),
            .perform => |perform| try self.performing(op, perform),
            else => return self.fail(.terminator),
        }
        if (op.handler != kci.handler(op.code, .generic)) return self.fail(.handler);
    }

    fn returning(self: *Validator, op: kci.Op, code: kci.Code, slot: p.Id) Error!void {
        if (op.code != code) return self.fail(.terminator);
        try self.reads(op.slot, slot, op.schema, .terminator);
        if (self.before != try self.root(self.overlay.run(slot, slot + 1)))
            return self.fail(.ownership);
        if ((try self.items("drops", op.drops)).len != 0) return self.fail(.drop);
    }

    fn jumping(self: *Validator, op: kci.Op, code: kci.Code, next: ir.Edge) Error!void {
        if (op.code != code or op.slot != 0) return self.fail(.terminator);
        try self.edge(op.target, next, self.before, null, null);
    }

    fn branching(
        self: *Validator,
        op: kci.Op,
        branch: @FieldType(ir.Terminator, "branch"),
    ) Error!void {
        if (op.code != .branch) return self.fail(.terminator);
        try self.reads(op.slot, branch.condition, op.schema, .terminator);
        try self.edge(op.target, branch.when_true, self.before, null, null);
        try self.edge(op.alternate, branch.when_false, self.before, null, null);
    }

    fn switching(
        self: *Validator,
        op: kci.Op,
        selected: @FieldType(ir.Terminator, "switch_variant"),
    ) Error!void {
        if (op.code != .switch_variant) return self.fail(.terminator);
        try self.reads(op.slot, selected.value, op.schema, .terminator);
        const layout = self.catalog.layouts[op.schema];
        if (layout.kind != .sum and layout.kind != .tag) return self.fail(.terminator);
        const cases = try self.items("indices", op.list);
        if (cases.len != selected.cases.len or cases.len != layout.children.len)
            return self.fail(.terminator);
        const scrutinee: ?u32 = if (layout.kind == .sum) op.slot else null;
        for (cases, selected.cases, layout.children) |index, case, child|
            try self.edge(index, case, self.before, child, scrutinee);
    }

    fn unpacking(
        self: *Validator,
        op: kci.Op,
        unpack: @FieldType(ir.Terminator, "unpack_product"),
    ) Error!void {
        if (op.code != .unpack_product) return self.fail(.terminator);
        try self.reads(op.slot, unpack.value, op.schema, .terminator);
        const layout = self.catalog.layouts[op.schema];
        if (layout.kind != .product and layout.kind != .empty) return self.fail(.terminator);
        const destinations = try self.items("indices", op.list);
        if (destinations.len != unpack.destinations.len or
            destinations.len != layout.children.len) return self.fail(.destination);
        var available = self.before;
        for (destinations, unpack.destinations, layout.children) |actual, expected, child| {
            self.work.edge_visits += 1;
            const slot = try self.register(actual);
            if (slot != expected or self.layout[slot] != child or
                self.overlay.contains(available, slot)) return self.fail(.destination);
            available = try self.root(self.overlay.insert(available, slot));
        }
        const scrutinee: ?u32 = if (layout.kind == .product) op.slot else null;
        try self.edge(op.target, unpack.next, available, null, scrutinee);
    }

    fn calling(self: *Validator, op: kci.Op, call: @FieldType(ir.Terminator, "call")) Error!void {
        if (call.function >= self.program.functions.len) return self.fail(.image);
        const callee = self.program.functions[@intCast(call.function)];
        const tail = ops.isTail(self.program, call.next);
        const expected: kci.Code = if (tail) .tail_call else .call;
        if (op.code != expected or op.target != call.function or op.slot != 0 or
            call.arguments.len != callee.inputs.len) return self.fail(.terminator);
        if (!op.guard) return self.fail(.guard);
        const anchor = try self.anchorRow(call.next);
        const operands = try self.items("operands", op.operands);
        if (operands.len != call.arguments.len) return self.fail(.operand);
        self.operands_max = @max(self.operands_max, op.operands.len);
        for (operands, call.arguments) |operand, slot| {
            self.work.operand_visits += 1;
            if (slot >= self.layout.len or operand.slot != slot or
                operand.schema != self.layout[@intCast(slot)]) return self.fail(.operand);
            const take = !self.anchor_pool.contains(anchor, slot) and
                !self.resume_read.isSet(operand.slot);
            if (take != operand.owned) return self.fail(.owned);
            if (operand.dup != (!take and self.counted(slot))) return self.fail(.dup);
            self.resume_read.set(operand.slot);
        }
        for (operands) |operand| {
            self.work.operand_visits += 1;
            self.resume_read.unset(operand.slot);
        }
        if ((try self.items("drops", op.drops)).len != 0) return self.fail(.drop);
        if (op.spill != (if (tail) @as(u32, 0) else self.current + 1))
            return self.fail(.spill);
        if (!tail) try self.edge(op.alternate, call.next, null, callee.result, null);
    }

    fn performing(self: *Validator, op: kci.Op, perform: ir.Perform) Error!void {
        if (op.code != .perform) return self.fail(.terminator);
        if (perform.capability != null or perform.bodies.len != 0 or
            perform.use_site_capabilities.len != 0 or perform.effect >= self.program.effects.len or
            op.target != perform.effect or op.slot != perform.payload or
            op.schema != self.layout[op.slot]) return self.fail(.effect);
        const anchor = try self.anchorRow(perform.next);
        const drops = try self.items("drops", op.drops);
        const release_payload = self.counted(op.slot) and
            !self.anchor_pool.contains(anchor, op.slot);
        if (drops.len != @intFromBool(release_payload)) return self.fail(.drop);
        if (release_payload and (drops[0].slot != op.slot or drops[0].schema != op.schema))
            return self.fail(.drop);
        if (op.spill != self.current + 1) return self.fail(.spill);
        const effect = self.program.effects[@intCast(perform.effect)];
        try self.edge(op.alternate, perform.next, null, effect.result, null);
    }

    fn anchorRow(self: *Validator, next: ir.Edge) Error!sets.Root {
        try self.successor(next);
        const live = self.live[@intCast(next.block)][0];
        var row = live;
        self.work.edge_visits += 2 * @as(u64, next.assignments.len);
        for (next.assignments) |assignment| {
            row = self.anchor_pool.remove(row, assignment.destination) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else self.fail(.spill);
        }
        for (next.assignments) |assignment| {
            if (assignment.source != .slot or !self.pool.contains(live, assignment.destination))
                continue;
            row = self.anchor_pool.insert(row, assignment.source.slot) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else self.fail(.spill);
        }
        if (self.anchored[self.current] != row) return self.fail(.spill);
        return row;
    }

    fn successor(self: *Validator, next: ir.Edge) Error!void {
        if (next.block >= self.program.blocks.len) return self.fail(.edge);
        const target = self.program.blocks[@intCast(next.block)];
        if (target.function != self.function or self.live[@intCast(next.block)].len == 0)
            return self.fail(.edge);
        if (next.block <= self.current) {
            self.guards.set(@intCast(next.block));
            if (!self.kci.blocks[@intCast(next.block)].guard) return self.fail(.guard);
        }
    }

    fn edge(
        self: *Validator,
        index: u32,
        next: ir.Edge,
        available: ?sets.Root,
        result: ?p.Id,
        scrutinee: ?u32,
    ) Error!void {
        try self.successor(next);
        if (index != self.cursor.edges or index >= self.kci.edges.len) return self.fail(.bounds);
        self.cursor.edges += 1;
        const actual = self.kci.edges[index];
        if (actual.block != next.block) return self.fail(.edge);
        const live = self.live[@intCast(next.block)][0];
        const moves = try self.items("moves", actual.moves);
        self.moves_max = @max(self.moves_max, actual.moves.len);
        self.work.edge_visits += 1 + 3 * @as(u64, next.assignments.len) + 2 * @as(u64, moves.len);
        for (next.assignments) |arg| self.resume_assigned.set(@intCast(arg.destination));
        defer for (next.assignments) |arg| self.resume_assigned.unset(@intCast(arg.destination));
        try self.checkMoves(actual, moves, next, live, available, result, scrutinee);
        defer for (moves) |move| {
            if (move.source != kci.returned) self.resume_read.unset(move.source);
        };
        const consumed = if (scrutinee) |s| self.counted(s) and !self.resume_read.isSet(s) and
            (!self.pool.contains(live, s) or self.resume_assigned.isSet(s)) else false;
        if (actual.consume != consumed) return self.fail(.ownership);
        const dropped = if (available) |before|
            try self.released(before, live, moves, if (consumed) scrutinee else null)
        else
            sets.empty;
        try self.dropRange(actual.drops, dropped);
        if (actual.straight != straight(moves, &self.overlay, dropped, &self.resume_read))
            return self.fail(.class);
    }

    fn checkMoves(
        self: *Validator,
        actual: kci.Edge,
        moves: []const kci.Move,
        next: ir.Edge,
        live: sets.Root,
        available: ?sets.Root,
        result: ?p.Id,
        scrutinee: ?u32,
    ) Error!void {
        var used: usize = 0;
        var returned = false;
        for (next.assignments) |arg| {
            if (!self.pool.contains(live, arg.destination)) continue;
            if (used >= moves.len) return self.fail(.move);
            const move = moves[used];
            used += 1;
            if (move.destination != arg.destination) return self.fail(.move);
            switch (arg.source) {
                .slot => |slot| {
                    if (move.source != slot) return self.fail(.move);
                    if (actual.consume and scrutinee == move.source) return self.fail(.released);
                    if (available) |row| {
                        if (!self.overlay.contains(row, slot)) return self.fail(.move);
                    }
                    const kept = self.pool.contains(live, slot) and
                        !self.resume_assigned.isSet(move.source);
                    const dup = self.counted(slot) and
                        (kept or self.resume_read.isSet(move.source));
                    if (move.dup != dup) return self.fail(.dup);
                    self.resume_read.set(move.source);
                },
                .returned => {
                    if (move.source != kci.returned) return self.fail(.move);
                    const schema = result orelse return self.fail(.move);
                    if (move.dup != (returned and self.catalog.counted(schema)))
                        return self.fail(.dup);
                    returned = true;
                },
            }
        }
        if (used != moves.len) return self.fail(.move);
        const counted_result = if (result) |schema| self.catalog.counted(schema) else false;
        if (actual.returned_schema != (result orelse 0) or
            actual.returned_drop != (!returned and counted_result))
            return self.fail(.ownership);
    }

    fn released(
        self: *Validator,
        available: sets.Root,
        live: sets.Root,
        moves: []const kci.Move,
        consumed: ?u32,
    ) Error!sets.Root {
        var rows = try self.delta(available, live);
        self.work.edge_visits += 2 * @as(u64, moves.len);
        for (moves) |move| {
            if (self.overlay.contains(available, move.destination)) {
                if (self.counted(move.destination))
                    rows.unused = try self.root(self.overlay.insert(rows.unused, move.destination));
            } else {
                rows.missing = try self.root(self.overlay.remove(rows.missing, move.destination));
            }
        }
        if (rows.missing != sets.empty) return self.fail(.ownership);
        for (moves) |move| {
            if (move.source != kci.returned)
                rows.unused = try self.root(self.overlay.remove(rows.unused, move.source));
        }
        if (consumed) |slot| rows.unused = try self.root(self.overlay.remove(rows.unused, slot));
        return rows.unused;
    }

    const Delta = struct { missing: sets.Root = sets.empty, unused: sets.Root = sets.empty };

    fn delta(self: *Validator, available: sets.Root, live: sets.Root) Error!Delta {
        const unused = try self.root(self.differences.subtract(&self.overlay, available, live));
        return .{
            .missing = try self.root(self.differences.subtract(&self.overlay, live, available)),
            .unused = if (unused == sets.empty) sets.empty else try self.root(
                self.differences.subtract(&self.overlay, unused, try self.plainRow()),
            ),
        };
    }

    fn plainRow(self: *Validator) Error!sets.Root {
        const entry = &self.plain_rows[self.function];
        if (entry.*) |row| return row;
        var row = sets.empty;
        var start: ?usize = null;
        for (self.layout, 0..) |schema, slot| {
            self.work.edge_visits += 1;
            if (!self.catalog.counted(schema)) {
                if (start == null) start = slot;
            } else if (start) |first| {
                const run = try self.root(self.overlay.run(first, slot));
                row = try self.root(self.overlay.unite(row, run));
                start = null;
            }
        }
        if (start) |first| {
            const run = try self.root(self.overlay.run(first, self.layout.len));
            row = try self.root(self.overlay.unite(row, run));
        }
        entry.* = row;
        return row;
    }

    fn dropRange(self: *Validator, range: kci.Range, expected: sets.Root) Error!void {
        if (expected == sets.empty) {
            if ((try self.rangeItems("drops", range)).len != 0) return self.fail(.drop);
            return;
        }
        const key: [2]u32 = .{ self.function, expected };
        const cached = try self.drop_ranges.getOrPut(self.overlay.allocator, key);
        if (cached.found_existing) {
            if (!std.meta.eql(cached.value_ptr.*, range)) return self.fail(.drop);
            return;
        }
        const drops = try self.rangeItems("drops", range);
        var members = self.overlay.iterator(expected);
        for (drops) |item| {
            self.work.live_members += 1;
            const slot = members.next() orelse return self.fail(.drop);
            if (slot != item.slot or self.layout[item.slot] != item.schema) return self.fail(.drop);
        }
        if (members.next() != null) return self.fail(.drop);
        cached.value_ptr.* = range;
    }
};
