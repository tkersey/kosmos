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
    const baseline = identity.over(core, &inputs);
    try std.testing.expectEqual(identity.digest(), baseline);
    try std.testing.expectEqual(identity.digest(), baseline);
    var other_core = core;
    other_core[0] ^= 1;
    try std.testing.expect(!std.mem.eql(u8, &identity.over(other_core, &inputs), &baseline));
    for (&inputs, identity.embedded) |*input, original| {
        const edited = try a.dupe(u8, original.bytes);
        defer a.free(edited);
        edited[edited.len / 2] ^= 1;
        input.bytes = edited;
        try std.testing.expect(!std.mem.eql(u8, &identity.over(core, &inputs), &baseline));
        input.bytes = original.bytes;
    }
}
