// Copyright (c) 2026 World contributors. MIT license.
//! A T attempt is certified by its own artifact on base from the live start.
const std = @import("std");
const assert = std.debug.assert;
const data = @import("horos_data");
const protocol = data.invocation;
const projection = @import("projection.zig");
const runtime = @import("session.zig");
const lineage_root = @import("lineage_root.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const invocation = @import("../interpreter_v2/invocation.zig");
const residents = @import("../interpreter_v2/resident.zig");
const capsules = @import("capsule.zig");
const Fuel = lineage_root.Fuel;
const ExpectedReply = runtime_types.ExpectedReply;

pub const contract = "kosmos.certification/4";
pub const Digest = [32]u8;
pub const End = union(enum) {
    checkpoint: Digest,
    terminal: struct { schema: u64, result: Digest },
};
const Capture = union(enum) { incomplete: Reason, closed: End };
pub const Key = struct { issuer: u64, sequence: u64 };
pub const Pair = @import("../compiled/code.zig").Pair;
pub const Mode = invocation.CheckpointMode;

pub const Input = union(enum) {
    publish: struct { control: protocol.Control, quantum: ?u64, checkpoint: Mode },
    begin: struct { control: protocol.Control, quantum: u64 },
    pump,
};
pub const Published = struct {
    outcome: Digest,
    checkpoint: ?Digest,
    trace: ?Digest,
    guest_work: u64,
};
pub const Pumped = union(enum) { suspended, closed, event: Digest };
pub const Result = union(enum) {
    refused: []const u8,
    physical: []const u8,
    published: Published,
    begun,
    pumped: Pumped,
};
pub const Step = struct { input: Input, grant: ?u64, work: u64, result: Result };
pub const Kind = std.meta.Tag(protocol.Outcome);
pub const Measured = struct { step: u64, grant: ?u64, work: u64, result: Result, kind: ?Kind };
pub const Binding = struct { capture: Digest, key: Key };
pub const Position = struct { next: u64, steps: u64 };
pub const Measurement = struct {
    binding: Binding,
    end: ?End,
    next: u64,
    steps: []Measured,
    count: usize,

    pub fn measured(self: *const Measurement) []const Measured {
        return self.steps[0..self.count];
    }

    pub fn release(self: *Measurement, output: std.mem.Allocator) void {
        output.free(self.steps);
        self.* = undefined;
    }
};
pub const Record = struct {
    contract: []const u8,
    key: Key,
    artifact: Digest,
    pair: ?Pair,
    start: ?[]const u8,
    expected: ?ExpectedReply,
    reply: ?ExpectedReply,
    view: bool,
    transitions: u64,
    steps: []const Step,
    end: ?End,
    open: bool,
    lost: bool,
    compiled: u64,

    fn capture(self: *const Record) !Capture {
        if (self.open) {
            if (self.end != null) return error.InvalidCapsule;
            return .{ .incomplete = .open };
        }
        if (self.lost) return .{ .incomplete = .capture };
        return .{ .closed = self.end orelse return error.InvalidCapsule };
    }
};
const RecordHead = struct { contract: []const u8, key: Key, artifact: Digest, pair: ?Pair };
const RecordTail = struct {
    expected: ?ExpectedReply,
    reply: ?ExpectedReply,
    view: bool,
    transitions: u64,
    steps: []const Step,
    end: ?End,
    open: bool,
    lost: bool,
    compiled: u64,
};
comptime {
    assert(splits(Record, RecordHead, "start", ?[]const u8, RecordTail));
    assert(splits(capsules.Outer, struct {}, "checkpoint", []const u8, capsules.OuterMetadata));
}

fn splits(
    comptime Whole: type,
    comptime Head: type,
    comptime name: []const u8,
    comptime Split: type,
    comptime Tail: type,
) bool {
    const whole = @typeInfo(Whole).@"struct";
    const head = @typeInfo(Head).@"struct";
    const tail = @typeInfo(Tail).@"struct";
    const at = head.field_names.len;
    if (whole.field_names.len != at + 1 + tail.field_names.len) return false;
    if (!std.mem.eql(u8, whole.field_names[at], name)) return false;
    if (whole.field_types[at] != Split) return false;
    for (head.field_names, head.field_types, 0..) |field, T, index| {
        if (!std.mem.eql(u8, whole.field_names[index], field)) return false;
        if (whole.field_types[index] != T) return false;
    }
    for (tail.field_names, tail.field_types, at + 1..) |field, T, index| {
        if (!std.mem.eql(u8, whole.field_names[index], field)) return false;
        if (whole.field_types[index] != T) return false;
    }
    return true;
}

pub const Start = struct {
    checkpoint: []u8,
    metadata: []u8,

    pub fn deinit(self: *Start, a: std.mem.Allocator) void {
        a.free(self.checkpoint);
        a.free(self.metadata);
        self.* = undefined;
    }

    pub fn split(a: std.mem.Allocator, outer: []const u8) !Start {
        var reader: data.wire.Reader = .{ .input = outer };
        const length = std.math.cast(usize, try reader.natural()) orelse
            return error.InvalidCapsule;
        if (length > outer.len - reader.position) return error.InvalidCapsule;
        const end = reader.position + length;
        const checkpoint = try a.dupe(u8, outer[reader.position..end]);
        errdefer a.free(checkpoint);
        return .{ .checkpoint = checkpoint, .metadata = try a.dupe(u8, outer[end..]) };
    }

    pub fn capsule(self: Start, a: std.mem.Allocator) ![]u8 {
        const bytes = try a.alloc(u8, try self.encodedLength());
        errdefer a.free(bytes);
        var writer: data.wire.Writer = .{ .output = bytes };
        try self.encode(&writer);
        assert(writer.position == bytes.len);
        return bytes;
    }

    fn encodedLength(self: Start) !usize {
        var measure: data.wire.Writer = .{};
        try self.encode(&measure);
        return measure.position;
    }

    fn encode(self: Start, output: *data.wire.Writer) !void {
        try output.natural(self.checkpoint.len);
        try output.put(self.checkpoint);
        try output.put(self.metadata);
    }

    fn encodeOptional(start: ?Start, output: *data.wire.Writer) !void {
        const present = start orelse return output.natural(0);
        try output.natural(1);
        try output.natural(try present.encodedLength());
        try present.encode(output);
    }
};

pub const Field = enum { result, work, outcome, checkpoint, trace, guest_work, event, end };
pub const Reason = enum { open, start, capture, restore, origin };
pub const Verdict = union(enum) {
    agreement: struct { key: Key, pair: ?Pair, steps: u64, compiled: u64 },
    mismatch: struct { key: Key, pair: ?Pair, step: u64, field: Field },
    incomplete: struct { key: Key, reason: Reason },
};

pub fn digest(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
}

fn encodedDigest(comptime T: type, scratch: std.mem.Allocator, value: T) !Digest {
    const bytes = try projection.encode(T, scratch, value);
    defer scratch.free(bytes);
    return digest(bytes);
}

pub fn physical(err: anyerror) bool {
    return runtime_types.resourceFailure(err) != null or
        err == error.TracePublicationBlocked or err == error.OutputBufferTooSmall;
}

pub fn read(a: std.mem.Allocator, bytes: []const u8) !projection.Owned(Record) {
    var decoded = try projection.decode(Record, a, bytes);
    errdefer decoded.deinit();
    if (!std.mem.eql(u8, decoded.value.contract, contract)) return error.InvalidCapsule;
    if (decoded.value.key.issuer == 0) return error.InvalidCapsule;
    if (decoded.value.pair) |pair| if (!std.mem.eql(u8, &pair.artifact, &decoded.value.artifact))
        return error.InvalidCapsule;
    _ = try decoded.value.capture();
    const canonical = try projection.encode(Record, a, decoded.value);
    defer a.free(canonical);
    if (!std.mem.eql(u8, canonical, bytes)) return error.InvalidCapsule;
    return decoded;
}

pub const Attempt = struct {
    arena: std.heap.ArenaAllocator,
    key: Key,
    started: bool = false,
    lost: bool = false,
    artifact: Digest = @splat(0),
    pair: ?Pair = null,
    start: ?Start = null,
    expected: ?ExpectedReply = null,
    reply: ?ExpectedReply = null,
    view: bool = false,
    transitions: u64 = 0,
    steps: std.ArrayList(Step) = .empty,
    compiled: u64 = 0,
    end: ?End = null,

    pub fn create(a: std.mem.Allocator, key: Key) !*Attempt {
        if (key.issuer == 0) return error.InvalidCapsule;
        const self = try a.create(Attempt);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(a), .key = key };
        return self;
    }

    pub fn adopt(a: std.mem.Allocator, bytes: []const u8) !*Attempt {
        var decoded = try read(a, bytes);
        defer decoded.deinit();
        const value = decoded.value;
        if (!value.open or value.start == null) return error.InvalidCapsule;
        const self = try create(a, value.key);
        errdefer self.destroy();
        const owned = self.arena.allocator();
        self.started = true;
        self.lost = value.lost;
        self.artifact = value.artifact;
        self.pair = value.pair;
        self.start = try Start.split(a, value.start.?);
        self.expected = value.expected;
        self.reply = value.reply;
        self.view = value.view;
        self.transitions = value.transitions;
        self.compiled = value.compiled;
        for (value.steps) |step| try self.steps.append(owned, try copyStep(owned, step));
        return self;
    }

    pub fn destroy(self: *Attempt) void {
        const a = self.arena.child_allocator;
        if (self.start) |*start| start.deinit(a);
        self.arena.deinit();
        a.destroy(self);
    }

    pub fn allocator(self: *Attempt) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn startAllocator(self: *Attempt) std.mem.Allocator {
        return self.arena.child_allocator;
    }

    pub fn note(self: *Attempt, step: Step) void {
        self.steps.append(self.allocator(), step) catch {
            self.lost = true;
        };
    }

    pub fn seal(self: *Attempt, output: std.mem.Allocator, open: bool) ![]u8 {
        assert(self.started);
        const scratch = output;
        const head = try projection.encode(RecordHead, scratch, .{
            .contract = contract,
            .key = self.key,
            .artifact = self.artifact,
            .pair = self.pair,
        });
        defer scratch.free(head);
        const tail = try projection.encode(RecordTail, scratch, .{
            .expected = self.expected,
            .reply = self.reply,
            .view = self.view,
            .transitions = self.transitions,
            .steps = self.steps.items,
            .end = self.end,
            .open = open,
            .lost = self.lost,
            .compiled = self.compiled,
        });
        defer scratch.free(tail);
        var measure: data.wire.Writer = .{};
        try Start.encodeOptional(self.start, &measure);
        const length = try std.math.add(usize, head.len, measure.position);
        const bytes = try output.alloc(u8, try std.math.add(usize, length, tail.len));
        errdefer output.free(bytes);
        var writer: data.wire.Writer = .{ .output = bytes };
        try writer.put(head);
        try Start.encodeOptional(self.start, &writer);
        try writer.put(tail);
        assert(writer.position == bytes.len);
        return bytes;
    }
};

