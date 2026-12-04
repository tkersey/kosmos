// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const generate = @import("generate.zig");
const lower = @import("lower.zig");
const kci = @import("kci.zig");
const engine = @import("engine.zig");
const repr = @import("repr.zig");
const codec = @import("codec.zig");
const builtin = @import("builtin");
const refusal_sweep = @import("refusal_sweep.zig");
const refusal_check = @import("refusal_check.zig");

pub const Limits = struct {
    events_max: u32 = 256,
    fuel: u64 = 1 << 24,
    engine: engine.Limits = .{ .registers = 1 << 15, .frames = 1 << 10 },
    heap_words: u64 = 1 << 22,
    generic: bool = false,
    scratch: bool = false,
    ahead: ?engine.Engine.Ahead = null,
};

pub const SliceKind = enum {
    bytes,
    text,
    bounded_bytes,
    bounded_text,
    array,

    fn of(schema: p.Schema) SliceKind {
        return switch (schema) {
            .bytes => .bytes,
            .text => .text,
            .bounded_bytes => .bounded_bytes,
            .bounded_text => .bounded_text,
            .array => .array,
            else => unreachable,
        };
    }

    pub fn pair(origin: SliceKind, target: SliceKind) usize {
        return @as(usize, @backingInt(origin)) * slice_kinds + @backingInt(target);
    }
};

pub const slice_kinds = std.meta.tags(SliceKind).len;
pub const slice_pairs = slice_kinds * slice_kinds;

pub const Slices = struct {
    completed: [slice_pairs]u64 = @splat(0),
    faulted: [slice_pairs]u64 = @splat(0),

    pub fn covered(
        self: *const Slices,
        outcome: enum { executed, completed, faulted },
    ) std.StaticBitSet(slice_pairs) {
        var seen: std.StaticBitSet(slice_pairs) = .empty;
        for (&self.completed, &self.faulted, 0..) |completed, faulted, pair| {
            const present = switch (outcome) {
                .executed => completed != 0 or faulted != 0,
                .completed => completed != 0,
                .faulted => faulted != 0,
            };
            if (present) seen.set(pair);
        }
        return seen;
    }
};

pub const Coverage = struct {
    opcodes: std.EnumSet(p.Opcode) = .empty,
    terminators: std.EnumSet(p.TerminatorTag) = .empty,
    schemas: std.EnumSet(p.SchemaTag) = .empty,
    slices: Slices = .{},

    fn record(
        self: *Coverage,
        admitted: *const data.program_image.Admitted,
        bridge: profile.Bridge,
    ) !void {
        const report = try profile.check(admitted, bridge);
        self.opcodes.setUnion(report.opcodes);
        self.terminators.setUnion(report.terminators);
        self.schemas.setUnion(report.schemas);
    }
};

const Reference = struct {
    session: *base.Session,
    slices: ?*Slices = null,

    fn run(self: Reference, quantum: ?u64) base.Error!base.Observation {
        const session = self.session;
        if (self.slices == null) return session.run(quantum);
        if (session.poisoned) return error.InvalidState;
        var steps: u64 = 0;
        while (session.terminal == null and
            session.status == .active and (quantum == null or steps < quantum.?)) : (steps +|= 1)
        {
            try self.step();
        }
        return session.observe();
    }

    pub fn step(self: Reference) base.Error!void {
        const session = self.session;
        const slices = self.slices orelse return session.step();
        const pair = self.nextSlice();
        try session.step();
        if (pair) |index| {
            if (session.terminal == null) {
                slices.completed[index] += 1;
            } else slices.faulted[index] += 1;
        }
    }

    fn nextSlice(self: Reference) ?usize {
        const session = self.session;
        const current = session.roots.current orelse return null;
        const control = (session.store.get(current) catch return null).control;
        const block = session.program.blocks[@intCast(control.block)];
        const frame = session.frames.get(current.id) catch return null;
        if (frame.position >= block.instructions.len) return null;
        const instruction = block.instructions[frame.position];
        if (instruction.opcode != .blob_slice) return null;
        const slots = session.program.functions[@intCast(block.function)].layout.slots;
        const origin = slots[@intCast(instruction.operands[0])];
        const target = slots[@intCast(instruction.destination)];
        const schemas = session.program.schemas;
        return SliceKind.of(schemas[@intCast(origin)]).pair(.of(schemas[@intCast(target)]));
    }
};

pub const Tally = struct {
    programs: u64 = 0,
    completed: u64 = 0,
    failed: u64 = 0,
    requests: u64 = 0,
    yields: u64 = 0,
    deferred: u64 = 0,
    fuel_cuts: u64 = 0,
    cut_trials: u64 = 0,
    errors: u64 = 0,
    transitions: u64 = 0,
    in_place: u64 = 0,
    copied: u64 = 0,
    shells: u64 = 0,
    coverage: Coverage = .{},
};

pub const Mismatch = error{ Mismatch, Leak };

const Expected = union(enum) { observation: base.Observation, failure: anyerror };
const Actual = union(enum) { outcome: engine.Outcome, failure: anyerror };

