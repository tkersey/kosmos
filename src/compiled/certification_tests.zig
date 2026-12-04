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

pub fn restore(host: *Host, prepared: boundary.Prepared) !boundary.Resident {
    return host.restore(prepared, a, w6.state, boundary.packaged_root, null).result;
}

pub const Driven = struct {
    control: protocol.Control = .none,
    reply: ?[]u8 = null,
    finished: bool = false,
    replied: usize = 0,
    requested: bool = false,

    pub fn deinit(self: *Driven) void {
        if (self.reply) |bytes| a.free(bytes);
        self.* = undefined;
    }

    pub fn next(self: *Driven, encoded: []const u8) !void {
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
    owner: std.mem.Allocator,
    driven: *Driven,
    key: Certification.Key,
) ![]u8 {
    try Certification.arm(host, resident, key);
    const published = try host.publish(resident, .{ .encoded = a }, driven.control, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    const sealed = published.evidence orelse return error.MissingEvidence;
    defer owner.free(sealed.record);
    try std.testing.expect(std.meta.eql(sealed.key, key));
    try driven.next(published.outcome.encoded);
    return a.dupe(u8, sealed.record);
}

fn verdictOf(host: *Host, prepared: boundary.Prepared, record: []const u8) !Certification.Verdict {
    const replayed = try Certification.replay(
        host,
        prepared,
        a,
        record,
        std.math.maxInt(u64),
        null,
    );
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

pub fn flipEnd(record: []const u8) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    value.end.?.checkpoint[0] ^= 1;
    return projection.encode(attempts.Record, a, value);
}

const CaptureFailure = struct { allocation: usize, exhaust: bool = false, optional: bool = false };
const CaptureResult = struct { bytes: []u8, output_index: usize, sealed_index: usize };
const Meter = @import("fuzz.zig").Meter;

const CaptureResident = struct {
    host: *Host,
    prepared: boundary.Prepared,
    resident: boundary.Resident,

    fn init(allocator: std.mem.Allocator) !CaptureResident {
        const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
        errdefer host.destroy() catch @panic("capture Host");
        try Certification.attach(host, issuer);
        const prepared = try host.prepare(a, w6.image, .core);
        errdefer host.releasePrepared(prepared) catch @panic("capture preparation");
        const root = boundary.packaged_root;
        const resident = try host.restore(prepared, allocator, w6.state, root, null).result;
        errdefer host.discardResident(resident) catch @panic("capture resident");
        try Diagnostics.observeStatistics(host, resident);
        return .{ .host = host, .prepared = prepared, .resident = resident };
    }

    fn deinit(self: CaptureResident) void {
        self.host.discardResident(self.resident) catch @panic("capture resident");
        self.host.releasePrepared(self.prepared) catch @panic("capture preparation");
        self.host.destroy() catch @panic("capture Host");
    }
};

fn endCapturePublication(failure: ?CaptureFailure) !CaptureResult {
    var meter: Meter = .{ .parent = a };
    const capture = try CaptureResident.init(meter.allocator());
    defer capture.deinit();
    const host = capture.host;
    const resident = capture.resident;
    var driven: Driven = .{};
    defer driven.deinit();
    const start = meter.requests;
    var trace: std.ArrayList(Meter.Entry) = .empty;
    defer trace.deinit(a);
    if (failure) |injection| {
        meter.fail_at = start + injection.allocation;
        meter.exhaust = injection.exhaust;
    } else meter.trace = &trace;
    defer meter.trace = null;
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    const bytes = try publishArmed(host, resident, meter.allocator(), &driven, key);
    errdefer a.free(bytes);
    meter.trace = null;
    var record = try attempts.read(a, bytes);
    defer record.deinit();
    try std.testing.expect(record.value.start != null and record.value.steps.len == 1);
    try std.testing.expect(record.value.steps[0].result == .published and !record.value.open);
    const verdict = try verdictOf(host, capture.prepared, bytes);
    const length = try retained(host, resident);
    if (failure) |injection| {
        try expect(meter.failures > 0);
        try equal(0, length);
        if (injection.optional) {
            try expect(record.value.end != null and verdict == .agreement);
            const second: Certification.Key = .{ .issuer = issuer, .sequence = 2 };
            const next = try publishArmed(host, resident, meter.allocator(), &driven, second);
            defer a.free(next);
            try expect((try verdictOf(host, capture.prepared, next)) == .agreement);
            const counts = try Diagnostics.statistics(host, resident);
            try equal(2, counts.fresh_start_captures);
            try equal(0, counts.reused_start_captures);
        } else {
            try equal(null, record.value.end);
            try equal(attempts.Reason.capture, verdict.incomplete.reason);
            try std.testing.expectError(error.InvalidState, Certification.fence(host, verdict));
        }
        return .{ .bytes = bytes, .output_index = 0, .sealed_index = 0 };
    }
    try expect(record.value.end != null and verdict == .agreement and length > 0);
    try expect(!meter.lost);
    var allocations: usize = 0;
    var sealed: ?usize = null;
    var kept: ?usize = null;
    for (trace.items) |entry| if (!entry.released) {
        if (sealed == null and entry.length == bytes.len) sealed = allocations;
        if (sealed == null and entry.length == length) kept = allocations;
        allocations += 1;
    };
    try equal(meter.requests - start, allocations);
    try expect(kept.? < sealed.?);
    return .{ .bytes = bytes, .output_index = kept.?, .sealed_index = sealed.? };
}

test "failed boundary storage preserves agreement and failed digest capture cannot earn it" {
    const baseline = try endCapturePublication(null);
    defer a.free(baseline.bytes);
    const fallback = try endCapturePublication(.{
        .allocation = baseline.output_index,
        .optional = true,
    });
    defer a.free(fallback.bytes);
    try bytesEqual(u8, baseline.bytes, fallback.bytes);
    const incomplete = try endCapturePublication(.{ .allocation = baseline.output_index - 1 });
    a.free(incomplete.bytes);
    for ([_]usize{ baseline.output_index - 1, baseline.sealed_index }) |allocation| {
        const exhausted = endCapturePublication(.{ .allocation = allocation, .exhaust = true });
        try std.testing.expectError(error.OutOfMemory, exhausted);
    }
}

fn firstVerdict(failure: CaptureFailure, reuse: bool) !Certification.Verdict {
    var meter: Meter = .{ .parent = a };
    const capture = try CaptureResident.init(meter.allocator());
    defer capture.deinit();
    if (!reuse) {
        const held = try table(capture.host).lease(boundary.Running, capture.resident);
        defer held.leave();
        simulation.disableBoundaryReuse(&held.object.resident);
    }
    var driven: Driven = .{};
    defer driven.deinit();
    meter.fail_at = if (reuse) meter.requests + failure.allocation else null;
    meter.exhaust = failure.exhaust;
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    const owner = meter.allocator();
    const bytes = try publishArmed(capture.host, capture.resident, owner, &driven, key);
    defer a.free(bytes);
    meter.fail_at = null;
    if (reuse) try expect(meter.failures > 0);
    try equal(0, try retained(capture.host, capture.resident));
    return verdictOf(capture.host, capture.prepared, bytes);
}

test "a failed retained copy keeps the digest-only verdict of a resident that never retains" {
    const baseline = try endCapturePublication(null);
    defer a.free(baseline.bytes);
    const failure: CaptureFailure = .{ .allocation = baseline.output_index };
    const digest_only = try firstVerdict(failure, false);
    const reused = try firstVerdict(failure, true);
    try expect(digest_only == .agreement);
    try equal(digest_only, reused);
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

const simulation = @import("../interpreter_v2/resident.zig").simulation;
const table = boundary.Access(Host).objects;
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const bytesEqual = std.testing.expectEqualSlices;

fn retained(host: *Host, resident: boundary.Resident) !usize {
    const held = try table(host).lease(boundary.Running, resident);
    defer held.leave();
    return simulation.boundaryLength(&held.object.resident);
}

const Comparison = struct {
    host: *Host,
    prepared: boundary.Prepared,
    residents: [2]boundary.Resident,
    sequence: u64 = 0,
    driven: Driven = .{},
    compiled: u64 = 0,

    fn init(state: []const u8) !Comparison {
        const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
        errdefer host.destroy() catch @panic("comparison Host");
        try Certification.attach(host, issuer);
        const prepared = try host.prepare(a, w6.image, .core);
        errdefer host.releasePrepared(prepared) catch @panic("comparison preparation");
        const root = boundary.packaged_root;
        const candidate = try host.restore(prepared, a, state, root, null).result;
        errdefer host.discardResident(candidate) catch @panic("comparison candidate");
        const reference = try host.restore(prepared, a, state, root, null).result;
        errdefer host.discardResident(reference) catch @panic("comparison reference");
        const self: Comparison = .{
            .host = host,
            .prepared = prepared,
            .residents = .{ candidate, reference },
        };
        for (self.residents) |resident| try Diagnostics.observeStatistics(host, resident);
        const held = try table(host).lease(boundary.Running, reference);
        defer held.leave();
        simulation.disableBoundaryReuse(&held.object.resident);
        return self;
    }

    fn deinit(self: *Comparison) void {
        self.driven.deinit();
        for (self.residents) |r| self.host.discardResident(r) catch @panic("comparison resident");
        self.host.releasePrepared(self.prepared) catch @panic("comparison preparation");
        self.host.destroy() catch @panic("comparison Host");
    }

    fn arm(self: *Comparison) !Certification.Key {
        self.sequence += 1;
        const key: Certification.Key = .{ .issuer = issuer, .sequence = self.sequence };
        for (self.residents) |resident| try Certification.arm(self.host, resident, key);
        return key;
    }

    fn taken(self: *Comparison, key: Certification.Key) ![]u8 {
        const reference = (try Certification.takeRecord(self.host, self.residents[1], a, key)).?;
        defer a.free(reference);
        const candidate = (try Certification.takeRecord(self.host, self.residents[0], a, key)).?;
        errdefer a.free(candidate);
        try self.agree(candidate, reference);
        return candidate;
    }

    fn agree(self: *Comparison, candidate: []const u8, reference: []const u8) !void {
        try bytesEqual(u8, reference, candidate);
        const expected = try verdictOf(self.host, self.prepared, reference);
        const actual = try verdictOf(self.host, self.prepared, candidate);
        try std.testing.expectEqualDeep(expected, actual);
        try @import("replay_outcome_tests.zig").expectAgreementRecords(
            self.host,
            self.prepared,
            candidate,
        );
        try expect(actual == .agreement);
        const pair = (try Certification.planned(self.host, self.prepared)).?;
        try expect(std.meta.eql(pair, actual.agreement.pair.?));
        self.compiled += actual.agreement.compiled;
    }

    fn counts(self: Comparison, fresh: u64, reused: u64) !void {
        const candidate = try Diagnostics.statistics(self.host, self.residents[0]);
        try equal(fresh, candidate.fresh_start_captures);
        try equal(reused, candidate.reused_start_captures);
        const reference = try Diagnostics.statistics(self.host, self.residents[1]);
        try equal(fresh + reused, reference.fresh_start_captures);
        try equal(0, reference.reused_start_captures);
    }

    fn publish(self: *Comparison, mode: enum { armed, unarmed, two_phase }) !void {
        const key = if (mode == .unarmed) null else try self.arm();
        const control = self.driven.control;
        if (mode == .two_phase) {
            var cuts: [2]boundary.Pump = undefined;
            for (self.residents, &cuts) |resident, *cut| {
                try self.host.beginAdvance(resident, control, w6.quantum, null).result;
                cut.* = try self.host.pump(resident, std.math.maxInt(u64)).result;
                try expect(cut.* == .cut);
            }
            try std.testing.expectEqualDeep(cuts[0], cuts[1]);
        }
        const input: protocol.Control = if (mode == .two_phase) .none else control;
        const options: boundary.Publish = .{ .quantum = if (mode == .two_phase) 0 else w6.quantum };
        const outcome = try self.publishBoth(key, input, options);
        defer a.free(outcome);
        try self.driven.next(outcome);
    }

    fn publishBoth(
        self: *Comparison,
        key: ?Certification.Key,
        input: protocol.Control,
        options: boundary.Publish,
    ) ![]u8 {
        const host = self.host;
        const first = try host.publish(self.residents[0], .{ .encoded = a }, input, options).result;
        errdefer a.free(first.outcome.encoded);
        defer if (first.evidence) |sealed| a.free(sealed.record);
        const next = try host.publish(self.residents[1], .{ .encoded = a }, input, options).result;
        defer a.free(next.outcome.encoded);
        defer if (next.evidence) |sealed| a.free(sealed.record);
        try bytesEqual(u8, next.outcome.encoded, first.outcome.encoded);
        const handed = key != null and options.evidence == .handed;
        try equal(handed, first.evidence != null and next.evidence != null);
        if (handed) {
            for ([_]boundary.Evidence{ first.evidence.?, next.evidence.? }) |sealed| {
                try expect(std.meta.eql(key.?, sealed.key));
            }
            try self.agree(first.evidence.?.record, next.evidence.?.record);
        }
        return first.outcome.encoded;
    }

    fn checkpoint(self: Comparison) ![]u8 {
        const first = try self.host.checkpoint(self.residents[0], a, null).result;
        errdefer a.free(first.state);
        const next = try self.host.checkpoint(self.residents[1], a, null).result;
        defer a.free(next.state);
        try bytesEqual(u8, next.state, first.state);
        return first.state;
    }

    fn refuse(self: *Comparison, wrong: []const u8, expected_cached: bool) !void {
        const key = try self.arm();
        for (self.residents) |resident| {
            const rejected = self.host.publish(resident, .{ .encoded = a }, .{ .reply = wrong }, .{
                .quantum = w6.quantum,
            });
            try std.testing.expectError(error.InvalidInput, rejected.result);
        }
        const bytes = try self.taken(key);
        defer a.free(bytes);
        var record = try attempts.read(a, bytes);
        defer record.deinit();
        try equal(expected_cached, record.value.expected != null);
        try equal(1, record.value.steps.len);
        try std.testing.expectEqualStrings("InvalidResult", record.value.steps[0].result.refused);
    }
};

test "every W6 publication and held request agrees with digest-only capture and base replay" {
    var compared = try Comparison.init(w6.state);
    defer compared.deinit();
    var lengths: [11]usize = undefined;
    for (&lengths, 0..) |*length, i| {
        try expect(!compared.driven.finished);
        try compared.publish(.armed);
        try compared.counts(1, i);
        length.* = try retained(compared.host, compared.residents[0]);
        try equal(0, try retained(compared.host, compared.residents[1]));
    }
    try expect(compared.driven.finished and compared.compiled != 0);
    try equal(3, compared.driven.replied);
    const pair = (try Certification.planned(compared.host, compared.prepared)).?;
    try expect(!try Certification.fenced(compared.host, pair));
    try equal(.compiled, (try Diagnostics.physical(compared.host, compared.residents[0])).executor);
    std.debug.print("W6 retained checkpoint bytes per publication {any}\n", .{lengths});
}

const StartCapture = struct { checkpoint: usize, metadata: usize };

fn startCapture(record: []const u8) !StartCapture {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const capsule = decoded.value.start.?;
    var parts = try projection.decode(@import("../semantic/capsule.zig").Outer, a, capsule);
    defer parts.deinit();
    var split = try attempts.Start.split(a, capsule);
    defer split.deinit(a);
    try bytesEqual(u8, parts.value.checkpoint, split.checkpoint);
    return .{ .checkpoint = split.checkpoint.len, .metadata = split.metadata.len };
}

fn startAddress(host: *Host, resident: boundary.Resident) !usize {
    const held = try table(host).lease(boundary.Running, resident);
    defer held.leave();
    return simulation.startAddress(&held.object.resident);
}

fn startBytesWritten(host: *Host, resident: boundary.Resident) !u64 {
    const held = try table(host).lease(boundary.Running, resident);
    defer held.leave();
    return simulation.startBytesWritten(&held.object.resident);
}

fn retainedAddress(host: *Host, resident: boundary.Resident) !?usize {
    const held = try table(host).lease(boundary.Running, resident);
    defer held.leave();
    const bytes = simulation.boundary(&held.object.resident) orelse return null;
    return @intFromPtr(bytes.ptr);
}

test "a start capture writes its checkpoint once and keeps a retained end without copying" {
    var compared = try Comparison.init(w6.state);
    defer compared.deinit();
    var written: [2]u64 = .{ 0, 0 };
    for (0..6) |turn| {
        const address = try retainedAddress(compared.host, compared.residents[0]);
        try equal(turn == 0, address == null);
        const key = try compared.arm();
        const outcome = try compared.publishBoth(key, compared.driven.control, .{
            .quantum = w6.quantum,
            .evidence = .held,
        });
        defer a.free(outcome);
        const start = try startAddress(compared.host, compared.residents[0]);
        if (address) |retained_at| try equal(retained_at, start);
        const record = try compared.taken(key);
        defer a.free(record);
        const captured = try startCapture(record);
        written[0] += captured.metadata + if (turn == 0) captured.checkpoint else 0;
        written[1] += captured.metadata + captured.checkpoint;
        try compared.driven.next(outcome);
    }
    for (compared.residents, written) |resident, expected| {
        try equal(expected, try startBytesWritten(compared.host, resident));
        const counted = try Diagnostics.statistics(compared.host, resident);
        try equal(6, phaseTotal(counted.start_capture_phases));
        try equal(6, phaseTotal(counted.end_capture_phases));
    }
}

test "a held sealed record survives an output allocation failure and is then taken whole" {
    var compared = try Comparison.init(w6.state);
    defer compared.deinit();
    try compared.publish(.armed);
    const key = try compared.arm();
    const outcome = try compared.publishBoth(key, compared.driven.control, .{
        .quantum = w6.quantum,
        .evidence = .held,
    });
    defer a.free(outcome);
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    const output = failing.allocator();
    const taken = Certification.takeRecord(compared.host, compared.residents[0], output, key);
    try std.testing.expectError(error.OutOfMemory, taken);
    const record = try compared.taken(key);
    defer a.free(record);
    try compared.driven.next(outcome);
}

fn phaseTotal(phases: anytype) u64 {
    var total: u64 = 0;
    const names = @typeInfo(@TypeOf(phases)).@"struct".field_names;
    inline for (names) |name| total += @field(phases, name);
    return total;
}

test "a fresh Host start is captured parked and certifies from those bytes" {
    const capacity: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 0 };
    const host = try Certification.createHost(a, capacity, 1);
    defer host.destroy() catch @panic("fresh Host");
    try Certification.attach(host, issuer);
    var started: u64 = 0;
    for (1..65) |seed| {
        var program = try @import("../direct/fuzz.zig").generate(a, seed);
        defer program.deinit(a);
        const prepared = try host.prepare(a, program.image, .core);
        defer host.releasePrepared(prepared) catch @panic("fresh preparation");
        const resident = host.start(prepared, a, program.arguments, null).result catch continue;
        defer host.discardResident(resident) catch @panic("fresh resident");
        try Diagnostics.observeStatistics(host, resident);
        const key: Certification.Key = .{ .issuer = issuer, .sequence = seed };
        try Certification.arm(host, resident, key);
        const published = try host.publish(resident, .{ .encoded = a }, .none, .{
            .quantum = 64,
        }).result;
        a.free(published.outcome.encoded);
        const sealed = published.evidence orelse return error.MissingEvidence;
        defer a.free(sealed.record);
        try expect(std.meta.eql(key, sealed.key));
        const record = sealed.record;
        try expect((try verdictOf(host, prepared, record)) == .agreement);
        const counted = try Diagnostics.statistics(host, resident);
        try equal(1, phaseTotal(counted.start_capture_phases));
        try equal(1, counted.start_capture_phases.parked);
        try equal(1, counted.fresh_start_captures);
        started += 1;
    }
    try equal(64, started);
}

test "unarmed publication checkpoint capsule and observation each require a fresh armed start" {
    var compared = try Comparison.init(w6.state);
    defer compared.deinit();
    try compared.publish(.armed);
    try compared.publish(.unarmed);
    try compared.publish(.armed);
    try compared.counts(2, 0);
    a.free(try compared.checkpoint());
    try compared.publish(.armed);
    try compared.counts(3, 0);
    const provenance: boundary.Capsule.Provenance = .{
        .execution = @splat(1),
        .custody = @splat(2),
        .publication = null,
    };
    for (compared.residents) |resident| {
        const receipt = try compared.host.publishCapsule(
            resident,
            a,
            .outer_execution,
            provenance,
            null,
        ).result;
        a.free(receipt.capsule);
    }
    try compared.publish(.armed);
    try compared.counts(4, 0);
    for (compared.residents) |resident| {
        const observed = try compared.host.runtimeObservation(resident, a, null).result;
        a.free(observed.observation);
    }
    try compared.publish(.armed);
    try compared.counts(5, 0);
    try compared.publish(.two_phase);
    try compared.publish(.armed);
    try compared.counts(5, 2);
}

test "a restored parked head captures fresh and reuses the end of each refused reply" {
    var source = try Comparison.init(w6.state);
    defer source.deinit();
    for (0..w6.publications_max) |_| {
        try source.publish(.armed);
        if (source.driven.requested) break;
    } else return error.MissingRequest;
    const checkpoint = try source.checkpoint();
    defer a.free(checkpoint);
    var restored = try Comparison.init(checkpoint);
    defer restored.deinit();
    const valid = source.driven.control.reply;
    const wrong = try a.dupe(u8, valid);
    defer a.free(wrong);
    wrong[20] ^= 1;
    try restored.refuse(wrong, false);
    try restored.counts(1, 0);
    try restored.refuse(wrong, true);
    try restored.counts(1, 1);
    restored.driven.control = .{ .reply = valid };
    restored.driven.replied = source.driven.replied;
    try restored.publish(.armed);
    try restored.counts(1, 2);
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
    var record = try publishArmed(host, resident, a, &driven, .{ .issuer = issuer, .sequence = 1 });
    while (!driven.requested) {
        a.free(record);
        sequence += 1;
        record = try publishArmed(host, resident, a, &driven, .{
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
    try std.testing.expect(std.meta.eql(pair, verdict.mismatch.pair.?));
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
    var unpaired: Driven = .{};
    defer unpaired.deinit();
    const base_record = try publishArmed(host, later, a, &unpaired, .{
        .issuer = issuer,
        .sequence = sequence + 1,
    });
    defer a.free(base_record);
    const base_altered = try mutated(base_record, flipOutcome);
    defer a.free(base_altered);
    const disagreement = try verdictOf(host, prepared, base_altered);
    try std.testing.expect(disagreement == .mismatch);
    try std.testing.expectEqual(attempts.Field.outcome, disagreement.mismatch.field);
    try std.testing.expectEqual(null, disagreement.mismatch.pair);
    try std.testing.expectError(error.InvalidState, Certification.fence(host, disagreement));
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
    const open = (try Certification.takeRecord(host, resident, a, key)).?;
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
    const record = finished.evidence.?.record;
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    try std.testing.expect(!decoded.value.open and decoded.value.steps.len == pumps + 2);
    const verdict = try verdictOf(host, prepared, record);
    try std.testing.expect(verdict == .agreement);
    try std.testing.expect(verdict.agreement.compiled != 0);
    try std.testing.expectEqual(null, try Certification.takeRecord(host, resident, a, key));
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
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    const record = try publishArmed(host, resident, a, &driven, key);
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
    value.pair = null;
    value.artifact[0] ^= 1;
    const foreign = try projection.encode(attempts.Record, a, value);
    defer a.free(foreign);
    const elsewhere = try verdictOf(host, prepared, foreign);
    try std.testing.expectEqual(attempts.Reason.origin, elsewhere.incomplete.reason);
    value.pair = decoded.value.pair;
    value.artifact = decoded.value.artifact;
    value.key.issuer = 0;
    const anonymous = try projection.encode(attempts.Record, a, value);
    defer a.free(anonymous);
    const refused = Certification.replay(host, prepared, a, anonymous, std.math.maxInt(u64), null);
    try std.testing.expectError(error.InvalidInput, refused);
    const partial = try Certification.replay(host, prepared, a, record, 0, null);
    try std.testing.expectEqual(null, partial.verdict);
    try std.testing.expectEqual(null, try Certification.takeRecord(host, resident, a, .{
        .issuer = issuer,
        .sequence = 2,
    }));
}

pub const Settlement = struct {
    cursor: [32]u8,

    pub fn authority(self: *Settlement) Certification.ReplayAuthority {
        return .{ .context = self, .verify = verify };
    }

    fn verify(context: *anyopaque, supplied: [32]u8) error{UnauthorizedCapsule}!void {
        const self: *Settlement = @ptrCast(@alignCast(context));
        if (!std.mem.eql(u8, &self.cursor, &supplied)) return error.UnauthorizedCapsule;
    }
};

pub fn discardReplay(host: *Host, job: Certification.Replay) void {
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
        const advanced = try Certification.advanceReplay(host, job.?, fuel, null);
        try std.testing.expect(advanced.work >= previous);
        try std.testing.expect(advanced.slice_work <= bound);
        if (advanced.verdict != null) {
            const again = Certification.advanceReplay(host, job.?, fuel, null);
            try std.testing.expectError(error.InvalidState, again);
            return .{ .verdict = advanced.verdict, .work = advanced.work, .measurement = null };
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
    const full = try Certification.replay(host, prepared, a, bytes, std.math.maxInt(u64), null);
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
        .origin => {
            value.artifact[0] ^= 1;
            value.pair.?.artifact[0] ^= 1;
        },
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
    const failed = Certification.advanceReplay(host, job, std.math.maxInt(u64), null);
    try std.testing.expectError(error.OutOfMemory, failed);
    try std.testing.expectError(error.InvalidState, Certification.nextReplayWork(host, job));
    try std.testing.expectError(
        error.InvalidState,
        Certification.advanceReplay(host, job, 1, null),
    );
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
    const foreign = Certification.advanceReplay(other, job, 1, null);
    try std.testing.expectError(error.InvalidHandle, foreign);
    const full = Certification.openReplay(host, prepared, a, record);
    try std.testing.expectError(error.RegistryFull, full);
    const paused = try Certification.advanceReplay(host, job, 1, null);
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
    try std.testing.expectError(
        error.InvalidHandle,
        Certification.advanceReplay(host, job, 1, null),
    );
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
    const record = publication.evidence.?.record;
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
    var misnamed = decoded.value;
    misnamed.pair.?.artifact[0] ^= 1;
    const unbound = try projection.encode(attempts.Record, a, misnamed);
    defer a.free(unbound);
    try std.testing.expectError(error.InvalidCapsule, attempts.read(a, unbound));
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
    const record = try publishArmed(host, resident, a, &driven, key);
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    var steps = [_]attempts.Step{value.steps[0]};
    const step = &steps[0];
    try std.testing.expectEqual(null, step.grant);
    const original = try Certification.replay(
        host,
        prepared,
        a,
        record,
        std.math.maxInt(u64),
        null,
    );
    try std.testing.expect(original.verdict.? == .agreement and original.work > 4);
    try std.testing.expectEqual(original.work, step.work);
    step.work /= 4;
    value.steps = &steps;
    for ([_]attempts.Field{ .work, .outcome }) |field| {
        if (field == .outcome) flipOutcome(step);
        const bytes = try projection.encode(attempts.Record, a, value);
        defer a.free(bytes);
        const full = try Certification.replay(host, prepared, a, bytes, std.math.maxInt(u64), null);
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
    const record = (try resident.takeRecord(a, key)) orelse return error.MissingEvidence;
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
    const agreement = try attempts.Job.once(a, &prepared, record, budget, null);
    try std.testing.expect(agreement.verdict.? == .agreement);
    var altered = value.*;
    altered.end.?.terminal.result[0] ^= 1;
    const bytes = try projection.encode(attempts.Record, a, altered);
    defer a.free(bytes);
    const changed = try attempts.Job.once(a, &prepared, bytes, budget, null);
    try std.testing.expectEqual(attempts.Field.end, changed.verdict.?.mismatch.field);
    try std.testing.expectEqual(value.steps.len, changed.verdict.?.mismatch.step);
}

const Sealed = struct { outcome: []u8, record: []u8 };

fn sealedPublish(
    host: *Host,
    resident: boundary.Resident,
    control: protocol.Control,
    options: boundary.Publish,
    key: Certification.Key,
) !Sealed {
    const published = try host.publish(resident, .{ .encoded = a }, control, options).result;
    errdefer a.free(published.outcome.encoded);
    const sealed = published.evidence orelse return error.MissingEvidence;
    try expect(std.meta.eql(sealed.key, key));
    return .{ .outcome = published.outcome.encoded, .record = sealed.record };
}

const Turn = enum { direct, two_phase };

const Parked = struct {
    host: *Host,
    prepared: boundary.Prepared,
    state: []u8,
    reply: []u8,

    fn init() !Parked {
        const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
        errdefer host.destroy() catch @panic("parked Host");
        try Certification.attach(host, issuer);
        const prepared = try host.prepare(a, w6.image, .core);
        errdefer host.releasePrepared(prepared) catch @panic("parked preparation");
        const live = try restore(host, prepared);
        defer host.discardResident(live) catch @panic("parked live resident");
        var driven: Driven = .{};
        defer driven.deinit();
        for (0..w6.publications_max) |_| {
            const published = try host.publish(live, .{ .encoded = a }, driven.control, .{
                .quantum = w6.quantum,
            }).result;
            defer a.free(published.outcome.encoded);
            try driven.next(published.outcome.encoded);
            if (driven.requested) break;
        } else return error.MissingRequest;
        const parked = try host.checkpoint(live, a, null).result;
        errdefer a.free(parked.state);
        const reply = try a.dupe(u8, driven.control.reply);
        return .{ .host = host, .prepared = prepared, .state = parked.state, .reply = reply };
    }

    fn deinit(self: *Parked) void {
        a.free(self.reply);
        a.free(self.state);
        self.host.releasePrepared(self.prepared) catch @panic("parked preparation");
        self.host.destroy() catch @panic("parked Host");
        self.* = undefined;
    }

    fn generation(self: *Parked, resident: boundary.Resident) !u64 {
        const held = try table(self.host).lease(boundary.Running, resident);
        defer held.leave();
        return simulation.generation(&held.object.resident);
    }

    fn cut(self: *Parked, resident: boundary.Resident) !void {
        const reply: protocol.Control = .{ .reply = self.reply };
        try self.host.beginAdvance(resident, reply, w6.quantum, null).result;
        var progress: boundary.Pump = .suspended;
        var pumps: usize = 0;
        while (progress == .suspended) : (pumps += 1) {
            if (pumps == w6.exchanges_max) return error.TooManyPumps;
            progress = try self.host.pump(resident, std.math.maxInt(u64)).result;
        }
        try expect(progress == .cut);
    }

    fn sealAt(self: *Parked, turn: Turn, failure: ?usize) !usize {
        var meter: Meter = .{ .parent = a };
        const host = self.host;
        const root = boundary.packaged_root;
        const resident = try host.restore(self.prepared, meter.allocator(), self.state, root, null)
            .result;
        defer host.discardResident(resident) catch @panic("sealed resident");
        const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
        try Certification.arm(host, resident, key);
        if (turn == .two_phase) try self.cut(resident);
        const control: protocol.Control = if (turn == .two_phase) .none else .{
            .reply = self.reply,
        };
        const options: boundary.Publish = .{ .quantum = if (turn == .two_phase) 0 else w6.quantum };
        const before = try host.checkpoint(resident, a, null).result;
        defer a.free(before.state);
        const generation_before = try self.generation(resident);
        const start = meter.requests;
        meter.fail_at = if (failure) |index| start + index else null;
        const first = sealedPublish(host, resident, control, options, key);
        meter.fail_at = null;
        const requests = meter.requests - start;
        const sealed = first catch |err| retried: {
            try equal(error.OutOfMemory, err);
            const after = try host.checkpoint(resident, a, null).result;
            defer a.free(after.state);
            try bytesEqual(u8, before.state, after.state);
            try equal(generation_before, try self.generation(resident));
            break :retried try sealedPublish(host, resident, control, options, key);
        };
        defer a.free(sealed.outcome);
        defer meter.allocator().free(sealed.record);
        meter.fail_at = meter.requests;
        meter.exhaust = true;
        try equal(null, try Certification.takeRecord(host, resident, a, key));
        meter.fail_at = null;
        meter.exhaust = false;
        switch (try verdictOf(host, self.prepared, sealed.record)) {
            .agreement => {},
            .incomplete => |incomplete| {
                _ = first catch return error.RetriedAttemptIncomplete;
                try equal(attempts.Reason.capture, incomplete.reason);
            },
            .mismatch => return error.SealedAttemptMismatch,
        }
        return requests;
    }
};

test "an armed reply that cannot seal its record keeps its request and receipt for one retry" {
    var parked = try Parked.init();
    defer parked.deinit();
    for ([_]Turn{ .direct, .two_phase }) |turn| {
        const requests = try parked.sealAt(turn, null);
        try expect(requests > 0);
        var index = requests;
        while (index > 0) {
            index -= 1;
            _ = try parked.sealAt(turn, index);
        }
    }
}
