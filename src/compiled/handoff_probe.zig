const std = @import("std");
const boundary = @import("../boundary/host.zig");
const capsules = @import("../semantic/capsule.zig");
const w6 = @import("w6.zig");
const session = @import("../semantic/session.zig");
const Resident = @import("../interpreter_v2/resident.zig").Resident;
const Fuel = @import("../semantic/lineage_root.zig").Fuel;
const Host = w6.Public.Host;
const guest = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");
const input = std.mem.toBytes(std.mem.nativeToLittle(u64, 37));
const provenance: capsules.Provenance = .{
    .execution = @splat(45),
    .custody = @splat(62),
    .publication = null,
};
pub const Handoff = struct { capsule: []u8, expected: [32]u8 };

fn pump(host: *Host, resident: boundary.Resident, slice: u64) !void {
    const before = (try w6.Public.Diagnostics.statistics(host, resident)).call_transitions;
    const outcome = try host.pump(resident, slice);
    const after = (try w6.Public.Diagnostics.statistics(host, resident)).call_transitions;
    if (outcome != .suspended or after - before != slice) return error.WrongFrontier;
    if ((try w6.Public.Diagnostics.physical(host, resident)).executor != .base)
        return error.ActiveCompiledTransfer;
}

fn receipt(
    a: std.mem.Allocator,
    host: *Host,
    resident: boundary.Resident,
) !boundary.CapsuleReceipt {
    return host.publishCapsule(resident, a, .outer_execution, provenance);
}

fn start(
    a: std.mem.Allocator,
    host: *Host,
    lane: w6.Lane,
) !boundary.Resident {
    const prepared = try w6.prepareLane(host, a, guest, lane);
    defer host.releasePrepared(prepared) catch @panic("lost preparation");
    const resident = try host.start(prepared, a, &input);
    errdefer host.discardResident(resident) catch @panic("lost resident");
    const executor = (try w6.Public.Diagnostics.physical(host, resident)).executor;
    if (lane == .compiled and executor != .compiled) return error.MissingCompiledStart;
    if (lane == .base and executor != .base) return error.MissingBaseStart;
    try host.beginAdvance(resident, .none, 256);
    try pump(host, resident, 5);
    return resident;
}

pub fn produce(a: std.mem.Allocator) !Handoff {
    const host = try Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("busy producer");
    const reference = try start(a, host, .base);
    defer host.discardResident(reference) catch @panic("lost reference");
    const candidate = try start(a, host, .compiled);
    var live = true;
    defer if (live) host.discardResident(candidate) catch @panic("lost candidate");
    const issued = try receipt(a, host, candidate);
    errdefer a.free(issued.capsule);
    const matched = try receipt(a, host, reference);
    defer a.free(matched.capsule);
    if (!std.mem.eql(u8, issued.capsule, matched.capsule)) return error.PrefixMismatch;
    try host.transferCapsule(candidate, issued, .outer_execution);
    live = false;
    try pump(host, reference, 2);
    const expected = try receipt(a, host, reference);
    defer a.free(expected.capsule);
    return .{ .capsule = issued.capsule, .expected = capsules.reference(expected.capsule).digest };
}

const Claim = struct {
    expected: capsules.Reference,
    consumed: bool = false,

    fn claim(
        context: *anyopaque,
        actual: capsules.Reference,
        record: capsules.Record,
        destination: capsules.Reference,
    ) capsules.ClaimError!void {
        const self: *Claim = @ptrCast(@alignCast(context));
        if (self.consumed or !std.meta.eql(actual, self.expected) or
            !std.meta.eql(record.artifact, destination) or record.kind != .outer_execution or
            record.operation != .advance or !std.meta.eql(record.provenance, provenance))
            return error.UnauthorizedCapsule;
        self.consumed = true;
    }
};

pub fn receive(a: std.mem.Allocator, bytes: []const u8) ![32]u8 {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 0, .runtime = 0 });
    defer host.destroy() catch @panic("busy receiver");
    const prepared = try w6.prepareLane(host, a, guest, .compiled);
    defer host.releasePrepared(prepared) catch @panic("lost preparation");
    const held = try boundary.Access(Host).objects(host).lease(session.Prepared, prepared);
    defer held.leave();
    var claim: Claim = .{ .expected = capsules.reference(bytes) };
    const verifier: capsules.Verifier = .{ .context = &claim, .claim = Claim.claim };
    var fuel: Fuel = .unbounded;
    var resident = try Resident.restoreCapsuleWithFuel(a, held.object, bytes, verifier, &fuel);
    defer resident.discard();
    if (!claim.consumed) return error.MissingClaim;
    var repeated_fuel: Fuel = .unbounded;
    if (Resident.restoreCapsuleWithFuel(a, held.object, bytes, verifier, &repeated_fuel)) |value| {
        var unexpected = value;
        unexpected.discard();
        return error.DuplicateClaim;
    } else |err| if (err != error.UnauthorizedCapsule) return err;
    var allowance: Fuel = .init(2);
    var progress = try resident.pumpWithFuel(&allowance);
    defer progress.deinit();
    if (progress != .suspended or allowance.work != 2 or allowance.remaining != 0)
        return error.WrongFrontier;
    if ((try resident.physical()).executor != .base) return error.ActiveCompiledTransfer;
    var observed: Fuel = .unbounded;
    const observation = try resident.publishCapsuleWithFuel(
        a,
        .outer_execution,
        provenance,
        &observed,
    );
    defer observation.deinit();
    return capsules.reference(observation.capsule).digest;
}
