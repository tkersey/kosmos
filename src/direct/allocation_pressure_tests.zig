// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const Base = @import("../base/session.zig").Session;
const Direct = @import("session.zig").Session;
const core = @import("../semantic/session.zig");
const Budget = core.AllocationBudget;
const Values = @import("../interpreter_v2/values.zig").Values;
const Relocating = @import("simulation.zig").Relocating;
const Store = @import("../interpreter_v2/store.zig").Store;
const Poison = @import("../interpreter_v2/session_storage_tests.zig").Poison;
const a = std.testing.allocator;
const ample = std.math.maxInt(usize);
const input = &[_]u8{ 3, 1, 57, 2, 4, 17, 3, 18, 55, 91 };

const Pressure = struct {
    budget: Budget,
    target: ?usize = null,
    ceiling: ?usize = null,
    forced: bool = false,
    requests: usize = 0,
    released: bool = false,
    subject: ?*Store = null,
    active_scratch: bool = false,

    fn before(budget: *Budget, bytes: usize) void {
        const self: *Pressure = @fieldParentPtr("budget", budget);
        const index = self.requests;
        self.requests += 1;
        if (self.ceiling != null) {
            if (self.forced and bytes > budget.limit -| budget.live) _ = budget.domain.release();
            return;
        }
        budget.limit = ample;
        if (self.target != index) return;
        budget.limit = budget.live + bytes - 1;
        if (self.subject) |store| if (store.cache) |owner| {
            self.active_scratch = owner.scratch.used_list == null and
                owner.scratch.free_list == null;
        };
        if (self.forced) self.released = budget.domain.release();
    }

    fn arm(self: *Pressure) void {
        self.budget.resetObservation();
        self.budget.limit = self.ceiling orelse ample;
        self.requests = 0;
        self.budget.before_request = before;
    }

    fn stop(self: *Pressure) void {
        self.budget.before_request = null;
        self.budget.limit = ample;
    }
};

fn blobProgram() ![]u8 {
    var builder = source.Builder.init(a);
    defer builder.deinit();
    const author = try @import("../semantic/author.zig").Author.init(&builder);
    const blob = try builder.schema(.bytes);
    const list = try builder.schema(.{ .seq = blob });
    const effect = try builder.effect(.{
        .identity = "kosmos.cache-pressure/1",
        .payload = blob,
        .result = blob,
    });
    const callee = try builder.declare(&.{list}, blob, &.{effect}, &.{});
    const value = try author.required(try author.param(callee, 0), author.one);
    try builder.define(callee, try builder.term(.{ .perform = .{
        .effect = effect,
        .payload = value,
    } }));
    const entry = try builder.declare(&.{list}, blob, &.{effect}, &.{});
    try builder.define(entry, try author.call(callee, &.{try author.param(entry, 0)}));
    var compiled = try source.lower(a, builder.module(entry, author.unit));
    defer compiled.deinit();
    return compiled.encode(a);
}

const Warm = enum { offsets, projections, scratch, together, parked };

const Limit = union(enum) { request: ?usize, sustained: usize };

const Admissions = struct {
    parent: std.mem.Allocator,
    live: ?*const usize = null,
    highest: usize = 0,
    backing_refused: bool = false,

    fn allocator(self: *Admissions) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = free,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }

    fn allocate(ctx: *anyopaque, bytes: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Admissions = @ptrCast(@alignCast(ctx));
        const result = self.parent.rawAlloc(bytes, alignment, ra) orelse {
            self.backing_refused = true;
            return null;
        };
        if (self.live) |live| self.highest = @max(self.highest, live.* + bytes);
        return result;
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Admissions = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(bytes, alignment, ra);
    }
};

