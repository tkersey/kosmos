const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const frames = @import("frames.zig");
const Author = @import("author.zig").Author;
const base = @import("../base/session.zig");
const a = std.testing.allocator;
const support = @import("test_support.zig");
const Activation = data.process_state.Activation;
const Input = struct {
    frame: Activation,
    scopes: []const data.activation.CustodyScope,
    target: u64,
    slot: u64,
    value: data.graph.Value,
    clear: u64,
    dead: []const u64,
};
const Result = struct { changed: Activation, original: Activation };

fn owned(id: u64) data.graph.Value {
    return .{ .schema = 7, .body = .{ .owned = .{ .node = .{ .id = id } } } };
}

test "portable frames preserve sparse bindings and lexical owner order" {
    var prepared = try prepareSparseFrames();
    defer prepared.deinit();

    for (sparse_cases) |case| {
        const input_value: Input = .{ .frame = sparse_initial, .scopes = &.{
            .{}, .{ .parent = 0 }, .{ .parent = 1 }, .{ .parent = 0 }, .{ .parent = 3 },
        }, .target = case.target, .slot = 5, .value = case.value, .clear = 3, .dead = &.{
            8, 7777,
        } };
        const bytes = try projection.encode(Input, a, input_value);
        defer a.free(bytes);
        var session = try base.Session.start(a, &prepared, bytes, .{});
        defer session.deinit();
        try std.testing.expect(try session.run(null) == .yielded);
        const snapshot = try session.checkpoint(a);
        defer a.free(snapshot);
        var restored = try base.Session.restore(a, &prepared, snapshot, .{});
        defer restored.deinit();
        try restored.resumeYield();
        const outcome = try restored.run(null);
        try std.testing.expect(outcome == .completed);
        var result = try projection.decode(Result, a, try restored.bytes(&outcome.completed));
        defer result.deinit();
        try std.testing.expectEqualDeep(sparse_initial, result.value.original);
        const expected: Activation = .{ .position = 17, .scope = case.target, .bindings = &.{
            .{ .slot = 1, .value = owned(
                1,
            ) },
            .{ .slot = 5, .value = case.value },
            .{ .slot = 9, .value = frame_scalar },
        }, .owners = case.owners };
        try std.testing.expectEqualDeep(expected, result.value.changed);
    }
}

test "portable scalar frames reconstruct retained bits with one representation per key" {
    var prepared = try prepareScalarFrames();
    defer prepared.deinit();
    const initial: Activation = .{
        .position = 17,
        .scope = 2,
        .bindings = &.{
            .{ .slot = 1, .value = owned(
                1,
            ) },
            .{ .slot = 5, .value = owned(
                5,
            ) },
            .{ .slot = 9, .value = owned(
                9,
            ) },
        },
        .owners = &.{
            .{ .scope = 2, .slot = 9 }, .{ .scope = 1, .slot = 5 }, .{ .scope = 0, .slot = 1 },
        },
    };
    for ([_]u64{ 0, 173, std.math.maxInt(u64) }) |input| {
        const args = try projection.encode(
            struct { frame: Activation, bits: u64 },
            a,
            .{ .frame = initial, .bits = input },
        );
        defer a.free(args);
        var session = try base.Session.start(a, &prepared, args, .{});
        defer session.deinit();
        try std.testing.expect(try session.run(null) == .yielded);
        const checkpoint = try session.checkpoint(a);
        defer a.free(checkpoint);
        var restored = try base.Session.restore(a, &prepared, checkpoint, .{});
        defer restored.deinit();
        try restored.resumeYield();
        const result = try restored.run(null);
        try std.testing.expect(result == .completed);
        var decoded = try projection.decode(Output, a, try restored.bytes(&result.completed));
        defer decoded.deinit();
        try std.testing.expect(decoded.value.valid);
        try std.testing.expect(!decoded.value.oversized_valid and !decoded.value.narrow_valid);
        try std.testing.expectEqual(input, decoded.value.bits);
        try std.testing.expectEqualDeep(initial, decoded.value.original);
        const expected: Activation = .{
            .position = 17,
            .scope = 2,
            .bindings = &.{
                .{ .slot = 1, .value = owned(
                    1,
                ) },
                .{
                    .slot = 5,
                    .value = .{ .schema = 1, .body = .{ .scalar = std.mem.toBytes(input) } },
                },
            },
            .owners = &.{.{ .scope = 0, .slot = 1 }},
        };
        try std.testing.expectEqualDeep(expected, decoded.value.changed);
        try std.testing.expectEqualDeep(
            data.graph.Value{ .schema = 1, .body = .{ .scalar = @splat(0) } },
            decoded.value.overwritten.bindings[1].value,
        );
    }
}

fn prepareSparseFrames() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const input_type = try projection.schema(Input, &b);
    const output = try projection.schema(Result, &b);
    const entry = try b.declare(&.{input_type}, output, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const moved = try b.variable(d.schema);
    const written = try b.variable(d.schema);
    const cleared = try b.variable(d.schema);
    const pruned = try b.variable(d.schema);
    const original = try b.variable(d.public);
    const projected = try b.variable(d.public);
    var body = try b.pure(try e.tuple(output, &.{
        try b.reference(projected), try b.reference(original),
    }));
    body = try b.bind(original, try e.call(d.to_public, &.{try b.reference(saved)}), body);
    body = try b.bind(projected, try e.call(d.to_public, &.{try b.reference(pruned)}), body);
    body = try b.bind(pruned, try e.call(d.drop, &.{
        try b.reference(cleared), try e.field(input, 6),
    }), body);
    body = try b.bind(cleared, try e.call(d.clear, &.{
        try b.reference(written), try e.field(input, 5),
    }), body);
    body = try b.bind(written, try e.call(d.write, &.{
        try b.reference(moved), try e.field(input, 3), try e.field(input, 4),
    }), body);
    body = try b.bind(moved, try e.call(d.scope, &.{
        try b.reference(saved), try e.field(input, 1), try e.field(input, 2),
    }), body);
    body = try b.bind(saved, try e.call(
        d.from_public,
        &.{try e.field(input, 0)},
    ), try b.term(.{ .yield_then = body }));
    try b.define(entry, body);
    const image = try support.encode(b.module(entry, e.unit));
    defer a.free(image);
    return base.Prepared.init(a, image);
}

