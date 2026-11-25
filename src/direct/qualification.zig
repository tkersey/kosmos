// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const core = @import("../semantic/session.zig");

pub const artifact_sha256: artifact.Digest = pinned: {
    var digest: artifact.Digest = undefined;
    _ = std.fmt.hexToBytes(
        &digest,
        "b8968a7127a6524a089673bee0e2b7c4e5fa0575ead9d1ee4be8f5e6461916e1",
    ) catch |err| @compileError(@errorName(err));
    break :pinned digest;
};

pub const Error = error{RealizationUnqualified};

pub fn check(prepared: *const core.Prepared) Error!void {
    if (!std.mem.eql(u8, &prepared.runtime.identity(), &artifact_sha256))
        return error.RealizationUnqualified;
}
