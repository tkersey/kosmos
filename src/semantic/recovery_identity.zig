const std = @import("std");

pub const policy = "kosmos.source-lower/3";
pub const Source = struct { path: []const u8, bytes: []const u8 };

pub fn digest(
    core: [32]u8,
    ordinary_package: []const u8,
    recovery_package: []const u8,
    sources: []const Source,
) [32]u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(policy);
    hash.update(&core);
    hash.update(ordinary_package);
    hash.update(recovery_package);
    for (sources) |input| inline for (.{ input.path, input.bytes }) |bytes| {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, bytes.len, .little);
        hash.update(&length);
        hash.update(bytes);
    };
    return hash.finalResult();
}
