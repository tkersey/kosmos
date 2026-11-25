const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const Lockstep = @import("lockstep.zig").Lockstep;
const direct = @import("session.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const workloads = @import("../semantic_workloads.zig");
const Resident = @import("../interpreter_v2/resident.zig").Resident;
const protocol = data.invocation;
const a = std.testing.allocator;
const cuts_max = 4096;

const Drive = struct { quantum: ?u64, restore_every: usize };
const drives = [_]Drive{
    .{ .quantum = null, .restore_every = 1 },
    .{ .quantum = 256, .restore_every = 1 },
    .{ .quantum = 1, .restore_every = 7 },
};

fn replyTo(execution: anytype, sample: usize) ![]u8 {
    var pending = try execution.pendingRequest(a);
    defer pending.deinit();
    const request = try protocol.encodeOwned(protocol.Request, a, pending.request);
    defer a.free(request);
    return workloads.reply(a, request, sample);
}

fn advance(execution: *Lockstep, drive: Drive, sample: usize) !bool {
    switch (try execution.run(drive.quantum)) {
        .progressed => {},
        .yielded => try execution.resumeYield(),
        .requested => {
            const answer = try replyTo(execution, sample);
            defer a.free(answer);
            try execution.answer(answer);
        },
        .completed, .failed, .cancelled => return false,
    }
    return true;
}

fn driveLockstep(
    prepared: *const core.Prepared,
    input: []const u8,
    drive: Drive,
    sample: usize,
) !usize {
    var execution = try Lockstep.start(a, prepared, input);
    defer execution.deinit();
    for (0..cuts_max) |cut| {
        if (!try advance(&execution, drive, sample)) return cut + 1;
        if (cut % drive.restore_every != 0) continue;
        const saved = try execution.checkpoint(a);
        defer a.free(saved);
        var restored = try Lockstep.restore(a, prepared, saved);
        std.mem.swap(Lockstep, &execution, &restored);
        restored.deinit();
    }
    return error.TooManyCuts;
}

test "economy workloads run in lockstep at every cut and restore across realizations" {
    for (std.meta.tags(workloads.Workload)) |kind| {
        const image = try workloads.image(a, kind);
        defer a.free(image);
        var prepared = try core.Prepared.init(a, image);
        defer prepared.deinit();
        for (0..3) |sample| {
            const input = try workloads.arguments(a, kind, sample);
            defer a.free(input);
            for (drives) |drive| _ = try driveLockstep(&prepared, input, drive, sample);
        }
    }
}

test "residents publish identical outcomes and receipts on every realization" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var outcomes: [3][]u8 = undefined;
    inline for (.{ .core, .direct, .lockstep }, 0..) |realization, index| {
        var prepared = try core.Prepared.initRealization(a, image, realization);
        defer prepared.deinit();
        outcomes[index] = try publishAll(&prepared, input, null);
    }
    defer for (outcomes) |bytes| a.free(bytes);
    try std.testing.expectEqualSlices(u8, outcomes[0], outcomes[1]);
    try std.testing.expectEqualSlices(u8, outcomes[0], outcomes[2]);
}

fn publishAll(
    prepared: *const core.Prepared,
    input: []const u8,
    statistics: ?*runtime_types.Statistics,
) ![]u8 {
    var resident = try Resident.start(a, prepared, input);
    defer if (resident.live) closeResident(&resident);
    try resident.setStatistics(statistics);
    var transcript: std.ArrayList(u8) = .empty;
    errdefer transcript.deinit(a);
    var control: protocol.Control = .none;
    var reply: ?[]u8 = null;
    defer if (reply) |bytes| a.free(bytes);
    for (0..cuts_max) |_| {
        var publication = try resident.publish(.{ .encoded = a }, control, .{
            .quantum = 5,
            .checkpoint = .receipt,
        });
        defer publication.deinit();
        try transcript.appendSlice(a, publication.outcome.encoded);
        if (publication.checkpoint) |receipt| try transcript.appendSlice(a, receipt.bytes());
        var decoded = try protocol.decode(protocol.Outcome, a, publication.outcome.encoded);
        defer decoded.deinit();
        if (reply) |bytes| a.free(bytes);
        reply = null;
        control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| blk: {
                reply = try workloads.reply(a, pending.request, 0);
                break :blk .{ .reply = reply.? };
            },
            else => return transcript.toOwnedSlice(a),
        };
    }
    return error.TooManyCuts;
}

const certification = @import("certification.zig");

