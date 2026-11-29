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

pub const contract = "kosmos.certification/1";
pub const Digest = [32]u8;
pub const Key = struct { issuer: u64, sequence: u64 };
pub const Pair = struct { artifact: Digest, compiler: Digest, code: Digest };
pub const Mode = invocation.CheckpointMode;

pub const Input = union(enum) {
    publish: struct { control: protocol.Control, quantum: ?u64, checkpoint: Mode },
    begin: struct { control: protocol.Control, quantum: u64 },
    pump,
};
pub const Published = struct {
    outcome: []const u8,
    checkpoint: ?[]const u8,
    trace: ?[]const u8,
    guest_work: u64,
};
pub const Pumped = union(enum) { suspended, closed, event: []const u8 };
pub const Result = union(enum) {
    refused: []const u8,
    physical: []const u8,
    published: Published,
    begun,
    pumped: Pumped,
};
pub const Step = struct { input: Input, grant: ?u64, work: u64, result: Result };
pub const Record = struct {
    contract: []const u8,
    key: Key,
    pair: ?Pair,
    start: ?[]const u8,
    expected: ?ExpectedReply,
    reply: ?ExpectedReply,
    view: bool,
    transitions: u64,
    steps: []const Step,
    end: ?[]const u8,
    open: bool,
    lost: bool,
    compiled: u64,
};

pub const Field = enum { result, work, outcome, checkpoint, trace, guest_work, event, end };
pub const Reason = enum { open, start, capture, restore, origin };
pub const Verdict = union(enum) {
    agreement: struct { key: Key, pair: ?Pair, steps: u64, compiled: u64 },
    mismatch: struct { key: Key, pair: Pair, step: u64, field: Field },
    incomplete: struct { key: Key, reason: Reason },
};

pub fn digest(bytes: []const u8) Digest {
    var result: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &result, .{});
    return result;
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
    pair: ?Pair = null,
    start: ?[]const u8 = null,
    expected: ?ExpectedReply = null,
    reply: ?ExpectedReply = null,
    view: bool = false,
    transitions: u64 = 0,
    steps: std.ArrayList(Step) = .empty,
    compiled: u64 = 0,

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
        self.pair = value.pair;
        self.start = try owned.dupe(u8, value.start.?);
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
        self.arena.deinit();
        a.destroy(self);
    }

    pub fn allocator(self: *Attempt) std.mem.Allocator {
        return self.arena.allocator();
    }

    pub fn note(self: *Attempt, step: Step) void {
        self.steps.append(self.allocator(), step) catch {
            self.lost = true;
        };
    }

    pub fn seal(self: *Attempt, output: std.mem.Allocator, end: ?[]const u8, open: bool) ![]u8 {
        assert(self.started);
        return projection.encode(Record, output, .{
            .contract = contract,
            .key = self.key,
            .pair = self.pair,
            .start = self.start,
            .expected = self.expected,
            .reply = self.reply,
            .view = self.view,
            .transitions = self.transitions,
            .steps = self.steps.items,
            .end = end,
            .open = open,
            .lost = self.lost,
            .compiled = self.compiled,
        });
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
        .published => |value| .{ .published = .{
            .outcome = try a.dupe(u8, value.outcome),
            .checkpoint = if (value.checkpoint) |bytes| try a.dupe(u8, bytes) else null,
            .trace = if (value.trace) |bytes| try a.dupe(u8, bytes) else null,
            .guest_work = value.guest_work,
        } },
        .begun => .begun,
        .pumped => |value| .{ .pumped = switch (value) {
            .suspended => .suspended,
            .closed => .closed,
            .event => |bytes| .{ .event = try a.dupe(u8, bytes) },
        } },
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
    a: std.mem.Allocator,
    publication: *const residents.Publication,
) !Result {
    const outcome = switch (publication.outcome) {
        .record => |record| try protocol.encodeOwned(protocol.Outcome, a, record.record),
        .encoded => |bytes| try a.dupe(u8, bytes),
        .buffer => |bytes| try a.dupe(u8, bytes),
    };
    const Output = @import("instrumentation.zig").Output;
    return .{ .published = .{
        .outcome = outcome,
        .checkpoint = if (publication.checkpoint) |receipt|
            try a.dupe(u8, receipt.bytes())
        else
            null,
        .trace = if (publication.trace) |trace| try projection.encode(Output, a, trace) else null,
        .guest_work = publication.guest_work,
    } };
}

pub fn pumped(a: std.mem.Allocator, progress: *const runtime.Session.Pump) !Result {
    return .{ .pumped = switch (progress.*) {
        .suspended => .suspended,
        .closed => .closed,
        .event => |event| .{
            .event = try projection.encode(@import("service.zig").Event, a, event.value),
        },
    } };
}

