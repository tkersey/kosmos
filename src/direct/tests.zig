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

test "lockstep publication returns its remaining base allowance and rolls back on exhaustion" {
    const image = try workloads.image(a, .dynamic_loop);
    defer a.free(image);
    const input = try workloads.arguments(a, .dynamic_loop, 0);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .lockstep);
    defer prepared.deinit();
    var original = try Resident.start(a, &prepared, input);
    defer original.discard();
    var subject = try Resident.start(a, &prepared, input);
    defer subject.discard();
    a.free(try original.checkpoint(a));
    const pre = try subject.checkpoint(a);
    defer a.free(pre);
    const Fuel = @import("../semantic/lineage_root.zig").Fuel;
    var measured = Fuel.init(1 << 30);
    const options: resident_types.Publish = .{ .quantum = 1, .checkpoint = .receipt };
    var expected = try original.publishWithFuel(.{ .encoded = a }, .none, options, &measured);
    defer expected.deinit();
    const spent = (1 << 30) - measured.remaining.?;
    try std.testing.expect(spent > 0);
    var short = Fuel.init(spent - 1);
    try std.testing.expectError(error.BaseAllowanceExhausted, subject.publishWithFuel(
        .{ .encoded = a },
        .none,
        options,
        &short,
    ));
    try std.testing.expectEqual(@as(u64, 0), short.remaining.?);
    const after = try subject.checkpoint(a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, pre, after);
    var exact = Fuel.init(spent);
    var retry = try subject.publishWithFuel(.{ .encoded = a }, .none, options, &exact);
    defer retry.deinit();
    try std.testing.expectEqual(@as(u64, 0), exact.remaining.?);
    try std.testing.expectEqualSlices(u8, expected.outcome.encoded, retry.outcome.encoded);
    try std.testing.expectEqualSlices(u8, expected.checkpoint.?.state, retry.checkpoint.?.state);
}

fn publishAll(
    prepared: *const core.Prepared,
    input: []const u8,
    statistics: ?*runtime_types.Statistics,
) ![]u8 {
    var resident = try Resident.start(a, prepared, input);
    defer if (resident.live) closeResident(&resident);
    try std.testing.expectEqual(prepared.realization, try resident.realization());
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
    resident.discard();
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
const trusted = @import("../semantic/trusted.zig");
const Execution = @import("../interpreter_v2/execution.zig").Execution;
const DirectSession = @import("session.zig").Session;
const qualification = @import("qualification.zig");
const direct_realizations = [_]core.Realization{ .direct, .lockstep };

fn rewrittenRuntime() !trusted.Artifact {
    const bytes = try @import("../semantic/compiler.zig").compile(a, .{
        .horos_package = "rewritten-interpreter",
        .hooks = .{ .control = true },
    });
    defer a.free(bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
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
    try std.testing.expectError(error.RootMismatch, Resident.restore(a, &prepared, saved));
    var fuel: core.Fuel = .unbounded;
    var resumed = try Resident.restoreWithFuel(a, &prepared, saved, prepared.root, &fuel);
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

test "a shared admitted guest obeys realization admission under either constructor" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var guest = try core.Prepared.Guest.init(a, image);
    defer guest.deinit();
    var shared = try core.Prepared.initWithGuest(a, &guest);
    defer shared.deinit();
    try std.testing.expectEqual(runtime_types.default_realization, shared.realization);
    var outcomes: [3][]u8 = undefined;
    var published: usize = 0;
    defer for (outcomes[0..published]) |bytes| a.free(bytes);
    for ([_]core.Realization{ .core, .direct, .lockstep }) |selected| {
        shared.realization = selected;
        outcomes[published] = try publishAll(&shared, input, null);
        published += 1;
    }
    try std.testing.expectEqualSlices(u8, outcomes[0], outcomes[1]);
    try std.testing.expectEqualSlices(u8, outcomes[0], outcomes[2]);
    var packaged = try core.Prepared.initWithGuestAndRuntime(a, &guest, &shared.runtime);
    defer packaged.deinit();
    try std.testing.expectEqual(.core, packaged.realization);
    packaged.realization = .direct;
    try std.testing.expectEqual(.direct, try Execution.admit(&packaged));
    var rewritten = try rewrittenRuntime();
    defer rewritten.deinit();
    var prepared = try core.Prepared.initWithGuestAndRuntime(a, &guest, &rewritten);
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
}

test "the comparison exercises the exact candidate semantic core" {
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    const pinned = &qualification.test_artifact_sha256;
    try std.testing.expectEqualSlices(u8, pinned, &try prepared.runtime.identity());
    const executed = try trusted.view(&prepared.runtime);
    try std.testing.expectEqualSlices(u8, pinned, &executed.core.identity);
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
    return .{
        .allocator = a,
        .reference = reference,
        .candidate = try direct.Session.start(
            if (failing == .candidate) failing_allocator else a,
            prepared,
            inputs[1],
        ),
    };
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
        errdefer transaction.rollback();
        failing.fail_index = failing.alloc_index;
        try std.testing.expectError(error.OutOfMemory, execution.answer(answer));
        try std.testing.expectError(error.InvalidState, execution.run(16));
    }
    transaction.rollback();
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
    transaction.rollback();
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

test "certification fences a start cut the core refuses to restore" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .direct);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, input);
    defer if (resident.live) resident.discard();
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

fn fencedSlot(prepared: *const core.Prepared, input: []const u8) !?Resident {
    var occupied: ?Resident = try Resident.start(a, prepared, input);
    errdefer occupied.?.discard();
    var recorded = try recordDirect(&occupied.?, 2);
    defer recorded.deinit();
    const foreign = try foreignCut();
    defer a.free(foreign);
    try std.testing.expectError(error.CertificationMismatch, occupied.?.certify(.{
        .start = foreign,
        .steps = recorded.steps.items,
        .end = recorded.end.?,
    }));
    return occupied;
}

test "close requires a terminal resident and discard releases a fenced resident" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .lockstep);
    defer prepared.deinit();
    var occupied = try fencedSlot(&prepared, input);
    defer if (occupied) |*resident| resident.discard();
    try std.testing.expectError(error.CertificationFenced, occupied.?.close());
    occupied.?.discard();
    try std.testing.expect(!occupied.?.live);
    occupied = null;
    const scalar = try workloads.image(a, .scalar);
    defer a.free(scalar);
    const arguments = try workloads.arguments(a, .scalar, 0);
    defer a.free(arguments);
    var terminating = try core.Prepared.initRealization(a, scalar, .lockstep);
    defer terminating.deinit();
    occupied = try Resident.start(a, &terminating, arguments);
    try std.testing.expectError(error.UnfinishedSession, occupied.?.close());
    try std.testing.expect(occupied.?.live);
    var completed = try occupied.?.drive(a, .none, .{});
    completed.deinit();
    try occupied.?.close();
    occupied = null;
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
const Relocating = @import("simulation.zig").Relocating;

fn directControlCost(depth: usize) !ControlCost {
    const image = try choiceSum(depth);
    defer a.free(image);
    const input = try encodedChoices(choices_max);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    var relocating: Relocating = .{ .backing = a };
    var counting = std.testing.FailingAllocator.init(relocating.allocator(), .{});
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
    var forged = (try trusted.view(&rewritten)).borrow();
    forged.identity = qualification.artifact_sha256;
    const wrapped = trusted.adopt(forged.core.?);
    var prepared = try core.Prepared.initWithRuntime(a, image, &wrapped);
    defer prepared.deinit();
    const saved = try coreCut(&prepared, input);
    defer a.free(saved);
    for (direct_realizations) |selected| {
        prepared.realization = selected;
        try expectRefused(a, &prepared, input, saved);
    }
    prepared.realization = .core;
    try expectCertificationRefused(&prepared, input);
}

const RuntimeCompiler = @import("../semantic/runtime_compiler.zig");

