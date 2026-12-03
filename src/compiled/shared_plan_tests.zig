// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const boundary = @import("../boundary/host.zig");
const checks = @import("../boundary/checks.zig");
const artifact = @import("../semantic/artifact.zig");
const facade = @import("../semantic/session.zig");
const code = @import("code.zig");
const lower = @import("lower.zig");
const w6 = @import("w6.zig");
const driving = @import("certification_tests.zig");
const Faults = @import("faults.zig").Faults;
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const Certification = Diagnostics.Certification;
const Capsule = boundary.Capsule;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const a = std.testing.allocator;
const issuer = 11;
const capacities: boundary.Capacities = .{ .prepared = 2, .resident = 1, .runtime = 1 };
const sweep_strides = 12;

fn destroy(host: *Host) void {
    host.destroy() catch @panic("busy shared plan Host");
}

fn sharing(allocator: Allocator, plans: u16) !*checks.Checks {
    return checks.handle(try checks.Ledger.sharing(allocator, .{ .plans = plans }));
}

fn builds(shared: *checks.Checks) u64 {
    return checks.statistics(shared).plans.builds;
}

fn derivedRuntime() ![]u8 {
    var root = try facade.builtin(a);
    defer root.deinit();
    const program = try data.program_image.Admitted.decode(a, w6.image);
    defer program.deinit();
    var rewritten = try @import("w6_setup.zig").derived(a, &root, program);
    defer rewritten.deinit();
    return artifact.encode(a, try rewritten.bundle());
}

const Trace = struct {
    work: [w6.publications_max]u64 = undefined,
    outcomes: [w6.publications_max][32]u8 = undefined,
    count: usize = 0,
    executors: [2]Diagnostics.Physical = undefined,

    fn expectEqual(expected: *const Trace, actual: *const Trace) !void {
        try std.testing.expectEqual(expected.count, actual.count);
        const count = expected.count;
        try std.testing.expectEqualSlices(u64, expected.work[0..count], actual.work[0..count]);
        for (expected.outcomes[0..count], actual.outcomes[0..count]) |left, right| {
            try std.testing.expectEqualSlices(u8, &left, &right);
        }
    }
};