const Recorded = struct {
    steps: std.ArrayList(certification.Step) = .empty,
    replies: std.ArrayList([]u8) = .empty,
    start: []u8,
    end: ?[]u8 = null,
    work: u64 = 0,

    fn deinit(self: *Recorded) void {
        for (self.replies.items) |bytes| a.free(bytes);
        self.replies.deinit(a);
        self.steps.deinit(a);
        a.free(self.start);
        if (self.end) |bytes| a.free(bytes);
    }
};

fn recordDirect(resident: *Resident, publications: usize) !Recorded {
    var recorded: Recorded = .{ .start = try resident.checkpoint(a) };
    errdefer recorded.deinit();
    var control: protocol.Control = .none;
    for (0..publications) |_| {
        var publication = try resident.publish(.{ .encoded = a }, control, .{ .quantum = 3 });
        defer publication.deinit();
        try recorded.steps.append(a, .{ .control = control, .quantum = 3 });
        recorded.work += publication.guest_work;
        var decoded = try protocol.decode(protocol.Outcome, a, publication.outcome.encoded);
        defer decoded.deinit();
        control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| blk: {
                const reply = try workloads.reply(a, pending.request, 0);
                try recorded.replies.append(a, reply);
                break :blk .{ .reply = reply };
            },
            else => break,
        };
    }
    recorded.end = try resident.checkpoint(a);
    return recorded;
}

test "certification replays a direct segment on the core and fences a mismatch" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .direct);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, input);
    defer if (resident.live) closeResident(&resident);
    var recorded = try recordDirect(&resident, 4);
    defer recorded.deinit();
    const certificate = try resident.certify(.{
        .start = recorded.start,
        .steps = recorded.steps.items,
        .end = recorded.end.?,
        .guest_work = recorded.work,
    });
    try std.testing.expectEqual(recorded.work, certificate.guest_work);
    const shortened = recorded.steps.items[0 .. recorded.steps.items.len - 1];
    try std.testing.expectError(error.CertificationMismatch, resident.certify(.{
        .start = recorded.start,
        .steps = shortened,
        .end = recorded.end.?,
    }));
    try std.testing.expectError(error.CertificationFenced, resident.checkpoint(a));
    try std.testing.expectError(error.CertificationFenced, resident.close());
    try resident.abandonFenced();
    var fallback = try core.Prepared.initRealization(a, image, .core);
    defer fallback.deinit();
    var resumed = try Resident.restore(a, &fallback, recorded.start);
    try std.testing.expectEqual(.core, try resumed.realization());
    const recovered = try driveToEnd(&resumed);
    defer a.free(recovered);
    var uninterrupted = try Resident.start(a, &prepared, input);
    const expected = try driveToEnd(&uninterrupted);
    defer a.free(expected);
    try std.testing.expectEqualSlices(u8, expected, recovered);
}

fn driveToEnd(resident: *Resident) ![]u8 {
    var control: protocol.Control = .none;
    var reply: ?[]u8 = null;
    defer if (reply) |bytes| a.free(bytes);
    for (0..cuts_max) |_| {
        const encoded = try resident.driveEncoded(a, control, .{ .quantum = 2 });
        errdefer a.free(encoded);
        var decoded = try protocol.decode(protocol.Outcome, a, encoded);
        defer decoded.deinit();
        if (reply) |bytes| a.free(bytes);
        reply = null;
        control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| blk: {
                reply = try workloads.reply(a, pending.request, 0);
                break :blk .{ .reply = reply.? };
            },
            else => {
                try resident.close();
                return encoded;
            },
        };
        a.free(encoded);
    }
    return error.TooManyCuts;
}

const fuzz = @import("fuzz.zig");
const pinned_seeds = 256;

test "generated guest programs and controls agree in lockstep for pinned seeds" {
    var totals: fuzz.Summary = .{};
    for (1..pinned_seeds + 1) |seed| {
        var program = try fuzz.generate(a, seed);
        defer program.deinit(a);
        var prepared = try core.Prepared.init(a, program.image);
        defer prepared.deinit();
        const summary = try fuzz.drive(a, &prepared, program.arguments, seed);
        totals.cuts += summary.cuts;
        totals.requests += summary.requests;
        totals.rejections += summary.rejections;
        totals.completed += summary.completed;
        totals.failed += summary.failed;
        totals.cancelled += summary.cancelled;
    }
    std.debug.print("fuzz totals {any}\n", .{totals});
    try std.testing.expect(totals.requests != 0);
    try std.testing.expect(totals.rejections != 0);
}

