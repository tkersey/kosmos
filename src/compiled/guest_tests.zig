// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const guest = @import("guest.zig");
const w6 = @import("w6.zig");
const a = std.testing.allocator;

test "two restores retain one prepared guest word past caller release" {
    const encodes = guest.Test.encodes;
    const decodes = guest.Test.decodes;
    var first = try core.Prepared.initRealization(a, w6.image, .core);
    defer first.deinit();
    try std.testing.expect(first.binding.?.encoded.load(.acquire) == null);
    try first.selectCompiled(a);
    try std.testing.expect(first.selection() == .compiled);
    var prepared = try first.clone();
    defer prepared.deinit();
    const binding = prepared.binding.?;
    const word = binding.word;
    first.deinit();
    var left = try core.Session.restore(a, &prepared, w6.state);
    defer left.deinit();
    var right = try core.Session.restore(a, &prepared, w6.state);
    defer right.deinit();
    prepared.deinit();
    for ([_]*core.Session{ &left, &right }) |session| {
        try std.testing.expect(session.driver.outer == .compiled);
        const active = &session.driver.outer.compiled;
        try std.testing.expect(active.binding == binding);
        try std.testing.expectEqual(word, active.guestProgramWord().?);
        try std.testing.expect(active.segments > 0);
        const checkpoint = try session.checkpoint(a);
        defer a.free(checkpoint);
        try std.testing.expectEqualSlices(u8, w6.state, checkpoint);
    }
    try std.testing.expectEqual(encodes + 1, guest.Test.encodes);
    try std.testing.expectEqual(decodes + 1, guest.Test.decodes);
}

fn withLargeGuestBlob(image: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const tmp = arena.allocator();
    const admitted = try data.program_image.Admitted.decode(tmp, image);
    defer admitted.deinit();
    var program = admitted.program();
    const schemas = try tmp.alloc(data.program.Schema, program.schemas.len + 1);
    @memcpy(schemas[0..program.schemas.len], program.schemas);
    schemas[schemas.len - 1] = .bytes;
    program.schemas = schemas;
    const entries = try tmp.alloc(data.program.Literal, program.constants.len + 1);
    @memcpy(entries[0..program.constants.len], program.constants);
    const count = 9 << 20;
    const bytes = try tmp.alloc(u8, count + 4);
    var writer: data.wire.Writer = .{ .output = bytes };
    try writer.natural(count);
    try std.testing.expectEqual(count, bytes.len - writer.position);
    @memset(bytes[writer.position..], 1);
    entries[entries.len - 1] = .{ .schema = schemas.len - 1, .bytes = bytes };
    program.constants = entries;
    return data.program_image.encodeAlloc(a, .{
        .program = program,
        .hints = admitted.image().hints,
    });
}

test "exceeding guest preparation capacity preserves shared code for a fitting guest" {
    const large = try withLargeGuestBlob(w6.image);
    defer a.free(large);
    var fits = try core.Prepared.initRealization(a, w6.image, .core);
    defer fits.deinit();
    try fits.selectCompiled(a);
    const code = (try fits.code()).?;
    var excess = try core.Prepared.initWithRuntime(a, large, &fits.runtime);
    defer excess.deinit();
    excess.plan.?.release();
    excess.plan = fits.plan.?.retain();
    try excess.selectCompiled(a);
    try std.testing.expect(try excess.code() == null);
    const refusal = excess.selection().refused.guest_extent;
    try std.testing.expectEqual((try excess.guest.admitted()).identity(), refusal.guest);
    try std.testing.expect(refusal.extent.requested > refusal.extent.limit);
    try std.testing.expectEqual(code, (try fits.code()).?);
    try std.testing.expectEqual(code, excess.plan.?.code.?);
    try std.testing.expectEqual(0, excess.binding.?.heap.live_words);
    const value = try excess.binding.?.literal();
    try std.testing.expect(value.bytes.len >= 9 << 20);
}

test "a failed guest decode releases its partial heap and a clone can retry" {
    var fits = try core.Prepared.initRealization(a, w6.image, .core);
    defer fits.deinit();
    try fits.selectCompiled(a);
    const code = (try fits.code()).?;
    const runtime = try @import("../semantic/trusted.zig").view(&fits.runtime);
    var control: std.testing.FailingAllocator = .init(a, .{});
    const clean = (try guest.Binding.create(control.allocator(), &fits.guest, runtime)).?;
    defer clean.release();
    _ = try clean.literal();
    const from = control.alloc_index;
    try std.testing.expect(try clean.prepare(code));
    const preparation_allocations = control.alloc_index - from;
    try std.testing.expect(preparation_allocations > 1);
    var fault: std.testing.FailingAllocator = .init(a, .{});
    const bound = (try guest.Binding.create(fault.allocator(), &fits.guest, runtime)).?;
    defer bound.release();
    _ = try bound.literal();
    fault.fail_index = fault.alloc_index + preparation_allocations - 1;
    try std.testing.expect(!try bound.prepare(code));
    try std.testing.expectEqual(.allocation, bound.state.load(.acquire));
    try std.testing.expectEqual(0, bound.budget.live);
    try std.testing.expectEqual(0, bound.word);
    fault.fail_index = std.math.maxInt(usize);
    const held = bound.retain();
    defer held.release();
    try std.testing.expect(try held.prepare(code));
    try std.testing.expectEqual(.ready, bound.state.load(.acquire));
}