const Pair = struct {
    allocator: std.mem.Allocator,
    seed: u64,
    random: std.Random,
    reference: *base.Session,
    machine: *engine.Engine,
    compiled: *const lower.Compiled,
    heap: *repr.Heap,
    tally: *Tally,
    encoded: std.ArrayList(u8) = .empty,
    reply: std.ArrayList(u8) = .empty,
    sweep: ?*refusal_sweep.Sweep,

    fn fail(self: *Pair, event: usize, comptime reason: []const u8, details: anytype) Mismatch {
        std.debug.print(
            "compiled fuzz seed {d} event {d}: " ++ reason ++ "\n",
            .{ self.seed, event } ++ details,
        );
        return error.Mismatch;
    }

    fn encode(self: *Pair, native: repr.Native) ![]const u8 {
        self.encoded.clearRetainingCapacity();
        var encoder: codec.Encoder = .{
            .catalog = &self.compiled.catalog,
            .allocator = self.allocator,
        };
        defer encoder.deinit();
        try encoder.encode(native.schema, native.word, &self.encoded);
        return self.encoded.items;
    }

    fn same(self: *Pair, event: usize, expected: data.graph.Value, actual: repr.Native) !void {
        const left = try self.reference.bytes(&expected);
        const right = try self.encode(actual);
        if (!std.mem.eql(u8, left, right))
            return self.fail(event, "value bytes differ: {any} vs {any}", .{ left, right });
    }

    fn step(self: *Pair, event: usize, fuel: u64) !bool {
        const start = self.reference.transitions;
        const reference: Reference = .{
            .session = self.reference,
            .slices = &self.tally.coverage.slices,
        };
        if (self.sweep) |sweep| sweep.begin(self.machine);
        var probe: refusal_sweep.Probe = .{
            .audit = refusal_check.Observer.init(self.allocator),
            .sweep = self.sweep,
        };
        defer probe.audit.deinit();
        const run = if (self.machine.ahead != null)
            repr.decide(.segment, engine.Engine.run, .{ self.machine, fuel })
        else
            repr.decide(.segment, engine.Engine.runObserved, .{ self.machine, fuel, &probe });
        if (probe.audit.failure) |err| return self.fail(
            event,
            "heap before instruction {?d}: {t}",
            .{ probe.audit.ip, err },
        );
        if (self.sweep) |sweep| {
            if (self.machine.ahead == null) {
                try sweep.count(self.heap.statistics.allocations);
            } else sweep.shadow(self.machine, fuel, arguments) catch |err|
                return self.fail(event, "T shadow of the ahead-of-time segment: {t}", .{err});
        }
        const actual: Actual = if (run) |decided| switch (decided) {
            .done => |outcome| .{ .outcome = outcome },
            .refused => |cause| {
                try self.refused(.{ .event = event, .fuel = fuel, .start = start }, cause, &probe);
                return false;
            },
        } else |err| .{ .failure = err };
        const observed = if (self.sweep) |sweep|
            sweep.reference(reference, null)
        else
            reference.run(null);
        const expected: Expected = if (observed) |observation|
            .{ .observation = observation }
        else |err|
            .{ .failure = err };
        try self.sweepCuts(event, fuel);
        if (expected == .failure or actual == .failure) {
            if (expected != .failure or actual != .failure or expected.failure != actual.failure)
                return self.fail(event, "errors differ: {any} vs {any}", .{ expected, actual });
            self.tally.errors += 1;
            return false;
        }
        if (self.reference.transitions != self.machine.transitions)
            return self.fail(event, "transitions {d} vs {d}", .{
                self.reference.transitions,
                self.machine.transitions,
            });
        return self.compare(event, expected.observation, actual.outcome);
    }

    const Segment = struct { event: usize, fuel: u64, start: u64 };

    fn refused(
        self: *Pair,
        segment: Segment,
        cause: repr.Cause,
        probe: *refusal_sweep.Probe,
    ) !void {
        if (self.sweep) |sweep| {
            const reference: Reference = .{
                .session = self.reference,
                .slices = &self.tally.coverage.slices,
            };
            const cut = try sweep.reference(reference, self.machine.transitions);
            if (cut != .progressed) return error.Mismatch;
        }
        if (self.machine.ahead == null or cause == .fuel) try refusal_check.check(
            self.allocator,
            self.machine,
            self.reference,
            cause,
            segment.start,
            segment.fuel,
        );
        if (self.machine.ahead == null and cause != .fuel)
            try probe.audit.unchanged(self.machine);
        try self.sweepCuts(segment.event, segment.fuel);
        if (cause == .fuel) {
            self.machine.discardCut();
            try self.expectEmpty();
            self.tally.fuel_cuts += 1;
        }
        self.tally.deferred += 1;
    }

    fn sweepCuts(self: *Pair, event: usize, fuel: u64) !void {
        if (builtin.is_test) if (self.sweep) |sweep| {
            const completed = self.reference.transitions - sweep.start;
            self.tally.cut_trials += sweep.run(self.machine, completed, fuel, arguments) catch |err|
                return self.fail(event, "allocation/fuel sweep: {t}", .{err});
        };
    }

    fn compare(
        self: *Pair,
        event: usize,
        expected: base.Observation,
        actual: engine.Outcome,
    ) !bool {
        switch (expected) {
            .requested => |request| {
                if (actual != .requested) return self.fail(
                    event,
                    "expected request, got {s}",
                    .{@tagName(actual)},
                );
                if (request.effect != actual.requested.effect) return self.fail(
                    event,
                    "effects differ: {d} vs {d}",
                    .{ request.effect, actual.requested.effect },
                );
                try self.same(event, request.payload, actual.requested.payload);
                self.tally.requests += 1;
                return self.answer(request.effect);
            },
            .yielded => {
                if (actual != .yielded) return self.fail(
                    event,
                    "expected yield, got {s}",
                    .{@tagName(actual)},
                );
                self.tally.yields += 1;
                if (self.sweep) |sweep| try sweep.history.append(self.allocator, .yielded);
                try self.reference.resumeYield();
                try self.machine.resumeYield();
                return true;
            },
            .completed => |result| {
                if (actual != .completed) return self.fail(
                    event,
                    "expected completion, got {s}",
                    .{@tagName(actual)},
                );
                try self.same(event, result, actual.completed);
                self.tally.completed += 1;
                self.heap.drop(
                    &self.compiled.catalog,
                    actual.completed.schema,
                    actual.completed.word,
                );
                try self.expectEmpty();
                return false;
            },
            .failed => |failure| {
                if (actual != .failed) return self.fail(
                    event,
                    "expected failure, got {s}",
                    .{@tagName(actual)},
                );
                try self.same(event, failure, actual.failed);
                self.tally.failed += 1;
                return false;
            },
            .progressed => return self.fail(event, "base stopped without an observation", .{}),
        }
    }

    fn expectEmpty(self: *const Pair) error{Leak}!void {
        if (self.heap.live_words == 0) return;
        std.debug.print("compiled fuzz seed {d}: {d} words leaked\n", .{
            self.seed, self.heap.live_words,
        });
        return error.Leak;
    }

    fn answer(self: *Pair, effect: p.Id) !bool {
        const schema = self.compiled.program.effects[@intCast(effect)].result;
        self.reply.clearRetainingCapacity();
        try generate.value(
            self.allocator,
            self.random,
            self.compiled.program.schemas,
            schema,
            &self.reply,
        );
        var decoder: codec.Codec = .{ .catalog = &self.compiled.catalog, .heap = self.heap };
        defer decoder.deinit();
        const decoded = repr.decide(.segment, codec.Codec.decode, .{
            &decoder,
            schema,
            self.reply.items,
        });
        const word = switch (try decoded) {
            .done => |word| word,
            .refused => {
                if (!self.reference.parked() or !self.machine.isParked() or
                    self.reference.transitions != self.machine.transitions) return error.Mismatch;
                self.tally.deferred += 1;
                return false;
            },
        };
        try self.reference.replyBridge(self.reference.program_identity, effect, self.reply.items);
        try self.machine.reply(.{ .word = word, .schema = schema });
        if (self.sweep) |sweep| {
            const bytes = try self.allocator.dupe(u8, self.reply.items);
            errdefer self.allocator.free(bytes);
            try sweep.history.append(self.allocator, .{ .reply = .{
                .effect = effect,
                .bytes = bytes,
            } });
        }
        return true;
    }
};

pub fn arguments(
    compiled: *const lower.Compiled,
    heap: *repr.Heap,
    bytes: []const u8,
    out: []repr.Native,
) ![]repr.Native {
    const program = compiled.program;
    const entry = program.functions[@intCast(program.roots.entry)];
    if (entry.inputs.len > out.len) return error.LimitExceeded;
    var decoder: codec.Codec = .{ .catalog = &compiled.catalog, .heap = heap };
    defer decoder.deinit();
    var reader: data.wire.Reader = .{ .input = bytes };
    for (entry.inputs, out[0..entry.inputs.len]) |slot, *native| {
        const schema = entry.layout.slots[@intCast(slot)];
        native.* = .{ .word = try decoder.read(schema, &reader), .schema = schema };
    }
    try reader.finish();
    return out[0..entry.inputs.len];
}

pub fn constrained(seed: u64, limits: Limits) Limits {
    var result = limits;
    switch (seed % 16) {
        3 => result.fuel = 1 + seed / 16 % 48,
        7 => result.engine.frames = 2 + @as(u32, @intCast(seed / 16 % 4)),
        11 => result.heap_words = 4 + seed / 16 % 32,
        else => {},
    }
    return result;
}

fn withBlobKernel(settings: generate.Settings) generate.Settings {
    var widened = settings;
    widened.blob_kernel = true;
    return widened;
}

pub fn genericOps(allocator: std.mem.Allocator, ops: []const kci.Op) ![]kci.Op {
    const copy = try allocator.dupe(kci.Op, ops);
    for (copy) |*op| {
        op.class = .generic;
        op.handler = kci.handler(op.code, op.class);
    }
    return copy;
}

pub fn differential(
    allocator: std.mem.Allocator,
    seed: u64,
    settings: generate.Settings,
    unconstrained: Limits,
    tally: *Tally,
) !void {
    const limits = constrained(seed, unconstrained);
    var prng = std.Random.DefaultPrng.init(seed);
    var case = try generate.case(allocator, prng.random(), withBlobKernel(settings));
    defer case.deinit(allocator);
    const admitted = try data.program_image.Admitted.decode(allocator, case.image);
    defer admitted.deinit();
    const bridge: profile.Bridge = .{ .effects = admitted.program().effects };
    try tally.coverage.record(admitted, bridge);
    var reference = try base.Session.initImage(allocator, case.image, case.arguments, bridge);
    defer reference.deinit();
    const lowered = try lower.compile(allocator, admitted, .{});
    defer lowered.deinit();
    const image = lowered.image;
    const classes = if (limits.generic) try genericOps(allocator, image.ops) else &.{};
    defer allocator.free(classes);
    const edges = try allocator.dupe(kci.Edge, if (limits.scratch) image.edges else &.{});
    defer allocator.free(edges);
    for (edges) |*edge| edge.straight = false;
    var plain = lowered.*;
    if (limits.generic) plain.image.ops = classes;
    if (limits.scratch) plain.image.edges = edges;
    const compiled = &plain;
    var heap: repr.Heap = .{ .backing = allocator, .limit_words = limits.heap_words };
    defer heap.deinit();
    var machine = try engine.Engine.init(allocator, compiled, &heap, limits.engine);
    defer machine.deinit();
    machine.ahead = if (limits.generic or limits.scratch) null else limits.ahead;
    var inputs: [8]repr.Native = undefined;
    tally.programs += 1;
    const source = case.arguments;
    const decoding = repr.decide(.segment, arguments, .{ compiled, &heap, source, &inputs });
    const decoded = switch (try decoding) {
        .done => |natives| natives,
        .refused => {
            if (machine.transitions != 0 or reference.transitions != 0) return error.Mismatch;
            tally.deferred += 1;
            return;
        },
    };
    try machine.start(compiled.image.entry, decoded);
    var sweep: refusal_sweep.Sweep = .{ .allocator = allocator, .input = case.arguments };
    defer sweep.deinit();
    var pair: Pair = .{
        .sweep = if (builtin.is_test) &sweep else null,
        .allocator = allocator,
        .seed = seed,
        .random = prng.random(),
        .reference = &reference,
        .machine = &machine,
        .compiled = compiled,
        .heap = &heap,
        .tally = tally,
    };
    defer pair.encoded.deinit(allocator);
    defer pair.reply.deinit(allocator);
    for (0..limits.events_max) |event| {
        if (!try pair.step(event, limits.fuel)) break;
    }
    tally.transitions += reference.transitions;
    tally.in_place += heap.statistics.in_place;
    tally.copied += heap.statistics.copied;
    tally.shells += heap.statistics.shells;
}

