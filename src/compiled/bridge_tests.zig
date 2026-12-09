const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const engine = @import("engine.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const bridge = @import("bridge.zig");
const ps = data.process_state;
const a = std.testing.allocator;

const Pair = struct {
    reference: base.Session,
    compiled: *lower.Compiled,
    heap: repr.Heap,
    machine: engine.Engine,
    exact: bridge.Exact,

    fn init(self: *Pair, case: generate.Case, admitted: *const data.program_image.Admitted) !void {
        const effects: profile.Bridge = .{ .effects = admitted.program().effects };
        self.reference = try base.Session.initImage(a, case.image, case.arguments, effects);
        errdefer self.reference.deinit();
        self.compiled = try lower.compile(a, admitted, .{});
        errdefer self.compiled.deinit();
        self.heap = .{ .backing = a };
        self.machine = try engine.Engine.init(a, self.compiled, &self.heap, .{
            .registers = 1 << 15,
            .frames = 1 << 10,
        });
        self.exact = .{ .compiled = self.compiled, .identity = admitted.identity() };
        const program = self.compiled.program;
        const entry = program.functions[@intCast(program.roots.entry)];
        var inputs: [8]repr.Native = undefined;
        var decoder: codec.Codec = .{ .catalog = &self.compiled.catalog, .heap = &self.heap };
        defer decoder.deinit();
        var reader: data.wire.Reader = .{ .input = case.arguments };
        for (entry.inputs, inputs[0..entry.inputs.len]) |slot, *native| {
            const schema = entry.layout.slots[@intCast(slot)];
            native.* = .{ .word = try decoder.read(schema, &reader), .schema = schema };
        }
        try self.machine.start(self.compiled.image.entry, inputs[0..entry.inputs.len]);
    }

    fn deinit(self: *Pair) void {
        self.machine.deinit();
        self.heap.deinit();
        self.compiled.deinit();
        self.reference.deinit();
    }

    fn bridged(self: *Pair, refused: *Refused) !void {
        const expected = try self.reference.checkpoint(a);
        defer a.free(expected);
        const own = (try self.exact.toBytes(a, &self.machine, .{ .allocate = a })).bytes.?;
        defer a.free(own);
        try std.testing.expectEqualSlices(u8, expected, own);
        var restored = try engine.Engine.init(a, self.compiled, &self.heap, .{
            .registers = 1 << 15,
            .frames = 1 << 10,
        });
        defer restored.deinit();
        var state = try data.state_image.decodeGraph(a, expected);
        defer state.deinit();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const schemas = self.compiled.program.schemas;
        for (std.enums.values(Corruption)) |kind| {
            const bad = try corrupt(arena.allocator(), schemas, state.state, kind) orelse continue;
            const refusal = self.exact.fromState(a, &self.heap, bad, &restored);
            try std.testing.expectError(kind.refusal(), refusal);
            try std.testing.expect(!restored.isParked());
            refused.getPtr(kind).* += 1;
        }
        try self.exact.fromState(a, &self.heap, state.state, &restored);
        defer restored.discard();
        const again = (try self.exact.toBytes(a, &restored, .{ .allocate = a })).bytes.?;
        defer a.free(again);
        try std.testing.expectEqualSlices(u8, expected, again);
    }
};

const Corruption = enum {
    width,
    boolean,
    enumeration,
    tag,
    vector,
    payload,
    effect,

    fn refusal(self: Corruption) bridge.Error {
        return switch (self) {
            .width, .boolean, .enumeration => error.InvalidScalar,
            .tag, .vector => error.InvalidValue,
            .payload, .effect => error.InvalidBridge,
        };
    }
};

const Refused = std.EnumArray(Corruption, usize);

fn corrupt(
    arena: std.mem.Allocator,
    schemas: []const data.program.Schema,
    state: ps.State,
    kind: Corruption,
) !?ps.State {
    var result = state;
    const nodes = try arena.dupe(ps.Node, state.nodes);
    result.nodes = nodes;
    const pending = &nodes[@intCast(state.roots.pending.?.id)].record.pending;
    switch (kind) {
        .effect => pending.effect += 1,
        .payload => pending.payload =
            try retarget(arena, schemas, &result, pending.payload) orelse return null,
        else => {
            for (nodes) |*item| if (item.activation) |*activation| {
                for (activation.bindings, 0..) |binding, k| {
                    const value = try corrupted(arena, schemas, &result, binding.value, kind) orelse
                        continue;
                    const bindings = try arena.dupe(ps.Binding, activation.bindings);
                    bindings[k].value = value;
                    activation.bindings = bindings;
                    return result;
                }
            };
            pending.payload =
                try corrupted(arena, schemas, &result, pending.payload, kind) orelse return null;
        },
    }
    return result;
}

fn corrupted(
    arena: std.mem.Allocator,
    schemas: []const data.program.Schema,
    state: *ps.State,
    value: data.graph.Value,
    kind: Corruption,
) !?data.graph.Value {
    const shape = schemas[@intCast(value.schema)];
    var result = value;
    switch (value.body) {
        .scalar => {
            const bits = &result.body.scalar;
            const width = data.scalar.width(shape).?;
            if (kind == .width and width < 8) {
                bits[width] = 1;
            } else if (kind == .boolean and shape == .boolean) {
                bits[0] = 2;
            } else if (kind == .enumeration and shape == .enumeration) {
                var tag: u32 = 0;
                for (shape.enumeration) |member| tag = @max(tag, member +| 1);
                std.mem.writeInt(u32, bits[0..4], tag, .little);
            } else return null;
            return result;
        },
        .blob => |reference| {
            const count: u64 = switch (kind) {
                .tag => if (shape == .sum) shape.sum.len else return null,
                .vector => if (shape == .vector) shape.vector.maximum + 1 else return null,
                else => return null,
            };
            const blob = state.blobs[@intCast(reference.id)];
            var reader: data.wire.Reader = .{ .input = blob.bytes };
            _ = try reader.natural();
            var head: [10]u8 = undefined;
            var writer: data.wire.Writer = .{ .output = &head };
            try writer.natural(count);
            const rest = blob.bytes[reader.position..];
            const bytes = try std.mem.concat(arena, u8, &.{ head[0..writer.position], rest });
            return try appended(arena, state, blob.schema, bytes);
        },
        else => return null,
    }
}

fn retarget(
    arena: std.mem.Allocator,
    schemas: []const data.program.Schema,
    state: *ps.State,
    value: data.graph.Value,
) !?data.graph.Value {
    const scalar = value.body == .scalar;
    for (schemas, 0..) |shape, id| {
        if (id == value.schema or (data.scalar.width(shape) != null) != scalar) continue;
        if (scalar) return .{ .schema = id, .body = value.body };
        const bytes = state.blobs[@intCast(value.body.blob.id)].bytes;
        return try appended(arena, state, id, bytes);
    }
    return null;
}

fn appended(
    arena: std.mem.Allocator,
    state: *ps.State,
    schema: u64,
    bytes: []const u8,
) !data.graph.Value {
    const blobs = try arena.alloc(data.graph.Blob, state.blobs.len + 1);
    @memcpy(blobs[0..state.blobs.len], state.blobs);
    blobs[state.blobs.len] = .{ .schema = schema, .bytes = bytes };
    state.blobs = blobs;
    return .{ .schema = schema, .body = .{ .blob = .{ .id = state.blobs.len - 1 } } };
}

test "generated requests round-trip outer checkpoints and reject the sampled corruptions" {
    var bridges: usize = 0;
    var refused: Refused = .initFill(0);
    for (0..512) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(a, prng.random(), .{});
        defer case.deinit(a);
        const admitted = try data.program_image.Admitted.decode(a, case.image);
        defer admitted.deinit();
        var pair: Pair = undefined;
        try pair.init(case, admitted);
        defer pair.deinit();
        var reply: std.ArrayList(u8) = .empty;
        defer reply.deinit(a);
        for (0..64) |_| {
            const expected = pair.reference.run(null) catch break;
            const actual = try pair.machine.run(std.math.maxInt(u64));
            if (expected != .requested) break;
            try std.testing.expect(actual == .requested);
            try pair.bridged(&refused);
            bridges += 1;
            const effect = expected.requested.effect;
            const schema = pair.compiled.program.effects[@intCast(effect)].result;
            reply.clearRetainingCapacity();
            try generate.value(a, prng.random(), pair.compiled.program.schemas, schema, &reply);
            try pair.reference.replyBridge(
                pair.reference.program_identity,
                expected.requested.effect,
                reply.items,
            );
            var decoder: codec.Codec = .{ .catalog = &pair.compiled.catalog, .heap = &pair.heap };
            defer decoder.deinit();
            const word = try decoder.decode(schema, reply.items);
            try pair.machine.reply(.{ .word = word, .schema = schema });
        }
        if (pair.machine.isParked()) pair.machine.discard();
    }
    try std.testing.expect(bridges > 100);
    for (refused.values) |count| try std.testing.expect(count >= 8);
}

