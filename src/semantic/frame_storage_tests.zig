const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const frames = @import("frames.zig");
const references = @import("references.zig");
const Author = @import("author.zig").Author;
const base = @import("../base/session.zig");
const support = @import("test_support.zig");
const a = std.testing.allocator;
const Activation = data.process_state.Activation;
const Binding = data.process_state.Binding;
const Slot = frames.Slot;
const Block = [frames.block_slots]Slot;
const vacant: Block = @splat(.absent);

const Stored = struct {
    blocks: []const []const Slot,
    masks: []const u64,
    summary: []const u64,
    width: u64,
};

fn prepareStoredValidity() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const entry = try b.declare(&.{try projection.schema(Stored, &b)}, e.boolean, &.{}, &.{});
    const input = try e.param(entry, 0);
    const frame = try e.tuple(d.schema, &.{
        e.zero,
        e.zero,
        try e.field(input, 0),
        try e.literal([]const data.process_state.Owner, &.{}),
        try e.field(input, 1),
        try e.field(input, 2),
    });
    try b.define(entry, try e.call(d.valid, &.{ frame, try e.field(input, 3) }));
    return support.prepare(b.module(entry, e.unit));
}

fn storedValid(prepared: *base.Prepared, stored: Stored) !bool {
    const bytes = try projection.encode(Stored, a, stored);
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var result = try projection.decode(bool, a, try session.bytes(&outcome.completed));
    defer result.deinit();
    return result.value;
}

fn occupied(offsets: []const u64) Block {
    var block = vacant;
    for (offsets) |offset| block[offset] = .{ .scalar = .{ .schema = 1, .bits = offset } };
    return block;
}

fn bits(offsets: []const u64) u64 {
    var mask: u64 = 0;
    for (offsets) |offset| mask |= @as(u64, 1) << @intCast(offset);
    return mask;
}

fn summaryEntry(block: u64) u64 {
    const group = block - block % frames.summary_blocks;
    return (@as(u64, 1) << @intCast(32 + block % frames.summary_blocks)) | group;
}

const three: Block = occupied(&.{3});
const pair: Block = occupied(&.{ 3, 4 });
const none: []const Slot = &.{};
const low = summaryEntry(0);
const stored_cases = [_]struct { stored: Stored, valid: bool }{
    .{ .stored = .{
        .blocks = &.{&vacant},
        .masks = &.{0},
        .summary = &.{},
        .width = 16,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{none},
        .masks = &.{0},
        .summary = &.{},
        .width = 16,
    }, .valid = true },
    .{ .stored = .{
        .blocks = &.{none},
        .masks = &.{bits(&.{3})},
        .summary = &.{low},
        .width = 16,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{none},
        .masks = &.{bits(&.{3})},
        .summary = &.{},
        .width = 16,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{none},
        .masks = &.{0},
        .summary = &.{low},
        .width = 16,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{ none, &three },
        .masks = &.{ 0, bits(&.{3}) },
        .summary = &.{summaryEntry(1)},
        .width = 32,
    }, .valid = true },
    .{ .stored = .{
        .blocks = &.{ &vacant, &three },
        .masks = &.{ 0, bits(&.{3}) },
        .summary = &.{summaryEntry(1)},
        .width = 32,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{ &three, none },
        .masks = &.{ bits(&.{3}), 0 },
        .summary = &.{low},
        .width = 32,
    }, .valid = true },
    .{ .stored = .{
        .blocks = &.{ &three, &vacant },
        .masks = &.{ bits(&.{3}), 0 },
        .summary = &.{low},
        .width = 32,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{&three},
        .masks = &.{bits(&.{3})},
        .summary = &.{low},
        .width = 16,
    }, .valid = true },
    .{ .stored = .{
        .blocks = &.{&three},
        .masks = &.{bits(&.{4})},
        .summary = &.{low},
        .width = 16,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{&pair},
        .masks = &.{bits(&.{3})},
        .summary = &.{low},
        .width = 16,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{&pair},
        .masks = &.{bits(&.{ 3, 4 })},
        .summary = &.{low},
        .width = 4,
    }, .valid = false },
    .{ .stored = .{
        .blocks = &.{three[0 .. frames.block_slots - 1]},
        .masks = &.{bits(&.{3})},
        .summary = &.{low},
        .width = 16,
    }, .valid = false },
};