fn derivedFrom(root: *const trusted.Artifact) !trusted.Artifact {
    var exported = try RuntimeCompiler.exportSource(a, root);
    defer exported.deinit();
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    const bytes = try RuntimeCompiler.derive(a, root, guest, .{
        .selected = exported.value.selected.module,
        .steps = &.{},
    }, .{ .horos_package = (try root.bundle()).manifest.compiler.horos_package });
    defer a.free(bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

test "a forged identity label cannot validate a derivation against another root" {
    const builtin = @import("packaged_runtime").bytes;
    var parent = try trusted.Artifact.init(a, builtin, artifact.digest(builtin));
    defer parent.deinit();
    var derived = try derivedFrom(&parent);
    defer derived.deinit();
    try RuntimeCompiler.validateAgainst(a, &derived, &parent);
    var other = try rewrittenRuntime();
    defer other.deinit();
    var forged = (try trusted.view(&other)).borrow();
    forged.identity = try parent.identity();
    const wrapped = trusted.adopt(forged.core.?);
    try std.testing.expectEqual(
        try other.identity(),
        try RuntimeCompiler.approvedRootIdentity(&wrapped),
    );
    try std.testing.expectError(
        error.InvalidAncestor,
        RuntimeCompiler.validateAgainst(a, &derived, &wrapped),
    );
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
    var relocating: Relocating = .{ .backing = a };
    var counting = std.testing.FailingAllocator.init(relocating.allocator(), .{});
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
    ) capsules.ClaimError!void {
        const self: *Custody = @ptrCast(@alignCast(context));
        if (self.consumed or !std.meta.eql(self.capsule, actual)) return error.UnauthorizedCapsule;
        self.consumed = true;
    }
    fn verifier(self: *Custody) capsules.Verifier {
        return .{ .context = self, .claim = claim };
    }
};

fn observedScalar() !core.Prepared {
    var selected = try rewrittenRuntime();
    defer selected.deinit();
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    return core.Prepared.initWithRuntime(a, image, &selected);
}

test "zero-quantum observation recomputes the terminal trace and preserves guest state" {
    var prepared = try observedScalar();
    defer prepared.deinit();
    var session = try core.Session.start(a, &prepared, &workloads.integerBytes(37));
    defer session.deinit();
    try std.testing.expect(try session.run(null) == .completed);
    const before = session.driver.last_cut.?;
    try std.testing.expect(before.trace.?.control.?.status == .completed);
    const revision = session.driver.guest_revision;
    const state = try session.checkpoint(a);
    defer a.free(state);
    session.driver.last_cut.?.trace.?.control.?.status = .active;
    try session.submitAdvance(.none, 0, null);
    var pumped = try session.pump(std.math.maxInt(u64));
    defer pumped.deinit();
    try std.testing.expect(pumped == .event and pumped.event.value == .cut);
    const cut = pumped.event.value.cut;
    try std.testing.expectEqual(@as(u64, 0), cut.guest_work);
    try std.testing.expectEqual(before.status, cut.status);
    try std.testing.expectEqualDeep(before.trace, cut.trace);
    try std.testing.expectEqualDeep(before.trace, session.driver.last_cut.?.trace);
    try std.testing.expectEqual(revision, session.driver.guest_revision);
    const after = try session.checkpoint(a);
    defer a.free(after);
    try std.testing.expectEqualSlices(u8, state, after);
}

test "a restored terminal capsule accepts only a zero-quantum observation" {
    var prepared = try observedScalar();
    defer prepared.deinit();
    var original = try Resident.start(a, &prepared, &workloads.integerBytes(37));
    defer if (original.live) original.discard();
    var completed = try original.publish(.{ .record = a }, .none, .{});
    defer completed.deinit();
    try std.testing.expect(completed.outcome.record.record == .completed);
    const receipt = try original.publishCapsule(a, .outer_execution, provenance);
    defer receipt.deinit();
    try original.transferCapsule(receipt, .outer_execution);
    var custody: Custody = .{ .capsule = capsules.reference(receipt.capsule) };
    var restored = try Resident.restoreCapsule(a, &prepared, receipt.capsule, custody.verifier());
    defer if (restored.live) restored.discard();
    try restored.beginAdvance(.none, 0);
    var pumped = try restored.pump(std.math.maxInt(u64));
    defer pumped.deinit();
    try std.testing.expect(pumped == .event and pumped.event.value == .cut);
    const cut = pumped.event.value.cut;
    try std.testing.expectEqual(@as(u64, 0), cut.guest_work);
    try std.testing.expectEqual(.completed, cut.status);
    try std.testing.expectEqualDeep(completed.trace.?.trace, cut.trace.?);
    try std.testing.expectError(error.InvalidState, restored.beginAdvance(.none, 1));
    try std.testing.expectError(error.InvalidState, restored.beginAdvance(.resume_yield, 0));
    try restored.close();
}

fn transferredCut(prepared: *const core.Prepared, input: []const u8) !CapsuleReceipt {
    var source = try Resident.start(a, prepared, input);
    defer if (source.live) source.discard();
    a.free(try source.driveEncoded(a, .none, .{ .quantum = 3 }));
    const cut = try source.publishCapsule(a, .guest_cut, provenance);
    errdefer cut.deinit();
    try source.transferCapsule(cut, .guest_cut);
    return cut;
}

fn expectCapsuleResumedOnCore(prepared: *const core.Prepared, cut: CapsuleReceipt) !void {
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
    const serials = @import("../boundary/serials.zig");
    const saved = serials.simulation.exhaustAfter(1);
    defer serials.simulation.restore(saved);
    var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Resident.restoreCapsule(
        exhausted.allocator(),
        &qualified,
        qualified_cut.bytes(),
        custody.verifier(),
    ));
    try expectCapsuleResumedOnCore(&qualified, qualified_cut);
}

test "a session whose runtime handle was released refuses with InvalidState" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    var session = try core.Session.start(a, &prepared, input);
    defer session.deinit();
    try session.submitAdvance(.none, 1, null);
    session.driver.selected.deinit();
    try std.testing.expectEqual(null, session.trace());
    try std.testing.expectError(error.InvalidState, session.pump(std.math.maxInt(u64)));
    var absent = try core.Session.start(a, &prepared, input);
    defer absent.deinit();
    var selected = absent.driver.selected;
    absent.driver.selected.sealed = null;
    defer selected.deinit();
    try std.testing.expectEqual(null, absent.trace());
    try std.testing.expectError(error.InvalidState, absent.checkpoint(a));
    try std.testing.expectError(error.InvalidState, absent.run(null));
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
    var execution: Execution = .{
        .allocator = a,
        .realized = .{ .lockstep = pair },
    };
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

const resident_types = @import("../interpreter_v2/resident.zig");
const OutcomeKind = std.meta.Tag(protocol.Outcome);
const DrivingControl = enum {
    none,
    resume_yield,
    cancel_text,
    cancel_bytes,
    reply,
    wrong_identity,
    schema_failing,
};
const Run = enum { core, two_phase_single, two_phase_bulk, direct, lockstep };
const all_runs = [_]Run{ .core, .two_phase_single, .two_phase_bulk, .direct, .lockstep };
const bulk_runs = [_]Run{ .core, .two_phase_bulk, .direct, .lockstep };
const driving_quanta = [_]u64{ 0, 1, 256 };
const base_single = 1;
const base_bulk = 65536;
const single_quantum_max = 1;
const pumps_max = 1 << 40;
const fixture_quantum = 64;
const stop: protocol.Control = .{ .cancel = .{ .text = "stop" } };

const Origin = union(enum) { arguments: []const u8, state: []const u8 };
const Step = struct { control: protocol.Control, quantum: u64, retry: ?protocol.Control = null };

fn runsFor(steps: []const Step) []const Run {
    for (steps) |step| if (step.quantum > single_quantum_max) return &bulk_runs;
    return &all_runs;
}

const Cut = struct {
    state: []u8,
    kind: OutcomeKind,
    reply: ?[]u8 = null,

    fn deinit(self: *Cut) void {
        a.free(self.state);
        if (self.reply) |bytes| a.free(bytes);
        self.* = undefined;
    }
    fn terminal(self: *const Cut) bool {
        return switch (self.kind) {
            .progressed, .requested, .yielded => false,
            else => true,
        };
    }
    fn next(self: *const Cut) protocol.Control {
        return switch (self.kind) {
            .yielded => .resume_yield,
            .requested => .{ .reply = self.reply.? },
            else => .none,
        };
    }
};

const Replier = union(enum) {
    workload: usize,
    captured: []const []const u8,

    fn answer(self: Replier, request: []const u8, ordinal: usize) ![]u8 {
        return switch (self) {
            .workload => |sample| workloads.reply(a, request, sample),
            .captured => |replies| if (ordinal < replies.len)
                a.dupe(u8, replies[ordinal])
            else
                error.MissingCapturedReply,
        };
    }
};

const Cuts = struct {
    items: std.ArrayList(Cut) = .empty,
    requests: usize = 0,

    fn deinit(self: *Cuts) void {
        for (self.items.items) |*cut| cut.deinit();
        self.items.deinit(a);
    }
    fn record(
        self: *Cuts,
        published: *const resident_types.Publication,
        replier: Replier,
    ) !*const Cut {
        var decoded = try protocol.decode(protocol.Outcome, a, published.outcome.encoded);
        defer decoded.deinit();
        var cut: Cut = .{
            .state = try a.dupe(u8, published.checkpoint.?.bytes()),
            .kind = std.meta.activeTag(decoded.value),
        };
        errdefer cut.deinit();
        if (decoded.value == .requested) {
            cut.reply = try replier.answer(decoded.value.requested.request, self.requests);
            self.requests += 1;
        }
        try self.items.append(a, cut);
        return &self.items.items[self.items.items.len - 1];
    }
};

