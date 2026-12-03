// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const protocol = @import("horos_data").invocation;
const boundary = @import("../boundary/host.zig");
const w6 = @import("w6.zig");
const workloads = @import("../semantic_workloads.zig");
const tier = @import("identity.zig");
const Mode = enum { replay, sample, verify };
const Hash = std.crypto.hash.sha2.Sha256;
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;

const Workload = enum { w6, chain };
const Form = enum { base, t, t2, a };
const w6_work = [_]u64{ 256, 256, 95, 13, 256, 252, 256, 256, 256, 256, 168 };
const chain_work = [_]u64{97};
const w6_hash = "dabfdbd442aeb2c5192e99d6bd0a488f8e35f79eb801144567ec8fcc84275bdd";
const chain_hash = "d561569af415517ef21d69a9026a2e56a49e5e5e5fcfbbb4578a8449278cc1fb";

const Guest = struct {
    kind: Workload,
    image: []const u8,
    initial: []const u8,

    fn load(kind: Workload, arena: std.mem.Allocator) !Guest {
        return switch (kind) {
            .w6 => .{ .kind = kind, .image = w6.image, .initial = w6.state },
            .chain => .{
                .kind = kind,
                .image = try workloads.image(arena, .scalar_chain),
                .initial = try workloads.arguments(arena, .scalar_chain, 0),
            },
        };
    }

    fn work(self: Guest) []const u64 {
        return switch (self.kind) {
            .w6 => &w6_work,
            .chain => &chain_work,
        };
    }
};

fn hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Hash.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn blob(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeInt(u64, @intCast(bytes.len), .little);
    try out.writeAll(bytes);
}

const Transcript = struct {
    raw: std.Io.Writer.Allocating,
    hash: Hash = .init(.{}),

    fn record(
        self: *Transcript,
        kind: Workload,
        tag: []const u8,
        publication: *const boundary.Publication,
        control: protocol.Control,
    ) !void {
        const receipt = publication.checkpoint orelse return error.MissingReceipt;
        const out = &self.raw.writer;
        try blob(out, @tagName(control));
        if (control == .reply) try blob(out, control.reply);
        try out.writeInt(u64, publication.guest_work, .little);
        try blob(out, publication.outcome.encoded);
        try blob(out, receipt.state);
        try out.writeByte(@intFromBool(receipt.pending_digest != null));
        if (receipt.pending_digest) |pending| try out.writeAll(&pending);
        try out.writeByte(@intFromBool(publication.trace != null));
        if (publication.trace != null) return error.UnexpectedTrace;
        const outcome = hex(publication.outcome.encoded);
        const checkpoint = hex(receipt.state);
        self.hash.update(tag);
        switch (kind) {
            .w6 => {
                self.hash.update(":");
                self.hash.update(&checkpoint);
                self.hash.update(":");
                self.hash.update(&outcome);
                self.hash.update(";");
            },
            .chain => {
                var bytes: [8]u8 = undefined;
                std.mem.writeInt(u64, &bytes, publication.guest_work, .little);
                self.hash.update(&bytes);
                self.hash.update(&outcome);
                self.hash.update(&checkpoint);
            },
        }
    }
};

