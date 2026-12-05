// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const service = @import("../semantic/service.zig");
const projection = @import("../semantic/projection.zig");
const lineage_root = @import("../semantic/lineage_root.zig");
const kci = @import("kci.zig");
const engine = @import("engine.zig");
const tables = @import("tables.zig");
const plan = @import("ahead_plan.zig");
const ahead = @import("ahead.zig");
const identity = @import("identity.zig");
const code_module = @import("code.zig");
const lower = @import("lower.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const fuzz = @import("fuzz.zig");
const metering = @import("metering.zig");
const w6 = @import("w6.zig");
const Resident = @import("../interpreter_v2/resident.zig").Resident;
const a = std.testing.allocator;

fn prepared() !core.Prepared {
    var result = try core.Prepared.initRealization(a, w6.image, .core);
    errdefer result.deinit();
    try result.selectCompiled(a);
    return result;
}

fn started(shared: *const core.Prepared, state: anytype, selected: bool) !driver.Driver {
    const code = shared.plan.?.code;
    return driver.Driver.startBound(
        a,
        &shared.guest,
        &shared.runtime,
        .{ .state = state },
        lineage_root.packaged(),
        .{
            .code = code,
            .literals = if (code) |owner| owner.literalLease() else null,
            .runner = if (selected) .ahead else .compiled,
        },
    );
}

const Rows = struct {
    compiled: *const lower.Compiled,
    derived: plan.Derived,
    slots: u64 = 0,

    fn init(compiled: *const lower.Compiled) !Rows {
        return .{ .compiled = compiled, .derived = try plan.Derived.of(a, compiled) };
    }

    fn deinit(self: *Rows) void {
        self.derived.deinit(a);
        self.* = undefined;
    }

    fn parked(self: *Rows, machines: [2]*const engine.Engine) !void {
        if (!machines[0].isParked() or !machines[1].isParked()) return error.ExitMismatch;
        const depth = machines[0].depth;
        if (depth != machines[1].depth) return error.ExitMismatch;
        for (0..depth + 1) |index| {
            const frame = machines[0].frames[index];
            if (!std.meta.eql(frame, machines[1].frames[index])) return error.ExitMismatch;
            const site = if (index == depth)
                machines[0].site
            else
                machines[0].frames[index + 1].site;
            try self.agree(machines, index, self.derived.spills[site]);
        }
    }

    fn agree(self: *Rows, machines: [2]*const engine.Engine, index: usize, row: kci.Range) !void {
        const function = machines[0].frames[index].function;
        const layout = self.compiled.program.functions[function].layout.slots;
        for (row.of(u32, self.derived.rows.items)) |slot| {
            self.slots += 1;
            const words = [2]repr.Word{
                machines[0].registersOf(index).get(slot),
                machines[1].registersOf(index).get(slot),
            };
            if (words[1] == ahead.trap_word) return error.ExitMismatch;
            if (!try sameValue(self.compiled, layout[slot], words)) return error.ExitMismatch;
        }
    }
};

fn sameValue(compiled: *const lower.Compiled, schema: anytype, words: [2]repr.Word) !bool {
    if (words[0] == words[1]) return true;
    var encoded: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&encoded) |*list| list.deinit(a);
    for (&encoded, words) |*list, word| {
        var encoder: codec.Encoder = .{ .catalog = &compiled.catalog, .allocator = a };
        defer encoder.deinit();
        try encoder.encode(schema, word, list);
    }
    return std.mem.eql(u8, encoded[0].items, encoded[1].items);
}

