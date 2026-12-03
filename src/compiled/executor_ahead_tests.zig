// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const identity = @import("identity.zig");
const rows = @import("executor_tests.zig");
const w6 = @import("w6.zig");
const Fixture = rows.Fixture;
const Certification = w6.Public.Diagnostics.Certification;

fn fixed() [32]u8 {
    return identity.ahead(identity.digest());
}

test "executor row: an approved root with a compiled-in table runs ahead and parks as base parks" {
    var fast = try Fixture.init(.decided, .root);
    defer fast.deinit();
    var tier = try Fixture.init(.compiled, .root);
    defer tier.deinit();
    var reference = try Fixture.init(.base, .root);
    defer reference.deinit();
    const planned = try fast.planned();
    try std.testing.expectEqual(.ahead, planned.executor);
    try rows.expectPair(planned, fixed());
    const compiled = try tier.planned();
    try std.testing.expectEqual(.compiled, compiled.executor);
    try rows.expectPair(compiled, identity.digest());
    try std.testing.expectEqual(.base, (try reference.planned()).executor);
    const resident = try fast.restore();
    defer fast.discard(resident);
    try rows.expectSame(planned, try fast.running(resident));
    for (rows.quanta) |quantum| {
        const expected = try reference.transcript(quantum, null);
        try std.testing.expectEqual(expected, try tier.transcript(quantum, null));
        try std.testing.expectEqual(expected, try fast.transcript(quantum, null));
    }
}

test "executor row: a fence removes its own pair, a compiled fence also ahead, siblings stay" {
    var fixture = try Fixture.init(.decided, .root);
    defer fixture.deinit();
    const planned = (try fixture.planned()).pair.?;
    var sibling = planned;
    sibling.artifact[0] ^= 1;
    try Certification.importFence(fixture.host, sibling);
    try Certification.importFence(fixture.host, .{
        .artifact = sibling.artifact,
        .compiler = identity.digest(),
        .code = planned.code,
    });
    try std.testing.expectEqual(.ahead, (try fixture.planned()).executor);
    const resident = try fixture.restore();
    defer fixture.discard(resident);
    try std.testing.expectEqual(.ahead, (try fixture.running(resident)).executor);
    try Certification.importFence(fixture.host, planned);
    const reselected = try fixture.planned();
    try std.testing.expectEqual(.compiled, reselected.executor);
    try rows.expectPair(reselected, identity.digest());
    try fixture.publishWithin(resident, null);
    try rows.expectSame(reselected, try fixture.running(resident));
    var inherited = try Fixture.init(.decided, .root);
    defer inherited.deinit();
    const running = try inherited.restore();
    defer inherited.discard(running);
    try std.testing.expectEqual(.ahead, (try inherited.running(running)).executor);
    const compiled: Certification.Pair = .{
        .artifact = planned.artifact,
        .compiler = identity.digest(),
        .code = planned.code,
    };
    try Certification.importFence(inherited.host, compiled);
    const fenced = try inherited.planned();
    try std.testing.expectEqual(.base, fenced.executor);
    try std.testing.expect(fenced.fenced);
    try std.testing.expectEqual(@as(?Certification.Pair, compiled), fenced.pair);
    try inherited.publishWithin(running, null);
    const retired = try inherited.running(running);
    try std.testing.expectEqual(.base, retired.executor);
    try std.testing.expectEqual(null, retired.pair);
}
