// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");

pub const Misuse = enum { released, stale };

pub const Tenure = if (builtin.is_test) Tracked else Untracked;
pub const Identity = if (builtin.is_test) struct { ledger: u64, serial: usize } else struct {};

comptime {
    if (!builtin.is_test) std.debug.assert(@sizeOf(Tenure) == 0 and @sizeOf(Identity) == 0);
}

pub const Ledger = struct {
    epochs: []u64,
    identity: u64,
    quarantine: ?*Quarantine = null,
    issued: usize = 0,
    misuse: ?Misuse = null,
    exhausted: bool = false,

    const released = std.math.maxInt(u64);

    pub fn init(epochs: []u64) Ledger {
        ledgers += 1;
        return .{ .epochs = epochs, .identity = ledgers };
    }

    pub fn install(self: *Ledger, quarantine: *Quarantine) void {
        std.debug.assert(installed == null);
        self.quarantine = quarantine;
        installed = self;
    }

    pub fn uninstall(self: *Ledger) void {
        std.debug.assert(installed == self);
        installed = null;
        self.quarantine = null;
    }

    fn refuse(self: *Ledger, misuse: Misuse) bool {
        if (self.misuse == null) self.misuse = misuse;
        return false;
    }
};

pub const Quarantine = struct {
    backing: std.mem.Allocator,
    live: std.AutoArrayHashMapUnmanaged(usize, Live) = .empty,
    quarantined: std.ArrayList(Block) = .empty,
    seals: std.AutoArrayHashMapUnmanaged(usize, Kind) = .empty,
    allocated: usize = 0,
    newest: usize = 0,
    invalid_releases: usize = 0,

    const poison: u8 = 0xaa;
    const Kind = *const u8;
    const Live = struct { len: usize, alignment: std.mem.Alignment };
    const Block = struct { address: usize, live: Live };
    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    };

    pub fn allocator(self: *Quarantine) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn sealable(
        self: *const Quarantine,
        comptime Storage: type,
        storage: *const Storage,
        serial: usize,
    ) bool {
        const address = @intFromPtr(storage);
        const allocation = self.live.get(address) orelse return false;
        return self.allocated == serial + 1 and self.newest == address and
            allocation.len == @sizeOf(Storage) and
            allocation.alignment == std.mem.Alignment.of(Storage) and
            !self.seals.contains(address);
    }

    fn freed(self: *const Quarantine, address: usize) bool {
        return !self.live.contains(address);
    }

    fn kind(comptime Handle: type) Kind {
        return &struct {
            const sealed = Handle;
            var mark: u8 = 0;
        }.mark;
    }

    fn sealedAs(self: *const Quarantine, comptime Handle: type, handle: *const Handle) bool {
        const recorded = self.seals.get(@intFromPtr(handle)) orelse return false;
        return recorded == kind(Handle);
    }

    fn markSealed(
        self: *Quarantine,
        comptime Handle: type,
        storage: *const Handle.Storage,
        serial: usize,
    ) void {
        std.debug.assert(self.sealable(Handle.Storage, storage, serial));
        self.seals.putAssumeCapacity(@intFromPtr(storage), kind(Handle));
    }

    fn of(context: *anyopaque) *Quarantine {
        return @ptrCast(@alignCast(context));
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self = of(context);
        self.live.ensureUnusedCapacity(self.backing, 1) catch return null;
        self.quarantined.ensureUnusedCapacity(self.backing, self.live.count() + 1) catch
            return null;
        self.seals.ensureUnusedCapacity(self.backing, self.live.count() + 1) catch return null;
        const result = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        self.live.putAssumeCapacity(@intFromPtr(result), .{ .len = len, .alignment = alignment });
        self.allocated += 1;
        self.newest = @intFromPtr(result);
        return result;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        len: usize,
        ret: usize,
    ) bool {
        const self = of(context);
        const entry = self.live.getPtr(@intFromPtr(memory.ptr)) orelse {
            self.invalid_releases += 1;
            return false;
        };
        if (!self.backing.rawResize(memory, alignment, len, ret)) return false;
        entry.len = len;
        return true;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
        const self = of(context);
        const removed = self.live.fetchSwapRemove(@intFromPtr(memory.ptr)) orelse {
            self.invalid_releases += 1;
            return;
        };
        if (removed.value.len != memory.len or removed.value.alignment != alignment)
            self.invalid_releases += 1;
        @memset(memory.ptr[0..removed.value.len], poison);
        self.quarantined.appendAssumeCapacity(.{ .address = removed.key, .live = removed.value });
    }

    pub fn deinit(self: *Quarantine) void {
        if (installed) |ledger| std.debug.assert(ledger.quarantine != @as(?*Quarantine, self));
        for (self.quarantined.items) |block| {
            const memory: [*]u8 = @ptrFromInt(block.address);
            self.backing.rawFree(memory[0..block.live.len], block.live.alignment, 0);
        }
        var entries = self.live.iterator();
        while (entries.next()) |entry| {
            const memory: [*]u8 = @ptrFromInt(entry.key_ptr.*);
            self.backing.rawFree(memory[0..entry.value_ptr.len], entry.value_ptr.alignment, 0);
        }
        self.seals.deinit(self.backing);
        self.quarantined.deinit(self.backing);
        self.live.deinit(self.backing);
        self.* = undefined;
    }
};

