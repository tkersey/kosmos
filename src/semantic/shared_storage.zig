// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const compact = @import("compact_source.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Digest = [32]u8;
const Counter = std.atomic.Value(u64);
const Bytes = std.atomic.Value(usize);

pub const Kind = enum { exports, lineages };

fn Value(comptime kind: Kind) type {
    return switch (kind) {
        .exports => @import("compiler.zig").CheckedRoot,
        .lineages => @import("construction.zig").Lineage,
    };
}

pub const Lock = struct {
    state: std.atomic.Mutex = .unlocked,

    pub fn acquire(self: *Lock, contended: *Counter) void {
        if (self.state.tryLock()) return;
        _ = contended.fetchAdd(1, .monotonic);
        while (!self.state.tryLock()) std.atomic.spinLoopHint(); // tiger: event-loop
    }

    pub fn release(self: *Lock) void {
        self.state.unlock();
    }
};

pub const Block = struct {
    owner: *Storage,
    key: Digest,
    kind: Kind,
    references: std.atomic.Value(usize) = .init(1),
    used: u64 = 0,
    bytes: usize,

    fn start(comptime kind: Kind) usize {
        comptime assert(@alignOf(Value(kind)) <= compact.alignment.toByteUnits());
        return comptime std.mem.alignForward(usize, @sizeOf(Block), @alignOf(Value(kind)));
    }

    pub fn overhead(comptime kind: Kind) usize {
        return comptime std.mem.alignForward(
            usize,
            start(kind) + @sizeOf(Value(kind)),
            compact.alignment.toByteUnits(),
        );
    }

    fn buffer(self: *Block) compact.Block {
        const base: [*]align(compact.alignment.toByteUnits()) u8 = @ptrCast(@alignCast(self));
        return base[0..self.bytes];
    }

    pub fn value(self: *Block, comptime kind: Kind) *Value(kind) {
        assert(self.kind == kind);
        return @ptrCast(@alignCast(self.buffer().ptr + start(kind)));
    }

    pub fn payload(self: *Block, comptime kind: Kind) compact.Block {
        assert(self.kind == kind);
        return @alignCast(self.buffer()[overhead(kind)..]);
    }

    pub fn release(self: *Block) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        assert(prior != 0);
        if (prior != 1) return;
        const owner = self.owner;
        const bytes = self.bytes;
        const counters = owner.counters(self.kind);
        owner.allocator.free(self.buffer());
        _ = counters.retained.fetchSub(bytes, .monotonic);
        _ = owner.charged.fetchSub(bytes, .release);
    }
};

const Counts = struct {
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    records: Counter = .init(0),
    evictions: Counter = .init(0),
    refusals: Counter = .init(0),
    contended: Counter = .init(0),
    retained: Bytes = .init(0),
    indexed: Bytes = .init(0),
};