fn open(prepared: *const core.Prepared, origin: Origin) !Resident {
    return switch (origin) {
        .arguments => |input| Resident.start(a, prepared, input),
        .state => |bytes| Resident.restore(a, prepared, bytes),
    };
}

fn collectCuts(
    prepared: *const core.Prepared,
    origin: Origin,
    replier: Replier,
    quantum: u64,
) !Cuts {
    var cuts: Cuts = .{};
    errdefer cuts.deinit();
    var resident = try open(prepared, origin);
    defer resident.discard();
    var control: protocol.Control = .none;
    var segment: u64 = 0;
    for (0..cuts_max) |_| {
        var published = try resident.publish(.{ .encoded = a }, control, .{
            .quantum = segment,
            .checkpoint = .receipt,
        });
        defer published.deinit();
        const cut = try cuts.record(&published, replier);
        if (cut.terminal()) return cuts;
        control = cut.next();
        segment = quantum;
    }
    return error.TooManyCuts;
}

const Guest = struct {
    image: []u8,
    input: []u8,

    fn init(kind: workloads.Workload) !Guest {
        const image = try workloads.image(a, kind);
        errdefer a.free(image);
        return .{ .image = image, .input = try workloads.arguments(a, kind, 0) };
    }
    fn deinit(self: *Guest) void {
        a.free(self.image);
        a.free(self.input);
    }
    fn cuts(self: *const Guest, prepared: *const core.Prepared) !Cuts {
        const origin: Origin = .{ .arguments = self.input };
        return collectCuts(prepared, origin, .{ .workload = 0 }, fixture_quantum);
    }
};

const w6 = struct {
    const image = @embedFile("../../test/direct/w6/check.bpi3");
    const state = @embedFile("../../test/direct/w6/check.pst3");
    const replies = [_][]const u8{
        @embedFile("../../test/direct/w6/reply-0.ers3"),
        @embedFile("../../test/direct/w6/reply-1.ers3"),
        @embedFile("../../test/direct/w6/reply-2.ers3"),
    };
    const segment = 256;

    fn cuts(prepared: *const core.Prepared) !Cuts {
        return collectCuts(prepared, .{ .state = state }, .{ .captured = &replies }, segment);
    }
};

const Replies = struct {
    valid: []u8,
    wrong_identity: []u8,
    schema_failing: []u8,

    fn init(valid: []const u8) !Replies {
        var decoded = try protocol.decode(protocol.Result, a, valid);
        defer decoded.deinit();
        const result = decoded.value;
        var identity = result.request_identity;
        identity[0] ^= 1;
        const padded = try std.mem.concat(a, u8, &.{ result.value, &.{0} });
        defer a.free(padded);
        const owned = try a.dupe(u8, valid);
        errdefer a.free(owned);
        const wrong = try protocol.encodeOwned(protocol.Result, a, .{
            .request_identity = identity,
            .value = result.value,
        });
        errdefer a.free(wrong);
        return .{
            .valid = owned,
            .wrong_identity = wrong,
            .schema_failing = try protocol.encodeOwned(protocol.Result, a, .{
                .request_identity = result.request_identity,
                .value = padded,
            }),
        };
    }
    fn deinit(self: *Replies) void {
        a.free(self.valid);
        a.free(self.wrong_identity);
        a.free(self.schema_failing);
        self.* = undefined;
    }
    fn select(self: *const Replies, kind: DrivingControl) protocol.Control {
        return switch (kind) {
            .none => .none,
            .resume_yield => .resume_yield,
            .cancel_text => .{ .cancel = .{ .text = "driving" } },
            .cancel_bytes => .{ .cancel = .{ .bytes = &.{ 0, 255, 7 } } },
            .reply => .{ .reply = self.valid },
            .wrong_identity => .{ .reply = self.wrong_identity },
            .schema_failing => .{ .reply = self.schema_failing },
        };
    }
    fn retry(self: *const Replies, kind: DrivingControl, cut: *const Cut) ?protocol.Control {
        if (cut.reply == null) return null;
        return switch (kind) {
            .wrong_identity, .schema_failing => .{ .reply = self.valid },
            else => null,
        };
    }
};

fn unboundReply() ![]u8 {
    return protocol.encodeOwned(protocol.Result, a, .{
        .request_identity = @splat(0),
        .value = &.{},
    });
}

const Counters = struct { guest_revision: u64 = 0, guest_work: u64 = 0 };

const Transcript = struct {
    bytes: std.ArrayList(u8) = .empty,
    accepted: usize = 0,
    rejected: usize = 0,
    publications_length: usize = 0,
    published: Counters = .{},
    advanced: Counters = .{},

    fn deinit(self: *Transcript) void {
        self.bytes.deinit(a);
    }
    fn settle(self: *Transcript, control: protocol.Control, quantum: u64, work: u64) void {
        const controlled = control != .none;
        self.published.guest_revision += @as(u64, @intFromBool(controlled)) +
            @intFromBool(work != 0);
        if (controlled or quantum != 0) self.published.guest_work = work;
        self.advanced.guest_revision += @intFromBool(controlled or work != 0);
        self.advanced.guest_work = work;
    }
    fn runtime(self: *Transcript, run: Run, resident: *Resident) !void {
        self.publications_length = self.bytes.items.len;
        const binding = try resident.runtimeBinding();
        var observed = try resident.runtimeObservation(a);
        defer observed.deinit();
        try self.field(&binding.artifact.digest);
        try self.field(&std.mem.toBytes(binding.artifact.bytes));
        try self.field(observed.observation);
        try std.testing.expectEqual(binding.guest_revision, observed.binding.guest_revision);
        const expected = switch (run) {
            .two_phase_single, .two_phase_bulk => self.advanced,
            .core, .direct, .lockstep => self.published,
        };
        try std.testing.expectEqual(expected, Counters{
            .guest_revision = binding.guest_revision,
            .guest_work = observed.guest_work,
        });
    }
    fn field(self: *Transcript, value: []const u8) !void {
        try self.bytes.appendSlice(a, &std.mem.toBytes(@as(u64, value.len)));
        try self.bytes.appendSlice(a, value);
    }
    fn refusal(self: *Transcript, failure: anyerror) !void {
        self.rejected += 1;
        try self.field("rejected");
        try self.field(@errorName(failure));
    }
    fn publication(
        self: *Transcript,
        published: *const resident_types.Publication,
        work: u64,
    ) !void {
        self.accepted += 1;
        const receipt = published.checkpoint orelse return error.MissingReceipt;
        const pending = receipt.pendingStateDigest();
        try self.field("published");
        try self.field(published.outcome.encoded);
        try self.field(receipt.bytes());
        try self.field(if (pending) |*digest| digest else &.{});
        try self.field(&std.mem.toBytes(work));
        try self.field(&try requestIdentity(published.outcome.encoded));
    }
    fn describe(self: *const Transcript, run: Run) void {
        std.debug.print("  {s}:", .{@tagName(run)});
        var offset: usize = 0;
        for (0..self.bytes.items.len) |_| {
            if (offset + 8 > self.bytes.items.len) break;
            const length: usize = @intCast(std.mem.bytesToValue(
                u64,
                self.bytes.items[offset..][0..8],
            ));
            const value = self.bytes.items[offset + 8 ..][0..length];
            offset += 8 + length;
            if (length <= 32 and printable(value)) {
                std.debug.print(" [{s}]", .{value});
            } else if (length == 8) {
                std.debug.print(" #{d}", .{std.mem.bytesToValue(u64, value[0..8])});
            } else {
                std.debug.print(" <{d}:{x}>", .{ length, certification.digest(value)[0..4] });
            }
        }
        std.debug.print("\n", .{});
    }
};

fn printable(value: []const u8) bool {
    for (value) |byte| if (byte < 0x20 or byte > 0x7e) return false;
    return true;
}

fn requestIdentity(encoded: []const u8) ![32]u8 {
    var decoded = try protocol.decode(protocol.Outcome, a, encoded);
    defer decoded.deinit();
    const pending = switch (decoded.value) {
        .requested => |requested| requested,
        else => return @splat(0),
    };
    var request = try protocol.decode(protocol.Request, a, pending.request);
    defer request.deinit();
    return request.value.request_identity;
}