const Lockstep = struct {
    tier: driver.Driver,
    fixed: driver.Driver,
    quantum: u64,
    rows: ?Rows,
    budget: ?u64 = null,
    cut_grant: ?u64 = null,
    stops: ?*Stops = null,
    replied: usize = 0,
    observed: bool = false,
    parks: u64 = 0,
    projections: u64 = 0,

    fn init(shared: *const core.Prepared, quantum: u64, rows: bool) !Lockstep {
        var initial = try data.state_image.decodeGraph(a, w6.state);
        defer initial.deinit();
        var tier = try started(shared, initial.state, false);
        errdefer tier.deinit();
        var fixed = try started(shared, initial.state, true);
        errdefer fixed.deinit();
        return .{
            .tier = tier,
            .fixed = fixed,
            .quantum = quantum,
            .rows = if (rows) try Rows.init(shared.plan.?.code.?.main) else null,
        };
    }

    fn deinit(self: *Lockstep) void {
        if (self.rows) |*rows| rows.deinit();
        self.fixed.deinit();
        self.tier.deinit();
        self.* = undefined;
    }

    fn roles(self: *Lockstep) !?[2][2]*const engine.Engine {
        if (self.tier.outer != .compiled or self.fixed.outer != .compiled) return null;
        const left = self.tier.outer.compiled.executor orelse return null;
        const right = self.fixed.outer.compiled.executor orelse return null;
        const tier = if (left.projector) |*helper| helper else return error.MissingProjector;
        const fixed = if (right.projector) |*helper| helper else return error.MissingProjector;
        return .{ .{ &left.main, &right.main }, .{ tier, fixed } };
    }

    fn pump(self: *Lockstep) !void {
        var budget = self.budget;
        for (0..2) |_| {
            var right = try self.fixed.pump(budget);
            defer right.deinit();
            var left = try self.tier.pump(budget);
            defer left.deinit();
            try std.testing.expectEqual(std.meta.activeTag(left), std.meta.activeTag(right));
            if (self.stops) |stops| try stops.settled();
            try self.park();
            if (left == .suspended and budget != null) {
                budget = null;
                continue;
            }
            try self.events(&left, &right);
            if (self.cut_grant) |grant| if (left == .event) try self.probe(grant);
            return;
        }
        return error.Runaway;
    }

    fn probe(self: *Lockstep, grant: u64) !void {
        for ([_]*driver.Driver{ &self.fixed, &self.tier }) |owner| {
            var fuel: lineage_root.Fuel = .init(grant);
            const bytes = owner.checkpointWithFuel(a, &fuel) catch continue;
            a.free(bytes);
        }
        if (self.stops) |stops| try stops.settled();
    }

    fn events(_: *Lockstep, left: *driver.Pump, right: *driver.Pump) !void {
        if (left.* != .event) return;
        const expected = try projection.encode(service.Event, a, left.event.value);
        defer a.free(expected);
        const actual = try projection.encode(service.Event, a, right.event.value);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, expected, actual);
    }

    fn park(self: *Lockstep) !void {
        self.parks += 1;
        try std.testing.expectEqual(self.tier.outer.transitions(), self.fixed.outer.transitions());
        const both = try self.roles() orelse return;
        for (both) |machines| {
            try std.testing.expectEqual(machines[0].trace, machines[1].trace);
            try std.testing.expectEqual(machines[0].transitions, machines[1].transitions);
            try std.testing.expectEqual(null, machines[0].ahead);
            try std.testing.expect(machines[1].ahead != null);
        }
        if (self.rows) |*rows| if (both[0][0].isParked()) try rows.parked(both[0]);
        if (both[1][0].trace != 0) self.projections += 1;
    }

    fn submit(self: *Lockstep, command: service.Command) !void {
        try self.tier.submit(command);
        try self.fixed.submit(command);
        try self.pump();
    }

    fn answer(self: *Lockstep) !void {
        var pending = try self.tier.pendingBinding(a, false);
        defer pending.deinit();
        if (self.replied >= w6.replies.len) return error.MissingReply;
        const reply = try a.dupe(u8, w6.replies[self.replied]);
        defer a.free(reply);
        @memcpy(reply[20..52], &pending.request.request_identity);
        self.replied += 1;
        try self.tier.reply(reply, self.quantum);
        try self.fixed.reply(reply, self.quantum);
        try self.pump();
    }

    fn step(self: *Lockstep) !bool {
        if (self.tier.closed) return false;
        const cut = self.tier.last_cut orelse return error.Diverged;
        const settled = cut.status != .active and cut.status != .unwinding;
        if (!settled) {
            try self.submit(.{ .advance = .{ .control = .none, .quantum = self.quantum } });
        } else if (!self.observed) {
            try self.submit(.observe);
            self.observed = true;
            return true;
        } else if (cut.status == .parked) {
            try self.answer();
        } else try self.submit(.finish);
        self.observed = false;
        return !self.tier.closed;
    }
};