fn warm(owner: anytype, kind: Warm) !void {
    if (kind != .scratch) {
        const function = owner.program.functions[@intCast(owner.program.roots.entry)];
        const schema = function.layout.slots[@intCast(function.inputs[0])];
        var values: Values = .{
            .allocator = owner.allocator,
            .schemas = owner.program.schemas,
            .store = &owner.store,
            .facts = owner.value_facts,
            .traits = owner.uses,
            .index_elements = kind != .projections,
            .aggregate_storage = if (kind == .offsets) .encoded else .structured,
        };
        const seq = try owner.store.literal(values.schemas, .{ .schema = schema, .bytes = input });
        _ = try values.get(try values.collection(seq), 2);
        const cache = owner.store.cache orelse return error.CacheNotWarmed;
        if (kind != .projections) try std.testing.expect(cache.offsets.positions.count() > 0);
        if (kind != .offsets) {
            try std.testing.expect(cache.data_projections.count() > 0);
            try std.testing.expect(cache.projection_heads.count() > 0);
        }
    }
    if (@TypeOf(owner) == *Base and (kind == .scratch or kind == .together or kind == .parked)) {
        var scratch = owner.store.takeScratch();
        _ = try scratch.allocator().alloc(u8, 512);
        owner.store.retainScratch(&scratch);
    }
}

fn start(comptime S: type, allocator: std.mem.Allocator, prepared: *core.Prepared) !S {
    return if (S == Base)
        Base.start(allocator, &prepared.guest, input, .{
            .effects = (try prepared.guest.admitted()).program().effects,
        })
    else
        Direct.start(allocator, prepared, input);
}

fn transact(session: anytype) !void {
    var transaction = try session.begin();
    errdefer transaction.rollback();
    const result = try session.run(null);
    try std.testing.expect(result == .requested);
    const bytes = try session.bytes(&result.requested.payload);
    try std.testing.expectEqualSlices(u8, &.{ 2, 4, 17 }, bytes);
    transaction.commit();
}

const Trial = struct {
    state: []u8,
    other_state: []u8,
    err: ?anyerror,
    work: u64,
    revision: ?u64,
    other_work: u64,
    requests: usize,
    demand: u64,
    failed: bool,
    releases: usize,
    retries: usize,
    forced_release: bool,
    active_scratch: bool,
    highest_admission: usize,

    fn compare(self: Trial, other: Trial) !void {
        if (self.err) |err| try std.testing.expectEqual(error.OutOfMemory, err);
        try std.testing.expectEqual(self.err, other.err);
        try std.testing.expectEqual(self.work, other.work);
        try std.testing.expectEqual(self.other_work, other.other_work);
        try std.testing.expectEqual(self.revision, other.revision);
        try std.testing.expectEqual(self.demand, other.demand);
        try std.testing.expectEqual(self.failed, other.failed);
        try std.testing.expectEqual(self.highest_admission, other.highest_admission);
        try std.testing.expectEqualSlices(u8, self.state, other.state);
        try std.testing.expectEqualSlices(u8, self.other_state, other.other_state);
    }

    fn deinit(self: Trial) void {
        a.free(self.state);
        a.free(self.other_state);
    }
};

fn finishParked(parked: *Base) !void {
    if (!parked.parked()) try transact(parked);
    const pending = try parked.request();
    try parked.replyBridge(parked.program_identity, pending.effect, &.{ 2, 4, 17 });
    try std.testing.expect(try parked.run(null) == .completed);
}

