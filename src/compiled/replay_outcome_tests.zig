// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const boundary = @import("../boundary/host.zig");
const attempts = @import("../semantic/certification.zig");
const projection = @import("../semantic/projection.zig");
const fuzz = @import("../direct/fuzz.zig");
const w6 = @import("w6.zig");
const fixtures = @import("certification_tests.zig");
const Host = w6.Public.Host;
const Certification = w6.Public.Diagnostics.Certification;
const Measured = Certification.Measured;
const a = std.testing.allocator;
const issuer = 7;
const unlimited = std.math.maxInt(u64);
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const deep = std.testing.expectEqualDeep;
const fuel_sets = [_][]const u64{ &.{1}, &.{ 8, 1, 65536 }, &.{unlimited} };

const Fixture = struct {
    host: *Host,
    prepared: boundary.Prepared,
    record: []u8,

    fn init() !Fixture {
        const capacity: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
        const host = try Certification.createHost(a, capacity, 2);
        errdefer host.destroy() catch @panic("outcome Host");
        try Certification.attach(host, issuer);
        const prepared = try host.prepare(a, w6.image, .core);
        errdefer host.releasePrepared(prepared) catch @panic("outcome preparation");
        const resident = try fixtures.restore(host, prepared);
        defer host.discardResident(resident) catch @panic("outcome resident");
        const key: Certification.Key = .{ .issuer = issuer, .sequence = 5 };
        try Certification.arm(host, resident, key);
        try host.beginAdvance(resident, .none, 1, null).result;
        try expect((try host.pump(resident, 3).result) == .suspended);
        try expect((try host.pump(resident, unlimited).result) == .cut);
        const destination: boundary.Destination = .{ .encoded = a };
        const published = try host.publish(resident, destination, .none, .{ .quantum = 0 }).result;
        defer a.free(published.outcome.encoded);
        const record = (try Certification.evidence(host, resident, a, key)).?;
        return .{ .host = host, .prepared = prepared, .record = record };
    }

    fn deinit(self: *Fixture) void {
        a.free(self.record);
        self.host.releasePrepared(self.prepared) catch @panic("outcome preparation");
        self.host.destroy() catch @panic("outcome Host");
    }

    fn once(
        self: *const Fixture,
        record: []const u8,
        measure: ?std.mem.Allocator,
    ) !Certification.Replayed {
        return Certification.replay(self.host, self.prepared, a, record, unlimited, measure);
    }
};

fn sameResult(expected: attempts.Result, actual: attempts.Result) bool {
    if (std.meta.activeTag(expected) != std.meta.activeTag(actual)) return false;
    return switch (expected) {
        .refused => |name| std.mem.eql(u8, name, actual.refused),
        .physical => false,
        .published => |value| std.meta.eql(value, actual.published),
        .begun => true,
        .pumped => |value| std.meta.eql(value, actual.pumped),
    };
}

fn sameStep(step: attempts.Step, measured: Measured) bool {
    return step.grant == measured.grant and step.work == measured.work and
        sameResult(step.result, measured.result);
}

pub fn expectAgreementRecords(host: *Host, prepared: boundary.Prepared, record: []const u8) !void {
    var replayed = try Certification.replay(host, prepared, a, record, unlimited, a);
    defer replayed.measurement.?.release(a);
    try expect(replayed.verdict.? == .agreement);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const measurement = replayed.measurement.?;
    var index: usize = 0;
    for (decoded.value.steps, 0..) |step, position| {
        if (step.result == .physical) continue;
        const measured = measurement.measured()[index];
        try equal(position, measured.step);
        try expect(sameStep(step, measured));
        index += 1;
    }
    try equal(index, measurement.count);
    try equal(decoded.value.steps.len, measurement.next);
    try deep(decoded.value.end, measurement.end);
    try deep(attempts.digest(record), measurement.binding.capture);
    try deep(decoded.value.key, measurement.binding.key);
}

fn target(field: attempts.Field) usize {
    return switch (field) {
        .result => 0,
        .work => 1,
        .event => 2,
        .outcome, .checkpoint, .trace, .guest_work => 3,
        .end => 4,
    };
}

fn flipped(value: ?attempts.Digest) attempts.Digest {
    var result = value orelse @as(attempts.Digest, @splat(0));
    result[0] ^= 1;
    return result;
}

