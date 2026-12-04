const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const Resident = @import("../interpreter_v2/resident.zig").Resident;
const repr = @import("repr.zig");
const engine = @import("engine.zig");
const bridge = @import("bridge.zig");
const faults = @import("faults.zig");
const Faults = faults.Faults;
const w6 = @import("w6.zig");
const a = std.testing.allocator;

fn prepared() !core.Prepared {
    var result = try core.Prepared.initRealization(a, w6.image, .core);
    errdefer result.deinit();
    try result.selectCompiled(a);
    return result;
}

fn roundTrip(code: *const driver.CompiledCode, expected: []const u8) !void {
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(a, code.main, &heap, .{});
    defer machine.deinit();
    const exact: bridge.Exact = .{ .compiled = code.main, .identity = code.image };
    var decoded = try data.state_image.decodeGraph(a, expected);
    defer decoded.deinit();
    try exact.fromState(a, &heap, decoded.state, &machine);
    defer machine.discard();
    const again = (try exact.toBytes(a, &machine, .{ .allocate = a })).bytes.?;
    defer a.free(again);
    try std.testing.expectEqualSlices(u8, expected, again);
}

fn bridged(pair: *w6.Pair, code: *const driver.CompiledCode) !void {
    try std.testing.expect(pair.candidate.outer == .compiled);
    try std.testing.expectEqual(
        pair.reference.outer.transitions(),
        pair.candidate.outer.transitions(),
    );
    const expected = try pair.reference.outer.checkpoint(a);
    defer a.free(expected);
    const actual = try pair.candidate.outer.checkpoint(a);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
    try roundTrip(code, expected);
    if (pair.reference.closed or pair.reference.operation != null) return;
    const guest = try pair.reference.checkpoint(a);
    defer a.free(guest);
    const session = &pair.candidate.outer.compiled;
    const cuts = session.cuts;
    const mirrored = try pair.candidate.checkpoint(a);
    defer a.free(mirrored);
    try std.testing.expectEqualSlices(u8, guest, mirrored);
    try std.testing.expectEqual(cuts + 1, session.cuts);
}

test "W6 paired bridges agree on outer bytes and transitions and round-trip the outer bytes" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    var bridges: usize = 0;
    for (0..w6.exchanges_max) |_| {
        try bridged(&pair, shared.plan.?.code.?);
        bridges += 1;
        if (!try pair.step()) break;
    } else return error.Runaway;
    try std.testing.expect(pair.reference.closed and pair.candidate.closed);
    try std.testing.expectEqual(w6.replies.len, pair.replied);
    try std.testing.expect(bridges >= 12);
}

const Sites = faults.Sites;
const passes_max = 1 << 10;

const Sweep = struct {
    compile: Faults,
    drive: Faults,
    retries: usize = 0,

    fn init(by_site: bool) Sweep {
        return .{
            .compile = .{ .backing = a, .ledger = a, .by_site = by_site },
            .drive = .{ .backing = a, .ledger = a, .by_site = by_site },
        };
    }

    fn deinit(self: *Sweep) void {
        self.compile.deinit();
        self.drive.deinit();
    }

    fn Payload(comptime f: anytype) type {
        return @typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload;
    }

    fn attempt(self: *Sweep, comptime f: anytype, args: anytype) !Payload(f) {
        for (0..1 << 16) |_| {
            if (@call(.auto, f, args)) |result| return result else |err| switch (err) {
                error.OutOfMemory => self.retries += 1,
                else => return err,
            }
        }
        return error.Runaway;
    }

    fn covers(self: *const Sweep, clean: *const Sweep) bool {
        return covered(&clean.compile, &self.compile) and covered(&clean.drive, &self.drive);
    }
};

noinline fn sweepDrive(
    sweep: *Sweep,
    actual: *std.ArrayList(w6.Published),
    expected: ?[]const w6.Published,
    compiled: bool,
) !void {
    sweep.compile.boundary = @frameAddress();
    sweep.drive.boundary = @frameAddress();
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    shared.force_base = !compiled;
    if (compiled) for (0..1 << 16) |_| {
        try shared.selectCompiled(sweep.compile.allocator());
        if (shared.plan.?.code != null) break;
        sweep.retries += 1;
    } else return error.Runaway;
    const allocator = sweep.drive.allocator();
    var publisher: w6.Publisher = .{
        .allocator = a,
        .resident = try sweep.attempt(Resident.restore, .{ allocator, &shared, w6.state }),
    };
    defer publisher.deinit();
    for (0..w6.publications_max) |_| {
        try actual.append(a, try sweep.attempt(w6.Publisher.publish, .{ &publisher, a }));
        if (publisher.finished) break;
    } else return error.Runaway;
    try publisher.resident.close();
    const reference = expected orelse return;
    try std.testing.expectEqual(reference.len, actual.items.len);
    for (reference, actual.items) |left, right| try std.testing.expectEqual(left, right);
}

