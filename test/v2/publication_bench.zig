const std = @import("std");
const horos = @import("horos");
const kosmos = @import("../../src/root.zig");
const Budget = @import("../../src/interpreter_v2/allocation_budget.zig").Budget;
const Host = kosmos.Host;
const data = horos.data;

fn program(a: std.mem.Allocator, external: bool) ![]u8 {
    if (!external) {
        const bytes = try a.alloc(u8, 52);
        _ = try std.fmt.hexToBytes(
            bytes,
            "41424c5f4250493303000000200000000000000001000001020a000000010000" ++
                "0100010000020000070100000000000000000000",
        );
        return bytes;
    }
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const bytes = try b.schema(.bytes);
    const unit = try b.scalar(void);
    const effect = try b.effect(.{
        .identity = "publication/bench",
        .payload = unit,
        .result = unit,
    });
    const entry = try b.declare(&.{bytes}, bytes, &.{effect}, &.{});
    try b.define(entry, try b.bind(try b.variable(unit), try b.term(.{ .perform = .{
        .effect = effect,
        .payload = try b.constant(void, {}),
    } }), try b.pure(try b.reference(b.parameter(entry, 0)))));
    var compiled = try horos.program.compile(a, b.module(entry, unit));
    defer compiled.deinit();
    const encoded = try a.alloc(u8, try data.program_image.encodedLength(compiled.program));
    errdefer a.free(encoded);
    _ = try compiled.encode(a, encoded);
    return encoded;
}

fn budget(a: std.mem.Allocator) Budget {
    return .{ .parent = a, .limit = std.math.maxInt(usize) };
}

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

const Measurements = struct {
    external: bool,
    payload_bytes: usize,
    sample: usize,
    image_sha256: [64]u8,
    checkpoint_sha256: [64]u8 = undefined,
    prepare_ns: i96 = 0,
    prepare_live: usize = 0,
    prepare_peak: usize = 0,
    start_ns: i96 = 0,
    start_live: usize = 0,
    start_peak: usize = 0,
    publish_ns: i96 = 0,
    publish_peak: usize = 0,
    publish_output_peak: usize = 0,
    publication_output_live: usize = 0,
    resident_live_after_publication: usize = 0,
    checkpoint_bytes: usize = 0,
    receipt_retained_bytes: usize = 0,
    snapshot_ns: i96 = 0,
    snapshot_peak: usize = 0,
    snapshot_output_peak: usize = 0,
    transfer_ns: i96 = 0,
    publication_projections: u64 = 0,
    restore_ns: i96 = 0,
    restore_live: usize = 0,
    restore_peak: usize = 0,
};

pub fn main(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "membership"))
        return measureMembership(init.gpa, init.io, &output.interface);
    if (args.len != 1) return error.InvalidArguments;
    for ([_]bool{ false, true }) |external| {
        const image = try program(init.gpa, external);
        defer init.gpa.free(image);
        var image_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(image, &image_hash, .{});
        for ([_]usize{ 64, 1 << 20, 65 << 20 }) |size| {
            var measure: data.wire.Writer = .{};
            try measure.natural(size);
            const argument = try init.gpa.alloc(u8, measure.position + size);
            defer init.gpa.free(argument);
            var writer: data.wire.Writer = .{ .output = argument };
            try writer.natural(size);
            @memset(argument[writer.position..], 0x39);
            for (0..@as(usize, if (size > 1 << 20) 5 else 11)) |sample| {
                var measurements: Measurements = .{
                    .external = external,
                    .payload_bytes = size,
                    .sample = sample,
                    .image_sha256 = std.fmt.bytesToHex(image_hash, .lower),
                };
                try measureSample(init.gpa, init.io, image, argument, &measurements);
                try std.json.Stringify.value(measurements, .{}, &output.interface);
                try output.interface.writeByte('\n');
            }
            try output.interface.flush();
        }
    }
}