fn tamper(value: *attempts.Record, steps: []attempts.Step, field: attempts.Field) void {
    if (field == .end) {
        value.end.?.checkpoint[0] ^= 1;
        return;
    }
    const step = &steps[target(field)];
    switch (field) {
        .result => step.result = .{ .refused = "Tampered" },
        .work => step.work += 1,
        .event => step.result.pumped.event[0] ^= 1,
        .outcome => step.result.published.outcome[0] ^= 1,
        .checkpoint => step.result.published.checkpoint = flipped(step.result.published.checkpoint),
        .trace => step.result.published.trace = flipped(step.result.published.trace),
        .guest_work => step.result.published.guest_work += 1,
        .end => unreachable,
    }
}

fn tampered(record: []const u8, field: attempts.Field) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const steps = try a.dupe(attempts.Step, decoded.value.steps);
    defer a.free(steps);
    var value = decoded.value;
    value.steps = steps;
    tamper(&value, steps, field);
    return projection.encode(attempts.Record, a, value);
}

fn expectMismatchRecords(fixture: *const Fixture, field: attempts.Field) !void {
    var honest = try attempts.read(a, fixture.record);
    defer honest.deinit();
    const captured = honest.value.steps;
    const bytes = try tampered(fixture.record, field);
    defer a.free(bytes);
    var changed = try attempts.read(a, bytes);
    defer changed.deinit();
    var replayed = try fixture.once(bytes, a);
    defer replayed.measurement.?.release(a);
    const index = target(field);
    try equal(field, replayed.verdict.?.mismatch.field);
    try equal(index, replayed.verdict.?.mismatch.step);
    const measurement = replayed.measurement.?;
    const measured = measurement.measured();
    try equal(@min(index + 1, captured.len), measured.len);
    try equal(measured.len, measurement.next);
    for (measured, captured[0..measured.len], 0..) |record, step, position| {
        try equal(position, record.step);
        try expect(sameStep(step, record));
    }
    try deep(attempts.digest(bytes), measurement.binding.capture);
    if (field == .end) {
        try deep(honest.value.end, measurement.end);
        try expect(!std.meta.eql(changed.value.end, measurement.end));
    } else {
        try equal(null, measurement.end);
        try expect(!sameStep(changed.value.steps[index], measured[index]));
    }
}

test "a mismatching step returns exactly the outcome Kosmos compared" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var honest = try attempts.read(a, fixture.record);
    defer honest.deinit();
    const steps = honest.value.steps;
    try equal(4, steps.len);
    try expect(steps[0].result == .begun and steps[1].result.pumped == .suspended);
    try expect(steps[2].result.pumped == .event and steps[3].result == .published);
    try expectAgreementRecords(fixture.host, fixture.prepared, fixture.record);
    for (std.enums.values(attempts.Field)) |field| try expectMismatchRecords(&fixture, field);
}

const Collected = struct {
    steps: std.ArrayList(Measured) = .empty,
    last: ?Certification.Advanced = null,

    fn deinit(self: *Collected) void {
        self.steps.deinit(a);
        self.* = undefined;
    }
};

fn persisted(
    fixture: *const Fixture,
    record: []const u8,
    job: Certification.Replay,
) !Certification.Replay {
    const saved = try Certification.saveReplay(fixture.host, job, a);
    defer a.free(saved);
    try Certification.abandonReplay(fixture.host, job);
    var settlement: fixtures.Settlement = .{ .cursor = attempts.digest(saved) };
    const authority = settlement.authority();
    return Certification.restoreReplay(fixture.host, fixture.prepared, a, record, saved, authority);
}

fn expectSliceRange(
    advanced: Certification.Advanced,
    start: u64,
    storage: []const Measured,
) !void {
    try expect(advanced.next >= start and advanced.measured <= storage.len);
    var previous: ?u64 = null;
    for (storage[0..advanced.measured]) |measured| {
        try expect(measured.step >= start and measured.step < advanced.next);
        if (previous) |earlier| try expect(measured.step > earlier);
        previous = measured.step;
    }
}

