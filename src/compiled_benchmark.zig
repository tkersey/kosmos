// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const core = @import("semantic/session.zig");
const artifact = @import("semantic/artifact.zig");
const service = @import("semantic/service.zig");
const projection = @import("semantic/projection.zig");
const base = @import("base/session.zig");
const trusted = @import("semantic/trusted.zig");
const boundary = @import("boundary/host.zig");
const w6 = @import("compiled/w6.zig");
const lower = @import("compiled/lower.zig");
const engine = @import("compiled/engine.zig");
const repr = @import("compiled/repr.zig");
const codec = @import("compiled/codec.zig");
const Word = repr.Word;

pub const quantum: u64 = 256;
pub const publications_max = 4096;
const file_limit: std.Io.Limit = .limited(64 * 1024 * 1024);

pub const Capture = struct {
    image: []const u8,
    initial: []const u8,
    replies: []const []const u8,
};

const Chain = struct {
    image: []const u8,
    initial: []const u8,
    replies: []const []const u8,
    requests: u64,
    segments: u64,
};

fn readPath(io: std.Io, a: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    const path = try std.fs.path.join(a, parts);
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, file_limit);
}

pub fn loadCapture(io: std.Io, a: std.mem.Allocator, directory: []const u8) !Capture {
    const chains = try std.json.parseFromSliceLeaky(
        []const Chain,
        a,
        try readPath(io, a, &.{ directory, "chains.json" }),
        .{ .ignore_unknown_fields = true },
    );
    if (chains.len == 0) return error.EmptyCapture;
    var best = chains[0];
    for (chains[1..]) |chain| {
        if (chain.requests > best.requests or
            (chain.requests == best.requests and chain.segments >= best.segments)) best = chain;
    }
    const replies = try a.alloc([]const u8, best.replies.len);
    for (replies, best.replies) |*reply, name|
        reply.* = try readPath(io, a, &.{ directory, "objects", name });
    return .{
        .image = try readPath(io, a, &.{ directory, "objects", best.image }),
        .initial = try readPath(io, a, &.{ directory, "objects", best.initial }),
        .replies = replies,
    };
}

pub fn loadFile(io: std.Io, a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, file_limit);
}

pub const Exchange = struct { command: []const u8, event: []const u8, base: u64 };

pub const Publication = struct {
    exchanges_end: usize,
    kind: u8,
    checkpoint: []const u8,
    outcome: []const u8,
    guest_work: u64,
};

pub const Stream = struct {
    initialize: Exchange,
    exchanges: []const Exchange,
    publications: []const Publication,

    pub fn decode(a: std.mem.Allocator, bytes: []const u8) !Stream {
        if (bytes.len < 8 or !std.mem.eql(u8, bytes[0..8], "KW6S0001")) return error.InvalidStream;
        var at: usize = 8;
        const event = try takeBlob(bytes, &at);
        const initialize: Exchange = .{
            .command = &.{},
            .event = event,
            .base = try takeInt(bytes, &at),
        };
        const exchanges = try a.alloc(Exchange, try takeCount(bytes, &at));
        for (exchanges) |*item| item.* = .{
            .command = try takeBlob(bytes, &at),
            .event = try takeBlob(bytes, &at),
            .base = try takeInt(bytes, &at),
        };
        const publications = try a.alloc(Publication, try takeCount(bytes, &at));
        for (publications) |*item| item.* = .{
            .exchanges_end = try takeCount(bytes, &at),
            .kind = std.math.cast(u8, try takeInt(bytes, &at)) orelse return error.InvalidStream,
            .checkpoint = try takeBlob(bytes, &at),
            .outcome = try takeBlob(bytes, &at),
            .guest_work = try takeInt(bytes, &at),
        };
        if (at != bytes.len) return error.InvalidStream;
        return .{ .initialize = initialize, .exchanges = exchanges, .publications = publications };
    }

    pub fn baseTransitions(self: Stream) u64 {
        var total = self.initialize.base;
        for (self.exchanges) |exchange| total += exchange.base;
        return total;
    }

    pub fn guestWork(self: Stream) u64 {
        var total: u64 = 0;
        for (self.publications) |publication| total += publication.guest_work;
        return total;
    }
};