test "frame validity accepts only zero-length empty blocks and exact occupied masks" {
    var prepared = try prepareStoredValidity();
    defer prepared.deinit();
    for (stored_cases) |case| {
        try std.testing.expectEqual(case.valid, try storedValid(&prepared, case.stored));
    }
}

const Wide = struct { frame: Activation, width: u64 };

fn prepareValidityWork() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const entry = try b.declare(&.{try projection.schema(Wide, &b)}, e.boolean, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const checked = try e.call(d.valid, &.{ try b.reference(saved), try e.field(input, 1) });
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.field(input, 0),
    }), try b.term(.{ .yield_then = checked })));
    return support.prepare(b.module(entry, e.unit));
}

fn scalarBinding(slot: u64) Binding {
    const value: data.graph.Value = .{ .schema = 1, .body = .{ .scalar = std.mem.toBytes(slot) } };
    return .{ .slot = slot, .value = value };
}

fn validityWork(prepared: *base.Prepared, slots: []const u64) !u64 {
    var bindings: [8]Binding = undefined;
    for (slots, 0..) |slot, i| bindings[i] = scalarBinding(slot);
    const width = if (slots.len == 0) 1 else slots[slots.len - 1] + 1;
    const frame: Activation = .{
        .position = 0,
        .scope = 0,
        .bindings = bindings[0..slots.len],
        .owners = &.{},
    };
    const bytes = try projection.encode(Wide, a, .{ .frame = frame, .width = width });
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .yielded);
    const hydrated = session.transitions;
    try session.resumeYield();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var valid = try projection.decode(bool, a, try session.bytes(&outcome.completed));
    defer valid.deinit();
    try std.testing.expect(valid.value);
    return session.transitions - hydrated;
}

test "frame validity work follows occupied blocks, not empty ones" {
    var prepared = try prepareValidityWork();
    defer prepared.deinit();
    const near = try validityWork(&prepared, &.{15});
    const far = try validityWork(&prepared, &.{8191});
    const pair_near = try validityWork(&prepared, &.{ 0, 16 });
    const pair_far = try validityWork(&prepared, &.{ 0, 5000 });
    const blocks_skipped = 8191 / frames.block_slots;
    try std.testing.expect(far - near <= blocks_skipped * empty_block_transitions_max);
    try std.testing.expect(pair_far - pair_near <= 5000 / frames.block_slots *
        empty_block_transitions_max);
}

const empty_block_transitions_max = 19;

const MappingEntry = struct { key: u64, value: data.graph.NodeRef };
const Put = struct { slot: u64, value: Slot };
const Op = union(enum) {
    put: Put,
    clear: u64,
    drop: []const u64,
    rebase: []const MappingEntry,
    hydrate: void,
};
const Sequence = struct { frame: Activation, ops: []const Op, width: u64 };
const Observed = struct { valid: bool, public: Activation, twin_valid: bool, twin: Activation };

const Writers = struct {
    e: Author,
    d: frames.Definition,
    op: Id,
    apply: Id,
    loop: Id,
    observed: Id,
};
const Id = data.program.Id;

fn emitApply(w: Writers) !void {
    const e = w.e;
    const b = e.b;
    const frame = try e.param(w.apply, 0);
    const refs = try references.define(data.graph.Value, b);
    const put = try b.variable(try projection.schema(Put, b));
    const slot = try b.variable(e.integer);
    const slots = try b.variable(try projection.schema([]const u64, b));
    const mapping = try b.variable(try projection.schema([]const MappingEntry, b));
    const nothing = try b.variable(e.unit);
    const tree = try b.variable(refs.map.tree);
    const projected = try b.variable(w.d.public);
    const placed = try b.reference(put);
    const remapped = try b.bind(tree, try e.call(refs.map.from_sequence, &.{
        try b.reference(mapping),
    }), try e.call(w.d.rebase_references, &.{ frame, try b.reference(tree) }));
    const hydrated = try b.bind(projected, try e.call(w.d.to_public, &.{frame}), try e.call(
        w.d.from_public,
        &.{try b.reference(projected)},
    ));
    try b.define(w.apply, try b.term(.{ .match_sum = .{
        .value = try e.param(w.apply, 1),
        .cases = &.{
            .{ .variable = put, .body = try e.call(w.d.put, &.{
                frame, try e.field(placed, 0), try e.field(placed, 1),
            }) },
            .{ .variable = slot, .body = try e.call(w.d.clear, &.{
                frame, try b.reference(slot),
            }) },
            .{ .variable = slots, .body = try e.call(w.d.drop, &.{
                frame, try b.reference(slots),
            }) },
            .{ .variable = mapping, .body = remapped },
            .{ .variable = nothing, .body = hydrated },
        },
    } }));
}

