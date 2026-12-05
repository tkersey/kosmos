const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const g = data.graph;
const profile = @import("../base/profile.zig");
const Store = @import("../interpreter_v2/store.zig").Store;
const Values = @import("../interpreter_v2/values.zig").Values;
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const ops = @import("../base/ops.zig");
const generate = @import("generate.zig");
const a = std.testing.allocator;

const schemas = [_]p.Schema{
    .unit,
    .boolean,
    .i8,
    .i16,
    .i32,
    .i64,
    .u8,
    .u16,
    .u32,
    .u64,
    .bytes,
    .text,
    .{ .product = &.{ 9, 10, 1 } },
    .{ .sum = &.{ 0, 9, 12 } },
    .{ .seq = 12 },
    .{ .vector = .{ .element = 9, .maximum = 3 } },
    .{ .array = .{ .element = 6, .length = 2 } },
    .{ .bounded_bytes = 4 },
    .{ .bounded_text = 4 },
    .{ .enumeration = &.{ 0, 3, 9 } },
    .{ .product = &.{} },
    .{ .sum = &.{ 0, 20 } },
    .{ .seq = 13 },
    .{ .product = &.{ 14, 21, 22, 15 } },
};

const Pair = struct {
    store: Store,
    arena: std.heap.ArenaAllocator,
    values: Values,
    catalog: repr.Catalog,
    heap: repr.Heap,
    decoder: codec.Codec,
    encoder: codec.Encoder,
    native: repr.Repr,
    out: std.ArrayList(u8) = .empty,

    fn init(self: *Pair) !void {
        self.store = .{ .allocator = a };
        self.arena = .init(a);
        self.values = .{
            .allocator = self.arena.allocator(),
            .schemas = &schemas,
            .store = &self.store,
            .aggregate_storage = .structured,
        };
        const facts = try data.admission.schemas(self.arena.allocator(), &schemas);
        self.catalog = try repr.Catalog.init(a, &schemas, facts.minimum);
        self.heap = .{ .backing = a };
        self.decoder = .{ .catalog = &self.catalog, .heap = &self.heap };
        self.encoder = .{ .catalog = &self.catalog, .allocator = a };
        self.native = .{ .schemas = &schemas, .catalog = &self.catalog, .heap = &self.heap };
        self.out = .empty;
    }

    fn deinit(self: *Pair) void {
        self.out.deinit(a);
        self.encoder.deinit();
        self.decoder.deinit();
        self.heap.deinit();
        self.catalog.deinit(a);
        self.arena.deinit();
        self.store.deinit();
    }

    fn encoded(self: *Pair, value: repr.Native) ![]const u8 {
        self.out.clearRetainingCapacity();
        try self.encoder.encode(value.schema, value.word, &self.out);
        return self.out.items;
    }

    fn agree(self: *Pair, expected: g.Value, actual: repr.Native) !void {
        try std.testing.expectEqualSlices(
            u8,
            try self.values.bytes(&expected),
            try self.encoded(actual),
        );
    }

    fn accessors(self: *Pair, expected: g.Value, actual: repr.Native) !void {
        switch (self.catalog.kind(actual.schema)) {
            .product => for (0..schemas[@intCast(actual.schema)].product.len) |i| {
                const field = try self.native.project(actual, i);
                try self.agree(try self.values.project(expected, i), field);
                self.native.release(field);
            },
            .sum, .tag => {
                const tag = try self.native.variantTag(actual);
                try std.testing.expectEqual(try self.values.variantTag(expected), tag);
                const payload = try self.native.variantPayload(actual, tag);
                try self.agree(try self.values.variantPayload(expected, tag), payload);
                self.native.release(payload);
            },
            .sequence => try self.elements(expected, actual),
            .blob => try std.testing.expectEqualSlices(
                u8,
                try self.values.blobBytes(expected),
                try self.native.blobBytes(actual),
            ),
            .scalar => try std.testing.expectEqual(
                self.values.bits(expected),
                self.native.bits(actual),
            ),
            .empty => {},
        }
    }

    fn elements(self: *Pair, expected: g.Value, actual: repr.Native) !void {
        const left = try self.values.collection(expected);
        const right = try self.native.collection(
            .{ .word = actual.word, .schema = actual.schema, .owned = false },
        );
        try std.testing.expectEqual(left.count, right.count);
        for (0..@intCast(right.count)) |i| {
            const element = try self.native.get(right, i);
            try self.agree(try self.values.get(left, i), element);
        }
    }
};

