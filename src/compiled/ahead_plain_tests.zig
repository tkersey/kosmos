// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const protocol = @import("horos_data").invocation;
const boundary = @import("../boundary/host.zig");
const artifact = @import("../semantic/artifact.zig");
const ahead = @import("ahead.zig");
const identity = @import("identity.zig");
const w6 = @import("w6.zig");
const Host = w6.Public.Host;
const Certification = w6.Public.Diagnostics.Certification;
const a = std.testing.allocator;
const release = @embedFile("../../test/direct/release-9.3.0/semantic-core.kar");
const guest = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");
const input = std.mem.toBytes(std.mem.nativeToLittle(u64, 37));
const publications_max = 4096;
const grant: u64 = 1 << 40;

fn blob(out: *std.ArrayList(u8), bytes: []const u8) !void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    try out.appendSlice(a, &length);
    try out.appendSlice(a, bytes);
}

fn transcript(fenced: bool, quantum: u64, out: *std.ArrayList(u8)) !void {
    const root = artifact.digest(release);
    const fixed = identity.ahead(identity.digest());
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("plain Host");
    try Certification.attach(host, 1);
    const approved = [_][32]u8{root};
    const access = boundary.Access(Host);
    const prepared = try access.admitAndPrepare(host, a, guest, release, root, &approved);
    defer host.releasePrepared(prepared) catch @panic("plain preparation");
    if (fenced) try Certification.importFence(host, .{
        .artifact = root,
        .compiler = fixed,
        .code = @splat(0),
    });
    const resident = try host.start(prepared, a, &input, grant).result;
    defer host.discardResident(resident) catch @panic("plain resident");
    const executing = (try Certification.executing(host, resident)) orelse
        return error.MissingPair;
    const expected = if (fenced) identity.digest() else fixed;
    try std.testing.expectEqualSlices(u8, &expected, &executing.compiler);
    var control: protocol.Control = .none;
    for (0..publications_max) |_| {
        const published = try host.publish(resident, .{ .encoded = a }, control, .{
            .quantum = quantum,
            .checkpoint = .receipt,
            .base_transitions = grant,
        }).result;
        defer a.free(published.outcome.encoded);
        defer if (published.checkpoint) |receipt| a.free(receipt.state);
        const receipt = published.checkpoint orelse return error.MissingReceipt;
        try blob(out, published.outcome.encoded);
        try blob(out, receipt.state);
        try blob(out, std.mem.asBytes(&published.guest_work));
        var outcome = try protocol.decode(protocol.Outcome, a, published.outcome.encoded);
        defer outcome.deinit();
        control = switch (outcome.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .completed => return,
            else => return error.UnexpectedOutcome,
        };
    } else return error.Runaway;
}

test "the shipped plain form runs an approved root in lockstep with T at every publication" {
    try std.testing.expectEqual(.plain, ahead.mode);
    for ([_]u64{ 1, 3, 64, 256 }) |quantum| {
        var fixed: std.ArrayList(u8) = .empty;
        defer fixed.deinit(a);
        var tier: std.ArrayList(u8) = .empty;
        defer tier.deinit(a);
        try transcript(false, quantum, &fixed);
        try transcript(true, quantum, &tier);
        try std.testing.expect(fixed.items.len != 0);
        try std.testing.expectEqualSlices(u8, tier.items, fixed.items);
    }
}