fn publishOnce(
    host: *Host,
    resident: boundary.Resident,
    driven: *driving.Driven,
    trace: *Trace,
) !void {
    const published = try host.publish(resident, .{ .encoded = a }, driven.control, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    trace.work[trace.count] = published.guest_work;
    trace.outcomes[trace.count] = w6.sha256(published.outcome.encoded);
    trace.count += 1;
    try driven.next(published.outcome.encoded);
}

fn finish(host: *Host, resident: boundary.Resident, driven: *driving.Driven, trace: *Trace) !void {
    while (!driven.finished) {
        if (trace.count == w6.publications_max) return error.Runaway;
        try publishOnce(host, resident, driven, trace);
    }
}

fn reference() !Trace {
    const host = try Host.create(a, capacities);
    defer destroy(host);
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("lost reference preparation");
    const resident = try driving.restore(host, prepared);
    defer host.discardResident(resident) catch @panic("lost reference resident");
    var driven: driving.Driven = .{};
    defer driven.deinit();
    var trace: Trace = .{};
    trace.executors[0] = try Diagnostics.physical(host, resident);
    try finish(host, resident, &driven, &trace);
    trace.executors[1] = try Diagnostics.physical(host, resident);
    try std.testing.expect(trace.executors[0].executor != .base);
    return trace;
}

const Poison = struct {
    backing: Allocator,
    retired: bool = false,
    touched: bool = false,

    fn allocator(self: *Poison) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(context: *anyopaque, n: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *Poison = @ptrCast(@alignCast(context));
        if (self.retired) {
            self.touched = true;
            return null;
        }
        return self.backing.rawAlloc(n, alignment, ra);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ra: usize) bool {
        const self: *Poison = @ptrCast(@alignCast(context));
        if (self.retired) self.touched = true;
        return !self.retired and self.backing.rawResize(memory, alignment, n, ra);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *Poison = @ptrCast(@alignCast(context));
        if (self.retired) self.touched = true;
        if (self.retired) return null;
        return self.backing.rawRemap(memory, alignment, n, ra);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: Alignment, ra: usize) void {
        const self: *Poison = @ptrCast(@alignCast(context));
        if (self.retired) self.touched = true;
        @memset(memory, 0xaa);
        self.backing.rawFree(memory, alignment, ra);
    }
};

test "a plan built by a Host without an owner serves another Host after the builder is destroyed" {
    const expected = try reference();
    var poison: Poison = .{ .backing = a };
    const shared = try sharing(a, 2);
    {
        defer shared.release();
        {
            const builder = try Host.createWithChecks(poison.allocator(), capacities, shared);
            defer destroy(builder);
            const prepared = try builder.prepare(poison.allocator(), w6.image, .core);
            try builder.releasePrepared(prepared);
        }
        poison.retired = true;
        try std.testing.expectEqual(1, builds(shared));
        const host = try Host.createWithChecks(a, capacities, shared);
        defer destroy(host);
        try Certification.attach(host, issuer);
        const prepared = try host.prepare(a, w6.image, .core);
        defer host.releasePrepared(prepared) catch @panic("lost adopting preparation");
        try std.testing.expectEqual(.compiled, try Diagnostics.selection(host, prepared));
        const resident = try driving.restore(host, prepared);
        defer host.discardResident(resident) catch @panic("lost adopting resident");
        var driven: driving.Driven = .{};
        defer driven.deinit();
        var trace: Trace = .{};
        try finish(host, resident, &driven, &trace);
        try Trace.expectEqual(&expected, &trace);
        const physical = try Diagnostics.physical(host, resident);
        try std.testing.expectEqual(expected.executors[1].executor, physical.executor);
        try std.testing.expectEqual(expected.executors[1].segments, physical.segments);
        try std.testing.expectEqual(1, builds(shared));
    }
    try std.testing.expect(!poison.touched);
}

fn prepareOn(shared: *checks.Checks, runtime: ?[]const u8) !void {
    const host = try Host.createWithChecks(a, capacities, shared);
    defer destroy(host);
    try Certification.attach(host, issuer);
    const bytes = runtime orelse {
        const prepared = try host.prepare(a, w6.image, .core);
        try std.testing.expectEqual(.compiled, try Diagnostics.selection(host, prepared));
        return host.releasePrepared(prepared);
    };
    const admitted = try host.admitRuntime(a, bytes, artifact.digest(bytes));
    defer host.releaseRuntime(admitted) catch @panic("lost shared plan runtime");
    const prepared = try host.prepareWithRuntime(a, w6.image, admitted, .{});
    try std.testing.expectEqual(.compiled, try Diagnostics.selection(host, prepared));
    try host.releasePrepared(prepared);
}

test "each artifact is built once while its plan stays in the table and once more after eviction" {
    const derived = try derivedRuntime();
    defer a.free(derived);
    const shared = try sharing(a, 1);
    defer shared.release();
    for (0..3) |_| try prepareOn(shared, null);
    try std.testing.expectEqual(1, builds(shared));
    try prepareOn(shared, derived);
    try prepareOn(shared, derived);
    try std.testing.expectEqual(2, builds(shared));
    try prepareOn(shared, null);
    try prepareOn(shared, null);
    const observed = checks.statistics(shared).plans;
    try std.testing.expectEqual(3, observed.builds);
    try std.testing.expectEqual(2, observed.evictions);
    try std.testing.expectEqual(3, observed.misses);
    try std.testing.expectEqual(4, observed.hits);
}

const Decision = struct {
    failure: ?anyerror = null,
    executor: ?Certification.Executor = null,
    allocation_refused: bool = false,
    pair: ?Certification.Pair = null,
};

fn decided(host: *Host) !Decision {
    const prepared = host.prepare(a, w6.image, .core) catch |err| return .{ .failure = err };
    defer host.releasePrepared(prepared) catch @panic("lost swept preparation");
    const described = try Certification.describePrepared(host, prepared);
    const selected = try Diagnostics.selection(host, prepared);
    return .{
        .executor = described.executor,
        .allocation_refused = selected == .refused and selected.refused == .allocation,
        .pair = described.pair,
    };
}

const Configuration = enum { private, shared };

fn configured(configuration: Configuration, faults: *Faults) !struct { *Host, ?*checks.Checks } {
    if (configuration == .private) {
        const host = try boundary.createHost(Host, faults.allocator(), a, capacities, 0);
        return .{ host, null };
    }
    const shared = try sharing(faults.allocator(), 1);
    errdefer shared.release();
    return .{ try Host.createWithChecks(a, capacities, shared), shared };
}

const Swept = struct { allocations: usize, decision: Decision };

fn sweep(configuration: Configuration, fail_at: ?usize) !Swept {
    var faults: Faults = .{ .backing = a, .ledger = a };
    defer faults.deinit();
    const host, const shared = try configured(configuration, &faults);
    defer if (shared) |table| table.release();
    defer destroy(host);
    try Certification.attach(host, issuer);
    const start = faults.allocations;
    faults.fail_at = if (fail_at) |index| start + index else null;
    const first = try decided(host);
    const allocations = faults.allocations - start;
    faults.fail_at = null;
    if (fail_at != null) {
        try std.testing.expectEqual(1, faults.failures);
        const retried = try decided(host);
        try std.testing.expect(retried.failure == null and retried.executor.? != .base);
        try std.testing.expectEqual(retried.pair, (try decided(host)).pair);
        const misses: u64 = if (first.failure == null) 1 else 2;
        const table = shared orelse return .{ .allocations = allocations, .decision = first };
        try std.testing.expectEqual(misses, checks.statistics(table).plans.misses);
    }
    return .{ .allocations = allocations, .decision = first };
}

fn expectAllocationRefusal(decision: Decision) !void {
    if (decision.failure) |err| return std.testing.expectEqual(error.OutOfMemory, err);
    try std.testing.expectEqual(.base, decision.executor.?);
    try std.testing.expect(decision.allocation_refused);
    try std.testing.expectEqual(null, decision.pair);
}

test "a failed allocation in a cold plan build decides as without sharing and its retry converges" {
    var clean: [2]Swept = undefined;
    for (&clean, [_]Configuration{ .private, .shared }) |*result, configuration| {
        result.* = try sweep(configuration, null);
        try std.testing.expect(result.decision.executor.? != .base);
    }
    try std.testing.expectEqual(clean[0].decision.pair, clean[1].decision.pair);
    try std.testing.expect(clean[1].allocations > clean[0].allocations);
    for (clean, [_]Configuration{ .private, .shared }) |complete, configuration| {
        var index: usize = 0;
        while (index < complete.allocations) : (index = following(index, complete.allocations)) {
            const failed = try sweep(configuration, index);
            try expectAllocationRefusal(failed.decision);
        }
    }
    var faults: Faults = .{ .backing = a, .ledger = a };
    defer faults.deinit();
    const shared = try sharing(faults.allocator(), 1);
    defer shared.release();
    try prepareOn(shared, null);
    const allocations = faults.allocations;
    const host = try Host.createWithChecks(a, capacities, shared);
    defer destroy(host);
    try Certification.attach(host, issuer);
    const warm = try decided(host);
    try std.testing.expectEqual(allocations, faults.allocations);
    try std.testing.expectEqual(clean[1].decision, warm);
}

fn following(index: usize, total: usize) usize {
    if (index < 3 or index + 3 >= total) return index + 1;
    return @min(index + @max(total / sweep_strides, 1), total - 3);
}

const Blocker = struct {
    entered: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),

    fn waiting(self: *const Blocker) bool {
        return !self.entered.load(.acquire) and !self.done.load(.acquire);
    }

    threadlocal var held: ?*Blocker = null;

    fn hold(_: code.Role, _: *lower.Compiled) void {
        const self = held orelse return;
        held = null;
        self.entered.store(true, .release);
        while (!self.released.load(.acquire)) std.atomic.spinLoopHint(); // tiger: event-loop
    }
};