fn covered(clean: *const Faults, sweep: *const Faults) bool {
    var sites = clean.sites.iterator();
    while (sites.next()) |site| if (!sweep.failed.contains(site.*)) return false;
    return true;
}

fn outside(sites: *const Sites, excluded: *const Sites) usize {
    var count: usize = 0;
    var keys = sites.iterator();
    while (keys.next()) |site| count += @intFromBool(!excluded.contains(site.*));
    return count;
}

test "W6 retries cover the recorded clean allocation sites and reproduce the publication sequence" {
    var expected: std.ArrayList(w6.Published) = .empty;
    defer expected.deinit(a);
    var clean: Sweep = .init(false);
    defer clean.deinit();
    var sweep: Sweep = .init(true);
    defer sweep.deinit();
    for (0..passes_max) |pass| {
        var actual: std.ArrayList(w6.Published) = .empty;
        defer actual.deinit(a);
        const target = if (pass == 0) &clean else &sweep;
        try sweepDrive(target, &actual, if (pass == 0) null else expected.items, true);
        if (pass == 0) {
            try expected.appendSlice(a, actual.items);
        } else if (sweep.covers(&clean)) break;
    } else return error.UncoveredAllocationSite;
    var base: Sweep = .init(false);
    defer base.deinit();
    var reference: std.ArrayList(w6.Published) = .empty;
    defer reference.deinit(a);
    try sweepDrive(&base, &reference, expected.items, false);
    const compile = clean.compile.sites.count();
    const drive = clean.drive.sites.count();
    const compiled_only = outside(&clean.drive.sites, &base.drive.sites);
    const failures = sweep.compile.failures + sweep.drive.failures;
    try std.testing.expect(clean.compile.failures + clean.drive.failures == 0);
    try std.testing.expect(compile >= 16 and drive >= 48 and compiled_only >= 16);
    try std.testing.expect(sweep.retries != 0 and sweep.retries <= failures);
}

const fuzz = @import("fuzz.zig");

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

test "W6 close leaves zero resident bytes and drive makes zero code allocator requests" {
    var sentinel: fuzz.Sentinel = .{ .backing = a };
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    try shared.selectCompiled(sentinel.allocator());
    try std.testing.expect(shared.plan.?.code != null);
    sentinel.armed = true;
    var meter: fuzz.Meter = .{ .parent = a };
    try residentDrive(meter.allocator(), &shared);
    try std.testing.expectEqual(0, sentinel.attempts);
    try std.testing.expectEqual(0, meter.live);
}

fn referenceCounts(session: *@import("session.zig").Session, out: []u32) ![]u32 {
    const parked = session.service() orelse return error.NotParked;
    const layout = session.program.functions[parked.function].layout.slots;
    var count: usize = 0;
    var spills = parked.spills.iterator();
    while (spills.next()) |member| {
        const slot: usize = @intCast(member);
        if (!session.catalog().counted(layout[slot])) continue;
        const word = parked.registers.get(slot);
        if (word == 0 or repr.header(word).rc == repr.immortal) continue;
        out[count] = repr.header(word).rc;
        count += 1;
    }
    return out[0..count];
}

test "W6 begin increments sampled spill counts and commit and rollback restore them" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const session = &pair.candidate.outer.compiled;
    var buffers: [3][64]u32 = undefined;
    const before = try referenceCounts(session, &buffers[0]);
    try std.testing.expect(before.len != 0);
    var transaction = try session.begin();
    const pinned = try referenceCounts(session, &buffers[1]);
    for (before, pinned) |left, right| try std.testing.expectEqual(left + 1, right);
    transaction.commit();
    try std.testing.expectEqualSlices(u32, before, try referenceCounts(session, &buffers[2]));
    var abandoned = try session.begin();
    abandoned.rollback();
    try std.testing.expectEqualSlices(u32, before, try referenceCounts(session, &buffers[2]));
}

const realization = @import("../semantic/realization.zig");
const projection = @import("../semantic/projection.zig");
const codec = @import("codec.zig");
const workloads = @import("../semantic_workloads.zig");

fn cut(driver_value: *driver.Driver, guest: *const data.program_image.Admitted) !void {
    const selected = try driver.runtime(driver_value);
    var state = try realization.guestCut(a, &driver_value.outer, selected, .{
        .admitted = guest,
        .program = driver_value.binding,
    });
    state.deinit();
}

test "W6 cuts reject another guest and reject a changed parked program field" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const other_image = try workloads.image(a, .scalar);
    defer a.free(other_image);
    const other = try data.program_image.Admitted.decode(a, other_image);
    defer other.deinit();
    for ([2]*driver.Driver{ &pair.reference, &pair.candidate }) |owner| {
        try std.testing.expectError(error.GuestIdentityMismatch, cut(owner, other));
        try cut(owner, try pair.reference.guest.admitted());
    }
    const forgeries = [_]*const fn (*const data.program_image.Admitted) anyerror![]u8{
        forgedKillRows,
        forgedPreparedStep,
        forgedEdgeKill,
        forgedEdgeMove,
        forgedCaptureRow,
        forgedEntryRow,
        forgedWord,
        forgedOperandShape,
        forgedTargetShape,
        forgedLayout,
        forgedWidth,
    };
    for (forgeries) |forge| {
        const bytes = try forge(try pair.candidate.guest.admitted());
        defer a.free(bytes);
        try refusesParkedProgram(&pair, bytes);
    }
}