fn closeResident(resident: *Resident) void {
    resident.close() catch |err| std.debug.panic("{s}", .{@errorName(err)});
}

test "a direct resident falls back to the core at a guest cut for core-only operations" {
    const image = try workloads.image(a, .long_cleanup);
    defer a.free(image);
    const input = try workloads.arguments(a, .long_cleanup, 0);
    defer a.free(input);
    var reference_prepared = try core.Prepared.initRealization(a, image, .core);
    defer reference_prepared.deinit();
    var reference = try Resident.start(a, &reference_prepared, input);
    const expected = try driveToEnd(&reference);
    defer a.free(expected);
    var prepared = try core.Prepared.initRealization(a, image, .direct);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, input);
    defer if (resident.live) closeResident(&resident);
    const first = try resident.driveEncoded(a, .none, .{ .quantum = 7 });
    a.free(first);
    try std.testing.expectEqual(.direct, try resident.realization());
    _ = try resident.runtimeBinding();
    try std.testing.expectEqual(.core, try resident.realization());
    const recovered = try driveToEnd(&resident);
    defer a.free(recovered);
    try std.testing.expectEqualSlices(u8, expected, recovered);
}

const Author = @import("../semantic/author.zig").Author;
const elements_max = 512;

fn sequenceSum() ![]u8 {
    const horos = @import("horos");
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const items = try b.schema(.{ .seq = e.integer });
    const loop = try b.declare(&.{ items, e.integer, e.integer }, e.integer, &.{}, &.{});
    const length = try b.primitive(e.integer, .sequence_length, &.{try e.param(loop, 0)}, 0);
    const element = try e.required(try e.param(loop, 0), try e.param(loop, 1));
    try b.define(loop, try e.when(
        try e.binary(.equal, try e.param(loop, 1), length),
        try b.pure(try e.param(loop, 2)),
        try e.call(loop, &.{
            try e.param(loop, 0),
            try e.binary(.integer_add, try e.param(loop, 1), e.one),
            try e.binary(.integer_bit_xor, try e.param(loop, 2), element),
        }),
    ));
    const entry = try b.declare(&.{items}, e.integer, &.{}, &.{});
    try b.define(entry, try e.call(loop, &.{ try e.param(entry, 0), e.zero, e.zero }));
    return encodeModule(&b, entry, e.unit);
}

fn encodeModule(b: anytype, entry: data.program.Id, unit: data.program.Id) ![]u8 {
    var compiled = try @import("horos").source.lower(a, b.module(entry, unit));
    defer compiled.deinit();
    const image = try a.alloc(u8, try data.program_image.encodedLength(compiled.program));
    errdefer a.free(image);
    _ = try compiled.encode(a, image);
    return image;
}

fn encodedIntegers(count: usize, padded: bool) ![]u8 {
    var size: data.wire.Writer = .{};
    try size.natural(count);
    if (padded) try size.natural(0);
    const input = try a.alloc(u8, size.position + count * 8);
    errdefer a.free(input);
    var writer: data.wire.Writer = .{ .output = input };
    try writer.natural(count);
    for (0..count) |index| try writer.fixed(u64, index *% 0x9e3779b97f4a7c15);
    if (padded) try writer.natural(0);
    return input;
}

test "direct element access over an encoded collection decodes each element position once" {
    const image = try sequenceSum();
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const input = try encodedIntegers(elements_max, false);
    defer a.free(input);
    var execution = try Lockstep.start(a, &prepared, input);
    defer execution.deinit();
    for (0..cuts_max) |_| if (try execution.run(256) != .progressed) break;
    try std.testing.expect(try execution.observe() == .completed);
    try std.testing.expectEqual(elements_max - 1, execution.candidate.offsets.scans);
}

const artifact = @import("../semantic/artifact.zig");
const Execution = @import("../interpreter_v2/execution.zig").Execution;
const DirectSession = @import("session.zig").Session;
const qualification = @import("qualification.zig");
const direct_realizations = [_]core.Realization{ .direct, .lockstep };

fn rewrittenRuntime() !artifact.Admitted {
    const bytes = try @import("../semantic/compiler.zig").compile(a, .{
        .horos_package = "rewritten-interpreter",
        .hooks = .{ .control = true },
    });
    defer a.free(bytes);
    return artifact.Admitted.init(a, bytes, artifact.digest(bytes));
}