fn prepareScalarFrames() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const output = try projection.schema(Output, &b);
    const scalar = try projection.schema(frames.Scalar, &b);
    const entry = try b.declare(&.{ d.public, e.integer }, output, &.{}, &.{});
    const original = try b.variable(d.schema);
    const written = try b.variable(d.schema);
    const pruned = try b.variable(d.schema);
    const generic = try b.variable(d.schema);
    const bits = try b.variable(e.integer);
    const valid = try b.variable(e.boolean);
    const oversized_valid = try b.variable(e.boolean);
    const narrow_valid = try b.variable(e.boolean);
    const projected = try b.variable(d.public);
    const overwritten = try b.variable(d.public);
    const saved = try b.variable(d.public);
    const slot = try b.constant(u64, 5);
    const scalar_value = try e.tuple(scalar, &.{ try b.constant(u64, 1), try e.param(entry, 1) });
    const generic_value = try e.literal(data.graph.Value, .{
        .schema = 1,
        .body = .{ .scalar = @splat(0) },
    });
    var body = try b.pure(try e.tuple(output, &.{
        try b.reference(projected),
        try b.reference(overwritten),
        try b.reference(saved),
        try b.reference(bits),
        try b.reference(valid),
        try b.reference(oversized_valid),
        try b.reference(narrow_valid),
    }));
    body = try b.bind(saved, try e.call(d.to_public, &.{try b.reference(original)}), body);
    body = try b.bind(overwritten, try e.call(d.to_public, &.{try b.reference(generic)}), body);
    body = try b.bind(projected, try e.call(d.to_public, &.{try b.reference(pruned)}), body);
    body = try b.bind(generic, try e.call(d.write, &.{
        try b.reference(pruned), slot, generic_value,
    }), body);
    const width = try b.constant(u64, frames.block_slots);
    body = try b.bind(narrow_valid, try e.call(d.valid, &.{
        try b.reference(pruned), try b.constant(u64, 5),
    }), body);
    body = try b.bind(oversized_valid, try e.call(d.valid, &.{ try e.replace(
        try b.reference(pruned),
        @backingInt(frames.Field.bindings),
        try e.literal([]const []const frames.Slot, &.{&oversized_block}),
    ), try b.constant(u64, 1000) }), body);
    body = try b.bind(valid, try e.call(d.valid, &.{ try b.reference(pruned), width }), body);
    body = try b.bind(bits, try e.call(d.read_raw, &.{ try b.reference(pruned), slot }), body);
    body = try b.bind(pruned, try e.call(d.drop, &.{
        try b.reference(written), try e.literal([]const u64, &.{9}),
    }), try b.term(.{ .yield_then = body }));
    body = try b.bind(written, try e.call(d.write_raw, &.{
        try b.reference(original), slot, scalar_value,
    }), body);
    try b.define(entry, try b.bind(original, try e.call(
        d.from_public,
        &.{try e.param(entry, 0)},
    ), body));
    const image = try support.encode(b.module(entry, e.unit));
    defer a.free(image);
    return base.Prepared.init(a, image);
}

const Output = struct {
    changed: Activation,
    overwritten: Activation,
    original: Activation,
    bits: u64,
    valid: bool,
    oversized_valid: bool,
    narrow_valid: bool,
};

const oversized_block: [frames.block_slots + 1]frames.Slot = @splat(.absent);

const frame_scalar: data.graph.Value = .{ .schema = 1, .body = .{ .scalar = @splat(0) } };

const sparse_initial: Activation = .{
    .position = 17,
    .scope = 2,
    .bindings = &.{
        .{ .slot = 1, .value = owned(
            1,
        ) },
        .{ .slot = 3, .value = owned(
            3,
        ) },
        .{ .slot = 5, .value = owned(
            5,
        ) },
        .{ .slot = 8, .value = owned(
            8,
        ) },
        .{ .slot = 9, .value = frame_scalar },
    },
    .owners = &.{
        .{ .scope = 2, .slot = 8 },
        .{ .scope = 2, .slot = 3 },
        .{ .scope = 1, .slot = 5 },
        .{ .scope = 0, .slot = 1 },
    },
};

const sparse_cases = [_]struct {
    target: u64,
    value: data.graph.Value,
    owners: []const data.process_state.Owner,
}{
    .{ .target = 4, .value = owned(55), .owners = &.{
        .{ .scope = 4, .slot = 5 }, .{ .scope = 0, .slot = 1 },
    } },
    .{ .target = 1, .value = owned(55), .owners = &.{
        .{ .scope = 1, .slot = 5 }, .{ .scope = 0, .slot = 1 },
    } },
    .{ .target = 2, .value = frame_scalar, .owners = &.{.{ .scope = 0, .slot = 1 }} },
};

const references = @import("references.zig");
const Id = data.program.Id;
const SlotEntry = struct { key: u64, value: frames.Slot };
const MappingEntry = struct { key: u64, value: data.graph.NodeRef };
const ReferenceInput = struct {
    slots: []const SlotEntry,
    mapping: []const MappingEntry,
    prefix: []const data.graph.NodeRef,
    owners: []const data.process_state.Owner,
};
const ReferenceOutput = struct {
    walked: []const data.graph.NodeRef,
    changed: Activation,
    original: Activation,
    slots: []const SlotEntry,
    original_slots: []const SlotEntry,
};
const ReferenceDriver = struct {
    e: Author,
    d: frames.Definition,
    refs: references.Definition,
    entry: Id,
    input: Id,
    saved: Id,
    mapping: Id,
    prefix: Id,
    walked: Id,
    rebased: Id,
};

const ReferencePrepared = struct {
    core: base.Prepared,
    conversions: []Id,

    fn deinit(self: *ReferencePrepared) void {
        self.core.deinit();
        a.free(self.conversions);
    }
};

fn prepareReferenceFrames(comptime direct: bool) !ReferencePrepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const refs = try references.define(Activation, &b);
    const output = try projection.schema(ReferenceOutput, &b);
    const entry = try b.declare(&.{try projection.schema(ReferenceInput, &b)}, output, &.{}, &.{});
    const c: ReferenceDriver = .{
        .e = e,
        .d = d,
        .refs = refs,
        .entry = entry,
        .input = try e.param(entry, 0),
        .saved = try b.variable(d.schema),
        .mapping = try b.variable(refs.map.tree),
        .prefix = try b.variable(refs.refs.table),
        .walked = try b.variable(refs.refs.table),
        .rebased = try b.variable(d.schema),
    };
    var body = try referenceObservations(c, output);
    body = try b.term(.{ .yield_then = body });
    body = try b.bind(c.rebased, try referenceRebase(c, direct), body);
    body = try b.term(.{ .yield_then = body });
    body = try b.bind(c.walked, try referenceWalk(c, direct), body);
    body = try b.term(.{ .yield_then = body });
    body = try referenceConstruction(c, body);
    try b.define(entry, body);
    return prepareReferenceDriver(c);
}

