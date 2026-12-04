// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const core = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
pub const artifact_sha256 = hex(
    "026fa841454a25207f13129e6ffcc9d00957f2a93e10d1c7b6e6c7263f4225cc",
);
pub const test_artifact_sha256 = hex(
    "026fa841454a25207f13129e6ffcc9d00957f2a93e10d1c7b6e6c7263f4225cc",
);

fn hex(comptime value: []const u8) artifact.Digest {
    var digest: artifact.Digest = undefined;
    _ = std.fmt.hexToBytes(&digest, value) catch |err| @compileError(@errorName(err));
    return digest;
}

pub const Error = error{RealizationUnqualified};

pub fn check(prepared: *const core.Prepared) Error!void {
    return checkRuntime(&prepared.runtime);
}

pub fn checkRuntime(runtime: *const trusted.Artifact) Error!void {
    const executed = runtime.identity() catch return error.RealizationUnqualified;
    if (std.mem.eql(u8, &executed, &artifact_sha256)) return;
    const comparison = @import("builtin").is_test or @import("compiler_options").compare_candidate;
    if (comparison and std.mem.eql(u8, &executed, &test_artifact_sha256)) return;
    return error.RealizationUnqualified;
}
