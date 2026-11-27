// Copyright (c) 2026 World contributors. MIT license.
//! Reusable immutable Program ownership. Sessions retain their own strong lease.
const std = @import("std");
const data = @import("horos_data");
const Layouts = @import("frame_layouts.zig").Layouts;
const tenure = @import("tenure.zig");
pub const Error = data.program_image.Error || error{InvalidState};
pub const Contract = struct { payload: []const u8, resume_value: []const u8 };

const Storage = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    admitted: *data.program_image.Admitted,
    arena: std.heap.ArenaAllocator,
    contracts: []const ?Contract,
    layouts: Layouts,
};

pub const Core = opaque {
    pub fn admitted(self: *const Core) *const data.program_image.Admitted {
        return storage(@constCast(self)).admitted;
    }
};

fn storage(core: *Core) *Storage {
    return @ptrCast(@alignCast(core));
}

fn retain(core: *Core) Error!void {
    const owner = storage(core);
    // The caller holds a live lease and synchronizes its transfer. Retain
    // changes only the count; checked CAS cannot transiently wrap it to zero.
    var current = owner.references.load(.monotonic);
    while (true) { // tiger: event-loop
        std.debug.assert(current != 0);
        const next = std.math.add(usize, current, 1) catch return error.InvalidState;
        current = owner.references.cmpxchgWeak(
            current,
            next,
            .monotonic,
            .monotonic,
        ) orelse return;
    }
}

fn release(core: *Core) void {
    const owner = storage(core);
    // Distinct Sessions release through distinct gates. The final RMW is
    // the sole destruction winner and acquires all preceding releases.
    const previous = owner.references.fetchSub(1, .acq_rel);
    std.debug.assert(previous != 0);
    if (previous != 1) return;
    const allocator = owner.allocator;
    owner.layouts.deinit();
    owner.arena.deinit();
    owner.admitted.deinit();
    allocator.destroy(owner);
}

pub fn live(guest: *const Prepared) Error!*Core {
    const owner = tenure.held(guest) orelse return error.InvalidState;
    return owner.core orelse error.InvalidState;
}

pub fn frameLayouts(guest: *const Prepared) Error!*const Layouts {
    return &storage(try live(guest)).layouts;
}

/// An owning handle: clone explicitly to acquire another reference. Operations
/// on each handle are sequential. Independent Sessions may use separate threads
/// when their allocators, including this preparation's allocator, support it.
pub const Prepared = struct {
    core: ?*Core,
    tenure: tenure.Tenure,

    pub fn init(allocator: std.mem.Allocator, image: []const u8) Error!Prepared {
        const decoded = try data.program_image.Admitted.decode(allocator, image);
        errdefer decoded.deinit();
        const program = decoded.program();
        var layouts = try Layouts.init(allocator, program.functions);
        errdefer layouts.deinit();
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const contracts = try a.alloc(?Contract, program.effects.len);
        @memset(contracts, null);
        for (program.effects, contracts) |effect, *encoded| if (effect.external) {
            encoded.* = .{
                .payload = try encodeContract(allocator, a, program.schemas, effect.payload),
                .resume_value = try encodeContract(allocator, a, program.schemas, effect.result),
            };
        };
        const core = try allocator.create(Storage);
        core.* = .{
            .allocator = allocator,
            .admitted = decoded,
            .arena = arena,
            .contracts = contracts,
            .layouts = layouts,
        };
        return .{ .core = @ptrCast(core), .tenure = .issue() };
    }

    pub fn clone(self: *const Prepared) Error!Prepared {
        const core = try live(self);
        try retain(core);
        return .{ .core = core, .tenure = .issue() };
    }
    pub fn deinit(self: *Prepared) void {
        const owner = tenure.released(self) orelse return;
        const core = owner.core orelse return;
        owner.core = null;
        release(core);
    }
    pub fn admitted(self: *const Prepared) Error!*const data.program_image.Admitted {
        return (try live(self)).admitted();
    }
    pub fn contract(self: *const Prepared, effect: u64) Error!Contract {
        const contracts = storage(try live(self)).contracts;
        if (effect >= contracts.len) return error.InvalidState;
        return contracts[@intCast(effect)] orelse error.InvalidState;
    }
    pub fn storageBytes(self: *const Prepared) Error!usize {
        const owner = storage(try live(self));
        return @sizeOf(Storage) + owner.arena.queryCapacity() +
            owner.admitted.storageBytes() + owner.layouts.storageBytes();
    }
};

fn encodeContract(
    scratch: std.mem.Allocator,
    retained: std.mem.Allocator,
    schemas: []const data.program.Schema,
    root: u64,
) Error![]const u8 {
    // Canonicalization owns temporary graphs. Allocating those through the
    // retained arena would keep their slabs after the encoder frees them.
    const bytes = try data.schema.encodeOwned(scratch, schemas, root);
    defer scratch.free(bytes);
    return retained.dupe(u8, bytes);
}
