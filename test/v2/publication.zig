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
            const original = (try host.checkpoint(reference, a, null).result).state;
            defer a.free(original);
            const expected = try host.publish(reference, .{ .encoded = a }, .none, .{
                .checkpoint = mode,
            }).result;
            defer fixtures.releasePublication(expected);
            const output = try a.alloc(u8, expected.outcome.encoded.len);
            defer a.free(output);
            const resident = try fixture.restore(original);
            var short = std.heap.FixedBufferAllocator.init(output[0 .. output.len - 1]);
            try std.testing.expectError(error.OutOfMemory, host.publish(resident, .{
                .encoded = short.allocator(),
            }, .none, .{ .checkpoint = mode }).result);
            const unchanged = (try host.checkpoint(resident, a, null).result).state;
            defer a.free(unchanged);
            try std.testing.expectEqualSlices(u8, original, unchanged);
            var exact = std.heap.FixedBufferAllocator.init(output);
            const actual = try host.publish(resident, .{ .encoded = exact.allocator() }, .none, .{
                .checkpoint = mode,
            }).result;
            defer if (actual.checkpoint) |receipt| a.free(receipt.state);
            try std.testing.expectEqualSlices(u8, expected.outcome.encoded, actual.outcome.encoded);
            if (expected.checkpoint) |checkpoint| {
                try std.testing.expectEqualSlices(u8, checkpoint.state, actual.checkpoint.?.state);
            }
            a.free((try host.takeCheckpoint(reference, a, null).result).state);
            a.free((try host.takeCheckpoint(resident, a, null).result).state);
        }
    }
}

test "one receipt publication binds exact pending bytes and transfer performs no projection" {
    var fixture: Fixture = try .init(true, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try kosmos.Diagnostics.observeStatistics(host, resident);
    const publication = try host.publish(resident, .{ .encoded = a }, .none, .{
        .checkpoint = .receipt,
    }).result;
    defer a.free(publication.outcome.encoded);
    const counted = try kosmos.Diagnostics.statistics(host, resident);
    try std.testing.expectEqual(1, counted.state_projections);
    try std.testing.expectEqual(1, counted.pending_bindings);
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
    const receipt = publication.checkpoint.?;
    defer a.free(receipt.state);
    const digest = data.invocation.stateDigest(receipt.state);
    try std.testing.expectEqualSlices(u8, &digest, &request.value.binding.pending_state_digest);
    try std.testing.expectEqualSlices(u8, &digest, &receipt.pending_digest.?);
    const ordinary = (try host.checkpoint(resident, a, null).result).state;
    defer a.free(ordinary);
    try std.testing.expectEqualSlices(u8, ordinary, receipt.state);
    try host.transferCheckpoint(resident, receipt);
    try std.testing.expectError(error.InvalidHandle, host.transferCheckpoint(resident, receipt));
    try std.testing.expectError(error.InvalidHandle, kosmos.Diagnostics.statistics(host, resident));
    const restored = try fixture.restore(receipt.state);
    try std.testing.expectError(error.InvalidState, host.transferCheckpoint(restored, receipt));
    const foreign = try data.invocation.encodeOwned(data.invocation.Result, a, .{
        .request_identity = @splat(0),
        .value = &.{},
    });
    defer a.free(foreign);
    const rejected = fixture.publish(restored, .{ .reply = foreign }, null);
    try std.testing.expectError(error.InvalidInput, rejected);
    try std.testing.expectEqualStrings("InvalidResult", kosmos.Diagnostics.refusal());
    const reply = try data.invocation.encodeOwned(data.invocation.Result, a, .{
        .request_identity = request.value.request_identity,
        .value = &.{},
    });
    defer a.free(reply);
    var terminal = try fixture.publish(restored, .{ .reply = reply }, null);
    defer terminal.deinit();
    try std.testing.expectEqualSlices(u8, &argument, terminal.outcome.value.completed);
    const terminal_bytes = (try host.checkpoint(restored, a, null).result).state;
    defer a.free(terminal_bytes);
    try std.testing.expectEqualSlices(u8, terminal_bytes, terminal.receipt().state);
    try host.close(restored);
    try std.testing.expectEqual(0, (try kosmos.Diagnostics.census(host)).resident);
}

test "equal content cannot transfer a foreign stale consumed or prior-incarnation receipt" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    var first = try fixture.publish(resident, .none, null);
    defer first.deinit();
    const other = try fixture.restore(first.receipt().state);
    var foreign = try fixture.publish(other, .none, 0);
    defer foreign.deinit();
    try std.testing.expectEqualSlices(u8, first.receipt().state, foreign.receipt().state);
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(resident, foreign.receipt()),
    );
    var later = try fixture.publish(resident, .none, 0);
    defer later.deinit();
    try std.testing.expectEqualSlices(u8, first.receipt().state, later.receipt().state);
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(resident, first.receipt()),
    );
    const fallback = (try host.takeCheckpoint(resident, a, null).result).state;
    defer a.free(fallback);
    const successor = try fixture.restore(fallback);
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(successor, later.receipt()),
    );
    var fresh = try fixture.publish(successor, .none, 0);
    defer fresh.deinit();
    try host.transferCheckpoint(successor, fresh.receipt());
    const again = try fixture.restore(fresh.receipt().state);
    try std.testing.expectError(
        error.InvalidState,
        host.transferCheckpoint(again, fresh.receipt()),
    );
    try host.transferCheckpoint(other, foreign.receipt());
    try std.testing.expectEqual(1, (try kosmos.Diagnostics.census(host)).resident);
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
    ).result);
    const unchanged = (try host.checkpoint(resident, a, null).result).state;
    defer a.free(unchanged);
    try std.testing.expectEqualSlices(u8, before.receipt().state, unchanged);
    try host.transferCheckpoint(resident, before.receipt());
    const restored = try fixture.restore(before.receipt().state);
    var retry = try fixture.publish(restored, .resume_yield, null);
    defer retry.deinit();
    try std.testing.expectEqualSlices(u8, &argument, retry.outcome.value.completed);
}

