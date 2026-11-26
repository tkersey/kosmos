// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const core = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");

pub const artifact_sha256: artifact.Digest = pinned: {
    var digest: artifact.Digest = undefined;
    _ = std.fmt.hexToBytes(
        &digest,
        "07f2541d7237f57c684f7654eebba77339831ecc39ba8ae4b3a9142bd4c4e761",
    ) catch |err| @compileError(@errorName(err));
    break :pinned digest;
};

pub const Error = error{RealizationUnqualified};

pub fn check(prepared: *const core.Prepared) Error!void {
    const executed = trusted.View.of(&prepared.runtime) catch return error.RealizationUnqualified;
    if (!std.mem.eql(u8, &executed.identity(), &artifact_sha256))
        return error.RealizationUnqualified;
}