fn prepareReferenceDriver(c: ReferenceDriver) !ReferencePrepared {
    const b = c.e.b;
    const scalar = try @import("scalar.zig").define(b);
    var compiled = try source.lowerObserved(a, b.module(c.entry, c.e.unit), .{ .recovery = true });
    defer compiled.deinit();
    var conversions: std.ArrayList(Id) = .empty;
    defer conversions.deinit(a);
    const functions = [_]Id{ c.d.to_public, c.d.from_public, scalar.encode };
    for (compiled.parameters) |binding| {
        if (std.mem.indexOfScalar(Id, &functions, binding.source_function) == null) continue;
        if (std.mem.indexOfScalar(Id, conversions.items, binding.function) != null) continue;
        try conversions.append(a, binding.function);
    }
    const image = try support.encodeCompiled(&compiled);
    defer a.free(image);
    var core = try base.Prepared.init(a, image);
    errdefer core.deinit();
    return .{ .core = core, .conversions = try conversions.toOwnedSlice(a) };
}

fn installSlots(e: Author, d: frames.Definition) !Id {
    const b = e.b;
    const entries = try projection.schema([]const SlotEntry, b);
    const install = try b.declare(&.{ entries, e.integer, d.schema }, d.schema, &.{}, &.{});
    const list = try e.param(install, 0);
    const index = try e.param(install, 1);
    const frame = try e.param(install, 2);
    const entry = try e.required(list, index);
    const key = try e.field(entry, 0);
    const absent = try b.variable(e.unit);
    const value = try b.variable(try projection.schema(data.graph.Value, b));
    const raw = try b.variable(try projection.schema(frames.Scalar, b));
    const written = try b.variable(d.schema);
    const after = try e.binary(.integer_add, index, e.one);
    const next = try e.call(install, &.{ list, after, try b.reference(written) });
    const visit = try b.term(.{ .match_sum = .{ .value = try e.field(entry, 1), .cases = &.{
        .{ .variable = absent, .body = try e.call(install, &.{ list, after, frame }) },
        .{ .variable = value, .body = try b.bind(written, try e.call(d.write, &.{
            frame, key, try b.reference(value),
        }), next) },
        .{ .variable = raw, .body = try b.bind(written, try e.call(d.write_raw, &.{
            frame, key, try b.reference(raw),
        }), next) },
    } } });
    try b.define(install, try e.when(
        try e.binary(.less, index, try b.primitive(e.integer, .sequence_length, &.{list}, 0)),
        visit,
        try b.pure(frame),
    ));
    return install;
}

fn observedSlots(e: Author, d: frames.Definition) !Id {
    const b = e.b;
    const entries = try projection.schema([]const SlotEntry, b);
    const entry = try projection.schema(SlotEntry, b);
    const observe = try b.declare(&.{
        d.blocks, e.integer, e.integer, entries,
    }, entries, &.{}, &.{});
    const blocks = try e.param(observe, 0);
    const index = try e.param(observe, 1);
    const offset = try e.param(observe, 2);
    const prior = try e.param(observe, 3);
    const length = struct {
        fn of(author: Author, sequence: Id) !Id {
            return author.b.primitive(author.integer, .sequence_length, &.{sequence}, 0);
        }
    };
    const block = try e.required(blocks, index);
    const slot = try e.required(block, offset);
    const key = try e.binary(.integer_add, try e.binary(
        .integer_mul,
        index,
        try b.constant(u64, frames.block_slots),
    ), offset);
    const after = try e.binary(.integer_add, offset, e.one);
    const kept = try b.primitive(entries, .sequence_append, &.{
        prior, try e.tuple(entry, &.{ key, slot }),
    }, 0);
    const tag = try b.primitive(e.integer, .variant_tag, &.{slot}, 0);
    const within = try e.when(
        try e.binary(.equal, tag, e.zero),
        try e.call(observe, &.{ blocks, index, after, prior }),
        try e.call(observe, &.{ blocks, index, after, kept }),
    );
    const advance = try e.call(observe, &.{
        blocks, try e.binary(.integer_add, index, e.one), e.zero, prior,
    });
    try b.define(observe, try e.when(
        try e.binary(.less, index, try length.of(e, blocks)),
        try e.when(try e.binary(.less, offset, try length.of(e, block)), within, advance),
        try b.pure(prior),
    ));
    return observe;
}

fn referenceConstruction(c: ReferenceDriver, tail: Id) !Id {
    const e = c.e;
    const b = e.b;
    const written = try b.variable(c.d.schema);
    const frame = try e.tuple(c.d.schema, &.{
        try b.constant(u64, 7),
        try b.constant(u64, 7),
        try e.field(try b.reference(written), @backingInt(frames.Field.bindings)),
        try e.field(c.input, 3),
        try e.field(try b.reference(written), @backingInt(frames.Field.masks)),
        try e.field(try b.reference(written), @backingInt(frames.Field.summary)),
    });
    var body = try b.bind(c.saved, try b.pure(frame), tail);
    body = try b.bind(written, try e.call(try installSlots(e, c.d), &.{
        try e.field(c.input, 0), e.zero,
        try e.tuple(c.d.schema, &.{
            try b.constant(u64, 7),
            try b.constant(u64, 7),
            try e.literal([]const []const frames.Slot, &.{}),
            try e.literal([]const data.process_state.Owner, &.{}),
            try e.literal([]const u64, &.{}),
            try e.literal([]const u64, &.{}),
        }),
    }), body);
    body = try b.bind(c.mapping, try e.call(c.refs.map.from_sequence, &.{
        try e.field(c.input, 1),
    }), body);
    return b.bind(c.prefix, try e.call(c.refs.refs.from_sequence, &.{
        try e.field(c.input, 2),
    }), body);
}