threadlocal var installed: ?*Ledger = null;
threadlocal var ledgers: u64 = 0;

const Tracked = struct {
    ledger: u64,
    serial: usize,
    epoch: u64,

    const untracked: Tracked = .{ .ledger = 0, .serial = 0, .epoch = 0 };

    pub fn issue() Tracked {
        const ledger = installed orelse return untracked;
        if (ledger.issued == ledger.epochs.len) {
            ledger.exhausted = true;
            return untracked;
        }
        const serial = ledger.issued;
        ledger.epochs[serial] = 0;
        ledger.issued += 1;
        return .{ .ledger = ledger.identity, .serial = serial, .epoch = 0 };
    }

    fn recorded(self: Tracked) ?*Ledger {
        const ledger = installed orelse return null;
        return if (std.meta.eql(self, untracked)) null else ledger;
    }

    pub fn current(self: Tracked) bool {
        const ledger = self.recorded() orelse return true;
        if (self.ledger != ledger.identity or self.serial >= ledger.issued)
            return ledger.refuse(.released);
        const epoch = ledger.epochs[self.serial];
        if (epoch == Ledger.released) return ledger.refuse(.released);
        if (epoch != self.epoch) return ledger.refuse(.stale);
        return true;
    }

    pub fn identity(self: Tracked) Identity {
        return .{ .ledger = self.ledger, .serial = self.serial };
    }

    pub fn bears(self: Tracked, issued: Identity) bool {
        const ledger = installed orelse return true;
        if (!std.meta.eql(self.identity(), issued)) return ledger.refuse(.released);
        return self.current();
    }

    pub fn advance(self: *Tracked) bool {
        if (!self.current()) return false;
        const ledger = self.recorded() orelse return true;
        self.epoch += 1;
        ledger.epochs[self.serial] = self.epoch;
        return true;
    }

    pub fn release(self: *Tracked) bool {
        if (!self.current()) return false;
        const ledger = self.recorded() orelse return true;
        ledger.epochs[self.serial] = Ledger.released;
        return true;
    }
};

pub fn held(owner: anytype) ?@TypeOf(owner) {
    return if (owner.tenure.current()) owner else null;
}

pub fn released(owner: anytype) ?@TypeOf(owner) {
    return if (owner.tenure.release()) owner else null;
}

pub fn settled(transaction: anytype) ?@TypeOf(transaction) {
    const live = held(transaction) orelse return null;
    if (!live.issuer.tenure.bears(live.issuer_identity)) return null;
    if (!live.tenure.release()) return null;
    return if (live.issuer.tenure.advance()) live else null;
}