fn coreCut(prepared: *const core.Prepared, input: []const u8) ![]u8 {
    var execution = try Execution.start(a, prepared, input);
    defer execution.deinit();
    try std.testing.expectEqual(.core, execution.realization());
    _ = try execution.run(3);
    try std.testing.expect(execution.realized.core.trace() != null);
    return execution.checkpoint(a);
}

fn expectRefused(
    allocator: std.mem.Allocator,
    prepared: *const core.Prepared,
    input: []const u8,
    saved: []const u8,
) !void {
    const refused = error.RealizationUnqualified;
    try std.testing.expectError(refused, DirectSession.start(allocator, prepared, input));
    try std.testing.expectError(refused, DirectSession.restore(allocator, prepared, saved));
    try std.testing.expectError(refused, Lockstep.start(allocator, prepared, input));
    try std.testing.expectError(refused, Lockstep.restore(allocator, prepared, saved));
    try std.testing.expectError(refused, Execution.start(allocator, prepared, input));
    try std.testing.expectError(refused, Execution.restore(allocator, prepared, saved));
    try std.testing.expectError(refused, Resident.start(allocator, prepared, input));
    try std.testing.expectError(refused, Resident.restore(allocator, prepared, saved));
}

fn expectCertificationRefused(prepared: *const core.Prepared, input: []const u8) !void {
    var resident = try Resident.start(a, prepared, input);
    defer if (resident.live) closeResident(&resident);
    var recorded = try recordDirect(&resident, 2);
    defer recorded.deinit();
    try std.testing.expectError(error.RealizationUnqualified, resident.certify(.{
        .start = recorded.start,
        .steps = recorded.steps.items,
        .end = recorded.end.?,
        .guest_work = recorded.work,
    }));
    const completed = try driveToEnd(&resident);
    a.free(completed);
}

test "an interpreter artifact other than the qualified core runs only on the core" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var rewritten = try rewrittenRuntime();
    defer rewritten.deinit();
    var prepared = try core.Prepared.initWithRuntime(a, image, &rewritten);
    defer prepared.deinit();
    try std.testing.expectEqual(.core, prepared.realization);
    const saved = try coreCut(&prepared, input);
    defer a.free(saved);
    for (direct_realizations) |selected| {
        prepared.realization = selected;
        try expectRefused(a, &prepared, input, saved);
        var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try expectRefused(exhausted.allocator(), &prepared, input, saved);
        try std.testing.expect(!exhausted.has_induced_failure);
    }
    prepared.realization = .core;
    try expectCertificationRefused(&prepared, input);
    var resumed = try Resident.restore(a, &prepared, saved);
    defer if (resumed.live) closeResident(&resumed);
    try std.testing.expectEqual(.core, try resumed.realization());
    const completed = try driveToEnd(&resumed);
    a.free(completed);
}

test "the builtin core still runs the direct and lockstep realizations" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    for (direct_realizations) |selected| {
        var prepared = try core.Prepared.initRealization(a, image, selected);
        defer prepared.deinit();
        var execution = try Execution.start(a, &prepared, input);
        defer execution.deinit();
        try std.testing.expectEqual(selected, execution.realization());
        _ = try execution.run(3);
        const saved = try execution.checkpoint(a);
        defer a.free(saved);
        var restored = try Execution.restore(a, &prepared, saved);
        defer restored.deinit();
        try std.testing.expectEqual(selected, restored.realization());
    }
}

test "the direct engine pins the packaged semantic core it is qualified against" {
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    const pinned = &qualification.artifact_sha256;
    try std.testing.expectEqualSlices(u8, pinned, &prepared.runtime.identity());
    try std.testing.expectEqualSlices(u8, pinned, &prepared.runtime.core.?.identity);
    const builtin = @import("packaged_runtime").bytes;
    try std.testing.expectEqualSlices(u8, pinned, &artifact.digest(builtin));
    try std.testing.expectEqualStrings(
        @import("../semantic_packaged.zig").artifact_sha256,
        &std.fmt.bytesToHex(pinned.*, .lower),
    );
}

const pops_max = 2048;

