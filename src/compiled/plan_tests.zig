// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const code = @import("code.zig");
const seal = @import("seal.zig");
const lower = @import("lower.zig");
const facade = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
const w6 = @import("w6.zig");
const compiler = @import("../semantic/runtime_compiler.zig");
const boundary = @import("../boundary/host.zig");
const errors = @import("../boundary/errors.zig");
const ValidationPolicy = @import("../boundary/functions.zig").ValidationPolicy;
const a = std.testing.allocator;

threadlocal var selected: code.Role = .main;
threadlocal var changed: bool = false;

fn exchangeConstant(role: code.Role, compiled: *lower.Compiled) void {
    if (role != selected) return;
    const literals = compiled.program.constants;
    for (@constCast(compiled.image.ops)) |*op| {
        if (op.code != .constant) continue;
        const literal = literals[@intCast(op.immediate)];
        for (literals, 0..) |other, i| {
            if (i == op.immediate or other.schema != literal.schema) continue;
            op.immediate = i;
            changed = true;
            return;
        }
    }
}

test "a same-schema source-index substitution rejects the whole plan in every role" {
    var runtime = try facade.builtin(a);
    defer runtime.deinit();
    const core = (try trusted.view(&runtime)).core;
    code.Test.alter = exchangeConstant;
    defer code.Test.alter = null;
    for (std.enums.values(code.Role)) |role| {
        selected = role;
        changed = false;
        var refusal: ?code.Refusal = null;
        const candidate = try code.Code.create(a, core, &refusal);
        defer if (candidate) |accepted| accepted.release();
        try std.testing.expect(changed);
        try std.testing.expect(candidate == null);
        try std.testing.expectEqual(role, refusal.?.validation.image);
        try std.testing.expectEqual(.immediate, refusal.?.validation.at.reason);
    }
}

fn replaceSource(role: code.Role, compiled: *lower.Compiled) void {
    if (role == .clone_rebase) compiled.program.roots.result +%= 1;
}

test "runtime program fields must still refer to the checked source" {
    var runtime = try facade.builtin(a);
    defer runtime.deinit();
    const core = (try trusted.view(&runtime)).core;
    code.Test.alter = replaceSource;
    defer code.Test.alter = null;
    var refusal: ?code.Refusal = null;
    const built = try code.Code.create(a, core, &refusal);
    defer if (built) |candidate| candidate.release();
    try std.testing.expect(built == null);
    try std.testing.expectEqual(.clone_rebase, refusal.?.validation.image);
    try std.testing.expectEqual(.source, refusal.?.validation.at.reason);
}

test "rebuilding after releasing admission handles yields the same five-role digest" {
    var digest: ?[32]u8 = null;
    for (0..2) |_| {
        var runtime = try facade.builtin(a);
        defer runtime.deinit();
        const owner = (try trusted.view(&runtime)).core;
        var refusal: ?code.Refusal = null;
        const candidate = (try code.Code.create(a, owner, &refusal)) orelse return error.NoPlan;
        defer candidate.release();
        runtime.deinit();
        for (std.enums.values(code.Role), candidate.reports) |role, report| {
            const actual = candidate.roleImage(role) orelse return error.MissingRole;
            try std.testing.expectEqual(actual.image.ops.len, report.ops);
            try std.testing.expect(report.functions > 0 and report.blocks > 0);
        }
        if (digest) |expected| try std.testing.expectEqual(expected, candidate.code_digest);
        digest = candidate.code_digest;
    }
}

test "role order and length framing have a stable external digest vector" {
    const Hash = [32]u8;
    const images = [5]Hash{ @splat(1), @splat(2), @splat(3), @splat(4), @splat(5) };
    var expected: Hash = undefined;
    _ = try std.fmt.hexToBytes(
        &expected,
        "1dd38001122dc874c72d7727f3511b3e7aaf7ad19f7eacffcd3547b222aec080",
    );
    try std.testing.expectEqual(expected, seal.artifact(@splat(0), images));
    const prefix = [8]u8{ 32, 0, 0, 0, 0, 0, 0, 0 };
    const count = [8]u8{ 5, 0, 0, 0, 0, 0, 0, 0 };
    var unframed = std.crypto.hash.sha2.Sha256.init(.{});
    unframed.update("kosmos.checked-plan/1");
    unframed.update(&prefix);
    unframed.update(&@as(Hash, @splat(0)));
    unframed.update(&count);
    const names = [_][]const u8{ "main", "projector", "storage", "clone_context", "clone_rebase" };
    for (names, images) |name, digest| {
        const name_length = [8]u8{ @intCast(name.len), 0, 0, 0, 0, 0, 0, 0 };
        unframed.update(&name_length);
        unframed.update(name);
        unframed.update(&prefix);
        unframed.update(&digest);
    }
    try std.testing.expect(!std.meta.eql(expected, unframed.finalResult()));

    var swapped = images;
    std.mem.swap(Hash, &swapped[1], &swapped[2]);
    try std.testing.expect(!std.meta.eql(expected, seal.artifact(@splat(0), swapped)));
    swapped = images;
    swapped[2] = swapped[1];
    try std.testing.expect(!std.meta.eql(expected, seal.artifact(@splat(0), swapped)));
}

