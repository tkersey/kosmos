const std = @import("std");
const data = @import("horos_data");
const contracts = @import("role_contracts.zig");
const session = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
const artifact = @import("../semantic/artifact.zig");
const base = @import("../base/session.zig");
const Code = @import("code.zig").Code;
const w6 = @import("w6.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const Engine = @import("engine.zig").Engine;
const Values = @import("../interpreter_v2/values.zig").Values;
const a = std.testing.allocator;

fn publishedMachine(outer: *base.Session, bundle: artifact.Bundle) ![]u8 {
    const request = try outer.request();
    const frame = try outer.frames.get(request.continuation.id);
    const reader = try outer.frames.slots.reader(frame.view);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var values: Values = .{
        .allocator = scratch.allocator(),
        .schemas = outer.program.schemas,
        .store = &outer.store,
        .aggregate_storage = .structured,
    };
    for (bundle.recovery.anchors) |anchor| {
        if (anchor.role != .published_service or anchor.function != frame.function) continue;
        const service_value = try reader.at(@intCast(anchor.parameters[0].slot));
        const service = try values.split(service_value);
        const machine = service.fields[@intCast(bundle.recovery.layout.service_machine)];
        return a.dupe(u8, try values.bytes(&machine));
    }
    return error.MissingAnchor;
}

fn helperResult(code: *const Code, role: contracts.Role, inputs: []const u8) ![]u8 {
    const compiled = code.roleImage(role) orelse return error.MissingRole;
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var executor = try Engine.init(a, compiled, &heap, .{ .registers = 65536, .frames = 1024 });
    defer executor.deinit();
    var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = &heap };
    defer decoder.deinit();
    var reader: data.wire.Reader = .{ .input = inputs };
    var arguments: [4]repr.Native = undefined;
    const entry = compiled.program.functions[compiled.image.entry];
    for (entry.inputs, arguments[0..entry.inputs.len]) |slot, *argument| {
        const schema = entry.layout.slots[@intCast(slot)];
        argument.* = .{
            .schema = schema,
            .word = try decoder.read(schema, &reader),
            .owned = true,
        };
    }
    try reader.finish();
    try executor.start(compiled.image.entry, arguments[0..entry.inputs.len]);
    const outcome = try executor.run(10_000_000);
    try std.testing.expect(executor.transitions > 0);
    if (outcome != .completed) return error.HelperFailed;
    var encoder: codec.Encoder = .{ .allocator = a, .catalog = &compiled.catalog };
    defer encoder.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    try encoder.encode(outcome.completed.schema, outcome.completed.word, &bytes);
    return bytes.toOwnedSlice(a);
}

fn checkResult(
    owner: trusted.View,
    code: *const Code,
    role: contracts.Role,
    args: []const u8,
) !void {
    const helper = owner.helperExecutable(@backingInt(role) - 1);
    var reference = try base.Session.start(a, helper, args, .{});
    defer reference.deinit();
    const result = try reference.run(null);
    if (result != .completed) return error.HelperFailed;
    const expected = try reference.bytes(&result.completed);
    const actual = try helperResult(code, role, args);
    defer a.free(actual);
    try std.testing.expectEqualSlices(u8, expected, actual);
    if (role != .projector) try std.testing.expectEqualSlices(u8, &.{1}, actual);
}

test "all five artifact roles execute from a published machine with base-equivalent results" {
    var shared = try session.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    try shared.selectCompiled(a);
    const code = shared.plan.?.code orelse return error.MissingPlan;
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    try std.testing.expect(pair.candidate.outer == .compiled);
    const owner = try trusted.view(&shared.runtime);
    const machine = try publishedMachine(&pair.reference.outer.base, owner.bundle());
    defer a.free(machine);
    const empty_map = [1]u8{0};
    const zero_cursor: [8]u8 = @splat(0);
    const empty_table = zero_cursor ++ [1]u8{0};
    const context = empty_map ++ empty_table ++ [4]u8{ 0, 0, 0, 0 } ++ empty_table;
    const rebase = empty_map ++ empty_table;
    const suffixes = .{ [0]u8{}, [0]u8{}, context ++ zero_cursor, rebase ++ zero_cursor };
    inline for (.{
        contracts.Role.projector,     contracts.Role.storage,
        contracts.Role.clone_context, contracts.Role.clone_rebase,
    }, suffixes) |role, suffix| {
        const args = try std.mem.concat(a, u8, &.{ machine, &suffix });
        defer a.free(args);
        try checkResult(owner, code, role, args);
    }
}

test "typed role contracts reject substituted admitted owners and incorrect recovery fields" {
    var runtime = try session.builtin(a);
    defer runtime.deinit();
    const owner = (try trusted.view(&runtime)).core;
    var copied = owner.*;
    for (std.enums.values(contracts.Role)[1..], 0..) |role, i| {
        copied.helpers[i] = owner.helpers[(i + 1) % owner.helpers.len];
        const checked = contracts.check(a, &copied, role);
        try std.testing.expectError(error.InvalidCallingConvention, checked);
        copied.helpers = owner.helpers;
    }
    inline for (.{ "service_machine", "machine_program", "clone_machine" }) |field| {
        @field(copied.content.value.recovery.layout, field) = std.math.maxInt(u64);
        const checked = contracts.check(a, &copied, .main);
        try std.testing.expectError(error.InvalidCallingConvention, checked);
        copied.content.value.recovery.layout = owner.content.value.recovery.layout;
    }
}

test "role schema comparison accepts recursive aliases and distinguishes unequal branches" {
    const S = data.program.Schema;
    const left = [_]S{ .unit, .{ .sum = &.{ 0, 1 } } };
    var right = [_]S{ .{ .sum = &.{ 2, 1 } }, .{ .sum = &.{ 2, 0 } }, .unit };
    try std.testing.expect(try contracts.sameSchema(a, &left, 1, &right, 0));
    right[1] = .{ .sum = &.{ 0, 2 } };
    try std.testing.expect(!try contracts.sameSchema(a, &left, 1, &right, 0));
}
