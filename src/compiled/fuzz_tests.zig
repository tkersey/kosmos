const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const profile = @import("../base/profile.zig");
const fuzz = @import("fuzz.zig");
const a = std.testing.allocator;

fn checkCuts(tally: fuzz.Tally, mode: []const u8) !void {
    try std.testing.expect(tally.cut_trials != 0);
    std.debug.print("compiled differential {s}: {d} allocation/fuel trials\n", .{
        mode, tally.cut_trials,
    });
}

pub const pinned_programs = 4096;

test "4096 differential seeds cover the permitted opcodes, terminators and schema tags" {
    var tally: fuzz.Tally = .{};
    for (0..pinned_programs) |seed| try fuzz.differential(a, seed, .{}, .{}, &tally);
    try std.testing.expectEqual(@as(u64, pinned_programs), tally.programs);
    try checkCuts(tally, "native");
    for (std.meta.tags(p.Opcode)) |opcode|
        try std.testing.expectEqual(
            profile.permitsOpcode(opcode),
            tally.coverage.opcodes.contains(opcode),
        );
    for (std.meta.tags(p.TerminatorTag)) |tag|
        try std.testing.expectEqual(
            profile.permitsTerminator(tag),
            tally.coverage.terminators.contains(tag),
        );
    for (std.meta.tags(p.SchemaTag)) |tag|
        try std.testing.expectEqual(
            profile.permitsSchema(tag),
            tally.coverage.schemas.contains(tag),
        );
    try std.testing.expect(tally.completed != 0 and tally.failed != 0);
    try std.testing.expect(tally.fuel_cuts != 0);
    try std.testing.expect(tally.requests != 0 and tally.yields != 0);
    const slices = &tally.coverage.slices;
    try std.testing.expectEqual(fuzz.slice_pairs, slices.covered(.executed).count());
    try expectCompleted(slices, .{
        &.{ .bytes, .bounded_bytes, .bounded_text, .array },
        &.{ .bytes, .text, .bounded_bytes },
        &.{ .bytes, .text, .bounded_bytes, .bounded_text },
        &.{ .bytes, .text },
        &.{ .text, .bounded_bytes, .bounded_text },
    });
    try std.testing.expectEqual(fuzz.slice_pairs, slices.covered(.faulted).count());
}

fn expectCompleted(
    slices: *const fuzz.Slices,
    targets: [fuzz.slice_kinds][]const fuzz.SliceKind,
) !void {
    const covered = slices.covered(.completed);
    for (std.meta.tags(fuzz.SliceKind), targets) |origin, row| for (row) |target| {
        try std.testing.expect(covered.isSet(origin.pair(target)));
    };
}

test "1024 differential seeds agree with instruction classes forced generic" {
    var tally: fuzz.Tally = .{};
    const programs = pinned_programs / 4;
    for (0..programs) |seed| try fuzz.differential(a, seed, .{}, .{ .generic = true }, &tally);
    try std.testing.expectEqual(@as(u64, programs), tally.programs);
    try checkCuts(tally, "generic");
}

test "generated sequence updates and integer conversions agree under both dispatch modes" {
    const settings: generate.Settings = .{ .update_edges = true };
    for ([_]bool{ false, true }) |generic| {
        const kci = @import("kci.zig");
        const observation = @import("engine.zig").Test;
        var hits: [kci.handler_pairs.len]u64 = @splat(0);
        observation.hits = &hits;
        defer observation.hits = null;
        var tally: fuzz.Tally = .{};
        const limits: fuzz.Limits = .{ .generic = generic };
        for (0..128) |seed| try fuzz.differential(a, seed, settings, limits, &tally);
        for ([_]p.Opcode{ .sequence_set, .sequence_pop, .sequence_pop_last, .integer_convert }) |op|
            try std.testing.expect(tally.coverage.opcodes.contains(op));
        for ([_]kci.Code{ .sequence_set, .sequence_pop, .integer_convert }) |code| {
            var count: u64 = 0;
            for (kci.handler_pairs, hits) |pair, n| {
                if (pair.code == code and pair.class != .generic) count += n;
            }
            try std.testing.expectEqual(!generic, count != 0);
        }
        try std.testing.expect(tally.completed != 0 and tally.failed != 0);
        try std.testing.expect(tally.cut_trials != 0);
    }
}

