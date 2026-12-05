// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const oracle = @import("oracle.zig");
const realization = @import("semantic/realization.zig");

pub const hooks = [_]usize{ 0, 3 };
pub const quanta = [_]u64{ 1, 64, 256 };

pub fn run(
    a: std.mem.Allocator,
    prepared: *@import("semantic/session.zig").Prepared,
    case: oracle.Case,
    hook: usize,
    quantum: u64,
    coverage: *oracle.Coverage,
    raw: *std.Io.Writer,
) !oracle.Row {
    const sampled = std.mem.indexOfScalar(usize, &hooks, hook) != null and
        std.mem.indexOfScalar(u64, &quanta, quantum) != null;
    var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
    if (sampled) realization.Test.projections = &hash;
    defer realization.Test.projections = null;
    const row = try oracle.drive(a, prepared, case, hook, quantum, coverage, null);
    if (sampled) try raw.print("{s} {d} {d} {d} {x}\n", .{
        case.name, hook, quantum, row.cuts, hash.finalResult(),
    });
    return row;
}

pub fn writeStorage(
    a: std.mem.Allocator,
    writer: *std.Io.Writer,
    executor: oracle.Executor,
) !void {
    var corpus = try oracle.Corpus.init(a);
    defer corpus.deinit();
    const hook = 2;
    const quantum = 65;
    var runtime = try oracle.buildRuntime(a, oracle.hooks[hook]);
    defer runtime.deinit();
    var rejected: usize = 0;
    var yielded: usize = 0;
    for (corpus.cases) |case| {
        var prepared = try @import("semantic/session.zig").Prepared.initWithRuntime(
            a,
            case.image,
            &runtime,
        );
        defer prepared.deinit();
        if (executor == .compiled) {
            try prepared.selectCompiled(a);
            if (prepared.selection() != .compiled) return error.CompiledUnavailable;
        }
        for ([_]bool{ false, true }) |interrupt| {
            var command: oracle.Interrupt = .{};
            var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
            realization.Test.projections = &hash;
            defer realization.Test.projections = null;
            const row = try oracle.drive(a, &prepared, case, hook, quantum, null, if (interrupt)
                &command
            else
                null);
            const schedule = if (interrupt) switch (command.at orelse continue) {
                .request => blk: {
                    rejected += 1;
                    break :blk "reject-cancel";
                },
                .yield => blk: {
                    yielded += 1;
                    break :blk "yield-cancel";
                },
            } else "run";
            try writer.print("{s} {d} {d} {s} {d} {x}\n", .{
                case.name, hook, quantum, schedule, row.cuts, hash.finalResult(),
            });
        }
    }
    if (rejected == 0 or yielded == 0) return error.MissingCommand;
}