const Grants = struct { pump: ?u64 = null, cut: ?u64 = null };

fn drive(shared: *const core.Prepared, quantum: u64, rows: bool) !Lockstep {
    return driveWith(shared, quantum, rows, .{}, null);
}

fn driveWith(
    shared: *const core.Prepared,
    quantum: u64,
    rows: bool,
    grants: Grants,
    stops: ?*Stops,
) !Lockstep {
    var lockstep = try Lockstep.init(shared, quantum, rows);
    errdefer lockstep.deinit();
    lockstep.budget = grants.pump;
    lockstep.cut_grant = grants.cut;
    lockstep.stops = stops;
    try lockstep.pump();
    for (0..w6.exchanges_max * 64) |_| {
        if (!try lockstep.step()) break;
    } else return error.Runaway;
    try std.testing.expect(lockstep.tier.closed and lockstep.fixed.closed);
    try std.testing.expectEqual(w6.replies.len, lockstep.replied);
    return lockstep;
}

test "W6 on the packaged root's compiled-in tables binds both roles" {
    var shared = try prepared();
    defer shared.deinit();
    try std.testing.expect(shared.plan.?.code.?.ahead != null);
    try std.testing.expectEqual(.trapped, ahead.mode);
    try std.testing.expect(engine.tracing);
}

test "W6 agrees with T at every park in both roles' traces, events and stored exit rows" {
    var shared = try prepared();
    defer shared.deinit();
    var lockstep = try drive(&shared, w6.quantum, true);
    defer lockstep.deinit();
    const slots = lockstep.rows.?.slots;
    std.debug.print("W6 exit rows: {d} slots at {d} parks\n", .{ slots, lockstep.parks });
    try std.testing.expect(lockstep.parks > 12);
    try std.testing.expect(slots > 0);
    try std.testing.expect(lockstep.projections > 0);
}

test "W6 quanta 1, 2, 3, 7, 63, 64 and 65 agree with T at every park" {
    var shared = try prepared();
    defer shared.deinit();
    for ([_]u64{ 1, 2, 3, 7, 63, 64, 65 }) |quantum| {
        var lockstep = try drive(&shared, quantum, false);
        defer lockstep.deinit();
        try std.testing.expect(lockstep.parks > 12);
    }
}

fn Mutation(comptime T: type) type {
    return struct {
        fn apply(item: *T) void {
            switch (T) {
                kci.Op => item.immediate +%= 1,
                kci.Block => item.charge +%= 1,
                kci.Function => item.slots +%= 1,
                kci.Edge => item.block +%= 1,
                kci.Move => item.destination +%= 1,
                kci.Drop => item.slot +%= 1,
                kci.Operand => item.slot +%= 1,
                kci.Range => item.len +%= 1,
                u32 => item.* +%= 1,
                bool => item.* = !item.*,
                else => @compileError("no mutation for " ++ @typeName(T)),
            }
        }
    };
}