fn copyStep(a: std.mem.Allocator, step: Step) !Step {
    var result = step;
    result.input = switch (step.input) {
        .publish => |value| .{ .publish = .{
            .control = try copyControl(a, value.control),
            .quantum = value.quantum,
            .checkpoint = value.checkpoint,
        } },
        .begin => |value| .{ .begin = .{
            .control = try copyControl(a, value.control),
            .quantum = value.quantum,
        } },
        .pump => .pump,
    };
    result.result = switch (step.result) {
        .refused => |name| .{ .refused = try a.dupe(u8, name) },
        .physical => |name| .{ .physical = try a.dupe(u8, name) },
        .published, .begun, .pumped => step.result,
    };
    return result;
}

pub fn copyControl(a: std.mem.Allocator, control: protocol.Control) !protocol.Control {
    return switch (control) {
        .none => .none,
        .resume_yield => .resume_yield,
        .reply => |bytes| .{ .reply = try a.dupe(u8, bytes) },
        .cancel => |reason| .{ .cancel = switch (reason) {
            .text => |text| .{ .text = try a.dupe(u8, text) },
            .bytes => |bytes| .{ .bytes = try a.dupe(u8, bytes) },
        } },
    };
}

pub fn failure(a: std.mem.Allocator, err: anyerror) !Result {
    const name = try a.dupe(u8, @errorName(err));
    return if (physical(err)) .{ .physical = name } else .{ .refused = name };
}

