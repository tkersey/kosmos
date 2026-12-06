const std = @import("std");
const identity = @import("identity.zig");
const source_identity = @import("../semantic/source_identity.zig");
const a = std.testing.allocator;

fn bound(path: []const u8) bool {
    for (identity.sources) |source| if (std.mem.eql(u8, source, path)) return true;
    return false;
}

test "the listed inclusions and exclusions hold and byte edits change the digest" {
    for ([_][]const u8{
        "bridge.zig",
        "code.zig",
        "codec.zig",
        "engine.zig",
        "identity.zig",
        "kci.zig",
        "lower.zig",
        "repr.zig",
        "session.zig",
        "verify.zig",
        "../base/ops.zig",
        "../base/session.zig",
        "../interpreter_v2/operands.zig",
        "../interpreter_v2/prepared.zig",
        "../interpreter_v2/runtime_types.zig",
        "../interpreter_v2/store.zig",
    }) |required| if (!bound(required)) return error.UnboundCompilerSource;
    for ([_][]const u8{
        "fuzz.zig",
        "generate.zig",
        "mutate.zig",
        "../semantic/artifact.zig",
        "../semantic/driver.zig",
    }) |excluded| try std.testing.expect(!bound(excluded));
    const core = source_identity.digest();
    var inputs = identity.embedded;
    const horos = @import("compiler_options").horos_package;
    const target = identity.target;
    const baseline = identity.original();
    try std.testing.expectEqual(identity.digest(), baseline);
    const other_package = identity.over(core, &inputs, "other", target);
    const other_target = identity.over(core, &inputs, horos, "other");
    try std.testing.expect(!std.mem.eql(u8, &other_package, &baseline));
    try std.testing.expect(!std.mem.eql(u8, &other_target, &baseline));
    inputs[0].path = "other.zig";
    const other_path = identity.over(core, &inputs, horos, target);
    try std.testing.expect(!std.mem.eql(u8, &other_path, &baseline));
    inputs[0] = identity.embedded[0];
    var other_core = core;
    other_core[0] ^= 1;
    const other_digest = identity.over(other_core, &inputs, horos, target);
    try std.testing.expect(!std.mem.eql(u8, &other_digest, &baseline));
    for (&inputs, identity.embedded) |*input, original| {
        const edited = try a.dupe(u8, original.bytes);
        defer a.free(edited);
        edited[edited.len / 2] ^= 1;
        input.bytes = edited;
        const changed = identity.over(core, &inputs, horos, target);
        try std.testing.expect(!std.mem.eql(u8, &changed, &baseline));
        input.bytes = original.bytes;
    }
}

fn expectHex(expected: *const [64]u8, digest: [32]u8) !void {
    try std.testing.expectEqualStrings(expected, &std.fmt.bytesToHex(digest, .lower));
}

test "the core and compiler digests are Kosmos 10.0.0's on every target" {
    const packaged = @import("../semantic_packaged.zig");
    const core = source_identity.digest();
    try expectHex("42edb37803d63d732632d860a28f43575cf9bab56d99eedc6a744c032de29431", core);
    var artifact: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(packaged.bytes, &artifact, .{});
    try expectHex("d8398d71312f65841c1986a4746c3ae6d477937f8697ecdeae49b9b1a9814fca", artifact);
    const horos = @import("compiler_options").horos_package;
    try std.testing.expectEqualStrings(
        "horos-9.0.0-flclaAocYACbKaGyQz0Nmq36XpoBbGXdrnAUegDZPnyg",
        horos,
    );
    const compiler = identity.over(core, &identity.embedded, horos, "");
    try expectHex("4abae70eef93a0b4cb5d2823159a29e123d47efe3ee7518d2841d1e206854daa", compiler);
}