fn trial(
    comptime S: type,
    prepared: *core.Prepared,
    kind: Warm,
    limit: Limit,
    force: bool,
) !Trial {
    var relocating: Relocating = .{ .backing = a };
    var memory: [256 * 1024]u8 align(16) = undefined;
    var poison: Poison = .{ .memory = .init(&memory) };
    const parent = if (S == Base and kind == .parked)
        poison.allocator()
    else
        relocating.allocator();
    var admissions: Admissions = .{ .parent = parent };
    var probe: Pressure = .{
        .budget = .{ .parent = admissions.allocator(), .limit = ample },
        .target = if (limit == .request) limit.request else null,
        .ceiling = if (limit == .sustained) limit.sustained else null,
        .forced = force,
    };
    const working = probe.budget.allocator();
    var parked = try start(Base, working, prepared);
    defer parked.deinit();
    var subject = try start(S, working, prepared);
    defer subject.deinit();
    if (kind == .parked or (S == Direct and kind == .scratch)) {
        try transact(&parked);
        _ = probe.budget.domain.release();
        try warm(&parked, kind);
        if (S == Base) {
            try warm(&subject, .scratch);
            probe.subject = &subject.store;
        }
    } else {
        try warm(&subject, kind);
    }
    const releases_before = probe.budget.domain.releases;
    probe.arm();
    admissions.live = &probe.budget.live;
    const err: ?anyerror = if (transact(&subject)) |_| null else |err| err;
    admissions.live = null;
    probe.stop();
    try std.testing.expect(!admissions.backing_refused);
    const probe_demand = probe.budget.required;
    const probe_failed = probe.budget.failed;
    const state = try subject.checkpoint(a);
    errdefer a.free(state);
    try finishParked(&parked);
    return .{
        .state = state,
        .other_state = try parked.checkpoint(a),
        .err = err,
        .work = subject.transitions,
        .revision = if (S == Direct) subject.cut.guest_revision else null,
        .other_work = parked.transitions,
        .requests = probe.requests,
        .demand = probe_demand,
        .failed = probe_failed,
        .releases = probe.budget.domain.releases - releases_before,
        .retries = probe.budget.retries,
        .forced_release = probe.released,
        .active_scratch = probe.active_scratch,
        .highest_admission = admissions.highest,
    };
}

fn sweep(comptime S: type, prepared: *core.Prepared, kind: Warm) !void {
    const count = reference: {
        const calibration = try trial(S, prepared, kind, .{ .request = null }, false);
        defer calibration.deinit();
        try std.testing.expect(calibration.err == null and calibration.requests > 0);
        try std.testing.expectEqual(0, calibration.releases);
        break :reference calibration.requests;
    };
    var cured: usize = 0;
    var active: usize = 0;
    for (0..count) |i| {
        errdefer std.debug.print("cache release {s} {t} allocation {d}/{d}\n", .{
            @typeName(S), kind, i + 1, count,
        });
        const forced = try trial(S, prepared, kind, .{ .request = i }, true);
        defer forced.deinit();
        const subject = try trial(S, prepared, kind, .{ .request = i }, false);
        defer subject.deinit();
        if (i == 0) try std.testing.expect(forced.forced_release and forced.err == null);
        try forced.compare(subject);
        if (forced.forced_release and forced.err == null) {
            try std.testing.expectEqual(1, subject.retries);
            cured += 1;
            if (subject.active_scratch) active += 1;
        }
    }
    try std.testing.expect(cured > 0);
    if (S == Base and kind == .parked) try std.testing.expect(active > 0);
    std.debug.print("cache pressure {s} {t} cured {d}/{d} active scratch {d}\n", .{
        if (S == Base) "base" else "direct", kind, cured, count, active,
    });
}

fn sweepCeilings(comptime S: type, prepared: *core.Prepared, kind: Warm) !void {
    var ceiling: ?usize = ample;
    var cells: usize = 0;
    while (ceiling) |limit| {
        const mode: Limit = .{ .sustained = limit };
        errdefer std.debug.print("sustained cache pressure {s} {t} limit {d}\n", .{
            @typeName(S), kind, limit,
        });
        const forced = try trial(S, prepared, kind, mode, true);
        defer forced.deinit();
        const subject = try trial(S, prepared, kind, mode, false);
        defer subject.deinit();
        try forced.compare(subject);
        try std.testing.expectEqual(forced.releases, subject.retries);
        try std.testing.expectEqual(0, forced.retries);
        const highest = subject.highest_admission;
        try std.testing.expect(highest <= limit);
        ceiling = if (highest == 0) null else highest - 1;
        cells += 1;
    }
    try std.testing.expect(cells > 1);
    std.debug.print("sustained cache pressure {s} {t} {d} admission intervals\n", .{
        if (S == Base) "base" else "direct", kind, cells,
    });
}