fn refusesParkedProgram(pair: *w6.Pair, bytes: []const u8) !void {
    const session = &pair.candidate.outer.compiled;
    const layout = (try driver.runtime(&pair.candidate)).bundle().recovery.layout;
    const parked = session.service().?;
    const anchor = for ((try driver.runtime(&pair.candidate)).bundle().recovery.anchors) |anchor| {
        if (anchor.function == parked.function and anchor.role == .published_service) break anchor;
    } else return error.MissingRecoveryAnchor;
    const saved = parked.registers.get(@intCast(anchor.parameters[0].slot));
    const machine = repr.fields(saved)[@intCast(layout.service_machine)];
    const field = &repr.fields(machine)[@intCast(layout.machine_program)];
    const program = session.program;
    const entry = program.functions[@intCast(program.roots.entry)];
    const schema = entry.layout.slots[@intCast(entry.inputs[0])];
    var decoder: codec.Codec = .{ .catalog = session.catalog(), .heap = &session.executor.?.heap };
    defer decoder.deinit();
    const replacement = try decoder.decode(schema, bytes);
    defer session.executor.?.heap.drop(session.catalog(), schema, replacement);
    const original = field.*;
    field.* = replacement;
    defer field.* = original;
    const guest = try pair.candidate.guest.admitted();
    try std.testing.expectError(error.GuestIdentityMismatch, cut(&pair.candidate, guest));
}

fn forgedKillRows(guest: *const data.program_image.Admitted) ![]u8 {
    const bytes = try projection.plannedBytes(a, guest);
    defer a.free(bytes);
    var record = try projection.decode(projection.PlannedProgram, a, bytes);
    defer record.deinit();
    for (record.value.kill) |block| for (block) |row| {
        if (row.len == 0) continue;
        @constCast(row)[0] ^= 1;
        return projection.encode(projection.PlannedProgram, a, record.value);
    };
    return error.MissingKillRow;
}

test "a poisoned W6 base checkpoint reports GuestCutUnavailable after a failed submit" {
    var shared = try prepared();
    defer shared.deinit();
    var meter: fuzz.Meter = .{ .parent = a };
    var pair = try w6.Pair.init(meter.allocator(), &shared);
    defer pair.deinit();
    try pair.pump();
    const owner = &pair.reference;
    for ([_]bool{ false, true }) |sustained| {
        for (0..1 << 6) |index| {
            var transaction = try owner.begin();
            meter.fail_at = meter.requests + index;
            meter.exhaust = sustained;
            const submitted = owner.submit(.observe);
            meter.fail_at = null;
            meter.exhaust = false;
            if (submitted) |_| {
                try std.testing.expect(!owner.outer.base.poisoned);
            } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
            if (!owner.outer.base.poisoned) {
                transaction.rollback();
                continue;
            }
            transaction.commit();
            return std.testing.expectError(error.GuestCutUnavailable, owner.checkpoint(a));
        }
    }
    return error.Unexhausted;
}

test "clearing the parked W6 base pending request makes guestCut return InvalidState" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const owner = &pair.reference;
    const roots = &owner.outer.base.roots;
    const pending = roots.pending;
    roots.pending = null;
    defer roots.pending = pending;
    try std.testing.expectError(error.InvalidState, cut(owner, try owner.guest.admitted()));
}

test "changing the verified W6 guest returns InvalidState and leaves the cut count unchanged" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const other_image = try workloads.image(a, .scalar);
    defer a.free(other_image);
    const other = try data.program_image.Admitted.decode(a, other_image);
    defer other.deinit();
    try std.testing.expectError(error.GuestIdentityMismatch, cut(&pair.reference, other));
    const session = &pair.candidate.outer.compiled;
    try std.testing.expect(session.service() != null);
    const verified = session.verified_guest;
    defer session.verified_guest = verified;
    session.verified_guest = other.identity();
    const cuts = session.cuts;
    try std.testing.expectError(error.InvalidState, cut(&pair.candidate, other));
    try std.testing.expectEqual(cuts, session.cuts);
    try std.testing.expect(pair.candidate.outer == .compiled);
}

fn relocatingCounter() std.testing.FailingAllocator {
    return .init(a, .{ .resize_fail_index = 0 });
}