const Code = @import("code.zig").Code;
const compiled_session = @import("session.zig");

pub const Law = enum {
    balance,
    containment,
    capacity,
    deference,
    poisoned,
    progress,
    reoptimization,
    residue,
    start,
    transcript,

    pub fn clause(self: Law) []const u8 {
        return switch (self) {
            .balance => "a completed run outside a transaction holds no heap words",
            .containment => "O2'(1) containment",
            .capacity => "O2'(2) no semantic effect",
            .deference => "O2'(3) compiled limits defer to the base",
            .poisoned => "O2'(2) poisoned as the base outside a transaction or after a commit",
            .progress => "O2'(4) progress",
            .reoptimization => "reoptimization fits its independent structural and resident bounds",
            .residue => "spec 2.9 fallback residue",
            .start => "O2'(3) start defers to the base",
            .transcript => "O1 transcript",
        };
    }
};

pub const Meter = struct {
    parent: std.mem.Allocator,
    limit: usize = std.math.maxInt(usize),
    live: usize = 0,
    required: u64 = 0,
    peak: u64 = 0,
    requests: usize = 0,
    fail_at: ?usize = null,
    exhaust: bool = false,
    failures: usize = 0,
    trace: ?*std.ArrayList(Entry) = null,
    lost: bool = false,
    metered: bool = false,

    pub const Entry = struct { length: usize, live: usize, released: bool };

    pub fn allocator(self: *Meter) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = release,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }

    pub fn mark(self: *Meter) void {
        self.required = self.live;
    }

    fn record(self: *Meter, entry: Entry) void {
        const trace = self.trace orelse return;
        trace.append(self.parent, entry) catch {
            self.lost = true;
        };
    }

    fn allocate(
        context: *anyopaque,
        length: usize,
        alignment: std.mem.Alignment,
        ra: usize,
    ) ?[*]u8 {
        const self: *Meter = @ptrCast(@alignCast(context));
        const index = self.requests;
        self.requests += 1;
        self.record(.{ .length = length, .live = self.live, .released = false });
        const required = @as(u64, self.live) +| length;
        self.required = @max(self.required, required);
        if (self.metered) self.peak = @max(self.peak, required);
        const injected = if (self.fail_at) |at|
            (if (self.exhaust) index >= at else index == at)
        else
            false;
        if (injected or required > self.limit) {
            self.failures += 1;
            return null;
        }
        const result = self.parent.rawAlloc(length, alignment, ra) orelse return null;
        self.live += length;
        return result;
    }

    fn release(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Meter = @ptrCast(@alignCast(context));
        self.record(.{ .length = bytes.len, .live = self.live, .released = true });
        self.parent.rawFree(bytes, alignment, ra);
        self.live -= bytes.len;
    }
};

pub const Sentinel = struct {
    backing: std.mem.Allocator,
    armed: bool = false,
    attempts: usize = 0,

    pub fn allocator(self: *Sentinel) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .free = release,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
        } };
    }

    fn allocate(
        context: *anyopaque,
        length: usize,
        alignment: std.mem.Alignment,
        ra: usize,
    ) ?[*]u8 {
        const self: *Sentinel = @ptrCast(@alignCast(context));
        if (!self.armed) return self.backing.rawAlloc(length, alignment, ra);
        self.attempts += 1;
        return null;
    }

    fn release(context: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Sentinel = @ptrCast(@alignCast(context));
        self.backing.rawFree(bytes, alignment, ra);
    }
};

pub const Ratio = struct {
    samples: u64 = 0,
    minimum: f64 = std.math.inf(f64),
    maximum: f64 = 0,
    log_sum: f64 = 0,

    fn add(self: *Ratio, compiled: u64, reference: u64) void {
        if (compiled == 0 or reference == 0) return;
        const value = @as(f64, @floatFromInt(compiled)) / @as(f64, @floatFromInt(reference));
        self.samples += 1;
        self.minimum = @min(self.minimum, value);
        self.maximum = @max(self.maximum, value);
        self.log_sum += @log(value);
    }

    pub fn geometricMean(self: Ratio) f64 {
        if (self.samples == 0) return 0;
        return @exp(self.log_sum / @as(f64, @floatFromInt(self.samples)));
    }
};

pub const Sessions = struct {
    sessions: u64 = 0,
    slices: Slices = .{},
    refused: u64 = 0,
    replies_refused: u64 = 0,
    events: u64 = 0,
    budgeted: u64 = 0,
    start_capacity: u64 = 0,
    capacity: u64 = 0,
    rungs: u64 = 0,
    rollbacks: u64 = 0,
    poisoned: u64 = 0,
    residue: u64 = 0,
    residue_pinned: u64 = 0,
    swept: u64 = 0,
    deopts: u64 = 0,
    reopts: u64 = 0,
    reopt_begins: u64 = 0,
    reopt_blocked: u64 = 0,
    reopt_metered: u64 = 0,
    reopt_bounded: u64 = 0,
    reopt_unbounded: u64 = 0,
    reopt_kept: u64 = 0,
    balanced: u64 = 0,
    ratio: Ratio = .{},
    later: Later = .{},
};

pub const Sites = struct {
    conversion: u64 = 0,
    shed: u64 = 0,
    restore: u64 = 0,
    materialize: u64 = 0,
    base: u64 = 0,
};

pub const Later = struct {
    sweeps: u64 = 0,
    trials: u64 = 0,
    absorbed: u64 = 0,
    outside: Sites = .{},
    inside: Sites = .{},
    committed: Sites = .{},
};

const Site = std.meta.FieldEnum(Sites);

const Setup = enum { native, stored, pinned, committed };

const Injection = struct { index: usize, exhaust: bool };

const Trial = struct { requests: usize, failures: usize, deopted: bool };

fn entryArguments(
    allocator: std.mem.Allocator,
    random: std.Random,
    program: data.activation.Program,
    out: *std.ArrayList(u8),
) !void {
    const entry = program.functions[@intCast(program.roots.entry)];
    const broken = random.uintLessThan(usize, entry.inputs.len * 2);
    for (entry.inputs, 0..) |slot, index| {
        const schema = entry.layout.slots[@intCast(slot)];
        if (index == broken) {
            try generate.invalid(allocator, random, program.schemas, schema, out);
        } else try generate.value(allocator, random, program.schemas, schema, out);
    }
}

fn reply(
    allocator: std.mem.Allocator,
    random: std.Random,
    program: data.activation.Program,
    effect: p.Id,
    out: *std.ArrayList(u8),
) !void {
    const schema = program.effects[@intCast(effect)].result;
    out.clearRetainingCapacity();
    if (random.uintLessThan(u8, 4) == 0) {
        try generate.invalid(allocator, random, program.schemas, schema, out);
    } else try generate.value(allocator, random, program.schemas, schema, out);
}

pub const Plan = struct {
    quantum: ?u64,
    limits: compiled_session.Limits,
    resident_bytes: ?usize = null,
    sweep: bool = false,
    poisoning: bool = false,
};

const resident_limits = [_]usize{ 1 << 6, 1 << 8, 1 << 10, 1 << 12, 1 << 14, 1 << 16, 1 << 18 };

const open_limits: compiled_session.Limits = .{
    .main = .{ .registers = 1 << 15, .frames = 1 << 10 },
    .projector = .{ .registers = 1 << 10, .frames = 1 << 4 },
};

pub fn plan(seed: u64) Plan {
    var limits = open_limits;
    var quantum: ?u64 = null;
    switch (seed % 8) {
        1 => quantum = 1 + seed / 8 % 5,
        3 => limits.main.frames = 2 + @as(u32, @intCast(seed / 8 % 3)),
        5 => limits.heap_words = 4 + seed / 8 % 40,
        else => {},
    }
    if (seed % 3 != 0) return .{ .quantum = quantum, .limits = limits, .sweep = seed % 4 == 0 };
    limits.main.registers = 1 << 9;
    limits.main.frames = @min(limits.main.frames, 1 << 6);
    limits.projector = .{ .registers = 1 << 6, .frames = 1 << 2 };
    limits.heap_words = @min(limits.heap_words, 2 + seed / 3 % 24);
    return .{
        .quantum = quantum,
        .limits = limits,
        .resident_bytes = resident_limits[@intCast(seed / 3 % resident_limits.len)],
        .poisoning = seed / 3 % 4 == 2,
    };
}

