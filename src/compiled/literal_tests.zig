// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const artifact = @import("../semantic/artifact.zig");
const facade = @import("../semantic/session.zig");
const profile = @import("../base/profile.zig");
const trusted = @import("../semantic/trusted.zig");
const Store = @import("../interpreter_v2/store.zig").Store;
const Values = @import("../interpreter_v2/values.zig").Values;
const code = @import("code.zig");
const w6 = @import("w6.zig");
const a = std.testing.allocator;

fn withStorageLiterals(literals: []const []const u8) !trusted.Artifact {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const tmp = scratch.allocator();
    var original = try facade.builtin(tmp);
    defer original.deinit();
    const view = try trusted.view(&original);
    var program = view.helpers()[1].program();
    const unit = program.schemas.len;
    program.schemas = try std.mem.concat(tmp, p.Schema, &.{
        program.schemas, &.{ .unit, .{ .seq = unit } },
    });
    const extras = try tmp.alloc(p.Literal, literals.len);
    for (extras, literals) |*extra, bytes| extra.* = .{ .schema = unit + 1, .bytes = bytes };
    program.constants = try std.mem.concat(tmp, p.Literal, &.{ program.constants, extras });
    const image = try data.program_image.encodeAlloc(tmp, .{
        .program = program,
        .hints = view.helpers()[1].image().hints,
    });
    const admitted = try data.program_image.Admitted.decode(tmp, image);
    defer admitted.deinit();
    var bundle = view.bundle();
    bundle.recovery.storage = .{
        .image = image,
        .inventory = try artifact.inventory(tmp, try profile.check(admitted, .{})),
    };
    const bytes = try artifact.encode(tmp, bundle);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

fn checkBaseExtent(lengths: []const []const u8, reason: @import("literals.zig").Limit) !void {
    var runtime = try withStorageLiterals(lengths);
    defer runtime.deinit();
    var prepared = try facade.Prepared.initWithRuntime(a, w6.image, &runtime);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    const refusal = prepared.selection().refused.literal_extent;
    try std.testing.expectEqual(code.Role.storage, refusal.image);
    try std.testing.expectEqual(reason, refusal.extent.kind);
    const role = (try trusted.view(&runtime)).helpers()[1];
    const program = role.program();
    try std.testing.expectEqual(program.constants.len - 1, refusal.index);
    const lease = prepared.plan.?.baseLiterals().?;
    const entries = lease.roles[@backingInt(code.Role.storage)];
    const index: usize = @intCast(refusal.index);
    try std.testing.expectEqual(&program.constants[index], entries[index].source);
    var store: Store = .{ .allocator = a };
    defer store.deinit();
    var values: Values = .{
        .allocator = a,
        .schemas = program.schemas,
        .facts = role.schemaFacts(),
        .store = &store,
        .prepared_literals = entries,
    };
    var reader: data.wire.Reader = .{ .input = lengths[lengths.len - 1] };
    const expected = try reader.natural();
    const value = try values.constant(refusal.index);
    try std.testing.expectEqual(expected, (try values.collection(value)).count);
}

test "a compact unused helper literal preserves its full length on base after tuple refusal" {
    const largest = @as([9]u8, @splat(0xff)) ++ [_]u8{1};
    try checkBaseExtent(&.{&largest}, .length);
    try checkBaseExtent(&.{&.{ 0x80, 0x80, 0x80, 1 }}, .bytes);
    const half = [_]u8{ 0x80, 0x80, 0x40 };
    try checkBaseExtent(&.{ &half, &half }, .bytes);
}

const RoleFailure = struct {
    var allocator: *std.testing.FailingAllocator = undefined;
    var role: code.Role = undefined;

    fn inject(current: code.Role, _: *@import("lower.zig").Compiled) void {
        if (current == role) allocator.fail_index = allocator.alloc_index;
    }
};

test "each role releases the unqualified tuple on allocation failure and can retry" {
    var prepared = try facade.Prepared.initRealization(a, w6.image, .core);
    defer prepared.deinit();
    defer code.Test.alter = null;
    for (std.enums.values(code.Role)) |role| {
        var failed = std.testing.FailingAllocator.init(a, .{});
        RoleFailure.role = role;
        RoleFailure.allocator = &failed;
        code.Test.alter = RoleFailure.inject;
        try prepared.selectCompiled(failed.allocator());
        try std.testing.expect(failed.has_induced_failure);
        try std.testing.expectEqual(.allocation, std.meta.activeTag(prepared.selection().refused));
        try std.testing.expectEqual(failed.allocated_bytes, failed.freed_bytes);
    }
    code.Test.alter = null;
    try prepared.selectCompiled(a);
    try std.testing.expect(prepared.selection() == .compiled);
}

const Sibling = struct {
    var main: *const @import("literals.zig").Prepared = undefined;

    fn replace(role: code.Role, compiled: *@import("lower.zig").Compiled) void {
        switch (role) {
            .main => main = compiled.prepared_literals,
            .storage => compiled.prepared_literals = main,
            else => {},
        }
    }
};

test "an admitted sibling's immutable literals cannot qualify another role" {
    var runtime = try facade.builtin(a);
    defer runtime.deinit();
    code.Test.alter = Sibling.replace;
    defer code.Test.alter = null;
    const owner = (try trusted.view(&runtime)).core;
    var refusal: ?code.Refusal = null;
    const result = try code.Code.create(a, owner, &refusal);
    defer if (result) |accepted| accepted.release();
    try std.testing.expect(result == null);
    try std.testing.expectEqual(code.Role.storage, refusal.?.validation.image);
    try std.testing.expectEqual(.source, refusal.?.validation.at.reason);
}