pub const Storage = struct {
    allocator: Allocator,
    bytes_max: usize,
    charged: Bytes = .init(0),
    lock: Lock = .{},
    clock: u64 = 0,
    entries: [export_slots + lineage_slots]?*Block = @splat(null),
    counts: [2]Counts = @splat(.{}),

    pub const bytes_default = 64 * 1024 * 1024;
    pub const export_slots = 4;
    pub const lineage_slots = 16;

    pub fn counters(self: *Storage, kind: Kind) *Counts {
        return &self.counts[@backingInt(kind)];
    }

    fn slots(self: *Storage, kind: Kind) []?*Block {
        return switch (kind) {
            .exports => self.entries[0..export_slots],
            .lineages => self.entries[export_slots..],
        };
    }

    fn get(self: *Storage, kind: Kind, key: Digest) ?*Block {
        for (self.slots(kind)) |candidate| {
            const block = candidate orelse continue;
            if (std.mem.eql(u8, &block.key, &key)) return block;
        }
        return null;
    }

    pub fn find(self: *Storage, kind: Kind, key: Digest, deciding: bool) ?*Block {
        const counts = self.counters(kind);
        self.lock.acquire(&counts.contended);
        defer self.lock.release();
        const block = self.get(kind, key) orelse {
            if (deciding) _ = counts.misses.fetchAdd(1, .monotonic);
            return null;
        };
        const prior = block.references.fetchAdd(1, .monotonic);
        assert(prior != 0 and prior < std.math.maxInt(usize));
        self.touch(block);
        _ = counts.hits.fetchAdd(1, .monotonic);
        return block;
    }

    fn touch(self: *Storage, block: *Block) void {
        self.clock += 1;
        block.used = self.clock;
    }

    pub fn holds(self: *Storage, kind: Kind, key: Digest) bool {
        self.lock.acquire(&self.counters(kind).contended);
        defer self.lock.release();
        return self.get(kind, key) != null;
    }

    fn remove(self: *Storage, slot: *?*Block) void {
        const block = slot.*.?;
        slot.* = null;
        const counts = self.counters(block.kind);
        _ = counts.indexed.fetchSub(block.bytes, .monotonic);
        _ = counts.evictions.fetchAdd(1, .monotonic);
        block.release();
    }

    pub fn clear(self: *Storage) void {
        self.lock.acquire(&self.counters(.exports).contended);
        defer self.lock.release();
        for (&self.entries) |*slot| if (slot.* != null) self.remove(slot);
    }

    fn oldestIdle(entries: []?*Block) ?*?*Block {
        var oldest: ?*?*Block = null;
        for (entries) |*slot| {
            const block = slot.* orelse continue;
            if (block.references.load(.acquire) != 1) continue;
            if (oldest == null or block.used < oldest.?.*.?.used) oldest = slot;
        }
        return oldest;
    }

    pub fn refuse(self: *Storage, kind: Kind) void {
        _ = self.counters(kind).refusals.fetchAdd(1, .monotonic);
    }

    fn canReclaim(self: *Storage, needed: usize) bool {
        var idle: usize = 0;
        for (self.entries) |candidate| {
            const block = candidate orelse continue;
            if (block.references.load(.acquire) == 1) idle += block.bytes;
            if (idle >= needed) return true;
        }
        return false;
    }

    fn charge(self: *Storage, bytes: usize) bool {
        if (bytes > self.bytes_max) return false;
        const available_max = self.bytes_max - bytes;
        const deficit = self.charged.load(.acquire) -| available_max;
        if (deficit != 0 and !self.canReclaim(deficit)) return false;
        for (0..self.entries.len + 1) |_| {
            if (self.charged.load(.acquire) <= available_max) {
                _ = self.charged.fetchAdd(bytes, .monotonic);
                return true;
            }
            self.remove(oldestIdle(&self.entries) orelse break);
        }
        return false;
    }

    fn reserve(self: *Storage, kind: Kind, key: Digest, bytes: usize) bool {
        self.lock.acquire(&self.counters(kind).contended);
        defer self.lock.release();
        if (self.get(kind, key) != null) return false;
        if (self.charge(bytes)) return true;
        self.refuse(kind);
        return false;
    }

    fn reserveWork(self: *Storage, kind: Kind, bytes: usize) bool {
        self.lock.acquire(&self.counters(kind).contended);
        defer self.lock.release();
        return self.charge(bytes);
    }

    pub fn work(self: *Storage, comptime kind: Kind) Allocator {
        return .{ .ptr = self, .vtable = &Workspace(kind).vtable };
    }

    pub fn allocate(self: *Storage, comptime kind: Kind, key: Digest, size: usize) ?*Block {
        const bytes = std.math.add(usize, Block.overhead(kind), size) catch {
            self.refuse(kind);
            return null;
        };
        if (!self.reserve(kind, key, bytes)) return null;
        const buffer = self.allocator.alignedAlloc(u8, compact.alignment, bytes) catch {
            _ = self.charged.fetchSub(bytes, .release);
            self.refuse(kind);
            return null;
        };
        const block: *Block = @ptrCast(buffer.ptr);
        block.* = .{ .owner = self, .kind = kind, .key = key, .bytes = bytes };
        _ = self.counters(kind).retained.fetchAdd(bytes, .monotonic);
        return block;
    }

    fn vacancy(self: *Storage, kind: Kind) ?*?*Block {
        const entries = self.slots(kind);
        for (entries) |*slot| if (slot.* == null) return slot;
        const victim = oldestIdle(entries) orelse return null;
        self.remove(victim);
        return victim;
    }

    pub fn publish(self: *Storage, block: *Block) void {
        const counts = self.counters(block.kind);
        self.lock.acquire(&counts.contended);
        defer self.lock.release();
        if (self.get(block.kind, block.key) != null) return block.release();
        const slot = self.vacancy(block.kind) orelse {
            self.refuse(block.kind);
            return block.release();
        };
        slot.* = block;
        self.touch(block);
        _ = counts.indexed.fetchAdd(block.bytes, .monotonic);
        _ = counts.records.fetchAdd(1, .monotonic);
    }
};

fn Workspace(comptime kind: Kind) type {
    return struct {
        const vtable: Allocator.VTable = .{
            .alloc = allocate,
            .free = free,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
        };

        fn allocate(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const storage: *Storage = @ptrCast(@alignCast(ctx));
            if (!storage.reserveWork(kind, len)) return null;
            return storage.allocator.rawAlloc(len, alignment, ra) orelse {
                _ = storage.charged.fetchSub(len, .release);
                return null;
            };
        }

        fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const storage: *Storage = @ptrCast(@alignCast(ctx));
            storage.allocator.rawFree(bytes, alignment, ra);
            _ = storage.charged.fetchSub(bytes.len, .release);
        }
    };
}