const Step = struct {
    next: Id,
    public: Id,
    hydrated: Id,
    twin: Id,
    valid: Id,
    twin_valid: Id,
    next_public: Id,
    twin_public: Id,

    fn init(w: Writers) !Step {
        const b = w.e.b;
        return .{
            .next = try b.variable(w.d.schema),
            .public = try b.variable(w.d.public),
            .hydrated = try b.variable(w.d.schema),
            .twin = try b.variable(w.d.schema),
            .valid = try b.variable(w.e.boolean),
            .twin_valid = try b.variable(w.e.boolean),
            .next_public = try b.variable(w.d.public),
            .twin_public = try b.variable(w.d.public),
        };
    }
};

fn emitLoop(w: Writers) !void {
    const e = w.e;
    const b = e.b;
    const ops = try e.param(w.loop, 0);
    const remaining = try e.param(w.loop, 1);
    const frame = try e.param(w.loop, 2);
    const prior = try e.param(w.loop, 3);
    const width = try e.param(w.loop, 4);
    const s = try Step.init(w);
    const count = try b.primitive(e.integer, .sequence_length, &.{ops}, 0);
    const op = try e.required(ops, try e.binary(.integer_sub, count, remaining));
    const record = try e.tuple(try projection.schema(Observed, b), &.{
        try b.reference(s.valid),      try b.reference(s.next_public),
        try b.reference(s.twin_valid), try b.reference(s.twin_public),
    });
    var body = try e.call(w.loop, &.{
        ops,
        try e.binary(.integer_sub, remaining, e.one),
        try b.reference(s.next),
        try b.primitive(w.observed, .sequence_append, &.{ prior, record }, 0),
        width,
    });
    body = try b.bind(s.twin_public, try e.call(w.d.to_public, &.{try b.reference(s.twin)}), body);
    body = try b.bind(s.next_public, try e.call(w.d.to_public, &.{try b.reference(s.next)}), body);
    const twin_checked = try e.call(w.d.valid, &.{ try b.reference(s.twin), width });
    body = try b.bind(s.twin_valid, twin_checked, body);
    body = try b.bind(s.valid, try e.call(w.d.valid, &.{ try b.reference(s.next), width }), body);
    body = try b.bind(s.twin, try e.call(w.apply, &.{ try b.reference(s.hydrated), op }), body);
    body = try b.bind(s.hydrated, try e.call(w.d.from_public, &.{try b.reference(s.public)}), body);
    body = try b.bind(s.public, try e.call(w.d.to_public, &.{frame}), body);
    body = try b.bind(s.next, try e.call(w.apply, &.{ frame, op }), body);
    try b.define(w.loop, try e.when(
        try e.binary(.equal, remaining, e.zero),
        try b.pure(prior),
        body,
    ));
}

fn prepareWriters() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const op = try projection.schema(Op, &b);
    const observed = try projection.schema([]const Observed, &b);
    const ops = try projection.schema([]const Op, &b);
    const w: Writers = .{
        .e = e,
        .d = d,
        .op = op,
        .apply = try b.declare(&.{ d.schema, op }, d.schema, &.{}, &.{}),
        .loop = try b.declare(&.{
            ops, e.integer, d.schema, observed, e.integer,
        }, observed, &.{}, &.{}),
        .observed = observed,
    };
    try emitApply(w);
    try emitLoop(w);
    const entry = try b.declare(&.{try projection.schema(Sequence, &b)}, observed, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const listed = try e.field(input, 1);
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.field(input, 0),
    }), try e.call(w.loop, &.{
        listed,
        try b.primitive(e.integer, .sequence_length, &.{listed}, 0),
        try b.reference(saved),
        try e.literal([]const Observed, &.{}),
        try e.field(input, 2),
    })));
    return support.prepare(b.module(entry, e.unit));
}

