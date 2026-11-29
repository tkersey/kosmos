// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const boundary = @import("../boundary/host.zig");
const w6 = @import("../compiled/w6.zig");
const a = std.testing.allocator;
const protocol = data.invocation;
const owned = @embedFile("../../test/direct/cleanup-disposal-owned.bpi3");
const failed = @embedFile("../../test/direct/cleanup-owned-fail.bpi3");
const yielded = @embedFile("../../test/direct/cleanup-owned-yield-twice.bpi3");
const old_capture = @embedFile("../../test/direct/cleanup-captured-8.1.0.pst3");
const resumed = [8]u8{ 42, 0, 0, 0, 0, 0, 0, 0 } ++ .{2} ++
    [8]u8{ 3, 0, 0, 0, 0, 0, 0, 0 } ++ [8]u8{ 7, 0, 0, 0, 0, 0, 0, 0 };
const completed = [8]u8{ 3, 0, 0, 0, 0, 0, 0, 0 } ++ .{3} ++
    [8]u8{ 3, 0, 0, 0, 0, 0, 0, 0 } ++ [8]u8{ 7, 0, 0, 0, 0, 0, 0, 0 } ++
    [8]u8{ 99, 0, 0, 0, 0, 0, 0, 0 };

const Case = struct {
    image: []const u8,
    result: enum { completed, failed, cancelled },
    yields: usize = 0,
    cancel_at: ?usize = null,
    cancel_on_capture: bool = false,
    value: []const u8 = &completed,
    requests: usize = 0,
    start: ?[]const u8 = null,
    marker: bool = false,
};

const Result = struct { digest: [32]u8, captured_cuts: usize, marked_cuts: usize };

const Trace = struct {
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    yields: usize = 0,
    requests: usize = 0,
    captures: usize = 0,
    cancelled: bool = false,
    markers: usize = 0,
    reply: ?[]u8 = null,
    switched: ?[]u8 = null,

    fn field(self: *Trace, bytes: []const u8) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, bytes.len, .little);
        self.hash.update(&length);
        self.hash.update(bytes);
    }

    fn next(self: *Trace, case: Case, outcome: protocol.Outcome) !?protocol.Control {
        if (self.reply) |bytes| a.free(bytes);
        self.reply = null;
        switch (outcome) {
            .progressed => {
                if (case.cancel_on_capture and !self.cancelled and self.captures != 0) {
                    self.cancelled = true;
                    return .{ .cancel = .{ .text = "stop" } };
                }
                return .none;
            },
            .yielded => {
                self.yields += 1;
                if (case.cancel_at == self.yields) return .{ .cancel = .{ .text = "stop" } };
                return .resume_yield;
            },
            .requested => |event| {
                self.requests += 1;
                var request = try protocol.decode(protocol.Request, a, event.request);
                defer request.deinit();
                try std.testing.expectEqualStrings(
                    "fuzz/finalize",
                    request.value.binding.semantic_identity,
                );
                self.reply = try protocol.encodeOwned(protocol.Result, a, .{
                    .request_identity = request.value.request_identity,
                    .value = &.{},
                });
                return .{ .reply = self.reply.? };
            },
            .completed => |value| {
                try std.testing.expectEqual(.completed, case.result);
                try std.testing.expectEqualSlices(u8, case.value, value);
            },
            .failed => |failure| {
                try std.testing.expectEqual(.failed, case.result);
                try std.testing.expectEqual(0, failure.value.len);
                try std.testing.expectEqualSlices(u8, &.{ 1, 0 }, failure.cleanup_failures);
                try std.testing.expect(failure.cancellation == null);
            },
            .cancelled => |cancel| {
                try std.testing.expectEqual(.cancelled, case.result);
                try std.testing.expectEqualStrings("stop", cancel.reason.text);
                try std.testing.expectEqualSlices(u8, &.{0}, cancel.cleanup_failures);
            },
            else => return error.UnexpectedOutcome,
        }
        try std.testing.expectEqual(case.yields, self.yields);
        try std.testing.expectEqual(case.requests, self.requests);
        try std.testing.expect(self.captures != 0);
        if (case.marker) try std.testing.expect(self.markers != 0);
        return null;
    }

    fn countOwners(
        self: *Trace,
        bytes: []const u8,
        prepared: boundary.Prepared,
        host: *w6.Public.Host,
    ) !bool {
        var graph = try data.state_image.decodeGraphBorrowed(a, bytes, .{});
        defer graph.deinit();
        const state = graph.state;
        var captured = false;
        var marked = false;
        for (state.nodes, 0..) |node, index| switch (node.record) {
            .one_shot => |token| {
                var cursor = token.capture;
                for (0..state.nodes.len) |_| {
                    const ref = cursor orelse break;
                    if (ref.id == token.delimiter.id) break;
                    const frame = state.nodes[ref.id].record;
                    if (frame == .cleanup_return) {
                        captured = true;
                        break;
                    }
                    cursor = @import("resumption.zig").frameParent(frame);
                }
            },
            .cleanup_return => |owner| {
                const parent = owner.parent orelse continue;
                if (state.nodes[parent.id].record != .disposal_return) continue;
                if (self.markers == 0) try checkMarker(state, index, host, prepared);
                marked = true;
            },
            else => {},
        };
        self.captures += @intFromBool(captured);
        self.markers += @intFromBool(marked);
        return captured or marked or state.status == .unwinding;
    }
};

