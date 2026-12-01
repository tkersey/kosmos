// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const boundary = @import("../boundary/host.zig");
const attempts = @import("../semantic/certification.zig");
const projection = @import("../semantic/projection.zig");
const w6 = @import("w6.zig");
const guest = @import("guest.zig");
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const Certification = Diagnostics.Certification;
const a = std.testing.allocator;
const issuer = 7;

fn restore(host: *Host, prepared: boundary.Prepared) !boundary.Resident {
    return host.restore(prepared, a, w6.state, boundary.packaged_root, null).result;
}

const Driven = struct {
    control: protocol.Control = .none,
    reply: ?[]u8 = null,
    finished: bool = false,
    replied: usize = 0,
    requested: bool = false,

    fn deinit(self: *Driven) void {
        if (self.reply) |bytes| a.free(bytes);
        self.* = undefined;
    }

    fn next(self: *Driven, encoded: []const u8) !void {
        var decoded = try protocol.decode(protocol.Outcome, a, encoded);
        defer decoded.deinit();
        if (self.reply) |bytes| a.free(bytes);
        self.reply = null;
        self.requested = decoded.value == .requested;
        self.control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| control: {
                if (self.replied >= w6.replies.len) return error.MissingReply;
                var request = try protocol.decode(protocol.Request, a, pending.request);
                defer request.deinit();
                const reply = try a.dupe(u8, w6.replies[self.replied]);
                @memcpy(reply[20..52], &request.value.request_identity);
                self.replied += 1;
                self.reply = reply;
                break :control .{ .reply = reply };
            },
            else => finished: {
                self.finished = true;
                break :finished .none;
            },
        };
    }
};

fn publishArmed(
    host: *Host,
    resident: boundary.Resident,
    driven: *Driven,
    key: Certification.Key,
) ![]u8 {
    try Certification.arm(host, resident, key);
    const published = try host.publish(resident, .{ .encoded = a }, driven.control, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    try driven.next(published.outcome.encoded);
    return (try Certification.evidence(host, resident, a, key)) orelse error.MissingEvidence;
}

fn verdictOf(host: *Host, prepared: boundary.Prepared, record: []const u8) !Certification.Verdict {
    const replayed = try Certification.replay(host, prepared, a, record, std.math.maxInt(u64));
    return replayed.verdict orelse error.Suspended;
}

fn mutated(record: []const u8, comptime change: fn (*attempts.Step) void) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const steps = try a.dupe(attempts.Step, decoded.value.steps);
    defer a.free(steps);
    change(&steps[0]);
    var value = decoded.value;
    value.steps = steps;
    return projection.encode(attempts.Record, a, value);
}

fn flipOutcome(step: *attempts.Step) void {
    const outcome = &step.result.published.outcome;
    outcome[outcome.len - 1] ^= 1;
}

fn chargeOne(step: *attempts.Step) void {
    step.work += 1;
}

fn flipEnd(record: []const u8) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    value.end.?.checkpoint[0] ^= 1;
    return projection.encode(attempts.Record, a, value);
}