fn takeInt(bytes: []const u8, at: *usize) !u64 {
    if (bytes.len - at.* < 8) return error.InvalidStream;
    defer at.* += 8;
    return std.mem.readInt(u64, bytes[at.*..][0..8], .little);
}

fn takeCount(bytes: []const u8, at: *usize) !usize {
    return std.math.cast(usize, try takeInt(bytes, at)) orelse error.InvalidStream;
}

fn takeBlob(bytes: []const u8, at: *usize) ![]const u8 {
    const n = try takeCount(bytes, at);
    if (bytes.len - at.* < n) return error.InvalidStream;
    defer at.* += n;
    return bytes[at.*..][0..n];
}

pub fn sha256(bytes: []const u8) [32]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return digest;
}

pub fn since(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds);
}

pub fn cpuSince(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(std.Io.Clock.cpu_thread.now(io)).nanoseconds);
}

pub const Published = struct { kind: u8, outcome: [32]u8, checkpoint: [32]u8, guest_work: u64 };

const OutcomeHead = struct { tag: u64, identity: ?[32]u8 };

fn outcomeHead(encoded: []const u8) !OutcomeHead {
    const tag: u64 = @backingInt(try @import("semantic/certification.zig").outcomeKind(encoded));
    var reader: data.wire.Reader = .{ .input = encoded, .position = data.wire.header_length };
    _ = try reader.natural();
    var identity: ?[32]u8 = null;
    if (tag <= 2) {
        if (try reader.byte() == 1) _ = try reader.bytes();
        if (tag == 1) {
            const request = try reader.bytes();
            if (request.len < 32) return error.InvalidStream;
            identity = request[request.len - 32 ..][0..32].*;
        }
    }
    return .{ .tag = tag, .identity = identity };
}

pub const ResidentRun = struct {
    first_drive_ns: u64 = 0,
    restore_ns: u64,
    drive_ns: u64,
    cpu_ns: u64,
    guest_work: u64,
    publications: usize,
    segments: u64 = 0,
};

pub fn residentRun(
    io: std.Io,
    a: std.mem.Allocator,
    capture: Capture,
    lane: w6.Lane,
    published: *std.ArrayList(Published),
) !ResidentRun {
    return residentRunOn(io, a, a, capture, lane, published);
}

pub fn residentRunOn(
    io: std.Io,
    a: std.mem.Allocator,
    storage: std.mem.Allocator,
    capture: Capture,
    lane: w6.Lane,
    published: *std.ArrayList(Published),
) !ResidentRun {
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("busy W6 host");
    const prepared = try w6.prepareLane(host, a, capture.image, lane);
    const warm = try host.restore(
        prepared,
        storage,
        capture.initial,
        boundary.packaged_root,
        null,
    ).result;
    try host.discardResident(warm);
    const restore_started = std.Io.Clock.awake.now(io);
    const resident = try host.restore(
        prepared,
        storage,
        capture.initial,
        boundary.packaged_root,
        null,
    ).result;
    const restore_ns = since(io, restore_started);
    try host.releasePrepared(prepared);
    var result = try publishAll(io, a, storage, capture, host, resident, restore_ns, published);
    const physical = try w6.Public.Diagnostics.physical(host, resident);
    result.segments = physical.segments;
    if (!std.mem.eql(u8, @tagName(physical.executor), @tagName(lane))) return error.WrongExecutor;
    if (lane == .compiled and (physical.segments == 0 or physical.deopts.fuel != 0 or
        physical.deopts.depth != 0 or physical.deopts.allocation != 0)) return error.Deoptimized;
    try host.close(resident);
    return result;
}

