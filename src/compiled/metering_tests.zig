const std = @import("std");
const metering = @import("metering.zig");
const identity = @import("identity.zig");

test "finite W6 publication projects on T and matches forced base at the grant boundary" {
    try metering.matchedPublication(std.testing.allocator, identity.digest());
}