fn run(case: Case, lane: w6.Lane, restore: bool) !Result {
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    const prepared = try w6.prepareLane(host, a, case.image, lane);
    defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
    var resident: ?boundary.Resident = if (case.start) |state|
        try host.restore(prepared, a, state)
    else
        try host.start(prepared, a, &.{});
    defer if (resident) |live|
        host.discardResident(live) catch |err| std.debug.panic("{t}", .{err});
    var control: protocol.Control = .none;
    var trace: Trace = .{};
    defer if (trace.reply) |bytes| a.free(bytes);
    defer if (trace.switched) |bytes| a.free(bytes);
    for (0..256) |_| {
        const pubn = try host.publish(resident.?, .{ .encoded = a }, control, .{
            .quantum = 1,
            .checkpoint = .receipt,
        });
        defer a.free(pubn.outcome.encoded);
        const cut = pubn.checkpoint orelse return error.MissingCheckpoint;
        defer a.free(cut.state);
        if (trace.switched) |bytes| {
            try std.testing.expectEqualSlices(u8, bytes, cut.state);
            a.free(bytes);
            trace.switched = null;
        }
        const frontier = try trace.countOwners(cut.state, prepared, host);
        const physical = try w6.Public.Diagnostics.physical(host, resident.?);
        try std.testing.expectEqualStrings(@tagName(lane), @tagName(physical.executor));
        if (lane == .compiled) try std.testing.expect(physical.segments != 0);
        trace.field(pubn.outcome.encoded);
        trace.field(cut.state);
        trace.field(&std.mem.toBytes(std.mem.nativeToLittle(u64, pubn.guest_work)));
        var parsed = try protocol.decode(protocol.Outcome, a, pubn.outcome.encoded);
        defer parsed.deinit();
        control = try trace.next(case, parsed.value) orelse return .{
            .digest = trace.hash.finalResult(),
            .captured_cuts = trace.captures,
            .marked_cuts = trace.markers,
        };
        if (frontier and lane == .compiled)
            trace.switched = try forcedBaseSuccessor(host, prepared, cut.state, control);
        if (restore) {
            try host.transferCheckpoint(resident.?, cut);
            resident = null;
            resident = try host.restore(prepared, a, cut.state);
        }
    }
    return error.TooManyCuts;
}

fn forcedBaseSuccessor(
    host: *w6.Public.Host,
    prepared: boundary.Prepared,
    state: []const u8,
    control: protocol.Control,
) ![]u8 {
    const resident = try host.restore(prepared, a, state);
    defer host.discardResident(resident) catch |err| std.debug.panic("{t}", .{err});
    try host.beginAdvance(resident, control, 1);
    var progress = try host.pump(resident, 1);
    const physical = try w6.Public.Diagnostics.physical(host, resident);
    try std.testing.expectEqual(.base, physical.executor);
    for (0..256) |_| switch (progress) {
        .cut => return host.checkpoint(resident, a),
        .suspended => progress = try host.pump(resident, 65536),
        else => return error.UnexpectedPump,
    };
    return error.TooManyPumps;
}

fn checkMarker(
    state: data.process_state.State,
    owner_index: usize,
    host: *w6.Public.Host,
    prepared: boundary.Prepared,
) !void {
    const nodes = try a.dupe(data.process_state.Node, state.nodes);
    defer a.free(nodes);
    const owner = &nodes[owner_index].record.cleanup_return;
    const ref = owner.parent.?;
    const marker = &nodes[ref.id].record.disposal_return;
    try std.testing.expectEqual(0, marker.values.len);
    const saved = nodes[owner.exit.id].record.exit;
    try std.testing.expect(saved.stop == null and saved.outer == null);
    var altered = state;
    altered.nodes = nodes;
    owner.parent = marker.parent;
    try rejectedMarker(host, prepared, altered);
    owner.parent = ref;
    const schema = marker.schema;
    marker.schema = 0;
    try rejectedMarker(host, prepared, altered);
    marker.schema = schema;
    marker.values = &.{.{ .schema = 0, .body = .{ .scalar = @splat(0) } }};
    try rejectedMarker(host, prepared, altered);
}

fn rejectedMarker(
    host: *w6.Public.Host,
    prepared: boundary.Prepared,
    state: data.process_state.State,
) !void {
    const bytes = try data.state_image.emit(a, state);
    defer a.free(bytes);
    const result = host.restore(prepared, a, bytes);
    if (result) |live| {
        try host.discardResident(live);
        return error.AcceptedInvalidMarker;
    } else |err| {
        try std.testing.expect(err == error.InvalidInput or err == error.InvalidState);
    }
}