fn publishAll(
    io: std.Io,
    a: std.mem.Allocator,
    storage: std.mem.Allocator,
    capture: Capture,
    host: *w6.Public.Host,
    resident: boundary.Resident,
    restore_ns: u64,
    published: *std.ArrayList(Published),
) !ResidentRun {
    var reply_storage: [64 * 1024]u8 = undefined;
    var last: OutcomeHead = .{ .tag = 0, .identity = null };
    var next_reply: usize = 0;
    var result: ResidentRun = .{
        .restore_ns = restore_ns,
        .drive_ns = 0,
        .cpu_ns = 0,
        .guest_work = 0,
        .publications = 0,
    };
    for (0..publications_max) |_| {
        const control: protocol.Control = switch (last.tag) {
            0 => .none,
            2 => .resume_yield,
            1 => reply: {
                if (next_reply >= capture.replies.len) return error.MissingReply;
                const stored = capture.replies[next_reply];
                next_reply += 1;
                if (stored.len > reply_storage.len or stored.len < 52) return error.InvalidStream;
                const reply = reply_storage[0..stored.len];
                @memcpy(reply, stored);
                @memcpy(reply[20..52], &last.identity.?);
                break :reply .{ .reply = reply };
            },
            else => return error.UnexpectedOutcome,
        };
        const started = std.Io.Clock.awake.now(io);
        const cpu_started = std.Io.Clock.cpu_thread.now(io);
        const publication = try host.publish(
            resident,
            .{ .encoded = a },
            control,
            .{ .quantum = quantum, .checkpoint = .receipt },
        ).result;
        const drive_ns = since(io, started);
        if (result.publications == 0) result.first_drive_ns = drive_ns;
        result.drive_ns += drive_ns;
        result.cpu_ns += cpuSince(io, cpu_started);
        defer a.free(publication.outcome.encoded);
        defer if (publication.checkpoint) |receipt| storage.free(receipt.state);
        last = try outcomeHead(publication.outcome.encoded);
        result.guest_work += publication.guest_work;
        result.publications += 1;
        const checkpoint: []const u8 = if (publication.checkpoint) |receipt|
            receipt.state
        else
            &.{};
        try published.append(a, .{
            .kind = @intCast(last.tag),
            .outcome = sha256(publication.outcome.encoded),
            .checkpoint = sha256(checkpoint),
            .guest_work = publication.guest_work,
        });
        if (last.tag >= 3) break;
    } else return error.Runaway;
    return result;
}

pub const Compiled = struct {
    allocator: std.mem.Allocator,
    selected: trusted.Artifact,
    guest: core.Prepared.Guest,
    main: *lower.Compiled,
    projector: *lower.Compiled,
    immortal: repr.Heap,
    program: repr.Native,
    initial_schema: u64,
    command_schema: u64,
    compile_ns: u64,
    decode_ns: u64,

    pub fn init(a: std.mem.Allocator, io: std.Io, prepared: *const core.Prepared) !*Compiled {
        const self = try a.create(Compiled);
        errdefer a.destroy(self);
        self.allocator = a;
        self.selected = try prepared.runtime.clone();
        errdefer self.selected.deinit();
        self.guest = try prepared.guest.clone();
        errdefer self.guest.deinit();
        const selected = try trusted.view(&self.selected);
        const started = std.Io.Clock.awake.now(io);
        self.main = try lower.compile(a, selected.program(), .{});
        errdefer self.main.deinit();
        self.projector = try lower.compile(a, selected.helpers()[0], .{});
        errdefer self.projector.deinit();
        self.compile_ns = since(io, started);
        const program = self.main.program;
        if (!artifact.hasProgramArgument(selected.bundle())) return error.Unsupported;
        const entry = program.functions[@intCast(program.roots.entry)];
        if (entry.inputs.len != 2) return error.Unsupported;
        const program_schema = entry.layout.slots[@intCast(entry.inputs[0])];
        self.initial_schema = entry.layout.slots[@intCast(entry.inputs[1])];
        self.command_schema = program.effects[0].result;
        const decoded = std.Io.Clock.awake.now(io);
        self.immortal = .{ .backing = a, .mortal = false };
        errdefer self.immortal.deinit();
        const bytes = try projection.bytesForSchema(
            a,
            try self.guest.admitted(),
            program.schemas,
            program_schema,
        );
        defer a.free(bytes);
        var decoder: codec.Codec = .{ .catalog = &self.main.catalog, .heap = &self.immortal };
        defer decoder.deinit();
        self.program = .{
            .word = try decoder.decode(program_schema, bytes),
            .schema = program_schema,
        };
        self.decode_ns = since(io, decoded);
        return self;
    }

    pub fn deinit(self: *Compiled) void {
        const a = self.allocator;
        self.immortal.deinit();
        self.projector.deinit();
        self.main.deinit();
        self.guest.deinit();
        self.selected.deinit();
        a.destroy(self);
    }
};

