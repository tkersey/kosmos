const std = @import("std");
const core = @import("../semantic/session.zig");
const a = std.testing.allocator;

const fuzz = @import("fuzz.zig");
const pinned_seeds = 256;

test "generated guest programs and controls agree in lockstep for pinned seeds" {
    var totals: fuzz.Summary = .{};
    for (1..pinned_seeds + 1) |seed| {
        var program = try fuzz.generate(a, seed);
        defer program.deinit(a);
        var prepared = try core.Prepared.init(a, program.image);
        defer prepared.deinit();
        const summary = try fuzz.drive(a, &prepared, program.arguments, seed);
        totals.cuts += summary.cuts;
        totals.requests += summary.requests;
        totals.rejections += summary.rejections;
        totals.completed += summary.completed;
        totals.failed += summary.failed;
        totals.cancelled += summary.cancelled;
        totals.quiet_replies += summary.quiet_replies;
        totals.cancelled_replies += summary.cancelled_replies;
        totals.unprojected += summary.unprojected;
    }
    std.debug.print("fuzz totals {any}\n", .{totals});
    try std.testing.expect(totals.requests != 0);
    try std.testing.expect(totals.rejections != 0);
    try std.testing.expect(totals.quiet_replies != 0);
    try std.testing.expect(totals.cancelled_replies != 0);
}

const simulation = @import("simulation.zig");
const simulated_seeds = 48;
const preparation_count = @typeInfo(simulation.Preparation).@"enum".field_names.len;

fn expectLawful(
    interpreters: *simulation.Interpreters,
    plan: simulation.Plan,
    kinds: *[simulation.kind_count + 1]usize,
    preparations: *[preparation_count]usize,
) !void {
    var report = try simulation.run(a, interpreters, plan);
    defer report.deinit(a);
    try expectRoundTrip(plan, report.trace);
    for (kinds[0..simulation.kind_count], report.kinds) |*total, count| total.* += count;
    kinds[simulation.kind_count] += report.unprojected;
    preparations[@backingInt(report.preparation)] += 1;
    const violation = report.violation orelse return;
    std.debug.print("{s} violated at event {d}: {s} ({?t} {?t})\n{s}\ntrace {x}\n", .{
        @tagName(violation.law),
        violation.event,
        violation.detail,
        violation.reference,
        violation.subject,
        violation.law.source(),
        report.trace,
    });
    return error.LawViolated;
}

const current_version = 2;
const version_offset = 4;
const interpreter_offset = 13;
const preparation_offset = 17;

fn expectRoundTrip(plan: simulation.Plan, recorded: []const u8) !void {
    var events: std.ArrayList(simulation.Event) = .empty;
    defer events.deinit(a);
    const decoded = try simulation.decode(a, recorded, &events);
    const encoded = try simulation.encode(a, decoded);
    defer a.free(encoded);
    try std.testing.expectEqualSlices(u8, recorded, encoded);
    const input = switch (plan) {
        .seed => return,
        .trace => |bytes| bytes,
    };
    if (input[version_offset] == current_version)
        try std.testing.expectEqualSlices(u8, input, recorded);
}

test "pinned current traces cover every preparation and refuse a guest-bound forgery" {
    var covered: [preparation_count]usize = @splat(0);
    for (simulation.pinned_traces) |trace| {
        if (trace[version_offset] != current_version) continue;
        var events: std.ArrayList(simulation.Event) = .empty;
        defer events.deinit(a);
        const decoded = try simulation.decode(a, trace, &events);
        covered[@backingInt(decoded.header.preparation)] += 1;
        if (decoded.header.preparation != .guest) continue;
        const forged = try a.dupe(u8, trace);
        defer a.free(forged);
        forged[interpreter_offset] = @backingInt(simulation.Interpreter.rewritten);
        events.clearRetainingCapacity();
        try std.testing.expectError(error.InvalidTrace, simulation.decode(a, forged, &events));
        forged[interpreter_offset] = trace[interpreter_offset];
        forged[preparation_offset] = preparation_count;
        try std.testing.expectError(error.InvalidTrace, simulation.decode(a, forged, &events));
        forged[preparation_offset] = trace[preparation_offset];
        forged[version_offset] = current_version + 1;
        try std.testing.expectError(error.InvalidTrace, simulation.decode(a, forged, &events));
        forged[version_offset] = current_version;
        try std.testing.expectError(
            error.InvalidTrace,
            simulation.decode(a, forged[0 .. forged.len - 1], &events),
        );
    }
    for (covered) |count| try std.testing.expect(count != 0);
}

test "generated residents satisfy every simulation law for pinned seeds and traces" {
    var interpreters = try simulation.Interpreters.init(a);
    defer interpreters.deinit(a);
    var kinds: [simulation.kind_count + 1]usize = @splat(0);
    var preparations: [preparation_count]usize = @splat(0);
    for (1..simulated_seeds + 1) |seed|
        try expectLawful(&interpreters, .{ .seed = seed }, &kinds, &preparations);
    for (simulation.defect_seeds) |seed|
        try expectLawful(&interpreters, .{ .seed = seed }, &kinds, &preparations);
    for (simulation.pinned_traces) |trace|
        try expectLawful(&interpreters, .{ .trace = trace }, &kinds, &preparations);
    std.debug.print("simulated events {any} preparations {any}\n", .{ kinds, preparations });
    for (kinds[0..simulation.kind_count]) |count| try std.testing.expect(count != 0);
    for (preparations) |count| try std.testing.expect(count != 0);
}
