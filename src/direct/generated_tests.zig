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