fn referenceWalk(c: ReferenceDriver, comptime direct: bool) !Id {
    const e = c.e;
    const b = e.b;
    if (direct) return e.call(c.d.walk_references, &.{
        try b.reference(c.saved), try b.reference(c.prefix),
    });
    const public = try b.variable(c.d.public);
    const projected = try e.call(c.d.to_public, &.{try b.reference(c.saved)});
    const walked = try e.call(c.refs.walk, &.{
        try b.reference(public), try b.reference(c.prefix),
    });
    return b.bind(public, projected, walked);
}

fn referenceRebase(c: ReferenceDriver, comptime direct: bool) !Id {
    const e = c.e;
    const b = e.b;
    if (direct) return e.call(c.d.rebase_references, &.{
        try b.reference(c.saved), try b.reference(c.mapping),
    });
    const public = try b.variable(c.d.public);
    const changed = try b.variable(c.d.public);
    const projected = try e.call(c.d.to_public, &.{try b.reference(c.saved)});
    const rebased = try e.call(c.refs.rebase, &.{
        try b.reference(public), try b.reference(c.mapping),
    });
    const hydrated = try e.call(c.d.from_public, &.{try b.reference(changed)});
    return b.bind(public, projected, try b.bind(changed, rebased, hydrated));
}

fn referenceObservations(c: ReferenceDriver, output: Id) !Id {
    const e = c.e;
    const b = e.b;
    const walked = try b.variable(c.refs.refs.sequence);
    const changed = try b.variable(c.d.public);
    const original = try b.variable(c.d.public);
    const entries = try projection.schema([]const SlotEntry, b);
    const slots = try b.variable(entries);
    const original_slots = try b.variable(entries);
    const observe = try observedSlots(e, c.d);
    const empty = try e.literal([]const SlotEntry, &.{});
    var body = try b.pure(try e.tuple(output, &.{
        try b.reference(walked), try b.reference(changed),        try b.reference(original),
        try b.reference(slots),  try b.reference(original_slots),
    }));
    body = try b.bind(original_slots, try e.call(observe, &.{
        try e.field(try b.reference(c.saved), 2), e.zero, e.zero, empty,
    }), body);
    body = try b.bind(slots, try e.call(observe, &.{
        try e.field(try b.reference(c.rebased), 2), e.zero, e.zero, empty,
    }), body);
    body = try b.bind(original, try e.call(c.d.to_public, &.{try b.reference(c.saved)}), body);
    body = try b.bind(changed, try e.call(c.d.to_public, &.{try b.reference(c.rebased)}), body);
    return b.bind(walked, try e.call(c.refs.refs.to_sequence, &.{
        try b.reference(c.walked),
    }), body);
}

const ReferenceRun = struct {
    decoded: projection.Owned(ReferenceOutput),
    walk_steps: usize,
    rebase_steps: usize,
    walk_conversions: u64,
    rebase_conversions: u64,
};

fn runReferenceFrames(prepared: *ReferencePrepared, input: ReferenceInput) !ReferenceRun {
    const bytes = try projection.encode(ReferenceInput, a, input);
    defer a.free(bytes);
    var session = try base.Session.start(a, &prepared.core, bytes, .{});
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .yielded);
    const constructed = session.transitions;
    var conversions: u64 = 0;
    session.entry_counter = .{ .functions = prepared.conversions, .count = &conversions };
    try session.resumeYield();
    try std.testing.expect(try session.run(null) == .yielded);
    const walked = session.transitions;
    const walk_conversions = conversions;
    conversions = 0;
    try session.resumeYield();
    try std.testing.expect(try session.run(null) == .yielded);
    const rebased = session.transitions;
    const rebase_conversions = conversions;
    session.entry_counter = null;
    try session.resumeYield();
    const result = try session.run(null);
    try std.testing.expect(result == .completed);
    return .{
        .decoded = try projection.decode(ReferenceOutput, a, try session.bytes(&result.completed)),
        .walk_steps = walked - constructed,
        .rebase_steps = rebased - walked,
        .walk_conversions = walk_conversions,
        .rebase_conversions = rebase_conversions,
    };
}

const raw_reference_slots = [_]SlotEntry{
    .{ .key = 0, .value = .{ .scalar = .{ .schema = 7, .bits = 0 } } },
    .{ .key = 17, .value = .{ .scalar = .{ .schema = 7, .bits = 0xfedcba9876543210 } } },
    .{ .key = 255, .value = .{ .scalar = .{
        .schema = 7,
        .bits = std.math.maxInt(u64),
    } } },
};
const mixed_reference_slots = [_]SlotEntry{
    .{ .key = 0, .value = .{ .value = frame_scalar } },
    .{ .key = 2, .value = .{ .scalar = .{ .schema = 7, .bits = 7 } } },
    .{ .key = 3, .value = .{ .value = .{ .schema = 7, .body = .{ .blob = .{ .id = 7 } } } } },
    .{ .key = 5, .value = .{ .value = .{ .schema = 7, .body = .{ .reference = .{ .id = 7 } } } } },
    .{ .key = 7, .value = .{ .value = owned(8) } },
    .{ .key = 9, .value = .{ .value = owned(9) } },
    .{ .key = 200, .value = .{ .value = .{
        .schema = 7,
        .body = .{ .reference = .{ .id = 7 } },
    } } },
    raw_reference_slots[2],
};
const reference_mapping = [_][]const MappingEntry{
    &.{},
    &.{.{ .key = 99, .value = .{ .id = 100 } }},
    &.{.{ .key = 7, .value = .{ .id = 7 } }},
    &.{ .{ .key = 7, .value = .{ .id = 8 } }, .{ .key = 8, .value = .{ .id = 9 } } },
    &.{ .{ .key = 8, .value = .{ .id = 70 } }, .{ .key = 9, .value = .{ .id = 80 } } },
};

fn mappedReference(id: u64, mapping: []const MappingEntry) u64 {
    for (mapping) |entry| if (entry.key == id) return entry.value.id;
    return id;
}

fn expectedReferenceSlot(slot: frames.Slot, mapping: []const MappingEntry) frames.Slot {
    var result = slot;
    switch (result) {
        .absent, .scalar => {},
        .value => |*value| switch (value.body) {
            .scalar, .blob => {},
            .reference => |*node| node.id = mappedReference(node.id, mapping),
            .owned => |*owner| owner.node.id = mappedReference(owner.node.id, mapping),
        },
    }
    return result;
}

