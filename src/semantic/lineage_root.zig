const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const projection = @import("projection.zig");
const trusted = @import("trusted.zig");
const base = @import("../base/session.zig");

const policy = artifact.authored_policy;
pub const Approved = struct { identity: artifact.Digest, bytes: u64, source: artifact.Digest };
pub const Root = union(enum) { build: artifact.Digest, authored: Approved };

pub const authored_call_base: u64 = 1 << 22;
pub const authored_call_per_byte: u64 = 1 << 10;

pub fn authoredCallLimit(state_bytes: u64) u64 {
    return authored_call_base +| authored_call_per_byte *| state_bytes;
}

pub const Fuel = struct {
    remaining: ?u64,
    work: u64 = 0,
    entry: ?Entry = null,

    pub const Entry = struct {
        session: *base.Session,
        writes: *const u64,
        seen: u64,
        lost: bool = false,
    };

    pub const unbounded: Fuel = .{ .remaining = null };

    pub fn init(transitions: u64) Fuel {
        return .{ .remaining = transitions };
    }
    pub fn of(root: Root, state_bytes: u64) Fuel {
        return if (root == .authored) authored(state_bytes) else unbounded;
    }
    pub fn authored(state_bytes: u64) Fuel {
        return init(authoredCallLimit(state_bytes));
    }
    pub fn admit(self: *const Fuel, root: Root) error{FuelRequired}!void {
        if (root == .authored and self.remaining == null) return error.FuelRequired;
    }
    pub fn bounded(self: *const Fuel) bool {
        return self.remaining != null;
    }
    pub fn burn(self: *Fuel, transitions: u64) void {
        if (self.remaining) |*remaining| remaining.* -= transitions;
        self.work +|= transitions;
    }
    pub fn deferred(session: *base.Session, writes: *const u64) Fuel {
        const entry: Entry = .{ .session = session, .writes = writes, .seen = writes.* };
        return .{ .remaining = authored_call_base, .entry = entry };
    }
    pub fn extend(self: *Fuel) base.Error!bool {
        const entry = if (self.entry) |*entry| entry else return false;
        entry.lost = entry.writes.* != entry.seen;
        if (entry.lost) return false;
        self.remaining = authoredCallLimit(try entry.session.stateLength()) - self.work;
        self.entry = null;
        return true;
    }
    pub fn lost(self: *const Fuel) bool {
        return if (self.entry) |entry| entry.lost else false;
    }
    pub fn measured(self: Fuel) base.Error!Fuel {
        const entry = self.entry orelse return self;
        return .authored(try entry.session.stateLength());
    }
};

pub fn same(left: Root, right: Root) bool {
    return switch (left) {
        .build => |digest| right == .build and std.mem.eql(u8, &digest, &right.build),
        .authored => |root| right == .authored and
            std.mem.eql(u8, &root.source, &right.authored.source),
    };
}

fn family(source: artifact.Digest, package: []const u8, compiler_policy: []const u8) Root {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("kosmos.build-source/1");
    hash.update(&source);
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, compiler_policy.len, .little);
    hash.update(&length);
    hash.update(compiler_policy);
    hash.update(package);
    return .{ .build = hash.finalResult() };
}

fn bundled(bytes: []const u8) !Root {
    var reader: data.wire.Reader = .{ .input = bytes };
    if (!std.mem.eql(u8, try reader.bytes(), artifact.identity)) return error.UnsupportedArtifact;
    _ = try reader.take(32);
    const source = (try reader.take(32))[0..32].*;
    const package = try reader.bytes();
    _ = try reader.bytes();
    return family(source, package, try reader.bytes());
}

pub fn packaged() Root {
    @setEvalBranchQuota(20000);
    return comptime bundled(@import("session.zig").packaged_bytes) catch |err|
        @compileError(@errorName(err));
}

pub fn ofAdmitted(a: std.mem.Allocator, selected: *const trusted.Artifact) !Root {
    return of(a, try trusted.view(selected));
}

pub fn of(a: std.mem.Allocator, selected: trusted.View) !Root {
    const bundle = selected.bundle();
    const lineage = bundle.lineage orelse
        return fromManifest(bundle.manifest, selected.identity(), selected.encodedLength());
    var evidence: data.wire.Reader = .{ .input = bundle.evidence };
    const bytes = try evidence.bytes();
    var manifest = try projection.decodePrefix(artifact.Manifest, a, bytes);
    defer manifest.deinit();
    return fromManifest(manifest.value, lineage.root, bytes.len);
}

fn fromManifest(manifest: artifact.Manifest, identity: artifact.Digest, bytes: u64) Root {
    if (std.mem.eql(u8, manifest.compiler.policy, policy)) return .{ .authored = .{
        .identity = identity,
        .bytes = bytes,
        .source = manifest.source,
    } };
    const release = @import("session.zig").packaged_runtime;
    const compiler = manifest.compiler;
    if (std.mem.eql(u8, compiler.policy, @import("recovery_identity.zig").policy) and
        std.mem.eql(u8, &manifest.source, &release.recovery_source) and
        std.mem.eql(u8, compiler.horos_package, release.recovery_package))
        return family(release.ordinary_source, release.ordinary_package, artifact.build_policy);
    return family(manifest.source, compiler.horos_package, compiler.policy);
}

pub fn run(session: *base.Session, fuel: *Fuel) !base.Observation {
    for (0..2) |_| {
        const before = session.transitions;
        const observed = observed: {
            defer fuel.burn(session.transitions -% before);
            break :observed try session.run(fuel.remaining);
        };
        if (observed != .progressed) return observed;
        if (!try fuel.extend()) return error.BaseAllowanceExhausted;
    }
    unreachable;
}
