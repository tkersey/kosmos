// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const w6 = @import("w6.zig");
const boundary = @import("../boundary/host.zig");
const artifact = @import("../semantic/artifact.zig");
const compiler = @import("../semantic/compiler.zig");
const Author = @import("../semantic/author.zig").Author;

const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const guest = @embedFile("../../test/direct/release-9.3.0/loop.bpi3");
const input = std.mem.toBytes(std.mem.nativeToLittle(u64, 37));

fn callWork(host: *Host, resident: boundary.Resident) !u64 {
    return (try Diagnostics.statistics(host, resident)).call_transitions;
}

pub fn matchedPublication(a: std.mem.Allocator, compiler_digest: [32]u8) !void {
    const host = try Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("busy test host");
    const base = try w6.prepareLane(host, a, w6.image, .base);
    defer host.releasePrepared(base) catch @panic("base preparation");
    const compiled = try w6.prepareLane(host, a, w6.image, .compiled);
    defer host.releasePrepared(compiled) catch @panic("compiled preparation");
    const reference = try host.restore(base, a, w6.state, boundary.packaged_root);
    defer host.discardResident(reference) catch @panic("base resident");
    const candidate = try host.restore(compiled, a, w6.state, boundary.packaged_root);
    defer host.discardResident(candidate) catch @panic("compiled resident");
    const pair = try Diagnostics.Certification.executing(host, candidate) orelse
        return error.MissingExecutingPair;
    if (!std.mem.eql(u8, &pair.compiler, &compiler_digest)) return error.UnexpectedCompiler;
    if (try callWork(host, reference) != try callWork(host, candidate)) return error.RestoreWork;
    try comparePublication(a, host, reference, candidate);
    try compareProjection(a, host, reference, candidate);
}

fn comparePublication(
    a: std.mem.Allocator,
    host: *Host,
    reference: boundary.Resident,
    candidate: boundary.Resident,
) !void {
    const before = try Diagnostics.physical(host, candidate);
    const work = try callWork(host, reference);
    const options: boundary.Publish = .{ .quantum = w6.quantum, .checkpoint = .receipt };
    const expected = try host.publish(reference, .{ .encoded = a }, .none, options);
    defer a.free(expected.outcome.encoded);
    defer a.free(expected.checkpoint.?.state);
    const actual = try host.publish(candidate, .{ .encoded = a }, .none, options);
    defer a.free(actual.outcome.encoded);
    defer a.free(actual.checkpoint.?.state);
    const after = try Diagnostics.physical(host, candidate);
    if (after.executor != .compiled or after.segments <= before.segments or
        after.projections <= before.projections) return error.ExpectedCompiledPublication;
    const left = try callWork(host, reference);
    if (expected.guest_work != actual.guest_work or left == work or
        left != try callWork(host, candidate)) return error.PublishWork;
    if (!std.mem.eql(u8, expected.outcome.encoded, actual.outcome.encoded) or
        !std.mem.eql(u8, expected.checkpoint.?.state, actual.checkpoint.?.state))
        return error.PublicationMismatch;
}

fn compareProjection(
    a: std.mem.Allocator,
    host: *Host,
    reference: boundary.Resident,
    candidate: boundary.Resident,
) !void {
    const work = try callWork(host, reference);
    const expected = (try host.checkpoint(reference, a)).state;
    defer a.free(expected);
    const left = try callWork(host, reference);
    if (left - work <= 1) return error.ExpectedHelperWork;
    const actual = (try host.checkpoint(candidate, a)).state;
    defer a.free(actual);
    if (left != try callWork(host, candidate) or !std.mem.eql(u8, expected, actual))
        return error.ProjectionMismatch;
}

pub const Refusal = struct { work: u64, bound: u64 };

pub fn loopingProjector(a: std.mem.Allocator) ![]u8 {
    const packaged = @import("packaged_runtime").bytes;
    var build = try artifact.Admitted.init(a, packaged, artifact.digest(packaged));
    defer build.deinit();
    var exported = try compiler.exportSource(a, &build);
    defer exported.deinit();
    var definition = try compiler.SourceDefinition.init(a, false, .{});
    defer definition.deinit();
    const b = &definition.builder;
    const e = try Author.init(b);
    const helper = definition.helpers[0];
    const count = b.functions.items[@intCast(helper)].parameters.len;
    var arguments: [4]u64 = undefined;
    for (arguments[0..count], 0..) |*argument, index| argument.* = try e.param(helper, index);
    b.functions.items[@intCast(helper)].body = try e.call(helper, arguments[0..count]);
    var helpers: [4]u64 = undefined;
    for (exported.value.helpers, &helpers) |source, *entry| entry.* = source.source.module.entry;
    return compiler.compileRoot(a, .{
        .module = definition.module(),
        .roles = exported.value.generic_roles,
        .entries = exported.value.generic_entries,
        .helpers = helpers,
    }, .{ .horos_package = build.content.value.manifest.compiler.horos_package });
}

pub fn boundOf(host: *Host, resident: boundary.Resident) !u64 {
    const held = try boundary.Access(Host).objects(host).lease(boundary.Running, resident);
    defer held.leave();
    return (try (try held.object.resident.callFuel()).measured()).remaining.?;
}

pub const Measured = struct { work: u64, outcome: []u8 };

pub fn measuredPublish(
    a: std.mem.Allocator,
    host: *Host,
    resident: boundary.Resident,
    control: boundary.Control,
) !Measured {
    const held = try boundary.Access(Host).objects(host).lease(boundary.Running, resident);
    defer held.leave();
    var fuel = try (try held.object.resident.callFuel()).measured();
    const published = try held.object.resident.publishWithFuel(
        .{ .encoded = a },
        control,
        .{},
        &fuel,
    );
    return .{ .work = fuel.work, .outcome = published.outcome.encoded };
}

pub fn authoredRefusal(a: std.mem.Allocator, root: []const u8) !Refusal {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("busy authored host");
    const identity = artifact.digest(root);
    const admit = boundary.Access(Host).admitAndPrepare;
    const prepared = try admit(host, a, guest, root, identity, &.{identity});
    defer host.releasePrepared(prepared) catch @panic("lost authored preparation");
    const resident = try host.start(prepared, a, &input);
    defer host.discardResident(resident) catch @panic("lost authored resident");
    try host.beginAdvance(resident, .none, 16);
    while (try host.pump(resident, 1 << 16) == .suspended) {}
    const bound = try boundOf(host, resident);
    if (host.checkpoint(resident, a)) |accepted| {
        a.free(accepted.state);
        return error.AcceptedLoopingProjector;
    } else |err| if (err != error.Limit) return err;
    const statistics = try Diagnostics.statistics(host, resident);
    return .{ .work = statistics.peak_call_transitions, .bound = bound };
}