fn reoptimizable(session: *const compiled_session.Session) bool {
    return switch (session.phase) {
        .fallback => |*fallback| fallback.parked(),
        .stored => true,
        else => false,
    };
}

const need = @import("fuzz_need.zig");

fn deopted(session: *const compiled_session.Session) u64 {
    const counts = session.deopts;
    return counts.fuel + counts.depth + counts.allocation;
}

const Origin = union(enum) {
    initial,
    parked: struct { state: []u8, reply: []u8, effect: p.Id, payload: usize },

    fn deinit(self: *Origin, allocator: std.mem.Allocator) void {
        if (self.* == .parked) {
            allocator.free(self.parked.state);
            allocator.free(self.parked.reply);
        }
        self.* = .initial;
    }
};

const Observed = struct {
    tag: std.meta.Tag(base.Observation),
    effect: p.Id = 0,
    value: []u8 = &.{},
    state: ?[]u8 = null,

    fn deinit(self: *Observed, allocator: std.mem.Allocator) void {
        allocator.free(self.value);
        if (self.state) |bytes| allocator.free(bytes);
        self.* = undefined;
    }

    fn same(self: *const Observed, other: *const Observed) bool {
        if (self.tag != other.tag or self.effect != other.effect) return false;
        if (!std.mem.eql(u8, self.value, other.value)) return false;
        if ((self.state == null) != (other.state == null)) return false;
        const left = self.state orelse return true;
        return std.mem.eql(u8, left, other.state.?);
    }
};

const Settled = union(enum) { observation: base.Observation, failure: anyerror };

fn settle(session: anytype, quantum: ?u64) Settled {
    for (0..runs_max) |_| {
        const observation = session.run(quantum) catch |err| return .{ .failure = err };
        if (observation != .progressed) return .{ .observation = observation };
    }
    return .{ .failure = error.Runaway };
}