pub const Result = struct {
    restore_ns: u64 = 0,
    drive_ns: u64 = 0,
    cpu_ns: u64 = 0,
    cut_ns: u64 = 0,
    transitions: u64 = 0,
    projector_transitions: u64 = 0,
    exchanges: usize = 0,
    publications: usize = 0,
    events_equal: usize = 0,
    transitions_equal: usize = 0,
    checkpoints_equal: usize = 0,
    outcomes_equal: usize = 0,
    projectors_equal: usize = 0,
    peak_bytes: u64 = 0,
    allocations: u64 = 0,
    reused: u64 = 0,
    in_place: u64 = 0,
    copied_words: u64 = 0,

    pub fn identical(self: Result, stream: Stream, check: bool) bool {
        const events = stream.exchanges.len + 1;
        const publications = stream.publications.len;
        return self.events_equal == events and self.transitions_equal == events and
            self.checkpoints_equal == publications and self.outcomes_equal == publications and
            self.publications == publications and
            (!check or self.projectors_equal == publications);
    }
};

const Replay = struct {
    a: std.mem.Allocator,
    io: std.Io,
    compiled: *Compiled,
    stream: Stream,
    check: bool,
    heap: *repr.Heap,
    machine: *engine.Engine,
    projector: *engine.Engine,
    encoder: codec.Encoder,
    decoder: codec.Codec,
    scratch: std.heap.ArenaAllocator,
    encoded: std.ArrayList(u8) = .empty,
    result: Result = .{},
    publication: usize = 0,
    last_transitions: u64 = 0,
    last_observation: ?[]const u8 = null,

    fn deinit(self: *Replay) void {
        self.encoded.deinit(self.a);
        self.encoder.deinit();
        self.decoder.deinit();
        self.scratch.deinit();
    }

    fn exchange(self: *Replay, index: usize, payload: repr.Native) !void {
        self.encoded.clearRetainingCapacity();
        try self.encoder.encode(payload.schema, payload.word, &self.encoded);
        const expected = if (index == 0)
            self.stream.initialize
        else
            self.stream.exchanges[index - 1];
        if (std.mem.eql(u8, self.encoded.items, expected.event)) self.result.events_equal += 1;
        const delta = self.machine.transitions - self.last_transitions;
        self.last_transitions = self.machine.transitions;
        if (delta == expected.base) self.result.transitions_equal += 1;
        const arena = self.scratch.allocator();
        var event = try projection.decode(service.Event, arena, self.encoded.items);
        defer event.deinit();
        if (event.value == .observation and event.value.observation == .completed)
            self.last_observation = try arena.dupe(u8, event.value.observation.completed);
        const publications = self.stream.publications;
        if (index >= 1 and self.publication < publications.len and
            publications[self.publication].exchanges_end == index)
        {
            const started = std.Io.Clock.awake.now(self.io);
            try self.cut();
            self.result.cut_ns += since(self.io, started);
            self.publication += 1;
        }
    }

    fn cut(self: *Replay) !void {
        const selected = try self.compiled.selected.bundle();
        const parked = try self.machine.parked();
        const layout = selected.recovery.layout;
        const anchor = for (selected.recovery.anchors) |anchor| {
            if (anchor.function == parked.function and anchor.role == .published_service)
                break anchor;
        } else return error.MissingRecoveryAnchor;
        if (anchor.parameters.len != 1) return error.InvalidRecovery;
        const saved = parked.registers.get(@intCast(anchor.parameters[0].slot));
        const main = self.compiled.main;
        const service_schema = main.catalog.layouts[@intCast(anchor.parameters[0].schema)];
        const machine: repr.Native = .{
            .word = repr.fields(saved)[@intCast(layout.service_machine)],
            .schema = service_schema.children[@intCast(layout.service_machine)],
            .owned = false,
        };
        const program = repr.fields(machine.word)[@intCast(layout.machine_program)];
        if (program != self.compiled.program.word) return error.GuestIdentityMismatch;
        const state = try self.project(machine);
        try self.publish(state);
    }

    fn project(self: *Replay, machine: repr.Native) ![]const u8 {
        const helper = self.compiled.projector;
        const program = helper.program;
        const entry = program.functions[@intCast(program.roots.entry)];
        const input = entry.layout.slots[@intCast(entry.inputs[0])];
        self.projector.reset();
        try self.projector.start(helper.image.entry, &.{.{
            .word = machine.word,
            .schema = input,
            .owned = false,
        }});
        const outcome = try self.projector.run(std.math.maxInt(u64));
        if (outcome != .completed) return error.InvalidRecovery;
        self.result.projector_transitions += self.projector.transitions;
        const arena = self.scratch.allocator();
        var bytes: std.ArrayList(u8) = .empty;
        var encoder: codec.Encoder = .{ .catalog = &helper.catalog, .allocator = arena };
        try encoder.encode(outcome.completed.schema, outcome.completed.word, &bytes);
        self.heap.drop(&helper.catalog, outcome.completed.schema, outcome.completed.word);
        if (self.check) try self.reference(machine, bytes.items);
        return bytes.items;
    }

    fn reference(self: *Replay, machine: repr.Native, projected: []const u8) !void {
        const arena = self.scratch.allocator();
        var input: std.ArrayList(u8) = .empty;
        var encoder: codec.Encoder = .{
            .catalog = &self.compiled.main.catalog,
            .allocator = arena,
        };
        try encoder.encode(machine.schema, machine.word, &input);
        const selected = try trusted.view(&self.compiled.selected);
        const executable = selected.helperExecutable(0);
        var helper = try base.Session.start(self.a, executable, input.items, .{});
        defer helper.deinit();
        const outcome = try helper.run(null);
        if (outcome != .completed) return error.InvalidRecovery;
        if (helper.transitions == self.projector.transitions and
            std.mem.eql(u8, projected, try helper.bytes(&outcome.completed)))
            self.result.projectors_equal += 1;
    }

    fn publish(self: *Replay, projected: []const u8) !void {
        const arena = self.scratch.allocator();
        const guest = try self.compiled.guest.admitted();
        var decoded = try projection.decode(data.process_state.State, self.a, projected);
        defer decoded.deinit();
        var canonical = try data.state_image.canonicalize(self.a, decoded.value);
        defer canonical.deinit();
        try data.state_admission.validateAdmitted(self.a, guest, canonical.state);
        const publication = self.stream.publications[self.publication];
        const serialized = try data.state_image.serialize(
            self.a,
            canonical.state,
            .{ .allocate = arena },
            null,
        );
        if (std.mem.eql(u8, serialized.bytes.?, publication.checkpoint))
            self.result.checkpoints_equal += 1;
        const outcome: protocol.Outcome = switch (publication.kind) {
            0 => .{ .progressed = null },
            1 => .{ .requested = .{
                .state = null,
                .request = try protocol.encodeOwned(
                    protocol.Request,
                    arena,
                    try self.request(canonical.state),
                ),
            } },
            3 => .{ .completed = self.last_observation orelse return error.MissingObservation },
            else => return error.UnexpectedOutcome,
        };
        const outcome_bytes = try protocol.encodeOwned(protocol.Outcome, arena, outcome);
        if (std.mem.eql(u8, outcome_bytes, publication.outcome)) self.result.outcomes_equal += 1;
    }

    fn request(self: *Replay, state: data.process_state.State) !protocol.Request {
        const arena = self.scratch.allocator();
        const reference_node = state.roots.pending orelse return error.InvalidState;
        const pending = state.nodes[@intCast(reference_node.id)].record.pending;
        const guest = self.compiled.guest;
        const admitted = try guest.admitted();
        const program = admitted.program();
        const effect = program.effects[@intCast(pending.effect)];
        const payload: []const u8 = switch (pending.payload.body) {
            .scalar => |*bits| bits[0..data.scalar.width(
                program.schemas[@intCast(effect.payload)],
            ).?],
            .blob => |blob| state.blobs[@intCast(blob.id)].bytes,
            else => return error.InvalidServiceEvent,
        };
        var hasher = protocol.stateDigestHasher();
        _ = try data.state_image.serialize(self.a, state, .none, &hasher);
        const contract = try guest.contract(pending.effect);
        return protocol.request(.{
            .program_identity = admitted.identity(),
            .pending_state_digest = hasher.finalResult(),
            .effect = pending.effect,
            .semantic_identity = try arena.dupe(u8, effect.identity),
            .payload_schema = try arena.dupe(u8, contract.payload),
            .resume_schema = try arena.dupe(u8, contract.resume_value),
            .payload = try arena.dupe(u8, payload),
        });
    }

    fn drive(self: *Replay) !void {
        var index: usize = 0;
        while (index <= self.stream.exchanges.len) : (index += 1) {
            const outcome = try self.machine.run(std.math.maxInt(u64));
            if (outcome != .requested) return error.UnexpectedOutcome;
            try self.exchange(index, outcome.requested.payload);
            if (index == self.stream.exchanges.len) break;
            const command = self.stream.exchanges[index].command;
            const word = try self.decoder.decode(self.compiled.command_schema, command);
            try self.machine.reply(.{ .word = word, .schema = self.compiled.command_schema });
        }
        self.result.exchanges = index;
    }
};