test "4096 differential seeds agree with straight edge transfers disabled" {
    var tally: fuzz.Tally = .{};
    const scratch: fuzz.Limits = .{ .scratch = true };
    for (0..pinned_programs) |seed| try fuzz.differential(a, seed, .{}, scratch, &tally);
    try checkCuts(tally, "scratch");
    try std.testing.expectEqual(@as(u64, pinned_programs), tally.programs);
}

pub const pinned_sessions = 1024;

test "session seeds with the blob kernel execute all slice pairs" {
    const consecutive = 4096;
    const additional = [_]u64{
        4433, 4646, 6460, 7414, 8047, 8406, 10810, 11043, 12507, 14247, 22737,
    };
    const settings: generate.Settings = .{ .blob_kernel = true };
    var tally: fuzz.Sessions = .{};
    for (0..consecutive) |seed| try fuzz.sessions(a, seed, settings, &tally);
    for (additional) |seed| try fuzz.sessions(a, seed, settings, &tally);
    try std.testing.expectEqual(consecutive + additional.len, tally.sessions);
    try std.testing.expectEqual(fuzz.slice_pairs, tally.slices.covered(.executed).count());
    try std.testing.expectEqual(fuzz.slice_pairs, tally.slices.covered(.faulted).count());
    var completed: std.StaticBitSet(fuzz.slice_pairs) = .full;
    completed.unset(fuzz.SliceKind.bounded_bytes.pair(.array));
    try std.testing.expect(completed.subsetOf(tally.slices.covered(.completed)));
}

test "1024 session seeds exercise refusal, capacity, rollback and reoptimization" {
    var tally: fuzz.Sessions = .{};
    for (0..pinned_sessions) |seed| try fuzz.sessions(a, seed, .{}, &tally);
    try std.testing.expectEqual(@as(u64, pinned_sessions), tally.sessions);
    try std.testing.expect(tally.refused != 0 and tally.replies_refused != 0);
    try std.testing.expect(tally.budgeted != 0 and tally.deopts != 0 and tally.reopts != 0);
    try std.testing.expect(tally.reopt_begins != 0 and tally.reopt_blocked != 0);
    try std.testing.expect(tally.reopt_kept != 0 and tally.reopt_metered != 0);
    try std.testing.expect(tally.reopt_bounded != 0 and tally.reopt_unbounded != 0);
    try std.testing.expectEqual(tally.reopt_begins, tally.reopt_bounded + tally.reopt_unbounded);
    try std.testing.expectEqual(tally.reopt_blocked, tally.reopt_kept);
    try std.testing.expect(tally.start_capacity != 0 and tally.capacity != 0);
    try std.testing.expect(tally.rungs != 0 and tally.rollbacks != 0 and tally.poisoned != 0);
    try std.testing.expect(tally.residue != 0 and tally.residue_pinned != 0);
    try std.testing.expect(tally.swept != 0 and tally.ratio.samples != 0);
    try std.testing.expect(tally.balanced != 0);
    const later = tally.later.outside;
    try std.testing.expect(later.restore != 0 and later.materialize != 0);
}

const admission_pins = [_]u64{ 2, 23 };
const tail_bridge_pins = [_]u64{ 19240, 627519, 745301, 789133 };
const capacity_pins = [_]u64{ 0, 3, 4, 7, 29, 357 };

test "seeds 2 and 23 record two start refusals" {
    var tally: fuzz.Sessions = .{};
    for (admission_pins) |seed| try fuzz.sessions(a, seed, .{}, &tally);
    try std.testing.expectEqual(@as(u64, admission_pins.len), tally.refused);
}

