const std = @import("std");
const roots = @import("semantic_root_tests.zig");
const support = @import("semantic/test_support.zig");
const service = @import("semantic/service.zig");
const compiler = @import("semantic/compiler.zig");
const driver = @import("semantic/driver.zig");
const runtime = @import("semantic/session.zig");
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