pub fn published(
    scratch: std.mem.Allocator,
    publication: *const residents.Publication,
) !Result {
    const outcome = switch (publication.outcome) {
        .record => |record| encoded: {
            const bytes = try protocol.encodeOwned(protocol.Outcome, scratch, record.record);
            defer scratch.free(bytes);
            break :encoded digest(bytes);
        },
        .encoded => |bytes| digest(bytes),
        .buffer => |bytes| digest(bytes),
    };
    const Output = @import("instrumentation.zig").Output;
    return .{ .published = .{
        .outcome = outcome,
        .checkpoint = if (publication.checkpoint) |receipt| digest(receipt.bytes()) else null,
        .trace = if (publication.trace) |trace| try encodedDigest(Output, scratch, trace) else null,
        .guest_work = publication.guest_work,
    } };
}

pub fn outcomeKind(encoded: []const u8) error{InvalidState}!Kind {
    if (encoded.len <= data.wire.header_length) return error.InvalidState;
    var reader: data.wire.Reader = .{ .input = encoded, .position = data.wire.header_length };
    const tag = reader.natural() catch return error.InvalidState;
    return std.enums.fromInt(Kind, tag) orelse error.InvalidState;
}

fn publicationKind(publication: *const residents.Publication) error{InvalidState}!Kind {
    return switch (publication.outcome) {
        .record => |record| std.meta.activeTag(record.record),
        .encoded => |bytes| outcomeKind(bytes),
        .buffer => |bytes| outcomeKind(bytes),
    };
}