fn expectReferenceLaws(
    input: ReferenceInput,
    actual: ReferenceOutput,
    public: ReferenceOutput,
) !void {
    try std.testing.expectEqualDeep(public.walked, actual.walked);
    try std.testing.expectEqualDeep(public.changed, actual.changed);
    try std.testing.expectEqualDeep(public.original, actual.original);
    try std.testing.expectEqualDeep(input.slots, actual.original_slots);
    try std.testing.expectEqualDeep(input.owners, actual.changed.owners);
    try std.testing.expectEqual(@as(u64, 7), actual.changed.scope);
    try std.testing.expectEqual(@as(u64, 7), actual.changed.position);
    try std.testing.expectEqual(input.slots.len, actual.slots.len);
    for (input.slots, actual.slots) |before, after| {
        try std.testing.expectEqual(before.key, after.key);
        try std.testing.expectEqualDeep(
            expectedReferenceSlot(before.value, input.mapping),
            after.value,
        );
    }
}

test "direct frame references preserve occurrence order raw slots and predecessor versions" {
    var direct = try prepareReferenceFrames(true);
    defer direct.deinit();
    var public = try prepareReferenceFrames(false);
    defer public.deinit();
    const prefix = [_]data.graph.NodeRef{ .{ .id = 91 }, .{ .id = 7 } };
    for ([_][]const SlotEntry{ &.{}, &raw_reference_slots, &mixed_reference_slots }) |slots| {
        const owners: []const data.process_state.Owner = if (slots.len == mixed_reference_slots.len)
            &.{ .{ .scope = 7, .slot = 9 }, .{ .scope = 7, .slot = 7 } }
        else
            &.{};
        for (reference_mapping) |mapping| {
            const input: ReferenceInput = .{
                .slots = slots,
                .mapping = mapping,
                .prefix = &prefix,
                .owners = owners,
            };
            var actual = try runReferenceFrames(&direct, input);
            defer actual.decoded.deinit();
            var expected = try runReferenceFrames(&public, input);
            defer expected.decoded.deinit();
            try expectReferenceLaws(input, actual.decoded.value, expected.decoded.value);
            const occurrences: []const data.graph.NodeRef = if (owners.len != 0)
                &.{
                    .{ .id = 91 }, .{ .id = 7 }, .{ .id = 7 },
                    .{ .id = 8 },  .{ .id = 9 }, .{ .id = 7 },
                }
            else
                &prefix;
            try std.testing.expectEqualDeep(occurrences, actual.decoded.value.walked);
        }
    }
}

const ValueChange = union(enum) { unchanged: void, changed: data.graph.Value };
const ValueInput = struct { value: data.graph.Value, mapping: []const MappingEntry };
const ValueOutput = struct { change: ValueChange, expected: data.graph.Value };

fn prepareValueRebase() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try references.defineValueRebase(&b);
    const generic = try references.define(data.graph.Value, &b);
    const output = try projection.schema(ValueOutput, &b);
    const entry = try b.declare(&.{try projection.schema(ValueInput, &b)}, output, &.{}, &.{});
    const input = try e.param(entry, 0);
    const mapping = try b.variable(d.map.tree);
    const changed = try b.variable(d.result);
    const expected = try b.variable(try projection.schema(data.graph.Value, &b));
    var body = try b.pure(try e.tuple(output, &.{
        try b.reference(changed), try b.reference(expected),
    }));
    body = try b.bind(expected, try e.call(generic.rebase, &.{
        try e.field(input, 0), try b.reference(mapping),
    }), body);
    body = try b.bind(changed, try e.call(d.rebase, &.{
        try e.field(input, 0), try b.reference(mapping),
    }), body);
    body = try b.bind(mapping, try e.call(d.map.from_sequence, &.{try e.field(input, 1)}), body);
    try b.define(entry, body);
    return support.prepare(b.module(entry, e.unit));
}

fn expectValueChange(prepared: *base.Prepared, input: ValueInput) !void {
    const bytes = try projection.encode(ValueInput, a, input);
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var result = try projection.decode(ValueOutput, a, try session.bytes(&outcome.completed));
    defer result.deinit();
    const expected = expectedReferenceSlot(.{ .value = input.value }, input.mapping).value;
    const actual = switch (result.value.change) {
        .unchanged => input.value,
        .changed => |value| value,
    };
    try std.testing.expectEqualDeep(expected, actual);
    try std.testing.expectEqualDeep(result.value.expected, actual);
    const differs = switch (input.value.body) {
        .scalar, .blob => false,
        .reference => |node| node.id != mappedReference(node.id, input.mapping),
        .owned => |owner| owner.node.id != mappedReference(owner.node.id, input.mapping),
    };
    try std.testing.expectEqual(differs, result.value.change == .changed);
}

test "value rebase changes exactly mapped node ids in each graph value variant" {
    var prepared = try prepareValueRebase();
    defer prepared.deinit();
    const values = [_]data.graph.Value{
        frame_scalar,
        .{ .schema = 7, .body = .{ .blob = .{ .id = 7 } } },
        .{ .schema = 7, .body = .{ .reference = .{ .id = 7 } } },
        owned(7),
    };
    for (values) |value| for (reference_mapping) |mapping| {
        try expectValueChange(&prepared, .{ .value = value, .mapping = mapping });
    };
}

fn measuredReferenceSlots(width: usize, reference_count: usize) ![]SlotEntry {
    const slots = try a.alloc(SlotEntry, width);
    for (slots, 0..) |*slot, i| slot.* = .{
        .key = @as(u64, @intCast(i)) * 3,
        .value = if (i < reference_count)
            .{ .value = .{ .schema = 7, .body = .{ .reference = .{
                .id = 7 + @as(u64, @intCast(i % 2)),
            } } } }
        else
            .{ .scalar = .{ .schema = 7, .bits = 0xfedcba9876543210 + @as(u64, @intCast(i)) } },
    };
    return slots;
}

