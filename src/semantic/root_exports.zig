const std = @import("std");
const builtin = @import("builtin");
const artifact = @import("artifact.zig");
const compiler = @import("compiler.zig");
const construction = @import("construction.zig");
const Allocator = std.mem.Allocator;
const Digest = artifact.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Counter = std.atomic.Value(u64);
const Policy = construction.ValidationPolicy;

pub const Statistics = struct { hits: u64, misses: u64, evictions: u64, contended: u64 };

pub fn checker() Digest {
    var hash = Sha256.init(.{});
    field(&hash, "kosmos.root-export-checker/1");
    hash.update(&@import("source_identity.zig").digest());
    field(&hash, builtin.zig_version_string);
    return hash.finalResult();
}

pub fn bindPolicy(hash: *Sha256, policy: Policy) void {
    inline for (@typeInfo(Policy).@"struct".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "exports")) continue;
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
    var hash = Sha256.init(.{});
    field(&hash, "kosmos.root-export/1");
    hash.update(&checked_by);
    hash.update(&identity);
    bindPolicy(&hash, policy);
    return hash.finalResult();
}

const Entry = struct {
    allocator: Allocator,
    key: Digest,
    references: std.atomic.Value(usize) = .init(1),
    exported: compiler.ExportedSource,

    fn retain(self: *Entry) void {
        const prior = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(prior != 0 and prior != std.math.maxInt(usize));
    }

    fn release(self: *Entry) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(prior != 0);
        if (prior != 1) return;
        self.exported.deinit();
        self.allocator.destroy(self);
    }
};

pub const Lease = struct {
    entry: ?*Entry,
    owned: compiler.ExportedSource,

    pub fn exported(self: *const Lease) *const compiler.ExportedSource {
        const entry = self.entry orelse return &self.owned;
        return &entry.exported;
    }

    pub fn release(self: *Lease) void {
        if (self.entry) |entry| entry.release() else self.owned.deinit();
        self.* = undefined;
    }
};

pub const Exports = struct {
    allocator: Allocator,
    checker: Digest,
    lock: std.atomic.Mutex = .unlocked,
    entries: [capacity]?*Entry = @splat(null),
    next: usize = 0,
    hits: Counter = .init(0),
    misses: Counter = .init(0),
    evictions: Counter = .init(0),
    contended: Counter = .init(0),

    pub const capacity = 4;

    pub fn init(allocator: Allocator) Exports {
        return .{ .allocator = allocator, .checker = checker() };
    }

    pub fn deinit(self: *Exports) void {
        for (&self.entries) |*slot| {
            const entry = slot.* orelse continue;
            slot.* = null;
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
        };
    }

    fn find(self: *Exports, wanted: Digest) ?*Entry {
        if (!self.lock.tryLock()) {
            _ = self.contended.fetchAdd(1, .monotonic);
            return null;
        }
        defer self.lock.unlock();
        for (self.entries) |slot| {
            const entry = slot orelse continue;
            if (!std.mem.eql(u8, &entry.key, &wanted)) continue;
            entry.retain();
            _ = self.hits.fetchAdd(1, .monotonic);
            return entry;
        }
        _ = self.misses.fetchAdd(1, .monotonic);
        return null;
    }

    fn insert(self: *Exports, entry: *Entry) ?*Entry {
        if (!self.lock.tryLock()) {
            _ = self.contended.fetchAdd(1, .monotonic);
            return null;
        }
        defer self.lock.unlock();
        for (self.entries) |slot| {
            const known = slot orelse continue;
            if (std.mem.eql(u8, &known.key, &entry.key)) return null;
        }
        entry.retain();
        const evicted = self.entries[self.next];
        self.entries[self.next] = entry;
        self.next = (self.next + 1) % capacity;
        if (evicted != null) _ = self.evictions.fetchAdd(1, .monotonic);
        return evicted;
    }

    fn leaseShared(self: *Exports, root: *const artifact.Admitted, policy: Policy) !?Lease {
        const wanted = key(self.checker, root.identity, policy);
        if (self.find(wanted)) |entry| return .{ .entry = entry, .owned = undefined };
        const entry = self.allocator.create(Entry) catch return null;
        errdefer self.allocator.destroy(entry);
        const exported = compiler.exportRoot(self.allocator, root, policy) catch |err| {
            if (err == error.OutOfMemory) {
                self.allocator.destroy(entry);
                return null;
            }
            return err;
        };
        entry.* = .{ .allocator = self.allocator, .key = wanted, .exported = exported };
        if (self.insert(entry)) |evicted| evicted.release();
        return .{ .entry = entry, .owned = undefined };
    }
};

pub fn lease(a: Allocator, root: *const artifact.Admitted, policy: Policy) !Lease {
    if (policy.exports) |exports| if (try exports.leaseShared(root, policy)) |shared| return shared;
    return .{ .entry = null, .owned = try compiler.exportRoot(a, root, policy) };
}

pub fn checked(root: *const artifact.Admitted, policy: Policy) !bool {
    const exports = policy.exports orelse return false;
    var shared = try exports.leaseShared(root, policy) orelse return false;
    shared.release();
    return true;
}