pub fn pumped(scratch: std.mem.Allocator, progress: *const runtime.Session.Pump) !Result {
    return .{ .pumped = switch (progress.*) {
        .suspended => .suspended,
        .closed => .closed,
        .event => |event| .{
            .event = try encodedDigest(@import("service.zig").Event, scratch, event.value),
        },
    } };
}

const Cursor = struct {
    contract: []const u8,
    record: Digest,
    guest: Digest,
    artifact: Digest,
    next: u64,
    used: u64,
    trial: ?u64,
    state: residents.ReplayState,
};

pub const ReplayAuthority = struct {
    context: *anyopaque,
    verify: *const fn (*anyopaque, Digest) error{UnauthorizedCapsule}!void,
};

pub const Replayed = struct { verdict: ?Verdict, work: u64, measurement: ?Measurement };
pub const Advanced = struct {
    verdict: ?Verdict,
    work: u64,
    slice_work: u64,
    binding: Binding,
    end: ?End,
    next: u64,
    measured: usize,
};

const Sink = struct {
    storage: ?[]Measured,
    count: usize = 0,

    fn full(self: *const Sink) bool {
        const storage = self.storage orelse return false;
        return self.count == storage.len;
    }

    fn slot(self: *Sink, local: *Measured) *Measured {
        const storage = self.storage orelse return local;
        assert(self.count < storage.len);
        return &storage[self.count];
    }

    fn settle(self: *Sink) void {
        if (self.storage != null) self.count += 1;
    }
};