const slots_max = 1200;

const Model = struct {
    slots: [slots_max]?Slot = @splat(null),

    fn apply(self: *Model, op: Op) void {
        switch (op) {
            .put => |put| self.slots[put.slot] = put.value,
            .clear => |slot| self.slots[slot] = null,
            .drop => |slots| for (slots) |slot| {
                self.slots[slot] = null;
            },
            .rebase => |mapping| for (&self.slots) |*held| {
                if (held.*) |*slot| rebased(slot, mapping);
            },
            .hydrate => {},
        }
    }

    fn expect(self: *const Model, observed: Activation) !void {
        var bindings: std.ArrayList(Binding) = .empty;
        defer bindings.deinit(a);
        for (self.slots, 0..) |held, slot| if (held) |value| {
            try bindings.append(a, .{ .slot = slot, .value = public(value) });
        };
        try std.testing.expectEqualDeep(bindings.items, observed.bindings);
        try std.testing.expectEqual(@as(usize, 0), observed.owners.len);
    }
};

fn rebased(slot: *Slot, mapping: []const MappingEntry) void {
    switch (slot.*) {
        .absent, .scalar => {},
        .value => |*value| switch (value.body) {
            .reference => |*node| {
                for (mapping) |entry| if (entry.key == node.id) {
                    node.id = entry.value.id;
                    break;
                };
            },
            .scalar, .blob, .owned => {},
        },
    }
}

fn public(slot: Slot) data.graph.Value {
    return switch (slot) {
        .absent => unreachable,
        .value => |value| value,
        .scalar => |stored| .{
            .schema = stored.schema,
            .body = .{ .scalar = std.mem.toBytes(stored.bits) },
        },
    };
}

const Generator = struct {
    random: std.Random,
    width: u64,
    hot: [3]u64,
    model: *const Model,
    arena: std.mem.Allocator,

    fn slot(self: *Generator) u64 {
        if (self.random.uintLessThan(u8, 5) == 0) return self.random.uintLessThan(u64, self.width);
        const block = self.hot[self.random.uintLessThan(usize, self.hot.len)];
        const offset = self.random.uintLessThan(u64, frames.block_slots);
        return @min(block * frames.block_slots + offset, self.width - 1);
    }

    fn target(self: *Generator) u64 {
        if (self.random.boolean()) return self.slot();
        var bound: usize = 0;
        for (self.model.slots) |held| bound += @intFromBool(held != null);
        if (bound == 0) return self.slot();
        var chosen = self.random.uintLessThan(usize, bound);
        for (self.model.slots, 0..) |held, at| if (held != null) {
            if (chosen == 0) return at;
            chosen -= 1;
        };
        unreachable;
    }

    fn value(self: *Generator) Slot {
        const id = 1 + self.random.uintLessThan(u64, 5);
        return switch (self.random.uintLessThan(u8, 3)) {
            0 => .{ .scalar = .{ .schema = 2, .bits = self.random.int(u64) } },
            1 => .{ .value = .{ .schema = 1, .body = .{ .scalar = std.mem.toBytes(id) } } },
            else => .{ .value = .{ .schema = 7, .body = .{ .reference = .{ .id = id } } } },
        };
    }

    fn next(self: *Generator) !Op {
        const roll = self.random.uintLessThan(u8, 20);
        if (roll < 8) return .{ .put = .{ .slot = self.slot(), .value = self.value() } };
        if (roll < 13) return .{ .clear = self.target() };
        if (roll < 15) {
            const slots = try self.arena.alloc(u64, 1 + self.random.uintLessThan(usize, 3));
            for (slots) |*item| item.* = self.target();
            return .{ .drop = slots };
        }
        if (roll < 17) {
            const mapping = try self.arena.alloc(MappingEntry, 1);
            mapping[0] = .{
                .key = 1 + self.random.uintLessThan(u64, 5),
                .value = .{ .id = 1 + self.random.uintLessThan(u64, 5) },
            };
            return .{ .rebase = mapping };
        }
        return .hydrate;
    }
};