const Builder = struct {
    host: *Host,
    blocker: *Blocker,
    failure: ?anyerror = null,

    fn run(self: *Builder) void {
        defer self.blocker.done.store(true, .release);
        self.build() catch |err| {
            self.failure = err;
        };
    }

    fn build(self: *Builder) !void {
        Blocker.held = self.blocker;
        code.Test.alter = Blocker.hold;
        defer code.Test.alter = null;
        const prepared = try self.host.prepare(a, w6.image, .core);
        try self.host.releasePrepared(prepared);
    }
};

test "a resident started on base while its plan was built runs compiled from its next turn" {
    const expected = try reference();
    const shared = try sharing(a, 1);
    defer shared.release();
    const builder_host = try Host.createWithChecks(a, capacities, shared);
    defer destroy(builder_host);
    const host = try Host.createWithChecks(a, capacities, shared);
    defer destroy(host);
    try Certification.attach(host, issuer);
    var blocker: Blocker = .{};
    var builder: Builder = .{ .host = builder_host, .blocker = &blocker };
    const thread = try std.Thread.spawn(.{}, Builder.run, .{&builder});
    var joined = false;
    defer if (!joined) {
        blocker.released.store(true, .release);
        thread.join();
    };
    while (blocker.waiting()) std.atomic.spinLoopHint(); // tiger: event-loop
    if (!blocker.entered.load(.acquire)) return builder.failure orelse error.BuildNotHeld;
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("lost waiting preparation");
    const waiting_plan = try Certification.describePrepared(host, prepared);
    try std.testing.expectEqual(.pending, waiting_plan.executor);
    const resident = try driving.restore(host, prepared);
    defer host.discardResident(resident) catch @panic("lost waiting resident");
    var driven: driving.Driven = .{};
    defer driven.deinit();
    var trace: Trace = .{};
    try publishOnce(host, resident, &driven, &trace);
    const waiting = try Diagnostics.physical(host, resident);
    try std.testing.expectEqual(.base, waiting.executor);
    blocker.released.store(true, .release);
    thread.join();
    joined = true;
    if (builder.failure) |err| return err;
    try std.testing.expectEqual(1, builds(shared));
    try publishOnce(host, resident, &driven, &trace);
    const adopted = try Diagnostics.physical(host, resident);
    try std.testing.expectEqual(expected.executors[0].executor, adopted.executor);
    try std.testing.expect(adopted.segments > waiting.segments);
    try finish(host, resident, &driven, &trace);
    try Trace.expectEqual(&expected, &trace);
    try std.testing.expectEqual(1, builds(shared));
}