pub const Job = struct {
    allocator: std.mem.Allocator,
    record: projection.Owned(Record),
    prepared: runtime.Prepared,
    resident: residents.Resident = .{},
    next: usize = 0,
    used: u64 = 0,
    trial: ?u64 = null,

    record_digest: ?Digest = null,
    verdict: ?Verdict = null,
    end: ?End = null,
    invalid: bool = false,

    fn decode(a: std.mem.Allocator, source: *const runtime.Prepared, bytes: []const u8) !Job {
        var record = try read(a, bytes);
        errdefer record.deinit();
        var prepared = try source.clone();
        errdefer prepared.deinit();
        prepared.force_base = true;
        prepared.realization = .core;
        return .{
            .allocator = a,
            .record = record,
            .prepared = prepared,
        };
    }

    pub fn init(a: std.mem.Allocator, source: *const runtime.Prepared, bytes: []const u8) !Job {
        var job = try decode(a, source, bytes);
        errdefer job.discard();
        job.record_digest = digest(bytes);
        job.verdict = try job.begin();
        return job;
    }

    pub fn save(self: *Job, output: std.mem.Allocator) ![]u8 {
        if (self.invalid or self.verdict != null or !self.resident.live) return error.InvalidState;
        const record = self.record_digest orelse return error.InvalidState;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        return projection.encode(Cursor, output, .{
            .contract = "kosmos.certification-cursor/1",
            .record = record,
            .guest = (try self.prepared.guest.admitted()).identity(),
            .artifact = try self.prepared.runtime.identity(),
            .next = self.next,
            .used = self.used,
            .trial = self.trial,
            .state = try self.resident.replayState(scratch.allocator()),
        });
    }

    pub fn restore(
        a: std.mem.Allocator,
        source: *const runtime.Prepared,
        bytes: []const u8,
        cursor: []const u8,
        authority: ReplayAuthority,
    ) !Job {
        try authority.verify(authority.context, digest(cursor));
        var saved = try projection.decode(Cursor, a, cursor);
        defer saved.deinit();
        const value = saved.value;
        const recorded = digest(bytes);
        if (!std.mem.eql(u8, value.contract, "kosmos.certification-cursor/1") or
            !std.mem.eql(u8, &value.record, &recorded) or
            !std.mem.eql(u8, &value.guest, &(try source.guest.admitted()).identity()) or
            !std.mem.eql(u8, &value.artifact, &(try source.runtime.identity())))
            return error.InvalidCapsule;
        var job = try decode(a, source, bytes);
        errdefer job.discard();
        if (value.next > job.record.value.steps.len) return error.InvalidCapsule;
        job.resident = try residents.Resident.restoreReplayState(a, &job.prepared, value.state);
        job.next = @intCast(value.next);
        job.used = value.used;
        job.trial = value.trial;
        job.record_digest = recorded;
        return job;
    }

    pub fn discard(self: *Job) void {
        self.release();
    }

    noinline fn release(self: *Job) void {
        if (self.resident.live) self.resident.discard();
        self.prepared.deinit();
        self.record.deinit();
        self.* = undefined;
    }

    fn incomplete(self: *const Job, reason: Reason) Verdict {
        return .{ .incomplete = .{ .key = self.record.value.key, .reason = reason } };
    }

    fn begin(self: *Job) !?Verdict {
        const record = &self.record.value;
        const capture = try record.capture();
        if (capture == .incomplete) return self.incomplete(capture.incomplete);
        const start = record.start orelse return self.incomplete(.start);
        if (!std.mem.eql(u8, &record.artifact, &(try self.prepared.runtime.identity())))
            return self.incomplete(.origin);
        self.resident = self.open(start) catch |err| {
            if (physical(err)) return err;
            return self.incomplete(.restore);
        };
        return null;
    }

    pub fn nextWork(self: *const Job) !u64 {
        if (self.invalid) return error.InvalidState;
        if (self.verdict != null or self.next == self.record.value.steps.len) return 0;
        const step = self.record.value.steps[self.next];
        if (step.result == .physical) return 0;
        const estimated = self.trial orelse (step.work +| 1);
        return @min(step.grant orelse std.math.maxInt(u64), estimated);
    }

    pub fn position(self: *const Job) !Position {
        if (self.invalid) return error.InvalidState;
        return .{ .next = self.next, .steps = self.record.value.steps.len };
    }

    pub fn advance(self: *Job, budget: u64, storage: ?[]Measured) !Advanced {
        if (self.invalid) return error.InvalidState;
        errdefer self.invalid = true;
        const steps = self.record.value.steps;
        var sink: Sink = .{ .storage = storage };
        var left = budget;
        var spent: u64 = 0;
        while (self.verdict == null and self.next < steps.len and left > 0) {
            const step = steps[self.next];
            if (step.result != .physical and sink.full()) break;
            const bound = try self.nextWork();
            if (left < budget and bound > left) break;
            const work = try self.advanceStep(step, bound, &sink);
            spent = try std.math.add(u64, spent, work);
            left -|= @max(1, work);
        }
        if (self.verdict == null and self.next == steps.len) self.verdict = try self.finish();
        if (self.verdict != null) self.invalid = true;
        return .{
            .verdict = self.verdict,
            .work = self.used,
            .slice_work = spent,
            .binding = .{ .capture = self.record_digest.?, .key = self.record.value.key },
            .end = self.end,
            .next = self.next,
            .measured = sink.count,
        };
    }

    fn advanceStep(self: *Job, step: Step, bound: u64, sink: *Sink) !u64 {
        if (step.result == .physical) {
            self.next += 1;
            return 0;
        }
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const limited = step.grant == null or bound < step.grant.?;
        const before = if (limited) try self.resident.replayState(arena) else null;
        var fuel: Fuel = .{ .remaining = bound, .missing_grant = step.grant == null };
        var local: Measured = undefined;
        const measured = sink.slot(&local);
        try self.measure(arena, step, &fuel, measured);
        if (limited and fuel.work == bound and interrupted(measured.result)) {
            if (bound == std.math.maxInt(u64)) return error.Overflow;
            self.resident.discard();
            self.resident = try residents.Resident.restoreReplayState(
                self.allocator,
                &self.prepared,
                before.?,
            );
            self.trial = @max(1, bound *| 2);
        } else self.settle(step, measured, sink);
        return fuel.work;
    }

    fn measure(
        self: *Job,
        arena: std.mem.Allocator,
        step: Step,
        fuel: *Fuel,
        out: *Measured,
    ) !void {
        out.* = .{
            .step = self.next,
            .grant = step.grant,
            .work = 0,
            .result = .begun,
            .kind = null,
        };
        try execute(&self.resident, arena, step.input, fuel, out);
        out.work = fuel.work;
        assert(out.result != .physical);
    }

    fn interrupted(actual: Result) bool {
        return switch (actual) {
            .pumped => |progress| progress == .suspended,
            .refused => |name| std.mem.eql(u8, name, "BaseAllowanceExhausted"),
            else => false,
        };
    }

    fn settle(self: *Job, step: Step, measured: *const Measured, sink: *Sink) void {
        assert(measured.step == self.next);
        self.used +|= measured.work;
        if (compare(step, measured)) |field| self.verdict = self.mismatch(self.next, field);
        self.next += 1;
        self.trial = null;
        sink.settle();
    }

    pub fn once(
        a: std.mem.Allocator,
        source: *const runtime.Prepared,
        bytes: []const u8,
        budget: u64,
        measure_output: ?std.mem.Allocator,
    ) !Replayed {
        var job = try decode(a, source, bytes);
        defer job.discard();
        const begun = try job.begin();
        const output = measure_output orelse {
            var sink: Sink = .{ .storage = null };
            const verdict = begun orelse try job.run(budget, &sink);
            return .{ .verdict = verdict, .work = job.used, .measurement = null };
        };
        const length = if (begun == null) job.record.value.steps.len else 0;
        const storage = try output.alloc(Measured, length);
        errdefer output.free(storage);
        var sink: Sink = .{ .storage = storage };
        const verdict = begun orelse try job.run(budget, &sink);
        return .{ .verdict = verdict, .work = job.used, .measurement = .{
            .binding = .{ .capture = digest(bytes), .key = job.record.value.key },
            .end = job.end,
            .next = job.next,
            .steps = storage,
            .count = sink.count,
        } };
    }

    fn run(self: *Job, budget: u64, sink: *Sink) !?Verdict {
        const steps = self.record.value.steps;
        while (self.next < steps.len) {
            if (self.used >= budget) return null;
            const step = steps[self.next];
            if (step.result == .physical) {
                self.next += 1;
                continue;
            }
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            var fuel: Fuel = .{ .remaining = step.grant };
            var local: Measured = undefined;
            const measured = sink.slot(&local);
            try self.measure(scratch.allocator(), step, &fuel, measured);
            self.settle(step, measured, sink);
            if (self.verdict) |verdict| return verdict;
        }
        return try self.finish();
    }

    fn finish(self: *Job) !Verdict {
        const record = &self.record.value;
        const capture = try record.capture();
        if (capture == .incomplete) return self.incomplete(capture.incomplete);
        const actual = self.resident.certificationEnd() catch |err| {
            if (physical(err)) return err;
            return self.mismatch(record.steps.len, .end);
        };
        self.end = actual;
        if (!std.meta.eql(actual, capture.closed)) return self.mismatch(record.steps.len, .end);
        return .{ .agreement = .{
            .key = record.key,
            .pair = record.pair,
            .steps = record.steps.len,
            .compiled = record.compiled,
        } };
    }

    fn mismatch(self: *const Job, step: usize, field: Field) Verdict {
        const record = &self.record.value;
        return .{ .mismatch = .{
            .key = record.key,
            .pair = record.pair,
            .step = step,
            .field = field,
        } };
    }

    fn open(self: *Job, start: []const u8) !residents.Resident {
        const record = &self.record.value;
        var parts = try projection.decode(capsules.Outer, self.allocator, start);
        defer parts.deinit();
        const prepared = &self.prepared;
        var resident = try residents.Resident.restoreOuter(
            self.allocator,
            prepared,
            parts.value,
            record.transitions,
        );
        errdefer resident.discard();
        try resident.installStart(record.expected, record.reply, record.view);
        return resident;
    }
};