test "a projection check allocates the same whatever was checked before it" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const code = pair.candidate.outer.compiled.code;
    const decided = code.projected;
    defer code.projected = decided;
    code.projected = null;
    var requests: [2]usize = undefined;
    for (&requests) |*count| {
        var counting = relocatingCounter();
        try std.testing.expect(try code.projects(counting.allocator(), decided.?));
        count.* = counting.alloc_index;
    }
    try std.testing.expect(requests[0] != 0);
    try std.testing.expectEqual(requests[0], requests[1]);
}

test "a W6 cut allocates the same whatever guest it verified before" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const session = &pair.candidate.outer.compiled;
    const verified = session.verified_guest;
    defer session.verified_guest = verified;
    session.verified_guest = null;
    const cuts = session.cuts;
    const guest: realization.Guest = .{
        .admitted = try pair.reference.guest.admitted(),
        .program = pair.candidate.binding,
    };
    var requests: [2]usize = undefined;
    for (&requests) |*count| {
        var counting = relocatingCounter();
        const selected = try driver.runtime(&pair.candidate);
        var state = try realization.guestCut(
            counting.allocator(),
            &pair.candidate.outer,
            selected,
            guest,
        );
        state.deinit();
        count.* = counting.alloc_index;
    }
    try std.testing.expectEqual(cuts + requests.len, session.cuts);
    try std.testing.expectEqual(requests[0], requests[1]);
}

const trusted = @import("../semantic/trusted.zig");
const artifact = @import("../semantic/artifact.zig");
const profile = @import("../base/profile.zig");
const source = @import("horos").source;
const Author = @import("../semantic/author.zig").Author;
const kci = @import("kci.zig");

fn alteredHelper(allocator: std.mem.Allocator, helper: []const u8) ![]u8 {
    const admitted = try data.program_image.Admitted.decode(allocator, helper);
    defer admitted.deinit();
    var program = admitted.program();
    const constants = try allocator.dupe(data.program.Literal, program.constants);
    defer allocator.free(constants);
    var flipped: [8]u8 = undefined;
    for (constants) |*literal| {
        if (program.schemas[@intCast(literal.schema)] != .u64) continue;
        @memcpy(&flipped, literal.bytes);
        flipped[0] ^= 1;
        literal.bytes = &flipped;
        break;
    } else return error.NoScalarConstant;
    program.constants = constants;
    return data.program_image.encodeAlloc(
        allocator,
        data.program_image.Image.unhinted(program),
    );
}

