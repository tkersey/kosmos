const std = @import("std");
const core = @import("../semantic/session.zig");
const capsule = @import("../semantic/capsule.zig");
const boundary = @import("../boundary/host.zig");
const w6 = @import("w6.zig");
const Host = w6.Public.Host;
const a = std.testing.allocator;
const unlimited = std.math.maxInt(usize);
const grant = 1 << 40;
const publications = 11;

const Claim = struct {
    expected: capsule.Reference,
    consumed: bool = false,

    fn take(
        context: *anyopaque,
        reference: capsule.Reference,
        record: capsule.Record,
        target: capsule.Reference,
    ) capsule.ClaimError!void {
        const self: *Claim = @ptrCast(@alignCast(context));
        if (self.consumed or !std.meta.eql(reference, self.expected) or
            !std.meta.eql(record.artifact, target)) return error.UnauthorizedCapsule;
        self.consumed = true;
    }
};

const History = struct {
    budget: core.AllocationBudget = .{ .parent = a, .limit = unlimited },
    resident: ?boundary.Resident = null,
    peak: u64 = 0,
    failed: bool = false,
    failed_work: u64 = 0,
    work: [publications]u64 = @splat(0),

    fn discard(self: *History, host: *Host) void {
        if (self.resident) |id| host.discardResident(id) catch @panic("lost W6 resident");
        self.resident = null;
    }

    fn start(self: *History, host: *Host, prepared: boundary.Prepared) !void {
        const result = w6.Public.Diagnostics.measure(.restore, .{
            host, prepared, self.budget.allocator(), w6.state, boundary.packaged_root, grant,
        });
        self.resident = try result.result;
        try std.testing.expectEqual(self.budget.peak, result.physical.allocation_peak_bytes.?);
    }

    fn restoreOuter(self: *History, host: *Host, prepared: boundary.Prepared) !void {
        const receipt = try host.publishCapsule(self.resident.?, a, .outer_execution, .{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        }, grant).result;
        defer a.free(receipt.capsule);
        var claim: Claim = .{ .expected = capsule.reference(receipt.capsule) };
        const verifier: capsule.Verifier = .{ .context = &claim, .claim = Claim.take };
        try host.transferCapsule(self.resident.?, receipt, .outer_execution);
        self.resident = null;
        self.resident = try host.restoreCapsule(
            prepared,
            self.budget.allocator(),
            receipt.capsule,
            verifier,
            null,
            .{},
            grant,
        ).result;
        try std.testing.expect(claim.consumed);
    }

    fn publish(
        self: *History,
        host: *Host,
        control: boundary.Control,
        index: usize,
        limit: usize,
    ) !w6.Published {
        self.budget.resetObservation();
        self.budget.limit = limit;
        const options: boundary.Publish = .{
            .quantum = w6.quantum,
            .checkpoint = .receipt,
            .base_transitions = grant,
        };
        const dest: boundary.Destination = .{ .encoded = a };
        const arguments = .{ host, self.resident.?, dest, control, options };
        var call = w6.Public.Diagnostics.measure(.publish, arguments);
        try std.testing.expectEqual(self.budget.peak, call.physical.allocation_peak_bytes.?);
        try std.testing.expectEqual(0, call.physical.discarded_transitions);
        try std.testing.expectEqual(0, call.physical.conversion_bytes);
        try std.testing.expectEqual(grant - call.work, call.remaining.?);
        const published = call.result catch |err| retry: {
            if (err != error.OutOfMemory) return err;
            try std.testing.expect(self.budget.failed and self.budget.required > limit);
            const physical = try w6.Public.Diagnostics.physical(host, self.resident.?);
            try std.testing.expectEqual(.base, physical.executor);
            self.failed = true;
            self.failed_work = @max(self.failed_work, call.work);
            self.budget.limit = unlimited;
            call = w6.Public.Diagnostics.measure(.publish, arguments);
            break :retry try call.result;
        };
        defer a.free(published.outcome.encoded);
        defer if (published.checkpoint) |receipt| self.budget.allocator().free(receipt.state);
        try std.testing.expectEqual(grant - call.work, call.remaining.?);
        self.work[index] = call.work;
        if (index != 0) self.peak = @max(self.peak, call.physical.allocation_peak_bytes.?);
        return .{
            .outcome = w6.sha256(published.outcome.encoded),
            .checkpoint = w6.sha256(if (published.checkpoint) |r| r.state else &.{}),
            .guest_work = published.guest_work,
        };
    }
};

const Measurements = struct {
    peaks: [2]u64,
    failed: [2]bool,
    failed_work: [2]u64,
    work: [2][publications]u64,
};

fn histories(
    host: *Host,
    prepared: boundary.Prepared,
    reference: *const core.Prepared,
    limit: usize,
) !Measurements {
    var oracle: w6.Publisher = .{
        .allocator = a,
        .resident = try core.Resident.restore(a, reference, w6.state),
    };
    defer oracle.deinit();
    defer oracle.resident.discard();
    var cases: [2]History = .{ .{}, .{} };
    defer for (&cases) |*item| item.discard(host);
    for (&cases) |*item| try item.start(host, prepared);
    for (0..publications) |at| {
        if (at == 1) try cases[1].restoreOuter(host, prepared);
        const ceiling = if (at == 0) unlimited else limit;
        const first = try cases[0].publish(host, oracle.control, at, ceiling);
        const second = try cases[1].publish(host, oracle.control, at, ceiling);
        const expected = try oracle.publish(a);
        try std.testing.expectEqual(expected, first);
        try std.testing.expectEqual(expected, second);
        try std.testing.expectEqual(oracle.finished, at + 1 == publications);
    }
    return .{
        .peaks = .{ cases[0].peak, cases[1].peak },
        .failed = .{ cases[0].failed, cases[1].failed },
        .failed_work = .{ cases[0].failed_work, cases[1].failed_work },
        .work = .{ cases[0].work, cases[1].work },
    };
}

test "W6 outer restoration preserves metered publications across physical capacity failures" {
    const host = try Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("busy W6 capacity Host");
    const prepared = try w6.prepareLane(host, a, w6.image, .base);
    defer host.releasePrepared(prepared) catch @panic("lost W6 preparation");
    var reference = try core.Prepared.initRealization(a, w6.image, .core);
    defer reference.deinit();
    reference.force_base = true;
    const baseline = try histories(host, prepared, &reference, unlimited);
    try std.testing.expectEqual([2]bool{ false, false }, baseline.failed);
    try std.testing.expect(baseline.peaks[0] != baseline.peaks[1]);
    const historical = 11_000_000;
    const fixed = try histories(host, prepared, &reference, historical);
    try std.testing.expectEqual(baseline.work, fixed.work);
    const low = @min(baseline.peaks[0], baseline.peaks[1]);
    const high = @max(baseline.peaks[0], baseline.peaks[1]);
    const straddles = low <= historical and historical < high;
    const limit = if (straddles) historical else low + (high - low) / 2;
    const matched = if (straddles) fixed else try histories(
        host,
        prepared,
        &reference,
        @intCast(limit),
    );
    try std.testing.expectEqual(baseline.work, matched.work);
    for (baseline.peaks, matched.failed) |peak, failed| try std.testing.expectEqual(
        peak > limit,
        failed,
    );
    try std.testing.expect(@max(matched.failed_work[0], matched.failed_work[1]) > 0);
    std.debug.print("W6 capacity peaks={any} fixed_failures={any} limit={d} prefix={any}\n", .{
        baseline.peaks, fixed.failed, limit, matched.failed_work,
    });
}