const Drive = struct {
    allocator: std.mem.Allocator,
    seed: u64,
    random: std.Random,
    program: data.activation.Program,
    prepared: *const base.Prepared,
    input: []const u8,
    chosen: Plan,
    tally: *Sessions,
    stage: *const Stage,
    reference: *base.Session,
    candidate: *compiled_session.Session,
    meter: *Meter,
    reference_meter: *Meter,
    sentinel: *const Sentinel,
    limit: usize,
    origin: Origin = .initial,
    reply: std.ArrayList(u8) = .empty,
    replies: std.ArrayList(Recorded) = .empty,
    trace: std.ArrayList(Meter.Entry) = .empty,
    twin: std.ArrayList(Meter.Entry) = .empty,
    later_events: usize = 0,

    const Recorded = struct { effect: p.Id, bytes: []u8 };

    const Refusals = struct {
        observe: anyerror,
        checkpoint: anyerror,
        begin: anyerror,
        reply: anyerror,
        run: anyerror,
    };

    fn deinit(self: *Drive) void {
        self.origin.deinit(self.allocator);
        self.reply.deinit(self.allocator);
        for (self.replies.items) |recorded| self.allocator.free(recorded.bytes);
        self.replies.deinit(self.allocator);
        self.trace.deinit(self.allocator);
        self.twin.deinit(self.allocator);
    }

    fn fail(
        self: *Drive,
        event: usize,
        law: Law,
        comptime reason: []const u8,
        details: anytype,
    ) Mismatch {
        std.debug.print(
            "compiled session fuzz seed {d} event {d} [{s}]: " ++ reason ++ "\n",
            .{ self.seed, event, law.clause() } ++ details,
        );
        return error.Mismatch;
    }

    fn open(self: *Drive, event: usize) !compiled_session.Session.Transaction {
        return self.transact(event, self.candidate, self.meter);
    }

    fn transact(
        self: *Drive,
        event: usize,
        session: *compiled_session.Session,
        meter: *const Meter,
    ) !compiled_session.Session.Transaction {
        if (!reoptimizable(session) or session.poisoned or session.pinned != null or
            (session.phase == .fallback and session.phase.fallback.transacting()))
            return session.begin();
        var before = try Parked.capture(self.allocator, session);
        defer before.deinit(self.allocator);
        const estimate = try need.estimate(self.allocator, session);
        const room = meter.limit -| meter.live;
        const failures = meter.failures;
        const eligible = if (estimate) |upper| upper.fitting(session.limits) else null;
        const checked = if (meter.fail_at == null) eligible else null;
        const blocked = session.deopts.blocked;
        self.tally.reopt_begins += 1;
        if (estimate == null) self.tally.reopt_unbounded += 1 else self.tally.reopt_bounded += 1;
        var transaction = session.begin() catch |err| {
            if (session.deopts.blocked != blocked) {
                try self.judge(event, session, &before, checked, room, meter.failures != failures);
            } else if (session.phase == .fallback or session.phase == .stored) {
                try self.preserved(event, session, &before);
            }
            return err;
        };
        errdefer transaction.rollback();
        if (session.deopts.blocked != blocked or reoptimizable(session)) {
            try self.judge(event, session, &before, checked, room, meter.failures != failures);
            if (session.deopts.blocked != blocked + 1)
                return self.fail(event, .transcript, "stayed without recording one refusal", .{});
        }
        return transaction;
    }

    const Parked = struct {
        phase: PhaseTag,
        transitions: u64,
        fallback_transitions: u64,
        state: []u8,
        command: []u8,
        event: []u8,
        replied: bool,
        effect: u32,
        schema: u64,
        poisoned: bool,

        fn capture(allocator: std.mem.Allocator, session: *compiled_session.Session) !Parked {
            const stored = session.phase == .stored;
            const state = switch (session.phase) {
                .fallback => |*fallback| try fallback.checkpointOn(allocator, allocator),
                .stored => |retained| try allocator.dupe(u8, retained.state),
                else => return error.InvalidState,
            };
            errdefer allocator.free(state);
            const command = try allocator.dupe(u8, session.command);
            errdefer allocator.free(command);
            return .{
                .phase = std.meta.activeTag(session.phase),
                .transitions = session.transitions,
                .fallback_transitions = if (stored) 0 else session.phase.fallback.transitions,
                .state = state,
                .command = command,
                .event = try allocator.dupe(u8, session.event.items),
                .replied = stored and session.phase.stored.replied,
                .effect = if (stored) session.phase.stored.effect else 0,
                .schema = if (stored) session.phase.stored.schema else 0,
                .poisoned = session.poisoned,
            };
        }

        fn deinit(self: Parked, allocator: std.mem.Allocator) void {
            allocator.free(self.event);
            allocator.free(self.command);
            allocator.free(self.state);
        }

        fn same(self: Parked, other: Parked) bool {
            return self.phase == other.phase and self.transitions == other.transitions and
                self.fallback_transitions == other.fallback_transitions and
                self.replied == other.replied and self.effect == other.effect and
                self.schema == other.schema and self.poisoned == other.poisoned and
                std.mem.eql(u8, self.state, other.state) and
                std.mem.eql(u8, self.command, other.command) and
                std.mem.eql(u8, self.event, other.event);
        }
    };

    fn preserved(
        self: *Drive,
        event: usize,
        session: *compiled_session.Session,
        before: *const Parked,
    ) !void {
        if (!reoptimizable(session))
            return self.fail(event, .capacity, "a refused reoptimization changed phase", .{});
        const after = try Parked.capture(self.allocator, session);
        defer after.deinit(self.allocator);
        if (!before.same(after)) return self.fail(
            event,
            .capacity,
            "a refused reoptimization changed parked state",
            .{},
        );
    }

    fn judge(
        self: *Drive,
        event: usize,
        session: *compiled_session.Session,
        before: *const Parked,
        eligible: ?u64,
        room: u64,
        metered: bool,
    ) !void {
        try self.preserved(event, session, before);
        self.tally.reopt_kept += 1;
        self.tally.reopt_blocked += 1;
        const bytes = eligible orelse return;
        if (bytes <= room) return self.fail(
            event,
            .reoptimization,
            "blocked with an upper bound of {d} bytes and {d} free",
            .{ bytes, room },
        );
        if (metered) self.tally.reopt_metered += 1;
    }

    fn lift(self: *Drive) void {
        self.meter.limit = std.math.maxInt(usize);
        self.meter.fail_at = null;
    }

    fn bound(self: *Drive) void {
        self.meter.limit = self.limit;
        self.meter.mark();
    }

    fn contained(self: *Drive, event: usize) !void {
        if (self.sentinel.attempts != 0)
            return self.fail(
                event,
                .containment,
                "per-session memory reached the code allocator",
                .{},
            );
    }

    fn observed(self: *Drive) !Observed {
        self.lift();
        return self.snapshot(self.candidate);
    }

    fn snapshot(self: *Drive, session: *compiled_session.Session) !Observed {
        const observation = try session.observe();
        var result: Observed = .{ .tag = observation };
        errdefer result.deinit(self.allocator);
        const value: ?data.graph.Value = switch (observation) {
            .requested => |request| request.payload,
            .completed, .failed => |value| value,
            .progressed, .yielded => null,
        };
        if (observation == .requested) result.effect = observation.requested.effect;
        if (value) |item| result.value = try self.allocator.dupe(
            u8,
            try session.bytes(&item),
        );
        if (observation == .requested or observation == .progressed)
            result.state = try session.checkpoint(self.allocator);
        return result;
    }

    fn unchanged(self: *Drive, event: usize, before: *const Observed) !void {
        self.lift();
        try self.remains(event, self.candidate, before);
    }

    fn remains(
        self: *Drive,
        event: usize,
        session: *compiled_session.Session,
        before: *const Observed,
    ) !void {
        var after = self.snapshot(session) catch |err|
            return self.fail(
                event,
                .capacity,
                "a capacity failure changed the session: {s}",
                .{@errorName(err)},
            );
        defer after.deinit(self.allocator);
        if (!before.same(&after))
            return self.fail(
                event,
                .capacity,
                "a capacity failure changed the observation or checkpoint",
                .{},
            );
    }

    fn tighten(self: *Drive) void {
        if (self.chosen.resident_bytes == null) return;
        const slack = slacks[self.random.uintLessThan(usize, slacks.len)];
        self.limit = self.meter.live +| slack;
    }

    fn raise(self: *Drive, event: usize, before: *const Observed, failures: usize) !void {
        const required = self.meter.required;
        try self.refusedByMeter(event, failures);
        try self.unchanged(event, before);
        self.climb(required);
    }

    fn refusedByMeter(self: *Drive, event: usize, failures: usize) !void {
        if (self.meter.failures == failures)
            return self.fail(event, .deference, "OutOfMemory without a refusal of the meter", .{});
    }

    fn climb(self: *Drive, required: u64) void {
        const bytes = std.math.cast(usize, required) orelse std.math.maxInt(usize);
        self.limit = @max(self.limit *| 2, bytes);
        self.tally.rungs += 1;
    }

    fn poisoned(self: *Drive, event: usize, before: *const Observed, failures: usize) !void {
        const required = self.meter.required;
        try self.refusedByMeter(event, failures);
        try self.likeBase(event);
        self.climb(required);
        try self.restart(event);
        try self.unchanged(event, before);
    }

    fn likeBase(self: *Drive, event: usize) !void {
        self.lift();
        try self.refusesAsBase(event, self.candidate, "a run", .{});
    }

    fn refusesAsBase(
        self: *Drive,
        event: usize,
        session: *compiled_session.Session,
        comptime where: []const u8,
        context: anytype,
    ) !void {
        const actual = self.refusals(session);
        const unmatched = where ++ ": no base run here fails for capacity";
        const expected = try self.poisonedBase(false) orelse try self.poisonedBase(true) orelse
            return self.fail(event, .poisoned, unmatched, context);
        const differs = where ++ ": refusals {any}, the base's {any}";
        if (!std.meta.eql(expected, actual))
            return self.fail(event, .poisoned, differs, context ++ .{ actual, expected });
        self.tally.poisoned += 1;
    }

    fn poisonedBase(self: *Drive, exhaust: bool) !?Refusals {
        for (0..sweep_max) |index| {
            var meter: Meter = .{ .parent = self.allocator };
            var twin = try self.reopen(meter.allocator());
            defer twin.deinit();
            meter.fail_at = meter.requests + index;
            meter.exhaust = exhaust;
            const settled = settle(Reference{ .session = &twin }, self.chosen.quantum);
            meter.fail_at = null;
            meter.exhaust = false;
            if (meter.failures == 0) return null;
            if (settled == .failure and settled.failure == error.OutOfMemory and twin.poisoned)
                return self.refusals(&twin);
        }
        return null;
    }

    fn refusals(self: *Drive, session: anytype) Refusals {
        const observe: anyerror = if (session.observe()) |_| error.Accepted else |err| err;
        const checkpoint: anyerror = if (session.checkpoint(self.allocator)) |bytes| accepted: {
            self.allocator.free(bytes);
            break :accepted error.Accepted;
        } else |err| err;
        const begin: anyerror = if (session.begin()) |opened| accepted: {
            var transaction = opened;
            transaction.rollback();
            break :accepted error.Accepted;
        } else |err| err;
        const identity = self.reference.program_identity;
        const reply_: anyerror = if (session.replyBridge(identity, 0, &.{})) |_|
            error.Accepted
        else |err|
            err;
        const runner = if (@TypeOf(session) == *base.Session)
            Reference{ .session = session }
        else
            session;
        const run: anyerror = if (runner.run(self.chosen.quantum)) |_|
            error.Accepted
        else |err|
            err;
        return .{
            .observe = observe,
            .checkpoint = checkpoint,
            .begin = begin,
            .reply = reply_,
            .run = run,
        };
    }

    fn restart(self: *Drive, event: usize) !void {
        for (0..rungs_max) |_| {
            try self.renew(event);
            self.bound();
            const failures = self.meter.failures;
            if (try self.replay(event)) return;
            try self.refusedByMeter(event, failures);
            self.climb(self.meter.required);
        }
        return self.fail(event, .progress, "the restart ladder does not progress at {d}", .{
            self.limit,
        });
    }

    fn renew(self: *Drive, event: usize) !void {
        self.lift();
        const held = self.meter.live;
        const fresh = try self.stage.candidate(self.chosen, self.meter.allocator());
        const owned = self.meter.live - held;
        self.tally.deopts += deopted(self.candidate);
        self.tally.reopts += self.candidate.deopts.reopts;
        self.candidate.deinit();
        self.candidate.* = fresh;
        if (self.meter.live != owned)
            return self.fail(event, .containment, "a poisoned session keeps {d} bytes", .{
                self.meter.live -% owned,
            });
    }

    fn replay(self: *Drive, event: usize) !bool {
        const identity = self.reference.program_identity;
        for (self.replies.items) |recorded| {
            const settled = settle(self.candidate, self.chosen.quantum);
            if (settled == .failure) {
                if (settled.failure != error.OutOfMemory)
                    return self.fail(event, .transcript, "a replay failed: {s}", .{
                        @errorName(settled.failure),
                    });
                try self.likeBase(event);
                return false;
            }
            const observation = settled.observation;
            if (observation != .requested or observation.requested.effect != recorded.effect)
                return self.fail(event, .transcript, "a replay diverged", .{});
            self.candidate.replyBridge(identity, recorded.effect, recorded.bytes) catch |err| {
                if (err != error.OutOfMemory)
                    return self.fail(event, .transcript, "a replayed reply failed: {s}", .{
                        @errorName(err),
                    });
                return false;
            };
        }
        return true;
    }

    fn record(self: *Drive, effect: p.Id) !void {
        const bytes = try self.allocator.dupe(u8, self.reply.items);
        errdefer self.allocator.free(bytes);
        try self.replies.append(self.allocator, .{ .effect = effect, .bytes = bytes });
    }

    fn exchange(self: *Drive, event: usize) !bool {
        self.tally.events += 1;
        try self.sweepLater(event);
        const actual = try self.advance(event);
        try self.contained(event);
        self.lift();
        self.reference_meter.metered = true;
        const reference: Reference = .{ .session = self.reference, .slices = &self.tally.slices };
        const expected = settle(reference, self.chosen.quantum);
        self.reference_meter.metered = false;
        const requested = try self.agree(event, expected, actual);
        if (!requested) return false;
        return self.answer(event, expected.observation.requested);
    }

    fn advance(self: *Drive, event: usize) !Settled {
        const budgeted = self.chosen.resident_bytes != null;
        self.tighten();
        const poisoning = self.chosen.poisoning;
        for (0..rungs_max) |rungs| {
            const transactional = !poisoning and
                (budgeted or self.random.uintLessThan(u8, 3) == 0);
            const kept = transactional or poisoning;
            var before: ?Observed = if (kept) try self.observed() else null;
            defer if (before) |*item| item.deinit(self.allocator);
            self.bound();
            const opening = self.meter.failures;
            var transaction = if (transactional) self.open(event) catch |err| {
                if (err != error.OutOfMemory) return err;
                try self.raise(event, &before.?, opening);
                continue;
            } else null;
            const native = self.candidate.phase != .fallback;
            const deopts = deopted(self.candidate);
            const running = self.meter.failures;
            self.trace.clearRetainingCapacity();
            self.meter.trace = &self.trace;
            self.meter.metered = true;
            const actual = settle(self.candidate, self.chosen.quantum);
            self.meter.metered = false;
            self.meter.trace = null;
            const exhausted = actual == .failure and actual.failure == error.OutOfMemory;
            if (exhausted) {
                if (!budgeted)
                    return self.fail(
                        event,
                        .deference,
                        "a capacity failure without a resident budget",
                        .{},
                    );
                const active = if (transaction) |*item| item else {
                    try self.poisoned(event, &before.?, running);
                    continue;
                };
                active.rollback();
                self.tally.capacity += 1;
                try self.raise(event, &before.?, running);
                continue;
            }
            if (native and self.candidate.phase == .fallback and deopted(self.candidate) > deopts)
                try self.residue(event, transaction != null);
            const active = if (transaction) |*item| item else return actual;
            if (rungs + 1 < rungs_max and self.random.uintLessThan(u8, 4) == 0) {
                active.rollback();
                self.tally.rollbacks += 1;
                try self.unchanged(event, &before.?);
                continue;
            }
            active.commit();
            return actual;
        }
        return self.fail(
            event,
            .progress,
            "the capacity ladder does not progress at {d}",
            .{self.limit},
        );
    }

    fn reopen(self: *Drive, resident: std.mem.Allocator) !base.Session {
        const effects: profile.Bridge = .{ .effects = self.program.effects };
        switch (self.origin) {
            .initial => return base.Session.start(resident, self.prepared, self.input, effects),
            .parked => |state| {
                var restored = try base.Session.restore(
                    resident,
                    self.prepared,
                    state.state,
                    effects,
                );
                errdefer restored.deinit();
                try restored.replyBridge(restored.program_identity, state.effect, state.reply);
                return restored;
            },
        }
    }

    fn pinnedBound(self: *const Drive) usize {
        return switch (self.origin) {
            .initial => self.input.len + self.literalsBytes(),
            .parked => |state| state.state.len + state.reply.len + state.payload,
        };
    }

    fn literalsBytes(self: *const Drive) usize {
        const entry = self.program.functions[@intCast(self.program.roots.entry)];
        return entry.inputs.len * @sizeOf(p.Literal);
    }

    fn residue(self: *Drive, event: usize, pinned: bool) !void {
        const excess: usize = if (pinned) self.pinnedBound() else 0;
        var meter: Meter = .{ .parent = self.allocator, .limit = self.limit -| excess };
        var twin = try self.reopen(meter.allocator());
        defer twin.deinit();
        self.twin.clearRetainingCapacity();
        meter.trace = &self.twin;
        _ = settle(Reference{ .session = &twin }, self.chosen.quantum);
        meter.trace = null;
        if (self.meter.lost or meter.lost) return error.OutOfMemory;
        const expected = self.twin.items;
        const actual = self.trace.items;
        if (actual.len < expected.len)
            return self.fail(
                event,
                .residue,
                "the fallback made fewer requests than the base",
                .{},
            );
        const suffix = actual[actual.len - expected.len ..];
        for (suffix, expected) |left, right| {
            if (left.length != right.length or left.released != right.released)
                return self.fail(
                    event,
                    .residue,
                    "the fallback requests differ from the base",
                    .{},
                );
            if (left.live -% right.live != excess) return self.fail(
                event,
                .residue,
                "{d} compiled bytes held while the base runs, {d} pinned",
                .{ left.live -% right.live, excess },
            );
        }
        if (pinned) self.tally.residue_pinned += 1 else self.tally.residue += 1;
    }

    fn agree(self: *Drive, event: usize, expected: Settled, actual: Settled) !bool {
        if (expected == .failure or actual == .failure) {
            if (expected != .failure or actual != .failure or expected.failure != actual.failure)
                return self.fail(
                    event,
                    .transcript,
                    "outcomes differ: {any} vs {any}",
                    .{ expected, actual },
                );
            return false;
        }
        const left = expected.observation;
        const right = actual.observation;
        if (std.meta.activeTag(left) != std.meta.activeTag(right))
            return self.fail(
                event,
                .transcript,
                "observations differ: {any} vs {any}",
                .{ left, right },
            );
        if (self.reference.transitions != self.candidate.transitions)
            return self.fail(event, .transcript, "transitions {d} vs {d}", .{
                self.reference.transitions,
                self.candidate.transitions,
            });
        try self.values(event, left, right);
        if (right == .completed) try self.balanced(event);
        return left == .requested;
    }

    fn balanced(self: *Drive, event: usize) !void {
        if (self.candidate.pinned != null) return;
        const executor = self.candidate.executor orelse return;
        if (executor.heap.live_words != 0) return self.fail(
            event,
            .balance,
            "{d} heap words in {d} cells stay live",
            .{ executor.heap.live_words, executor.heap.live_cells },
        );
        self.tally.balanced += 1;
    }

    fn values(self: *Drive, event: usize, left: base.Observation, right: base.Observation) !void {
        const pair: ?[2]data.graph.Value = switch (left) {
            .requested => |request| .{ request.payload, right.requested.payload },
            .completed => |value| .{ value, right.completed },
            .failed => |value| .{ value, right.failed },
            .progressed, .yielded => null,
        };
        if (pair) |both| {
            const expected = try self.reference.bytes(&both[0]);
            const actual = try self.candidate.bytes(&both[1]);
            if (!std.mem.eql(u8, expected, actual))
                return self.fail(event, .transcript, "value bytes differ", .{});
        }
        if (left != .requested) return;
        if (left.requested.effect != right.requested.effect)
            return self.fail(event, .transcript, "effects differ", .{});
        const expected = try self.reference.checkpoint(self.allocator);
        defer self.allocator.free(expected);
        const actual = try self.candidate.checkpoint(self.allocator);
        defer self.allocator.free(actual);
        if (!std.mem.eql(u8, expected, actual))
            return self.fail(event, .transcript, "outer checkpoints differ", .{});
    }

    const Request = @FieldType(base.Observation, "requested");

    fn answer(self: *Drive, event: usize, request: Request) !bool {
        var before = try self.observed();
        defer before.deinit(self.allocator);
        const identity = self.reference.program_identity;
        const effect = request.effect;
        const schema = self.program.effects[@intCast(effect)].result;
        for (0..replies_max) |attempt| {
            if (attempt + 1 == replies_max) {
                self.reply.clearRetainingCapacity();
                const schemas = self.program.schemas;
                try generate.value(self.allocator, self.random, schemas, schema, &self.reply);
            } else try reply(self.allocator, self.random, self.program, effect, &self.reply);
            const actual: anyerror = switch (try self.replied(event, &before, identity, effect)) {
                .accepted => error.Accepted,
                .refused => |err| err,
            };
            self.reference_meter.metered = true;
            const expected: anyerror = if (self.reference.replyBridge(
                identity,
                effect,
                self.reply.items,
            )) |_| error.Accepted else |err| err;
            self.reference_meter.metered = false;
            try self.contained(event);
            if (expected != actual) return self.fail(
                event,
                .transcript,
                "replies differ: {s} vs {s}",
                .{ @errorName(expected), @errorName(actual) },
            );
            if (expected != error.Accepted) {
                self.tally.replies_refused += 1;
                continue;
            }
            const state = before.state orelse return error.InvalidState;
            if (self.chosen.poisoning) try self.record(effect);
            const copy = try self.allocator.dupe(u8, self.reply.items);
            errdefer self.allocator.free(copy);
            const owned = try self.allocator.dupe(u8, state);
            self.origin.deinit(self.allocator);
            self.origin = .{ .parked = .{
                .state = owned,
                .reply = copy,
                .effect = effect,
                .payload = before.value.len,
            } };
            return true;
        }
        return false;
    }

    const Reply = union(enum) { accepted, refused: anyerror };

    fn replied(
        self: *Drive,
        event: usize,
        before: *const Observed,
        identity: [32]u8,
        effect: p.Id,
    ) !Reply {
        if (self.candidate.phase != .fallback) return self.swept(event, before, identity, effect);
        self.tighten();
        for (0..rungs_max) |_| {
            self.bound();
            const base_reply = self.candidate.phase == .fallback;
            const opening = self.meter.failures;
            var transaction = if (base_reply) self.open(event) catch |err| {
                if (err != error.OutOfMemory) return err;
                try self.raise(event, before, opening);
                continue;
            } else null;
            const replying = self.meter.failures;
            self.meter.metered = true;
            const accepted = self.candidate.replyBridge(identity, effect, self.reply.items);
            self.meter.metered = false;
            if (accepted) |_| {
                if (transaction) |*active| active.commit();
                return .accepted;
            } else |err| {
                if (transaction) |*active| active.rollback();
                if (err != error.OutOfMemory) return .{ .refused = err };
                if (self.chosen.resident_bytes == null)
                    return self.fail(
                        event,
                        .deference,
                        "a reply failed without a resident budget",
                        .{},
                    );
                self.tally.capacity += 1;
                try self.raise(event, before, replying);
            }
        }
        return self.fail(
            event,
            .progress,
            "the capacity ladder does not progress at {d}",
            .{self.limit},
        );
    }

    fn swept(
        self: *Drive,
        event: usize,
        before: *const Observed,
        identity: [32]u8,
        effect: p.Id,
    ) !Reply {
        for (0..sweep_max) |index| {
            self.lift();
            const failures = self.meter.failures;
            self.meter.fail_at = self.meter.requests + index;
            self.meter.metered = true;
            const accepted = self.candidate.replyBridge(identity, effect, self.reply.items);
            self.meter.metered = false;
            self.meter.fail_at = null;
            if (accepted) |_| return .accepted else |err| {
                if (self.meter.failures == failures or err != error.OutOfMemory)
                    return .{ .refused = err };
                self.tally.capacity += 1;
                try self.unchanged(event, before);
            }
        }
        return self.fail(
            event,
            .progress,
            "a reply failed at every one of {d} allocations",
            .{sweep_max},
        );
    }

    fn sweepLater(self: *Drive, event: usize) !void {
        if (!self.chosen.poisoning or self.origin != .parked) return;
        if (self.later_events == later_events_max) return;
        var any = false;
        for (std.enums.values(Setup)) |setup| {
            var clean: ?Observed = null;
            defer if (clean) |*item| item.deinit(self.allocator);
            const measured = try self.trial(event, setup, null, &clean) orelse continue;
            if (setup != .stored and !measured.deopted) continue;
            any = true;
            self.tally.later.sweeps += 1;
            for (0..@min(measured.requests, sweep_max)) |index| {
                const injection: Injection = .{ .index = index, .exhaust = setup == .stored };
                const tried = try self.trial(event, setup, injection, &clean) orelse break;
                if (tried.failures == 0) break;
                self.tally.later.trials += 1;
            }
        }
        self.later_events += @intFromBool(any);
    }

    fn trial(
        self: *Drive,
        event: usize,
        setup: Setup,
        injection: ?Injection,
        clean: *?Observed,
    ) !?Trial {
        var meter: Meter = .{ .parent = self.allocator };
        var session = try self.replayed(event, &meter);
        const result = self.attempted(event, setup, &session, &meter, injection, clean);
        session.deinit();
        if (meter.live != 0)
            return self.fail(event, .containment, "a twin keeps {d} bytes", .{meter.live});
        return result;
    }

    fn replayed(self: *Drive, event: usize, meter: *Meter) !compiled_session.Session {
        var starved = self.chosen;
        starved.limits.budget_ratio = 1;
        var session = try self.stage.candidate(starved, meter.allocator());
        errdefer session.deinit();
        const identity = self.reference.program_identity;
        for (self.replies.items) |recorded| {
            const settled = settle(&session, self.chosen.quantum);
            const requested = settled == .observation and settled.observation == .requested and
                settled.observation.requested.effect == recorded.effect;
            if (!requested) return self.fail(event, .transcript, "a twin replay diverged", .{});
            if (session.phase != .fallback) {
                try session.replyBridge(identity, recorded.effect, recorded.bytes);
                continue;
            }
            var transaction = try self.transact(event, &session, meter);
            session.replyBridge(identity, recorded.effect, recorded.bytes) catch |err| {
                transaction.rollback();
                return err;
            };
            transaction.commit();
        }
        return session;
    }

    const Opened = struct { transaction: ?compiled_session.Session.Transaction };

    fn setUp(
        self: *Drive,
        event: usize,
        setup: Setup,
        session: *compiled_session.Session,
        meter: *Meter,
        before: *?Observed,
    ) !?Opened {
        var transaction: ?compiled_session.Session.Transaction = null;
        switch (setup) {
            .native => {},
            .stored => {
                var probe = try self.transact(event, session, meter);
                _ = settle(session, later_quantum);
                probe.rollback();
                if (session.phase != .stored) return null;
            },
            .pinned => {
                before.* = try self.snapshot(session);
                transaction = try self.transact(event, session, meter);
            },
            .committed => transaction = try self.transact(event, session, meter),
        }
        if (setup != .stored and session.phase == .fallback) {
            if (transaction) |*active| active.rollback();
            return null;
        }
        return .{ .transaction = transaction };
    }

    const Ran = struct { settled: Settled, from: PhaseTag, reopts: u64 };

    fn runLater(session: *compiled_session.Session) Ran {
        var from: PhaseTag = std.meta.activeTag(session.phase);
        var reopts = session.deopts.reopts;
        const settled: Settled = for (0..runs_max) |_| {
            from = std.meta.activeTag(session.phase);
            reopts = session.deopts.reopts;
            const observation = session.run(later_quantum) catch |err|
                break .{ .failure = err };
            if (observation != .progressed) break .{ .observation = observation };
        } else .{ .failure = error.Runaway };
        return .{ .settled = settled, .from = from, .reopts = reopts };
    }

    fn attempted(
        self: *Drive,
        event: usize,
        setup: Setup,
        session: *compiled_session.Session,
        meter: *Meter,
        injection: ?Injection,
        clean: *?Observed,
    ) !?Trial {
        var before: ?Observed = null;
        defer if (before) |*item| item.deinit(self.allocator);
        var transaction = (try self.setUp(event, setup, session, meter, &before) orelse return null)
            .transaction;
        const deopts = deopted(session);
        const failures = meter.failures;
        const start = meter.requests;
        if (injection) |item| {
            meter.fail_at = start + item.index;
            meter.exhaust = item.exhaust;
        }
        const later = runLater(session);
        meter.fail_at = null;
        meter.exhaust = false;
        const counted: Trial = .{
            .requests = meter.requests - start,
            .failures = meter.failures - failures,
            .deopted = deopted(session) > deopts,
        };
        if (later.settled == .failure) {
            if (injection == null) {
                if (transaction) |*active| active.rollback();
                return null;
            }
            if (later.settled.failure != error.OutOfMemory or counted.failures == 0)
                return self.fail(event, .transcript, "a later-bridge twin failed: {s}", .{
                    @errorName(later.settled.failure),
                });
            const site = try self.capacitySite(event, session, later.from, later.reopts);
            if (setup == .pinned) {
                transaction.?.rollback();
                tallySite(&self.tally.later.inside, site);
                try self.remains(event, session, &before.?);
                return counted;
            }
            if (transaction) |*active| {
                active.commit();
                tallySite(&self.tally.later.committed, site);
            } else tallySite(&self.tally.later.outside, site);
            try self.refusesAsBase(event, session, "{s}, allocation {d}, {s}", .{
                @tagName(setup),
                injection.?.index,
                @tagName(site),
            });
            return counted;
        }
        if (transaction) |*active| active.commit();
        var outcome = try self.snapshot(session);
        if (injection == null) {
            clean.* = outcome;
            return counted;
        }
        defer outcome.deinit(self.allocator);
        if (counted.failures == 0) return counted;
        if (!outcome.same(&clean.*.?))
            return self.fail(event, .deference, "later allocation {d} changed the outcome", .{
                injection.?.index,
            });
        self.tally.later.absorbed += 1;
        return counted;
    }

    fn capacitySite(
        self: *Drive,
        event: usize,
        session: *const compiled_session.Session,
        from: PhaseTag,
        reopts: u64,
    ) !Site {
        return switch (session.phase) {
            .replied => .conversion,
            .stored => if (session.executor != null)
                .shed
            else if (from == .stored and session.deopts.reopts == reopts)
                .materialize
            else
                .restore,
            .fallback => .base,
            .initial, .parked, .finished, .yielded => self.fail(
                event,
                .capacity,
                "a capacity failure surfaced at {s}",
                .{@tagName(session.phase)},
            ),
        };
    }

    fn sweep(self: *Drive, event: usize) !void {
        if (!self.chosen.sweep or self.candidate.phase == .fallback) return;
        var before = try self.observed();
        defer before.deinit(self.allocator);
        self.bound();
        var clean = try self.open(event);
        const expected = settle(self.candidate, self.chosen.quantum);
        var outcome = try self.observed();
        defer outcome.deinit(self.allocator);
        clean.rollback();
        if (expected == .failure) return;
        for (0..sweep_max) |index| {
            self.bound();
            var transaction = try self.open(event);
            defer transaction.rollback();
            const deopts = deopted(self.candidate);
            const failures = self.meter.failures;
            self.meter.fail_at = self.meter.requests + index;
            const actual = settle(self.candidate, self.chosen.quantum);
            self.meter.fail_at = null;
            if (self.meter.failures == failures) break;
            if (actual == .failure) return self.fail(event, .deference, "{s} at allocation {d}", .{
                @errorName(actual.failure),
                index,
            });
            if (deopted(self.candidate) == deopts)
                return self.fail(
                    event,
                    .deference,
                    "allocation {d} failed without a deopt",
                    .{index},
                );
            var faulted = try self.observed();
            defer faulted.deinit(self.allocator);
            if (!outcome.same(&faulted))
                return self.fail(event, .deference, "allocation {d} changed the outcome", .{index});
            self.tally.swept += 1;
        }
        try self.unchanged(event, &before);
    }
};

