const std = @import("std");
const kosmos = @import("kosmos");
const values = @import("values");

const Identity = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize),
};

const Contract = struct {
    pub const Host = kosmos.Host;
    pub const Reference = kosmos.Capsule.Reference;
    pub const Checkpoint = struct {
        allocator: std.mem.Allocator,
        state: []u8,
        issuer: *const Identity,
    };
};

comptime {
    values.require(Contract, .{
        .host = kosmos.Host,
        .lent = &.{ kosmos.Capsule.Verifier, kosmos.Capsule.SwitchOwner },
    });
}