const RestoreJob = struct {
    prepared: *const core.Prepared,
    start: *std.atomic.Value(bool),
    failure: ?anyerror = null,

    fn run(self: *RestoreJob) void {
        self.restore() catch |err| {
            self.failure = err;
        };
    }

    fn restore(self: *RestoreJob) !void {
        while (!self.start.load(.acquire)) std.atomic.spinLoopHint(); // tiger: event-loop
        var current = try core.Session.restore(a, self.prepared, w6.state);
        defer current.deinit();
        try std.testing.expect(current.driver.outer == .compiled);
        const binding = current.driver.binding orelse return error.MissingBinding;
        try std.testing.expectEqual(self.prepared.binding.?, binding);
        const output = try current.checkpoint(a);
        defer a.free(output);
        try std.testing.expectEqualSlices(u8, w6.state, output);
        try std.testing.expectEqual(0, guest.Test.decodes);
        try std.testing.expectEqual(0, guest.Test.encodes);
    }
};

test "two simultaneous restores use a prepared guest after releasing its original handle" {
    var source = try core.Prepared.initRealization(a, w6.image, .core);
    defer source.deinit();
    try source.selectCompiled(a);
    var retained = try source.clone();
    defer retained.deinit();
    source.deinit();
    var start: std.atomic.Value(bool) = .init(false);
    var jobs = [2]RestoreJob{
        .{ .prepared = &retained, .start = &start },
        .{ .prepared = &retained, .start = &start },
    };
    var threads: [jobs.len]std.Thread = undefined;
    var active: usize = 0;
    defer {
        start.store(true, .release);
        for (threads[0..active]) |thread| thread.join();
    }
    for (&jobs, &threads) |*job, *thread| {
        thread.* = try std.Thread.spawn(.{}, RestoreJob.run, .{job});
        active += 1;
    }
    start.store(true, .release);
    for (threads) |thread| thread.join();
    active = 0;
    for (jobs) |job| if (job.failure) |err| return err;
}

test "a finite pump discards executor storage and retains the Prepared program" {
    var prepared = try core.Prepared.initRealization(a, w6.image, .core);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    var current = try core.Session.restore(a, &prepared, w6.state);
    defer current.deinit();
    const binding = prepared.binding.?;
    const word = binding.word;
    const decodes = guest.Test.decodes;
    try current.driver.submit(.observe);
    var event = try current.driver.pump(1);
    defer event.deinit();
    const active = &current.driver.outer.compiled;
    try std.testing.expect(active.fallbackSession() != null);
    try std.testing.expect(active.executor == null);
    try std.testing.expectEqual(word, active.guestProgramWord().?);
    try std.testing.expectEqual(binding, active.binding.?);
    try std.testing.expectEqual(decodes, guest.Test.decodes);
}

test "two admitted runtimes prepare distinct bindings for one guest" {
    const artifact = @import("../semantic/artifact.zig");
    const trusted = @import("../semantic/trusted.zig");
    var first = try core.Prepared.initRealization(a, w6.image, .core);
    defer first.deinit();
    var bundle = try first.runtime.bundle();
    bundle.evidence = "distinct artifact";
    const bytes = try artifact.encode(a, bundle);
    defer a.free(bytes);
    var runtime = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer runtime.deinit();
    var second = try core.Prepared.initWithGuestAndRuntime(a, &first.guest, &runtime);
    defer second.deinit();
    const decodes = guest.Test.decodes;
    const encodes = guest.Test.encodes;
    try first.selectCompiled(a);
    try second.selectCompiled(a);
    const left = first.binding.?;
    const right = second.binding.?;
    try std.testing.expect(left.word != right.word);
    const left_bytes = left.admittedLiteral().bytes;
    try std.testing.expectEqualSlices(u8, left_bytes, right.admittedLiteral().bytes);
    try std.testing.expect(left.matches(right.guest_id, try first.runtime.identity()));
    try std.testing.expect(!left.matches(right.guest_id, try second.runtime.identity()));
    try std.testing.expectError(error.InvalidState, left.prepare((try second.code()).?));
    try std.testing.expectEqual(decodes + 2, guest.Test.decodes);
    try std.testing.expectEqual(encodes + 2, guest.Test.encodes);
}

fn unitSequenceGuest(length: []const u8) ![]u8 {
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .{ .seq = 0 }, .{ .internal = .{ .region = 0 } } },
        .scopes = .{ .region_count = 1 },
        .constants = &.{.{ .schema = 1, .bytes = length }},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{},
            .layout = .{ .slots = &.{1} },
            .result = 1,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &.{.{ .opcode = .constant, .destination = 0 }},
            .terminator = .{ .return_value = 0 },
        }},
    };
    return data.program_image.encodeAlloc(a, .unhinted(program));
}

