// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("compiler_options");
const data = @import("horos_data");
const closure = @import("closure.zig");
const kci = @import("kci.zig");
const repr = @import("repr.zig");
const highest_bit = @import("natives_highest_bit.zig");
const list_reverse = @import("natives_list_reverse.zig");
pub const manifest = @import("natives_manifest.zig");
const p = data.program;
const ir = data.activation;
const Word = repr.Word;

pub const Kind = enum(u8) { highest_bit, highest_bit_loop, list_reverse };

pub const production = [_]Kind{};
pub const qualifying = builtin.is_test or options.qualification;
pub const enabled: []const Kind = if (qualifying) std.meta.tags(Kind) else &production;
pub const seam = enabled.len != 0;

pub fn Seam(comptime T: type) type {
    return if (seam) T else void;
}

pub fn absent(comptime T: type) Seam(T) {
    return if (seam) std.mem.zeroes(T) else {};
}

pub const events_max = 4;
pub const inputs_max = 4;
pub const parameters_max = 4;
pub const Events = [events_max]u64;
pub const Parameters = [parameters_max]u32;

pub fn Algorithm(comptime kind: Kind) type {
    return switch (kind) {
        .highest_bit => highest_bit.Entry,
        .highest_bit_loop => highest_bit.Loop,
        .list_reverse => list_reverse.Reverse,
    };
}

comptime {
    for (std.meta.tags(Kind)) |kind| {
        const Selected = Algorithm(kind);
        std.debug.assert(std.meta.tags(Selected.Event).len <= events_max);
        std.debug.assert(Selected.arity <= inputs_max);
    }
}

pub const Fault = enum {
    cost,
    structure,
    canonical,
    missing_dup,
    shared_write,
    faulting,
    impure_decline,
    fuel,
    absorb,
    protected,
};

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var fault: ?Fault = null;
    pub threadlocal var trips: usize = 0;
} else struct {
    pub const fault: ?Fault = null;
};

pub inline fn faulty(selected: Fault) bool {
    if (!builtin.is_test) return false;
    return Test.fault == selected;
}

pub const Visit = struct { event: u8, block: u16, count: u32 };

pub fn hex(comptime text: *const [64]u8) closure.Fingerprint {
    @setEvalBranchQuota(10_000);
    var bytes: closure.Fingerprint = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch @compileError("invalid fingerprint");
    return bytes;
}

pub const Row = struct {
    kind: Kind,
    fingerprint: closure.Fingerprint,
    visits: []const Visit,
};

pub const Signature = struct {
    schemas: []const p.Schema,
    catalog: *const repr.Catalog,
    inputs: []const p.Id,
    result: p.Id,
};

pub const Binding = struct {
    function: u32,
    kind: Kind,
    cost: Events,
    parameters: Parameters,
    members: []const u32,

    pub fn charge(self: *const Binding, events: Events) ?u64 {
        var total: u64 = 0;
        for (events, self.cost) |count, cost| {
            const part = std.math.mul(u64, count, cost) catch return null;
            total = std.math.add(u64, total, part) catch return null;
        }
        return total;
    }

    pub fn intersects(self: *const Binding, functions: []const p.Id) bool {
        for (functions) |function| {
            if (std.mem.indexOfScalar(u32, self.members, @intCast(function)) != null) return true;
        }
        return false;
    }
};

pub const Bound = struct {
    slots: []const u32 = &.{},
    bindings: []const Binding = &.{},

    pub fn slot(self: *const Bound, function: u32) ?u32 {
        if (function >= self.slots.len) return null;
        const value = self.slots[function];
        return if (value == 0) null else value - 1;
    }
};

pub const Context = struct {
    heap: *repr.Heap,
    catalog: *const repr.Catalog,
    inputs: []const Word,
    parameters: Parameters,
};

pub const Plan = struct { events: Events = @splat(0), values: [2]Word = @splat(0) };
pub const Accepted = struct { word: Word, charge: u64 };

pub fn attempt(binding: *const Binding, context: *Context, fuel: u64) repr.Error!?Accepted {
    switch (binding.kind) {
        inline else => |kind| {
            const Selected = Algorithm(kind);
            const plan = Selected.plan(context) orelse return null;
            const charge = binding.charge(plan.events) orelse return null;
            if (charge > fuel and !faulty(.fuel)) return null;
            const word = Selected.commit(context, plan) catch |err| {
                if (builtin.is_test) Test.trips += 1;
                return err;
            };
            return .{ .word = word, .charge = charge };
        },
    }
}

