const std = @import("std");
const builtin = @import("builtin");
const artifact = @import("artifact.zig");
const compiler = @import("compiler.zig");
const construction = @import("construction.zig");
const compact = @import("compact_source.zig");
const Allocator = std.mem.Allocator;
const Digest = artifact.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Counter = std.atomic.Value(u64);
const Bytes = std.atomic.Value(usize);
const Policy = construction.ValidationPolicy;
const assert = std.debug.assert;

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    evictions: u64,
    contended: u64,
    retained_bytes: u64,
};

pub fn checker() Digest {
    var hash = Sha256.init(.{});
    field(&hash, "kosmos.root-export-checker/1");
    hash.update(&@import("source_identity.zig").digest());
    field(&hash, builtin.zig_version_string);
    return hash.finalResult();
}

pub fn bindPolicy(hash: *Sha256, policy: Policy) void {
    inline for (@typeInfo(Policy).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "exports") or std.mem.eql(u8, name, "lineages"))
            continue;
        field(hash, name);
        bind(hash, @field(policy, name));
    }
}

fn bind(hash: *Sha256, value: anytype) void {
    switch (@TypeOf(value)) {
        u64 => word(hash, value),
        []const Digest => {
            word(hash, value.len);
            for (value) |digest| hash.update(&digest);
        },
        ?[]const u8 => if (value) |bytes| {
            hash.update(&.{1});
            field(hash, bytes);
        } else hash.update(&.{0}),
        else => @compileError("unbound validation policy type " ++ @typeName(@TypeOf(value))),
    }
}

fn word(hash: *Sha256, value: u64) void {
    hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, value)));
}

fn field(hash: *Sha256, bytes: []const u8) void {
    word(hash, bytes.len);
    hash.update(bytes);
}

pub fn key(checked_by: Digest, identity: Digest, policy: Policy) Digest {
    return keyed("kosmos.root-export/1", checked_by, identity, policy);
}

pub fn keyed(domain: []const u8, checked_by: Digest, identity: Digest, policy: Policy) Digest {
    var hash = Sha256.init(.{});
    field(&hash, domain);
    hash.update(&checked_by);
    hash.update(&identity);
    bindPolicy(&hash, policy);
    return hash.finalResult();
}