const scripted = [_][]const Op{
    &.{ .{ .put = .{ .slot = 5, .value = raw(1) } }, .{ .clear = 5 }, .hydrate },
    &.{
        .{ .put = .{ .slot = 700, .value = raw(2) } }, .{ .clear = 700 },
        .{ .put = .{ .slot = 5, .value = raw(3) } },   .{ .clear = 5 },
        .{ .put = .{ .slot = 700, .value = raw(4) } },
    },
    &.{
        .{ .put = .{ .slot = 17, .value = raw(5) } }, .{ .put = .{ .slot = 18, .value = raw(6) } },
        .{ .drop = &.{ 18, 17 } },                    .hydrate,
        .{ .put = .{ .slot = 17, .value = raw(7) } }, .{ .put = .{ .slot = 17, .value = raw(8) } },
    },
    &.{
        .{ .put = .{ .slot = 40, .value = reference(3) } },
        .{ .rebase = &.{.{ .key = 3, .value = .{ .id = 4 } }} },
        .{ .clear = 40 },
        .{ .rebase = &.{.{ .key = 4, .value = .{ .id = 5 } }} },
        .{ .put = .{ .slot = 1100, .value = reference(4) } },
        .{ .drop = &.{1100} },
        .hydrate,
    },
};

fn raw(bits_value: u64) Slot {
    return .{ .scalar = .{ .schema = 2, .bits = bits_value } };
}

fn reference(id: u64) Slot {
    return .{ .value = .{ .schema = 7, .body = .{ .reference = .{ .id = id } } } };
}

fn runWriters(prepared: *base.Prepared, frame: Activation, ops: []const Op, width: u64) !void {
    const sequence: Sequence = .{ .frame = frame, .ops = ops, .width = width };
    const bytes = try projection.encode(Sequence, a, sequence);
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var result = try projection.decode([]const Observed, a, try session.bytes(&outcome.completed));
    defer result.deinit();
    try std.testing.expectEqual(ops.len, result.value.len);
    var model: Model = .{};
    for (frame.bindings) |binding| model.slots[binding.slot] = .{ .value = binding.value };
    for (ops, result.value) |op, observed| {
        model.apply(op);
        try std.testing.expect(observed.valid and observed.twin_valid);
        try model.expect(observed.public);
        try std.testing.expectEqualDeep(observed.public, observed.twin);
        try std.testing.expectEqual(frame.position, observed.public.position);
    }
}

fn generated(arena: std.mem.Allocator, seed: u64, ops: []Op) !Activation {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    const widths = [_]u64{ 48, 300, slots_max };
    const width = widths[seed % widths.len];
    var model: Model = .{};
    var generator: Generator = .{
        .random = random,
        .width = width,
        .hot = .{ 0, random.uintLessThan(u64, width / 16), (width - 1) / 16 },
        .model = &model,
        .arena = arena,
    };
    const initial = try arena.alloc(Binding, random.uintLessThan(usize, 4));
    var cursor: u64 = 0;
    for (initial) |*binding| {
        cursor += 1 + random.uintLessThan(u64, width / 8);
        binding.* = .{ .slot = @min(cursor, width - 1), .value = public(generator.value()) };
        model.slots[binding.slot] = .{ .value = binding.value };
    }
    var unique: usize = 0;
    for (initial, 0..) |binding, at| {
        if (at != 0 and binding.slot == initial[unique - 1].slot) continue;
        initial[unique] = binding;
        unique += 1;
    }
    for (ops) |*op| {
        op.* = try generator.next();
        model.apply(op.*);
    }
    return .{ .position = 3, .scope = 0, .bindings = initial[0..unique], .owners = &.{} };
}

