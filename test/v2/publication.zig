//! Native publication bytes, failure atomicity, and issuer/generation custody.
const std = @import("std");
const kosmos = @import("kosmos");
const data = @import("horos").data;
const fixtures = @import("host_fixture.zig");
const Fixture = fixtures.Fixture;
const a = std.testing.allocator;
const argument = fixtures.argument;

test "encoded publication charges only final bytes to an exact output budget" {
    for ([_]bool{ false, true }) |external| {
        var fixture: Fixture = try .init(external, kosmos.default_realization);
        defer fixture.deinit();
        const host = fixture.host;
        for ([_]kosmos.CheckpointMode{ .none, .inline_state, .receipt }) |mode| {
            const reference = try fixture.start();
            const original = try host.checkpoint(reference, a);
            defer a.free(original);
            var expected = try host.publish(reference, .{ .encoded = a }, .none, .{
                .checkpoint = mode,
            });
            defer expected.deinit();
            const output = try a.alloc(u8, expected.outcome.encoded.len);
            defer a.free(output);
            const resident = try fixture.restore(original);
            var short = std.heap.FixedBufferAllocator.init(output[0 .. output.len - 1]);
            try std.testing.expectError(error.OutOfMemory, host.publish(resident, .{
                .encoded = short.allocator(),
            }, .none, .{ .checkpoint = mode }));
            const unchanged = try host.checkpoint(resident, a);
            defer a.free(unchanged);
            try std.testing.expectEqualSlices(u8, original, unchanged);
            var exact = std.heap.FixedBufferAllocator.init(output);
            var actual = try host.publish(resident, .{ .encoded = exact.allocator() }, .none, .{
                .checkpoint = mode,
            });
            defer actual.deinit();
            try std.testing.expectEqualSlices(u8, expected.outcome.encoded, actual.outcome.encoded);
            if (expected.checkpoint) |checkpoint| {
                const published = actual.checkpoint.?.bytes();
                try std.testing.expectEqualSlices(u8, checkpoint.bytes(), published);
            }
            a.free(try host.takeCheckpoint(reference, a));
            a.free(try host.takeCheckpoint(resident, a));
        }
    }
}

test "one receipt publication binds exact pending bytes and transfer performs no projection" {
    var fixture: Fixture = try .init(true, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try host.observeStatistics(resident);
    var publication = try host.publish(resident, .{ .encoded = a }, .none, .{
        .checkpoint = .receipt,
    });
    defer publication.deinit();
    try std.testing.expectEqual(1, (try host.statistics(resident)).state_projections);
    try std.testing.expectEqual(1, (try host.statistics(resident)).pending_bindings);
    const encoded = publication.outcome.encoded;
    var outcome = try data.invocation.decode(data.invocation.Outcome, a, encoded);
    defer outcome.deinit();
    try std.testing.expect(outcome.value.requested.state == null);
    var request = try data.invocation.decode(
        data.invocation.Request,
        a,
        outcome.value.requested.request,
    );
    defer request.deinit();
    const receipt = publication.takeCheckpoint().?;
    defer receipt.deinit();
    const digest = data.invocation.stateDigest(receipt.bytes());
    try std.testing.expectEqualSlices(u8, &digest, &request.value.binding.pending_state_digest);
    try std.testing.expectEqualSlices(u8, &digest, &receipt.pendingStateDigest().?);
    const ordinary = try host.checkpoint(resident, a);
    defer a.free(ordinary);
    try std.testing.expectEqualSlices(u8, ordinary, receipt.bytes());
    try host.transferCheckpoint(resident, receipt);
    try std.testing.expectError(error.InvalidHandle, host.transferCheckpoint(resident, receipt));
    try std.testing.expectError(error.InvalidHandle, host.statistics(resident));
    const restored = try fixture.restore(receipt.bytes());
    try std.testing.expectError(error.InvalidState, host.transferCheckpoint(restored, receipt));
    const reply = try data.invocation.encodeOwned(data.invocation.Result, a, .{
        .request_identity = request.value.request_identity,
        .value = &.{},
    });
    defer a.free(reply);
    var terminal = try fixture.publish(restored, .{ .reply = reply }, null);
    defer terminal.deinit();
    try std.testing.expectEqualSlices(u8, &argument, terminal.outcome.record.record.completed);
    const terminal_bytes = try host.checkpoint(restored, a);
    defer a.free(terminal_bytes);
    try std.testing.expectEqualSlices(u8, terminal_bytes, terminal.checkpoint.?.bytes());
    try host.close(restored);
    try std.testing.expectEqual(0, (try host.census()).resident);
}

test "equal content cannot transfer a foreign stale consumed or prior-incarnation receipt" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var first = try fixture.publish(resident, .none, null);
    defer first.deinit();
    const other = try fixture.restore(first.checkpoint.?.bytes());
    var foreign = try fixture.publish(other, .none, 0);
    defer foreign.deinit();
    try std.testing.expectEqualSlices(u8, first.checkpoint.?.bytes(), foreign.checkpoint.?.bytes());
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(resident, foreign.checkpoint.?),
    );
    var later = try fixture.publish(resident, .none, 0);
    defer later.deinit();
    try std.testing.expectEqualSlices(u8, first.checkpoint.?.bytes(), later.checkpoint.?.bytes());
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(resident, first.checkpoint.?),
    );
    const fallback = try host.takeCheckpoint(resident, a);
    defer a.free(fallback);
    const successor = try fixture.restore(fallback);
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(successor, later.checkpoint.?),
    );
    var fresh = try fixture.publish(successor, .none, 0);
    defer fresh.deinit();
    try host.transferCheckpoint(successor, fresh.checkpoint.?);
    const again = try fixture.restore(fresh.checkpoint.?.bytes());
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(again, fresh.checkpoint.?),
    );
    try host.transferCheckpoint(other, foreign.checkpoint.?);
    try std.testing.expectEqual(1, (try host.census()).resident);
}