fn rejectSpuriousMarker(
    host: *w6.Public.Host,
    prepared: boundary.Prepared,
    captured: data.process_state.State,
) !void {
    var state = captured;
    const saved = state.roots.exit.?;
    state.roots.exit = null;
    const nodes = try a.alloc(data.process_state.Node, state.nodes.len + 1);
    defer a.free(nodes);
    @memcpy(nodes[0..state.nodes.len], state.nodes);
    for (nodes[0..state.nodes.len]) |*node| {
        if (node.record != .cleanup_return or node.record.cleanup_return.exit.id != saved.id)
            continue;
        const frame = &node.record.cleanup_return;
        const schema = for (state.nodes) |candidate| {
            if (candidate.record == .one_shot) break candidate.record.one_shot.schema;
        } else return error.MissingResumption;
        nodes[state.nodes.len] = .{ .record = .{ .disposal_return = .{
            .schema = schema,
            .parent = frame.parent,
        } } };
        frame.parent = .{ .id = state.nodes.len };
        state.nodes = nodes;
        return rejectedMarker(host, prepared, state);
    }
    return error.MissingCleanup;
}

test "running cleanup transfers its owned result and settles its oracle outcome at every cut" {
    const cases = [_]Case{
        .{ .image = owned, .result = .completed },
        .{ .image = failed, .result = .failed },
        .{ .image = yielded, .result = .completed, .yields = 2 },
        .{ .image = yielded, .result = .cancelled, .cancel_on_capture = true },
        .{ .image = yielded, .result = .cancelled, .yields = 1, .cancel_at = 1 },
        .{ .image = yielded, .result = .cancelled, .yields = 2, .cancel_at = 2 },
    };
    for (cases) |case| {
        const expected = try run(case, .base, false);
        for ([_]w6.Lane{ .compiled, .direct }) |lane| {
            const actual = try run(case, lane, true);
            try std.testing.expectEqual(expected, actual);
        }
    }
}

test "8.1.0 captured cleanup on the live exit chain is invalid input to restore" {
    const guest = try data.program_image.Admitted.decode(a, owned);
    defer guest.deinit();
    var state = try data.state_image.decodeGraph(a, old_capture);
    defer state.deinit();
    const admission = data.state_admission.validateAdmitted(a, guest, state.state);
    try std.testing.expectError(error.CapturedExitOnLiveChain, admission);
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 2, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{t}", .{err});
    for (std.meta.tags(w6.Lane)) |lane| {
        const prepared = try w6.prepareLane(host, a, owned, lane);
        defer host.releasePrepared(prepared) catch |err| std.debug.panic("{t}", .{err});
        try std.testing.expectError(error.InvalidInput, host.restore(prepared, a, old_capture));
        try rejectSpuriousMarker(host, prepared, state.state);
    }
}

test "stopless captured cancellation restores and its disposal marks the owning return" {
    var graph = try data.state_image.decodeGraph(a, old_capture);
    defer graph.deinit();
    graph.state.roots.exit = null;
    const bytes = try data.state_image.emit(a, graph.state);
    defer a.free(bytes);
    const case: Case = .{ .image = owned, .result = .cancelled, .start = bytes, .marker = true };
    const expected = try run(case, .base, false);
    for ([_]w6.Lane{ .compiled, .direct }) |lane| {
        try std.testing.expectEqual(expected, try run(case, lane, true));
    }
}

test "generated running cleanups settle resume injection reinstall and request at admitted cuts" {
    const generated = @import("fuzz.zig").cleanup_generator;
    const Row = struct {
        action: generated.Action,
        pause: generated.Pause,
        cancel_at: ?usize = null,
        cancel_on_capture: bool = false,
    };
    const rows = [_]Row{
        .{ .action = .resume_value, .pause = .none },
        .{ .action = .inject, .pause = .yields },
        .{ .action = .reinstall, .pause = .none },
        .{ .action = .dispose, .pause = .request },
        .{ .action = .fail, .pause = .yields },
        .{ .action = .shallow_fail, .pause = .yields, .cancel_on_capture = true },
        .{ .action = .reinstall, .pause = .yields, .cancel_at = 1 },
        .{ .action = .reinstall, .pause = .yields, .cancel_at = 2 },
    };
    var captures: usize = 0;
    var outcomes = std.enums.EnumArray(@FieldType(Case, "result"), usize).initFill(0);
    for (rows) |row| {
        const image = try generated.generate(a, row.action, row.pause);
        defer a.free(image);
        const cancelled = row.cancel_on_capture or row.cancel_at != null;
        const case: Case = .{
            .image = image,
            .result = if (cancelled) .cancelled else if (row.action == .fail) .failed else .completed,
            .value = if (row.action == .dispose) &completed else &resumed,
            .requests = @intFromBool(row.pause == .request),
            .yields = if (row.cancel_on_capture or row.pause != .yields) 0 else row.cancel_at orelse 2,
            .cancel_at = row.cancel_at,
            .cancel_on_capture = row.cancel_on_capture,
        };
        const expected = try run(case, .base, false);
        captures += expected.captured_cuts;
        outcomes.getPtr(case.result).* += 1;
        try std.testing.expectEqual(expected, try run(case, .direct, true));
    }
    std.debug.print("generated cleanup programs {d}, captured cuts {d}, outcomes {any}\n", .{
        rows.len,
        captures,
        outcomes.values,
    });
}
