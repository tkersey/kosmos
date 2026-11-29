const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const projection = @import("projection.zig");
const trusted = @import("trusted.zig");
const base = @import("../base/session.zig");

const policy = artifact.authored_policy;
pub const Approved = struct { identity: artifact.Digest, bytes: u64, source: artifact.Digest };
pub const Root = union(enum) { build: artifact.Digest, authored: Approved };

pub const Fuel = struct {
    remaining: ?u64,

    pub const unbounded: Fuel = .{ .remaining = null };

    pub fn init(transitions: u64) Fuel {
        return .{ .remaining = transitions };
    }
    pub fn admit(self: *const Fuel, root: Root) error{FuelRequired}!void {
        if (root == .authored and self.remaining == null) return error.FuelRequired;
    }
    pub fn bounded(self: *const Fuel) bool {
        return self.remaining != null;
    }
    pub fn burn(self: *Fuel, transitions: u64) void {
        if (self.remaining) |*remaining| remaining.* -= transitions;
    }
};

pub fn same(left: Root, right: Root) bool {
    return switch (left) {
        .build => |digest| right == .build and std.mem.eql(u8, &digest, &right.build),
        .authored => |root| right == .authored and
            std.mem.eql(u8, &root.source, &right.authored.source),
    };
}

fn family(source: artifact.Digest, package: []const u8) Root {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("kosmos.build-source/1");
    hash.update(&source);
    hash.update(package);
    return .{ .build = hash.finalResult() };
}

fn bundled(bytes: []const u8) !Root {
    var reader: data.wire.Reader = .{ .input = bytes };
    if (!std.mem.eql(u8, try reader.bytes(), artifact.identity)) return error.UnsupportedArtifact;
    _ = try reader.take(32);
    const source = (try reader.take(32))[0..32].*;
    return family(source, try reader.bytes());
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
    return family(manifest.source, manifest.compiler.horos_package);
}

pub fn run(session: *base.Session, fuel: *Fuel) !base.Observation {
    const before = session.transitions;
    defer fuel.burn(session.transitions -% before);
    const observed = try session.run(fuel.remaining);
    if (observed == .progressed) return error.BaseAllowanceExhausted;
    return observed;
}
