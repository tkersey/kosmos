// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const core = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
pub const artifact_sha256 = hex(
    "72c5ec0bd51ffa4bacb2eab3ecc675b39ec9cfd9dc366aa1cb192e9c36bf6ce3",
);
pub const test_artifact_sha256 = hex(
    "72c5ec0bd51ffa4bacb2eab3ecc675b39ec9cfd9dc366aa1cb192e9c36bf6ce3",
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