test "mandatory_allocation_after_cache_fill" {
    const image = try blobProgram();
    defer a.free(image);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    inline for (.{ Base, Direct }) |S| {
        for (std.enums.values(Warm)) |kind| {
            try sweep(S, &prepared, kind);
            try sweepCeilings(S, &prepared, kind);
        }
    }
}

const LateOutput = struct {
    pressure: *Pressure,
    trigger: bool,
    charged: u64 = 0,
    fuel: *const core.Fuel,
    ordinal: ?usize = null,

    fn allocator(self: *LateOutput) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *LateOutput = @ptrCast(@alignCast(ctx));
        if (self.ordinal == null) {
            self.ordinal = self.pressure.requests;
            self.charged = self.fuel.work;
            if (self.trigger) self.pressure.target = self.ordinal;
        }
        return self.pressure.budget.allocator().rawAlloc(len, alignment, ra);
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *LateOutput = @ptrCast(@alignCast(ctx));
        self.pressure.budget.allocator().rawFree(buf, alignment, ra);
    }
};

const Capture = struct {
    outcome: []u8,
    checkpoint: []u8,
    evidence: []u8,
    work: u64,
    guest_work: u64,
    remaining: ?u64,
    revision: u64,
    publications: u64,
    required: u64,
    failed: bool,
    retries: usize,
    releases: usize,

    fn deinit(self: Capture) void {
        a.free(self.outcome);
        a.free(self.checkpoint);
        a.free(self.evidence);
    }
};

fn capture(prepared: *core.Prepared, grant: u64, trigger: bool, force: bool) !Capture {
    var relocating: Relocating = .{ .backing = a };
    var probe: Pressure = .{
        .budget = .{ .parent = relocating.allocator(), .limit = ample },
        .forced = force,
    };
    const allocator = probe.budget.allocator();
    var parked = try start(Base, allocator, prepared);
    defer parked.deinit();
    try transact(&parked);
    try warm(&parked, .together);
    var resident = try core.Resident.start(allocator, prepared, input);
    defer resident.discard();
    const key: core.resident_types.Key = .{ .issuer = 7, .sequence = 1 };
    try resident.arm(key);
    var fuel = core.Fuel.init(grant);
    var output: LateOutput = .{ .pressure = &probe, .trigger = trigger, .fuel = &fuel };
    probe.arm();
    var publication = try resident.publishWithFuel(.{ .encoded = output.allocator() }, .none, .{
        .quantum = 1,
        .checkpoint = .receipt,
    }, &fuel);
    defer publication.deinit();
    probe.stop();
    const required = probe.budget.required;
    try std.testing.expect(output.ordinal != null and output.charged == fuel.work);
    try std.testing.expect(fuel.work > 0);
    const receipt = publication.checkpoint.?;
    const sealed = publication.takeEvidence() orelse return error.MissingEvidence;
    defer sealed.deinit();
    try std.testing.expect(std.meta.eql(key, sealed.key));
    const evidence = try a.dupe(u8, sealed.record);
    errdefer a.free(evidence);
    var record = try @import("../semantic/certification.zig").read(a, evidence);
    defer record.deinit();
    try std.testing.expect(!record.value.open and !record.value.lost);
    try std.testing.expect(record.value.start != null and record.value.end != null);
    try std.testing.expectEqual(1, record.value.steps.len);
    try std.testing.expectEqual(grant, record.value.steps[0].grant.?);
    try std.testing.expectEqual(fuel.work, record.value.steps[0].work);
    const outcome = try a.dupe(u8, publication.outcome.encoded);
    errdefer a.free(outcome);
    const execution = core.resident_types.simulation.execution(&resident).currentCore().?;
    return .{
        .outcome = outcome,
        .checkpoint = try a.dupe(u8, receipt.bytes()),
        .evidence = evidence,
        .work = fuel.work,
        .guest_work = publication.guest_work,
        .remaining = fuel.remaining,
        .revision = execution.driver.revision,
        .publications = receipt.ticket.generation,
        .required = required,
        .failed = probe.budget.failed,
        .retries = probe.budget.retries,
        .releases = probe.budget.domain.releases,
    };
}