pub fn Fields(comptime Handle: type) type {
    const storage = @typeInfo(Handle.Storage).@"struct";
    const count = storage.field_names.len - 2;
    var names: [count][]const u8 = undefined;
    var types: [count]type = undefined;
    var attributes: [count]std.builtin.Type.Struct.FieldAttributes = undefined;
    var index: usize = 0;
    for (storage.field_names, storage.field_types, storage.field_attrs) |name, Field, attribute| {
        if (std.mem.eql(u8, name, "allocator") or std.mem.eql(u8, name, "tenure")) continue;
        names[index] = name;
        types[index] = Field;
        attributes[index] = attribute;
        index += 1;
    }
    std.debug.assert(index == count);
    return @Struct(.auto, null, &names, &types, &attributes);
}

pub fn create(
    comptime Handle: type,
    allocator: std.mem.Allocator,
    fields: Fields(Handle),
) std.mem.Allocator.Error!*Handle {
    const quarantine = guard();
    const serial = if (quarantine) |guarded| guarded.allocated else 0;
    const storage = try allocator.create(Handle.Storage);
    inline for (@typeInfo(Fields(Handle)).@"struct".field_names) |name|
        @field(storage, name) = @field(fields, name);
    storage.allocator = allocator;
    storage.tenure = .issue();
    if (quarantine) |guarded| guarded.markSealed(Handle, storage, serial);
    return @ptrCast(storage);
}

pub fn destroy(comptime Handle: type, storage: *Handle.Storage) void {
    const address = @intFromPtr(storage);
    const allocator = storage.allocator;
    allocator.destroy(storage);
    if (guard()) |quarantine| std.debug.assert(quarantine.freed(address));
}

inline fn guard() ?*Quarantine {
    if (builtin.is_test) if (installed) |ledger| return ledger.quarantine.?;
    return null;
}

pub fn unseal(comptime Handle: type, handle: *const Handle) ?*Handle.Storage {
    if (builtin.is_test) if (installed) |ledger| {
        const quarantine = ledger.quarantine.?;
        std.debug.assert(quarantine.sealedAs(Handle, handle));
        if (quarantine.freed(@intFromPtr(handle))) {
            _ = ledger.refuse(.released);
            return null;
        }
    };
    return @ptrCast(@alignCast(@constCast(handle)));
}

pub fn retire(owner: anytype) void {
    const retired = owner.tenure;
    owner.* = undefined;
    owner.tenure = retired;
}

const Untracked = struct {
    pub fn issue() Untracked {
        return .{};
    }

    pub inline fn identity(_: Untracked) Identity {
        return .{};
    }

    pub inline fn bears(_: Untracked, _: Identity) bool {
        return true;
    }

    pub inline fn current(_: Untracked) bool {
        return true;
    }

    pub inline fn advance(_: *Untracked) bool {
        return true;
    }

    pub inline fn release(_: *Untracked) bool {
        return true;
    }
};

test "a ledger refuses a released or stale session copy before it is touched" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [4]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    var live = Tracked.issue();
    const stale = live;
    try std.testing.expect(live.advance());
    var copy = stale;
    try std.testing.expect(!copy.release());
    try std.testing.expectEqual(Misuse.stale, ledger.misuse.?);
    ledger.misuse = null;
    var moved = live;
    try std.testing.expect(moved.release());
    try std.testing.expect(!live.advance());
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    var other = Tracked.issue();
    try std.testing.expect(other.advance());
    try std.testing.expect(other.release());
    _ = Tracked.issue();
    _ = Tracked.issue();
    try std.testing.expect(!ledger.exhausted);
    try std.testing.expectEqual(Tracked.untracked, Tracked.issue());
    try std.testing.expect(ledger.exhausted);
}