const Preparations = struct {
    reference: core.Prepared,
    candidate: core.Prepared,
    paired: core.Prepared,

    fn init(image: []const u8) !Preparations {
        var reference = try core.Prepared.initRealization(a, image, .core);
        errdefer reference.deinit();
        var candidate = try reference.clone();
        errdefer candidate.deinit();
        candidate.realization = .direct;
        var paired = try reference.clone();
        paired.realization = .lockstep;
        return .{ .reference = reference, .candidate = candidate, .paired = paired };
    }
    fn deinit(self: *Preparations) void {
        self.paired.deinit();
        self.candidate.deinit();
        self.reference.deinit();
    }
    fn of(self: *const Preparations, run: Run) *const core.Prepared {
        return switch (run) {
            .core, .two_phase_single, .two_phase_bulk => &self.reference,
            .direct => &self.candidate,
            .lockstep => &self.paired,
        };
    }
};

fn publishStep(
    resident: *Resident,
    control: protocol.Control,
    quantum: u64,
    transcript: *Transcript,
) !bool {
    var published = resident.publish(.{ .encoded = a }, control, .{
        .quantum = quantum,
        .checkpoint = .receipt,
    }) catch |err| {
        try transcript.refusal(err);
        return false;
    };
    defer published.deinit();
    try transcript.publication(&published, published.guest_work);
    transcript.settle(control, quantum, published.guest_work);
    return true;
}

fn pumpToCut(resident: *Resident, base: u64) !u64 {
    for (0..pumps_max) |_| {
        var pumped = try resident.pump(base);
        defer pumped.deinit();
        switch (pumped) {
            .suspended => {},
            .event => |event| return switch (event.value) {
                .cut => |cut| cut.guest_work,
                else => error.TestUnexpectedResult,
            },
            .closed => return error.TestUnexpectedResult,
        }
    }
    return error.TooManyPumps;
}

fn perform(
    run: Run,
    resident: *Resident,
    control: protocol.Control,
    quantum: u64,
    transcript: *Transcript,
) !bool {
    const base: u64 = switch (run) {
        .two_phase_single => base_single,
        .two_phase_bulk => base_bulk,
        .core, .direct, .lockstep => return publishStep(resident, control, quantum, transcript),
    };
    resident.beginAdvance(control, quantum) catch |err| {
        try transcript.refusal(err);
        return false;
    };
    const work = try pumpToCut(resident, base);
    var published = try resident.publish(.{ .encoded = a }, .none, .{
        .quantum = 0,
        .checkpoint = .receipt,
    });
    defer published.deinit();
    try std.testing.expectEqual(0, published.guest_work);
    try transcript.publication(&published, work);
    transcript.settle(control, quantum, work);
    return true;
}

fn observe(
    run: Run,
    prepared: *const core.Prepared,
    origin: Origin,
    steps: []const Step,
) !Transcript {
    var transcript: Transcript = .{};
    errdefer transcript.deinit();
    var resident = try open(prepared, origin);
    defer resident.discard();
    for (steps) |step| {
        if (try perform(run, &resident, step.control, step.quantum, &transcript)) continue;
        const retry = step.retry orelse continue;
        if (!try perform(run, &resident, retry, step.quantum, &transcript))
            return error.RetryRejected;
    }
    try transcript.runtime(run, &resident);
    return transcript;
}

const Case = struct {
    label: []const u8,
    cut: usize = 0,
    control: []const u8 = "sequence",
    quantum: u64 = 0,
};

fn expectAgreement(
    case: Case,
    preparations: *const Preparations,
    origin: Origin,
    steps: []const Step,
    runs: []const Run,
) !Transcript {
    var reference = try observe(runs[0], preparations.of(runs[0]), origin, steps);
    errdefer reference.deinit();
    for (runs[1..]) |run| {
        var other = try observe(run, preparations.of(run), origin, steps);
        defer other.deinit();
        if (std.mem.eql(u8, reference.bytes.items, other.bytes.items)) continue;
        std.debug.print("driving divergence: {s} cut {d} {s} q{d}\n", .{
            case.label,
            case.cut,
            case.control,
            case.quantum,
        });
        reference.describe(runs[0]);
        other.describe(run);
        return error.DrivingDivergence;
    }
    return reference;
}

fn expectAdmission(kind: DrivingControl, cut: *const Cut, transcript: *const Transcript) !void {
    const bound: usize = @intFromBool(cut.reply != null);
    switch (kind) {
        .wrong_identity, .schema_failing => {
            try std.testing.expectEqual(1, transcript.rejected);
            try std.testing.expectEqual(bound, transcript.accepted);
        },
        .reply => try std.testing.expectEqual(bound, transcript.accepted),
        .resume_yield => try std.testing.expectEqual(
            @intFromBool(cut.kind == .yielded),
            transcript.accepted,
        ),
        .none => try std.testing.expectEqual(1, transcript.accepted),
        .cancel_text, .cancel_bytes => {},
    }
}

const Selection = struct {
    stride: ?usize = 1,
    requested: bool = false,

    fn admits(
        self: Selection,
        seen: *std.EnumSet(OutcomeKind),
        cut: *const Cut,
        index: usize,
    ) bool {
        if (cut.terminal()) return false;
        const first = !seen.contains(cut.kind);
        seen.insert(cut.kind);
        if (first or (self.requested and cut.kind == .requested)) return true;
        const stride = self.stride orelse return false;
        return index % stride == 0;
    }
};

fn expectDrivingMatrix(
    label: []const u8,
    image: []const u8,
    cuts: *const Cuts,
    selection: Selection,
) !void {
    var preparations = try Preparations.init(image);
    defer preparations.deinit();
    const unbound = try unboundReply();
    defer a.free(unbound);
    var seen: std.EnumSet(OutcomeKind) = .empty;
    for (cuts.items.items, 0..) |*cut, index| {
        if (!selection.admits(&seen, cut, index)) continue;
        var replies = try Replies.init(cut.reply orelse unbound);
        defer replies.deinit();
        for (std.meta.tags(DrivingControl)) |kind| for (driving_quanta) |quantum| {
            const steps = [_]Step{.{
                .control = replies.select(kind),
                .quantum = quantum,
                .retry = replies.retry(kind, cut),
            }};
            var reference = try expectAgreement(.{
                .label = label,
                .cut = index,
                .control = @tagName(kind),
                .quantum = quantum,
            }, &preparations, .{ .state = cut.state }, &steps, runsFor(&steps));
            defer reference.deinit();
            try expectAdmission(kind, cut, &reference);
        };
    }
}

const Fixture = struct { workload: workloads.Workload, selection: Selection = .{} };
const driving_fixtures = [_]Fixture{
    .{ .workload = .multi_shot },
    .{ .workload = .long_cleanup, .selection = .{ .stride = 4 } },
    .{ .workload = .handlers },
    .{ .workload = .scalar_chain },
    .{ .workload = .retained_bytes },
    .{ .workload = .higher_order },
};

test "every core driving form agrees with publication on the fixtures" {
    for (driving_fixtures) |fixture| {
        var guest = try Guest.init(fixture.workload);
        defer guest.deinit();
        var prepared = try core.Prepared.initRealization(a, guest.image, .core);
        defer prepared.deinit();
        var cuts = try guest.cuts(&prepared);
        defer cuts.deinit();
        try expectDrivingMatrix(@tagName(fixture.workload), guest.image, &cuts, fixture.selection);
    }
}

const scalar_chain_length = 24;
const scalar_segment = 3;

fn bitwiseChain() ![]u8 {
    var b = @import("horos").source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const entry = try b.declare(&.{ e.integer, e.integer, e.integer }, e.integer, &.{}, &.{});
    const operations = [_]data.program.Opcode{
        .integer_bit_xor,
        .integer_bit_and,
        .integer_bit_or,
    };
    var value = try e.param(entry, 0);
    for (0..scalar_chain_length) |index| {
        const operand = try e.param(entry, @intCast(1 + index % 2));
        value = try e.binary(operations[index % operations.len], value, operand);
    }
    try b.define(entry, try b.pure(value));
    return encodeModule(&b, entry, e.unit);
}

test "every core driving form agrees with publication inside a scalar batch" {
    const image = try bitwiseChain();
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const arguments = std.mem.toBytes([_]u64{ 0x0123456789abcdef, 0xf0f0f0f0f0f0f0f0, 0x5555 });
    const origin: Origin = .{ .arguments = &arguments };
    var cuts = try collectCuts(&prepared, origin, .{ .workload = 0 }, scalar_segment);
    defer cuts.deinit();
    try std.testing.expect(cuts.items.items.len > scalar_chain_length / scalar_segment);
    try expectDrivingMatrix("scalar batch", image, &cuts, .{});
}

