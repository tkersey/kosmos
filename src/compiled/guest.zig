// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const projection = @import("../semantic/projection.zig");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const codec = @import("codec.zig");
const repr = @import("repr.zig");
const literals = @import("literals.zig");
const Prepared = @import("../interpreter_v2/prepared.zig").Prepared;
const Budget = @import("../interpreter_v2/allocation_budget.zig").Budget;
const Code = @import("code.zig").Code;

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var encodes: usize = 0;
    pub threadlocal var decodes: usize = 0;
} else void;

pub const Inputs = struct {
    proven: [4][4]std.atomic.Value(usize) = @splat(@splat(.init(unproven))),

    const unproven = std.math.maxInt(usize);

    pub fn holds(
        self: *const Inputs,
        helper: usize,
        position: usize,
        schema: data.program.Id,
    ) bool {
        if (helper >= self.proven.len or position >= self.proven[helper].len) return false;
        const index = std.math.cast(usize, schema) orelse return false;
        return index != unproven and self.proven[helper][position].load(.acquire) == index;
    }

    pub fn record(self: *Inputs, helper: usize, position: usize, schema: data.program.Id) void {
        if (helper >= self.proven.len or position >= self.proven[helper].len) return;
        const index = std.math.cast(usize, schema) orelse return;
        self.proven[helper][position].store(index, .release);
    }
};

pub const Binding = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    artifact_id: artifact.Digest,
    guest_id: artifact.Digest,
    guest: Prepared,
    schema: data.program.Id,
    format: projection.Format,
    encoded: std.atomic.Value(?*data.program.Literal) = .init(null),
    state: std.atomic.Value(State) = .init(.cold),
    extent: literals.Extent = .{},
    budget: Budget,
    heap: repr.Heap,
    word: repr.Word = 0,
    inputs: Inputs = .{},

    pub const State = enum(u8) { cold, preparing, ready, allocation, excess };

    pub fn create(
        a: std.mem.Allocator,
        guest: *const Prepared,
        runtime: trusted.View,
    ) !?*Binding {
        if (!artifact.hasProgramArgument(runtime.bundle())) return null;
        const program = runtime.program().program();
        const entry = program.functions[@intCast(program.roots.entry)];
        if (entry.inputs.len == 0) return error.InvalidState;
        const schema = entry.layout.slots[@intCast(entry.inputs[0])];
        var lease = try guest.clone();
        errdefer lease.deinit();
        const format = try projection.format(program.schemas, schema, null);
        const self = try a.create(Binding);
        self.* = .{
            .allocator = a,
            .schema = schema,
            .format = format,
            .guest = lease,
            .heap = .{ .backing = a, .mortal = false },
            .budget = .{ .parent = a, .limit = 0 },
            .artifact_id = runtime.identity(),
            .guest_id = (try lease.admitted()).identity(),
        };
        return self;
    }

    pub fn retain(self: *Binding) *Binding {
        const prior = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(prior > 0 and prior < std.math.maxInt(usize));
        return self;
    }

    pub fn release(self: *Binding) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        self.heap.deinit();
        if (self.encoded.load(.acquire)) |entry| self.discard(entry);
        self.guest.deinit();
        self.allocator.destroy(self);
    }

    pub fn matches(self: *const Binding, guest: [32]u8, runtime: [32]u8) bool {
        return std.mem.eql(u8, &self.guest_id, &guest) and
            std.mem.eql(u8, &self.artifact_id, &runtime);
    }

    fn discard(self: *Binding, value: *data.program.Literal) void {
        self.allocator.free(value.bytes);
        self.allocator.destroy(value);
    }

    pub fn literal(self: *Binding) !data.program.Literal {
        if (self.encoded.load(.acquire)) |entry| return entry.*;
        const a = self.allocator;
        const admitted = try self.guest.admitted();
        const bytes = try projection.encodeProgram(a, admitted, self.format);
        errdefer a.free(bytes);
        const entry = try a.create(data.program.Literal);
        entry.* = .{ .schema = self.schema, .bytes = bytes };
        if (builtin.is_test) Test.encodes += 1;
        if (self.encoded.cmpxchgStrong(null, entry, .acq_rel, .acquire)) |winner| {
            self.discard(entry);
            return winner.?.*;
        }
        return entry.*;
    }

    pub fn admittedLiteral(self: *const Binding) data.program.Literal {
        return self.encoded.load(.acquire).?.*;
    }

    pub fn prepare(self: *Binding, code: *const Code) error{InvalidState}!bool {
        if (!code.boundTo(self.artifact_id)) return error.InvalidState;
        const state = self.state.load(.acquire);
        switch (state) {
            .ready => return true,
            .excess, .preparing => return false,
            .cold, .allocation => {},
        }
        if (self.state.cmpxchgStrong(state, .preparing, .acq_rel, .acquire)) |changed|
            return changed == .ready;
        errdefer self.state.store(.cold, .release);
        var extent: literals.Extent = .{ .bytes = @max(code.literal_bytes, code.retained_bytes) };
        const word = self.decode(&code.main.catalog, &extent) catch |err| switch (err) {
            error.LiteralExtent => {
                self.extent = extent;
                self.state.store(.excess, .release);
                return false;
            },
            error.OutOfMemory => {
                self.state.store(.allocation, .release);
                return false;
            },
            else => return error.InvalidState,
        };
        self.word = word;
        self.extent = extent;
        if (builtin.is_test) Test.decodes += 1;
        self.state.store(.ready, .release);
        return true;
    }

    fn decode(self: *Binding, catalog: *const repr.Catalog, extent: *literals.Extent) !repr.Word {
        const selected = try self.literal();
        const held = selected.bytes.len +| @sizeOf(Binding) +| @sizeOf(data.program.Literal);
        const base = extent.bytes +| held;
        if (base > extent.limit) {
            extent.requested = base;
            return error.LiteralExtent;
        }
        self.budget.limit = @intCast(extent.limit - base);
        self.budget.resetObservation();
        extent.bytes = base;
        return self.materialize(catalog, selected, extent) catch |err| {
            if (err == error.OutOfMemory and self.budget.failed) {
                extent.requested = base +| self.budget.required;
                return error.LiteralExtent;
            }
            return err;
        };
    }

    fn materialize(
        self: *Binding,
        catalog: *const repr.Catalog,
        selected: data.program.Literal,
        extent: *literals.Extent,
    ) !repr.Word {
        const a = self.budget.allocator();
        var index: ?data.program.Id = null;
        try literals.preflightImage(a, try self.guest.admitted(), extent, &index);
        try literals.preflight(a, catalog, selected, extent);
        var heap: repr.Heap = .{ .backing = a, .mortal = false };
        errdefer heap.deinit();
        var decoder: codec.Codec = .{ .catalog = catalog, .heap = &heap };
        defer decoder.deinit();
        const word = try decoder.decode(selected.schema, selected.bytes);
        self.heap = heap;
        return word;
    }
};