threadlocal var roles_built: usize = 0;

fn countRole(_: code.Role, _: *lower.Compiled) void {
    roles_built += 1;
}

fn committed(
    context: *anyopaque,
    _: Capsule.Binding,
    _: []const u8,
    _: []const u8,
) Capsule.SwitchDecision {
    const switched: *u32 = @ptrCast(@alignCast(context));
    switched.* += 1;
    return .committed;
}

test "realizing a resident onto another artifact takes that artifact's plan from the table" {
    const derived = try derivedRuntime();
    defer a.free(derived);
    const shared = try sharing(a, 2);
    defer shared.release();
    try prepareOn(shared, null);
    const realizing: boundary.Capacities = .{ .prepared = 2, .resident = 1, .runtime = 2 };
    const host = try Host.createWithChecks(a, realizing, shared);
    defer destroy(host);
    try Certification.attach(host, issuer);
    const child = try host.admitRuntime(a, derived, artifact.digest(derived));
    defer host.releaseRuntime(child) catch @panic("lost realization source");
    const prepared = try host.prepareWithRuntime(a, w6.image, child, .{});
    defer host.releasePrepared(prepared) catch @panic("lost realizing preparation");
    const root = try host.prepare(a, w6.image, .core);
    const target = try host.retainRuntime(root);
    defer host.releaseRuntime(target) catch @panic("lost realization target");
    try host.releasePrepared(root);
    try std.testing.expectEqual(2, builds(shared));
    const resident = try driving.restore(host, prepared);
    defer host.discardResident(resident) catch @panic("lost realized resident");
    const binding = try host.runtimeBinding(resident, null).result;
    var switched: u32 = 0;
    const owner: Capsule.SwitchOwner = .{ .context = &switched, .publish = committed };
    const provenance: Capsule.Provenance = .{
        .execution = @splat(5),
        .custody = @splat(6),
        .publication = null,
    };
    roles_built = 0;
    code.Test.alter = countRole;
    defer code.Test.alter = null;
    const realized = host.realize(resident, binding, target, provenance, owner, .{}, null);
    try std.testing.expectEqual(.committed, try realized.result);
    try std.testing.expectEqual(1, switched);
    try std.testing.expectEqual(0, roles_built);
    try std.testing.expectEqual(2, builds(shared));
    var driven: driving.Driven = .{};
    defer driven.deinit();
    var trace: Trace = .{};
    try finish(host, resident, &driven, &trace);
    const physical = try Diagnostics.physical(host, resident);
    try std.testing.expect(physical.executor == .compiled and physical.segments > 0);
    try std.testing.expectEqual(0, roles_built);
}