fn tallySite(sites: *Sites, site: Site) void {
    switch (site) {
        inline else => |tag| @field(sites, @tagName(tag)) += 1,
    }
}

const PhaseTag = std.meta.Tag(@FieldType(compiled_session.Session, "phase"));

const slacks = [_]usize{ 0, 8, 32, 128, 512, 2048, 1 << 14, 1 << 18 };
const replies_max = 4;
const runs_max = 1 << 20;
const events_max = 48;
const rungs_max = 64;
const sweep_max = 256;
const later_events_max = 4;
const later_quantum = 1;

pub fn sessions(
    allocator: std.mem.Allocator,
    seed: u64,
    settings: generate.Settings,
    tally: *Sessions,
) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var case = try generate.case(allocator, random, settings);
    defer case.deinit(allocator);
    var prepared = try base.Prepared.init(allocator, case.image);
    defer prepared.deinit();
    const admitted = prepared.core.?.admitted();
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    if (random.boolean()) {
        try entryArguments(allocator, random, admitted.program(), &input);
    } else try input.appendSlice(allocator, case.arguments);
    var sentinel: Sentinel = .{ .backing = allocator };
    const code = try Code.createImage(sentinel.allocator(), admitted);
    defer code.release();
    sentinel.armed = true;
    tally.sessions += 1;
    var stage: Stage = .{
        .allocator = allocator,
        .seed = seed,
        .random = random,
        .prepared = &prepared,
        .code = code,
        .sentinel = &sentinel,
        .input = input.items,
        .tally = tally,
    };
    try stage.run();
}