test "generated frame writes keep one stored form and agree with their hydrated public form" {
    var prepared = try prepareWriters();
    defer prepared.deinit();
    const empty: Activation = .{ .position = 3, .scope = 0, .bindings = &.{}, .owners = &.{} };
    for (scripted) |ops| try runWriters(&prepared, empty, ops, slots_max);
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    for (0..generated_sequences) |seed| {
        _ = arena_state.reset(.retain_capacity);
        var ops: [generated_ops]Op = undefined;
        const frame = try generated(arena_state.allocator(), seed, &ops);
        const widths = [_]u64{ 48, 300, slots_max };
        try runWriters(&prepared, frame, &ops, widths[seed % widths.len]);
    }
}

const generated_sequences = 48;
const generated_ops = 32;

const Relocating = struct {
    backing: std.mem.Allocator,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    };

    fn allocator(self: *Relocating) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Relocating = @ptrCast(@alignCast(context));
        return self.backing.rawAlloc(len, alignment, ret);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Relocating = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret);
    }
};

const Cycles = struct { frame: Activation, slot: u64, count: u64 };

fn prepareCycles() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const cycle = try b.declare(&.{ d.schema, e.integer, e.integer }, d.schema, &.{}, &.{});
    const frame = try e.param(cycle, 0);
    const slot = try e.param(cycle, 1);
    const remaining = try e.param(cycle, 2);
    const set = try b.variable(d.schema);
    const cleared = try b.variable(d.schema);
    const raw_slot = try e.literal(Slot, raw(9));
    try b.define(cycle, try e.when(
        try e.binary(.equal, remaining, e.zero),
        try b.pure(frame),
        try b.bind(set, try e.call(d.put, &.{ frame, slot, raw_slot }), try b.bind(
            cleared,
            try e.call(d.clear, &.{ try b.reference(set), slot }),
            try e.call(cycle, &.{
                try b.reference(cleared), slot, try e.binary(.integer_sub, remaining, e.one),
            }),
        )),
    ));
    const entry = try b.declare(&.{try projection.schema(Cycles, &b)}, d.public, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const done = try b.variable(d.schema);
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.field(input, 0),
    }), try b.bind(done, try e.call(cycle, &.{
        try b.reference(saved), try e.field(input, 1), try e.field(input, 2),
    }), try e.call(d.to_public, &.{try b.reference(done)}))));
    return support.prepare(b.module(entry, e.unit));
}

fn cycleAllocations(prepared: *base.Prepared, bound: []const u64, slot: u64, count: u64) !usize {
    var bindings: [4]Binding = undefined;
    for (bound, 0..) |item, i| bindings[i] = scalarBinding(item);
    const frame: Activation = .{
        .position = 0,
        .scope = 0,
        .bindings = bindings[0..bound.len],
        .owners = &.{},
    };
    const cycles: Cycles = .{ .frame = frame, .slot = slot, .count = count };
    const bytes = try projection.encode(Cycles, a, cycles);
    defer a.free(bytes);
    var relocating: Relocating = .{ .backing = a };
    var counting = std.testing.FailingAllocator.init(relocating.allocator(), .{});
    var session = try base.Session.start(counting.allocator(), prepared, bytes, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var result = try projection.decode(Activation, a, try session.bytes(&outcome.completed));
    defer result.deinit();
    try std.testing.expectEqualDeep(frame, result.value);
    return counting.allocations;
}

fn cycleCost(prepared: *base.Prepared, bound: []const u64, slot: u64) !usize {
    const many = try cycleAllocations(prepared, bound, slot, 1 + cycles_counted);
    const more = try cycleAllocations(prepared, bound, slot, 1 + 2 * cycles_counted);
    try std.testing.expect(more > many);
    return more - many;
}

const cycles_counted = 32;
const emptied_block_allocations_max = 13;
const emptied_group_allocations_max = 39;

test "a slot set and cleared in an empty block allocates boundedly more than in an occupied one" {
    var prepared = try prepareCycles();
    defer prepared.deinit();
    const beside = try cycleCost(&prepared, &.{4}, 5);
    const lone = try cycleCost(&prepared, &.{}, 5);
    const far = try cycleCost(&prepared, &.{4}, 700);
    try std.testing.expect(lone >= beside and far >= beside);
    try std.testing.expect(lone - beside <= cycles_counted * emptied_block_allocations_max);
    try std.testing.expect(far - beside <= cycles_counted * emptied_group_allocations_max);
}