const Driver = struct {
    guest: Guest,
    host: *Host,
    prepared: boundary.Prepared,
    lane: w6.Lane,
    form: Form,
    verify_bridge: bool,
    transitions: [w6_work.len + 1]u64 = @splat(0),
    io: std.Io,
    a: std.mem.Allocator,
    control: protocol.Control = .none,
    reply_buffer: [64 * 1024]u8 = undefined,
    next_reply: usize = 0,

    fn advance(self: *Driver, value: protocol.Outcome, last: bool) !void {
        if (last != (value == .completed)) return error.WrongCompletion;
        self.control = switch (value) {
            .progressed, .completed => .none,
            .yielded => .resume_yield,
            .requested => |pending| reply: {
                if (self.guest.kind != .w6 or self.next_reply >= w6.replies.len)
                    return error.UnexpectedRequest;
                var request = try protocol.decode(protocol.Request, self.a, pending.request);
                defer request.deinit();
                const stored = w6.replies[self.next_reply];
                if (stored.len < 52 or stored.len > self.reply_buffer.len)
                    return error.InvalidReply;
                const reply = self.reply_buffer[0..stored.len];
                @memcpy(reply, stored);
                @memcpy(reply[20..52], &request.value.request_identity);
                self.next_reply += 1;
                break :reply .{ .reply = reply };
            },
            else => return error.UnexpectedOutcome,
        };
    }

    fn open(self: *Driver) !boundary.Resident {
        return switch (self.guest.kind) {
            .w6 => try self.host.restore(
                self.prepared,
                self.a,
                self.guest.initial,
                boundary.packaged_root,
                null,
            ).result,
            .chain => try self.host.start(self.prepared, self.a, self.guest.initial, null).result,
        };
    }

    fn drive(self: *Driver, comptime timed: bool, sink: *Transcript) !Timing {
        self.control = .none;
        self.next_reply = 0;
        const opened = if (timed) std.Io.Clock.awake.now(self.io);
        const resident = try self.open();
        var first: u64 = 0;
        var live = true;
        defer if (live) self.host.discardResident(resident) catch |err|
            std.debug.panic("discard resident: {t}", .{err});
        if (self.verify_bridge) {
            try Diagnostics.observeStatistics(self.host, resident);
            const statistics = try Diagnostics.statistics(self.host, resident);
            self.transitions[0] = statistics.base_transitions;
        }
        var elapsed: u64 = 0;
        const work = self.guest.work();
        for (work, 0..) |expected_work, index| {
            const start = if (timed) std.Io.Clock.awake.now(self.io);
            const destination: boundary.Destination = .{ .encoded = self.a };
            const publication = try self.host.publish(resident, destination, self.control, .{
                .quantum = 256,
                .checkpoint = .receipt,
            }).result;
            if (timed) {
                const end = std.Io.Clock.awake.now(self.io);
                elapsed += @intCast(start.durationTo(end).nanoseconds);
                if (index == 0) first = @intCast(opened.durationTo(end).nanoseconds);
            }
            defer self.a.free(publication.outcome.encoded);
            defer if (publication.checkpoint) |receipt| self.a.free(receipt.state);
            if (expected_work != publication.guest_work) return error.GuestWorkMismatch;
            const encoded = publication.outcome.encoded;
            var outcome = try protocol.decode(protocol.Outcome, self.a, encoded);
            defer outcome.deinit();
            try sink.record(self.guest.kind, @tagName(outcome.value), &publication, self.control);
            if (self.verify_bridge) {
                self.transitions[index + 1] =
                    (try Diagnostics.statistics(self.host, resident)).base_transitions;
                try self.recordBridge(resident, sink, index);
            }
            try self.advance(outcome.value, index + 1 == work.len);
        }
        try self.checkPhysical(resident);
        live = false;
        try self.host.close(resident);
        if (self.guest.kind == .w6 and self.next_reply != w6.replies.len) return error.UnusedReply;
        const pinned = if (self.guest.kind == .w6) w6_hash else chain_hash;
        const digest = std.fmt.bytesToHex(sink.hash.finalResult(), .lower);
        if (!std.mem.eql(u8, &digest, pinned)) return error.ReferenceTranscriptMismatch;
        return .{ .elapsed = elapsed, .first = first };
    }

    fn checkPhysical(self: *Driver, resident: boundary.Resident) !void {
        if (self.lane == .compiled) {
            const pair = try Diagnostics.Certification.executing(self.host, resident) orelse
                return error.MissingExecutingPair;
            const expected = if (self.form == .a) tier.ahead(tier.digest()) else tier.digest();
            if (!std.mem.eql(u8, &pair.compiler, &expected)) return error.UnexpectedTier;
        }
        const physical = try Diagnostics.physical(self.host, resident);
        if (!std.mem.eql(u8, @tagName(physical.executor), @tagName(self.lane)))
            return error.UnexpectedExecutor;
        if (self.lane == .compiled and (physical.segments == 0 or physical.deopts.fuel != 0 or
            physical.deopts.depth != 0 or physical.deopts.allocation != 0))
            return error.UnexpectedDeoptimization;
    }

    fn recordBridge(
        self: *Driver,
        resident: boundary.Resident,
        sink: *Transcript,
        index: usize,
    ) !void {
        const receipt = try self.host.publishCapsule(resident, self.a, .outer_execution, .{
            .execution = @splat(1),
            .custody = @splat(2),
            .publication = null,
        }, null).result;
        defer self.a.free(receipt.capsule);
        try sink.raw.writer.writeInt(u64, self.transitions[index + 1], .little);
        try blob(&sink.raw.writer, receipt.capsule);
    }

    fn check(self: *Driver, comptime timed: bool, expected: []const u8) !Timing {
        var transcript: Transcript = .{ .raw = .init(self.a) };
        defer transcript.raw.deinit();
        const timing = try self.drive(timed, &transcript);
        if (!std.mem.eql(u8, transcript.raw.written(), expected)) return error.ByteMismatch;
        return timing;
    }
};

