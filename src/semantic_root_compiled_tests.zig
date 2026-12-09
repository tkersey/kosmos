const std = @import("std");
const roots = @import("semantic_root_tests.zig");
const support = @import("semantic/test_support.zig");
const service = @import("semantic/service.zig");
const compiler = @import("semantic/compiler.zig");
const driver = @import("semantic/driver.zig");
const runtime = @import("semantic/session.zig");
const capsule = @import("semantic/capsule.zig");
const repr = @import("compiled/repr.zig");
const Author = @import("semantic/author.zig").Author;
const a = std.testing.allocator;

fn firstCut(definition: *compiler.SourceDefinition) !void {
    const b = &definition.builder;
    const author = try Author.init(b);
    const event = try author.literal(service.Event, .{
        .cut = .{ .status = .active, .guest_work = 0 },
    });
    const cut = try b.term(.{ .perform = .{
        .effect = definition.service.effect,
        .payload = event,
    } });
    const ignore = try b.variable(definition.service.command);
    const entry = definition.service.entry;
    const body = b.functions.items[@intCast(entry)].body orelse return error.UndefinedFunction;
    b.functions.items[@intCast(entry)].body = try b.bind(ignore, cut, body);
}

fn start(prepared: *const runtime.Prepared, code: ?*driver.CompiledCode) !driver.Driver {
    const input = std.mem.toBytes(@as(u64, 37));
    return driver.Driver.startOuter(
        a,
        &prepared.guest,
        &prepared.runtime,
        .{ .arguments = &input },
        code,
    );
}

fn compare(
    prepared: *const runtime.Prepared,
    code: *driver.CompiledCode,
    steps: u64,
    complete: bool,
) !void {
    var base = try start(prepared, null);
    defer base.deinit();
    var candidate = try start(prepared, code);
    defer candidate.deinit();
    var left = runtime.Fuel.init(steps);
    var right = runtime.Fuel.init(steps);
    var expected = try base.pumpWithFuel(&left);
    defer expected.deinit();
    var actual = try candidate.pumpWithFuel(&right);
    defer actual.deinit();
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    try std.testing.expectEqual(complete, actual == .event);
    if (actual == .event)
        try std.testing.expectEqual(expected.event.value.cut, actual.event.value.cut);
    try std.testing.expectEqual(@intFromBool(complete), candidate.outer.compiled.segments);
    try std.testing.expectEqual(left.remaining, right.remaining);
    try std.testing.expectEqual(0, right.remaining.?);
    const expected_state = try base.outer.checkpoint(a);
    defer a.free(expected_state);
    const actual_state = try candidate.outer.checkpoint(a);
    defer a.free(actual_state);
    try std.testing.expectEqualSlices(u8, expected_state, actual_state);
}

test "an approved root reaches its first bridge on T with the exact base allowance" {
    var root = try roots.compileEdited(firstCut);
    defer root.deinit();
    const approved = [_][32]u8{root.identity};
    try compiler.validateWithPolicy(a, &root, .{ .approved_roots = &approved });
    const image = try support.guestImage();
    defer a.free(image);
    var prepared = try roots.prepare(image, &root);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    const code = try prepared.code() orelse return error.TestUnexpectedResult;
    var base = try start(&prepared, null);
    defer base.deinit();
    var allowance = roots.fuel();
    var first = try base.runOperation(&allowance);
    defer first.deinit();
    const spent = roots.ample - allowance.remaining.?;
    try std.testing.expect(spent > 1);
    try compare(&prepared, code, spent, true);
    try compare(&prepared, code, spent - 1, false);
}

fn restorePrepared(
    prepared: *runtime.Prepared,
    bytes: []const u8,
    custody: *roots.Custody,
    fuel: *runtime.Fuel,
) !driver.Driver {
    return capsule.restoreWithPreparationAndFuel(
        a,
        &prepared.guest,
        &prepared.runtime,
        &prepared.runtime,
        bytes,
        custody.verifier(),
        try prepared.executor(),
        fuel,
    );
}

fn checkCustody(
    prepared: *runtime.Prepared,
    live: *driver.Driver,
    kind: capsule.Kind,
) !void {
    const selected = try driver.runtime(live);
    const before = live.outer.compiled.cuts;
    repr.decision_hook = .{ .fault = .cut };
    defer repr.decision_hook = .{};
    const bytes = try capsule.publish(a, live, kind, roots.provenance);
    defer a.free(bytes);
    try std.testing.expectEqual(.cut, repr.decision_hook.fault.?);
    try std.testing.expectEqual(before, live.outer.compiled.cuts);
    var custody: roots.Custody = .{
        .capsule = capsule.reference(bytes),
        .target = .{ .digest = selected.identity(), .bytes = selected.encodedLength() },
    };
    repr.decision_hook = .{ .fault = .segment };
    var fuel: runtime.Fuel = .unbounded;
    var accepted = try restorePrepared(prepared, bytes, &custody, &fuel);
    defer accepted.deinit();
    try std.testing.expectEqual(.segment, repr.decision_hook.fault.?);
    try std.testing.expect(custody.consumed);
    try std.testing.expect(accepted.outer.compiled.fallbackSession() != null);
    try std.testing.expectEqual(0, accepted.outer.compiled.segments);
    try std.testing.expectError(
        error.UnauthorizedCapsule,
        restorePrepared(prepared, bytes, &custody, &fuel),
    );
}

test "compiled publication projects inline while both capsule forms take custody on base" {
    var root = try roots.buildRoot();
    defer root.deinit();
    const image = try support.guestImage();
    defer a.free(image);
    var prepared = try roots.prepare(image, &root);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    var live = try start(&prepared, try prepared.code());
    defer live.deinit();
    var cut = try live.pump(null);
    defer cut.deinit();
    try std.testing.expect(cut == .event);
    const inline_state = try live.checkpoint(a);
    defer a.free(inline_state);
    try std.testing.expect(live.outer.compiled.cuts > 0);
    for ([_]capsule.Kind{ .guest_cut, .outer_execution }) |kind| {
        try checkCustody(&prepared, &live, kind);
    }
}