fn collect(
    fixture: *const Fixture,
    record: []const u8,
    fuels: []const u64,
    size: usize,
    persist: bool,
) !Collected {
    const storage = try a.alloc(Measured, size);
    defer a.free(storage);
    var collected: Collected = .{};
    errdefer collected.deinit();
    var job: ?Certification.Replay = try Certification.openReplay(
        fixture.host,
        fixture.prepared,
        a,
        record,
    );
    defer if (job) |live| fixtures.discardReplay(fixture.host, live);
    var next: u64 = 0;
    for (0..4096) |round| {
        const position = try Certification.replayPosition(fixture.host, job.?);
        try equal(next, position.next);
        const fuel = fuels[round % fuels.len];
        const advanced = try Certification.advanceReplay(fixture.host, job.?, fuel, storage);
        try deep(attempts.digest(record), advanced.binding.capture);
        try expectSliceRange(advanced, position.next, storage);
        try collected.steps.appendSlice(a, storage[0..advanced.measured]);
        next = advanced.next;
        if (advanced.verdict != null) {
            try std.testing.expectError(
                error.InvalidState,
                Certification.replayPosition(fixture.host, job.?),
            );
            collected.last = advanced;
            return collected;
        }
        if (persist) {
            const live = job.?;
            job = null;
            job = try persisted(fixture, record, live);
        }
    }
    return error.ReplayStalled;
}

fn expectSlicedEqualsOnce(fixture: *const Fixture, record: []const u8) !void {
    var replayed = try fixture.once(record, a);
    defer replayed.measurement.?.release(a);
    const measurement = replayed.measurement.?;
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    for (1..decoded.value.steps.len + 2) |size| {
        for (fuel_sets ++ [_][]const u64{&.{1}}, 0..) |fuels, choice| {
            var collected = try collect(fixture, record, fuels, size, choice == fuel_sets.len);
            defer collected.deinit();
            const last = collected.last.?;
            try deep(replayed.verdict, last.verdict);
            try equal(replayed.work, last.work);
            try deep(measurement.binding, last.binding);
            try deep(measurement.end, last.end);
            try equal(measurement.next, last.next);
            try deep(measurement.measured(), collected.steps.items);
        }
    }
}

test "one-shot outcomes equal every slicing, storage size and durable cursor" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try expectSlicedEqualsOnce(&fixture, fixture.record);
    for (std.enums.values(attempts.Field)) |field| {
        const bytes = try tampered(fixture.record, field);
        defer a.free(bytes);
        try expectSlicedEqualsOnce(&fixture, bytes);
    }
}

fn expectUnchangedSlicing(
    fixture: *const Fixture,
    record: []const u8,
    fuels: []const u64,
    persist: bool,
) !void {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const storage = try a.alloc(Measured, decoded.value.steps.len);
    defer a.free(storage);
    var jobs: [2]?Certification.Replay = @splat(null);
    defer for (jobs) |job| if (job) |live| fixtures.discardReplay(fixture.host, live);
    for (&jobs) |*job| job.* = try Certification.openReplay(
        fixture.host,
        fixture.prepared,
        a,
        record,
    );
    for (0..4096) |round| {
        const fuel = fuels[round % fuels.len];
        const position = try Certification.replayPosition(fixture.host, jobs[1].?);
        const room = storage[0 .. position.steps - position.next];
        const plain = try Certification.advanceReplay(fixture.host, jobs[0].?, fuel, null);
        const measured = try Certification.advanceReplay(fixture.host, jobs[1].?, fuel, room);
        try deep(plain.verdict, measured.verdict);
        try equal(plain.work, measured.work);
        try equal(plain.slice_work, measured.slice_work);
        try equal(plain.next, measured.next);
        try equal(0, plain.measured);
        if (plain.verdict != null) return;
        if (!persist) continue;
        const left = try Certification.saveReplay(fixture.host, jobs[0].?, a);
        defer a.free(left);
        const right = try Certification.saveReplay(fixture.host, jobs[1].?, a);
        defer a.free(right);
        try std.testing.expectEqualSlices(u8, left, right);
    }
    return error.ReplayStalled;
}

test "room for every remaining step leaves verdict, work, slicing and cursor unchanged" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for (fuel_sets) |fuels| for ([_]bool{ false, true }) |persist|
        try expectUnchangedSlicing(&fixture, fixture.record, fuels, persist);
}

fn relocatingCounter() std.testing.FailingAllocator {
    return .init(a, .{ .resize_fail_index = 0 });
}

fn counted(fixture: *const Fixture, storage: ?[]Measured) !usize {
    var counting = relocatingCounter();
    const job = try Certification.openReplay(
        fixture.host,
        fixture.prepared,
        counting.allocator(),
        fixture.record,
    );
    defer fixtures.discardReplay(fixture.host, job);
    const opened = counting.alloc_index;
    const advanced = try Certification.advanceReplay(fixture.host, job, unlimited, storage);
    try expect(advanced.verdict.? == .agreement);
    return counting.alloc_index - opened;
}