const Stage = struct {
    allocator: std.mem.Allocator,
    seed: u64,
    random: std.Random,
    prepared: *const base.Prepared,
    code: *Code,
    sentinel: *const Sentinel,
    input: []const u8,
    tally: *Sessions,

    fn effects(self: *const Stage) profile.Bridge {
        return .{ .effects = self.prepared.core.?.admitted().program().effects };
    }

    fn candidate(
        self: *const Stage,
        chosen: Plan,
        resident: std.mem.Allocator,
    ) !compiled_session.Session {
        return compiled_session.Session.start(
            resident,
            self.code,
            self.prepared,
            self.input,
            self.effects(),
            false,
            chosen.limits,
            .compiled,
        );
    }

    fn mismatch(
        self: *const Stage,
        law: Law,
        comptime reason: []const u8,
        details: anytype,
    ) Mismatch {
        std.debug.print(
            "compiled session fuzz seed {d} [{s}]: " ++ reason ++ "\n",
            .{ self.seed, law.clause() } ++ details,
        );
        return error.Mismatch;
    }

    fn refused(self: *const Stage, expected: anyerror, chosen: Plan) !void {
        var started = self.candidate(chosen, self.allocator) catch |actual| {
            if (expected == actual) {
                self.tally.refused += 1;
                return;
            }
            return self.mismatch(.transcript, "refusals differ: {s} vs {s}", .{
                @errorName(expected),
                @errorName(actual),
            });
        };
        started.deinit();
        return self.mismatch(
            .transcript,
            "base refused {s}, compiled started",
            .{@errorName(expected)},
        );
    }

    fn baseStartExhausts(self: *const Stage, limit: usize) bool {
        var meter: Meter = .{ .parent = self.allocator, .limit = limit };
        var started = base.Session.start(
            meter.allocator(),
            self.prepared,
            self.input,
            self.effects(),
        ) catch |err|
            return err == error.OutOfMemory;
        started.deinit();
        return false;
    }

    fn ladderStart(
        self: *const Stage,
        chosen: Plan,
        meter: *Meter,
        limit: *usize,
    ) !compiled_session.Session {
        for (0..rungs_max) |_| {
            meter.limit = limit.*;
            meter.mark();
            return self.candidate(chosen, meter.allocator()) catch |err| {
                if (err != error.OutOfMemory) return err;
                if (meter.live != 0)
                    return self.mismatch(
                        .capacity,
                        "a failed start holds {d} bytes",
                        .{meter.live},
                    );
                if (!self.baseStartExhausts(limit.*))
                    return self.mismatch(
                        .start,
                        "compiled start exhausted {d} bytes, the base start does not",
                        .{limit.*},
                    );
                self.tally.start_capacity += 1;
                limit.* = @max(limit.* *| 2, std.math.cast(usize, meter.required) orelse
                    std.math.maxInt(usize));
                continue;
            };
        }
        return self.mismatch(.progress, "start does not progress at {d}", .{limit.*});
    }

    fn run(self: *const Stage) !void {
        const program = self.prepared.core.?.admitted().program();
        const chosen = plan(self.seed);
        var reference_meter: Meter = .{ .parent = self.allocator };
        const opened = base.Session.start(
            reference_meter.allocator(),
            self.prepared,
            self.input,
            self.effects(),
        );
        var reference = opened catch |err| return self.refused(err, chosen);
        defer reference.deinit();
        var meter: Meter = .{ .parent = self.allocator };
        var limit = chosen.resident_bytes orelse std.math.maxInt(usize);
        {
            var session = try self.ladderStart(chosen, &meter, &limit);
            defer session.deinit();
            defer self.tally.deopts += deopted(&session);
            defer self.tally.reopts += session.deopts.reopts;
            self.tally.budgeted += @intFromBool(chosen.resident_bytes != null);
            var drive: Drive = .{
                .allocator = self.allocator,
                .seed = self.seed,
                .random = self.random,
                .program = program,
                .prepared = self.prepared,
                .input = self.input,
                .chosen = chosen,
                .tally = self.tally,
                .stage = self,
                .reference = &reference,
                .candidate = &session,
                .meter = &meter,
                .reference_meter = &reference_meter,
                .sentinel = self.sentinel,
                .limit = limit,
            };
            defer drive.deinit();
            for (0..events_max) |event| {
                try drive.contained(event);
                try drive.sweep(event);
                if (!try drive.exchange(event)) break;
            }
            try drive.contained(events_max);
            if (chosen.resident_bytes == null) self.tally.ratio.add(
                meter.peak,
                reference_meter.peak,
            );
        }
        if (meter.live != 0)
            return self.mismatch(.containment, "{d} bytes remain after deinit", .{meter.live});
    }
};

