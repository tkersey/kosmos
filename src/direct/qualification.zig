// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const core = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
pub const artifact_sha256 = hex(
    "330818900ade50de582a25a712c6df4653565cec094422e9b9da1e21f8d6fa6d",
);
pub const test_artifact_sha256 = hex(
    "5e1196329c3951cfbb256073a5558ec51f721ab91a45700e742eff2d01a9d028",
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