test "every core driving form agrees with publication on the captured W6 check" {
    var prepared = try core.Prepared.initRealization(a, w6.image, .core);
    defer prepared.deinit();
    var cuts = try w6.cuts(&prepared);
    defer cuts.deinit();
    try std.testing.expectEqual(w6.replies.len, cuts.requests);
    try std.testing.expectEqual(.completed, cuts.items.getLast().kind);
    try expectDrivingMatrix("w6", w6.image, &cuts, .{ .stride = null, .requested = true });
}

fn expectReplyThenCancel(label: []const u8, image: []const u8, cuts: *const Cuts) !usize {
    var preparations = try Preparations.init(image);
    defer preparations.deinit();
    var replied: usize = 0;
    for (cuts.items.items) |*cut| {
        const reply = cut.reply orelse continue;
        const steps = [_]Step{
            .{ .control = .{ .reply = reply }, .quantum = 0 },
            .{ .control = .{ .cancel = .{ .text = "driving" } }, .quantum = 256 },
        };
        const origin: Origin = .{ .state = cut.state };
        const case: Case = .{ .label = label };
        var reference = try expectAgreement(case, &preparations, origin, &steps, runsFor(&steps));
        defer reference.deinit();
        try std.testing.expectEqual(steps.len, reference.accepted);
        replied += 1;
    }
    return replied;
}

test "a reply with no guest work and a later cancellation drive alike in every form" {
    var replied: usize = 0;
    for (driving_fixtures) |fixture| {
        var guest = try Guest.init(fixture.workload);
        defer guest.deinit();
        var prepared = try core.Prepared.initRealization(a, guest.image, .core);
        defer prepared.deinit();
        var cuts = try guest.cuts(&prepared);
        defer cuts.deinit();
        replied += try expectReplyThenCancel(@tagName(fixture.workload), guest.image, &cuts);
    }
    try std.testing.expect(replied != 0);
    var prepared = try core.Prepared.initRealization(a, w6.image, .core);
    defer prepared.deinit();
    var cuts = try w6.cuts(&prepared);
    defer cuts.deinit();
    try std.testing.expectEqual(w6.replies.len, try expectReplyThenCancel("w6", w6.image, &cuts));
}

fn expectRepublishedAfterWork(label: []const u8, image: []const u8, cuts: *const Cuts) !usize {
    var preparations = try Preparations.init(image);
    defer preparations.deinit();
    var settled_apart: usize = 0;
    const items = cuts.items.items;
    for (items[0 .. items.len - 1], items[1..]) |*cut, *reached| {
        if (cut.terminal() or reached.terminal()) continue;
        const steps = [_]Step{
            .{ .control = cut.next(), .quantum = fixture_quantum },
            .{ .control = .none, .quantum = 0 },
        };
        const origin: Origin = .{ .state = cut.state };
        const case: Case = .{ .label = label };
        var reference = try expectAgreement(case, &preparations, origin, &steps, runsFor(&steps));
        defer reference.deinit();
        try std.testing.expectEqual(steps.len, reference.accepted);
        try std.testing.expectEqual(0, reference.advanced.guest_work);
        settled_apart += @intFromBool(reference.published.guest_work != 0);
    }
    return settled_apart;
}

test "a zero-quantum republication keeps the last cut's work only in the published form" {
    var settled_apart: usize = 0;
    for ([_]workloads.Workload{ .multi_shot, .handlers }) |kind| {
        var guest = try Guest.init(kind);
        defer guest.deinit();
        var prepared = try core.Prepared.initRealization(a, guest.image, .core);
        defer prepared.deinit();
        var cuts = try guest.cuts(&prepared);
        defer cuts.deinit();
        settled_apart += try expectRepublishedAfterWork(@tagName(kind), guest.image, &cuts);
    }
    try std.testing.expect(settled_apart != 0);
}

test "a started guest publishes its first cut alike in every form" {
    for (std.meta.tags(workloads.Workload)) |kind| {
        var guest = try Guest.init(kind);
        defer guest.deinit();
        var preparations = try Preparations.init(guest.image);
        defer preparations.deinit();
        const steps = [_]Step{.{ .control = .none, .quantum = 0 }};
        const origin: Origin = .{ .arguments = guest.input };
        const case: Case = .{ .label = @tagName(kind) };
        var reference = try expectAgreement(case, &preparations, origin, &steps, &all_runs);
        defer reference.deinit();
        try std.testing.expectEqual(1, reference.accepted);
    }
}

fn failingProgram() ![]u8 {
    var b = @import("horos").source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const entry = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    try b.define(entry, try e.fail());
    return encodeModule(&b, entry, e.unit);
}

fn cancelledCut(prepared: *const core.Prepared, cuts: *const Cuts) !Cut {
    for (cuts.items.items) |*cut| {
        if (cut.terminal()) continue;
        var resident = try Resident.restore(a, prepared, cut.state);
        defer resident.discard();
        const control: protocol.Control = .{ .cancel = .{ .bytes = &.{9} } };
        var published = try resident.publish(.{ .encoded = a }, control, .{
            .checkpoint = .receipt,
        });
        defer published.deinit();
        var decoded = try protocol.decode(protocol.Outcome, a, published.outcome.encoded);
        defer decoded.deinit();
        try std.testing.expectEqual(.cancelled, std.meta.activeTag(decoded.value));
        return .{ .state = try a.dupe(u8, published.checkpoint.?.bytes()), .kind = .cancelled };
    }
    return error.TestUnexpectedResult;
}

fn expectRepublished(
    label: []const u8,
    image: []const u8,
    cuts: *const Cuts,
    seen: *std.EnumSet(OutcomeKind),
) !void {
    var preparations = try Preparations.init(image);
    defer preparations.deinit();
    for (cuts.items.items) |*cut| {
        const steps = [_]Step{.{ .control = .none, .quantum = 0 }};
        const origin: Origin = .{ .state = cut.state };
        const case: Case = .{ .label = label };
        var reference = try expectAgreement(case, &preparations, origin, &steps, &all_runs);
        defer reference.deinit();
        try std.testing.expectEqual(1, reference.accepted);
        seen.insert(cut.kind);
    }
}

test "a restored cut of every outcome kind republishes alike in every form" {
    var seen: std.EnumSet(OutcomeKind) = .empty;
    for ([_]workloads.Workload{ .multi_shot, .scalar_chain }) |kind| {
        var guest = try Guest.init(kind);
        defer guest.deinit();
        var prepared = try core.Prepared.initRealization(a, guest.image, .core);
        defer prepared.deinit();
        var cuts = try guest.cuts(&prepared);
        defer cuts.deinit();
        try cuts.items.append(a, try cancelledCut(&prepared, &cuts));
        try expectRepublished(@tagName(kind), guest.image, &cuts, &seen);
    }
    const image = try failingProgram();
    defer a.free(image);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    const origin: Origin = .{ .arguments = &std.mem.toBytes(@as(u64, 3)) };
    var cuts = try collectCuts(&prepared, origin, .{ .workload = 0 }, fixture_quantum);
    defer cuts.deinit();
    try expectRepublished("failing", image, &cuts, &seen);
    var expected: std.EnumSet(OutcomeKind) = .full;
    expected.remove(.needs_capacity);
    try std.testing.expect(seen.eql(expected));
}

const receipt_quantum = 5;

const ReceiptDrive = struct {
    transcript: Transcript = .{},
    reply: ?[]u8 = null,
    control: ?protocol.Control = .none,

    fn deinit(self: *ReceiptDrive) void {
        if (self.reply) |bytes| a.free(bytes);
        self.transcript.deinit();
    }
    fn publish(self: *ReceiptDrive, resident: *Resident) !resident_types.Checkpoint {
        var published = try resident.publish(.{ .encoded = a }, self.control.?, .{
            .quantum = receipt_quantum,
            .checkpoint = .receipt,
        });
        defer published.deinit();
        try self.transcript.publication(&published, published.guest_work);
        var decoded = try protocol.decode(protocol.Outcome, a, published.outcome.encoded);
        defer decoded.deinit();
        if (self.reply) |bytes| a.free(bytes);
        self.reply = null;
        self.control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| requested: {
                self.reply = try workloads.reply(a, pending.request, 0);
                break :requested .{ .reply = self.reply.? };
            },
            else => null,
        };
        return published.takeCheckpoint().?;
    }
    fn finish(self: *ReceiptDrive, resident: *Resident) !void {
        for (0..cuts_max) |_| {
            const receipt = try self.publish(resident);
            receipt.deinit();
            if (self.control == null) return resident.close();
        }
        return error.TooManyCuts;
    }
};