test "buffer failure after receipt construction preserves state and prior receipt" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var before = try fixture.publish(resident, .none, null);
    defer before.deinit();
    var buffer: [1]u8 = undefined;
    try std.testing.expectError(error.Capacity, host.publish(
        resident,
        .{ .buffer = &buffer },
        .resume_yield,
        .{ .checkpoint = .receipt },
    ));
    const unchanged = try host.checkpoint(resident, a);
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, before.checkpoint.?.bytes(), unchanged);
    try host.transferCheckpoint(resident, before.checkpoint.?);
    const restored = try fixture.restore(before.checkpoint.?.bytes());
    var retry = try fixture.publish(restored, .resume_yield, null);
    defer retry.deinit();
    try std.testing.expectEqualSlices(u8, &argument, retry.outcome.record.record.completed);
}

test "polling yielded state without a checkpoint performs no projection" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try host.observeStatistics(resident);
    var yielded = try host.publish(resident, .{ .record = a }, .none, .{});
    defer yielded.deinit();
    try std.testing.expect(yielded.outcome.record.record == .yielded);
    try std.testing.expectEqual(0, (try host.statistics(resident)).state_projections);
    var poll = try host.publish(resident, .{ .record = a }, .none, .{ .quantum = 0 });
    defer poll.deinit();
    try std.testing.expectEqual(0, (try host.statistics(resident)).state_projections);
}

test "moved receipt outlives a temporary publication output allocator" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    const receipt = blk: {
        var temporary = std.heap.ArenaAllocator.init(a);
        defer temporary.deinit();
        const destination: kosmos.Destination = .{ .encoded = temporary.allocator() };
        var publication = try host.publish(resident, destination, .none, .{
            .checkpoint = .receipt,
        });
        defer publication.deinit();
        break :blk publication.takeCheckpoint().?;
    };
    defer receipt.deinit();
    try host.transferCheckpoint(resident, receipt);
    const restored = try fixture.restore(receipt.bytes());
    var result = try fixture.publish(restored, .resume_yield, null);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, &argument, result.outcome.record.record.completed);
}

test "receipt publication allocation failure rolls back and allows exact retry" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    for (0..std.math.maxInt(usize)) |failures| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        const resident = try host.start(fixture.prepared, failing.allocator(), &argument);
        var before = try fixture.publish(resident, .none, null);
        defer before.deinit();
        failing.fail_index = failing.alloc_index + failures;
        failing.resize_fail_index = failing.resize_index;
        const destination: kosmos.Destination = .{ .encoded = failing.allocator() };
        var publication = host.publish(resident, destination, .resume_yield, .{
            .checkpoint = .receipt,
        }) catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            const unchanged = try host.checkpoint(resident, a);
            defer a.free(unchanged);
            try std.testing.expectEqualSlices(u8, before.checkpoint.?.bytes(), unchanged);
            var retry = try fixture.publish(resident, .resume_yield, null);
            defer retry.deinit();
            try std.testing.expectEqualSlices(u8, &argument, retry.outcome.record.record.completed);
            try host.transferCheckpoint(resident, retry.checkpoint.?);
            continue;
        };
        defer publication.deinit();
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expect(failures > 0);
        try host.transferCheckpoint(resident, publication.checkpoint.?);
        break;
    } else return error.AllocationSweepExhausted;
}
