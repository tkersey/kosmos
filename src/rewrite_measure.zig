// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const protocol = @import("horos_data").invocation;
const boundary = @import("boundary/host.zig");
const functions = @import("boundary/functions.zig");
const trusted = @import("semantic/trusted.zig");
const compiler = @import("semantic/runtime_compiler.zig");
const public = @import("boundary/surface.zig").Surface(compiler);
const Host = public.Host;
const Diagnostics = public.Diagnostics;
const Certification = Diagnostics.Certification;
const Allocator = std.mem.Allocator;

const Measurement = struct {
    ns: i64,
    segments: u64,
};

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

fn elapsed(io: std.Io, start: std.Io.Timestamp) i64 {
    return @intCast(start.durationTo(now(io)).nanoseconds);
}

const Row = struct {
    phase: []const u8,
    ns: i64,
    executor: []const u8,
    segments: u64,
    cut: ?u64 = null,
    captured_segments: ?u64 = null,
    version: []const u8 = @import("builtin").zig_version_string,
    niceness: c_int = 0,
};

extern "c" fn getpriority(which: c_int, who: u32) c_int;

fn emit(io: std.Io, measurement: Row) !void {
    var row = measurement;
    std.c._errno().* = 0;
    row.niceness = getpriority(0, 0);
    if (std.c.errno(row.niceness) != .SUCCESS) return error.CannotReadNiceness;
    var buffer: [512]u8 = undefined;
    var file = std.Io.File.stdout().writerStreaming(io, &buffer);
    try std.json.Stringify.value(row, .{ .emit_null_optional_fields = false }, &file.interface);
    try file.interface.writeByte('\n');
    try file.interface.flush();
}

fn measured(io: std.Io, phase: []const u8, value: Measurement) !void {
    try emit(io, .{
        .phase = phase,
        .ns = value.ns,
        .executor = "compiled",
        .segments = value.segments,
    });
}

fn validateFreshHost(host: *Host, a: Allocator, bytes: []const u8, digest: [32]u8) !void {
    const ledger = boundary.Access(Host).state(host).ledger;
    std.debug.assert(ledger.plans.count == 0 and ledger.count == 0);
    var admitted = try trusted.Artifact.init(a, bytes, digest);
    defer admitted.deinit();
    try functions.authorize(compiler, a, &admitted, .{}, ledger);
    if (ledger.count != 1 or ledger.plans.count != 0) return error.ExpectedValidationOnly;
}

const Preparation = struct {
    host: *Host,
    prepared: boundary.Prepared,
    ns: i64,

    fn create(
        a: Allocator,
        io: std.Io,
        input: anytype,
        bytes: []const u8,
        recorded: bool,
        checks: ?*functions.Checks,
    ) !Preparation {
        const capacities: Host.Capacities = .{ .runtime = 1, .prepared = 1, .resident = 1 };
        const host = if (checks) |shared|
            try Host.createWithChecks(a, capacities, shared)
        else
            try Host.create(a, capacities);
        errdefer host.destroy() catch @panic("busy benchmark host");
        try Certification.attach(host, input.issuer);
        const digest = @import("semantic/artifact.zig").digest(bytes);
        if (recorded) try validateFreshHost(host, a, bytes, digest);
        const start = now(io);
        const runtime = try host.admitRuntime(a, bytes, digest);
        defer host.releaseRuntime(runtime) catch @panic("benchmark runtime");
        const prepared = try host.prepareWithRuntime(a, input.guest, runtime, .{});
        return .{ .host = host, .prepared = prepared, .ns = elapsed(io, start) };
    }

    fn deinit(self: Preparation) void {
        self.host.releasePrepared(self.prepared) catch @panic("benchmark preparation");
        self.host.destroy() catch @panic("busy benchmark host");
    }
};

