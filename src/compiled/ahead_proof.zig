// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const p = data.program;
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const construction = @import("../semantic/construction.zig");
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const service = @import("../semantic/service.zig");
const projection = @import("../semantic/projection.zig");
const engine = @import("engine.zig");
const Allocator = std.mem.Allocator;

comptime {
    if (!engine.tracing) @compileError("the own-program proof compares block traces");
}

pub const standard_program = @embedFile("../../test/direct/w6/check.bpi3");
pub const quantum = 256;
pub const replies_max = 64;
pub const steps_max = 4096;
pub const value_work_max = 1 << 16;

pub const Error = error{ AheadDiverged, AheadUnbound, UnstartableProgram, ProofLimit };

pub const Proof = struct { parks: u64 = 0, bound: u64 = 0, replies: u64 = 0 };

pub const Subject = struct {
    arena: std.heap.ArenaAllocator,
    runtime: trusted.Artifact,
    prepared: core.Prepared,

    pub fn init(allocator: Allocator, bytes: []const u8) !Subject {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var runtime = try trusted.Artifact.init(allocator, bytes, artifact.digest(bytes));
        errdefer runtime.deinit();
        const program = try ownProgram(arena.allocator(), &runtime);
        var prepared = try core.Prepared.initWithRuntime(allocator, program, &runtime);
        errdefer prepared.deinit();
        try prepared.selectCompiled(allocator);
        return .{ .arena = arena, .runtime = runtime, .prepared = prepared };
    }

    pub fn deinit(self: *Subject) void {
        self.prepared.deinit();
        self.runtime.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn entry(allocator: Allocator, bytes: []const u8) !Proof {
    var subject = try Subject.init(allocator, bytes);
    defer subject.deinit();
    return run(allocator, &subject.prepared);
}

pub fn run(allocator: Allocator, prepared: *const core.Prepared) !Proof {
    const guest = try prepared.guest.admitted();
    var arguments: std.ArrayList(u8) = .empty;
    defer arguments.deinit(allocator);
    const program = guest.program();
    const start = program.functions[@intCast(program.roots.entry)];
    for (start.inputs) |slot| {
        const schema = start.layout.slots[@intCast(slot)];
        try least(allocator, program.schemas, guest.schemaFacts(), schema, &arguments);
    }
    var pair = try Pair.init(allocator, prepared, arguments.items);
    defer pair.deinit();
    try pair.pump();
    for (0..steps_max) |_| {
        if (!try pair.step()) break;
    }
    if (pair.proof.bound == 0) return Error.AheadUnbound;
    return pair.proof;
}

fn ownProgram(arena: Allocator, runtime: *const trusted.Artifact) ![]const u8 {
    const bundle = try runtime.bundle();
    if (bundle.lineage == null) return standard_program;
    return (try construction.decodeEvidence(arena, bundle.evidence)).guest;
}

pub fn least(
    allocator: Allocator,
    schemas: []const p.Schema,
    facts: data.admission.SchemaFacts,
    schema: p.Id,
    out: *std.ArrayList(u8),
) !void {
    var pending: std.ArrayList(p.Id) = .empty;
    defer pending.deinit(allocator);
    try pending.append(allocator, schema);
    var work: u64 = 0;
    while (pending.pop()) |id| {
        work += 1;
        if (work > value_work_max) return Error.ProofLimit;
        const index: usize = @intCast(id);
        if (index >= schemas.len or !facts.exportable[index]) return Error.UnstartableProgram;
        switch (schemas[index]) {
            .unit => {},
            .boolean, .i8, .u8, .i16, .u16, .i32, .u32, .i64, .u64 => {
                try out.appendNTimes(allocator, 0, @intCast(facts.minimum[index]));
            },
            .enumeration => |tags| {
                if (tags.len == 0) return Error.UnstartableProgram;
                var tag: [4]u8 = undefined;
                std.mem.writeInt(u32, &tag, tags[0], .little);
                try out.appendSlice(allocator, &tag);
            },
            .bytes, .text, .bounded_bytes, .bounded_text, .seq, .vector => {
                try out.append(allocator, 0);
            },
            .array => |array| {
                if (array.length > value_work_max) return Error.ProofLimit;
                try pending.appendNTimes(allocator, array.element, @intCast(array.length));
            },
            .product => |fields| {
                var remaining = fields.len;
                while (remaining > 0) {
                    remaining -= 1;
                    try pending.append(allocator, fields[remaining]);
                }
            },
            .sum => |fields| {
                const tag = lightest(fields, facts.minimum) orelse return Error.UnstartableProgram;
                var encoded: [10]u8 = undefined;
                var writer: data.wire.Writer = .{ .output = &encoded };
                try writer.natural(tag);
                try out.appendSlice(allocator, encoded[0..writer.position]);
                try pending.append(allocator, fields[tag]);
            },
            .internal => return Error.UnstartableProgram,
        }
    }
}

fn lightest(fields: []const p.Id, minimum: []const u64) ?usize {
    var chosen: ?usize = null;
    for (fields, 0..) |field, index| {
        const width = minimum[@intCast(field)];
        if (width == std.math.maxInt(u64)) continue;
        if (chosen == null or width < minimum[@intCast(fields[chosen.?])]) chosen = index;
    }
    return chosen;
}

const Pair = struct {
    allocator: Allocator,
    prepared: *const core.Prepared,
    tier: driver.Driver,
    fixed: driver.Driver,
    observed: bool = false,
    proof: Proof = .{},

    fn init(allocator: Allocator, prepared: *const core.Prepared, arguments: []const u8) !Pair {
        var tier = try started(allocator, prepared, arguments, .compiled);
        errdefer tier.deinit();
        var fixed = try started(allocator, prepared, arguments, .ahead);
        errdefer fixed.deinit();
        return .{ .allocator = allocator, .prepared = prepared, .tier = tier, .fixed = fixed };
    }

    fn deinit(self: *Pair) void {
        self.fixed.deinit();
        self.tier.deinit();
        self.* = undefined;
    }

    fn started(
        allocator: Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
        runner: @FieldType(driver.Preparation, "runner"),
    ) !driver.Driver {
        const code = prepared.plan.?.code;
        return driver.Driver.startBound(
            allocator,
            &prepared.guest,
            &prepared.runtime,
            .{ .arguments = arguments },
            null,
            .{
                .code = code,
                .literals = if (code) |owner| owner.literalLease() else null,
                .runner = runner,
            },
        );
    }

    fn roles(self: *Pair) !?[2][2]*const engine.Engine {
        if (self.tier.outer != .compiled or self.fixed.outer != .compiled) return null;
        const left = self.tier.outer.compiled.executor orelse return null;
        const right = self.fixed.outer.compiled.executor orelse return null;
        const tier = if (left.projector) |*helper| helper else return Error.AheadDiverged;
        const fixed = if (right.projector) |*helper| helper else return Error.AheadDiverged;
        return .{ .{ &left.main, &right.main }, .{ tier, fixed } };
    }

    fn park(self: *Pair) !void {
        self.proof.parks += 1;
        if (self.tier.outer.transitions() != self.fixed.outer.transitions())
            return Error.AheadDiverged;
        const both = try self.roles() orelse return;
        for (both) |machines| {
            if (machines[0].trace != machines[1].trace) return Error.AheadDiverged;
            if (machines[0].transitions != machines[1].transitions) return Error.AheadDiverged;
            if (machines[0].ahead != null) return Error.AheadDiverged;
            if (machines[1].ahead == null) return Error.AheadUnbound;
        }
        self.proof.bound += 1;
    }

    fn pump(self: *Pair) !void {
        var right = try self.fixed.pump(null);
        defer right.deinit();
        var left = try self.tier.pump(null);
        defer left.deinit();
        if (std.meta.activeTag(left) != std.meta.activeTag(right)) return Error.AheadDiverged;
        try self.park();
        if (left != .event) return;
        const expected = try projection.encode(service.Event, self.allocator, left.event.value);
        defer self.allocator.free(expected);
        const actual = try projection.encode(service.Event, self.allocator, right.event.value);
        defer self.allocator.free(actual);
        if (!std.mem.eql(u8, expected, actual)) return Error.AheadDiverged;
    }

    fn submit(self: *Pair, command: service.Command) !void {
        try self.tier.submit(command);
        try self.fixed.submit(command);
        try self.pump();
    }

    fn answer(self: *Pair) !void {
        var pending = try self.tier.pendingBinding(self.allocator, false);
        defer pending.deinit();
        const guest = try self.prepared.guest.admitted();
        const program = guest.program();
        const effect = program.effects[@intCast(pending.request.binding.effect)];
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(self.allocator);
        try least(self.allocator, program.schemas, guest.schemaFacts(), effect.result, &value);
        const reply = try protocol.encodeOwned(protocol.Result, self.allocator, .{
            .request_identity = pending.request.request_identity,
            .value = value.items,
        });
        defer self.allocator.free(reply);
        self.proof.replies += 1;
        try self.tier.reply(reply, quantum);
        try self.fixed.reply(reply, quantum);
        try self.pump();
    }

    fn step(self: *Pair) !bool {
        if (self.tier.closed) return false;
        const cut = self.tier.last_cut orelse return Error.AheadDiverged;
        const settled = cut.status != .active and cut.status != .unwinding;
        if (!settled) {
            try self.submit(.{ .advance = .{ .control = .none, .quantum = quantum } });
        } else if (!self.observed) {
            try self.submit(.observe);
            self.observed = true;
            return true;
        } else if (cut.status == .parked) {
            if (self.proof.replies == replies_max) return false;
            try self.answer();
        } else try self.submit(.finish);
        self.observed = false;
        return !self.tier.closed;
    }
};