fn siblingArtifact(runtime: *const trusted.Artifact, helper: []const u8) !trusted.Artifact {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const admitted = try data.program_image.Admitted.decode(a, helper);
    defer admitted.deinit();
    const report = try profile.check(admitted, .{});
    var bundle = try runtime.bundle();
    bundle.recovery.projector = .{
        .image = helper,
        .inventory = try artifact.inventory(arena.allocator(), report),
    };
    const bytes = try artifact.encode(a, bundle);
    defer a.free(bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

fn outerOf(
    shared: *const core.Prepared,
    selected: *const trusted.Artifact,
    code: ?*driver.CompiledCode,
) !std.meta.Tag(driver.Outer) {
    var initial = try data.state_image.decodeGraph(a, w6.state);
    defer initial.deinit();
    var started = try driver.Driver.startOuter(
        a,
        &shared.guest,
        selected,
        .{ .state = initial.state },
        code,
    );
    defer started.deinit();
    return std.meta.activeTag(started.outer);
}

test "W6 and its projector sibling select compiled only with their matching code" {
    var shared = try prepared();
    defer shared.deinit();
    const helper = try alteredHelper(a, (try shared.runtime.bundle()).recovery.projector.image);
    defer a.free(helper);
    var sibling = try siblingArtifact(&shared.runtime, helper);
    defer sibling.deinit();
    const original = (try trusted.view(&shared.runtime)).core;
    const other = (try trusted.view(&sibling)).core;
    try std.testing.expectEqualSlices(u8, &original.program.identity(), &other.program.identity());
    try std.testing.expect(!std.mem.eql(u8, &original.identity, &other.identity));
    const own = shared.plan.?.code.?;
    var refusal: ?@import("code.zig").Refusal = null;
    const theirs = (try driver.CompiledCode.create(a, other, &refusal)).?;
    defer theirs.release();
    try std.testing.expect(own.qualifies(original.identity));
    try std.testing.expect(!own.qualifies(other.identity));
    try std.testing.expect(theirs.qualifies(other.identity));
    try std.testing.expect(!theirs.qualifies(original.identity));
    try std.testing.expectEqual(.base, try outerOf(&shared, &sibling, own));
    try std.testing.expectEqual(.compiled, try outerOf(&shared, &sibling, theirs));
    try std.testing.expectEqual(.base, try outerOf(&shared, &shared.runtime, theirs));
    try std.testing.expectEqual(.compiled, try outerOf(&shared, &shared.runtime, own));
}

test "W6 cuts match base bytes through the allocation sweep and count native successes" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const guest = try pair.reference.guest.admitted();
    var expected = try realization.guestCut(
        a,
        &pair.reference.outer,
        try driver.runtime(&pair.reference),
        try pair.reference.realized(),
    );
    defer expected.deinit();
    const bytes = try data.state_image.emit(a, expected.state);
    defer a.free(bytes);
    const session = &pair.candidate.outer.compiled;
    var fallbacks: usize = 0;
    for (0..1 << 12) |index| {
        var injector: Faults = .{ .backing = a, .ledger = a, .fail_at = index };
        defer injector.deinit();
        const cuts = session.cuts;
        var state = try realization.guestCut(
            injector.allocator(),
            &pair.candidate.outer,
            try driver.runtime(&pair.candidate),
            .{ .admitted = guest },
        );
        defer state.deinit();
        const actual = try data.state_image.emit(a, state.state);
        defer a.free(actual);
        try std.testing.expectEqualSlices(u8, bytes, actual);
        try std.testing.expect(pair.candidate.outer == .compiled);
        if (injector.failures == 0) {
            try std.testing.expectEqual(cuts + 1, session.cuts);
            break;
        }
        try std.testing.expectEqual(cuts, session.cuts);
        fallbacks += 1;
    } else return error.Runaway;
    try std.testing.expect(fallbacks != 0);
}

test "three injected W6 compilation allocation failures leave compiled code absent" {
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    var counter: Faults = .{ .backing = a, .ledger = a };
    defer counter.deinit();
    try shared.selectCompiled(counter.allocator());
    try std.testing.expect(shared.plan.?.code != null);
    const vacant = try core.Plan.create(a);
    shared.plan.?.release();
    shared.plan = vacant;
    const allocations = counter.allocations;
    for ([_]usize{ 0, allocations / 2, allocations - 1 }) |index| {
        var injector: Faults = .{ .backing = a, .ledger = a, .fail_at = index };
        defer injector.deinit();
        try shared.selectCompiled(injector.allocator());
        try std.testing.expectEqual(1, injector.failures);
        try std.testing.expect(shared.plan.?.code == null);
    }
}

fn wideHelper() ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    var fields: [kci.operands_max + 1]data.program.Id = undefined;
    @memset(&fields, e.integer);
    const wide = try b.schema(.{ .product = &fields });
    const entry = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    var values: [fields.len]data.program.Id = undefined;
    @memset(&values, try e.param(entry, 0));
    const held = try b.variable(wide);
    const first = try e.field(try b.reference(held), 0);
    const tuple = try b.pure(try e.tuple(wide, &values));
    try b.define(entry, try b.bind(held, tuple, try b.pure(first)));
    var lowered = try source.lower(a, b.module(entry, e.unit));
    defer lowered.deinit();
    return lowered.encode(a);
}

test "a projector with a wide product still needs the admitted projector signature" {
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    const helper = try wideHelper();
    defer a.free(helper);
    var wide = try siblingArtifact(&shared.runtime, helper);
    defer wide.deinit();
    var selected = try core.Prepared.initWithRuntime(a, w6.image, &wide);
    defer selected.deinit();
    try selected.selectCompiled(a);
    try std.testing.expect(selected.plan.?.code == null);
    try std.testing.expectEqual(.base, try outerOf(&selected, &wide, selected.plan.?.code));
    const rejected = selected.plan.?.refusal.?.lowering;
    try std.testing.expectEqual(.projector, rejected.image);
    try std.testing.expectEqual(error.InvalidCallingConvention, rejected.reason);
    const projector = (try wide.helpers())[0].program();
    const entry = projector.functions[@intCast(projector.roots.entry)];
    try std.testing.expectEqual(entry.entry, rejected.block.?);
}

fn clearEntryGuard(compiled: *@import("lower.zig").Compiled) void {
    const entry = compiled.image.functions[compiled.image.entry].entry;
    @constCast(compiled.image.blocks)[entry].guard = false;
}

test "a missing projector entry guard selects base and reports the validator location" {
    const code = @import("code.zig");
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    code.Test.alter_projector = clearEntryGuard;
    defer code.Test.alter_projector = null;
    try shared.selectCompiled(a);
    try std.testing.expect(shared.plan.?.code == null);
    try std.testing.expectEqual(.base, try outerOf(&shared, &shared.runtime, shared.plan.?.code));
    const rejected = shared.plan.?.refusal.?.validation;
    try std.testing.expectEqual(.projector, rejected.image);
    const projector = (try shared.runtime.helpers())[0].program();
    try std.testing.expectEqual(projector.roots.entry, rejected.at.function);
    try std.testing.expectEqual(projector.functions[rejected.at.function].entry, rejected.at.block);
    try std.testing.expectEqual(0, rejected.at.position);
    try std.testing.expectEqual(.guard, rejected.at.reason);
}

