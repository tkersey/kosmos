// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("compiler_options");
const source_identity = @import("../semantic/source_identity.zig");

pub const contract = "kosmos.base-compiler/2";
pub const tier = "T";
pub const ahead_tier = "A";
pub const target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++
    @tagName(builtin.abi);

pub const sources = options.sources;
pub const Source = struct { path: []const u8, bytes: []const u8 };
pub const embedded = embed: {
    var result: [sources.len]Source = undefined;
    for (sources, &result) |path, *entry| entry.* = .{ .path = path, .bytes = @embedFile(path) };
    break :embed result;
};

pub fn digest() [32]u8 {
    comptime {
        if (!std.mem.eql(u8, target, options.target)) @compileError("compiler target mismatch");
    }
    return options.digest;
}

pub fn original() [32]u8 {
    return over(source_identity.digest(), &embedded, options.horos_package, target);
}

pub fn over(
    core: [32]u8,
    inputs: []const Source,
    horos: []const u8,
    arch_os_abi: []const u8,
) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    frame(&hash, contract);
    frame(&hash, &core);
    frame(&hash, horos);
    for (inputs) |input| {
        frame(&hash, input.path);
        frame(&hash, input.bytes);
    }
    frame(&hash, tier);
    frame(&hash, arch_os_abi);
    return hash.finalResult();
}

const own_ahead = own: {
    @setEvalBranchQuota(1_000_000);
    break :own aheadOf(options.digest, builtin.zig_version_string, @tagName(builtin.mode));
};

pub fn ahead(tier_digest: [32]u8) [32]u8 {
    if (std.mem.eql(u8, &tier_digest, &options.digest)) return own_ahead;
    return aheadOf(tier_digest, builtin.zig_version_string, @tagName(builtin.mode));
}

pub fn aheadOf(tier_digest: [32]u8, zig_version: []const u8, mode: []const u8) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    frame(&hash, contract);
    frame(&hash, &tier_digest);
    frame(&hash, ahead_tier);
    frame(&hash, zig_version);
    frame(&hash, mode);
    return hash.finalResult();
}

fn frame(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    hash.update(&length);
    hash.update(bytes);
}