test "an installed ledger refuses every tenure it does not record as live" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [2]u64 = undefined;
    var earlier_epochs: [1]u64 = undefined;
    var earlier: Ledger = .init(&earlier_epochs);
    earlier.install(&quarantine);
    const foreign = Tracked.issue();
    earlier.uninstall();
    var ledger: Ledger = .init(&epochs);
    const before = Tracked.issue();
    ledger.install(&quarantine);
    defer ledger.uninstall();
    const Owner = struct { tenure: Tracked };
    const poisoned: Tracked = .{
        .ledger = 0xaaaa_aaaa_aaaa_aaaa,
        .serial = 0xaaaa_aaaa_aaaa_aaaa,
        .epoch = 0xaaaa_aaaa_aaaa_aaaa,
    };
    const unissued: Tracked = .{ .ledger = ledger.identity, .serial = 1, .epoch = 0 };
    for ([_]Tracked{ foreign, poisoned, unissued }) |refused| {
        ledger.misuse = null;
        var owner: Owner = .{ .tenure = refused };
        try std.testing.expectEqual(null, held(&owner));
        try std.testing.expectEqual(null, released(&owner));
        try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    }
    ledger.misuse = null;
    var predating: Owner = .{ .tenure = before };
    try std.testing.expectEqual(&predating, held(&predating).?);
    var live: Owner = .{ .tenure = Tracked.issue() };
    try std.testing.expectEqual(0, live.tenure.serial);
    try std.testing.expect(predating.tenure.advance());
    try std.testing.expect(predating.tenure.release());
    try std.testing.expectEqual(&live, held(&live).?);
    try std.testing.expectEqual(null, ledger.misuse);
    var copy = live;
    try std.testing.expectEqual(&copy, released(&copy).?);
    try std.testing.expectEqual(null, held(&live));
    try std.testing.expectEqual(null, released(&live));
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
}

test "a ledger refuses an issuer that no longer bears the identity a settle recorded" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [2]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    var first = Tracked.issue();
    const recorded = first.identity();
    try std.testing.expect(first.bears(recorded));
    try std.testing.expect(first.release());
    const second = Tracked.issue();
    try std.testing.expect(!second.bears(recorded));
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    ledger.misuse = null;
    try std.testing.expect(!first.bears(recorded));
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    ledger.misuse = null;
    try std.testing.expect(second.bears(second.identity()));
    try std.testing.expectEqual(null, ledger.misuse);
}

const Pool = struct {
    backing: std.mem.Allocator,
    kept: ?[*]u8 = null,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    };

    fn allocator(self: *Pool) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Pool = @ptrCast(@alignCast(context));
        const fresh = self.backing.rawAlloc(len, alignment, ret) orelse return null;
        const kept = self.kept orelse return fresh;
        self.kept = fresh;
        return kept;
    }

    fn free(context: *anyopaque, memory: []u8, _: std.mem.Alignment, _: usize) void {
        const self: *Pool = @ptrCast(@alignCast(context));
        self.kept = memory.ptr;
    }
};

test "a quarantined sealed storage is never reused, so a stale release is refused" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [2]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    const Handle = opaque {
        pub const Storage = struct { allocator: std.mem.Allocator, tenure: Tracked };
    };
    const allocator = quarantine.allocator();
    const handle = try create(Handle, allocator, .{});
    const first = unseal(Handle, handle).?;
    destroy(Handle, released(first).?);
    const second = unseal(Handle, try create(Handle, allocator, .{})).?;
    try std.testing.expect(second != first);
    try std.testing.expect(unseal(Handle, handle) == null);
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    destroy(Handle, released(second).?);
    try std.testing.expectEqual(0, quarantine.invalid_releases);
}

const Recycler = struct {
    backing: std.mem.Allocator,
    kept: ?[]u8 = null,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    };

    fn allocator(self: *Recycler) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Recycler = @ptrCast(@alignCast(context));
        const kept = self.kept orelse return self.backing.rawAlloc(len, alignment, ret);
        std.debug.assert(kept.len == len);
        self.kept = null;
        return kept.ptr;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Recycler = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret);
        self.kept = memory;
    }
};

test "unseal refuses a released handle before reading the holder its memory was given to" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [2]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    const Handle = opaque {
        pub const Storage = struct { value: u64, allocator: std.mem.Allocator, tenure: Tracked };
    };
    const Words = [@sizeOf(Handle.Storage) / @sizeOf(u64)]u64;
    var recycler: Recycler = .{ .backing = quarantine.allocator() };
    const handle = try create(Handle, recycler.allocator(), .{ .value = 7 });
    destroy(Handle, released(unseal(Handle, handle).?).?);
    try std.testing.expectEqual(null, ledger.misuse);
    const holder = try recycler.allocator().create(Words);
    try std.testing.expectEqual(@intFromPtr(handle), @intFromPtr(holder));
    holder.* = @splat(0);
    const zeroed: *Handle.Storage = @ptrCast(holder);
    try std.testing.expectEqual(zeroed, held(zeroed).?);
    try std.testing.expect(quarantine.sealedAs(Handle, handle));
    try std.testing.expect(unseal(Handle, handle) == null);
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    ledger.misuse = null;
    try std.testing.expect(unseal(Handle, handle) == null);
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    try std.testing.expectEqual(0, quarantine.invalid_releases);
}

