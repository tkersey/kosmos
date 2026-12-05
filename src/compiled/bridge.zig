// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const g = data.graph;
const ps = data.process_state;
const kci = @import("kci.zig");
const ops = @import("../base/ops.zig");
const repr = @import("repr.zig");
const lower = @import("lower.zig");
const engine = @import("engine.zig");
const codec = @import("codec.zig");
const Reachable = @import("../interpreter_v2/value_projection.zig").Reachable;

pub const Error = codec.Error || engine.Error || data.state_image.Error ||
    error{ InvalidBridge, UnsupportedValue };

pub const Known = struct { word: repr.Word, schema: u64, bytes: []const u8 };

pub const Exact = struct {
    compiled: *const lower.Compiled,
    identity: [32]u8,
    known: ?Known = null,

    pub fn toState(
        self: Exact,
        arena: std.mem.Allocator,
        backing: std.mem.Allocator,
        encoded: *std.ArrayList([]u8),
        machine: *const engine.Engine,
    ) Error!ps.State {
        if (!machine.isParked()) return error.InvalidBridge;
        const suspended = machine.suspension();
        const frames = suspended.frames;
        const nodes = try arena.alloc(ps.Node, frames.len + 1);
        var blobs: std.ArrayList(g.Blob) = .empty;
        var encoder: Encoding = .{
            .exact = self,
            .arena = arena,
            .backing = backing,
            .encoded = encoded,
            .blobs = &blobs,
        };
        for (frames, 0..) |frame, index| {
            const block = suspended.siteAt(index);
            nodes[index + 1] = .{
                .record = .{ .continuation = .{
                    .source_block = block,
                    .parent = if (index == 0) null else .{ .id = index },
                } },
                .activation = try encoder.activation(
                    frame.function,
                    block,
                    machine.registersOf(index),
                ),
            };
        }
        const payload = suspended.payload;
        nodes[0] = .{ .record = .{ .pending = .{
            .effect = suspended.effect,
            .payload = try encoder.value(payload.word, @intCast(payload.schema)),
            .continuation = .{ .id = frames.len },
            .source_block = suspended.site,
        } } };
        return .{
            .program_identity = self.identity,
            .status = .parked,
            .roots = .{ .pending = .{ .id = 0 } },
            .nodes = nodes,
            .blobs = blobs.items,
        };
    }

    pub fn toBytes(
        self: Exact,
        allocator: std.mem.Allocator,
        machine: *const engine.Engine,
        destination: data.state_image.Destination,
    ) Error!data.state_image.Serialization {
        return self.serialize(allocator, machine, destination, null);
    }

    pub fn serialize(
        self: Exact,
        allocator: std.mem.Allocator,
        machine: *const engine.Engine,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var encoded: std.ArrayList([]u8) = .empty;
        defer for (encoded.items) |bytes| allocator.free(bytes);
        const state = try self.toState(arena.allocator(), allocator, &encoded, machine);
        return data.state_image.serialize(allocator, state, destination, hasher);
    }

    pub fn fromState(
        self: Exact,
        scratch: std.mem.Allocator,
        heap: *repr.Heap,
        state: ps.State,
        machine: *engine.Engine,
    ) Error!void {
        return self.restore(scratch, heap, state, machine, null);
    }

    pub fn fromReachable(
        self: Exact,
        scratch: std.mem.Allocator,
        heap: *repr.Heap,
        graph: *Reachable,
        machine: *engine.Engine,
    ) Error!void {
        return self.restore(scratch, heap, graph.state, machine, graph);
    }

    fn restore(
        self: Exact,
        scratch: std.mem.Allocator,
        heap: *repr.Heap,
        state: ps.State,
        machine: *engine.Engine,
        graph: ?*Reachable,
    ) Error!void {
        if (state.status != .parked or !std.mem.eql(u8, &state.program_identity, &self.identity))
            return error.InvalidBridge;
        const pending = try node(state, state.roots.pending orelse return error.InvalidBridge);
        if (pending.record != .pending) return error.InvalidBridge;
        const request = pending.record.pending;
        const chain = try self.sites(scratch, state, request.continuation);
        defer scratch.free(chain);
        const perform = self.compiled.image.terminator(chain[chain.len - 1].block);
        if (request.effect != perform.target or request.payload.schema != perform.schema)
            return error.InvalidBridge;
        var decoding: Decoding = .{ .exact = self, .heap = heap, .blobs = state.blobs };
        var count: usize = 0;
        for (chain) |site| count += @intFromBool(
            self.compiled.anchored[site.block] != data.analysis_sets.empty,
        );
        const rows = try scratch.alloc([]const ps.Binding, count);
        defer scratch.free(rows);
        var reference: ?g.NodeRef = request.continuation;
        var index = chain.len;
        while (reference) |current| {
            index -= 1;
            const frame = try node(state, current);
            const activation = frame.activation orelse return error.InvalidBridge;
            const bindings = try decoding.bindings(activation, chain[index]);
            if (bindings.len != 0) {
                count -= 1;
                rows[count] = bindings;
            }
            reference = frame.record.continuation.parent;
        }
        if (graph) |projection| {
            projection.nodes.clearAndFree(projection.scratch);
            projection.state.nodes = &.{};
        }
        defer decoding.deinit();
        const payload = try decoding.value(request.payload);
        {
            errdefer heap.drop(&self.compiled.catalog, payload.schema, payload.word);
            try machine.park(chain, payload);
        }
        errdefer machine.discard();
        for (chain, 0..) |site, frame| {
            if (self.compiled.anchored[site.block] == data.analysis_sets.empty) continue;
            for (rows[count]) |binding| {
                const value = try decoding.value(binding.value);
                machine.setRegister(frame, @intCast(binding.slot), value.word);
            }
            count += 1;
        }
    }

    fn sites(
        self: Exact,
        scratch: std.mem.Allocator,
        state: ps.State,
        top: g.NodeRef,
    ) Error![]engine.Site {
        var count: usize = 0;
        var reference: ?g.NodeRef = top;
        while (reference) |current| {
            if (count == state.nodes.len) return error.InvalidBridge;
            const record = (try node(state, current)).record;
            if (record != .continuation) return error.InvalidBridge;
            count += 1;
            reference = record.continuation.parent;
        }
        const chain = try scratch.alloc(engine.Site, count);
        errdefer scratch.free(chain);
        reference = top;
        while (reference) |current| {
            count -= 1;
            const record = state.nodes[@intCast(current.id)].record;
            chain[count] = continuationSite(self.compiled.program, record) orelse
                return error.InvalidBridge;
            const block = chain[count].block;
            if (self.compiled.facts.live[block].len == 0) return error.InvalidBridge;
            const expected: kci.Code = if (count + 1 == chain.len) .perform else .call;
            if (self.compiled.image.terminator(block).code != expected) return error.InvalidBridge;
            reference = record.continuation.parent;
        }
        return chain;
    }
};