test "direct frame traversal reduces base work across scalar widths and reference density" {
    var direct = try prepareReferenceFrames(true);
    defer direct.deinit();
    var public = try prepareReferenceFrames(false);
    defer public.deinit();
    const Case = struct { width: usize, refs: usize, mapping: usize = 3 };
    const cases = [_]Case{
        .{ .width = 8, .refs = 2 },
        .{ .width = 64, .refs = 2 },
        .{ .width = 256, .refs = 2 },
        .{ .width = 16, .refs = 16 },
        .{ .width = 64, .refs = 2, .mapping = 1 },
        .{ .width = 64, .refs = 0 },
    };
    for (cases) |case| {
        const slots = try measuredReferenceSlots(case.width, case.refs);
        defer a.free(slots);
        const input: ReferenceInput = .{
            .slots = slots,
            .mapping = reference_mapping[case.mapping],
            .prefix = &.{.{ .id = 91 }},
            .owners = &.{},
        };
        var actual = try runReferenceFrames(&direct, input);
        defer actual.decoded.deinit();
        var expected = try runReferenceFrames(&public, input);
        defer expected.decoded.deinit();
        try expectReferenceLaws(input, actual.decoded.value, expected.decoded.value);
        try std.testing.expect(actual.walk_steps < expected.walk_steps);
        try std.testing.expect(actual.rebase_steps < expected.rebase_steps);
        try std.testing.expectEqual(@as(u64, 0), actual.walk_conversions);
        try std.testing.expectEqual(@as(u64, 0), actual.rebase_conversions);
        try std.testing.expect(expected.walk_conversions > 0);
        try std.testing.expect(expected.rebase_conversions > 0);
        std.debug.print(
            "frame references width={d} refs={d} mapping={d}: walk={d}/{d} rebase={d}/{d}\n",
            .{
                case.width,          case.refs,         case.mapping,
                expected.walk_steps, actual.walk_steps, expected.rebase_steps,
                actual.rebase_steps,
            },
        );
    }
}

const BoundaryInput = struct {
    frame: Activation,
    cleared: u64,
    raw_slot: u64,
    raw: frames.Scalar,
    width: u64,
};
const BoundaryOutput = struct {
    roundtrip: Activation,
    changed: Activation,
    bits: u64,
    valid: bool,
    narrow: bool,
};

fn prepareBoundaries() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const output = try projection.schema(BoundaryOutput, &b);
    const entry = try b.declare(&.{try projection.schema(BoundaryInput, &b)}, output, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const cleared = try b.variable(d.schema);
    const written = try b.variable(d.schema);
    const roundtrip = try b.variable(d.public);
    const changed = try b.variable(d.public);
    const bits = try b.variable(e.integer);
    const valid = try b.variable(e.boolean);
    const narrow = try b.variable(e.boolean);
    const width = try e.field(input, 4);
    var body = try b.pure(try e.tuple(output, &.{
        try b.reference(roundtrip), try b.reference(changed), try b.reference(bits),
        try b.reference(valid),     try b.reference(narrow),
    }));
    body = try b.bind(narrow, try e.call(d.valid, &.{
        try b.reference(written), try e.binary(.integer_sub, width, e.one),
    }), body);
    body = try b.bind(valid, try e.call(d.valid, &.{ try b.reference(written), width }), body);
    body = try b.bind(bits, try e.call(d.read_raw, &.{
        try b.reference(written), try e.field(input, 2),
    }), body);
    body = try b.bind(changed, try e.call(d.to_public, &.{try b.reference(written)}), body);
    body = try b.bind(written, try e.call(d.write_raw, &.{
        try b.reference(cleared), try e.field(input, 2), try e.field(input, 3),
    }), body);
    body = try b.bind(cleared, try e.call(d.clear, &.{
        try b.reference(saved), try e.field(input, 1),
    }), body);
    body = try b.bind(roundtrip, try e.call(d.to_public, &.{try b.reference(saved)}), body);
    const hydrated = try e.call(d.from_public, &.{try e.field(input, 0)});
    try b.define(entry, try b.bind(saved, hydrated, body));
    return support.prepare(b.module(entry, e.unit));
}

fn boundaryBinding(slot: u64) data.process_state.Binding {
    const value: data.graph.Value = .{ .schema = 1, .body = .{ .scalar = std.mem.toBytes(slot) } };
    return .{ .slot = slot, .value = value };
}

fn expectBoundaries(
    prepared: *base.Prepared,
    slots: []const u64,
    cleared: u64,
    raw_slot: u64,
    width: u64,
) !void {
    var bindings: [8]data.process_state.Binding = undefined;
    for (slots, 0..) |slot, i| bindings[i] = boundaryBinding(slot);
    const frame: Activation = .{
        .position = 3,
        .scope = 0,
        .bindings = bindings[0..slots.len],
        .owners = &.{},
    };
    const raw: frames.Scalar = .{ .schema = 2, .bits = 0xfedcba9876543210 };
    const bytes = try projection.encode(BoundaryInput, a, .{
        .frame = frame,
        .cleared = cleared,
        .raw_slot = raw_slot,
        .raw = raw,
        .width = width,
    });
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var result = try projection.decode(BoundaryOutput, a, try session.bytes(&outcome.completed));
    defer result.deinit();
    try std.testing.expectEqualDeep(frame, result.value.roundtrip);
    var expected: [9]data.process_state.Binding = undefined;
    var count: usize = 0;
    var placed = false;
    for (slots) |slot| {
        if (!placed and raw_slot < slot) {
            expected[count] = .{ .slot = raw_slot, .value = .{
                .schema = raw.schema,
                .body = .{ .scalar = std.mem.toBytes(raw.bits) },
            } };
            count += 1;
            placed = true;
        }
        if (slot == cleared or slot == raw_slot) continue;
        expected[count] = boundaryBinding(slot);
        count += 1;
    }
    if (!placed) {
        expected[count] = .{ .slot = raw_slot, .value = .{
            .schema = raw.schema,
            .body = .{ .scalar = std.mem.toBytes(raw.bits) },
        } };
        count += 1;
    }
    try std.testing.expectEqualDeep(expected[0..count], result.value.changed.bindings);
    try std.testing.expectEqual(raw.bits, result.value.bits);
    try std.testing.expect(result.value.valid and !result.value.narrow);
}

test "block frames keep bindings across block boundaries, a single high slot and the empty frame" {
    var prepared = try prepareBoundaries();
    defer prepared.deinit();
    try expectBoundaries(&prepared, &.{ 15, 16, 17, 255, 256 }, 16, 31, 257);
    try expectBoundaries(&prepared, &.{ 15, 16, 17, 255, 256 }, 255, 15, 257);
    try expectBoundaries(&prepared, &.{1000}, 5, 0, 1001);
    try expectBoundaries(&prepared, &.{1000}, 1000, 1000, 1001);
    try expectBoundaries(&prepared, &.{}, 0, 17, 18);
    try expectBoundaries(&prepared, &.{ 0, 16 }, 0, 256, 257);
    try expectBoundaries(&prepared, &.{ 0, 16 }, 0, 32, 33);
    try expectBoundaries(&prepared, &.{1023}, 1023, 1024, 1025);
    try expectBoundaries(&prepared, &.{0}, 5, 2000, 2001);
    try expectBoundaries(&prepared, &.{ 600, 8000 }, 600, 5, 8001);
    try expectBoundaries(&prepared, &.{ 0, 8000 }, 0, 600, 8001);
    try expectBoundaries(&prepared, &.{ 5, 600, 8000 }, 600, 601, 8001);
    try expectBoundaries(&prepared, &.{ 5, 511, 512, 8000 }, 511, 7, 8001);
}