test "tenure.create seals only the exact block the quarantine allocates in the call, once" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [2]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    const Handle = opaque {
        pub const Storage = struct { allocator: std.mem.Allocator, tenure: Tracked };
    };
    const Storage = Handle.Storage;
    const Outer = struct { storage: Storage, extra: [64]u8 };
    const size = @sizeOf(Storage);
    const allocator = quarantine.allocator();
    var outside: Storage = .{ .allocator = allocator, .tenure = .issue() };
    try std.testing.expect(!quarantine.sealable(Storage, &outside, quarantine.allocated));
    var serial = quarantine.allocated;
    const storage = try allocator.create(Storage);
    defer allocator.destroy(storage);
    try std.testing.expect(quarantine.sealable(Storage, storage, serial));
    serial = quarantine.allocated;
    const longer = try allocator.alignedAlloc(u8, .of(Storage), size + 1);
    defer allocator.free(longer);
    try std.testing.expect(!quarantine.sealable(Storage, @ptrCast(longer.ptr), serial));
    serial = quarantine.allocated;
    const wider = try allocator.alignedAlloc(u8, .@"64", size);
    defer allocator.free(wider);
    try std.testing.expect(!quarantine.sealable(Storage, @ptrCast(wider.ptr), serial));
    serial = quarantine.allocated;
    const outer = try allocator.create(Outer);
    defer allocator.destroy(outer);
    try std.testing.expect(!quarantine.sealable(Storage, &outer.storage, serial));
    const bytes = try allocator.alignedAlloc(u8, .of(Storage), size);
    defer allocator.free(bytes);
    var fixed: std.heap.FixedBufferAllocator = .init(bytes);
    serial = quarantine.allocated;
    const buffered = try fixed.allocator().create(Storage);
    try std.testing.expectEqual(@intFromPtr(bytes.ptr), @intFromPtr(buffered));
    try std.testing.expect(!quarantine.sealable(Storage, buffered, serial));
    var pool: Pool = .{ .backing = allocator };
    const held_bytes = try pool.allocator().alignedAlloc(u8, .of(Storage), size);
    pool.allocator().free(held_bytes);
    serial = quarantine.allocated;
    const recycled = try pool.allocator().create(Storage);
    try std.testing.expectEqual(@intFromPtr(held_bytes.ptr), @intFromPtr(recycled));
    try std.testing.expect(!quarantine.sealable(Storage, recycled, serial));
    serial = quarantine.allocated;
    const earlier = try allocator.create(Storage);
    defer allocator.destroy(earlier);
    const later = try allocator.create(Storage);
    defer allocator.destroy(later);
    try std.testing.expect(!quarantine.sealable(Storage, later, serial));
    const sealed = unseal(Handle, try create(Handle, allocator, .{})).?;
    try std.testing.expect(!quarantine.sealable(Storage, sealed, quarantine.allocated - 1));
    destroy(Handle, released(sealed).?);
    try std.testing.expect(!quarantine.sealable(Storage, sealed, quarantine.allocated - 1));
}