pub const Limits = struct {
    main: engine.Limits = .{},
    projector: engine.Limits = .{ .registers = 1 << 18, .frames = 1 << 11 },
};

pub fn replay(
    a: std.mem.Allocator,
    io: std.Io,
    compiled: *Compiled,
    stream: Stream,
    initial_pst3: []const u8,
    check: bool,
) !Result {
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    const limits: Limits = .{};
    var machine = try engine.Engine.init(a, compiled.main, &heap, limits.main);
    defer machine.deinit();
    var projector = try engine.Engine.init(a, compiled.projector, &heap, limits.projector);
    defer projector.deinit();
    var session: Replay = .{
        .a = a,
        .io = io,
        .compiled = compiled,
        .stream = stream,
        .check = check,
        .heap = &heap,
        .machine = &machine,
        .projector = &projector,
        .encoder = .{ .catalog = &compiled.main.catalog, .allocator = a },
        .decoder = .{ .catalog = &compiled.main.catalog, .heap = &heap },
        .scratch = .init(a),
    };
    defer session.deinit();
    const restore_started = std.Io.Clock.awake.now(io);
    const initial = try restore(a, compiled, &session.decoder, initial_pst3);
    try machine.start(compiled.main.image.entry, &.{ compiled.program, initial });
    session.result.restore_ns = since(io, restore_started);
    const drive_started = std.Io.Clock.awake.now(io);
    const cpu_started = std.Io.Clock.cpu_thread.now(io);
    try session.drive();
    session.result.drive_ns = since(io, drive_started);
    session.result.cpu_ns = cpuSince(io, cpu_started);
    session.result.transitions = machine.transitions;
    session.result.publications = session.publication;
    session.result.peak_bytes = heap.statistics.peak_words * @sizeOf(Word);
    session.result.allocations = heap.statistics.allocations;
    session.result.reused = heap.statistics.reused;
    session.result.in_place = heap.statistics.in_place;
    session.result.copied_words = heap.statistics.copied_words;
    return session.result;
}

fn restore(
    a: std.mem.Allocator,
    compiled: *Compiled,
    decoder: *codec.Codec,
    initial_pst3: []const u8,
) !repr.Native {
    var state = try data.state_image.decodeGraph(a, initial_pst3);
    defer state.deinit();
    try data.state_admission.validateAdmitted(a, try compiled.guest.admitted(), state.state);
    const bytes = try projection.encode(service.Initial, a, .{ .state = state.state });
    defer a.free(bytes);
    const schema = compiled.initial_schema;
    return .{ .word = try decoder.decode(schema, bytes), .schema = schema };
}