fn prepareAliases() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const Query = struct { frame: Activation, raw_slot: u64, blob: u64 };
    const entry = try b.declare(&.{try projection.schema(Query, &b)}, e.boolean, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const written = try b.variable(d.schema);
    const raw = try e.tuple(try projection.schema(frames.Scalar, &b), &.{
        e.one, try e.field(input, 2),
    });
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.field(input, 0),
    }), try b.bind(written, try e.call(d.write_raw, &.{
        try b.reference(saved), try e.field(input, 1), raw,
    }), try e.call(d.aliases, &.{ try b.reference(written), try e.field(input, 2) }))));
    return support.prepare(b.module(entry, e.unit));
}

test "block frames find a blob alias in any block and ignore raw scalar bits" {
    var prepared = try prepareAliases();
    defer prepared.deinit();
    const blob: data.graph.Value = .{ .schema = 3, .body = .{ .blob = .{ .id = 7 } } };
    const bindings = [_]data.process_state.Binding{
        .{ .slot = 3, .value = .{ .schema = 4, .body = .{ .reference = .{ .id = 7 } } } },
        .{ .slot = 33, .value = blob },
    };
    const Query = struct { frame: Activation, raw_slot: u64, blob: u64 };
    for ([_]struct { blob: u64, found: bool }{
        .{ .blob = 7, .found = true },
        .{ .blob = 8, .found = false },
    }) |case| {
        const bytes = try projection.encode(Query, a, .{
            .frame = .{ .position = 0, .scope = 0, .bindings = &bindings, .owners = &.{} },
            .raw_slot = 20,
            .blob = case.blob,
        });
        defer a.free(bytes);
        var session = try base.Session.start(a, &prepared, bytes, .{});
        defer session.deinit();
        const outcome = try session.run(null);
        try std.testing.expect(outcome == .completed);
        var found = try projection.decode(bool, a, try session.bytes(&outcome.completed));
        defer found.deinit();
        try std.testing.expectEqual(case.found, found.value);
    }
}

const ProjectionCost = struct { hydrate: u64, project: u64 };

fn prepareProjectionCost() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const entry = try b.declare(&.{d.public}, d.public, &.{}, &.{});
    const saved = try b.variable(d.schema);
    const projected = try e.call(d.to_public, &.{try b.reference(saved)});
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.param(entry, 0),
    }), try b.term(.{ .yield_then = projected })));
    return support.prepare(b.module(entry, e.unit));
}

fn projectionCost(prepared: *base.Prepared, slots: []const u64) !ProjectionCost {
    var bindings: [16]data.process_state.Binding = undefined;
    for (slots, 0..) |slot, i| bindings[i] = .{ .slot = slot, .value = .{
        .schema = 1,
        .body = .{ .scalar = std.mem.toBytes(slot) },
    } };
    const frame: Activation = .{
        .position = 0,
        .scope = 0,
        .bindings = bindings[0..slots.len],
        .owners = &.{},
    };
    const bytes = try projection.encode(Activation, a, frame);
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .yielded);
    const hydrated = session.transitions;
    try session.resumeYield();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var result = try projection.decode(Activation, a, try session.bytes(&outcome.completed));
    defer result.deinit();
    try std.testing.expectEqualDeep(frame, result.value);
    return .{ .hydrate = hydrated, .project = session.transitions - hydrated };
}

const parent_projections = [_]struct { slots: []const u64, transitions: u64 }{
    .{ .slots = &.{}, .transitions = 20 },
    .{ .slots = &.{ 0, 1, 2 }, .transitions = 159 },
    .{ .slots = &.{ 0, 240, 478 }, .transitions = 159 },
    .{ .slots = &.{478}, .transitions = 52 },
    .{ .slots = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14 }, .transitions = 917 },
    .{ .slots = &.{ 15, 16, 17, 255, 256 }, .transitions = 284 },
    .{ .slots = &.{1024}, .transitions = 52 },
    .{ .slots = &.{1502}, .transitions = 52 },
    .{ .slots = &.{2047}, .transitions = 52 },
    .{ .slots = &.{2048}, .transitions = 52 },
    .{ .slots = &.{4095}, .transitions = 52 },
    .{ .slots = &.{8191}, .transitions = 52 },
    .{ .slots = &.{ 0, 5000 }, .transitions = 109 },
    .{ .slots = &.{ 0, 1502 }, .transitions = 109 },
    .{ .slots = &.{ 1502, 1503 }, .transitions = 109 },
    .{ .slots = &.{ 0, 1024, 2048 }, .transitions = 159 },
    .{ .slots = &.{ 600, 8000 }, .transitions = 109 },
    .{ .slots = &.{ 0, 512, 1024, 1536, 2048, 2560, 3072, 3584 }, .transitions = 495 },
};

test "projection transitions follow bound slots, not the highest bound slot" {
    var prepared = try prepareProjectionCost();
    defer prepared.deinit();
    for (parent_projections) |case| {
        const cost = try projectionCost(&prepared, case.slots);
        try std.testing.expect(cost.project <= case.transitions);
    }
    const near = try projectionCost(&prepared, &.{ 0, 16, 46 });
    const far = try projectionCost(&prepared, &.{ 0, 240, 478 });
    try std.testing.expectEqual(near.project, far.project);
    const low = try projectionCost(&prepared, &.{14});
    for ([_]u64{ 511, 512, 1022, 1024, 1502, 2047, 2048, 4095, 8191 }) |slot| {
        const high = try projectionCost(&prepared, &.{slot});
        try std.testing.expectEqual(low.project, high.project);
    }
    const split = try projectionCost(&prepared, &.{ 0, 1502 });
    const distant = try projectionCost(&prepared, &.{ 0, 5000 });
    try std.testing.expectEqual(split.project, distant.project);
}