fn popSum(padding_depth: ?usize) ![]u8 {
    var b = @import("horos").source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const items = try b.schema(.{ .seq = e.integer });
    const parts = try b.schema(.{ .product = &.{ e.integer, items } });
    const popped = try b.schema(.{ .sum = &.{ e.unit, parts } });
    const loop = try b.declare(&.{ items, e.integer }, e.integer, &.{}, &.{});
    const empty = try b.variable(e.unit);
    const split = try b.variable(parts);
    const pair = try b.reference(split);
    try b.define(loop, try b.term(.{ .match_sum = .{
        .value = try b.primitive(popped, .sequence_pop, &.{try e.param(loop, 0)}, 0),
        .cases = &.{
            .{ .variable = empty, .body = try b.pure(try e.param(loop, 1)) },
            .{ .variable = split, .body = try e.call(loop, &.{
                try e.field(pair, 1),
                try e.binary(.integer_bit_xor, try e.param(loop, 1), try e.field(pair, 0)),
            }) },
        },
    } }));
    const entry = if (padding_depth) |depth| padded: {
        var padding = e.integer;
        for (0..depth) |_| padding = try b.schema(.{ .seq = padding });
        break :padded try b.declare(&.{ items, padding }, e.integer, &.{}, &.{});
    } else try b.declare(&.{items}, e.integer, &.{}, &.{});
    try b.define(entry, try e.call(loop, &.{ try e.param(entry, 0), e.zero }));
    return encodeModule(&b, entry, e.unit);
}

test "popping an encoded collection indexes each live container once" {
    const image = try popSum(null);
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const input = try encodedIntegers(pops_max, false);
    defer a.free(input);
    var execution = try Lockstep.start(a, &prepared, input);
    defer execution.deinit();
    var indexed_max: usize = 0;
    for (0..cuts_max) |_| {
        const observed = try execution.run(64);
        indexed_max = @max(indexed_max, execution.candidate.offsets.positions.count());
        if (observed != .progressed) break;
    }
    var expected: u64 = 0;
    for (0..pops_max) |index| expected ^= index *% 0x9e3779b97f4a7c15;
    const result = (try execution.observe()).completed;
    const bytes = try execution.bytes(&result);
    try std.testing.expectEqual(expected, std.mem.readInt(u64, bytes[0..8], .little));
    try std.testing.expect(indexed_max <= 2);
    try std.testing.expect(execution.candidate.offsets.scans <= 2 * pops_max);
}

const Side = enum { reference, candidate };

fn splitLockstep(
    prepared: *const core.Prepared,
    inputs: [2][]const u8,
    failing: ?Side,
    failing_allocator: std.mem.Allocator,
) !Lockstep {
    var reference = try core.Session.start(
        if (failing == .reference) failing_allocator else a,
        prepared,
        inputs[0],
    );
    errdefer reference.deinit();
    return .{ .allocator = a, .reference = reference, .candidate = try direct.Session.start(
        if (failing == .candidate) failing_allocator else a,
        prepared,
        inputs[1],
    ) };
}

fn driveToRequest(execution: *Lockstep) !void {
    for (0..cuts_max) |_| switch (try execution.run(16)) {
        .progressed => {},
        .yielded => try execution.resumeYield(),
        .requested => return,
        .completed, .failed, .cancelled => return error.TestUnexpectedResult,
    };
    return error.TooManyCuts;
}

fn exhaustOneSide(execution: *Lockstep, failing: *std.testing.FailingAllocator) !void {
    try driveToRequest(execution);
    failing.fail_index = failing.alloc_index;
    try std.testing.expectError(error.OutOfMemory, execution.checkpoint(a));
    try std.testing.expectError(error.OutOfMemory, execution.pendingRequest(a));
    failing.fail_index = std.math.maxInt(usize);
    a.free(try execution.checkpoint(a));
    const answer = try replyTo(execution, 0);
    defer a.free(answer);
    var transaction = try execution.begin();
    {
        errdefer transaction.rollback(execution);
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, execution.answer(answer));
        try std.testing.expectError(error.InvalidState, execution.run(16));
    }
    transaction.rollback(execution);
    failing.fail_index = std.math.maxInt(usize);
    try execution.answer(answer);
    for (0..cuts_max) |_| if (!try advance(execution, drives[1], 0)) return;
    return error.TooManyCuts;
}

test "a resource failure in one realization is that failure and never a divergence" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    for ([_]Side{ .reference, .candidate }) |side| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        var execution = try splitLockstep(&prepared, .{ input, input }, side, failing.allocator());
        defer execution.deinit();
        try exhaustOneSide(&execution, &failing);
        try std.testing.expect(execution.isTerminal());
    }
}