pub const Job = struct {
    allocator: std.mem.Allocator,
    record: projection.Owned(Record),
    prepared: runtime.Prepared,
    resident: residents.Resident = .{},
    next: usize = 0,
    used: u64 = 0,

    pub fn init(a: std.mem.Allocator, source: *const runtime.Prepared, bytes: []const u8) !Job {
        var record = try read(a, bytes);
        errdefer record.deinit();
        var prepared = try source.clone();
        errdefer prepared.deinit();
        prepared.force_base = true;
        prepared.realization = .core;
        return .{ .allocator = a, .record = record, .prepared = prepared };
    }

    pub fn deinit(self: *Job) void {
        if (self.resident.live) self.resident.discard();
        self.prepared.deinit();
        self.record.deinit();
        self.* = undefined;
    }

    fn incomplete(self: *const Job, reason: Reason) Verdict {
        return .{ .incomplete = .{ .key = self.record.value.key, .reason = reason } };
    }

    pub fn run(self: *Job, budget: u64) !?Verdict {
        const record = &self.record.value;
        if (record.open) return self.incomplete(.open);
        if (record.lost) return self.incomplete(.capture);
        const start = record.start orelse return self.incomplete(.start);
        if (!self.resident.live) {
            if (record.pair) |pair| if (!std.mem.eql(
                u8,
                &pair.artifact,
                &(try self.prepared.runtime.identity()),
            )) return self.incomplete(.origin);
            self.resident = self.open(start) catch |err| {
                if (physical(err)) return err;
                return self.incomplete(.restore);
            };
        }
        while (self.next < record.steps.len) {
            if (self.used >= budget) return null;
            const index = self.next;
            self.next += 1;
            const expected = record.steps[index];
            if (expected.result == .physical) continue;
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            var fuel: Fuel = .{ .remaining = expected.grant };
            const actual = try execute(&self.resident, scratch.allocator(), expected.input, &fuel);
            self.used +|= fuel.work;
            if (compare(expected, actual, fuel.work)) |field| return self.mismatch(index, field);
        }
        if (record.end) |end| {
            const actual = self.resident.outerCheckpoint(self.allocator) catch |err| {
                if (physical(err)) return err;
                return self.mismatch(record.steps.len, .end);
            };
            defer self.allocator.free(actual);
            if (!std.mem.eql(u8, actual, end)) return self.mismatch(record.steps.len, .end);
        }
        return .{ .agreement = .{
            .key = record.key,
            .pair = record.pair,
            .steps = record.steps.len,
            .compiled = record.compiled,
        } };
    }

    fn mismatch(self: *const Job, step: usize, field: Field) Verdict {
        const record = &self.record.value;
        const pair = record.pair orelse return self.incomplete(.origin);
        return .{ .mismatch = .{ .key = record.key, .pair = pair, .step = step, .field = field } };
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
) !Result {
    switch (input) {
        .publish => |value| {
            var publication = resident.publishWithFuel(.{ .encoded = a }, value.control, .{
                .quantum = value.quantum,
                .checkpoint = value.checkpoint,
            }, fuel) catch |err| return refusal(a, err);
            defer publication.deinit();
            return published(a, &publication);
        },
        .begin => |value| {
            resident.beginAdvanceWithFuel(value.control, value.quantum, fuel) catch |err|
                return refusal(a, err);
            return .begun;
        },
        .pump => {
            var progress = resident.pumpWithFuel(fuel) catch |err| return refusal(a, err);
            defer progress.deinit();
            return pumped(a, &progress);
        },
    }
}

fn refusal(a: std.mem.Allocator, err: anyerror) !Result {
    if (physical(err)) return err;
    return failure(a, err);
}

fn compare(expected: Step, actual: Result, work: u64) ?Field {
    if (std.meta.activeTag(expected.result) != std.meta.activeTag(actual)) return .result;
    switch (expected.result) {
        .refused => |name| if (!std.mem.eql(u8, name, actual.refused)) return .result,
        .physical => unreachable,
        .begun => {},
        .published => |value| {
            const other = actual.published;
            if (!std.mem.eql(u8, value.outcome, other.outcome)) return .outcome;
            if (!same(value.checkpoint, other.checkpoint)) return .checkpoint;
            if (!same(value.trace, other.trace)) return .trace;
            if (value.guest_work != other.guest_work) return .guest_work;
        },
        .pumped => |value| {
            const other = actual.pumped;
            if (std.meta.activeTag(value) != std.meta.activeTag(other)) return .event;
            if (value == .event and !std.mem.eql(u8, value.event, other.event)) return .event;
        },
    }
    if (expected.work != work) return .work;
    return null;
}

fn same(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}