const SummaryInput = struct { frame: Activation, summary: []const u64, width: u64 };
const SummaryOutput = struct { canonical: bool, forged: bool };

fn prepareSummaryValidity() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const output = try projection.schema(SummaryOutput, &b);
    const entry = try b.declare(&.{try projection.schema(SummaryInput, &b)}, output, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const canonical = try b.variable(e.boolean);
    const forged = try b.variable(e.boolean);
    const width = try e.field(input, 2);
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.field(input, 0),
    }), try b.bind(canonical, try e.call(d.valid, &.{
        try b.reference(saved), width,
    }), try b.bind(forged, try e.call(d.valid, &.{ try e.replace(
        try b.reference(saved),
        @backingInt(frames.Field.summary),
        try e.field(input, 1),
    ), width }), try b.pure(try e.tuple(output, &.{
        try b.reference(canonical), try b.reference(forged),
    }))))));
    return support.prepare(b.module(entry, e.unit));
}

fn summaryEntry(block: u64) u64 {
    const group = block - block % frames.summary_blocks;
    return (@as(u64, 1) << @intCast(32 + block % frames.summary_blocks)) | group;
}

test "frame validity accepts only the sorted summary of nonempty block groups" {
    var prepared = try prepareSummaryValidity();
    defer prepared.deinit();
    var bindings: [3]data.process_state.Binding = undefined;
    for ([_]u64{ 5, 600, 8000 }, 0..) |slot, i| bindings[i] = boundaryBinding(slot);
    const frame: Activation = .{ .position = 0, .scope = 0, .bindings = &bindings, .owners = &.{} };
    const low = summaryEntry(0);
    const middle = summaryEntry(37);
    const high = summaryEntry(500);
    const cases = [_]struct { summary: []const u64, valid: bool }{
        .{ .summary = &.{ low, middle, high }, .valid = true },
        .{ .summary = &.{ low, high }, .valid = false },
        .{ .summary = &.{ middle, low, high }, .valid = false },
        .{ .summary = &.{ 0, low, middle, high }, .valid = false },
        .{ .summary = &.{ low, middle, high, 64 }, .valid = false },
        .{ .summary = &.{ low, middle, high, summaryEntry(511) }, .valid = false },
        .{ .summary = &.{ low | summaryEntry(1), middle, high }, .valid = false },
        .{ .summary = &.{ low, middle, middle, high }, .valid = false },
        .{ .summary = &.{ low, middle | 1, high }, .valid = false },
        .{ .summary = &.{}, .valid = false },
    };
    for (cases) |case| {
        const bytes = try projection.encode(SummaryInput, a, .{
            .frame = frame,
            .summary = case.summary,
            .width = 8001,
        });
        defer a.free(bytes);
        var session = try base.Session.start(a, &prepared, bytes, .{});
        defer session.deinit();
        const outcome = try session.run(null);
        try std.testing.expect(outcome == .completed);
        var result = try projection.decode(SummaryOutput, a, try session.bytes(&outcome.completed));
        defer result.deinit();
        try std.testing.expect(result.value.canonical);
        try std.testing.expectEqual(case.valid, result.value.forged);
    }
}

fn expectRefused(prepared: *base.Prepared, comptime T: type, input: T) !void {
    const bytes = try projection.encode(T, a, input);
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    try std.testing.expect(try session.run(refusal_steps) == .failed);
}

const refusal_steps = 4096;

test "frames refuse a block number of 2^32 or more before growing" {
    const distant = @as(u64, 1) << 36;
    var summary = try prepareSummaryValidity();
    defer summary.deinit();
    const far = [_]data.process_state.Binding{boundaryBinding(distant)};
    try expectRefused(&summary, SummaryInput, .{
        .frame = .{ .position = 0, .scope = 0, .bindings = &far, .owners = &.{} },
        .summary = &.{},
        .width = distant + 1,
    });
    var aliases = try prepareAliases();
    defer aliases.deinit();
    const near = [_]data.process_state.Binding{boundaryBinding(5)};
    const Query = struct { frame: Activation, raw_slot: u64, blob: u64 };
    try expectRefused(&aliases, Query, .{
        .frame = .{ .position = 0, .scope = 0, .bindings = &near, .owners = &.{} },
        .raw_slot = distant,
        .blob = 7,
    });
}

const WriteInput = struct { frame: Activation, slot: u64, value: data.graph.Value };

fn prepareWriteCost() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const d = try frames.define(&b);
    const entry = try b.declare(&.{try projection.schema(WriteInput, &b)}, d.public, &.{}, &.{});
    const input = try e.param(entry, 0);
    const saved = try b.variable(d.schema);
    const written = try b.variable(d.schema);
    const projected = try e.call(d.to_public, &.{try b.reference(written)});
    try b.define(entry, try b.bind(saved, try e.call(d.from_public, &.{
        try e.field(input, 0),
    }), try b.term(.{ .yield_then = try b.bind(written, try e.call(d.write, &.{
        try b.reference(saved), try e.field(input, 1), try e.field(input, 2),
    }), try b.term(.{ .yield_then = projected })) })));
    return support.prepare(b.module(entry, e.unit));
}

fn writeCost(prepared: *base.Prepared, slots: []const u64, slot: u64) !u64 {
    var bindings: [4]data.process_state.Binding = undefined;
    for (slots, 0..) |bound, i| bindings[i] = boundaryBinding(bound);
    const bytes = try projection.encode(WriteInput, a, .{
        .frame = .{ .position = 0, .scope = 0, .bindings = bindings[0..slots.len], .owners = &.{} },
        .slot = slot,
        .value = boundaryBinding(slot).value,
    });
    defer a.free(bytes);
    var session = try base.Session.start(a, prepared, bytes, .{});
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .yielded);
    const before = session.transitions;
    try session.resumeYield();
    try std.testing.expect(try session.run(null) == .yielded);
    return session.transitions - before;
}

test "marking an empty block of the first summary group costs the same at any block" {
    var prepared = try prepareWriteCost();
    defer prepared.deinit();
    const first = try writeCost(&prepared, &.{40}, 0);
    for ([_]u64{ 5, 16, 31 }) |slot| {
        try std.testing.expectEqual(first, try writeCost(&prepared, &.{40}, slot));
    }
    const far = try writeCost(&prepared, &.{600}, 512);
    try std.testing.expectEqual(far, try writeCost(&prepared, &.{600}, 560));
}