test "create issues a fresh tenure, keeps its allocator, and destroy must reach the quarantine" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [4]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    const Handle = opaque {
        pub const Storage = struct { value: u64, allocator: std.mem.Allocator, tenure: Tracked };
    };
    var failing = std.testing.FailingAllocator.init(quarantine.allocator(), .{});
    const first = unseal(Handle, try create(Handle, failing.allocator(), .{ .value = 1 })).?;
    const second = unseal(Handle, try create(Handle, failing.allocator(), .{ .value = 2 })).?;
    try std.testing.expectEqual(@as(*anyopaque, &failing), first.allocator.ptr);
    try std.testing.expectEqual(0, first.tenure.serial);
    try std.testing.expectEqual(1, second.tenure.serial);
    try std.testing.expectEqual(2, second.value);
    const address = @intFromPtr(first);
    destroy(Handle, released(first).?);
    try std.testing.expect(quarantine.freed(address));
    try std.testing.expectEqual(&second.tenure, &held(second).?.tenure);
    destroy(Handle, released(second).?);
    var pool: Pool = .{ .backing = quarantine.allocator() };
    const pooled = unseal(Handle, try create(Handle, pool.allocator(), .{ .value = 3 })).?;
    pool.allocator().destroy(released(pooled).?);
    try std.testing.expect(!quarantine.freed(@intFromPtr(pooled)));
    try std.testing.expectEqual(null, ledger.misuse);
    try std.testing.expectEqual(0, quarantine.invalid_releases);
}

test "a quarantine counts a release unlike its allocation as invalid" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    const Storage = struct { value: u64 };
    const Outer = struct { storage: Storage, extra: [64]u8 };
    const allocator = quarantine.allocator();
    const exact = try allocator.create(Storage);
    allocator.destroy(exact);
    try std.testing.expectEqual(0, quarantine.invalid_releases);
    const outer = try allocator.create(Outer);
    allocator.destroy(@as(*Storage, @ptrCast(outer)));
    try std.testing.expectEqual(1, quarantine.invalid_releases);
    const wide = try allocator.alignedAlloc(u8, .@"16", 8);
    allocator.free(@as([]u8, wide));
    try std.testing.expectEqual(2, quarantine.invalid_releases);
    allocator.destroy(exact);
    try std.testing.expectEqual(3, quarantine.invalid_releases);
}

test "an installed ledger lets unseal take only a handle that tenure.create made as its type" {
    var quarantine: Quarantine = .{ .backing = std.testing.allocator };
    defer quarantine.deinit();
    var epochs: [4]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install(&quarantine);
    defer ledger.uninstall();
    const Handle = opaque {
        pub const Storage = struct { allocator: std.mem.Allocator, tenure: Tracked };
    };
    const Other = opaque {
        pub const Storage = struct { allocator: std.mem.Allocator, tenure: Tracked };
    };
    const Pun = extern union { storage: *Handle.Storage, handle: *Handle };
    const Cross = extern union { handle: *Handle, other: *Other };
    const allocator = quarantine.allocator();
    const minted = try allocator.create(Handle.Storage);
    minted.* = .{ .allocator = allocator, .tenure = .issue() };
    const punned: *Handle = (Pun{ .storage = minted }).handle;
    const cast: *Handle = @ptrCast(minted);
    try std.testing.expect(!quarantine.sealedAs(Handle, punned));
    try std.testing.expect(!quarantine.sealedAs(Handle, cast));
    var outside: Handle.Storage = .{ .allocator = allocator, .tenure = .issue() };
    try std.testing.expect(!quarantine.sealedAs(Handle, @as(*Handle, @ptrCast(&outside))));
    const handle = try create(Handle, allocator, .{});
    try std.testing.expect(quarantine.sealedAs(Handle, handle));
    try std.testing.expect(!quarantine.sealedAs(Other, (Cross{ .handle = handle }).other));
    const other = try create(Other, allocator, .{});
    try std.testing.expect(quarantine.sealedAs(Other, other));
    try std.testing.expect(!quarantine.sealedAs(Handle, (Cross{ .other = other }).handle));
    destroy(Handle, released(unseal(Handle, handle).?).?);
    destroy(Other, released(unseal(Other, other).?).?);
    try std.testing.expect(quarantine.sealedAs(Handle, handle));
    try std.testing.expect(!quarantine.sealedAs(Other, (Cross{ .handle = handle }).other));
    try std.testing.expect(!quarantine.sealedAs(Handle, (Cross{ .other = other }).handle));
    try std.testing.expect(!quarantine.sealedAs(Handle, punned));
    allocator.destroy(released(minted).?);
    try std.testing.expectEqual(null, ledger.misuse);
}