const Timing = struct { elapsed: u64, first: u64 };

const Report = struct {
    digest: [64]u8,
    elapsed: ?u64 = null,
    first: ?u64 = null,
};

fn drive(driver: *Driver, mode: Mode, path: []const u8, batch: usize) !Report {
    if (mode == .sample) {
        const expected = try std.Io.Dir.cwd().readFileAlloc(
            driver.io,
            path,
            driver.a,
            .limited(1 << 26),
        );
        defer driver.a.free(expected);
        var elapsed: u64 = 0;
        var first: u64 = 0;
        for (0..3) |_| _ = try driver.check(false, expected);
        for (0..batch) |_| {
            const timing = try driver.check(true, expected);
            elapsed += timing.elapsed;
            first += timing.first;
        }
        return .{ .digest = hex(expected), .elapsed = elapsed, .first = first };
    }
    var transcript: Transcript = .{ .raw = .init(driver.a) };
    defer transcript.raw.deinit();
    _ = try driver.drive(false, &transcript);
    const bytes = transcript.raw.written();
    try std.Io.Dir.cwd().writeFile(driver.io, .{ .sub_path = path, .data = bytes });
    return .{ .digest = hex(bytes) };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.Usage;
    const prefix = "screen-";
    if (!std.mem.startsWith(u8, args[1], prefix)) return error.Usage;
    const mode = std.meta.stringToEnum(Mode, args[1][prefix.len..]) orelse return error.Usage;
    const timed = mode == .sample;
    const runtime_sha256 = hex(@import("packaged_runtime").bytes);
    if (args.len != @as(usize, if (timed) 6 else 5)) return error.Usage;
    const form = std.meta.stringToEnum(Form, args[3]) orelse return error.Usage;
    const kind = std.meta.stringToEnum(Workload, args[2]) orelse return error.Usage;
    const guest = try Guest.load(kind, arena);
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    const a = safe.allocator();
    const host = try Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("busy host");
    const lane: w6.Lane = switch (form) {
        .base => .base,
        .t, .t2, .a => .compiled,
    };
    const prepared = try w6.prepareLane(host, a, guest.image, lane);
    defer host.releasePrepared(prepared) catch |err| std.debug.panic("release: {t}", .{err});
    if (lane == .compiled and form != .a) try fenceAhead(host, prepared);
    var driver: Driver = .{
        .guest = guest,
        .host = host,
        .prepared = prepared,
        .lane = lane,
        .form = form,
        .verify_bridge = mode == .verify,
        .io = init.io,
        .a = a,
    };
    const batch = if (timed) try std.fmt.parseInt(usize, args[4], 10) else 1;
    if (batch == 0) return error.EmptyBatch;
    var buffer: [16 * 1024]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    const report = try drive(&driver, mode, args[args.len - 1], batch);
    try std.json.Stringify.value(.{
        .kind = @tagName(mode),
        .workload = args[2],
        .form = args[3],
        .batch = batch,
        .drive_ns = report.elapsed,
        .warmups = @as(u8, if (timed) 3 else 0),
        .work_per_publication = guest.work(),
        .base_transitions_cumulative = driver.transitions[0..if (mode == .verify)
            guest.work().len + 1
        else
            0],
        .transcript_sha256 = if (kind == .w6) w6_hash else chain_hash,
        .raw_sha256 = &report.digest,
        .image_sha256 = &hex(guest.image),
        .runtime_sha256 = &runtime_sha256,
        .first_ns = report.first,
        .arch = @tagName(builtin.cpu.arch),
        .os = @tagName(builtin.os.tag),
        .optimize = @tagName(builtin.mode),
        .ahead_compiler = &std.fmt.bytesToHex(tier.ahead(tier.digest()), .lower),
        .nice = if (builtin.link_libc) libc.getpriority(0, 0) else 0,
    }, .{}, &out.interface);
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

const libc = struct {
    extern "c" fn getpriority(which: c_int, who: c_uint) c_int;
};

fn fenceAhead(host: *Host, prepared: boundary.Prepared) !void {
    const described = try Diagnostics.Certification.describePrepared(host, prepared);
    try Diagnostics.Certification.importFence(host, .{
        .artifact = described.artifact,
        .compiler = tier.ahead(tier.digest()),
        .code = @splat(0),
    });
}

fn prepareRewritten(host: *Host, arena: std.mem.Allocator, guest: Guest) !boundary.Prepared {
    const data = @import("horos_data");
    const setup = @import("w6_setup.zig");
    var parent = try @import("../semantic/session.zig").builtin(arena);
    defer parent.deinit();
    const admitted = try data.program_image.Admitted.decode(arena, guest.image);
    defer admitted.deinit();
    var child = try setup.derived(arena, &parent, admitted);
    defer child.deinit();
    const bytes = try child.encode(arena);
    defer arena.free(bytes);
    try Diagnostics.Certification.attach(host, 1);
    const runtime = try host.admitRuntime(arena, bytes, try child.identity());
    defer host.releaseRuntime(runtime) catch @panic("benchmark runtime");
    return host.prepareWithRuntime(arena, guest.image, runtime, .{});
}

fn checkHandlers(kind: Workload, rewritten: bool) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = std.testing.allocator;
    const guest = try Guest.load(kind, arena.allocator());
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 1 });
    defer host.destroy() catch @panic("benchmark host");
    const prepared = if (rewritten)
        try prepareRewritten(host, a, guest)
    else
        try w6.prepareLane(host, a, guest.image, .compiled);
    defer host.releasePrepared(prepared) catch @panic("benchmark prepared");
    try fenceAhead(host, prepared);
    var driver: Driver = .{
        .guest = guest,
        .host = host,
        .prepared = prepared,
        .lane = .compiled,
        .form = .t,
        .verify_bridge = false,
        .io = std.testing.io,
        .a = a,
    };
    const kci = @import("kci.zig");
    const observation = @import("engine.zig").Test;
    var hits: [kci.handler_pairs.len]u64 = @splat(0);
    observation.hits = &hits;
    defer observation.hits = null;
    var transcript: Transcript = .{ .raw = .init(a) };
    defer transcript.raw.deinit();
    _ = try driver.drive(false, &transcript);
    const handlers = [_]kci.Handler{
        .@"sequence_set.plain",
        .@"sequence_set.counted",
        .@"sequence_pop.owned",
        .@"integer_convert.u8_to_u64",
        .@"integer_convert.u32_to_u64",
        .@"integer_convert.u64_to_u8",
    };
    for (handlers) |handler| try std.testing.expect(hits[@backingInt(handler)] > 0);
}

test "packaged and rewritten agent-turn and short-turn execute the classified handlers" {
    for ([_]Workload{ .w6, .chain }) |kind| {
        for ([_]bool{ false, true }) |rewritten| try checkHandlers(kind, rewritten);
    }
}