test "late_failure_exact_fuel_capture_armed" {
    const image = try blobProgram();
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const calibration = try capture(&prepared, std.math.maxInt(u64), false, false);
    defer calibration.deinit();
    try std.testing.expectEqual(0, calibration.releases);
    const forced = try capture(&prepared, calibration.work, true, true);
    defer forced.deinit();
    const subject = try capture(&prepared, calibration.work, true, false);
    defer subject.deinit();
    try std.testing.expectEqual(0, subject.remaining.?);
    try std.testing.expectEqual(1, subject.retries);
    try std.testing.expectEqual(1, subject.releases);
    try std.testing.expectEqual(1, subject.publications);
    try std.testing.expectEqual(forced.work, subject.work);
    try std.testing.expectEqual(forced.guest_work, subject.guest_work);
    try std.testing.expectEqual(forced.revision, subject.revision);
    try std.testing.expectEqual(forced.publications, subject.publications);
    try std.testing.expectEqual(forced.required, subject.required);
    try std.testing.expectEqual(forced.failed, subject.failed);
    try std.testing.expectEqualSlices(u8, forced.outcome, subject.outcome);
    try std.testing.expectEqualSlices(u8, forced.checkpoint, subject.checkpoint);
    try std.testing.expectEqualSlices(u8, forced.evidence, subject.evidence);
}

const OptionalGate = struct {
    budget: Budget,
    armed: bool = false,
    mandatory: bool = false,
    skipped: usize = 0,

    fn mark(budget: *Budget, _: usize) void {
        const self: *OptionalGate = @fieldParentPtr("budget", budget);
        self.mandatory = true;
    }

    fn allocate(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OptionalGate = @ptrCast(@alignCast(ptr));
        if (self.armed and !self.mandatory) {
            self.skipped += 1;
            return null;
        }
        self.mandatory = false;
        return a.rawAlloc(len, alignment, ra);
    }

    fn free(_: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        a.rawFree(bytes, alignment, ra);
    }

    fn init(self: *OptionalGate) void {
        self.* = .{ .budget = .{ .parent = .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } }, .limit = ample, .before_request = mark } };
    }
};

test "optional_fill_best_effort preserves the pending request checkpoint and work" {
    const image = try blobProgram();
    defer a.free(image);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    inline for (.{ Base, Direct }) |S| {
        var gate: OptionalGate = undefined;
        gate.init();
        var reference = try start(S, gate.budget.allocator(), &prepared);
        defer reference.deinit();
        var limited = try start(S, gate.budget.allocator(), &prepared);
        defer limited.deinit();
        try transact(&reference);
        gate.armed = true;
        try transact(&limited);
        gate.armed = false;
        try std.testing.expect(gate.skipped > 0);
        try std.testing.expectEqual(0, gate.budget.retries);
        try std.testing.expectEqual(0, gate.budget.domain.releases);
        try std.testing.expect(!gate.budget.failed);
        try std.testing.expectEqual(reference.transitions, limited.transitions);
        if (S == Direct) try std.testing.expectEqual(reference.cut, limited.cut);
        var expected = try reference.pendingRequest(a);
        defer expected.deinit();
        var actual = try limited.pendingRequest(a);
        defer actual.deinit();
        try std.testing.expectEqualSlices(u8, expected.state, actual.state);
        try std.testing.expectEqualDeep(expected.request, actual.request);
    }
}
