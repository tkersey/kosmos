// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const base = @import("../base/session.zig");
const repr = @import("repr.zig");
const engine = @import("engine.zig");
const codec = @import("codec.zig");
const check = @import("refusal_check.zig");

pub const Event = union(enum) { yielded, reply: struct { effect: u64, bytes: []u8 } };

pub const Sweep = struct {
    allocator: std.mem.Allocator,
    input: []const u8,
    history: std.ArrayList(Event) = .empty,
    sites: std.ArrayList(u64) = .empty,
    points: std.ArrayList(check.Point) = .empty,
    budgets: std.ArrayList(u64) = .empty,
    first: u64 = 0,
    allocated: u64 = 0,
    previous: u64 = 0,
    start: u64 = 0,

    pub fn deinit(self: *Sweep) void {
        for (self.history.items) |event| if (event == .reply) {
            self.allocator.free(event.reply.bytes);
        };
        self.history.deinit(self.allocator);
        self.sites.deinit(self.allocator);
        self.points.deinit(self.allocator);
        self.budgets.deinit(self.allocator);
    }

    pub fn begin(self: *Sweep, machine: *engine.Engine) void {
        self.sites.clearRetainingCapacity();
        self.budgets.clearRetainingCapacity();
        self.points.clearRetainingCapacity();
        self.start = machine.transitions;
        self.first = machine.heap.statistics.allocations;
        self.allocated = self.first;
    }

    pub fn count(self: *Sweep, total: u64) !void {
        const delta: usize = @intCast(total - self.allocated);
        try self.sites.appendNTimes(self.allocator, self.previous, delta);
        self.allocated = total;
    }

    pub fn reference(self: *Sweep, stepper: anytype, until: ?u64) !base.Observation {
        const session: *base.Session = stepper.session;
        while (session.terminal == null and session.status == .active) {
            const point = try check.Point.read(session);
            try self.points.append(self.allocator, point);
            const transitions = session.transitions - self.start;
            if (point.position == 0 and transitions > 1) try self.budget(transitions);
            if (until == session.transitions) break;
            try stepper.step();
        }
        return session.observe();
    }

    fn budget(self: *Sweep, extra: u64) !void {
        if (extra != 0 and std.mem.indexOfScalar(u64, self.budgets.items, extra) == null)
            try self.budgets.append(self.allocator, extra);
    }

    pub fn run(
        self: *Sweep,
        baseline: *engine.Engine,
        completed: u64,
        fuel: u64,
        comptime arguments: anytype,
    ) !u64 {
        if (self.sites.items.len == 0) return 0;
        try self.budget(1);
        try self.budget(completed);
        try self.budget(fuel);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        for (self.budgets.items) |budget_value| {
            const fuel_cut = self.fuelCut(baseline, budget_value);
            for (self.sites.items, 0..) |at, ordinal| {
                const denied = fuel_cut != null and fuel_cut.? <= at;
                const target = if (denied) fuel_cut.? else at;
                try self.trial(arena.allocator(), baseline, .{
                    .ordinal = self.first + ordinal,
                    .point = target,
                    .cause = if (denied) .fuel else .allocation,
                    .budget = budget_value,
                }, fuel, arguments);
                _ = arena.reset(.retain_capacity);
            }
        }
        return self.sites.items.len * self.budgets.items.len;
    }

    fn fuelCut(self: *Sweep, machine: *engine.Engine, budget_value: u64) ?usize {
        for (self.points.items, 0..) |point, index| {
            if (point.position != 0) continue;
            const block = machine.image.blocks[point.block];
            if (block.guard and block.charge > budget_value -| index) return index;
        }
        return null;
    }

    const Target = struct { ordinal: u64, point: u64, cause: repr.Cause, budget: u64 };

    pub fn shadow(
        self: *Sweep,
        baseline: *engine.Engine,
        fuel: u64,
        comptime arguments: anytype,
    ) !void {
        std.debug.assert(baseline.ahead != null);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var heap: repr.Heap = .{ .backing = allocator, .limit_words = baseline.heap.limit_words };
        defer heap.deinit();
        var machine = try self.replayed(allocator, baseline, &heap, null, fuel, arguments);
        defer machine.deinit();
        var probe: Probe = .{ .audit = check.Observer.init(allocator), .sweep = self };
        defer probe.audit.deinit();
        _ = try repr.decide(.segment, engine.Engine.runObserved, .{ &machine, fuel, &probe });
        if (probe.audit.failure) |err| return err;
        try self.count(heap.statistics.allocations);
        if (machine.transitions != baseline.transitions or
            heap.statistics.allocations != baseline.heap.statistics.allocations or
            heap.live_cells != baseline.heap.live_cells) return error.Mismatch;
    }

    fn replayed(
        self: *Sweep,
        allocator: std.mem.Allocator,
        baseline: *engine.Engine,
        heap: *repr.Heap,
        ahead: ?engine.Engine.Ahead,
        fuel: u64,
        comptime arguments: anytype,
    ) !engine.Engine {
        var machine = try engine.Engine.init(allocator, baseline.compiled, heap, baseline.limits);
        errdefer machine.deinit();
        machine.ahead = ahead;
        var inputs: [8]repr.Native = undefined;
        const decoded = try arguments(baseline.compiled, heap, self.input, &inputs);
        try machine.start(machine.image.entry, decoded);
        for (self.history.items) |event| try replayEvent(&machine, event, fuel);
        if (heap.statistics.allocations != self.first or machine.transitions != self.start)
            return error.Mismatch;
        return machine;
    }

    fn trial(
        self: *Sweep,
        allocator: std.mem.Allocator,
        baseline: *engine.Engine,
        target: Target,
        fuel: u64,
        comptime arguments: anytype,
    ) !void {
        var heap: repr.Heap = .{ .backing = allocator, .limit_words = baseline.heap.limit_words };
        defer heap.deinit();
        var machine = try self.replayed(allocator, baseline, &heap, null, fuel, arguments);
        defer machine.deinit();
        heap.refuse_allocation = target.ordinal;
        var probe: TargetProbe = .{
            .before_cut = check.Observer.init(allocator),
            .transition = self.start + target.point,
        };
        defer probe.before_cut.deinit();
        const run_result = try repr.decide(.segment, engine.Engine.runObserved, .{
            &machine, target.budget, &probe,
        });
        if (run_result != .refused or run_result.refused != target.cause or
            machine.transitions != probe.transition) return error.Mismatch;
        const point = self.points.items[@intCast(target.point)];
        try check.checkPoint(allocator, &machine, point, target.cause, self.start, target.budget);
        if (target.cause == .allocation) try probe.before_cut.unchanged(&machine);
        const generated = baseline.ahead orelse return;
        try self.aheadTrial(allocator, baseline, generated, target, fuel, &machine, arguments);
    }

    fn aheadTrial(
        self: *Sweep,
        allocator: std.mem.Allocator,
        baseline: *engine.Engine,
        generated: engine.Engine.Ahead,
        target: Target,
        fuel: u64,
        expected: *const engine.Engine,
        comptime arguments: anytype,
    ) !void {
        var heap: repr.Heap = .{ .backing = allocator, .limit_words = baseline.heap.limit_words };
        defer heap.deinit();
        var machine = try self.replayed(allocator, baseline, &heap, generated, fuel, arguments);
        defer machine.deinit();
        heap.refuse_allocation = target.ordinal;
        const result = try repr.decide(.segment, engine.Engine.run, .{ &machine, target.budget });
        if (result != .refused or result.refused != target.cause or
            machine.transitions != expected.transitions or machine.ip != expected.ip or
            heap.live_cells != expected.heap.live_cells or
            heap.live_words != expected.heap.live_words) return error.Mismatch;
        if (target.cause == .fuel) {
            const point = self.points.items[@intCast(target.point)];
            try check.checkPoint(allocator, &machine, point, .fuel, self.start, target.budget);
        }
    }

    fn replayEvent(machine: *engine.Engine, event: Event, fuel: u64) !void {
        const observation = try machine.run(fuel);
        switch (event) {
            .yielded => {
                if (observation != .yielded) return error.Mismatch;
                try machine.resumeYield();
            },
            .reply => |reply| {
                if (observation != .requested or observation.requested.effect != reply.effect)
                    return error.Mismatch;
                const schema = machine.compiled.program.effects[@intCast(reply.effect)].result;
                var decoder: codec.Codec = .{ .catalog = machine.catalog, .heap = machine.heap };
                defer decoder.deinit();
                const word = try decoder.decode(schema, reply.bytes);
                try machine.reply(.{ .schema = schema, .word = word });
            },
        }
    }
};

pub const Probe = struct {
    audit: check.Observer,
    sweep: ?*Sweep,

    pub fn before(self: *Probe, machine: *engine.Engine, ip: u32) void {
        if (self.sweep) |sweep| {
            sweep.count(machine.heap.statistics.allocations) catch |err| {
                self.audit.failure = err;
                return;
            };
            sweep.previous = machine.transitions - machine.image.ops[ip].refund - 1 - sweep.start;
        }
        self.audit.before(machine, ip);
    }
};

const TargetProbe = struct {
    before_cut: check.Observer,
    transition: u64,

    pub fn before(self: *TargetProbe, machine: *engine.Engine, ip: u32) void {
        if (machine.transitions - machine.image.ops[ip].refund - 1 == self.transition)
            self.before_cut.before(machine, ip);
    }
};