fn endCapturePublication(capture_allocation: ?usize, exhaust: bool) !usize {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("capture Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("capture preparation");
    var meter: @import("fuzz.zig").Meter = .{ .parent = a, .exhaust = exhaust };
    const resident = try host.restore(
        prepared,
        meter.allocator(),
        w6.state,
        boundary.packaged_root,
        null,
    ).result;
    defer host.discardResident(resident) catch @panic("capture resident");
    var driven: Driven = .{};
    defer driven.deinit();
    const start = meter.requests;
    if (capture_allocation) |offset| meter.fail_at = start + offset;
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    const bytes = try publishArmed(host, resident, &driven, key);
    defer a.free(bytes);
    var record = try attempts.read(a, bytes);
    defer record.deinit();
    try std.testing.expect(record.value.start != null and record.value.steps.len == 1);
    try std.testing.expect(record.value.steps[0].result == .published and !record.value.open);
    const verdict = try verdictOf(host, prepared, bytes);
    if (capture_allocation != null) {
        try std.testing.expectEqual(1, meter.failures);
        try std.testing.expectEqual(null, record.value.end);
        const tag = std.meta.activeTag(verdict);
        try std.testing.expectEqual(std.meta.Tag(Certification.Verdict).incomplete, tag);
        try std.testing.expectEqual(attempts.Reason.capture, verdict.incomplete.reason);
        try std.testing.expectError(error.InvalidState, Certification.fence(host, verdict));
    } else {
        try std.testing.expect(record.value.end != null and verdict == .agreement);
    }
    return meter.requests - start;
}

test "an allocation failure capturing the publication end cannot earn agreement" {
    const allocations = try endCapturePublication(null, false);
    const capture_allocation = allocations - 3;
    _ = try endCapturePublication(capture_allocation, false);
    _ = try endCapturePublication(capture_allocation, true);
}

test "rewritten execution waits for an attached publication owner" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("owner test Host");
    const decodes = guest.Test.decodes;
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("owner test preparation");
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    const unowned = try restore(host, prepared);
    defer host.discardResident(unowned) catch @panic("unowned resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, unowned)).executor);
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    try std.testing.expectEqual(null, try Certification.planned(host, prepared));
    try std.testing.expectEqual(decodes, guest.Test.decodes);
    try std.testing.expectError(error.InvalidState, Certification.arm(host, unowned, .{
        .issuer = issuer,
        .sequence = 1,
    }));
    try Certification.attach(host, issuer);
    try std.testing.expectError(error.InvalidState, Certification.attach(host, issuer + 1));
    const owned = try restore(host, prepared);
    defer host.discardResident(owned) catch @panic("owned resident");
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, owned)).executor);
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .compiled);
    try std.testing.expect(guest.Test.decodes > decodes);
    try Certification.detach(host);
    const published = try host.publish(owned, .{ .encoded = a }, .none, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    const physical = try Diagnostics.physical(host, owned);
    try std.testing.expectEqual(.base, physical.executor);
    try std.testing.expectEqual(1, physical.deopts.retired);
}

test "a fenced pair prepares and restores on base without compiling" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("fenced Host");
    try Certification.attach(host, issuer);
    const packaged = @import("packaged_runtime").bytes;
    try Certification.importFence(host, .{
        .artifact = @import("../semantic/artifact.zig").digest(packaged),
        .compiler = @import("identity.zig").digest(),
        .code = @splat(0),
    });
    const decodes = guest.Test.decodes;
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("fenced preparation");
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("fenced resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, resident)).executor);
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    try std.testing.expectEqual(null, try Certification.planned(host, prepared));
    try std.testing.expectEqual(decodes, guest.Test.decodes);
}

test "every W6 publication on T agrees with its own base replay from the live start" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("agreement Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("agreement preparation");
    const pair = (try Certification.planned(host, prepared)).?;
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("agreement resident");
    var driven: Driven = .{};
    defer driven.deinit();
    var compiled: u64 = 0;
    var publications: u64 = 0;
    while (!driven.finished) : (publications += 1) {
        if (publications == w6.publications_max) return error.TooManyPublications;
        const record = try publishArmed(host, resident, &driven, .{
            .issuer = issuer,
            .sequence = publications + 1,
        });
        defer a.free(record);
        const verdict = try verdictOf(host, prepared, record);
        try std.testing.expect(verdict == .agreement);
        try std.testing.expect(std.meta.eql(pair, verdict.agreement.pair.?));
        compiled += verdict.agreement.compiled;
    }
    try std.testing.expectEqual(11, publications);
    try std.testing.expect(compiled != 0);
    try std.testing.expectEqual(3, driven.replied);
    try std.testing.expect(!try Certification.fenced(host, pair));
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, resident)).executor);
}