fn wideMain(runtime: *const trusted.Artifact) !trusted.Artifact {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var program = (try runtime.program()).program();
    const functions = try scratch.dupe(data.activation.Function, program.functions);
    program.functions = functions;
    const entry = &functions[@intCast(program.roots.entry)];
    const Id = data.program.Id;
    const inputs = try scratch.alloc(Id, kci.operands_max + 1);
    const previous = entry.inputs.len;
    @memcpy(inputs[0..previous], entry.inputs);
    const slots = try scratch.alloc(Id, entry.layout.slots.len + inputs.len - previous);
    @memcpy(slots[0..entry.layout.slots.len], entry.layout.slots);
    const unit = for (program.schemas, 0..) |schema, id| {
        if (schema == .unit) break id;
    } else return error.NoUnitSchema;
    @memset(slots[entry.layout.slots.len..], unit);
    for (inputs[previous..], entry.layout.slots.len..) |*slot, index| slot.* = index;
    entry.layout.slots = slots;
    entry.inputs = inputs;
    const source_image = data.program_image.Image.unhinted(program);
    const bytes = try scratch.alloc(u8, try data.program_image.encodedLength(source_image));
    const image = try data.program_image.encode(scratch, source_image, bytes);
    const main = try data.program_image.Admitted.decode(scratch, image);
    defer main.deinit();
    var bundle = try runtime.bundle();
    bundle.image = image;
    bundle.manifest.image = main.identity();
    const encoded = try artifact.encode(scratch, bundle);
    return trusted.Artifact.init(a, encoded, artifact.digest(encoded));
}

test "a 65-input main still needs the admitted main signature" {
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    var wide = try wideMain(&shared.runtime);
    defer wide.deinit();
    var selected = try core.Prepared.initWithRuntime(a, w6.image, &wide);
    defer selected.deinit();
    try selected.selectCompiled(a);
    try std.testing.expect(selected.plan.?.code == null);
    try std.testing.expectEqual(.base, try outerOf(&selected, &wide, selected.plan.?.code));
    const rejected = selected.plan.?.refusal.?.lowering;
    try std.testing.expectEqual(.main, rejected.image);
    try std.testing.expectEqual(error.InvalidCallingConvention, rejected.reason);
    const program = (try wide.program()).program();
    const entry = program.functions[@intCast(program.roots.entry)];
    try std.testing.expectEqual(entry.entry, rejected.block.?);
}

test "nested W6 begin and inspection of a poisoned compiled outer return InvalidState" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const outer = &pair.candidate.outer;
    try std.testing.expect(outer.* == .compiled);
    var open = try outer.begin();
    defer open.rollback();
    try std.testing.expectError(error.InvalidState, outer.begin());
    const session = &outer.compiled;
    session.poisoned = true;
    defer session.poisoned = false;
    const guest = try pair.candidate.guest.admitted();
    try std.testing.expectError(
        error.InvalidState,
        realization.inspect(a, outer, try driver.runtime(&pair.candidate), .{ .admitted = guest }),
    );
}

const bound = @import("guest.zig").Test;
const base_session = @import("../base/session.zig");
const w6_publications = 11;
const w6_guest_steps = 2320;

fn publishAll(owner: Resident) !usize {
    var publisher: w6.Publisher = .{ .allocator = a, .resident = owner };
    defer publisher.deinit();
    for (1..w6.publications_max + 1) |count| {
        _ = try publisher.publish(a);
        if (!publisher.finished) continue;
        try Resident.close(&publisher.resident);
        return count;
    }
    return error.Runaway;
}

test "base publications derive each prepared guest program once and decide its helper schema once" {
    var restored = try core.Prepared.initRealization(a, w6.image, .core);
    defer restored.deinit();
    const chain_image = try workloads.image(a, .scalar_chain);
    defer a.free(chain_image);
    var started = try core.Prepared.initRealization(a, chain_image, .core);
    defer started.deinit();
    try std.testing.expect(restored.selection() == .base and started.selection() == .base);
    const chain_arguments = try workloads.arguments(a, .scalar_chain, 0);
    defer a.free(chain_arguments);
    const encodes = bound.encodes;
    const derivations = realization.Test.derivations;
    const comparisons = realization.Test.comparisons;
    const chain = try Resident.start(a, &started, chain_arguments);
    try std.testing.expectEqual(1, try publishAll(chain));
    for (0..3) |_| try std.testing.expectEqual(
        w6_publications,
        try publishAll(try Resident.restore(a, &restored, w6.state)),
    );
    try std.testing.expectEqual(encodes + 2, bound.encodes);
    try std.testing.expectEqual(derivations, realization.Test.derivations);
    try std.testing.expectEqual(comparisons + 2, realization.Test.comparisons);
}

test "a forged base program parameter is refused at the next cut through the bound guest" {
    try refusesForgedBase(forgedKillRows);
    try refusesForgedBase(forgedPreparedStep);
    try refusesForgedBase(forgedEdgeKill);
    try refusesForgedBase(forgedCaptureRow);
    try refusesForgedBase(forgedWord);
    try refusesForgedBase(forgedOperandShape);
    try refusesForgedBase(forgedLayout);
}