test "polling yielded state without a checkpoint performs no projection" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    const resident = try fixture.start();
    try kosmos.Diagnostics.observeStatistics(host, resident);
    const published = try host.publish(resident, .{ .encoded = a }, .none, .{}).result;
    var yielded = try fixtures.Published.read(published);
    defer yielded.deinit();
    try std.testing.expect(yielded.outcome.value == .yielded);
    try std.testing.expectEqual(0, (try statistics(host, resident)).state_projections);
    const poll = try host.publish(resident, .{ .encoded = a }, .none, .{ .quantum = 0 }).result;
    defer fixtures.releasePublication(poll);
    try std.testing.expectEqual(0, (try statistics(host, resident)).state_projections);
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
        const publication = try host.publish(resident, destination, .none, .{
            .checkpoint = .receipt,
        }).result;
        break :blk publication.checkpoint.?;
    };
    defer a.free(receipt.state);
    try host.transferCheckpoint(resident, receipt);
    const restored = try fixture.restore(receipt.state);
    var result = try fixture.publish(restored, .resume_yield, null);
    defer result.deinit();
    try std.testing.expectEqualSlices(u8, &argument, result.outcome.value.completed);
}

test "receipt publication allocation failure rolls back and allows exact retry" {
    var fixture: Fixture = try .init(false, kosmos.default_realization);
    defer fixture.deinit();
    const host = fixture.host;
    for (0..std.math.maxInt(usize)) |failures| {
        var failing = std.testing.FailingAllocator.init(a, .{});
        const resident = try host.start(
            fixture.prepared,
            failing.allocator(),
            &argument,
            null,
        ).result;
        var before = try fixture.publish(resident, .none, null);
        defer before.deinit();
        failing.fail_index = failing.alloc_index + failures;
        failing.resize_fail_index = failing.resize_index;
        const destination: kosmos.Destination = .{ .encoded = failing.allocator() };
        const publication = host.publish(resident, destination, .resume_yield, .{
            .checkpoint = .receipt,
        }).result catch |err| {
            failing.fail_index = std.math.maxInt(usize);
            failing.resize_fail_index = std.math.maxInt(usize);
            try std.testing.expectEqual(error.OutOfMemory, err);
            const unchanged = (try host.checkpoint(resident, a, null).result).state;
            defer a.free(unchanged);
            try std.testing.expectEqualSlices(u8, before.receipt().state, unchanged);
            var retry = try fixture.publish(resident, .resume_yield, null);
            defer retry.deinit();
            try std.testing.expectEqualSlices(u8, &argument, retry.outcome.value.completed);
            try host.transferCheckpoint(resident, retry.receipt());
            continue;
        };
        defer fixtures.releasePublication(publication);
        failing.fail_index = std.math.maxInt(usize);
        failing.resize_fail_index = std.math.maxInt(usize);
        try std.testing.expect(failures > 0);
        try host.transferCheckpoint(resident, publication.checkpoint.?);
        break;
    } else return error.AllocationSweepExhausted;
}

fn statistics(host: *kosmos.Host, resident: kosmos.Resident) !kosmos.Diagnostics.Statistics {
    return kosmos.Diagnostics.statistics(host, resident);
}
