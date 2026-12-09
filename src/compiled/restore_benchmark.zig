// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const compiled = @import("session.zig");
const core = @import("../semantic/session.zig");
const driver = @import("../semantic/driver.zig");
const projection = @import("../semantic/projection.zig");
const service = @import("../semantic/service.zig");
const trusted = @import("../semantic/trusted.zig");

pub const Phases = struct {
    checkpoint_decode_ns: u64,
    checkpoint_admit_ns: u64,
    initial_arguments_ns: u64,
    hydrate_to_bridge_ns: u64,
    bridge_event_ns: u64,
};

fn elapsed(start: std.Io.Timestamp, stop: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(stop).nanoseconds);
}

pub fn phases(
    io: std.Io,
    a: std.mem.Allocator,
    prepared: *const core.Prepared,
    checkpoint: []const u8,
) !Phases {
    const clock = std.Io.Clock.awake;
    const runtime = try trusted.view(&prepared.runtime);
    const guest = try prepared.guest.admitted();
    const plan = try prepared.executor();
    const code = plan.code orelse return error.MissingPlan;
    const started = clock.now(io);
    var state = try data.state_image.decodeGraph(a, checkpoint);
    defer state.deinit();
    const decoded = clock.now(io);
    const initial: service.Initial = .{ .state = state.state };
    try driver.admitInitial(a, guest, initial);
    const admitted = clock.now(io);
    const input = try projection.encode(service.Initial, a, initial);
    defer a.free(input);
    const image = runtime.executable();
    const effects = runtime.bridge();
    var outer = if (plan.binding) |binding|
        try compiled.Session.startBound(a, code, image, input, effects, binding, .ahead)
    else
        try compiled.Session.start(a, code, image, input, effects, false, .{}, .ahead);
    defer outer.deinit();
    const ready = clock.now(io);
    const outcome = try outer.run(null);
    const bridged = clock.now(io);
    if (outcome != .requested or outcome.requested.effect != 0 or outer.segments == 0)
        return error.MissingInitialBridge;
    const encoded = try outer.bytes(&outcome.requested.payload);
    var event = try projection.decode(service.Event, a, encoded);
    defer event.deinit();
    if (event.value != .cut or event.value.cut.guest_work != 0 or
        event.value.cut.status != state.state.status) return error.WrongInitialCut;
    return .{
        .checkpoint_decode_ns = elapsed(started, decoded),
        .checkpoint_admit_ns = elapsed(decoded, admitted),
        .initial_arguments_ns = elapsed(admitted, ready),
        .hydrate_to_bridge_ns = elapsed(ready, bridged),
        .bridge_event_ns = elapsed(bridged, clock.now(io)),
    };
}