const Replies = struct {
    next: usize = 0,
    control: protocol.Control = .none,

    fn clear(self: *Replies, a: Allocator) void {
        if (self.control == .reply) a.free(self.control.reply);
        self.control = .none;
    }

    fn accept(
        self: *Replies,
        a: Allocator,
        bytes: []const u8,
        replies: []const []const u8,
        last: bool,
    ) !void {
        self.clear(a);
        var outcome = try protocol.decode(protocol.Outcome, a, bytes);
        defer outcome.deinit();
        if (last != (outcome.value == .completed)) return error.UnexpectedCompletion;
        switch (outcome.value) {
            .progressed, .completed => {},
            .yielded => self.control = .resume_yield,
            .requested => |pending| {
                if (self.next == replies.len) return error.MissingReply;
                var request = try protocol.decode(protocol.Request, a, pending.request);
                defer request.deinit();
                const stored = replies[self.next];
                if (stored.len < 52) return error.InvalidReply;
                const bound = try a.dupe(u8, stored);
                @memcpy(bound[20..52], &request.value.request_identity);
                self.control = .{ .reply = bound };
                self.next += 1;
            },
            else => return error.UnexpectedOutcome,
        }
    }
};

const Run = struct {
    a: Allocator,
    io: std.Io,
    host: *Host,
    prepared: boundary.Prepared,
    initial: []const u8,
    restore: bool,
    cuts: []const u64,
    replies: []const []const u8,
    quantum: u64,
    issuer: u64,

    fn init(a: Allocator, io: std.Io, input: anytype, preparation: Preparation) Run {
        return .{
            .a = a,
            .io = io,
            .host = preparation.host,
            .prepared = preparation.prepared,
            .initial = input.initial,
            .restore = input.restore,
            .cuts = input.cuts,
            .replies = input.replies,
            .quantum = input.quantum,
            .issuer = input.issuer,
        };
    }

    fn open(self: Run, checkpoint: ?[]const u8) !boundary.Resident {
        if (checkpoint == null and !self.restore)
            return self.host.start(self.prepared, self.a, self.initial, null).result;
        const state = checkpoint orelse self.initial;
        return self.host.restore(self.prepared, self.a, state, boundary.packaged_root, null).result;
    }

    fn startingCheckpoint(self: Run) ![]u8 {
        const resident = try self.open(null);
        defer self.host.discardResident(resident) catch @panic("benchmark checkpoint resident");
        const rooted = try self.host.checkpoint(resident, self.a, null).result;
        errdefer self.a.free(rooted.state);
        if (self.restore and !std.mem.eql(u8, rooted.state, self.initial))
            return error.StartingCheckpointMismatch;
        return rooted.state;
    }

    fn segments(self: Run, resident: boundary.Resident) !u64 {
        const physical = try Diagnostics.physical(self.host, resident);
        if (physical.executor != .compiled) return error.ExpectedCompiled;
        return physical.segments;
    }

    fn cold(self: Run, phase: []const u8, ns: i64) !void {
        const resident = try self.open(null);
        defer self.host.discardResident(resident) catch @panic("benchmark cold resident");
        _ = try self.segments(resident);
        try measured(self.io, phase, .{ .ns = ns, .segments = 0 });
    }

    fn cut(self: Run, resident: boundary.Resident, i: usize, replies: *Replies, armed: bool) !void {
        const key: Certification.Key = .{ .issuer = self.issuer, .sequence = i + 1 };
        if (armed) try Certification.arm(self.host, resident, key);
        const publication = try self.host.publish(
            resident,
            .{ .encoded = self.a },
            replies.control,
            .{ .quantum = self.quantum, .checkpoint = .inline_state },
        ).result;
        defer self.a.free(publication.outcome.encoded);
        if (armed) {
            const record = try Certification.evidence(self.host, resident, self.a, key) orelse
                return error.MissingEvidence;
            self.a.free(record);
        }
        if (publication.guest_work != self.cuts[i]) return error.GuestWorkMismatch;
        const last = i + 1 == self.cuts.len;
        try replies.accept(self.a, publication.outcome.encoded, self.replies, last);
    }

    fn drive(self: Run, checkpoint: ?[]const u8, armed: bool) !Measurement {
        if (self.cuts.len == 0) return error.MissingCuts;
        const start = now(self.io);
        const resident = try self.open(checkpoint);
        const open_ns = elapsed(self.io, start);
        defer self.host.discardResident(resident) catch @panic("benchmark drive resident");
        const before = try self.segments(resident);
        var replies: Replies = .{};
        defer replies.clear(self.a);
        const count = if (checkpoint != null) 1 else self.cuts.len;
        const first = now(self.io);
        for (0..count) |i| try self.cut(resident, i, &replies, armed);
        const ns = open_ns + elapsed(self.io, first);
        const after = try self.segments(resident);
        if (after <= before) return error.NoCompiledSegments;
        if (count == self.cuts.len and replies.next != self.replies.len) return error.UnusedReply;
        return .{ .ns = ns, .segments = after - before };
    }
};