test "a divergence found inside a transaction survives its rollback" {
    const image = try workloads.image(a, .dynamic_loop);
    defer a.free(image);
    const first = try workloads.arguments(a, .dynamic_loop, 0);
    defer a.free(first);
    const second = try workloads.arguments(a, .dynamic_loop, 1);
    defer a.free(second);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    var execution = try splitLockstep(&prepared, .{ first, second }, null, a);
    defer execution.deinit();
    var transaction = try execution.begin();
    try std.testing.expectError(error.RealizationDiverged, execution.run(16));
    transaction.rollback(&execution);
    try std.testing.expectError(error.RealizationDiverged, execution.observe());
    try std.testing.expectError(error.RealizationDiverged, execution.checkpoint(a));
}

fn foreignCut() ![]u8 {
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    const input = try workloads.arguments(a, .scalar, 0);
    defer a.free(input);
    var session = try core.Session.initImage(a, image, input);
    defer session.deinit();
    return session.checkpoint(a);
}

fn releaseResident(resident: *Resident) void {
    resident.abandonFenced() catch |err| switch (err) {
        error.InvalidState => a.free(resident.takeCheckpoint(a) catch |taken|
            std.debug.panic("{s}", .{@errorName(taken)})),
        else => std.debug.panic("{s}", .{@errorName(err)}),
    };
}

test "certification fences a start cut the core refuses to restore" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .direct);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, input);
    defer if (resident.live) releaseResident(&resident);
    var recorded = try recordDirect(&resident, 2);
    defer recorded.deinit();
    const foreign = try foreignCut();
    defer a.free(foreign);
    try std.testing.expectError(error.CertificationMismatch, resident.certify(.{
        .start = foreign,
        .steps = recorded.steps.items,
        .end = recorded.end.?,
    }));
    try std.testing.expectError(error.CertificationFenced, resident.checkpoint(a));
}

fn observedStatistics(
    image: []const u8,
    input: []const u8,
    realization: runtime_types.Realization,
) !runtime_types.Statistics {
    var prepared = try core.Prepared.initRealization(a, image, realization);
    defer prepared.deinit();
    var statistics: runtime_types.Statistics = .{};
    a.free(try publishAll(&prepared, input, &statistics));
    return statistics;
}

test "lockstep reports every reference counter but storage as the core does" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    const expected = try observedStatistics(image, input, .core);
    const observed = try observedStatistics(image, input, .lockstep);
    inline for (@typeInfo(runtime_types.Statistics).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "storage")) continue;
        try std.testing.expectEqualDeep(@field(expected, name), @field(observed, name));
    }
}

const choices_max = 256;
const padding_schemas = 512;

fn choiceBranch(loop: data.program.Id, e: Author, chosen: data.program.Id) !data.program.Id {
    return e.call(loop, &.{
        try e.param(loop, 0),
        try e.binary(.integer_add, try e.param(loop, 1), e.one),
        try e.binary(.integer_bit_xor, try e.param(loop, 2), try e.b.reference(chosen)),
    });
}

fn choiceSum(depth: usize) ![]u8 {
    var b = @import("horos").source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const choice = try b.schema(.{ .sum = &.{ e.integer, e.integer } });
    const items = try b.schema(.{ .seq = choice });
    var padding = e.integer;
    for (0..depth) |_| padding = try b.schema(.{ .seq = padding });
    const loop = try b.declare(&.{ items, e.integer, e.integer }, e.integer, &.{}, &.{});
    const length = try b.primitive(e.integer, .sequence_length, &.{try e.param(loop, 0)}, 0);
    const left = try b.variable(e.integer);
    const right = try b.variable(e.integer);
    const selected = try b.term(.{ .match_sum = .{
        .value = try e.required(try e.param(loop, 0), try e.param(loop, 1)),
        .cases = &.{
            .{ .variable = left, .body = try choiceBranch(loop, e, left) },
            .{ .variable = right, .body = try choiceBranch(loop, e, right) },
        },
    } });
    try b.define(loop, try e.when(
        try e.binary(.equal, try e.param(loop, 1), length),
        try b.pure(try e.param(loop, 2)),
        selected,
    ));
    const entry = try b.declare(&.{ items, padding }, e.integer, &.{}, &.{});
    try b.define(entry, try e.call(loop, &.{ try e.param(entry, 0), e.zero, e.zero }));
    return encodeModule(&b, entry, e.unit);
}

