// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("compiler_options");
const source_identity = @import("../semantic/source_identity.zig");

pub const contract = "kosmos.base-compiler/2";
pub const tier = "T";
pub const target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++
    @tagName(builtin.abi);

pub const sources = options.sources;
pub const Source = struct { path: []const u8, bytes: []const u8 };
pub const embedded = embed: {
    var result: [sources.len]Source = undefined;
    for (sources, &result) |path, *entry| entry.* = .{ .path = path, .bytes = @embedFile(path) };
    break :embed result;
};

var cached: [32]u8 = undefined;
var cache: std.atomic.Value(u8) = .init(0);

pub fn digest() [32]u8 {
    if (cache.load(.acquire) == 2) return cached;
    const value = over(source_identity.digest(), &embedded);
    if (cache.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
        cached = value;
        cache.store(2, .release);
    }
    return value;
}

pub fn over(core: [32]u8, inputs: []const Source) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    frame(&hash, contract);
    frame(&hash, &core);
    frame(&hash, options.horos_package);
    for (inputs) |input| {
        frame(&hash, input.path);
        frame(&hash, input.bytes);
    }
    frame(&hash, tier);
    frame(&hash, target);
    return hash.finalResult();
}

fn frame(hash: *std.crypto.hash.sha2.Sha256, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    hash.update(&length);
    hash.update(bytes);
}
