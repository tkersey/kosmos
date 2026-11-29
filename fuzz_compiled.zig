// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const fuzz = @import("src/compiled/fuzz.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.Usage;
    const first = try std.fmt.parseInt(u64, args[1], 10);
    const count = try std.fmt.parseInt(u64, args[2], 10);
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    var tally: fuzz.Tally = .{};
    var alternate: fuzz.Tally = .{};
    var sessions: fuzz.Sessions = .{};
    const started = std.Io.Clock.awake.now(init.io);
    for (first..first + count) |seed| {
        try fuzz.differential(safe.allocator(), seed, .{}, .{}, &tally);
        if (seed % 16 == 0) {
            try fuzz.differential(safe.allocator(), seed, .{}, .{ .scratch = true }, &alternate);
            try fuzz.differential(safe.allocator(), seed, .{}, .{ .generic = true }, &alternate);
        }
        try fuzz.sessions(safe.allocator(), seed, .{}, &sessions);
    }
    const elapsed: u64 = @intCast(started.durationTo(std.Io.Clock.awake.now(init.io)).nanoseconds);
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try std.json.Stringify.value(.{
        .first = first,
        .count = count,
        .programs = tally.programs,
        .alternate_programs = alternate.programs,
        .completed = tally.completed,
        .failed = tally.failed,
        .requests = tally.requests,
        .yields = tally.yields,
        .deferred = tally.deferred,
        .errors = tally.errors,
        .transitions = tally.transitions,
        .in_place = tally.in_place,
        .copied = tally.copied,
        .shells = tally.shells,
        .opcodes = tally.coverage.opcodes.count(),
        .terminators = tally.coverage.terminators.count(),
        .schemas = tally.coverage.schemas.count(),
        .sessions = sessions.sessions,
        .refused = sessions.refused,
        .replies_refused = sessions.replies_refused,
        .session_events = sessions.events,
        .budgeted = sessions.budgeted,
        .start_capacity = sessions.start_capacity,
        .capacity = sessions.capacity,
        .rungs = sessions.rungs,
        .rollbacks = sessions.rollbacks,
        .poisoned = sessions.poisoned,
        .residue = sessions.residue,
        .residue_pinned = sessions.residue_pinned,
        .swept = sessions.swept,
        .deopts = sessions.deopts,
        .reopts = sessions.reopts,
        .reopt_begins = sessions.reopt_begins,
        .reopt_blocked = sessions.reopt_blocked,
        .reopt_metered = sessions.reopt_metered,
        .reopt_bounded = sessions.reopt_bounded,
        .reopt_unbounded = sessions.reopt_unbounded,
        .reopt_kept = sessions.reopt_kept,
        .ratio_samples = sessions.ratio.samples,
        .ratio_minimum = if (sessions.ratio.samples == 0) null else sessions.ratio.minimum,
        .ratio_geometric_mean = sessions.ratio.geometricMean(),
        .ratio_maximum = sessions.ratio.maximum,
        .later = sessions.later,
        .elapsed_ns = elapsed,
    }, .{}, &stdout.interface);
    try stdout.interface.writeByte('\n');
    try stdout.interface.flush();
}