pub fn refusal(allocator: std.mem.Allocator, seed: u64, defect: generate.Defect) !?anyerror {
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var case = try generate.case(allocator, random, .{});
    defer case.deinit(allocator);
    var prepared = try base.Prepared.init(allocator, case.image);
    defer prepared.deinit();
    const admitted = prepared.core.?.admitted();
    const program = admitted.program();
    const entry = program.functions[@intCast(program.roots.entry)];
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(allocator);
    var injected = false;
    for (entry.inputs) |slot| {
        const schema = entry.layout.slots[@intCast(slot)];
        const schemas = program.schemas;
        if (!injected) {
            injected = try generate.defective(allocator, random, schemas, schema, &input, defect);
        } else try generate.value(allocator, random, schemas, schema, &input);
    }
    if (!injected) return null;
    var sentinel: Sentinel = .{ .backing = allocator };
    const code = try Code.createImage(sentinel.allocator(), admitted);
    defer code.release();
    sentinel.armed = true;
    var tally: Sessions = .{};
    const stage: Stage = .{
        .allocator = allocator,
        .seed = seed,
        .random = random,
        .prepared = &prepared,
        .code = code,
        .sentinel = &sentinel,
        .input = input.items,
        .tally = &tally,
    };
    try stage.run();
    if (tally.refused == 0) return null;
    const effects: profile.Bridge = .{ .effects = program.effects };
    var probe = base.Session.start(allocator, &prepared, input.items, effects);
    if (probe) |*opened| {
        opened.deinit();
        return error.Admitted;
    } else |err| return @as(?anyerror, err);
}