test "one generic plan executes compact unit sequences at their exact guest lengths" {
    const max = @as([9]u8, @splat(0xff)) ++ [_]u8{1};
    const lengths = [_][]const u8{ &max, &.{3} };
    var first = try core.Prepared.initRealization(a, w6.image, .core);
    defer first.deinit();
    try first.selectCompiled(a);
    const code = (try first.code()).?;
    for (lengths) |length| {
        const image = try unitSequenceGuest(length);
        defer a.free(image);
        var selected = try core.Prepared.initWithRuntime(a, image, &first.runtime);
        defer selected.deinit();
        selected.plan.?.release();
        selected.plan = first.plan.?.retain();
        try selected.selectCompiled(a);
        var current = try core.Session.start(a, &selected, &.{});
        defer current.deinit();
        if (length.len == max.len) {
            const refusal = selected.selection().refused.guest_extent;
            try std.testing.expectEqual((try selected.guest.admitted()).identity(), refusal.guest);
            try std.testing.expectEqual(.length, refusal.extent.kind);
            try std.testing.expectEqual(std.math.maxInt(u64), refusal.extent.requested);
            try std.testing.expect(current.driver.outer == .base);
        } else {
            try std.testing.expectEqual(code, (try selected.code()).?);
            try std.testing.expect(current.driver.outer == .compiled);
            try std.testing.expect(current.driver.outer.compiled.segments > 0);
        }
        try std.testing.expectEqual(code, first.plan.?.code.?);
        const result = try current.run(null);
        try std.testing.expect(result == .completed);
        try std.testing.expectEqualSlices(u8, length, try current.bytes(&result.completed));
    }
}

test "a live resident retains its guest and plan after Host cache eviction" {
    const artifact = @import("../semantic/artifact.zig");
    var root = try core.builtin(a);
    defer root.deinit();
    const program = try data.program_image.Admitted.decode(a, w6.image);
    defer program.deinit();
    var rewritten = try @import("w6_setup.zig").derived(a, &root, program);
    defer rewritten.deinit();
    const bytes = try artifact.encode(a, try rewritten.bundle());
    defer a.free(bytes);
    const host = try w6.Public.Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 1 });
    defer host.destroy() catch @panic("busy eviction test Host");
    try w6.Public.Diagnostics.Certification.attach(host, 1);
    const resident = acquired: {
        const first = try host.prepare(a, w6.image, .core);
        defer host.releasePrepared(first) catch @panic("lost original preparation");
        const origin = @import("../boundary/host.zig").packaged_root;
        break :acquired try host.restore(first, a, w6.state, origin, null).result;
    };
    defer host.discardResident(resident) catch @panic("lost surviving resident");
    const alternate = try host.admitRuntime(a, bytes, artifact.digest(bytes));
    defer host.releaseRuntime(alternate) catch @panic("lost alternate runtime");
    const second = try host.prepareWithRuntime(a, w6.image, alternate, .{});
    defer host.releasePrepared(second) catch @panic("lost alternate preparation");
    try std.testing.expect(try w6.Public.Diagnostics.selection(host, second) == .compiled);
    const before = try w6.Public.Diagnostics.physical(host, resident);
    const binding = try host.runtimeBinding(resident, null).result;
    try std.testing.expectEqual(try root.identity(), binding.artifact.digest);
    const checkpoint = (try host.checkpoint(resident, a, null).result).state;
    defer a.free(checkpoint);
    try std.testing.expectEqualSlices(u8, w6.state, checkpoint);
    const decodes = guest.Test.decodes;
    const encodes = guest.Test.encodes;
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 1,
    }).result;
    defer a.free(published.outcome.encoded);
    try std.testing.expectEqual(1, published.guest_work);
    const after = try w6.Public.Diagnostics.physical(host, resident);
    try std.testing.expect(after.executor == .compiled and after.segments > before.segments);
    try std.testing.expectEqual(decodes, guest.Test.decodes);
    try std.testing.expectEqual(encodes, guest.Test.encodes);
}

test "a failed program derivation stays underived and its retry derives once" {
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    const binding = shared.binding.?;
    const projection = @import("../semantic/projection.zig");
    const expected = try projection.plannedBytes(a, try shared.guest.admitted());
    defer a.free(expected);
    const parent = binding.allocator;
    defer binding.allocator = parent;
    const encodes = guest.Test.encodes;
    for (0..1 << 16) |index| {
        var failing: std.testing.FailingAllocator = .init(parent, .{ .fail_index = index });
        binding.allocator = failing.allocator();
        const derived = binding.literal() catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expect(binding.encoded.load(.acquire) == null);
            try std.testing.expectEqual(encodes, guest.Test.encodes);
            continue;
        };
        binding.allocator = parent;
        try std.testing.expect(index != 0);
        try std.testing.expectEqualSlices(u8, expected, derived.bytes);
        try std.testing.expectEqual(encodes + 1, guest.Test.encodes);
        return;
    }
    return error.Unexhausted;
}