fn mutatedField(
    allocator: std.mem.Allocator,
    local: tables.Tables,
    comptime name: []const u8,
) !?tables.Tables {
    var copy = local;
    const field = @field(local, name);
    const T = @TypeOf(field);
    if (T == tables.Layouts) {
        const kinds = try allocator.dupe(repr.Kind, field.kinds);
        kinds[0] = if (kinds[0] == .scalar) .empty else .scalar;
        copy.layouts = .{ .kinds = kinds, .children = field.children };
        return copy;
    }
    if (@typeInfo(T) != .pointer) {
        @field(copy, name) +%= 1;
        return copy;
    }
    if (field.len == 0) return null;
    const items = try allocator.dupe(@typeInfo(T).pointer.child, field);
    Mutation(@typeInfo(T).pointer.child).apply(&items[items.len / 2]);
    @field(copy, name) = items;
    return copy;
}

test "one mutated element of any compiled-in table refuses to bind" {
    var shared = try prepared();
    defer shared.deinit();
    const code = shared.plan.?.code.?;
    const entry = &ahead.entries[0];
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const roles = .{
        .{ code.main, &entry.main },
        .{ code.roleImage(.projector).?, &entry.projector },
    };
    inline for (roles) |role| {
        try std.testing.expect(plan.matches(role[1], role[0]));
        var refused: usize = 0;
        inline for (@typeInfo(tables.Tables).@"struct".field_names) |name| {
            if (try mutatedField(scratch, role[1].*, name)) |changed| {
                try std.testing.expect(!plan.matches(&changed, role[0]));
                refused += 1;
            }
        }
        try std.testing.expectEqual(@typeInfo(tables.Tables).@"struct".field_names.len, refused);
    }
}

test "a changed lowered element, artifact or plan digest declines both roles to T" {
    var shared = try prepared();
    defer shared.deinit();
    const code = shared.plan.?.code.?;
    const artifact_id = code.artifact.?;
    const projector = code.roleImage(.projector).?;
    const digest = code.plan_digest;
    try std.testing.expect(ahead.bind(artifact_id, digest, code.main, projector) != null);
    const ops = @constCast(code.main.image.ops);
    ops[ops.len - 1].immediate +%= 1;
    const changed = ahead.bind(artifact_id, digest, code.main, projector);
    ops[ops.len - 1].immediate -%= 1;
    try std.testing.expectEqual(null, changed);
    var other = artifact_id;
    other[0] ^= 1;
    try std.testing.expectEqual(null, ahead.bind(other, digest, code.main, projector));
    var stale = digest;
    stale[31] ^= 1;
    try std.testing.expectEqual(null, ahead.bind(artifact_id, stale, code.main, projector));
}

fn swapRow(compiled: *const lower.Compiled) !struct { rows: []data.analysis_sets.Root, at: usize } {
    const rows = @constCast(compiled.facts.live);
    for (rows, 0..) |row, bid| {
        if (row.len >= 2 and row[0] != row[1]) {
            const mutable = @constCast(row);
            std.mem.swap(data.analysis_sets.Root, &mutable[0], &mutable[1]);
            return .{ .rows = mutable, .at = bid };
        }
    }
    return error.NoDistinctRows;
}

test "a projector-only table mismatch runs both roles and reports the pair on T" {
    var shared = try prepared();
    defer shared.deinit();
    const code = shared.plan.?.code.?;
    const bound = code.ahead.?;
    const projector = code.roleImage(.projector).?;
    const swapped = try swapRow(projector);
    defer std.mem.swap(data.analysis_sets.Root, &swapped.rows[0], &swapped.rows[1]);
    try std.testing.expect(plan.matches(&ahead.entries[0].main, code.main));
    try std.testing.expect(!plan.matches(&ahead.entries[0].projector, projector));
    code.ahead = code.bindAhead();
    defer code.ahead = bound;
    try std.testing.expectEqual(null, code.ahead);
    var initial = try data.state_image.decodeGraph(a, w6.state);
    defer initial.deinit();
    var run = try started(&shared, initial.state, true);
    defer run.deinit();
    var first = try run.pump(null);
    defer first.deinit();
    const executor = run.outer.compiled.executor orelse return error.MissingExecutor;
    try std.testing.expectEqual(null, executor.main.ahead);
    try std.testing.expectEqual(null, executor.projector.?.ahead);
    const pair = Resident.pairOf(&run.outer).?;
    try std.testing.expectEqualSlices(u8, &code.compiler, &pair.compiler);
    code.ahead = bound;
    var fixed = try started(&shared, initial.state, true);
    defer fixed.deinit();
    var second = try fixed.pump(null);
    defer second.deinit();
    const both = fixed.outer.compiled.executor orelse return error.MissingExecutor;
    try std.testing.expect(both.main.ahead != null and both.projector.?.ahead != null);
    const fixed_pair = Resident.pairOf(&fixed.outer).?;
    try std.testing.expectEqualSlices(u8, &code.aheadCompiler(), &fixed_pair.compiler);
}