fn refusesForgedBase(forge: *const fn (*const data.program_image.Admitted) anyerror![]u8) !void {
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    const owner = &pair.reference;
    const selected = try driver.runtime(owner);
    const forged = try forge(try owner.guest.admitted());
    defer a.free(forged);
    const arguments = try std.mem.concat(a, u8, &.{ forged, owner.initial });
    defer a.free(arguments);
    const replaced = try base_session.Session.start(
        a,
        selected.executable(),
        arguments,
        selected.bridge(),
    );
    var original = owner.outer.base;
    owner.outer.base = replaced;
    original.deinit();
    var pumped = try owner.pump(null);
    pumped.deinit();
    try std.testing.expect(owner.binding != null);
    const derivations = realization.Test.derivations;
    try std.testing.expectError(error.GuestIdentityMismatch, owner.checkpoint(a));
    try std.testing.expectEqual(derivations, realization.Test.derivations);
}

test "two guests alternating on one artifact cut against their own bound programs" {
    var w6_shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer w6_shared.deinit();
    const other_image = try workloads.image(a, .scalar_chain);
    defer a.free(other_image);
    var other_guest = try core.Prepared.Guest.init(a, other_image);
    defer other_guest.deinit();
    var other_shared = try core.Prepared.initWithGuestAndRuntime(
        a,
        &other_guest,
        &w6_shared.runtime,
    );
    defer other_shared.deinit();
    var left = try w6.Pair.init(a, &w6_shared);
    defer left.deinit();
    try left.pump();
    const arguments = try workloads.arguments(a, .scalar_chain, 0);
    defer a.free(arguments);
    var right = try driver.Driver.startOuter(
        a,
        &other_shared.guest,
        &other_shared.runtime,
        .{ .arguments = arguments },
        null,
    );
    defer right.deinit();
    var pumped = try right.pump(null);
    pumped.deinit();
    const derivations = realization.Test.derivations;
    for (0..2) |_| for ([2]*driver.Driver{ &left.reference, &right }) |owner| {
        const checkpoint = try owner.checkpoint(a);
        defer a.free(checkpoint);
        const crossed = if (owner == &right) &left.reference else &right;
        const foreign = try crossed.guest.admitted();
        try std.testing.expectError(error.GuestIdentityMismatch, cut(owner, foreign));
    };
    try std.testing.expectEqual(derivations + 4, realization.Test.derivations);
}

fn forgedPreparedStep(guest: *const data.program_image.Admitted) ![]u8 {
    const bytes = try projection.plannedBytes(a, guest);
    defer a.free(bytes);
    var record = try projection.decode(projection.PlannedProgram, a, bytes);
    defer record.deinit();
    for (record.value.prepared.steps) |block| for (block) |*step| {
        if (step.route == .generic) continue;
        @constCast(step).route = .generic;
        return projection.encode(projection.PlannedProgram, a, record.value);
    };
    return error.MissingPreparedStep;
}

const Planned = projection.Owned(projection.PlannedProgram);

fn planned(guest: *const data.program_image.Admitted) !Planned {
    const bytes = try projection.plannedBytes(a, guest);
    defer a.free(bytes);
    return projection.decode(projection.PlannedProgram, a, bytes);
}

fn forgedPrepared(
    guest: *const data.program_image.Admitted,
    comptime forge: fn (*projection.Prepared) bool,
) ![]u8 {
    var record = try planned(guest);
    defer record.deinit();
    if (!forge(&record.value.prepared)) return error.MissingPreparedRow;
    return projection.encode(projection.PlannedProgram, a, record.value);
}

fn flipFirst(rows: []const data.program.Id) bool {
    if (rows.len == 0) return false;
    @constCast(rows)[0] ^= 1;
    return true;
}

fn forgedEdgeKill(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.exits) |exit| for (exit.edges) |edge| {
                if (flipFirst(edge.kill)) return true;
            };
            return false;
        }
    }.forge);
}

fn forgedEdgeMove(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.exits) |exit| for (exit.edges) |*edge| {
                if (edge.moves.len == 0) continue;
                @constCast(edge).moves = edge.moves[1..];
                return true;
            };
            return false;
        }
    }.forge);
}

fn forgedCaptureRow(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.exits) |exit| if (flipFirst(exit.capture)) return true;
            return false;
        }
    }.forge);
}

fn forgedWord(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.steps) |block| for (block) |*step| {
                if (step.route != .word) continue;
                @constCast(step).word ^= 1;
                return true;
            };
            return false;
        }
    }.forge);
}

fn forgedOperandShape(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.steps) |block| for (block) |*step| {
                const operand = step.operand orelse continue;
                @constCast(step).operand = .{ .mask = operand.mask, .sign = operand.sign ^ 1 };
                return true;
            };
            return false;
        }
    }.forge);
}