pub fn continuationSite(program: data.activation.Program, record: g.Node) ?engine.Site {
    if (record != .continuation) return null;
    const block = record.continuation.source_block;
    if (block >= program.blocks.len) return null;
    const function = program.blocks[@intCast(block)].function;
    return .{ .function = @intCast(function), .block = @intCast(block) };
}

fn node(state: ps.State, reference: g.NodeRef) Error!ps.Node {
    if (reference.id >= state.nodes.len) return error.InvalidBridge;
    return state.nodes[@intCast(reference.id)];
}

const Encoding = struct {
    exact: Exact,
    arena: std.mem.Allocator,
    backing: std.mem.Allocator,
    encoded: *std.ArrayList([]u8),
    blobs: *std.ArrayList(g.Blob),

    fn activation(
        self: *Encoding,
        function: u32,
        block: u32,
        registers: engine.Registers,
    ) Error!ps.Activation {
        const compiled = self.exact.compiled;
        const code = compiled.program.blocks[block];
        const layout = compiled.program.functions[function].layout.slots;
        const spills = compiled.spills(block);
        const bindings = try self.arena.alloc(ps.Binding, spills.count());
        var members = spills.iterator();
        for (bindings) |*binding| {
            const slot: usize = @intCast(members.next().?);
            binding.* = .{
                .slot = slot,
                .value = try self.value(registers.get(slot), @intCast(layout[slot])),
            };
        }
        return .{
            .position = code.instructions.len,
            .scope = code.custody,
            .bindings = bindings,
            .owners = &.{},
        };
    }

    fn value(self: *Encoding, word: repr.Word, schema: u32) Error!g.Value {
        const compiled = self.exact.compiled;
        if (data.scalar.width(compiled.program.schemas[schema]) != null)
            return .{ .schema = schema, .body = .{ .scalar = ops.bitsOf(word) } };
        const id = self.blobs.items.len;
        if (self.exact.known) |known| if (known.word == word and known.schema == schema) {
            try self.blobs.append(self.arena, .{ .schema = schema, .bytes = known.bytes });
            return .{ .schema = schema, .body = .{ .blob = .{ .id = id } } };
        };
        var encoder: codec.Encoder = .{ .catalog = &compiled.catalog, .allocator = self.arena };
        try self.encoded.ensureUnusedCapacity(self.arena, 1);
        const bytes = try encoder.encodeAlloc(schema, word, self.backing);
        self.encoded.appendAssumeCapacity(bytes);
        try self.blobs.append(self.arena, .{ .schema = schema, .bytes = bytes });
        return .{ .schema = schema, .body = .{ .blob = .{ .id = id } } };
    }
};