fn replayRequests(fixture: *const Fixture, measured: bool) !usize {
    var job = relocatingCounter();
    var output = relocatingCounter();
    var replayed = try Certification.replay(
        fixture.host,
        fixture.prepared,
        job.allocator(),
        fixture.record,
        unlimited,
        if (measured) output.allocator() else null,
    );
    try equal(measured, replayed.measurement != null);
    if (replayed.measurement) |*measurement| measurement.release(output.allocator());
    try equal(@intFromBool(measured), output.alloc_index);
    try equal(@intFromBool(measured), output.deallocations);
    return job.alloc_index;
}

test "measurement adds no allocation per replayed step" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var storage: [4]Measured = undefined;
    try equal(try counted(&fixture, null), try counted(&fixture, &storage));
    _ = try fixture.once(fixture.record, null);
    const plain = try replayRequests(&fixture, false);
    const placement_stride_bytes = 389;
    for (1..17) |shift| {
        const placement = try a.alloc(u8, shift * placement_stride_bytes);
        defer a.free(placement);
        try equal(plain, try replayRequests(&fixture, false));
        try equal(plain, try replayRequests(&fixture, true));
    }
}

fn refusedRecord(fixture: *const Fixture) ![]u8 {
    const resident = try fixtures.restore(fixture.host, fixture.prepared);
    defer fixture.host.discardResident(resident) catch @panic("refused resident");
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 9 };
    try Certification.arm(fixture.host, resident, key);
    const destination: boundary.Destination = .{ .encoded = a };
    const refused = fixture.host.publish(resident, destination, .resume_yield, .{ .quantum = 1 });
    try expect(std.meta.isError(refused.result));
    return (try Certification.evidence(fixture.host, resident, a, key)).?;
}

test "outcomes stay bound to their capture and step, and stale or foreign handles refuse" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const other = try fixtures.flipEnd(fixture.record);
    defer a.free(other);
    var storage: [2][4]Measured = undefined;
    const records = [2][]const u8{ fixture.record, other };
    var jobs: [2]Certification.Replay = undefined;
    for (&jobs, records) |*job, record| job.* = try Certification.openReplay(
        fixture.host,
        fixture.prepared,
        a,
        record,
    );
    const foreign = try Host.create(a, .{ .prepared = 0, .resident = 0, .runtime = 0 });
    defer foreign.destroy() catch @panic("foreign Host");
    const stolen = Certification.advanceReplay(foreign, jobs[0], unlimited, &storage[0]);
    try std.testing.expectError(error.InvalidHandle, stolen);
    try std.testing.expectError(
        error.InvalidHandle,
        Certification.replayPosition(foreign, jobs[0]),
    );
    for (jobs, records, &storage) |job, record, *room| {
        const advanced = try Certification.advanceReplay(fixture.host, job, 1, room);
        try deep(attempts.digest(record), advanced.binding.capture);
        try deep(Certification.Key{ .issuer = issuer, .sequence = 5 }, advanced.binding.key);
    }
    const finished = try Certification.advanceReplay(fixture.host, jobs[0], unlimited, &storage[0]);
    try expect(finished.verdict.? == .agreement);
    try std.testing.expectError(
        error.InvalidState,
        Certification.replayPosition(fixture.host, jobs[0]),
    );
    const again = Certification.advanceReplay(fixture.host, jobs[0], 1, &storage[0]);
    try std.testing.expectError(error.InvalidState, again);
    for (jobs) |job| try Certification.abandonReplay(fixture.host, job);
    try std.testing.expectError(
        error.InvalidHandle,
        Certification.replayPosition(fixture.host, jobs[1]),
    );
    const stale = Certification.advanceReplay(fixture.host, jobs[1], 1, &storage[1]);
    try std.testing.expectError(error.InvalidHandle, stale);
}

test "refusal names outlive the replay that measured them" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const record = try refusedRecord(&fixture);
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const name = decoded.value.steps[0].result.refused;
    var storage: [1]Measured = undefined;
    const job = try Certification.openReplay(fixture.host, fixture.prepared, a, record);
    const advanced = try Certification.advanceReplay(fixture.host, job, unlimited, &storage);
    try expect(advanced.verdict.? == .agreement and advanced.measured == 1);
    try Certification.abandonReplay(fixture.host, job);
    try std.testing.expectEqualStrings(name, storage[0].result.refused);
    var replayed = try fixture.once(record, a);
    defer replayed.measurement.?.release(a);
    try std.testing.expectEqualStrings(name, replayed.measurement.?.measured()[0].result.refused);
}

const Kinds = std.EnumSet(attempts.Kind);