const scoped_custody = [_]data.activation.CustodyScope{ .{}, .{ .parent = 0 } };

fn nested(arena: std.mem.Allocator, image: []const u8) !?[]u8 {
    const admitted = try data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    var program = admitted.program();
    const functions = try arena.dupe(data.activation.Function, program.functions);
    const blocks = try arena.dupe(data.activation.Block, program.blocks);
    for (functions) |*function| function.custody = &scoped_custody;
    for (blocks, 0..) |*block, id| {
        const entry = functions[@intCast(block.function)].entry == id;
        block.custody = if (entry) 0 else 1;
    }
    program.functions = functions;
    program.blocks = blocks;
    const source_image = data.program_image.Image.unhinted(program);
    const bytes = try a.alloc(u8, try data.program_image.encodedLength(source_image));
    errdefer a.free(bytes);
    _ = try data.program_image.encode(arena, source_image, bytes);
    const rewritten = data.program_image.Admitted.decode(a, bytes) catch {
        a.free(bytes);
        return null;
    };
    rewritten.deinit();
    return bytes;
}

test "generated requests with nonzero custody round-trip the outer checkpoint" {
    var bridges: usize = 0;
    for (0..256) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(a, prng.random(), .{});
        defer case.deinit(a);
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const image = try nested(arena.allocator(), case.image) orelse continue;
        a.free(case.image);
        case.image = image;
        const admitted = try data.program_image.Admitted.decode(a, case.image);
        defer admitted.deinit();
        var pair: Pair = undefined;
        try pair.init(case, admitted);
        defer pair.deinit();
        const expected = pair.reference.run(null) catch continue;
        const actual = try pair.machine.run(std.math.maxInt(u64));
        if (expected != .requested) continue;
        try std.testing.expect(actual == .requested);
        if (pair.compiled.program.blocks[pair.machine.suspension().siteAt(0)].custody == 0) {
            pair.machine.discard();
            continue;
        }
        var refused: Refused = .initFill(0);
        try pair.bridged(&refused);
        pair.machine.discard();
        bridges += 1;
    }
    try std.testing.expect(bridges >= 16);
}