const Decoding = struct {
    exact: Exact,
    heap: *repr.Heap,
    blobs: []const g.Blob,
    codec: ?codec.Codec = null,

    fn deinit(self: *Decoding) void {
        if (self.codec) |*decoder| decoder.deinit();
    }

    fn value(self: *Decoding, input: g.Value) Error!repr.Native {
        const compiled = self.exact.compiled;
        if (input.schema >= compiled.program.schemas.len) return error.InvalidBridge;
        const schema: u32 = @intCast(input.schema);
        switch (input.body) {
            .scalar => |bits| {
                const shape = compiled.program.schemas[schema];
                if (data.scalar.width(shape) == null) return error.InvalidBridge;
                try data.scalar.validate(shape, bits);
                return .{ .word = ops.index(bits), .schema = schema };
            },
            .blob => |reference| {
                if (reference.id >= self.blobs.len) return error.InvalidBridge;
                const blob = self.blobs[@intCast(reference.id)];
                if (blob.schema != input.schema) return error.InvalidBridge;
                if (self.exact.known) |known| if (known.schema == schema and
                    std.mem.eql(u8, known.bytes, blob.bytes))
                    return .{ .word = known.word, .schema = schema };
                if (self.codec == null)
                    self.codec = .{ .catalog = &compiled.catalog, .heap = self.heap };
                return .{ .word = try self.codec.?.decode(schema, blob.bytes), .schema = schema };
            },
            .reference, .owned => return error.UnsupportedValue,
        }
    }

    fn bindings(
        self: *Decoding,
        activation_value: ps.Activation,
        site: engine.Site,
    ) Error![]const ps.Binding {
        const compiled = self.exact.compiled;
        const spills = compiled.spills(site.block);
        const code = compiled.program.blocks[site.block];
        if (activation_value.bindings.len != spills.count() or activation_value.owners.len != 0 or
            activation_value.position != code.instructions.len or
            activation_value.scope != code.custody) return error.InvalidBridge;
        const layout = compiled.program.functions[site.function].layout.slots;
        var members = spills.iterator();
        for (activation_value.bindings) |binding| {
            const slot: usize = @intCast(members.next().?);
            if (binding.slot != slot or binding.value.schema != layout[slot])
                return error.InvalidBridge;
        }
        return activation_value.bindings;
    }
};
