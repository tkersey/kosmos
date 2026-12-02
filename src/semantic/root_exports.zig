const std = @import("std");
const builtin = @import("builtin");
const artifact = @import("artifact.zig");
const compiler = @import("compiler.zig");
const construction = @import("construction.zig");
const compact = @import("compact_source.zig");
const Allocator = std.mem.Allocator;
const Digest = artifact.Digest;
const Sha256 = std.crypto.hash.sha2.Sha256;
const storage_types = @import("shared_storage.zig");
const Policy = construction.ValidationPolicy;

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    evictions: u64,
    refusals: u64,
    contended: u64,
    indexed_bytes: u64,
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

pub const Lease = struct {
    entry: ?*storage_types.Block,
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

pub const Lock = storage_types.Lock;

pub const Lookup = enum { deciding, probing };

pub const Exports = struct {
    storage: *storage_types.Storage,
    checker: Digest,

    pub const capacity = storage_types.Storage.export_slots;

    pub fn statistics(self: *const Exports) Statistics {
        const counts = self.storage.counters(.exports);
        return .{
            .hits = counts.hits.load(.monotonic),
            .misses = counts.misses.load(.monotonic),
            .evictions = counts.evictions.load(.monotonic),
            .refusals = counts.refusals.load(.monotonic),
            .contended = counts.contended.load(.monotonic),
            .indexed_bytes = counts.indexed.load(.monotonic),
            .retained_bytes = counts.retained.load(.monotonic),
        };
    }

    fn find(self: *Exports, wanted: Digest, lookup: Lookup) ?*storage_types.Block {
        return self.storage.find(.exports, wanted, lookup == .deciding);
    }

    fn keep(self: *Exports, wanted: Digest, root: compiler.CheckedRoot) void {
        if (self.storage.holds(.exports, wanted)) return;
        const work = self.storage.work(.exports);
        const size = compact.measure(work, root.value) catch return self.storage.refuse(.exports);
        const block = self.storage.allocate(.exports, wanted, size) orelse return;
        const kept = block.value(.exports);
        kept.* = root;
        kept.value = compact.copy(work, root.value, block.payload(.exports)) catch {
            self.storage.refuse(.exports);
            return block.release();
        };
        self.storage.publish(block);
    }
};

fn borrowed(entry: *storage_types.Block) Lease {
    return .{ .entry = entry, .owned = null, .view = entry.value(.exports).* };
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
    return try compact.owning(a, entry.value(.exports).value);
}

pub const copy = compact.owning;