const Entry = struct {
    allocator: Allocator,
    retained: *Bytes,
    key: Digest,
    references: std.atomic.Value(usize) = .init(1),
    root: compiler.CheckedRoot,
    block: compact.Block,

    fn create(
        allocator: Allocator,
        retained: *Bytes,
        wanted: Digest,
        root: compiler.CheckedRoot,
    ) Allocator.Error!*Entry {
        const entry = try allocator.create(Entry);
        errdefer allocator.destroy(entry);
        const size = try compact.measure(allocator, root.value);
        const block = try allocator.alignedAlloc(u8, compact.alignment, size);
        errdefer allocator.free(block);
        var kept = root;
        kept.value = try compact.copy(allocator, root.value, block);
        entry.* = .{
            .allocator = allocator,
            .retained = retained,
            .key = wanted,
            .root = kept,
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
    entry: ?*Entry,
    owned: ?compiler.ExportedSource,
    view: compiler.CheckedRoot,

    pub fn root(self: *const Lease) *const compiler.CheckedRoot {
        return &self.view;
    }

    pub fn shared(self: *const Lease) bool {
        return self.entry != null;
    }

    pub fn release(self: *Lease) void {
        if (self.entry) |entry| entry.release();
        if (self.owned) |*owned| owned.deinit();
        self.* = undefined;
    }
};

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

pub const Lookup = enum { deciding, probing };

pub const Exports = struct {
    allocator: Allocator,
    checker: Digest,
    lock: Lock = .{},
    entries: [capacity]?*Entry = @splat(null),
    next: usize = 0,
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    evictions: Counter = .init(0),
    contended: Counter = .init(0),
    retained: Bytes = .init(0),

    pub const capacity = 4;

    pub fn init(allocator: Allocator) Exports {
        return .{ .allocator = allocator, .checker = checker() };
    }

    pub fn deinit(self: *Exports) void {
        for (&self.entries) |*held| {
            const entry = held.* orelse continue;
            held.* = null;
            entry.release();
        }
        self.* = undefined;
    }

    pub fn statistics(self: *const Exports) Statistics {
        return .{
            .hits = self.hits.load(.monotonic),
            .misses = self.misses.load(.monotonic),
            .evictions = self.evictions.load(.monotonic),
            .contended = self.contended.load(.monotonic),
            .retained_bytes = self.retained.load(.monotonic),
        };
    }

    fn slot(self: *const Exports, wanted: Digest) ?usize {
        for (self.entries, 0..) |candidate, index| {
            const entry = candidate orelse continue;
            if (std.mem.eql(u8, &entry.key, &wanted)) return index;
        }
        return null;
    }

    fn find(self: *Exports, wanted: Digest, lookup: Lookup) ?*Entry {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        const index = self.slot(wanted) orelse {
            if (lookup == .deciding) _ = self.misses.fetchAdd(1, .monotonic);
            return null;
        };
        const entry = self.entries[index].?;
        entry.retain();
        _ = self.hits.fetchAdd(1, .monotonic);
        return entry;
    }

    fn holds(self: *Exports, wanted: Digest) bool {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        return self.slot(wanted) != null;
    }

    fn insert(self: *Exports, entry: *Entry) ?*Entry {
        self.lock.acquire(&self.contended);
        defer self.lock.release();
        if (self.slot(entry.key) != null) return entry;
        const evicted = self.entries[self.next];
        self.entries[self.next] = entry;
        self.next = (self.next + 1) % capacity;
        if (evicted != null) _ = self.evictions.fetchAdd(1, .monotonic);
        return evicted;
    }

    fn keep(self: *Exports, wanted: Digest, root: compiler.CheckedRoot) void {
        if (self.holds(wanted)) return;
        const entry = Entry.create(self.allocator, &self.retained, wanted, root) catch return;
        if (self.insert(entry)) |dropped| dropped.release();
    }
};

fn borrowed(entry: *Entry) Lease {
    return .{ .entry = entry, .owned = null, .view = entry.root };
}

pub fn lease(scratch: Allocator, root: *const artifact.Admitted, policy: Policy) !Lease {
    if (policy.exports) |exports| {
        if (exports.find(key(exports.checker, root.identity, policy), .deciding)) |entry|
            return borrowed(entry);
    }
    const owned = try compiler.exportRoot(scratch, root, policy);
    return .{ .entry = null, .owned = owned, .view = owned.checked() };
}

pub fn carried(policy: Policy, identity: Digest, bytes: []const u8, lookup: Lookup) ?Lease {
    const exports = policy.exports orelse return null;
    if (!std.mem.eql(u8, &artifact.digest(bytes), &identity)) return null;
    const entry = exports.find(key(exports.checker, identity, policy), lookup) orelse return null;
    return borrowed(entry);
}

pub fn holds(root: *const artifact.Admitted, policy: Policy) bool {
    const exports = policy.exports orelse return false;
    const wanted = key(exports.checker, root.identity, policy);
    const entry = exports.find(wanted, .deciding) orelse return false;
    entry.release();
    return true;
}

pub fn retain(policy: Policy, identity: Digest, exported: *const compiler.ExportedSource) void {
    const exports = policy.exports orelse return;
    exports.keep(key(exports.checker, identity, policy), exported.checked());
}

pub fn copied(
    a: Allocator,
    root: *const artifact.Admitted,
    policy: Policy,
) Allocator.Error!?compiler.SourceBundle {
    const exports = policy.exports orelse return null;
    const wanted = key(exports.checker, root.identity, policy);
    const entry = exports.find(wanted, .deciding) orelse return null;
    defer entry.release();
    return try compact.owning(a, entry.root.value);
}

pub const copy = compact.owning;