test "a matched-start difference fences the pair without intercepting a committed request" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("fence Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("fence preparation");
    const pair = (try Certification.planned(host, prepared)).?;
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("fence resident");
    var driven: Driven = .{};
    defer driven.deinit();
    var sequence: u64 = 1;
    var record = try publishArmed(host, resident, &driven, .{ .issuer = issuer, .sequence = 1 });
    while (!driven.requested) {
        a.free(record);
        sequence += 1;
        record = try publishArmed(host, resident, &driven, .{
            .issuer = issuer,
            .sequence = sequence,
        });
    }
    defer a.free(record);
    const charged = try mutated(record, chargeOne);
    defer a.free(charged);
    const work = try verdictOf(host, prepared, charged);
    try std.testing.expectEqual(attempts.Field.work, work.mismatch.field);
    const ended = try flipEnd(record);
    defer a.free(ended);
    const final = try verdictOf(host, prepared, ended);
    try std.testing.expectEqual(attempts.Field.end, final.mismatch.field);
    try std.testing.expectEqual(1, final.mismatch.step);
    const altered = try mutated(record, flipOutcome);
    defer a.free(altered);
    const verdict = try verdictOf(host, prepared, altered);
    try std.testing.expectEqual(attempts.Field.outcome, verdict.mismatch.field);
    try std.testing.expectEqual(0, verdict.mismatch.step);
    try std.testing.expect(std.meta.eql(pair, verdict.mismatch.pair));
    try std.testing.expect(!try Certification.fenced(host, pair));
    var foreign = verdict;
    foreign.mismatch.key.issuer = issuer + 1;
    try std.testing.expectError(error.InvalidState, Certification.fence(host, foreign));
    try Certification.fence(host, verdict);
    try std.testing.expect(try Certification.fenced(host, pair));
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, resident)).executor);
    const answered = try host.publish(resident, .{ .encoded = a }, driven.control, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(answered.outcome.encoded);
    const physical = try Diagnostics.physical(host, resident);
    try std.testing.expectEqual(.base, physical.executor);
    try std.testing.expectEqual(1, physical.deopts.retired);
    const later = try restore(host, prepared);
    defer host.discardResident(later) catch @panic("fenced resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, later)).executor);
}

test "a two-phase turn certifies as one attempt and an open turn yields no verdict" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("turn Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("turn preparation");
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("turn resident");
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    try Certification.arm(host, resident, key);
    try host.beginAdvance(resident, .none, w6.quantum, null).result;
    const open = (try Certification.evidence(host, resident, a, key)).?;
    defer a.free(open);
    const pending = try verdictOf(host, prepared, open);
    try std.testing.expectEqual(attempts.Reason.open, pending.incomplete.reason);
    try std.testing.expectError(error.InvalidState, Certification.fence(host, pending));
    try Certification.adopt(host, resident, open);
    var progress: boundary.Pump = .suspended;
    var pumps: usize = 0;
    while (progress == .suspended) : (pumps += 1) {
        if (pumps == w6.exchanges_max) return error.TooManyPumps;
        progress = try host.pump(resident, 1 << 32).result;
    }
    try std.testing.expect(progress == .cut);
    const finished = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 0,
    }).result;
    defer a.free(finished.outcome.encoded);
    const record = (try Certification.evidence(host, resident, a, key)).?;
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    try std.testing.expect(!decoded.value.open and decoded.value.steps.len == pumps + 2);
    const verdict = try verdictOf(host, prepared, record);
    try std.testing.expect(verdict == .agreement);
    try std.testing.expect(verdict.agreement.compiled != 0);
    try std.testing.expectEqual(null, try Certification.evidence(host, resident, a, key));
}

test "an attempt without its live start or with a lost step never certifies" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("incomplete Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("incomplete preparation");
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("incomplete resident");
    var driven: Driven = .{};
    defer driven.deinit();
    const record = try publishArmed(host, resident, &driven, .{ .issuer = issuer, .sequence = 1 });
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    value.end = null;
    const endless = try projection.encode(attempts.Record, a, value);
    defer a.free(endless);
    try std.testing.expectError(error.InvalidCapsule, attempts.read(a, endless));
    value.end = decoded.value.end;
    value.start = null;
    const startless = try projection.encode(attempts.Record, a, value);
    defer a.free(startless);
    const missing = try verdictOf(host, prepared, startless);
    try std.testing.expectEqual(attempts.Reason.start, missing.incomplete.reason);
    value.start = decoded.value.start;
    value.lost = true;
    const lost = try projection.encode(attempts.Record, a, value);
    defer a.free(lost);
    const dropped = try verdictOf(host, prepared, lost);
    try std.testing.expectEqual(attempts.Reason.capture, dropped.incomplete.reason);
    value.lost = false;
    value.key.issuer = 0;
    const anonymous = try projection.encode(attempts.Record, a, value);
    defer a.free(anonymous);
    const refused = Certification.replay(host, prepared, a, anonymous, std.math.maxInt(u64));
    try std.testing.expectError(error.InvalidInput, refused);
    const partial = try Certification.replay(host, prepared, a, record, 0);
    try std.testing.expectEqual(null, partial.verdict);
    try std.testing.expectEqual(null, try Certification.evidence(host, resident, a, .{
        .issuer = issuer,
        .sequence = 2,
    }));
}

const Settlement = struct {
    cursor: [32]u8,

    fn authority(self: *Settlement) Certification.ReplayAuthority {
        return .{ .context = self, .verify = verify };
    }

    fn verify(context: *anyopaque, supplied: [32]u8) error{UnauthorizedCapsule}!void {
        const self: *Settlement = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, &self.cursor, &supplied)) return error.UnauthorizedCapsule;
    }
};