test "generated values round-trip and match base accessors across the admitted schema tags" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    var covered: std.EnumSet(p.SchemaTag) = .empty;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    for (0..schemas.len) |schema| {
        covered.insert(std.meta.activeTag(schemas[schema]));
        for (0..200) |_| {
            bytes.clearRetainingCapacity();
            try generate.value(a, prng.random(), &schemas, schema, &bytes);
            const expected = try pair.store.literal(
                &schemas,
                .{ .schema = schema, .bytes = bytes.items },
            );
            const actual: repr.Native = .{
                .word = try pair.decoder.decode(schema, bytes.items),
                .schema = schema,
            };
            try std.testing.expectEqualSlices(u8, bytes.items, try pair.encoded(actual));
            try pair.agree(expected, actual);
            try pair.accessors(expected, actual);
            pair.native.release(actual);
            try std.testing.expectEqual(@as(u64, 0), pair.heap.live_cells);
        }
    }
    for (std.meta.tags(p.SchemaTag)) |tag|
        try std.testing.expectEqual(profile.permitsSchema(tag), covered.contains(tag));
}

test "malformed value fixtures return their expected errors and leave zero live cells" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    try std.testing.expectError(error.InvalidScalar, pair.decoder.decode(1, &.{2}));
    try std.testing.expectError(error.InvalidValue, pair.decoder.decode(13, &.{3}));
    try std.testing.expectError(
        error.InvalidValue,
        pair.decoder.decode(17, &.{ 5, 1, 2, 3, 4, 5 }),
    );
    try std.testing.expectError(error.InvalidUtf8, pair.decoder.decode(11, &.{ 1, 0xff }));
    try std.testing.expectError(error.InvalidScalar, pair.decoder.decode(19, &.{ 4, 0, 0, 0 }));
    try std.testing.expectError(error.Truncated, pair.decoder.decode(9, &.{ 1, 2, 3 }));
    try std.testing.expectError(error.NonCanonical, pair.decoder.decode(6, &.{ 1, 2 }));
    try std.testing.expectError(error.Truncated, pair.decoder.decode(14, &.{0x80}));
    const overlong: [10]u8 = @splat(0xff);
    try std.testing.expectError(error.InvalidLength, pair.decoder.decode(14, &overlong));
    const huge = [_]u8{ 0x80, 0x80, 0x80, 0x80, 0x80, 0x20 };
    try std.testing.expectError(error.Truncated, pair.decoder.decode(14, &huge));
    try std.testing.expectError(error.Truncated, pair.decoder.decode(22, &(huge ++ .{0})));
    try std.testing.expectError(error.Truncated, pair.decoder.decode(14, &.{ 2, 9, 0, 0 }));
    try std.testing.expectEqual(0, pair.heap.live_cells);
    const least = [_]u64{ 0, 1, 1, 2, 4, 8, 1, 2, 4, 8, 1, 1, 10, 1, 1, 1, 2, 1, 1, 4, 0, 1, 1, 4 };
    try std.testing.expectEqualSlices(u64, &least, pair.catalog.minimum);
}

const Meters = struct {
    fn extent(heap: *repr.Heap) !void {
        _ = try heap.extent(1 << 33);
    }

    fn blob(heap: *repr.Heap, size: usize) !void {
        _ = try heap.blob(size);
    }

    fn allocate(heap: *repr.Heap) !void {
        _ = try heap.allocate(2);
    }

    fn metered(parent: std.mem.Allocator) !void {
        var meter: repr.Metered = .{ .parent = parent };
        _ = try meter.allocator().alloc(u8, 1);
    }

    fn blobOf(native: *repr.Repr, parts: []const []const u8) !void {
        _ = try ops.blob(native, 10, parts);
    }
};

test "extent, blob, cell and allocator refusals are witnessed as allocation" {
    var heap: repr.Heap = .{ .backing = a, .limit_words = 4 };
    defer heap.deinit();
    const Refused = repr.Decided(void){ .refused = .allocation };
    try std.testing.expectEqual(Refused, try repr.decide(.segment, Meters.extent, .{&heap}));
    try std.testing.expectEqual(Refused, try repr.decide(.segment, Meters.blob, .{ &heap, 64 }));
    try std.testing.expect(try repr.decide(.segment, Meters.blob, .{ &heap, 8 }) == .done);
    var refused: repr.Heap = .{ .backing = std.testing.failing_allocator };
    defer refused.deinit();
    try std.testing.expectEqual(Refused, try repr.decide(.segment, Meters.allocate, .{&refused}));
    const failing = std.testing.failing_allocator;
    try std.testing.expectEqual(Refused, try repr.decide(.segment, Meters.metered, .{failing}));
}

test "overflowing the sum of two blob lengths propagates OutOfMemory through decide" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    repr.decision_hook.strict = false;
    defer repr.decision_hook.strict = true;
    const start: [*]const u8 = @ptrFromInt(0x1000);
    var length: usize = std.math.maxInt(usize) / 2 + 1;
    _ = &length;
    const half = start[0..length];
    const parts = [_][]const u8{ half, half };
    try std.testing.expectError(error.OutOfMemory, ops.blob(&pair.native, 10, &parts));
    const decided = repr.decide(.segment, Meters.blobOf, .{ &pair.native, &parts });
    try std.testing.expectError(error.OutOfMemory, decided);
}

