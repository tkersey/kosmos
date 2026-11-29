const std = @import("std");
const identity = @import("compiled/identity.zig");

pub fn main() !void {
    if (check_identity() != 1) return error.CompilerIdentityMismatch;
    try @import("compiled/width_probe.zig").check();
}

export fn check_identity() u32 {
    return @intFromBool(std.mem.eql(u8, &identity.digest(), &identity.original()));
}

export fn check_width() u32 {
    @import("compiled/width_probe.zig").check() catch return 0;
    return 1;
}