fn measureMembership(a: std.mem.Allocator, io: std.Io, out: *std.Io.Writer) !void {
    const image = try program(a, false);
    defer a.free(image);
    for (0..21) |sample| {
        const capacities: Host.Capacities = .{ .prepared = 2, .resident = 1, .runtime = 1 };
        const host = try Host.create(a, capacities);
        defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
        const start = now(io);
        const first = try host.prepare(a, image, .direct);
        const first_ns = start.durationTo(now(io)).nanoseconds;
        const runtime = try host.retainRuntime(first);
        try host.releasePrepared(first);
        var times: [2]i96 = undefined;
        var original: ?[]u8 = null;
        defer if (original) |bytes| a.free(bytes);
        for (0..2) |slot| {
            const variant = (slot + sample) % 2;
            const begin = now(io);
            const prepared = if (variant == 0) try host.prepare(a, image, .direct) else composed: {
                const core = try host.prepareWithRuntime(a, image, runtime, .{});
                const direct = try host.derive(core, .direct);
                try host.releasePrepared(core);
                break :composed direct;
            };
            times[variant] = begin.durationTo(now(io)).nanoseconds;
            const resident = try host.start(prepared, a, &.{0}, null).result;
            if (try host.residentRealization(resident) != .direct) return error.RealizationChanged;
            const checkpoint = (try host.takeCheckpoint(resident, a, null).result).state;
            if (original) |bytes| {
                defer a.free(checkpoint);
                if (!std.mem.eql(u8, bytes, checkpoint)) return error.CheckpointChanged;
            } else original = checkpoint;
            try host.releasePrepared(prepared);
        }
        const schema = try measureSchemas(a, io);
        try std.json.Stringify.value(.{
            .sample = sample,
            .detailed_schema_ns = schema.direct_ns,
            .outer_state_schema_ns = schema.composed_ns,
            .detailed_schema_bytes = schema.bytes,
            .first_prepare_ns = first_ns,
            .repeat_prepare_ns = times[0],
            .held_runtime_prepare_and_derive_ns = times[1],
        }, .{}, out);
        try out.writeByte('\n');
    }
    try out.flush();
}

fn measureSchemas(a: std.mem.Allocator, io: std.Io) !struct {
    direct_ns: i96,
    composed_ns: i96,
    bytes: usize,
} {
    const start = now(io);
    const direct = try kosmos.Views.detailedSchema(a);
    defer a.free(direct);
    const split = now(io);
    const outer = try kosmos.Capsule.outerViewSchema(a);
    defer a.free(outer);
    var decoded = try data.schema.decode(a, outer);
    defer decoded.deinit();
    const descriptor = decoded.descriptor;
    const state = descriptor.types[descriptor.root].product[2];
    const composed = try data.schema.encodeOwned(a, descriptor.types, state);
    defer a.free(composed);
    const end = now(io);
    if (!std.mem.eql(u8, direct, composed)) return error.SchemaChanged;
    return .{
        .direct_ns = start.durationTo(split).nanoseconds,
        .composed_ns = split.durationTo(end).nanoseconds,
        .bytes = direct.len,
    };
}