test "binding allocates nothing: preparation requests equal a build without compiled-in roots" {
    var meters: [2]fuzz.Meter = .{ .{ .parent = a }, .{ .parent = a } };
    var bound: [2]bool = undefined;
    for (&meters, [_]bool{ true, false }, &bound) |*meter, bind, *result| {
        code_module.Test.bind_ahead = bind;
        defer code_module.Test.bind_ahead = true;
        var shared = try core.Prepared.initRealization(a, w6.image, .core);
        defer shared.deinit();
        try shared.selectCompiled(meter.allocator());
        result.* = shared.plan.?.code.?.ahead != null;
    }
    try std.testing.expect(bound[0] and !bound[1]);
    try std.testing.expectEqual(meters[1].requests, meters[0].requests);
    try std.testing.expectEqual(meters[1].peak, meters[0].peak);
    try std.testing.expectEqual(meters[1].live, meters[0].live);
}

test "the ahead-of-time compiler identity frames the tier identity, Zig version and mode" {
    const tier = identity.digest();
    const fixed = identity.ahead(tier);
    try std.testing.expect(!std.mem.eql(u8, &tier, &fixed));
    var other = tier;
    other[0] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &fixed, &identity.ahead(other)));
    const version = builtin.zig_version_string;
    const mode = @tagName(builtin.mode);
    try std.testing.expectEqualSlices(u8, &fixed, &identity.aheadOf(tier, version, mode));
    const released = identity.aheadOf(tier, "0.0.0", mode);
    try std.testing.expect(!std.mem.eql(u8, &fixed, &released));
    const debug = identity.aheadOf(tier, version, "Debug-other");
    try std.testing.expect(!std.mem.eql(u8, &fixed, &debug));
    var found = [_]bool{ false, false, false };
    for (identity.embedded) |source| {
        if (std.mem.endsWith(u8, source.path, "ahead.zig")) found[0] = true;
        if (std.mem.endsWith(u8, source.path, "ahead_generate.zig")) found[1] = true;
        if (std.mem.endsWith(u8, source.path, "ahead_plan.zig")) found[2] = true;
    }
    try std.testing.expect(found[0] and found[1] and found[2]);
}

test "no compiled-path source loads code or maps memory executable" {
    const forbidden = [_][]const u8{ "DynLib", "dlopen", "dlsym", "PROT.EXEC", "mprotect" };
    for (identity.embedded) |source| {
        for (forbidden) |token| {
            if (std.mem.indexOf(u8, source.bytes, token) != null) {
                std.debug.print("{s} contains {s}\n", .{ source.path, token });
                return error.CodeLoading;
            }
        }
    }
}

fn residentDrive(resident: std.mem.Allocator, shared: *core.Prepared) !void {
    var publisher: w6.Publisher = .{
        .allocator = a,
        .resident = try Resident.restore(resident, shared, w6.state),
    };
    defer publisher.deinit();
    for (0..w6.publications_max) |_| {
        _ = try publisher.publish(a);
        if (publisher.finished) break;
    } else return error.Runaway;
    try Resident.close(&publisher.resident);
}

