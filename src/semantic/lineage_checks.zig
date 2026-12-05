const std = @import("std");
const artifact = @import("artifact.zig");
const construction = @import("construction.zig");
const root_exports = @import("root_exports.zig");
const compact = @import("compact_source.zig");
const shared = @import("shared_storage.zig");
const Digest = artifact.Digest;
const Counter = std.atomic.Value(u64);
const Lineage = construction.Lineage;
const Policy = construction.ValidationPolicy;

pub const Statistics = struct {
    hits: u64,
    misses: u64,
    records: u64,
    evictions: u64,
    refusals: u64,
    resumes: u64,
    declines: u64,
    contended: u64,
    indexed_bytes: u64,
    retained_bytes: u64,
};

pub fn key(checked_by: Digest, identity: Digest, policy: Policy) Digest {
    return root_exports.keyed("kosmos.checked-lineage/1", checked_by, identity, policy);
}

pub const Lease = struct {
    entry: *shared.Block,

    pub fn state(self: *const Lease) *const Lineage {
        return self.entry.value(.lineages);
    }

    pub fn release(self: *Lease) void {
        self.entry.release();
        self.* = undefined;
    }
};

pub const Lineages = struct {
    storage: *shared.Storage,
    checker: Digest,
    resumes: Counter = .init(0),
    declines: Counter = .init(0),

    pub fn statistics(self: *const Lineages) Statistics {
        const counts = self.storage.counters(.lineages);
        return .{
            .hits = counts.hits.load(.monotonic),
            .misses = counts.misses.load(.monotonic),
            .records = counts.records.load(.monotonic),
            .evictions = counts.evictions.load(.monotonic),
            .refusals = counts.refusals.load(.monotonic),
            .resumes = self.resumes.load(.monotonic),
            .declines = self.declines.load(.monotonic),
            .contended = counts.contended.load(.monotonic),
            .indexed_bytes = counts.indexed.load(.monotonic),
            .retained_bytes = counts.retained.load(.monotonic),
        };
    }

    pub fn find(self: *Lineages, identity: Digest, policy: Policy) ?Lease {
        const wanted = key(self.checker, identity, policy);
        return .{ .entry = self.storage.find(.lineages, wanted, true) orelse return null };
    }

    pub fn note(self: *Lineages, resumed: bool) void {
        _ = (if (resumed) &self.resumes else &self.declines).fetchAdd(1, .monotonic);
    }

    pub fn keep(
        self: *Lineages,
        identity: Digest,
        policy: Policy,
        held: *const construction.Held,
    ) void {
        const state = &held.state;
        const wanted = key(self.checker, identity, policy);
        if (self.storage.holds(.lineages, wanted)) return;
        const work = self.storage.work(.lineages);
        const size = compact.measureValue(Lineage, work, state.*) catch
            return self.storage.refuse(.lineages);
        const block = self.storage.allocate(.lineages, wanted, size) orelse return;
        const payload = block.payload(.lineages);
        block.value(.lineages).* = compact.copyValue(Lineage, work, state.*, payload) catch {
            self.storage.refuse(.lineages);
            return block.release();
        };
        self.storage.publish(block);
    }
};