fn discardReplay(host: *Host, job: Certification.Replay) void {
    Certification.abandonReplay(host, job) catch @panic("live replay");
}

fn sliced(
    host: *Host,
    prepared: boundary.Prepared,
    record: []const u8,
    fuels: []const u64,
    persist: bool,
) !Certification.Replayed {
    var job: ?Certification.Replay = try Certification.openReplay(host, prepared, a, record);
    defer if (job) |live| discardReplay(host, live);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var previous: u64 = 0;
    const rounds = try std.math.mul(usize, decoded.value.steps.len + 1, @bitSizeOf(u64) + 1);
    for (0..rounds) |round| {
        const fuel = fuels[round % fuels.len];
        const bound = @max(fuel, try Certification.nextReplayWork(host, job.?));
        const advanced = try Certification.advanceReplay(host, job.?, fuel);
        try std.testing.expect(advanced.work >= previous);
        try std.testing.expect(advanced.slice_work <= bound);
        if (advanced.verdict != null) {
            const again = Certification.advanceReplay(host, job.?, fuel);
            try std.testing.expectError(error.InvalidState, again);
            return .{ .verdict = advanced.verdict, .work = advanced.work };
        }
        previous = advanced.work;
        if (persist) {
            const saved = try Certification.saveReplay(host, job.?, a);
            defer a.free(saved);
            try Certification.abandonReplay(host, job.?);
            job = null;
            var settlement: Settlement = .{ .cursor = attempts.digest(saved) };
            const authority = settlement.authority();
            job = try Certification.restoreReplay(host, prepared, a, record, saved, authority);
        }
    }
    return error.ReplayStalled;
}

fn expectSlices(
    host: *Host,
    prepared: boundary.Prepared,
    bytes: []const u8,
) !Certification.Verdict {
    const full = try Certification.replay(host, prepared, a, bytes, std.math.maxInt(u64));
    for ([_][]const u64{ &.{1}, &.{ 8, 1, 65536 }, &.{std.math.maxInt(u64)} }) |fuels| {
        const observed = try sliced(host, prepared, bytes, fuels, false);
        try std.testing.expectEqualDeep(full, observed);
    }
    const restored = try sliced(host, prepared, bytes, &.{1}, true);
    try std.testing.expectEqualDeep(full, restored);
    return full.verdict orelse error.ReplayStalled;
}

fn expectIncompleteSlices(
    host: *Host,
    prepared: boundary.Prepared,
    record: attempts.Record,
    reason: attempts.Reason,
) !void {
    var value = record;
    switch (reason) {
        .open => {
            value.open = true;
            value.end = null;
        },
        .start => value.start = null,
        .capture => value.lost = true,
        .restore => value.start = "invalid outer",
        .origin => value.pair.?.artifact[0] ^= 1,
    }
    const bytes = try projection.encode(attempts.Record, a, value);
    defer a.free(bytes);
    const verdict = try expectSlices(host, prepared, bytes);
    try std.testing.expectEqual(reason, verdict.incomplete.reason);
}

fn expectUnderstatedPump(
    host: *Host,
    prepared: boundary.Prepared,
    value: attempts.Record,
) !void {
    const steps = try a.dupe(attempts.Step, value.steps);
    defer a.free(steps);
    try std.testing.expect(steps[1].input == .pump and steps[1].work > 1);
    steps[1].work = 0;
    var wrong = value;
    wrong.steps = steps;
    const bytes = try projection.encode(attempts.Record, a, wrong);
    defer a.free(bytes);
    const mismatch = try expectSlices(host, prepared, bytes);
    try std.testing.expectEqual(1, mismatch.mismatch.step);
    try std.testing.expectEqual(attempts.Field.work, mismatch.mismatch.field);
    steps[1].work = value.steps[1].work - 1;
    steps[1].result = .{ .pumped = .{ .event = @splat(0) } };
    const simultaneous = try projection.encode(attempts.Record, a, wrong);
    defer a.free(simultaneous);
    const event = try expectSlices(host, prepared, simultaneous);
    try std.testing.expectEqual(1, event.mismatch.step);
    try std.testing.expectEqual(attempts.Field.event, event.mismatch.field);
    @memcpy(steps, value.steps);
    try std.testing.expect(steps[2].input == .pump and steps[2].work > 8);
    steps[2].work = 1;
    const long = try projection.encode(attempts.Record, a, wrong);
    defer a.free(long);
    const late = try expectSlices(host, prepared, long);
    try std.testing.expectEqual(2, late.mismatch.step);
    try std.testing.expectEqual(attempts.Field.work, late.mismatch.field);
}

