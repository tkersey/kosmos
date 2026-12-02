const std = @import("std");
const artifact = @import("artifact.zig");
const construction = @import("construction.zig");
const root_exports = @import("root_exports.zig");
const compact = @import("compact_source.zig");
const Allocator = std.mem.Allocator;
const Digest = artifact.Digest;
const Counter = std.atomic.Value(u64);
const Bytes = std.atomic.Value(usize);
const Lineage = construction.Lineage;
const Policy = construction.ValidationPolicy;
const assert = std.debug.assert;

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    records: u64,
    evictions: u64,
    refusals: u64,
    resumes: u64,
    declines: u64,
    contended: u64,
    retained_bytes: u64,
};

pub fn key(checked_by: Digest, identity: Digest, policy: Policy) Digest {
    return root_exports.keyed("kosmos.checked-lineage/1", checked_by, identity, policy);
}

const Entry = struct {
    allocator: Allocator,
    retained: *Bytes,
    key: Digest,
    references: std.atomic.Value(usize) = .init(1),
    used: u64 = 0,
    state: Lineage,
    block: compact.Block,

    fn create(
        allocator: Allocator,
        retained: *Bytes,
        wanted: Digest,
        state: *const Lineage,
        size: usize,
    ) Allocator.Error!*Entry {
        const entry = try allocator.create(Entry);
        errdefer allocator.destroy(entry);
        const block = try allocator.alignedAlloc(u8, compact.alignment, size);
        errdefer allocator.free(block);
        entry.* = .{
            .allocator = allocator,
            .retained = retained,
            .key = wanted,
            .state = try compact.copyValue(Lineage, allocator, state.*, block),
            .block = block,
        };
        _ = retained.fetchAdd(block.len, .monotonic);
        return entry;
    }

    fn retain(self: *Entry) void {
        const prior = self.references.fetchAdd(1, .monotonic);
        assert(prior != 0 and prior != std.math.maxInt(usize));
    }

    fn release(self: *Entry) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        assert(prior != 0);
        if (prior != 1) return;
        _ = self.retained.fetchSub(self.block.len, .monotonic);
        self.allocator.free(self.block);
        self.allocator.destroy(self);
    }
};

pub const Lease = struct {
    entry: *Entry,

    pub fn state(self: *const Lease) *const Lineage {
        return &self.entry.state;
    }

    pub fn release(self: *Lease) void {
        self.entry.release();
        self.* = undefined;
    }
};

pub const Lineages = struct {
    allocator: Allocator,
    checker: Digest,
    held_bytes_max: usize,
    lock: root_exports.Lock = .{},
    entries: [capacity]?*Entry = @splat(null),
    held_bytes: usize = 0,
    clock: u64 = 0,
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    records: Counter = .init(0),
    evictions: Counter = .init(0),
    refusals: Counter = .init(0),
    resumes: Counter = .init(0),
    declines: Counter = .init(0),
    contended: Counter = .init(0),
    retained: Bytes = .init(0),

    pub const capacity = 16;
    pub const held_bytes_default = 48 * 1024 * 1024;

    pub fn init(allocator: Allocator, held_bytes_max: usize) Lineages {
        return .{
            .allocator = allocator,
            .checker = root_exports.checker(),
            .held_bytes_max = held_bytes_max,
        };
    }

    pub fn deinit(self: *Lineages) void {
        for (&self.entries) |*held| {
            const entry = held.* orelse continue;
            held.* = null;
            entry.release();
        }
        self.* = undefined;
    }

    pub fn statistics(self: *const Lineages) Statistics {
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .records = self.records.load(.monotonic),
            .evictions = self.evictions.load(.monotonic),
            .refusals = self.refusals.load(.monotonic),
            .resumes = self.resumes.load(.monotonic),
            .declines = self.declines.load(.monotonic),
            .contended = self.contended.load(.monotonic),
            .retained_bytes = self.retained.load(.monotonic),
        };
    }

    pub fn find(self: *Lineages, identity: Digest, policy: Policy) ?Lease {
        const wanted = key(self.checker, identity, policy);
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        const index = self.slot(wanted) orelse {
            _ = self.misses.fetchAdd(1, .monotonic);
            return null;
        };
        const entry = self.entries[index].?;
        entry.retain();
        self.clock += 1;
        entry.used = self.clock;
        _ = self.hits.fetchAdd(1, .monotonic);
        return .{ .entry = entry };
    }

    pub fn note(self: *Lineages, resumed: bool) void {
        _ = (if (resumed) &self.resumes else &self.declines).fetchAdd(1, .monotonic);
    }

    pub fn keep(
        self: *Lineages,
        identity: Digest,
        policy: Policy,
        checked: *const construction.Held,
    ) void {
        const state = &checked.state;
        const wanted = key(self.checker, identity, policy);
        if (self.holds(wanted)) return;
        const size = compact.measureValue(Lineage, self.allocator, state.*) catch return;
        if (size > self.held_bytes_max) {
            _ = self.refusals.fetchAdd(1, .monotonic);
            return;
        }
        const entry = Entry.create(self.allocator, &self.retained, wanted, state, size) catch
            return;
        var dropped: [capacity]?*Entry = @splat(null);
        self.insert(entry, &dropped);
        for (dropped) |evicted| if (evicted) |held| held.release();
    }

    fn holds(self: *Lineages, wanted: Digest) bool {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        return self.slot(wanted) != null;
    }

    fn slot(self: *const Lineages, wanted: Digest) ?usize {
        for (self.entries, 0..) |candidate, index| {
            const entry = candidate orelse continue;
            if (std.mem.eql(u8, &entry.key, &wanted)) return index;
        }
        return null;
    }

    fn insert(self: *Lineages, entry: *Entry, dropped: *[capacity]?*Entry) void {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        if (self.slot(entry.key) != null) {
            dropped[0] = entry;
            return;
        }
        for (dropped) |*evicted| {
            if (self.fits(entry)) break;
            evicted.* = self.evict();
        }
        assert(self.fits(entry));
        self.entries[self.vacancy().?] = entry;
        self.held_bytes += entry.block.len;
        self.clock += 1;
        entry.used = self.clock;
        _ = self.records.fetchAdd(1, .monotonic);
    }

    fn fits(self: *const Lineages, entry: *const Entry) bool {
        return self.vacancy() != null and
            self.held_bytes + entry.block.len <= self.held_bytes_max;
    }

    fn vacancy(self: *const Lineages) ?usize {
        for (self.entries, 0..) |entry, index| if (entry == null) return index;
        return null;
    }

    fn evict(self: *Lineages) *Entry {
        var oldest: ?usize = null;
        for (self.entries, 0..) |candidate, index| {
            const entry = candidate orelse continue;
            if (oldest == null or entry.used < self.entries[oldest.?].?.used) oldest = index;
        }
        const index = oldest.?;
        const entry = self.entries[index].?;
        self.entries[index] = null;
        self.held_bytes -= entry.block.len;
        _ = self.evictions.fetchAdd(1, .monotonic);
        return entry;
    }
};