threadlocal var roles_checked: usize = 0;
threadlocal var role_literals: usize = 0;

fn countRole(_: code.Role, compiled: *lower.Compiled) void {
    roles_checked += 1;
    role_literals += compiled.program.constants.len;
}

test "the execution Host retains one validated tuple across independent preparations" {
    const host = try w6.Public.Host.create(a, .{ .prepared = 1, .resident = 0, .runtime = 1 });
    defer host.destroy() catch @panic("busy test Host");
    code.Test.alter = countRole;
    defer code.Test.alter = null;
    roles_checked = 0;
    role_literals = 0;
    const counts = @import("literals.zig").Test;
    const initial = counts.decodes;
    try host.releasePrepared(try host.prepare(a, w6.image, .core));
    try std.testing.expectEqual(0, roles_checked);
    try std.testing.expectEqual(initial, counts.decodes);
    try w6.Public.Diagnostics.Certification.attach(host, 1);
    const first = try host.prepare(a, w6.image, .core);
    try std.testing.expect(role_literals != 0);
    try std.testing.expectEqual(role_literals, counts.decodes - initial);
    const runtime = try host.retainRuntime(first);
    defer host.releaseRuntime(runtime) catch @panic("lost runtime");
    try host.releasePrepared(first);
    const second = try host.prepareWithRuntime(a, w6.image, runtime, .{});
    defer host.releasePrepared(second) catch @panic("lost preparation");
    try std.testing.expectEqual(5, roles_checked);
    try std.testing.expectEqual(role_literals, counts.decodes - initial);
}

const Counted = struct {
    threadlocal var validations: usize = 0;

    pub fn validateWithPolicy(
        allocator: std.mem.Allocator,
        admitted: *const trusted.Artifact,
        policy: compiler.ValidationPolicy,
    ) !void {
        validations += 1;
        return compiler.validateWithPolicy(allocator, admitted, policy);
    }
};

fn derivedRuntime() ![]u8 {
    var root = try facade.builtin(a);
    defer root.deinit();
    const program = try @import("horos_data").program_image.Admitted.decode(a, w6.image);
    defer program.deinit();
    var rewritten = try @import("w6_setup.zig").derived(a, &root, program);
    defer rewritten.deinit();
    return @import("../semantic/artifact.zig").encode(a, try rewritten.bundle());
}

fn prepareOnce(
    host: *boundary.HostOf(Counted),
    runtime: boundary.RuntimeArtifact,
    policy: ValidationPolicy,
) !void {
    const prepared = try host.prepareWithRuntime(a, w6.image, runtime, policy);
    try host.releasePrepared(prepared);
}

test "the Host validates a runtime once per artifact identity and validation policy" {
    const bytes = try derivedRuntime();
    defer a.free(bytes);
    const identity = @import("../semantic/artifact.zig").digest(bytes);
    const Host = boundary.HostOf(Counted);
    const host = try Host.create(a, .{ .prepared = 1, .resident = 0, .runtime = 3 });
    defer host.destroy() catch @panic("busy authorization Host");
    const first = try host.admitRuntime(a, bytes, identity);
    defer host.releaseRuntime(first) catch @panic("lost first runtime");
    const second = try host.admitRuntime(a, bytes, identity);
    defer host.releaseRuntime(second) catch @panic("lost second runtime");
    Counted.validations = 0;
    for ([_]boundary.RuntimeArtifact{ first, second, first }) |runtime| {
        try prepareOnce(host, runtime, .{});
    }
    try std.testing.expectEqual(1, Counted.validations);
    for (2..4) |validations| {
        const scant = host.prepareWithRuntime(a, w6.image, second, .{ .work = 1 });
        try std.testing.expectError(error.Limit, scant);
        try std.testing.expectEqualStrings("RelationLimit", errors.refusal());
        try std.testing.expectEqual(validations, Counted.validations);
    }
    const widened: ValidationPolicy = .{ .work = (ValidationPolicy{}).work + 1 };
    try prepareOnce(host, second, widened);
    try prepareOnce(host, first, widened);
    try std.testing.expectEqual(4, Counted.validations);
    try prepareOnce(host, first, .{ .approved_roots = &.{identity} });
    try std.testing.expectEqual(5, Counted.validations);
    try prepareOnce(host, second, .{});
    try std.testing.expectEqual(5, Counted.validations);
}

test "the Host never validates the packaged runtime under any policy" {
    const Host = boundary.HostOf(Counted);
    const host = try Host.create(a, .{ .prepared = 1, .resident = 0, .runtime = 1 });
    defer host.destroy() catch @panic("busy packaged Host");
    const first = try host.prepare(a, w6.image, .core);
    const runtime = try host.retainRuntime(first);
    defer host.releaseRuntime(runtime) catch @panic("lost packaged runtime");
    try host.releasePrepared(first);
    Counted.validations = 0;
    try prepareOnce(host, runtime, .{});
    try prepareOnce(host, runtime, .{ .work = 1 });
    try std.testing.expectEqual(0, Counted.validations);
}