pub fn shape(kind: Kind, signature: Signature) ?Parameters {
    switch (kind) {
        inline else => |selected| {
            const Selected = Algorithm(selected);
            if (signature.inputs.len != Selected.arity) return null;
            return Selected.shape(signature);
        },
    }
}

pub fn signatureOf(
    program: ir.Program,
    catalog: *const repr.Catalog,
    function: ir.Function,
    inputs: *[inputs_max]p.Id,
) ?Signature {
    if (function.inputs.len > inputs_max) return null;
    for (function.inputs, inputs[0..function.inputs.len]) |slot, *schema| {
        if (slot >= function.layout.slots.len) return null;
        schema.* = function.layout.slots[@intCast(slot)];
        if (schema.* >= program.schemas.len) return null;
    }
    if (function.result >= program.schemas.len) return null;
    return .{
        .schemas = program.schemas,
        .catalog = catalog,
        .inputs = inputs[0..function.inputs.len],
        .result = function.result,
    };
}

pub const Source = struct {
    program: ir.Program,
    image: *const kci.Image,
    catalog: *const repr.Catalog,
};

pub fn bind(
    arena: std.mem.Allocator,
    scratch: std.mem.Allocator,
    source: Source,
    rows: []const Row,
) closure.Error!Bound {
    if (comptime enabled.len == 0) return .{};
    if (rows.len == 0) return .{};
    var context = try closure.Context.init(scratch, source.program);
    defer context.deinit();
    var bindings: std.ArrayList(Binding) = .empty;
    defer bindings.deinit(scratch);
    var walked: closure.Closure = undefined;
    for (source.program.functions, 0..) |function, id| {
        const found = try candidate(&context, source, function, id, rows, &walked) orelse continue;
        var binding = found;
        binding.members = try membersOf(arena, &walked);
        try bindings.append(scratch, binding);
    }
    if (bindings.items.len == 0) return .{};
    const slots = try arena.alloc(u32, source.program.functions.len);
    @memset(slots, 0);
    for (bindings.items, 1..) |binding, index| slots[binding.function] = @intCast(index);
    return .{ .slots = slots, .bindings = try arena.dupe(Binding, bindings.items) };
}

fn membersOf(arena: std.mem.Allocator, walked: *const closure.Closure) closure.Error![]const u32 {
    const members = try arena.alloc(u32, walked.function_count);
    for (members, walked.members()) |*member, function| member.* = @intCast(function);
    return members;
}

fn candidate(
    context: *closure.Context,
    source: Source,
    function: ir.Function,
    id: usize,
    rows: []const Row,
    walked: *closure.Closure,
) closure.Error!?Binding {
    if (source.image.functions[id].input_drops.len != 0) return null;
    var inputs: [inputs_max]p.Id = undefined;
    const signature = signatureOf(source.program, source.catalog, function, &inputs) orelse
        return null;
    var fingerprint: ?closure.Fingerprint = null;
    for (enabled) |kind| {
        const parameters = shape(kind, signature) orelse continue;
        if (fingerprint == null)
            fingerprint = try context.fingerprint(id, walked) orelse return null;
        const row = find(rows, kind, fingerprint.?) orelse continue;
        const cost = costOf(source.image, walked, kind, row) orelse continue;
        return .{
            .function = @intCast(id),
            .kind = kind,
            .cost = cost,
            .parameters = parameters,
            .members = &.{},
        };
    }
    return null;
}

pub fn find(rows: []const Row, kind: Kind, fingerprint: closure.Fingerprint) ?*const Row {
    for (rows) |*row| {
        if (row.kind == kind and std.mem.eql(u8, &row.fingerprint, &fingerprint)) return row;
    }
    return null;
}

fn costOf(
    image: *const kci.Image,
    walked: *const closure.Closure,
    kind: Kind,
    row: *const Row,
) ?Events {
    const events = switch (kind) {
        inline else => |selected| std.meta.tags(Algorithm(selected).Event).len,
    };
    var cost: Events = @splat(0);
    const order = walked.order();
    for (row.visits) |visit| {
        if (visit.event >= events or visit.block >= order.len) return null;
        const block = image.blocks[@intCast(order[visit.block])];
        const part = std.math.mul(u64, visit.count, block.charge) catch return null;
        cost[visit.event] = std.math.add(u64, cost[visit.event], part) catch return null;
    }
    if (faulty(.cost)) cost[0] +%= 1;
    return cost;
}