test "W6 on ahead-of-time code makes no code allocator request and T's resident requests" {
    var sentinel: fuzz.Sentinel = .{ .backing = a };
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    try shared.selectCompiled(sentinel.allocator());
    try std.testing.expect(shared.plan.?.code.?.ahead != null);
    sentinel.armed = true;
    var meters: [2]fuzz.Meter = .{ .{ .parent = a }, .{ .parent = a } };
    for (&meters, [_]bool{ false, true }) |*meter, selected| {
        shared.runner = if (selected) .ahead else .compiled;
        try residentDrive(meter.allocator(), &shared);
        try std.testing.expectEqual(0, meter.live);
    }
    try std.testing.expectEqual(0, sentinel.attempts);
    try std.testing.expectEqual(meters[0].requests, meters[1].requests);
    try std.testing.expectEqual(meters[0].peak, meters[1].peak);
}

test "finite W6 publication and projection grants meter exactly under ahead-of-time code" {
    try metering.matchedPublication(a, identity.ahead(identity.digest()));
}

const Stop = struct {
    role: usize,
    depth: u32,
    entering: u32,
    frames: []engine.Frame,
    rows: std.ArrayList(u8),

    fn deinit(self: *Stop) void {
        a.free(self.frames);
        self.rows.deinit(a);
        self.* = undefined;
    }
};

const Stops = struct {
    compiled: [2]*const lower.Compiled,
    derived: [2]plan.Derived,
    pending: std.ArrayList(Stop) = .empty,
    counts: [2]u64 = .{ 0, 0 },
    slots: u64 = 0,
    failure: ?anyerror = null,

    fn init(code: *const code_module.Code) !Stops {
        const projector = code.roleImage(.projector) orelse return error.MissingProjector;
        var main = try plan.Derived.of(a, code.main);
        errdefer main.deinit(a);
        return .{
            .compiled = .{ code.main, projector },
            .derived = .{ main, try plan.Derived.of(a, projector) },
        };
    }

    fn deinit(self: *Stops) void {
        for (self.pending.items) |*stop| stop.deinit();
        self.pending.deinit(a);
        for (&self.derived) |*derived| derived.deinit(a);
        self.* = undefined;
    }

    fn settled(self: *Stops) !void {
        if (self.failure) |failure| return failure;
        if (self.pending.items.len != 0) return error.UnmatchedStop;
    }

    fn record(self: *Stops, machine: *const engine.Engine) !void {
        const role: usize = for (self.compiled, 0..) |compiled, index| {
            if (machine.compiled == compiled) break index;
        } else return error.UnknownRole;
        const top = machine.frames[machine.depth];
        if (machine.ahead != null) {
            const derived = &self.derived[role];
            const resumable = machine.entering < derived.reachable.len and
                derived.reachable[machine.entering] and
                derived.homes[machine.entering] == top.function;
            if (!resumable) return error.UnresumableStop;
            var stop: Stop = .{
                .role = role,
                .depth = machine.depth,
                .entering = machine.entering,
                .frames = try a.dupe(engine.Frame, machine.frames[0 .. machine.depth + 1]),
                .rows = .empty,
            };
            errdefer stop.deinit();
            try self.encode(&stop, machine);
            return self.pending.append(a, stop);
        }
        const index = for (self.pending.items, 0..) |stop, index| {
            if (stop.role == role) break index;
        } else return error.UnmatchedStop;
        var stop = self.pending.orderedRemove(index);
        defer stop.deinit();
        if (stop.depth != machine.depth) return error.ExitMismatch;
        for (stop.frames, machine.frames[0 .. machine.depth + 1]) |left, right| {
            if (!std.meta.eql(left, right)) return error.ExitMismatch;
        }
        var tier: Stop = .{
            .role = role,
            .depth = stop.depth,
            .entering = stop.entering,
            .frames = &.{},
            .rows = .empty,
        };
        defer tier.rows.deinit(a);
        try self.encode(&tier, machine);
        if (!std.mem.eql(u8, stop.rows.items, tier.rows.items)) return error.ExitMismatch;
        self.counts[role] += 1;
    }

    fn encode(self: *Stops, stop: *Stop, machine: *const engine.Engine) !void {
        const compiled = self.compiled[stop.role];
        const derived = &self.derived[stop.role];
        var encoder: codec.Encoder = .{ .catalog = &compiled.catalog, .allocator = a };
        defer encoder.deinit();
        for (0..stop.depth + 1) |index| {
            const frame = machine.frames[index];
            const row = if (index == stop.depth)
                derived.live[stop.entering]
            else
                derived.spills[machine.frames[index + 1].site];
            const layout = compiled.program.functions[frame.function].layout.slots;
            for (row.of(u32, derived.rows.items)) |slot| {
                const word = machine.registersOf(index).get(slot);
                if (machine.ahead != null and word == ahead.trap_word) return error.ExitMismatch;
                try encoder.encode(layout[slot], word, &stop.rows);
                self.slots += 1;
            }
        }
    }
};