test "seven argument defects each have a matching start refusal in 64 seeds" {
    const kinds = [_]generate.Defect{
        .vector_maximum, .count_bound, .blob_maximum, .boolean, .enumeration, .trailing, .truncated,
    };
    for (kinds) |defect| {
        var refused: usize = 0;
        for (0..refusal_seeds) |seed| {
            if (try fuzz.refusal(a, seed, defect)) |_| refused += 1;
        }
        try std.testing.expect(refused != 0);
    }
}

const refusal_seeds = 64;
const generate = @import("generate.zig");

test "four pinned sessions record at least one reoptimization" {
    var tally: fuzz.Sessions = .{};
    for (tail_bridge_pins) |seed| try fuzz.sessions(a, seed, .{}, &tally);
    try std.testing.expectEqual(@as(u64, tail_bridge_pins.len), tally.sessions);
    try std.testing.expect(tally.reopts != 0);
}

const poisoning_pins = [_]u64{ 18, 42 };

test "seeds 18 and 42 record two sessions and at least two poisonings" {
    var tally: fuzz.Sessions = .{};
    for (poisoning_pins) |seed| try fuzz.sessions(a, seed, .{}, &tally);
    try std.testing.expectEqual(@as(u64, poisoning_pins.len), tally.sessions);
    try std.testing.expect(tally.poisoned >= poisoning_pins.len);
}

const later_pins = [_]u64{18};

test "seed 18 records shed failures inside transactions and zero outside" {
    var tally: fuzz.Sessions = .{};
    for (later_pins) |seed| try fuzz.sessions(a, seed, .{}, &tally);
    const outside = tally.later.outside;
    try std.testing.expect(outside.conversion != 0 and outside.restore != 0);
    try std.testing.expect(outside.materialize != 0 and outside.base != 0);
    try std.testing.expect(tally.later.inside.shed != 0 and outside.shed == 0);
    const committed = tally.later.committed;
    try std.testing.expect(committed.conversion != 0 and committed.shed != 0);
    try std.testing.expect(committed.restore != 0 and committed.base != 0);
    try std.testing.expect(tally.later.absorbed != 0);
}

test "six pinned sessions record start capacity, capacity, residue, pinned residue and sweeps" {
    var tally: fuzz.Sessions = .{};
    for (capacity_pins) |seed| try fuzz.sessions(a, seed, .{}, &tally);
    try std.testing.expectEqual(@as(u64, capacity_pins.len), tally.sessions);
    try std.testing.expect(tally.start_capacity != 0 and tally.capacity != 0);
    try std.testing.expect(tally.residue != 0 and tally.residue_pinned != 0 and tally.swept != 0);
}

const translation_pins = [_]u64{4148};

test "seed 4148 records one differential program and one session" {
    var programs: fuzz.Tally = .{};
    var tally: fuzz.Sessions = .{};
    for (translation_pins) |seed| {
        try fuzz.differential(a, seed, .{}, .{}, &programs);
        try fuzz.sessions(a, seed, .{}, &tally);
    }
    try std.testing.expectEqual(@as(u64, translation_pins.len), programs.programs);
    try std.testing.expectEqual(@as(u64, translation_pins.len), tally.sessions);
}

const sizing_pins = [_]u64{ 1851, 3811, 50520, 51510 };

test "four sizing seeds each reoptimize and block, and seed 6735 reoptimizes without a block" {
    for (sizing_pins) |seed| {
        var tally: fuzz.Sessions = .{};
        try fuzz.sessions(a, seed, .{}, &tally);
        try std.testing.expectEqual(@as(u64, 1), tally.sessions);
        try std.testing.expect(tally.reopts != 0 and tally.reopt_blocked != 0);
    }
    var source: fuzz.Sessions = .{};
    try fuzz.sessions(a, 6735, .{}, &source);
    try std.testing.expectEqual(@as(u64, 1), source.reopts);
    try std.testing.expectEqual(@as(u64, 0), source.reopt_blocked);
}
