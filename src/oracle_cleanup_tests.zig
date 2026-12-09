const std = @import("std");
const core = @import("semantic/session.zig");
const Lockstep = @import("direct/lockstep.zig").Lockstep;
const a = std.testing.allocator;

test "a restored disposal publishes its recaptured cleanup at the caller stop" {
    const image = @embedFile("../test/oracle/cleanup-disposal.bpi3");
    var prepared = try core.Prepared.init(a, image);
    defer prepared.deinit();
    var prior = try Lockstep.start(a, &prepared, &.{});
    defer prior.deinit();
    try std.testing.expect(try prior.run(32) == .progressed);
    const before = try prior.checkpoint(a);
    defer a.free(before);
    var restored = try Lockstep.restore(a, &prepared, before);
    defer restored.deinit();
    try std.testing.expect(try restored.run(1) == .progressed);
    const after = try restored.checkpoint(a);
    defer a.free(after);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(after, &digest, .{});
    try std.testing.expectEqualStrings(
        "4773105521cda4de9a95cba9b774b435a21860fd390a51d5300289d286e56343",
        &std.fmt.bytesToHex(digest, .lower),
    );
}