threadlocal var watching: ?*Stops = null;

fn observed(machine: *const engine.Engine, err: engine.Error) void {
    if (err != error.FuelExhausted) return;
    const stops = watching orelse return;
    stops.record(machine) catch |failure| {
        if (stops.failure == null) stops.failure = failure;
    };
}

test "W6 fuel stops in both roles leave T's rows at a resumable block under small grants" {
    var shared = try prepared();
    defer shared.deinit();
    var stops = try Stops.init(shared.plan.?.code.?);
    defer stops.deinit();
    watching = &stops;
    defer watching = null;
    engine.Test.stopped = observed;
    defer engine.Test.stopped = null;
    for ([_]u64{ 1, 2, 3, 7, 64, 65, 1000 }) |grant| {
        var pumped = try driveWith(&shared, w6.quantum, false, .{ .pump = grant }, &stops);
        defer pumped.deinit();
        var cut = try driveWith(&shared, w6.quantum, false, .{ .cut = grant }, &stops);
        defer cut.deinit();
    }
    std.debug.print("W6 fuel stops: main {d}, projector {d}, {d} slots\n", .{
        stops.counts[0],
        stops.counts[1],
        stops.slots,
    });
    try std.testing.expect(stops.counts[0] > 0);
    try std.testing.expect(stops.counts[1] > 0);
}

test "a plan compares the faults and stops of unreachable blocks" {
    var shared = try prepared();
    defer shared.deinit();
    const compiled = shared.plan.?.code.?.main;
    const rows = @constCast(compiled.facts.live);
    const bid = for (rows, 0..) |row, index| {
        if (row.len != 0 and compiled.image.blocks[index].charge > 1) break index;
    } else return error.NoBlock;
    const kept = rows[bid];
    rows[bid] = &.{};
    defer rows[bid] = kept;
    var derived = try plan.Derived.of(a, compiled);
    defer derived.deinit(a);
    const layout = try plan.layouts(a, compiled);
    defer {
        a.free(layout.kinds);
        a.free(layout.children);
    }
    const expected = plan.tablesOf(compiled, layout, &derived);
    try std.testing.expect(!expected.reachable[bid]);
    try std.testing.expect(plan.matches(&expected, compiled));
    const ip = compiled.image.blocks[bid].ip;
    derived.faults[ip] = true;
    try std.testing.expect(!plan.matches(&expected, compiled));
    derived.faults[ip] = false;
    derived.stops[ip] = .{ .len = 1 };
    try std.testing.expect(!plan.matches(&expected, compiled));
    derived.stops[ip] = .{};
    try std.testing.expect(plan.matches(&expected, compiled));
}