pub fn sample(a: Allocator, io: std.Io, input: anytype, kar: []const u8) !void {
    {
        const miss = try Preparation.create(a, io, input, kar, false, null);
        defer miss.deinit();
        try Run.init(a, io, input, miss).cold("cold-miss", miss.ns);
    }
    const recorded = try Preparation.create(a, io, input, kar, true, null);
    defer recorded.deinit();
    const run = Run.init(a, io, input, recorded);
    try run.cold("cold-recorded", recorded.ns);
    const checkpoint = try run.startingCheckpoint();
    defer a.free(checkpoint);
    _ = try run.drive(null, false);
    const armed = try run.drive(null, true);
    try measured(io, "armed", armed);
    const warm = try run.drive(null, false);
    if (armed.segments != warm.segments) return error.CaptureChangedSegments;
    try measured(io, "warm", warm);
    try measured(io, "armed-minus-warm", .{ .ns = armed.ns - warm.ns, .segments = armed.segments });
    try measured(io, "restore-first", try run.drive(checkpoint, false));
    try secondHost(a, io, input, kar);
}

fn secondHost(a: Allocator, io: std.Io, input: anytype, kar: []const u8) !void {
    const checks = try functions.Checks.create(.{ .plans = 1 });
    defer checks.release();
    const builder = try Preparation.create(a, io, input, kar, false, checks);
    defer builder.deinit();
    try measured(io, "shared-cold-prepare", .{ .ns = builder.ns, .segments = 0 });
    const adopter = try Preparation.create(a, io, input, kar, false, checks);
    defer adopter.deinit();
    try measured(io, "shared-warm-prepare", .{ .ns = adopter.ns, .segments = 0 });
    const run = Run.init(a, io, input, adopter);
    try measured(io, "shared-warm-first-drive", try run.drive(null, false));
}

fn checkRecordedCut(a: Allocator, bytes: []const u8, quantum: u64, guest_work: u64) !void {
    const record = @import("semantic/certification.zig").Record;
    var decoded = try @import("semantic/projection.zig").decode(record, a, bytes);
    defer decoded.deinit();
    if (decoded.value.steps.len != 1) return error.WrongRecord;
    const step = decoded.value.steps[0];
    if (step.input != .publish or step.input.publish.quantum != quantum or
        step.input.publish.checkpoint != .inline_state or step.result != .published or
        step.result.published.guest_work != guest_work) return error.WrongRecordedCut;
}

pub fn replay(a: Allocator, io: std.Io, input: anytype, kar: []const u8, path: []const u8) !void {
    const preparation = try Preparation.create(a, io, input, kar, false, null);
    defer preparation.deinit();
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    var total_ns: i64 = 0;
    var captured: u64 = 0;
    for (0..input.cuts.len) |index| {
        var storage: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&storage, "{d}.cev", .{index});
        const bytes = try dir.readFileAlloc(io, name, a, .unlimited);
        defer a.free(bytes);
        const start = now(io);
        const result = try Certification.replay(
            preparation.host,
            preparation.prepared,
            a,
            bytes,
            std.math.maxInt(u64),
            null,
        );
        const ns = elapsed(io, start);
        const verdict = result.verdict orelse return error.ReplaySuspended;
        if (verdict != .agreement) return error.ReplayDisagreed;
        const agreement = verdict.agreement;
        if (agreement.key.issuer != input.issuer or agreement.key.sequence != index + 1 or
            agreement.steps != 1 or agreement.pair == null) return error.WrongRecord;
        try checkRecordedCut(a, bytes, input.quantum, input.cuts[index]);
        captured += agreement.compiled;
        total_ns += ns;
        try emit(io, .{
            .phase = "replay-record",
            .cut = index,
            .ns = ns,
            .executor = "base",
            .segments = 0,
            .captured_segments = agreement.compiled,
        });
    }
    if (captured == 0) return error.NoCompiledSegments;
    try emit(io, .{
        .phase = "replay-total",
        .ns = total_ns,
        .executor = "base",
        .segments = 0,
        .captured_segments = captured,
    });
}