const literal_source = @import("literals.zig");

test "admitted literals share canonical base and compiled views for every schema tag" {
    var pair: Pair = undefined;
    try pair.init();
    defer pair.deinit();
    const facts = try data.admission.schemas(pair.arena.allocator(), &schemas);
    var random = std.Random.DefaultPrng.init(0x5eed);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(a);
    for (0..schemas.len) |schema| {
        bytes.clearRetainingCapacity();
        try generate.value(a, random.random(), &schemas, schema, &bytes);
        const source = [_]p.Literal{.{ .schema = schema, .bytes = bytes.items }};
        try data.admission.value(a, &schemas, facts, source[0]);
        const entries = try literal_source.prepare(pair.arena.allocator(), &pair.catalog, &source);
        pair.values.prepared_literals = entries;
        pair.native.literals = entries;
        const base = try pair.values.constant(0);
        const generic = try pair.native.constant(0);
        try std.testing.expectEqual(pair.native.literal(0), generic.word);
        try std.testing.expectEqualSlices(u8, bytes.items, try pair.encoded(generic));
        try pair.agree(base, generic);
        try pair.accessors(base, generic);
    }
    try std.testing.expectError(error.NonCanonical, data.admission.value(
        a,
        &schemas,
        facts,
        .{ .schema = 6, .bytes = &.{ 1, 1 } },
    ));
}

const repeated_shapes = [_]p.Schema{
    .unit,
    .u8,
    .{ .array = .{ .element = 0, .length = 2 } },
    .{ .seq = 0 },
    .{ .seq = 2 },
};

test "compact literal extents include headers, logical repetitions and nested referents" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const facts = try data.admission.schemas(arena.allocator(), &repeated_shapes);
    var catalog = try repr.Catalog.init(a, &repeated_shapes, facts.minimum);
    defer catalog.deinit(a);
    const huge = [_]u8{ 0x80, 0x80, 0x80, 1 };
    const largest = @as([9]u8, @splat(0xff)) ++ [_]u8{1};
    var extent: literal_source.Extent = .{};
    const large: p.Literal = .{ .schema = 3, .bytes = &huge };
    const maximum: p.Literal = .{ .schema = 3, .bytes = &largest };
    try std.testing.expectError(
        error.LiteralExtent,
        literal_source.preflight(a, &catalog, large, &extent),
    );
    try std.testing.expectEqual(.bytes, extent.kind);
    try std.testing.expectEqual((1 << 24) + 16, extent.requested);
    try std.testing.expectError(
        error.LiteralExtent,
        literal_source.preflight(a, &catalog, maximum, &extent),
    );
    try std.testing.expectEqual(.length, extent.kind);
    try std.testing.expectEqual(std.math.maxInt(u64), extent.requested);
    const nested: p.Literal = .{ .schema = 4, .bytes = &.{100} };
    extent = .{ .limit = 4016 };
    try literal_source.preflight(a, &catalog, nested, &extent);
    try std.testing.expectEqual(extent.limit, extent.bytes);
    extent = .{ .limit = 4016, .bytes = 1 };
    try std.testing.expectError(
        error.LiteralExtent,
        literal_source.preflight(a, &catalog, nested, &extent),
    );
    try std.testing.expectEqual(4017, extent.requested);
}

test "base and both compiled literal accessors read the prepared typed scalar and array" {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const facts = try data.admission.schemas(arena.allocator(), &repeated_shapes);
    var catalog = try repr.Catalog.init(a, &repeated_shapes, facts.minimum);
    defer catalog.deinit(a);
    const originals = [_]p.Literal{
        .{ .schema = 1, .bytes = &.{1} },
        .{ .schema = 2, .bytes = &.{} },
    };
    const literals = try literal_source.prepare(arena.allocator(), &catalog, &originals);
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var store: Store = .{ .allocator = a };
    defer store.deinit();
    var native: repr.Repr = .{
        .schemas = &repeated_shapes,
        .catalog = &catalog,
        .heap = &heap,
        .literals = literals,
    };
    var values: Values = .{
        .allocator = arena.allocator(),
        .schemas = &repeated_shapes,
        .store = &store,
        .facts = facts,
        .prepared_literals = literals,
    };
    try std.testing.expectEqual(1, native.literal(0));
    try std.testing.expectEqual(ops.bitsOf(1), values.bits(try values.constant(0)));
    try std.testing.expectEqual(native.literal(0), (try native.constant(0)).word);
    const array = try native.constant(1);
    try std.testing.expect(repr.repeated(array.word));
    const items = try native.collection(array);
    try std.testing.expectEqual(2, items.count);
    try std.testing.expectEqual(items.count, (try values.collection(try values.constant(1))).count);
    const item = try native.get(items, 1);
    const copy = try native.replaced(2, items, 1, item);
    defer native.release(copy);
    try std.testing.expect(repr.unique(copy.word));
    try std.testing.expect(array.word != copy.word);
    try std.testing.expectEqual(2, repr.length(native.literal(1)));
}