fn forgedTargetShape(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.steps) |block| for (block) |*step| {
                if (step.operand == null) continue;
                @constCast(step).target.mask ^= 1;
                return true;
            };
            return false;
        }
    }.forge);
}

fn forgedLayout(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.layouts) |*layout| {
                if (layout.offsets.len < 2) continue;
                @constCast(layout.offsets)[1] +%= 1;
                return true;
            }
            return false;
        }
    }.forge);
}

fn forgedWidth(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.layouts) |*layout| {
                if (!layout.fixed) continue;
                @constCast(layout).width +%= 1;
                return true;
            }
            return false;
        }
    }.forge);
}

fn forgedEntryRow(guest: *const data.program_image.Admitted) ![]u8 {
    return forgedPrepared(guest, struct {
        fn forge(record: *projection.Prepared) bool {
            for (record.entries) |row| if (flipFirst(row)) return true;
            for (record.entries) |*row| {
                if (row.len != 0) continue;
                @constCast(row).* = &.{0};
                return true;
            }
            return false;
        }
    }.forge);
}

fn preparedUnits(
    arena: std.mem.Allocator,
    code: data.activation.Program,
    live: projection.Rows,
) !u64 {
    var units: u64 = code.blocks.len + code.functions.len;
    for (code.blocks, live) |block, positions| {
        units += block.instructions.len;
        for (block.instructions) |instruction| units += instruction.operands.len;
        if (positions.len == 0) continue;
        const before = positions[block.instructions.len].len;
        const written = if (block.terminator == .unpack_product)
            block.terminator.unpack_product.destinations.len
        else
            0;
        const targets = try projection.successors(arena, block.terminator);
        units += targets.len;
        for (targets) |edge| {
            const after = live[@intCast(edge.block)][0];
            units += 2 * edge.assignments.len + before + written + after.len;
            for (edge.assignments) |assignment|
                units -= @intFromBool(assignment.source == .returned);
        }
        if (!projection.captures(block.terminator)) continue;
        const next = targets[0];
        const after = live[@intCast(next.block)][0];
        units += next.assignments.len + after.len + before;
        for (after) |slot| units += @intFromBool(for (next.assignments) |assignment| {
            if (assignment.destination == slot) break false;
        } else true);
        for (next.assignments) |assignment| units += @intFromBool(assignment.source == .slot and
            std.mem.indexOfScalar(data.program.Id, after, assignment.destination) != null);
    }
    for (code.functions) |function| {
        const positions = live[@intCast(function.entry)];
        if (positions.len != 0) units += function.inputs.len + positions[0].len;
    }
    units += code.schemas.len;
    for (code.schemas) |schema| units += switch (schema) {
        .product => |fields| 2 * fields.len,
        .array => 1,
        else => 0,
    };
    return units;
}

test "prepared derivation spends one unit per element it reads" {
    const chain_image = try workloads.image(a, .scalar_chain);
    defer a.free(chain_image);
    for ([_][]const u8{ w6.image, chain_image }) |image| {
        const admitted = try data.program_image.Admitted.decode(a, image);
        defer admitted.deinit();
        var record = try planned(admitted);
        defer record.deinit();
        const code = admitted.program();
        const live = record.value.live;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const units = try preparedUnits(arena.allocator(), code, live);
        var work = units;
        const traits = admitted.traits();
        const derived = try projection.prepare(arena.allocator(), code, traits, live, &work);
        try std.testing.expectEqual(0, work);
        try std.testing.expect(data.record.equal(
            projection.Prepared,
            derived,
            record.value.prepared,
        ));
        work = units - 1;
        try std.testing.expectError(
            error.RelationLimit,
            projection.prepare(arena.allocator(), code, admitted.traits(), live, &work),
        );
    }
}

test "W6 on the compiled tier copies at most sixteen words per guest step" {
    var shared = try prepared();
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    var steps: u64 = 0;
    while (try pair.step()) {
        if (!pair.observed) steps += pair.candidate.last_cut.?.guest_work;
    }
    try std.testing.expectEqual(w6_guest_steps, steps);
    const statistics = pair.candidate.outer.compiled.executor.?.heap.statistics;
    try std.testing.expect(statistics.copied_words <= 16 * steps);
}

test "a cut whose activation was taken out of its control node fails admission" {
    const guest = try data.program_image.Admitted.decode(a, w6.image);
    defer guest.deinit();
    var decoded = try data.state_image.decodeGraph(a, w6.state);
    defer decoded.deinit();
    try data.state_admission.validateAdmitted(a, guest, decoded.state);
    const nodes = try a.dupe(data.process_state.Node, decoded.state.nodes);
    defer a.free(nodes);
    const taken = for (nodes) |*node| {
        if (node.record == .control and node.activation != null) break node;
    } else return error.MissingActivation;
    taken.activation = null;
    var state = decoded.state;
    state.nodes = nodes;
    try std.testing.expectError(
        error.NonCanonical,
        data.state_admission.validateAdmitted(a, guest, state),
    );
}
