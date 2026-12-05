// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const boundary = @import("../boundary/host.zig");
const artifact = @import("../semantic/artifact.zig");
const ahead = @import("ahead.zig");
const code_module = @import("code.zig");
const identity = @import("identity.zig");
const fuzz = @import("fuzz.zig");
const w6 = @import("w6.zig");
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const a = std.testing.allocator;
const release = @embedFile("../../test/direct/release-9.3.0/semantic-core.kar");
const guest = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");

fn admit(host: *Host, allocator: std.mem.Allocator, approved: []const [32]u8) !boundary.Prepared {
    const root = artifact.digest(release);
    return boundary.Access(Host).admitAndPrepare(host, allocator, guest, release, root, approved);
}

test "an unapproved root with compiled-in code is refused exactly as without it" {
    const root = artifact.digest(release);
    try std.testing.expectEqual(1, ahead.entries.len);
    try std.testing.expectEqualSlices(u8, &root, &ahead.entries[0].artifact);
    var meters: [2]fuzz.Meter = .{ .{ .parent = a }, .{ .parent = a } };
    for (&meters, [_]bool{ true, false }) |*meter, bind| {
        code_module.Test.bind_ahead = bind;
        defer code_module.Test.bind_ahead = true;
        const allocator = meter.allocator();
        const host = try Host.create(allocator, .{ .prepared = 1, .resident = 1, .runtime = 0 });
        defer host.destroy() catch @panic("unapproved Host");
        try Diagnostics.Certification.attach(host, 1);
        try std.testing.expectError(error.InvalidInput, admit(host, allocator, &.{}));
        try std.testing.expectEqualStrings("UnapprovedRoot", Diagnostics.refusal());
        try std.testing.expectEqual(0, (try Diagnostics.census(host)).prepared);
    }
    try std.testing.expectEqual(meters[1].requests, meters[0].requests);
    try std.testing.expectEqual(meters[1].peak, meters[0].peak);
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("approved Host");
    try Diagnostics.Certification.attach(host, 1);
    const approved = [_][32]u8{root};
    const prepared = try admit(host, a, &approved);
    defer host.releasePrepared(prepared) catch @panic("approved preparation");
    const planned = (try Diagnostics.Certification.planned(host, prepared)).?;
    try std.testing.expectEqualSlices(u8, &identity.ahead(identity.digest()), &planned.compiler);
}