fn receiptTranscript(prepared: *const core.Prepared, input: []const u8) ![]u8 {
    var drive: ReceiptDrive = .{};
    defer drive.deinit();
    var resident = try Resident.start(a, prepared, input);
    defer if (resident.live) resident.discard();
    try drive.finish(&resident);
    return drive.transcript.bytes.toOwnedSlice(a);
}

fn reenter(
    prepared: *const core.Prepared,
    input: []const u8,
    publications: usize,
    fallback: bool,
) ![]u8 {
    var drive: ReceiptDrive = .{};
    defer drive.deinit();
    var resident = try Resident.start(a, prepared, input);
    defer if (resident.live) resident.discard();
    var receipt = try drive.publish(&resident);
    defer receipt.deinit();
    for (1..publications) |_| {
        receipt.deinit();
        receipt = try drive.publish(&resident);
    }
    try std.testing.expectEqual(.direct, try resident.realization());
    if (fallback) {
        _ = try resident.runtimeBinding();
        try std.testing.expectEqual(.core, try resident.realization());
    }
    try resident.transferCheckpoint(receipt);
    var resumed = try Resident.restore(a, prepared, receipt.bytes());
    defer if (resumed.live) resumed.discard();
    try std.testing.expectEqual(.direct, try resumed.realization());
    try drive.finish(&resumed);
    return drive.transcript.bytes.toOwnedSlice(a);
}

test "a direct receipt transfers and re-enters direct before and after a forced core fallback" {
    for ([_]workloads.Workload{ .multi_shot, .long_cleanup }) |kind| {
        var guest = try Guest.init(kind);
        defer guest.deinit();
        var prepared = try core.Prepared.initRealization(a, guest.image, .direct);
        defer prepared.deinit();
        const expected = try receiptTranscript(&prepared, guest.input);
        defer a.free(expected);
        for ([_]bool{ false, true }) |fallback| for (1..4) |publications| {
            const resumed = try reenter(&prepared, guest.input, publications, fallback);
            defer a.free(resumed);
            try std.testing.expectEqualSlices(u8, expected, resumed);
        };
    }
}

fn expectPublished(published: *const resident_types.Publication, expected: []const u8) !void {
    var transcript: Transcript = .{};
    defer transcript.deinit();
    try transcript.publication(published, published.guest_work);
    try std.testing.expectEqualSlices(u8, expected, transcript.bytes.items);
}

fn publishExhausted(
    allocator: std.mem.Allocator,
    prepared: *const core.Prepared,
    state: []const u8,
    step: Step,
    expected: []const u8,
) !void {
    const failing: *std.testing.FailingAllocator = @ptrCast(@alignCast(allocator.ptr));
    var resident = try Resident.restore(allocator, prepared, state);
    const options: resident_types.Publish = .{ .quantum = step.quantum, .checkpoint = .receipt };
    var published = resident.publish(.{ .encoded = allocator }, step.control, options) catch |err| {
        failing.fail_index = std.math.maxInt(usize);
        try std.testing.expectEqual(error.OutOfMemory, err);
        const unchanged = try resident.checkpoint(a);
        defer a.free(unchanged);
        try std.testing.expectEqualSlices(u8, state, unchanged);
        var retried = try resident.publish(.{ .encoded = allocator }, step.control, options);
        defer retried.deinit();
        try expectPublished(&retried, expected);
        try resident.transferCheckpoint(retried.checkpoint.?);
        return err;
    };
    defer published.deinit();
    try expectPublished(&published, expected);
    try resident.transferCheckpoint(published.checkpoint.?);
}

fn expectExhaustion(preparations: *const Preparations, cut: *const Cut, step: Step) !void {
    const steps = [_]Step{step};
    var reference = try observe(.direct, preparations.of(.direct), .{ .state = cut.state }, &steps);
    defer reference.deinit();
    try std.testing.expectEqual(1, reference.accepted);
    try std.testing.checkAllAllocationFailures(a, publishExhausted, .{
        preparations.of(.direct),
        cut.state,
        step,
        reference.bytes.items[0..reference.publications_length],
    });
}

test "a direct reply or cancellation exhausted at any allocation leaves its cut retryable" {
    var exhausted: usize = 0;
    for ([_]workloads.Workload{ .multi_shot, .long_cleanup }) |kind| {
        var guest = try Guest.init(kind);
        defer guest.deinit();
        var preparations = try Preparations.init(guest.image);
        defer preparations.deinit();
        var cuts = try guest.cuts(&preparations.reference);
        defer cuts.deinit();
        for (cuts.items.items) |*cut| {
            const reply = cut.reply orelse continue;
            for (driving_quanta) |quantum| {
                const answered: Step = .{ .control = .{ .reply = reply }, .quantum = quantum };
                try expectExhaustion(&preparations, cut, answered);
                try expectExhaustion(&preparations, cut, .{ .control = stop, .quantum = quantum });
                exhausted += 2;
            }
        }
    }
    try std.testing.expect(exhausted != 0);
}

fn observationAfter(
    prepared: *const core.Prepared,
    cut: *const Cut,
    steps: []const Step,
) !Transcript {
    var transcript: Transcript = .{};
    errdefer transcript.deinit();
    var resident = try Resident.restore(a, prepared, cut.state);
    defer resident.discard();
    for (steps) |step| {
        const options: resident_types.Publish = .{ .quantum = step.quantum };
        var published = try resident.publish(.{ .encoded = a }, step.control, options);
        published.deinit();
    }
    var observed = try resident.runtimeObservation(a);
    defer observed.deinit();
    try transcript.field(observed.observation);
    try transcript.field(&std.mem.toBytes(observed.guest_work));
    try transcript.field(&observed.binding.artifact.digest);
    try transcript.field(&std.mem.toBytes(observed.binding.guest_revision));
    try transcript.field(&std.mem.toBytes(observed.binding.generation));
    return transcript;
}

fn expectObservedAlike(preparations: *const Preparations, cut: *const Cut) !usize {
    var compared: usize = 0;
    for ([_]u64{ 0, 1, 7 }) |quantum| {
        const steps = [_]Step{
            .{ .control = cut.next(), .quantum = quantum },
            .{ .control = .none, .quantum = 0 },
        };
        for (0..steps.len + 1) |length| {
            var expected = try observationAfter(&preparations.reference, cut, steps[0..length]);
            defer expected.deinit();
            var observed = try observationAfter(&preparations.candidate, cut, steps[0..length]);
            defer observed.deinit();
            try std.testing.expectEqualSlices(u8, expected.bytes.items, observed.bytes.items);
            compared += 1;
        }
    }
    return compared;
}

test "a resident reports its last cut after a direct fallback exactly as the core does" {
    var compared: usize = 0;
    for ([_]workloads.Workload{ .multi_shot, .long_cleanup }) |kind| {
        var guest = try Guest.init(kind);
        defer guest.deinit();
        var preparations = try Preparations.init(guest.image);
        defer preparations.deinit();
        var cuts = try guest.cuts(&preparations.reference);
        defer cuts.deinit();
        for (cuts.items.items) |*cut| {
            if (!cut.terminal()) compared += try expectObservedAlike(&preparations, cut);
        }
    }
    try std.testing.expect(compared != 0);
}

const disposal_owned = @embedFile("../../test/direct/cleanup-disposal-owned.bpi3");

fn drainToEnd(resident: *Resident) ![]u8 {
    var control: protocol.Control = .none;
    for (0..cuts_max) |_| {
        const encoded = try resident.driveEncoded(a, control, .{});
        var decoded = try protocol.decode(protocol.Outcome, a, encoded);
        defer decoded.deinit();
        switch (decoded.value) {
            .progressed => control = .none,
            .yielded => control = .resume_yield,
            else => {
                try resident.close();
                return encoded;
            },
        }
        a.free(encoded);
    }
    return error.TooManyCuts;
}

fn refusesPublication(prepared: *const core.Prepared, state: []const u8) !bool {
    var resident = try Resident.restore(a, prepared, state);
    var cancelled = try resident.publish(.{ .encoded = a }, stop, .{ .quantum = 0 });
    defer cancelled.deinit();
    if (resident.checkpoint(a)) |bytes| {
        a.free(bytes);
        resident.discard();
        return false;
    } else |_| {
        a.free(try drainToEnd(&resident));
        return true;
    }
}