const PopCase = struct {
    const Shape = enum { counted, plain, repeated };
    const Ownership = enum { unique, shared, borrowed };
    const Storage = enum { pair, singleton, empty_cell, empty };

    shape: Shape,
    ownership: Ownership,
    storage: Storage,

    fn run(case: PopCase, comptime last: bool) !void {
        const element: p.Schema = switch (case.shape) {
            .plain => .u8,
            .counted => .bytes,
            .repeated => .{ .product = &.{0} },
        };
        const shapes = [_]p.Schema{
            .unit,                      element,                .{ .seq = 1 },
            .{ .product = &.{ 1, 2 } }, .{ .sum = &.{ 0, 3 } }, .{ .sum = &.{ 0, 1 } },
            .{ .product = &.{ 2, 5 } },
        };
        var catalog = try repr.Catalog.init(a, &shapes, &@as([shapes.len]u64, @splat(0)));
        defer catalog.deinit(a);
        var heap: repr.Heap = .{ .backing = a };
        defer heap.deinit();
        var literals: repr.Heap = .{ .backing = a, .mortal = false };
        defer literals.deinit();
        var values: repr.Repr = .{ .heap = &heap, .catalog = &catalog, .schemas = &shapes };
        const sequence = try case.makeSequence(&heap, &literals);
        const source: repr.Native = .{
            .word = sequence,
            .schema = 2,
            .owned = case.ownership != .borrowed,
        };
        if (case.ownership == .shared) repr.dup(sequence);
        const cells = heap.live_cells;
        const words = heap.live_words;
        var snapshot: [4]repr.Word = @splat(0);
        const extent: usize = if (sequence == 0) 0 else if (repr.repeated(sequence)) 3 else 4;
        const raw: [*]const repr.Word = if (extent == 0) &snapshot else @ptrFromInt(sequence);
        @memcpy(snapshot[0..extent], raw[0..extent]);
        var refused: [3]bool = @splat(false);
        for (0..11) |budget| {
            const allocations = heap.statistics.allocations;
            heap.limit_words = words + budget;
            const opcode: p.Opcode = if (last) .sequence_pop_last else .sequence_pop;
            const result = ops.operate(opcode, &values, .{
                .destination = 0,
                .opcode = opcode,
                .operands = &.{0},
            }, if (last) 6 else 4, &[_]repr.Native{source});
            const claimed: usize = @intCast(heap.statistics.allocations - allocations);
            if (result) |done| {
                for (refused[0..claimed]) |cut| try std.testing.expect(cut);
                values.release(done.value);
                if (case.ownership != .unique) values.release(source);
                try std.testing.expectEqual(0, heap.live_cells);
                return;
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            refused[claimed] = true;
            try std.testing.expectEqualSlices(repr.Word, snapshot[0..extent], raw[0..extent]);
            try std.testing.expectEqual(cells, heap.live_cells);
            try std.testing.expectEqual(words, heap.live_words);
            if (case.shape != .plain) for (0..repr.length(sequence)) |i| {
                const item = repr.borrowedElement(sequence, i);
                const rc: u32 = if (case.shape == .repeated) repr.immortal else 1;
                try std.testing.expectEqual(rc, repr.header(item).rc);
            };
        }
        return error.MissingSuccessfulPop;
    }

    fn makeSequence(case: PopCase, heap: *repr.Heap, literals: *repr.Heap) !repr.Word {
        const count: usize = switch (case.storage) {
            .pair => 2,
            .singleton => 1,
            .empty_cell => 0,
            .empty => return 0,
        };
        if (case.shape == .repeated) {
            const cell = try literals.repeatedSequence(@intCast(count));
            repr.storage(cell)[0] = try literals.product(1);
            return cell;
        }
        const cell = try heap.sequence(count, 2);
        for (repr.elements(cell)[0..count], 0..) |*slot, i| {
            slot.* = if (case.shape == .plain) i + 1 else try heap.filled(&.{"x"});
        }
        return cell;
    }
};

test "refused sequence pops preserve every input cell through every result allocation" {
    for (std.enums.values(PopCase.Shape)) |shape| {
        for (std.enums.values(PopCase.Ownership)) |ownership| {
            for (std.enums.values(PopCase.Storage)) |storage| {
                if (shape == .repeated and storage == .empty_cell) continue;
                const case: PopCase = .{
                    .shape = shape,
                    .ownership = ownership,
                    .storage = storage,
                };
                try case.run(false);
                try case.run(true);
            }
        }
    }
}
