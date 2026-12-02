// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const w6 = @import("w6.zig");
const boundary = @import("../boundary/host.zig");

const Host = w6.Public.Host;
const grant = std.math.maxInt(u64);

pub fn matchedPublication(a: std.mem.Allocator, compiler: [32]u8) !void {
    const host = try Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("busy test host");
    const base = try w6.prepareLane(host, a, w6.image, .base);
    defer host.releasePrepared(base) catch @panic("base preparation");
    const compiled = try w6.prepareLane(host, a, w6.image, .compiled);
    defer host.releasePrepared(compiled) catch @panic("compiled preparation");
    const left = host.restore(base, a, w6.state, boundary.packaged_root, grant);
    const reference = try left.result;
    defer host.discardResident(reference) catch @panic("base resident");
    const right = host.restore(compiled, a, w6.state, boundary.packaged_root, grant);
    const candidate = try right.result;
    defer host.discardResident(candidate) catch @panic("compiled resident");
    const pair = try w6.Public.Diagnostics.Certification.executing(host, candidate) orelse
        return error.MissingExecutingPair;
    if (!std.mem.eql(u8, &pair.compiler, &compiler)) return error.UnexpectedCompiler;
    if (left.work != right.work or left.remaining != right.remaining) return error.RestoreWork;
    try comparePublication(a, host, reference, candidate);
    try compareProjection(a, host, reference, candidate);
}

fn comparePublication(
    a: std.mem.Allocator,
    host: *Host,
    reference: boundary.Resident,
    candidate: boundary.Resident,
) !void {
    const before = try w6.Public.Diagnostics.physical(host, candidate);
    const options: boundary.Publish = .{
        .quantum = w6.quantum,
        .checkpoint = .receipt,
        .base_transitions = grant,
    };
    const left = host.publish(reference, .{ .encoded = a }, .none, options);
    const expected = try left.result;
    defer a.free(expected.outcome.encoded);
    defer a.free(expected.checkpoint.?.state);
    const right = host.publish(candidate, .{ .encoded = a }, .none, options);
    const actual = try right.result;
    defer a.free(actual.outcome.encoded);
    defer a.free(actual.checkpoint.?.state);
    const after = try w6.Public.Diagnostics.physical(host, candidate);
    if (after.executor != .compiled or after.segments <= before.segments or
        after.projections <= before.projections) return error.ExpectedCompiledPublication;
    if (expected.guest_work != actual.guest_work or left.work == 0 or
        left.work != right.work or left.remaining != right.remaining) return error.PublishWork;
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
    const left = host.checkpoint(reference, a, grant);
    const expected = (try left.result).state;
    defer a.free(expected);
    if (left.work <= 1) return error.ExpectedHelperWork;
    const exact = host.checkpoint(candidate, a, left.work);
    const actual = (try exact.result).state;
    defer a.free(actual);
    if (exact.remaining != 0 or exact.work != left.work or !std.mem.eql(u8, expected, actual))
        return error.ProjectionMismatch;
    const short = left.work - 1;
    const base = host.checkpoint(reference, a, short);
    try requireLimit(a, base.result);
    const before = try w6.Public.Diagnostics.physical(host, candidate);
    const replayed = host.checkpoint(candidate, a, short);
    try requireLimit(a, replayed.result);
    const after = try w6.Public.Diagnostics.physical(host, candidate);
    if (base.work != short or replayed.work != short or base.remaining != replayed.remaining or
        after.discarded_transitions <= before.discarded_transitions or
        after.conversion_bytes <= before.conversion_bytes) return error.ProjectionFallback;
    const retried = host.checkpoint(candidate, a, left.work);
    const funded = (try retried.result).state;
    defer a.free(funded);
    if (retried.work != left.work or retried.remaining != 0 or !std.mem.eql(u8, expected, funded))
        return error.ProjectionRetry;
}

fn requireLimit(a: std.mem.Allocator, result: anytype) !void {
    if (result) |cut| {
        a.free(cut.state);
        return error.AcceptedShortGrant;
    } else |err| if (err != error.Limit) return err;
}