fn expectFailedReplay(host: *Host, prepared: boundary.Prepared, record: []const u8) !void {
    var failing = std.testing.FailingAllocator.init(a, .{});
    const job = try Certification.openReplay(host, prepared, failing.allocator(), record);
    defer discardReplay(host, job);
    failing.fail_index = failing.alloc_index;
    const failed = Certification.advanceReplay(host, job, std.math.maxInt(u64));
    try std.testing.expectError(error.OutOfMemory, failed);
    try std.testing.expectError(error.InvalidState, Certification.nextReplayWork(host, job));
    try std.testing.expectError(error.InvalidState, Certification.advanceReplay(host, job, 1));
    try std.testing.expectError(error.InvalidState, Certification.saveReplay(host, job, a));
}

fn expectReplayCustody(host: *Host, prepared: boundary.Prepared, record: []const u8) !void {
    const other = try Host.create(a, .{ .prepared = 0, .resident = 0, .runtime = 0 });
    defer other.destroy() catch @panic("foreign Host");
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const failed = Certification.openReplay(host, prepared, exhausted.allocator(), record);
    try std.testing.expectError(error.OutOfMemory, failed);
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).replay);
    const job = try Certification.openReplay(host, prepared, a, record);
    const foreign = Certification.advanceReplay(other, job, 1);
    try std.testing.expectError(error.InvalidHandle, foreign);
    const full = Certification.openReplay(host, prepared, a, record);
    try std.testing.expectError(error.RegistryFull, full);
    const paused = try Certification.advanceReplay(host, job, 1);
    try std.testing.expectEqual(null, paused.verdict);
    var output = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const unsaved = Certification.saveReplay(host, job, output.allocator());
    try std.testing.expectError(error.OutOfMemory, unsaved);
    const saved = try Certification.saveReplay(host, job, a);
    defer a.free(saved);
    try Certification.abandonReplay(host, job);
    try std.testing.expectError(error.InvalidHandle, Certification.abandonReplay(host, job));
    try std.testing.expectEqual(0, (try Diagnostics.census(host)).replay);
    const copy = try a.dupe(u8, saved);
    defer a.free(copy);
    copy[copy.len / 2] ^= 1;
    var settlement: Settlement = .{ .cursor = attempts.digest(saved) };
    try std.testing.expect(!std.mem.eql(u8, &settlement.cursor, &attempts.digest(copy)));
    const authority = settlement.authority();
    const changed = Certification.restoreReplay(host, prepared, a, record, copy, authority);
    try std.testing.expectError(error.UnauthorizedCapsule, changed);
    const alien = try flipEnd(record);
    defer a.free(alien);
    const misbound = Certification.restoreReplay(host, prepared, a, alien, saved, authority);
    try std.testing.expectError(error.InvalidInput, misbound);
    const successor = try Certification.restoreReplay(host, prepared, a, record, saved, authority);
    defer discardReplay(host, successor);
    try std.testing.expectError(error.InvalidHandle, Certification.advanceReplay(host, job, 1));
}

test "every slicing and durable cursor preserves the complete certification result and work" {
    const capacity: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
    const host = try Certification.createHost(a, capacity, 1);
    defer host.destroy() catch @panic("slice Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("slice preparation");
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("slice resident");
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 5 };
    try Certification.arm(host, resident, key);
    try host.beginAdvance(resident, .none, 1, null).result;
    try std.testing.expect((try host.pump(resident, 3).result) == .suspended);
    const cut = try host.pump(resident, std.math.maxInt(u64)).result;
    try std.testing.expect(cut == .cut);
    const destination: boundary.Destination = .{ .encoded = a };
    const publication = try host.publish(resident, destination, .none, .{ .quantum = 0 }).result;
    defer a.free(publication.outcome.encoded);
    const record = (try Certification.evidence(host, resident, a, key)).?;
    defer a.free(record);
    const agreement = try expectSlices(host, prepared, record);
    try std.testing.expectEqual(4, agreement.agreement.steps);
    try expectReplayCustody(host, prepared, record);
    try expectFailedReplay(host, prepared, record);
    const corrupt = try flipEnd(record);
    defer a.free(corrupt);
    const mismatch = try expectSlices(host, prepared, corrupt);
    try std.testing.expectEqual(attempts.Field.end, mismatch.mismatch.field);
    try std.testing.expectEqual(4, mismatch.mismatch.step);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    try expectUnderstatedPump(host, prepared, decoded.value);
    inline for (@typeInfo(attempts.Reason).@"enum".field_names) |name|
        try expectIncompleteSlices(host, prepared, decoded.value, @field(attempts.Reason, name));
}