fn measureSample(
    a: std.mem.Allocator,
    io: std.Io,
    image: []const u8,
    argument: []const u8,
    result: *Measurements,
) !void {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    var prep = budget(a);
    const prepare_start = now(io);
    const prepared = try host.prepare(prep.allocator(), image, kosmos.default_realization);
    result.prepare_ns = prepare_start.durationTo(now(io)).nanoseconds;
    var resident_meter = budget(a);
    var output_meter = budget(a);
    const start = now(io);
    const resident = try host.start(prepared, resident_meter.allocator(), argument, null).result;
    result.start_ns = start.durationTo(now(io)).nanoseconds;
    result.start_peak = resident_meter.peak;
    result.start_live = resident_meter.live;
    try kosmos.Diagnostics.observeStatistics(host, resident);
    resident_meter.resetObservation();
    const publish_start = now(io);
    const publication = try host.publish(resident, .{
        .encoded = output_meter.allocator(),
    }, .none, .{ .checkpoint = .receipt }).result;
    result.publish_ns = publish_start.durationTo(now(io)).nanoseconds;
    result.publish_peak = resident_meter.peak;
    result.publish_output_peak = output_meter.peak;
    const counted = try kosmos.Diagnostics.statistics(host, resident);
    result.publication_projections = counted.state_projections;
    if (result.publication_projections != 1) return error.DuplicateProjection;
    const receipt = publication.checkpoint.?;
    output_meter.allocator().free(publication.outcome.encoded);
    result.publication_output_live = output_meter.live;
    result.resident_live_after_publication = resident_meter.live;
    result.checkpoint_bytes = receipt.state.len;
    var checkpoint_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(receipt.state, &checkpoint_hash, .{});
    result.checkpoint_sha256 = std.fmt.bytesToHex(checkpoint_hash, .lower);
    try measureSnapshot(io, host, resident, &resident_meter, &output_meter, receipt.state, result);
    const transfer_start = now(io);
    try host.transferCheckpoint(resident, receipt);
    result.transfer_ns = transfer_start.durationTo(now(io)).nanoseconds;
    result.receipt_retained_bytes = resident_meter.live;
    try measureRestore(a, io, host, prepared, receipt.state, argument, result);
    resident_meter.allocator().free(receipt.state);
    result.prepare_live = prep.live;
    result.prepare_peak = prep.peak;
    try host.releasePrepared(prepared);
    if (prep.live != 0 or resident_meter.live != 0 or output_meter.live != 0)
        return error.LeakedOwner;
}

fn measureSnapshot(
    io: std.Io,
    host: *Host,
    resident: kosmos.Resident,
    resident_meter: *Budget,
    output_meter: *Budget,
    checkpoint: []const u8,
    result: *Measurements,
) !void {
    resident_meter.resetObservation();
    output_meter.resetObservation();
    const start = now(io);
    const snapshot = (try host.checkpoint(resident, output_meter.allocator(), null).result).state;
    result.snapshot_ns = start.durationTo(now(io)).nanoseconds;
    result.snapshot_peak = resident_meter.peak;
    result.snapshot_output_peak = output_meter.peak;
    if (!std.mem.eql(u8, snapshot, checkpoint)) return error.CheckpointChanged;
    output_meter.allocator().free(snapshot);
}

fn measureRestore(
    a: std.mem.Allocator,
    io: std.Io,
    host: *Host,
    prepared: kosmos.Prepared,
    checkpoint: []const u8,
    argument: []const u8,
    result: *Measurements,
) !void {
    var restore_meter = budget(a);
    const restore_start = now(io);
    const restored = try host.restore(
        prepared,
        restore_meter.allocator(),
        checkpoint,
        kosmos.packaged_root,
        null,
    ).result;
    result.restore_ns = restore_start.durationTo(now(io)).nanoseconds;
    result.restore_peak = restore_meter.peak;
    result.restore_live = restore_meter.live;
    const control: kosmos.Control = if (result.external) blk: {
        const pending = try drive(host, restored, a, .none, 0);
        defer a.free(pending);
        var outcome = try data.invocation.decode(data.invocation.Outcome, a, pending);
        defer outcome.deinit();
        var request = try data.invocation.decode(
            data.invocation.Request,
            a,
            outcome.value.requested.request,
        );
        defer request.deinit();
        break :blk .{ .reply = try data.invocation.encodeOwned(
            data.invocation.Result,
            a,
            .{ .request_identity = request.value.request_identity, .value = &.{} },
        ) };
    } else .resume_yield;
    defer if (control == .reply) a.free(control.reply);
    const terminal = try drive(host, restored, a, control, null);
    defer a.free(terminal);
    var outcome = try data.invocation.decode(data.invocation.Outcome, a, terminal);
    defer outcome.deinit();
    if (outcome.value != .completed or !std.mem.eql(u8, outcome.value.completed, argument))
        return error.ResultChanged;
    try host.close(restored);
    if (restore_meter.live != 0) return error.LeakedOwner;
}

fn drive(
    host: *Host,
    resident: kosmos.Resident,
    output: std.mem.Allocator,
    control: kosmos.Control,
    quantum: ?u64,
) ![]u8 {
    const options: kosmos.Publish = .{ .quantum = quantum };
    return (try host.publish(
        resident,
        .{ .encoded = output },
        control,
        options,
    ).result).outcome.encoded;
}