fn encodedChoices(count: usize) ![]u8 {
    var size: data.wire.Writer = .{};
    try size.natural(count);
    for (0..count) |index| try size.natural(index % 2);
    try size.natural(0);
    const input = try a.alloc(u8, size.position + count * 8);
    errdefer a.free(input);
    var writer: data.wire.Writer = .{ .output = input };
    try writer.natural(count);
    for (0..count) |index| {
        try writer.natural(index % 2);
        try writer.fixed(u64, index *% 0x9e3779b97f4a7c15);
    }
    try writer.natural(0);
    return input;
}

const ControlCost = struct { schemas: usize, allocated_bytes: usize };

fn directControlCost(depth: usize) !ControlCost {
    const image = try choiceSum(depth);
    defer a.free(image);
    const input = try encodedChoices(choices_max);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    var counting = std.testing.FailingAllocator.init(a, .{});
    var session = try direct.Session.start(counting.allocator(), &prepared, input);
    defer session.deinit();
    const before = counting.allocated_bytes;
    try std.testing.expect(try session.run(null) == .completed);
    return .{
        .schemas = session.program.schemas.len,
        .allocated_bytes = counting.allocated_bytes - before,
    };
}

test "direct control over encoded values does not rederive schema facts" {
    const narrow = try directControlCost(1);
    const wide = try directControlCost(1 + padding_schemas);
    try std.testing.expect(wide.schemas >= narrow.schemas + padding_schemas);
    try std.testing.expectEqual(narrow.allocated_bytes, wide.allocated_bytes);
}

test "qualification follows the executed core and no label beside it" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var rewritten = try rewrittenRuntime();
    defer rewritten.deinit();
    var prepared = try core.Prepared.initWithRuntime(a, image, &rewritten);
    defer prepared.deinit();
    const saved = try coreCut(&prepared, input);
    defer a.free(saved);
    if (@hasField(artifact.Admitted, "identity"))
        prepared.runtime.identity = qualification.artifact_sha256;
    for (direct_realizations) |selected| {
        prepared.realization = selected;
        try expectRefused(a, &prepared, input, saved);
    }
    prepared.realization = .core;
    try expectCertificationRefused(&prepared, input);
}

fn requestedCut(prepared: *const core.Prepared, input: []const u8) ![]u8 {
    var execution = try Lockstep.start(a, prepared, input);
    defer execution.deinit();
    try driveToRequest(&execution);
    return execution.checkpoint(a);
}

fn allocationsOf(
    comptime restore: anytype,
    prepared: *const core.Prepared,
    saved: []const u8,
) !usize {
    var counting = std.testing.FailingAllocator.init(a, .{});
    var restored = try restore(counting.allocator(), prepared, saved);
    restored.deinit();
    return counting.alloc_index;
}

test "a lockstep restore exhausted while comparing its cut releases both sessions" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    const saved = try requestedCut(&prepared, input);
    defer a.free(saved);
    const sessions = try allocationsOf(core.Session.restore, &prepared, saved) +
        try allocationsOf(direct.Session.restore, &prepared, saved);
    const total = try allocationsOf(Lockstep.restore, &prepared, saved);
    try std.testing.expect(sessions < total);
    for (sessions..total) |index| {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = index });
        try std.testing.expectError(
            error.OutOfMemory,
            Lockstep.restore(failing.allocator(), &prepared, saved),
        );
        try std.testing.expect(failing.has_induced_failure);
    }
}

fn directCheckpointCost(depth: usize) !ControlCost {
    const image = try popSum(depth);
    defer a.free(image);
    const input = try encodedIntegers(pops_max, true);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    var counting = std.testing.FailingAllocator.init(a, .{});
    var session = try direct.Session.start(counting.allocator(), &prepared, input);
    defer session.deinit();
    try std.testing.expect(try session.run(pops_max) == .progressed);
    try std.testing.expect(session.store.encoded_sequences.count() != 0);
    const before = counting.allocated_bytes;
    a.free(try session.checkpoint(a));
    return .{
        .schemas = session.program.schemas.len,
        .allocated_bytes = counting.allocated_bytes - before,
    };
}

const checkpoint_padding_schemas = 8192;

test "a direct checkpoint over a live encoded cursor does not rederive schema facts" {
    const narrow = try directCheckpointCost(1);
    const wide = try directCheckpointCost(1 + checkpoint_padding_schemas);
    try std.testing.expect(wide.schemas >= narrow.schemas + checkpoint_padding_schemas);
    try std.testing.expectEqual(narrow.allocated_bytes, wide.allocated_bytes);
}