fn expectKind(
    host: *Host,
    prepared: boundary.Prepared,
    record: []const u8,
    encoded: []const u8,
) !attempts.Kind {
    var replayed = try Certification.replay(host, prepared, a, record, unlimited, a);
    defer replayed.measurement.?.release(a);
    try expect(replayed.verdict.? == .agreement);
    const measured = replayed.measurement.?.measured();
    const last = measured[measured.len - 1];
    var decoded = try protocol.decode(protocol.Outcome, a, encoded);
    defer decoded.deinit();
    try equal(std.meta.activeTag(decoded.value), last.kind.?);
    try deep(attempts.digest(encoded), last.result.published.outcome);
    for (measured[0 .. measured.len - 1]) |earlier| try equal(
        earlier.kind == null,
        earlier.result != .published,
    );
    return last.kind.?;
}

fn publishKind(
    host: *Host,
    prepared: boundary.Prepared,
    resident: boundary.Resident,
    sequence: u64,
    control: protocol.Control,
    quantum: u64,
) !struct { kind: attempts.Kind, encoded: []u8 } {
    const key: Certification.Key = .{ .issuer = issuer, .sequence = sequence };
    try Certification.arm(host, resident, key);
    const published = try host.publish(
        resident,
        .{ .encoded = a },
        control,
        .{ .quantum = quantum },
    ).result;
    errdefer a.free(published.outcome.encoded);
    const record = (try Certification.evidence(host, resident, a, key)).?;
    defer a.free(record);
    const kind = try expectKind(host, prepared, record, published.outcome.encoded);
    return .{ .kind = kind, .encoded = published.outcome.encoded };
}

fn w6Kinds(seen: *Kinds) !void {
    const capacity: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
    const host = try Certification.createHost(a, capacity, 1);
    defer host.destroy() catch @panic("kind Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("kind preparation");
    for ([_]bool{ false, true }) |cancel| {
        const resident = try fixtures.restore(host, prepared);
        defer host.discardResident(resident) catch @panic("kind resident");
        var driven: fixtures.Driven = .{};
        defer driven.deinit();
        for (1..64) |sequence| {
            const stop: protocol.Control = .{ .cancel = .{ .text = "stop" } };
            const control: protocol.Control = if (cancel) stop else driven.control;
            const result = try publishKind(host, prepared, resident, sequence, control, w6.quantum);
            defer a.free(result.encoded);
            seen.insert(result.kind);
            try driven.next(result.encoded);
            if (driven.finished) break;
        } else return error.Unfinished;
    }
}

fn generatedKinds(seen: *Kinds) !void {
    const capacity: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
    const host = try Certification.createHost(a, capacity, 1);
    defer host.destroy() catch @panic("generated Host");
    try Certification.attach(host, issuer);
    for (1..257) |seed| {
        if (seen.contains(.yielded) and seen.contains(.failed)) return;
        var program = try fuzz.generate(a, seed);
        defer program.deinit(a);
        const prepared = try host.prepare(a, program.image, .core);
        defer host.releasePrepared(prepared) catch @panic("generated preparation");
        const resident = host.start(prepared, a, program.arguments, null).result catch continue;
        defer host.discardResident(resident) catch @panic("generated resident");
        var control: protocol.Control = .none;
        for (1..256) |sequence| {
            const result = try publishKind(host, prepared, resident, sequence, control, 64);
            defer a.free(result.encoded);
            seen.insert(result.kind);
            control = switch (result.kind) {
                .progressed => .none,
                .yielded => .resume_yield,
                .requested => .{ .cancel = .{ .text = "stop" } },
                .completed, .failed, .cancelled, .needs_capacity => break,
            };
        }
    }
}

test "replay returns each reachable outcome kind as the tag of the compared bytes" {
    var seen: Kinds = .empty;
    try w6Kinds(&seen);
    try generatedKinds(&seen);
    var reachable: Kinds = .full;
    reachable.remove(.needs_capacity);
    try std.testing.expect(seen.eql(reachable));
    const required: protocol.Outcome = .{ .needs_capacity = .{
        .arena = .output,
        .output = .{ .bytes = 4, .provenance = .exact },
    } };
    const bytes = try protocol.encodeOwned(protocol.Outcome, a, required);
    defer a.free(bytes);
    try equal(.needs_capacity, try attempts.outcomeKind(bytes));
    try std.testing.expectError(
        error.InvalidState,
        attempts.outcomeKind(bytes[0..data.wire.header_length]),
    );
}
