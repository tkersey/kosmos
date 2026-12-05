// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const boundary = @import("../boundary/host.zig");
const w6 = @import("../compiled/w6.zig");
const census = @import("census.zig");
const a = std.testing.allocator;
const protocol = data.invocation;
const Diagnostics = w6.Public.Diagnostics;

const Drive = struct {
    transcript: std.crypto.hash.sha2.Sha256 = .init(.{}),
    transitions: u64 = 0,
    publications: usize = 0,
    census: []u8 = &.{},
};

fn drive(lane: w6.Lane, counted: bool) !Drive {
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    const prepared = try w6.prepareLane(host, a, w6.image, lane);
    defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
    const resident = try host.restore(prepared, a, w6.state, boundary.packaged_root, null).result;
    defer host.discardResident(resident) catch |err| std.debug.panic("{t}", .{err});
    if (counted) try Diagnostics.observeGuestCensus(host, resident);
    try Diagnostics.observeStatistics(host, resident);
    var result: Drive = .{};
    var control: protocol.Control = .none;
    var reply: [64 * 1024]u8 = undefined;
    var replied: usize = 0;
    for (0..w6.publications_max) |_| {
        const publication = try host.publish(resident, .{ .encoded = a }, control, .{
            .quantum = w6.quantum,
            .checkpoint = .receipt,
        }).result;
        defer a.free(publication.outcome.encoded);
        const cut = publication.checkpoint orelse return error.MissingCheckpoint;
        defer a.free(cut.state);
        result.transcript.update(publication.outcome.encoded);
        result.transcript.update(cut.state);
        result.publications += 1;
        var outcome = try protocol.decode(protocol.Outcome, a, publication.outcome.encoded);
        defer outcome.deinit();
        control = switch (outcome.value) {
            .progressed => .none,
            .requested => |pending| answer: {
                var request = try protocol.decode(protocol.Request, a, pending.request);
                defer request.deinit();
                const stored = w6.replies[replied];
                replied += 1;
                const bytes = reply[0..stored.len];
                @memcpy(bytes, stored);
                @memcpy(bytes[20..52], &request.value.request_identity);
                break :answer .{ .reply = bytes };
            },
            else => break,
        };
    } else return error.Runaway;
    result.transitions = (try Diagnostics.statistics(host, resident)).transitions;
    if (counted) result.census = try Diagnostics.guestCensus(host, resident, a);
    return result;
}

fn kind(comptime opcode: data.program.Opcode) usize {
    return @backingInt(opcode);
}

test "guest census attributes every W6 direct step without changing the run" {
    const plain = try drive(.direct, false);
    const observed = try drive(.direct, true);
    defer a.free(observed.census);
    try std.testing.expectEqual(plain.transcript.peek(), observed.transcript.peek());
    try std.testing.expectEqual(plain.transitions, observed.transitions);
    try std.testing.expectEqual(plain.publications, observed.publications);
    const counted = try census.View.init(observed.census);
    try std.testing.expectEqual(2320, counted.steps());
    try std.testing.expectEqual(0, counted.unwinding());
    try std.testing.expectEqual(11, counted.segments());
    try std.testing.expectEqual(1455, counted.functionSteps(10));
    try std.testing.expectEqual(123, counted.functionEntries(10));
    try std.testing.expectEqual(393, counted.kind(kind(.constant)));
    try std.testing.expectEqual(188, counted.kind(kind(.field)));
    var blocks: u64 = 0;
    for (0..counted.blocks) |block| blocks += counted.block(block);
    try std.testing.expectEqual(counted.steps(), blocks);
}

test "guest census is refused on a core resident" {
    try std.testing.expectError(error.InvalidState, drive(.base, true));
}