const capsules = @import("../semantic/capsule.zig");
const CapsuleReceipt = @import("../interpreter_v2/resident.zig").CapsuleReceipt;
const provenance: capsules.Provenance = .{
    .execution = @splat(21),
    .custody = @splat(22),
    .publication = null,
};

const Custody = struct {
    capsule: capsules.Reference,
    consumed: bool = false,

    fn claim(
        context: *anyopaque,
        actual: capsules.Reference,
        _: capsules.Record,
        _: capsules.Reference,
    ) anyerror!void {
        const self: *Custody = @ptrCast(@alignCast(context));
        if (self.consumed or !std.meta.eql(self.capsule, actual)) return error.UnauthorizedCapsule;
        self.consumed = true;
    }
    fn verifier(self: *Custody) capsules.Verifier {
        return .{ .context = self, .claim = claim };
    }
};

fn transferredCut(prepared: *const core.Prepared, input: []const u8) !*CapsuleReceipt {
    var source = try Resident.start(a, prepared, input);
    defer if (source.live) releaseResident(&source);
    a.free(try source.driveEncoded(a, .none, .{ .quantum = 3 }));
    const cut = try source.publishCapsule(a, .guest_cut, provenance);
    errdefer cut.deinit();
    try source.transferCapsule(cut, .guest_cut);
    return cut;
}

fn expectCapsuleResumedOnCore(prepared: *const core.Prepared, cut: *const CapsuleReceipt) !void {
    var custody: Custody = .{ .capsule = capsules.reference(cut.bytes()) };
    var resumed = try Resident.restoreCapsule(a, prepared, cut.bytes(), custody.verifier());
    defer if (resumed.live) closeResident(&resumed);
    try std.testing.expect(custody.consumed);
    try std.testing.expectEqual(.core, try resumed.realization());
    a.free(try driveToEnd(&resumed));
}

test "a capsule entrance admits the selected realization before it consumes custody" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var rewritten = try rewrittenRuntime();
    defer rewritten.deinit();
    var prepared = try core.Prepared.initWithRuntime(a, image, &rewritten);
    defer prepared.deinit();
    const cut = try transferredCut(&prepared, input);
    defer cut.deinit();
    var custody: Custody = .{ .capsule = capsules.reference(cut.bytes()) };
    for (direct_realizations) |selected| {
        prepared.realization = selected;
        try std.testing.expectError(
            error.RealizationUnqualified,
            Resident.restoreCapsule(a, &prepared, cut.bytes(), custody.verifier()),
        );
        try std.testing.expect(!custody.consumed);
    }
    prepared.realization = .core;
    try expectCapsuleResumedOnCore(&prepared, cut);
    var qualified = try core.Prepared.initRealization(a, image, .direct);
    defer qualified.deinit();
    const qualified_cut = try transferredCut(&qualified, input);
    defer qualified_cut.deinit();
    try expectCapsuleResumedOnCore(&qualified, qualified_cut);
}

test "a diverged lockstep refuses to become a core session" {
    const image = try workloads.image(a, .dynamic_loop);
    defer a.free(image);
    const first = try workloads.arguments(a, .dynamic_loop, 0);
    defer a.free(first);
    const second = try workloads.arguments(a, .dynamic_loop, 1);
    defer a.free(second);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    const pair = pair: {
        const owned = try a.create(Lockstep);
        errdefer a.destroy(owned);
        owned.* = try splitLockstep(&prepared, .{ first, second }, null, a);
        break :pair owned;
    };
    var execution: Execution = .{ .allocator = a, .realized = .{ .lockstep = pair } };
    defer execution.deinit();
    try std.testing.expectError(error.RealizationDiverged, execution.run(16));
    try std.testing.expectError(error.RealizationDiverged, execution.coreSession());
    try std.testing.expectEqual(.lockstep, execution.realization());
}

test {
    _ = @import("../interpreter_v2/resident.zig");
}

test "certification replays the resident's own guest and interpreter" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var resident = started: {
        var prepared = try core.Prepared.initRealization(a, image, .direct);
        defer prepared.deinit();
        break :started try Resident.start(a, &prepared, input);
    };
    defer if (resident.live) closeResident(&resident);
    var recorded = try recordDirect(&resident, 4);
    defer recorded.deinit();
    const certificate = try resident.certify(.{
        .start = recorded.start,
        .steps = recorded.steps.items,
        .end = recorded.end.?,
        .guest_work = recorded.work,
    });
    try std.testing.expectEqual(recorded.work, certificate.guest_work);
    a.free(try driveToEnd(&resident));
}