const Frontier = struct {
    origin: Origin,
    steps: []const Step = &.{},

    const Found = struct {
        cuts: Cuts,
        steps: std.ArrayList(Step) = .empty,
        index: usize,

        fn deinit(self: *Found) void {
            self.steps.deinit(a);
            self.cuts.deinit();
        }
        fn started(self: *const Found) Frontier {
            return .{ .origin = .{ .arguments = &.{} }, .steps = self.steps.items };
        }
        fn restored(self: *const Found) Frontier {
            return .{ .origin = .{ .state = self.cuts.items.items[self.index].state } };
        }
    };

    fn find(prepared: *const core.Prepared) !Found {
        const origin: Origin = .{ .arguments = &.{} };
        var found: Found = .{
            .cuts = try collectCuts(prepared, origin, .{ .workload = 0 }, 1),
            .index = 0,
        };
        errdefer found.deinit();
        try found.steps.append(a, .{ .control = .none, .quantum = 0 });
        for (found.cuts.items.items, 0..) |*cut, index| {
            if (cut.terminal()) break;
            if (try refusesPublication(prepared, cut.state)) {
                found.index = index;
                return found;
            }
            try found.steps.append(a, .{ .control = cut.next(), .quantum = 1 });
        }
        return error.TestUnexpectedResult;
    }
};

fn retire(resident: *Resident) void {
    if (resident.takeCheckpoint(a)) |bytes| a.free(bytes) else |refused| {
        const final = drainToEnd(resident) catch |err|
            std.debug.panic("{s} after {s}", .{ @errorName(err), @errorName(refused) });
        a.free(final);
    }
}

fn frontierTranscript(prepared: *const core.Prepared, frontier: *const Frontier) !Transcript {
    var transcript: Transcript = .{};
    errdefer transcript.deinit();
    var resident = try open(prepared, frontier.origin);
    defer if (resident.live) retire(&resident);
    for (frontier.steps) |step| {
        const options: resident_types.Publish = .{ .quantum = step.quantum };
        var published = try resident.publish(.{ .encoded = a }, step.control, options);
        published.deinit();
    }
    var cancelled = try resident.publish(.{ .encoded = a }, stop, .{ .quantum = 0 });
    defer cancelled.deinit();
    try transcript.field(cancelled.outcome.encoded);
    if (resident.checkpoint(a)) |bytes| {
        a.free(bytes);
        return error.TestUnexpectedResult;
    } else |err| try transcript.refusal(err);
    const binding = try resident.runtimeBinding();
    try std.testing.expectEqual(.core, try resident.realization());
    try transcript.field(&binding.artifact.digest);
    try transcript.field(&std.mem.toBytes(binding.guest_revision));
    try transcript.field(&std.mem.toBytes(binding.generation));
    var observed = try resident.runtimeObservation(a);
    defer observed.deinit();
    try transcript.field(observed.observation);
    try transcript.field(&std.mem.toBytes(observed.guest_work));
    try resident.beginAdvance(.none, 1);
    try transcript.field(&std.mem.toBytes(try pumpToCut(&resident, base_bulk)));
    const final = try drainToEnd(&resident);
    defer a.free(final);
    try transcript.field(final);
    return transcript;
}

test "a lockstep resident publishes and leaves a cut that neither engine publishes" {
    var preparations = try Preparations.init(disposal_owned);
    defer preparations.deinit();
    var found = try Frontier.find(&preparations.reference);
    defer found.deinit();
    const frontiers = [_]Frontier{ found.restored(), found.started() };
    for (&frontiers) |*reached| {
        var expected = try frontierTranscript(&preparations.reference, reached);
        defer expected.deinit();
        var observed = try frontierTranscript(&preparations.paired, reached);
        defer observed.deinit();
        try std.testing.expectEqualSlices(u8, expected.bytes.items, observed.bytes.items);
    }
}

fn unprojectableResident(prepared: *const core.Prepared, frontier: *const Frontier) !Resident {
    var resident = try open(prepared, frontier.origin);
    errdefer retire(&resident);
    for (frontier.steps) |step| {
        const options: resident_types.Publish = .{ .quantum = step.quantum };
        var published = try resident.publish(.{ .encoded = a }, step.control, options);
        published.deinit();
    }
    var cancelled = try resident.publish(.{ .encoded = a }, stop, .{ .quantum = 0 });
    cancelled.deinit();
    return resident;
}

fn rejectSwitch(
    _: *anyopaque,
    _: capsules.Binding,
    _: []const u8,
    _: []const u8,
) capsules.SwitchDecision {
    return .rejected;
}

test "core-only refusals preserve a terminal resident's realization and checkpoint" {
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    for (direct_realizations) |selected| {
        var prepared = try core.Prepared.initRealization(a, image, selected);
        defer prepared.deinit();
        var resident = try Resident.start(a, &prepared, &workloads.integerBytes(37));
        defer resident.discard();
        a.free(try resident.driveEncoded(a, .none, .{}));
        const before = try resident.checkpoint(a);
        defer a.free(before);
        try std.testing.expectError(error.InvalidState, resident.beginAdvance(.none, 1));
        try std.testing.expectEqual(selected, try resident.realization());
        var fuel = core.Fuel.init(1);
        try std.testing.expectError(error.NoOperation, resident.pumpWithFuel(&fuel));
        try std.testing.expectEqual(1, fuel.remaining.?);
        var exhausted = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
        try std.testing.expectError(error.OutOfMemory, resident.runtimeObservation(
            exhausted.allocator(),
        ));
        try std.testing.expectEqual(selected, try resident.realization());
        const after = try resident.checkpoint(a);
        defer a.free(after);
        try std.testing.expectEqualSlices(u8, before, after);
        try resident.beginAdvance(.none, 0);
        try std.testing.expectEqual(.core, try resident.realization());
    }
}

test "a switch replaces the source realization only on commitment" {
    const Owner = struct {
        fn decide(
            context: *anyopaque,
            _: capsules.Binding,
            _: []const u8,
            _: []const u8,
        ) capsules.SwitchDecision {
            const decision: *const capsules.SwitchDecision = @ptrCast(@alignCast(context));
            return decision.*;
        }
    };
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    const input = &workloads.integerBytes(37);
    for (direct_realizations) |selected| {
        var prepared = try core.Prepared.initRealization(a, image, selected);
        defer prepared.deinit();
        var twin = try Resident.start(a, &prepared, input);
        defer twin.discard();
        const expected = try twin.runtimeBinding();
        var resident = try Resident.start(a, &prepared, input);
        defer resident.discard();
        var decision: capsules.SwitchDecision = .uncertain;
        const owner: capsules.SwitchOwner = .{ .context = &decision, .publish = Owner.decide };
        var stale = expected;
        stale.generation += 1;
        try std.testing.expectError(error.StaleRuntimeBinding, resident.realize(
            stale,
            &prepared.runtime,
            provenance,
            owner,
        ));
        try std.testing.expectEqual(selected, try resident.realization());
        const pending = try resident.realize(expected, &prepared.runtime, provenance, owner);
        try std.testing.expectEqual(.uncertain, pending);
        decision = .rejected;
        try std.testing.expectEqual(.rejected, try resident.resolveRealization(owner));
        try std.testing.expectEqual(selected, try resident.realization());
        decision = .committed;
        const installed = try resident.realize(expected, &prepared.runtime, provenance, owner);
        try std.testing.expectEqual(.committed, installed);
        try std.testing.expectEqual(.core, try resident.realization());
    }
}

fn expectCoreOnlyRefused(resident: *Resident, target: *const trusted.Artifact) !void {
    const refused = error.UnprojectableCut;
    var context: u8 = 0;
    const unbound: capsules.Binding = .{
        .artifact = .{ .digest = @splat(0), .bytes = 0 },
        .guest_revision = 0,
        .outer_revision = 0,
        .generation = 0,
    };
    try std.testing.expectError(refused, resident.runtimeBinding());
    try std.testing.expectError(refused, resident.runtimeObservation(a));
    try std.testing.expectError(refused, resident.runtimeBytes(a));
    try std.testing.expectError(refused, resident.realize(unbound, target, provenance, .{
        .context = &context,
        .publish = rejectSwitch,
    }));
    try std.testing.expectError(refused, resident.beginAdvance(.none, 1));
    try std.testing.expectError(refused, resident.pump(base_bulk));
    try std.testing.expectError(refused, resident.publishCapsule(a, .outer_execution, provenance));
    try std.testing.expectEqual(.direct, try resident.realization());
}

fn expectCoreOnlyServed(resident: *Resident) !void {
    _ = try resident.runtimeBinding();
    var observed = try resident.runtimeObservation(a);
    observed.deinit();
    a.free(try resident.runtimeBytes(a));
    try std.testing.expectError(
        error.InvalidScope,
        resident.publishCapsule(a, .outer_execution, provenance),
    );
    try resident.beginAdvance(.none, 1);
    _ = try pumpToCut(resident, base_bulk);
    try std.testing.expectEqual(.core, try resident.realization());
}