fn execute(
    resident: *residents.Resident,
    a: std.mem.Allocator,
    input: Input,
    fuel: *Fuel,
    out: *Measured,
) !void {
    switch (input) {
        .publish => |value| {
            var publication = resident.publishWithFuel(.{ .encoded = a }, value.control, .{
                .quantum = value.quantum,
                .checkpoint = value.checkpoint,
            }, fuel) catch |err| return refusal(err, out);
            defer publication.deinit();
            out.kind = try publicationKind(&publication);
            out.result = try published(a, &publication);
        },
        .begin => |value| {
            resident.beginAdvanceWithFuel(value.control, value.quantum, fuel) catch |err|
                return refusal(err, out);
            out.result = .begun;
        },
        .pump => {
            var progress = resident.pumpWithFuel(fuel) catch |err| return refusal(err, out);
            defer progress.deinit();
            out.result = try pumped(a, &progress);
        },
    }
}

fn refusal(err: anyerror, out: *Measured) !void {
    if (physical(err)) return err;
    out.result = .{ .refused = @errorName(err) };
}

fn compare(expected: Step, measured: *const Measured) ?Field {
    const actual = measured.result;
    const work = measured.work;
    if (std.meta.activeTag(expected.result) != std.meta.activeTag(actual)) return .result;
    switch (expected.result) {
        .refused => |name| if (!std.mem.eql(u8, name, actual.refused)) return .result,
        .physical => unreachable,
        .begun => {},
        .published => |value| {
            const other = actual.published;
            if (!std.mem.eql(u8, &value.outcome, &other.outcome)) return .outcome;
            if (!same(value.checkpoint, other.checkpoint)) return .checkpoint;
            if (!same(value.trace, other.trace)) return .trace;
            if (value.guest_work != other.guest_work) return .guest_work;
        },
        .pumped => |value| {
            const other = actual.pumped;
            if (std.meta.activeTag(value) != std.meta.activeTag(other)) return .event;
            if (value == .event and !std.mem.eql(u8, &value.event, &other.event)) return .event;
        },
    }
    if (expected.work != work) return .work;
    return null;
}

fn same(left: ?Digest, right: ?Digest) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, &left.?, &right.?);
}