test "an understated unbounded publication retains the unsliced field order and actual work" {
    const capacity: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
    const host = try Certification.createHost(a, capacity, 1);
    defer host.destroy() catch @panic("understated Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("understated preparation");
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("understated resident");
    var driven: Driven = .{};
    defer driven.deinit();
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    const record = try publishArmed(host, resident, &driven, key);
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    var steps = [_]attempts.Step{value.steps[0]};
    const step = &steps[0];
    try std.testing.expectEqual(null, step.grant);
    const original = try Certification.replay(host, prepared, a, record, std.math.maxInt(u64));
    try std.testing.expect(original.verdict.? == .agreement and original.work > 4);
    try std.testing.expectEqual(original.work, step.work);
    step.work /= 4;
    value.steps = &steps;
    for ([_]attempts.Field{ .work, .outcome }) |field| {
        if (field == .outcome) flipOutcome(step);
        const bytes = try projection.encode(attempts.Record, a, value);
        defer a.free(bytes);
        const full = try Certification.replay(host, prepared, a, bytes, std.math.maxInt(u64));
        try std.testing.expectEqual(original.work, full.work);
        try std.testing.expectEqual(field, full.verdict.?.mismatch.field);
        const observed = try sliced(host, prepared, bytes, &.{1}, true);
        try std.testing.expectEqualDeep(full, observed);
    }
}

test "a refused begin after a compiled finish certifies its terminal result against base replay" {
    const core = @import("../semantic/session.zig");
    const residents = @import("../interpreter_v2/resident.zig");
    const capsule = @import("../semantic/capsule.zig");
    const budget = std.math.maxInt(u64);
    var prepared = try core.Prepared.initRealization(a, w6.image, .core);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    var resident = try residents.Resident.restore(a, &prepared, w6.state);
    defer resident.discard();
    try resident.beginAdvance(.{ .cancel = .{ .text = "finish" } }, w6.quantum);
    var cut = try resident.pump(budget);
    defer cut.deinit();
    try std.testing.expect(cut == .event and cut.event.value == .cut);
    try std.testing.expectEqual(.cancelled, cut.event.value.cut.status);
    const session = residents.simulation.execution(&resident).currentCore().?;
    try session.driver.submit(.finish);
    const key: attempts.Key = .{ .issuer = issuer, .sequence = 1 };
    try resident.arm(key);
    var closed = try resident.pump(budget);
    defer closed.deinit();
    try std.testing.expect(closed == .closed);
    try std.testing.expectError(error.InvalidState, resident.beginAdvance(.none, 1));
    const physical = try resident.physical();
    try std.testing.expectEqual(.compiled, physical.executor);
    try std.testing.expectEqual(0, physical.deopts.retired);
    const record = (try resident.takeEvidence(a, key)) orelse return error.MissingEvidence;
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const value = &decoded.value;
    try std.testing.expect(!value.open and !value.lost and value.compiled > 0);
    try std.testing.expect(value.pair != null and value.start != null);
    var start = try projection.decode(capsule.Outer, a, value.start.?);
    defer start.deinit();
    try std.testing.expect(start.value.operation == .finish);
    try std.testing.expectEqual(2, value.steps.len);
    try std.testing.expect(value.steps[0].input == .pump);
    try std.testing.expect(value.steps[0].result.pumped == .closed);
    try std.testing.expect(value.steps[1].input == .begin);
    try std.testing.expect(value.steps[1].input.begin.control == .none);
    try std.testing.expectEqual(1, value.steps[1].input.begin.quantum);
    try std.testing.expectEqualStrings("InvalidState", value.steps[1].result.refused);
    try std.testing.expect(value.end != null and value.end.? == .terminal);
    const agreement = try attempts.Job.once(a, &prepared, record, budget);
    try std.testing.expect(agreement.verdict.? == .agreement);
    var altered = value.*;
    altered.end.?.terminal.result[0] ^= 1;
    const bytes = try projection.encode(attempts.Record, a, altered);
    defer a.free(bytes);
    const changed = try attempts.Job.once(a, &prepared, bytes, budget);
    try std.testing.expectEqual(attempts.Field.end, changed.verdict.?.mismatch.field);
    try std.testing.expectEqual(value.steps.len, changed.verdict.?.mismatch.step);
}