test "only a direct resident refuses core-only operations at a cut no engine projects" {
    var preparations = try Preparations.init(disposal_owned);
    defer preparations.deinit();
    var found = try Frontier.find(&preparations.reference);
    defer found.deinit();
    const frontiers = [_]Frontier{ found.restored(), found.started() };
    for (&frontiers) |*reached| {
        var reference = try unprojectableResident(&preparations.reference, reached);
        defer if (reference.live) retire(&reference);
        try expectCoreOnlyServed(&reference);
        const expected = try drainToEnd(&reference);
        defer a.free(expected);
        var candidate = try unprojectableResident(&preparations.candidate, reached);
        defer if (candidate.live) retire(&candidate);
        try expectCoreOnlyRefused(&candidate, &preparations.candidate.runtime);
        const observed = try drainToEnd(&candidate);
        defer a.free(observed);
        try std.testing.expectEqualSlices(u8, expected, observed);
    }
}

const release_9_3_0 = struct {
    const runtime = @embedFile("../../test/direct/release-9.3.0/semantic-core.kar");
    const image = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");
    const capsule = @embedFile("../../test/direct/release-9.3.0/outer-execution.capsule");
    const outcome = @embedFile("../../test/direct/release-9.3.0/outcome.bin");
    const receipt = @embedFile("../../test/direct/release-9.3.0/receipt.pst3");
    const cut_work = 256;

    fn admit() !trusted.Artifact {
        return trusted.Artifact.init(a, runtime, qualification.artifact_sha256);
    }
};

test "the candidate changes only the source digest in the Kosmos 9.3.0 artifact" {
    var previous = try release_9_3_0.admit();
    defer previous.deinit();
    var prepared = try core.Prepared.init(a, release_9_3_0.image);
    defer prepared.deinit();
    var candidate = try prepared.runtime.bundle();
    const source = (try previous.bundle()).manifest.source;
    try std.testing.expect(!std.mem.eql(u8, &candidate.manifest.source, &source));
    candidate.manifest.source = source;
    const normalized = try artifact.encode(a, candidate);
    defer a.free(normalized);
    try std.testing.expectEqualSlices(u8, release_9_3_0.runtime, normalized);
}

fn resumeReleaseCapsule(prepared: *const core.Prepared) !void {
    var custody: Custody = .{ .capsule = capsules.reference(release_9_3_0.capsule) };
    const capsule = release_9_3_0.capsule;
    var resident = try Resident.restoreCapsule(a, prepared, capsule, custody.verifier());
    defer if (resident.live) resident.discard();
    try std.testing.expect(custody.consumed);
    try std.testing.expectEqual(.core, try resident.realization());
    try std.testing.expectEqual(release_9_3_0.cut_work, try pumpToCut(&resident, base_bulk));
    var published = try resident.publish(.{ .encoded = a }, .none, .{
        .quantum = 0,
        .checkpoint = .receipt,
    });
    defer published.deinit();
    try std.testing.expectEqualSlices(u8, release_9_3_0.outcome, published.outcome.encoded);
    try std.testing.expectEqualSlices(u8, release_9_3_0.receipt, published.checkpoint.?.bytes());
    try resident.transferCheckpoint(published.checkpoint.?);
}

test "an outer execution capsule written by Protean 9.2.0 restores and continues" {
    var previous = try release_9_3_0.admit();
    defer previous.deinit();
    for ([_]core.Realization{ .core, .direct, .lockstep }) |selected| {
        var prepared = try core.Prepared.initWithRuntime(a, release_9_3_0.image, &previous);
        defer prepared.deinit();
        prepared.realization = selected;
        var custody: Custody = .{ .capsule = capsules.reference(release_9_3_0.capsule) };
        var restored = try capsules.restore(
            a,
            &prepared.guest,
            &prepared.runtime,
            release_9_3_0.capsule,
            custody.verifier(),
        );
        restored.deinit();
        try std.testing.expect(custody.consumed);
        try resumeReleaseCapsule(&prepared);
    }
}

test "the candidate refuses a Kosmos 9.3.0 outer capsule before its claim" {
    var prepared = try core.Prepared.initRealization(a, release_9_3_0.image, .core);
    defer prepared.deinit();
    var custody: Custody = .{ .capsule = capsules.reference(release_9_3_0.capsule) };
    try std.testing.expectError(error.InvalidCapsule, capsules.restore(
        a,
        &prepared.guest,
        &prepared.runtime,
        release_9_3_0.capsule,
        custody.verifier(),
    ));
    try std.testing.expect(!custody.consumed);
}

test "a realization never switches under an open transaction on any arm" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    for (direct_realizations) |selected| for ([_]bool{ false, true }) |committed| {
        var prepared = try core.Prepared.initRealization(a, image, selected);
        defer prepared.deinit();
        var execution = try Execution.start(a, &prepared, input);
        defer execution.deinit();
        _ = try execution.run(4);
        var transaction = try execution.begin();
        try std.testing.expectError(error.InvalidState, execution.coreSession());
        try std.testing.expectEqual(selected, execution.realization());
        var outlived = transaction;
        if (committed) transaction.commit() else transaction.rollback();
        _ = try execution.coreSession();
        try std.testing.expectEqual(.core, execution.realization());
        if (committed) outlived.commit() else outlived.rollback();
        var finishing = try execution.begin();
        _ = try execution.run(null);
        finishing.commit();
        const saved = try execution.checkpoint(a);
        a.free(saved);
    };
}

test "a receipt ticket transfers only the live state that issued it, once" {
    const image = try workloads.image(a, .multi_shot);
    defer a.free(image);
    const input = try workloads.arguments(a, .multi_shot, 0);
    defer a.free(input);
    var prepared = try core.Prepared.initRealization(a, image, .core);
    defer prepared.deinit();
    var resident = try Resident.start(a, &prepared, input);
    defer if (resident.live) resident.discard();
    var twin = try Resident.start(a, &prepared, input);
    defer if (twin.live) twin.discard();
    a.free(try resident.driveEncoded(a, .none, .{ .quantum = 3 }));
    a.free(try twin.driveEncoded(a, .none, .{ .quantum = 3 }));
    const cut = try resident.publishCapsule(a, .guest_cut, provenance);
    defer cut.deinit();
    const twin_cut = try twin.publishCapsule(a, .guest_cut, provenance);
    defer twin_cut.deinit();
    try std.testing.expectEqual(cut.ticket.generation, twin_cut.ticket.generation);
    try std.testing.expectEqual(cut.ticket.outer_revision, twin_cut.ticket.outer_revision);
    try std.testing.expect(cut.ticket.issuer != twin_cut.ticket.issuer);
    try expectTicketsRefused(&resident, cut);
    const outer = resident.transferCapsule(cut, .outer_execution);
    try std.testing.expectError(error.InvalidState, outer);
    const copy = cut;
    try resident.transferCapsule(cut, .guest_cut);
    try std.testing.expect(!resident.live);
    try std.testing.expectError(error.InvalidState, resident.transferCapsule(copy, .guest_cut));
    try std.testing.expectError(error.InvalidState, twin.transferCapsule(copy, .guest_cut));
    var bumped = try twin.publish(.{ .record = a }, .none, .{
        .quantum = 0,
        .checkpoint = .receipt,
    });
    defer bumped.deinit();
    try std.testing.expectError(error.InvalidState, twin.transferCapsule(twin_cut, .guest_cut));
    var as_capsule = bumped.checkpoint.?;
    as_capsule.ticket.kind = .guest_cut;
    try std.testing.expectError(error.InvalidState, twin.transferCheckpoint(as_capsule));
    try twin.transferCheckpoint(bumped.checkpoint.?);
    try std.testing.expectError(error.InvalidState, twin.transferCheckpoint(bumped.checkpoint.?));
}

fn expectTicketsRefused(resident: *Resident, cut: CapsuleReceipt) !void {
    const fields = .{ "issuer", "generation" };
    inline for (fields) |name| {
        var forged = cut;
        @field(forged.ticket, name) +%= 1;
        const refused = resident.transferCapsule(forged, .guest_cut);
        try std.testing.expectError(error.InvalidState, refused);
    }
    var revised = cut;
    revised.ticket.outer_revision = cut.ticket.outer_revision.? +% 1;
    const stale = resident.transferCapsule(revised, .guest_cut);
    try std.testing.expectError(error.InvalidState, stale);
    var checkpointed = cut;
    checkpointed.ticket.kind = null;
    const unkinded = resident.transferCapsule(checkpointed, .guest_cut);
    try std.testing.expectError(error.InvalidState, unkinded);
    try std.testing.expectError(error.InvalidState, resident.transferCheckpoint(.{
        .allocator = a,
        .state = cut.capsule,
        .producer = try resident.producingRoot(),
        .pending_digest = null,
        .ticket = cut.ticket,
    }));
}
