const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const Lockstep = @import("lockstep.zig").Lockstep;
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
        outcomes[index] = try publishAll(&prepared, input);
    }
    defer for (outcomes) |bytes| a.free(bytes);
    try std.testing.expectEqualSlices(u8, outcomes[0], outcomes[1]);
    try std.testing.expectEqualSlices(u8, outcomes[0], outcomes[2]);
}

fn publishAll(prepared: *const core.Prepared, input: []const u8) ![]u8 {
    var resident = try Resident.start(a, prepared, input);
    defer if (resident.live) closeResident(&resident);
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
    const certificate = try resident.certify(&prepared, .{
        .start = recorded.start,
        .steps = recorded.steps.items,
        .end = recorded.end.?,
        .guest_work = recorded.work,
    });
    try std.testing.expectEqual(recorded.work, certificate.guest_work);
    const shortened = recorded.steps.items[0 .. recorded.steps.items.len - 1];
    try std.testing.expectError(error.CertificationMismatch, resident.certify(&prepared, .{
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

fn encodedIntegers(count: usize) ![]u8 {
    var size: data.wire.Writer = .{};
    try size.natural(count);
    const input = try a.alloc(u8, size.position + count * 8);
    errdefer a.free(input);
    var writer: data.wire.Writer = .{ .output = input };
    try writer.natural(count);
    for (0..count) |index| try writer.fixed(u64, index *% 0x9e3779b97f4a7c15);
    return input;
}

test "direct element access over an encoded collection decodes each element position once" {
    const image = try sequenceSum();
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const input = try encodedIntegers(elements_max);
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
    try std.testing.expectError(error.RealizationUnqualified, resident.certify(prepared, .{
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
    try std.testing.expectEqualSlices(u8, pinned, &prepared.runtime.identity);
    try std.testing.expectEqualSlices(u8, pinned, &prepared.runtime.core.?.identity);
    const builtin = @import("packaged_runtime").bytes;
    try std.testing.expectEqualSlices(u8, pinned, &artifact.digest(builtin));
    try std.testing.expectEqualStrings(
        @import("../semantic_packaged.zig").artifact_sha256,
        &std.fmt.bytesToHex(pinned.*, .lower),
    );
}

const pops_max = 2048;

fn popSum() ![]u8 {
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
    const entry = try b.declare(&.{items}, e.integer, &.{}, &.{});
    try b.define(entry, try e.call(loop, &.{ try e.param(entry, 0), e.zero }));
    return encodeModule(&b, entry, e.unit);
}

test "popping an encoded collection indexes each live container once" {
    const image = try popSum();
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const input = try encodedIntegers(pops_max);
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
