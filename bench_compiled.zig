// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("src/semantic/session.zig");
const setup = @import("src/compiled/w6_setup.zig");
const restore_benchmark = @import("src/compiled/restore_benchmark.zig");
const checked = @import("src/compiled/checked_image.zig");
const benchmark = @import("src/compiled_benchmark.zig");
const lower = @import("src/compiled/lower.zig");
const verify = @import("src/compiled/verify.zig");
const code_types = @import("src/compiled/code.zig");
const trusted = @import("src/semantic/trusted.zig");
const engine = @import("src/compiled/engine.zig");
const w6 = @import("src/compiled/w6.zig");
const data = @import("horos_data");
const repr = @import("src/compiled/repr.zig");
const fuzz = @import("src/compiled/fuzz.zig");

const Output = struct {
    writer: *std.Io.Writer,

    fn emit(self: Output, value: anytype) !void {
        try std.json.Stringify.value(value, .{}, self.writer);
        try self.writer.writeByte('\n');
        try self.writer.flush();
    }
};

const libc = struct {
    extern "c" fn getloadavg(loadavg: [*]f64, nelem: c_int) c_int;
};

fn load() [3]f64 {
    var values: [3]f64 = .{ -1, -1, -1 };
    if (comptime builtin.link_libc) _ = libc.getloadavg(&values, 3);
    return values;
}

const Form = enum { core, direct, compiled, session };

const Sample = struct {
    form: Form,
    round: usize,
    drive_ns: u64,
    cpu_ns: u64,
    restore_ns: u64,
    first_drive_ns: ?u64 = null,
    identical: bool,
    segments: ?u64 = null,
    detail: ?benchmark.Result = null,
};

const Context = struct {
    io: std.Io,
    a: std.mem.Allocator,
    capture: benchmark.Capture,
    stream: benchmark.Stream,
    reference: []const benchmark.Published,
    compiled: *benchmark.Compiled,
};

fn residentSample(context: *const Context, form: Form, round: usize) !Sample {
    var published: std.ArrayList(benchmark.Published) = .empty;
    defer published.deinit(context.a);
    const run = try benchmark.residentRun(
        context.io,
        context.a,
        context.capture,
        switch (form) {
            .core => .base,
            .session => .compiled,
            .direct => .direct,
            .compiled => unreachable,
        },
        &published,
    );
    var identical = published.items.len == context.reference.len;
    if (identical) for (published.items, context.reference) |left, right| {
        if (!std.meta.eql(left, right)) identical = false;
    };
    return .{
        .form = form,
        .round = round,
        .drive_ns = run.drive_ns,
        .cpu_ns = run.cpu_ns,
        .restore_ns = run.restore_ns,
        .first_drive_ns = run.first_drive_ns,
        .segments = run.segments,
        .identical = identical,
    };
}

fn compiledSample(context: *const Context, round: usize) !Sample {
    const result = try benchmark.replay(
        context.a,
        context.io,
        context.compiled,
        context.stream,
        context.capture.initial,
        false,
    );
    return .{
        .form = .compiled,
        .round = round,
        .drive_ns = result.drive_ns,
        .cpu_ns = result.cpu_ns,
        .restore_ns = result.restore_ns,
        .identical = result.identical(context.stream, false),
        .detail = result,
    };
}

fn sample(context: *const Context, form: Form, round: usize) !Sample {
    return switch (form) {
        .core, .direct, .session => residentSample(context, form, round),
        .compiled => compiledSample(context, round),
    };
}

fn statistic(values: []u64) [3]f64 {
    std.mem.sort(u64, values, {}, std.sort.asc(u64));
    return .{
        @as(f64, @floatFromInt(values[values.len / 2])) / 1e6,
        @as(f64, @floatFromInt(values[0])) / 1e6,
        @as(f64, @floatFromInt(values[values.len - 1])) / 1e6,
    };
}

fn summarize(out: Output, a: std.mem.Allocator, samples: []const Sample, form: Form) !void {
    var wall: std.ArrayList(u64) = .empty;
    defer wall.deinit(a);
    var cpu: std.ArrayList(u64) = .empty;
    defer cpu.deinit(a);
    var identical = true;
    for (samples) |item| if (item.form == form) {
        try wall.append(a, item.drive_ns);
        try cpu.append(a, item.cpu_ns);
        identical = identical and item.identical;
    };
    if (wall.items.len == 0) return;
    const w = statistic(wall.items);
    const c = statistic(cpu.items);
    try out.emit(.{
        .kind = "summary",
        .form = form,
        .runs = wall.items.len,
        .median_ms = w[0],
        .min_ms = w[1],
        .max_ms = w[2],
        .cpu_median_ms = c[0],
        .cpu_min_ms = c[1],
        .cpu_max_ms = c[2],
        .identical = identical,
    });
}

fn benchCommand(context: *Context, out: Output, rounds: usize, forms: []const Form) !void {
    for (forms) |form| _ = try sample(context, form, 0);
    var samples: std.ArrayList(Sample) = .empty;
    defer samples.deinit(context.a);
    for (0..rounds) |round| {
        const before = load();
        const first = samples.items.len;
        for (forms) |form| try samples.append(context.a, try sample(context, form, round));
        const after = load();
        for (samples.items[first..]) |item|
            try out.emit(
                .{ .kind = "sample", .load_before = before, .load_after = after, .sample = item },
            );
    }
    for (forms) |form| try summarize(out, context.a, samples.items, form);
    for (samples.items) |item| if (!item.identical) return error.ByteMismatch;
}

fn replayCommand(context: *Context, out: Output) !void {
    const result = try benchmark.replay(
        context.a,
        context.io,
        context.compiled,
        context.stream,
        context.capture.initial,
        true,
    );
    const identical = result.identical(context.stream, true);
    try out.emit(.{
        .kind = "replay",
        .identical = identical,
        .events = context.stream.exchanges.len + 1,
        .checkpoints = context.stream.publications.len,
        .base_transitions = context.stream.baseTransitions(),
        .result = result,
    });
    if (!identical) return error.ByteMismatch;
}

const Counting = struct {
    backing: std.mem.Allocator,
    live: usize = 0,
    peak: usize = 0,
    allocations: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn grow(self: *Counting, delta: usize) void {
        self.live += delta;
        self.peak = @max(self.peak, self.live);
    }

    fn alloc(context: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(context));
        const result = self.backing.rawAlloc(n, alignment, ra) orelse return null;
        self.allocations += 1;
        self.grow(n);
        return result;
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        n: usize,
        ra: usize,
    ) bool {
        const self: *Counting = @ptrCast(@alignCast(context));
        if (!self.backing.rawResize(memory, alignment, n, ra)) return false;
        self.live -= memory.len;
        self.grow(n);
        return true;
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        n: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *Counting = @ptrCast(@alignCast(context));
        const result = self.backing.rawRemap(memory, alignment, n, ra) orelse return null;
        self.live -= memory.len;
        self.grow(n);
        return result;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Counting = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ra);
        self.live -= memory.len;
    }
};

fn requirementCommand(context: *Context, out: Output) !void {
    var peaks: [2]u64 = undefined;
    for ([2]bool{ true, false }, &peaks) |compiled_outer, *peak| {
        var meter: fuzz.Meter = .{ .parent = context.a, .metered = true };
        var published: std.ArrayList(benchmark.Published) = .empty;
        defer published.deinit(context.a);
        _ = try benchmark.residentRunOn(
            context.io,
            context.a,
            meter.allocator(),
            context.capture,
            if (compiled_outer) .compiled else .base,
            &published,
        );
        if (meter.live != 0) return error.ResidentLeak;
        peak.* = meter.peak;
    }
    try out.emit(.{
        .kind = "requirement",
        .compiled_bytes = peaks[0],
        .base_bytes = peaks[1],
        .ratio = @as(f64, @floatFromInt(peaks[0])) / @as(f64, @floatFromInt(peaks[1])),
        .load = load(),
    });
}

fn compilePlan(context: *Context, out: Output, selected: trusted.View, round: usize) !void {
    var meter: Counting = .{ .backing = context.a };
    var refusal: ?code_types.Refusal = null;
    const clock = std.Io.Clock.awake;
    const start = clock.now(context.io);
    const plan = try code_types.Shared.create(meter.allocator(), selected.core, &refusal) orelse
        return error.CompilationRefused;
    const total_ns = benchmark.since(context.io, start);
    defer plan.release();
    if (!plan.qualifies(selected.identity())) return error.CompilationRefused;
    if (comptime code_types.supported) {
        for (std.enums.values(code_types.Role), plan.reports) |role, report| {
            _ = plan.roleImage(role) orelse return error.MissingRole;
            if (report.ops == 0) return error.UncheckedRole;
        }
        try out.emit(.{
            .kind = "compile_plan",
            .round = round,
            .artifact = &std.fmt.bytesToHex(selected.identity(), .lower),
            .code_digest = &std.fmt.bytesToHex(plan.code_digest, .lower),
            .total_ns = total_ns,
            .peak_bytes = meter.peak,
            .retained_bytes = meter.live,
            .reports = plan.reports,
        });
    }
}

fn compileCommand(context: *Context, out: Output, runs: usize) !void {
    const selected = try trusted.view(&context.compiled.selected);
    const inputs = [1]*const data.program_image.Admitted{selected.program()} ++ selected.helpers();
    for (0..runs) |round| {
        try compilePlan(context, out, selected, round);
        for (std.enums.values(code_types.Role), inputs) |role, admitted| {
            var counting: Counting = .{ .backing = context.a };
            const a = counting.allocator();
            const start = std.Io.Clock.awake.now(context.io);
            const image = try lower.compile(a, admitted, .{});
            const lower_ns = benchmark.since(context.io, start);
            defer image.deinit();
            const validating = std.Io.Clock.awake.now(context.io);
            var diagnostic: verify.Diagnostic = .{};
            const report = try checked.validate(a, admitted, image, &diagnostic);
            const validate_ns = benchmark.since(context.io, validating);
            try out.emit(.{
                .kind = "compile_role",
                .round = round,
                .role = role,
                .image = &std.fmt.bytesToHex(admitted.identity(), .lower),
                .lower_ns = lower_ns,
                .validate_ns = validate_ns,
                .peak_bytes = counting.peak,
                .report = report,
            });
        }
    }
}

const Fixture = struct {
    pub const State = [2][]const u8;
    states: State,
    root: [32]u8,
    stream: benchmark.Stream,

    fn create(context: *Context, root: [32]u8) !Fixture {
        const host = try w6.Public.Host.create(context.a, .{
            .prepared = 2,
            .resident = 1,
            .runtime = 0,
        });
        defer host.destroy() catch @panic("W6 producer host");
        const capture = context.capture;
        if (!std.mem.eql(u8, capture.image, w6.image) or
            !std.mem.eql(u8, capture.initial, w6.state) or
            capture.replies.len != w6.replies.len) return error.WrongCapture;
        for (capture.replies, w6.replies) |actual, expected|
            if (!std.mem.eql(u8, actual, expected)) return error.WrongCapture;
        const result = try setup.start(context.a, host, root, w6.state);
        errdefer for (result.states) |state| context.a.free(state);
        const stream = context.stream;
        var cuts: std.ArrayList(benchmark.Published) = .empty;
        defer cuts.deinit(context.a);
        const run = try benchmark.residentRun(context.io, context.a, .{
            .image = w6.image,
            .initial = result.states[0],
            .replies = &w6.replies,
        }, .base, &cuts);
        if (run.guest_work != 2320 or cuts.items.len != 11 or cuts.items.len !=
            stream.publications.len) return error.WrongTranscript;
        for (cuts.items, stream.publications) |output, known| {
            if (!std.mem.eql(u8, &output.outcome, &w6.sha256(known.outcome)) or
                !std.mem.eql(u8, &output.checkpoint, &w6.sha256(known.checkpoint)) or
                output.guest_work != known.guest_work or output.kind != known.kind)
                return error.WrongTranscript;
        }
        if (!std.mem.eql(u8, result.states[1], stream.publications[0].checkpoint))
            return error.WrongStartingCut;
        return .{ .states = result.states, .root = result.root, .stream = stream };
    }

    fn sample(
        self: Fixture,
        context: *Context,
        out: Output,
        host: *w6.Public.Host,
        prepared: @import("src/boundary/host.zig").Prepared,
        artifact_id: [32]u8,
        round: usize,
        i: usize,
    ) !void {
        const clock = std.Io.Clock.awake;
        var meter: Counting = .{ .backing = context.a };
        const storage = if (round == 0) meter.allocator() else context.a;
        const start = clock.now(context.io);
        const origin = @import("src/boundary/host.zig").packaged_root;
        const resident = try host.restore(prepared, storage, self.states[i], origin, null).result;
        const restore_ns = benchmark.since(context.io, start);
        const allocations: ?usize = if (round == 0) meter.allocations else null;
        defer host.discardResident(resident) catch @panic("W6 restore resident");
        const binding = try host.runtimeBinding(resident, null).result;
        if (!std.mem.eql(u8, &binding.artifact.digest, &artifact_id)) return error.WrongOrigin;
        const next = self.stream.publications[i];
        const drive_ns = try setup.advance(
            context.a,
            context.io,
            host,
            resident,
            next.checkpoint,
            next.outcome,
        );
        const physical = try w6.Public.Diagnostics.physical(host, resident);
        if (physical.executor != .compiled or physical.segments == 0) return error.WrongExecutor;
        try out.emit(.{
            .kind = "host_restore",
            .round = round,
            .cut = i,
            .producer = &std.fmt.bytesToHex(self.root, .lower),
            .artifact = &std.fmt.bytesToHex(artifact_id, .lower),
            .restore_ns = restore_ns,
            .restore_allocations = allocations,
            .first_drive_ns = drive_ns,
            .segments = physical.segments,
        });
    }
};

fn phaseSamples(
    context: *Context,
    out: Output,
    fixture: Fixture,
    selected: *const trusted.Artifact,
) !void {
    const a = context.a;
    const id = try selected.identity();
    var prepared = try core.Prepared.initWithRuntime(a, w6.image, selected);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    for (fixture.states, 0..) |state, cut| {
        const phases = try restore_benchmark.phases(context.io, a, &prepared, state);
        try out.emit(.{
            .kind = "restore_phases",
            .artifact = &std.fmt.bytesToHex(id, .lower),
            .cut = cut,
            .phases = phases,
        });
    }
}

fn prepareCommand(context: *Context, out: Output, rounds: usize) !void {
    const a = context.a;
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 2 });
    defer host.destroy() catch @panic("W6 preparation host");
    const parent = &context.compiled.selected;
    const root = try parent.identity();
    const fixture = try Fixture.create(context, root);
    defer for (fixture.states) |state| a.free(state);
    const guest = try context.compiled.guest.admitted();
    var derived = try setup.derived(a, parent, guest);
    defer derived.deinit();
    const parent_bytes = try (try trusted.view(parent)).encode(a);
    defer a.free(parent_bytes);
    const derived_bytes = try (try trusted.view(&derived)).encode(a);
    defer a.free(derived_bytes);
    const ids = [_][32]u8{ root, try derived.identity() };
    const bytes = [_][]const u8{ parent_bytes, derived_bytes };
    const boundary = @import("src/boundary/host.zig");
    var runtimes: [2]boundary.RuntimeArtifact = undefined;
    var admitted: usize = 0;
    defer for (runtimes[0..admitted]) |runtime|
        host.releaseRuntime(runtime) catch @panic("W6 runtime");
    var preparations: [2]boundary.Prepared = undefined;
    var bound: usize = 0;
    defer for (preparations[0..bound]) |prepared|
        host.releasePrepared(prepared) catch @panic("W6 preparation");
    for (ids, bytes, 0..) |id, encoded, i| {
        var start = std.Io.Clock.awake.now(context.io);
        runtimes[i] = try host.admitRuntime(a, encoded, id);
        admitted += 1;
        const admission_ns = benchmark.since(context.io, start);
        start = std.Io.Clock.awake.now(context.io);
        try host.validateRuntimeAgainst(runtimes[i], runtimes[0], a, .{});
        const policy_ns = benchmark.since(context.io, start);
        start = std.Io.Clock.awake.now(context.io);
        preparations[i] = try host.prepareWithRuntime(a, w6.image, runtimes[i], .{});
        bound += 1;
        const preparation_ns = benchmark.since(context.io, start);
        try out.emit(.{
            .kind = "host_preparation",
            .artifact = &std.fmt.bytesToHex(id, .lower),
            .root = &std.fmt.bytesToHex(root, .lower),
            .guest = &std.fmt.bytesToHex(guest.identity(), .lower),
            .admission_ns = admission_ns,
            .policy_ns = policy_ns,
            .preparation_ns = preparation_ns,
        });
    }
    for (0..rounds + 1) |round| {
        for (0..2) |k| {
            const i = (round + k) % 2;
            for (0..2) |cut|
                try fixture.sample(context, out, host, preparations[i], ids[i], round, cut);
        }
    }
    try phaseSamples(context, out, fixture, parent);
    try phaseSamples(context, out, fixture, &derived);
}

const Conversion = struct { bytes: usize, base_ns: u64, to_base_ns: u64, from_base_ns: u64 };

fn convert(io: std.Io, a: std.mem.Allocator, pair: *w6.Pair, code: anytype) !Conversion {
    std.debug.assert(code == pair.candidate.outer.compiled.code);
    const started = std.Io.Clock.awake.now(io);
    const expected = try pair.reference.outer.checkpoint(a);
    defer a.free(expected);
    const base_ns = benchmark.since(io, started);
    const encoding = std.Io.Clock.awake.now(io);
    const actual = try pair.candidate.outer.checkpoint(a);
    defer a.free(actual);
    const to_base_ns = benchmark.since(io, encoding);
    if (!std.mem.eql(u8, expected, actual)) return error.ByteMismatch;
    var heap: repr.Heap = .{ .backing = a };
    defer heap.deinit();
    var machine = try engine.Engine.init(a, code.main, &heap, .{});
    defer machine.deinit();
    const exact = pair.candidate.outer.compiled.exact();
    const decoding = std.Io.Clock.awake.now(io);
    var decoded = try data.state_image.decodeGraph(a, expected);
    defer decoded.deinit();
    try exact.fromState(a, &heap, decoded.state, &machine);
    const from_base_ns = benchmark.since(io, decoding);
    machine.discard();
    return .{
        .bytes = expected.len,
        .base_ns = base_ns,
        .to_base_ns = to_base_ns,
        .from_base_ns = from_base_ns,
    };
}

fn bridgeCommand(context: *Context, out: Output) !void {
    const a = context.a;
    var prepared = try core.Prepared.initRealization(a, w6.image, .core);
    defer prepared.deinit();
    try prepared.selectCompiled(a);
    var pair = try w6.Pair.init(a, &prepared);
    defer pair.deinit();
    try pair.pump();
    for (0..w6.exchanges_max) |index| {
        const conversion = try convert(context.io, a, &pair, prepared.plan.?.code.?);
        try out.emit(.{ .kind = "bridge", .index = index, .conversion = conversion });
        if (!try pair.step()) break;
    } else return error.Runaway;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 4) return error.Usage;
    var buffer: [1 << 16]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const out: Output = .{ .writer = &stdout.interface };
    const wasm = comptime builtin.cpu.arch.isWasm();
    const pages = if (wasm) std.heap.wasm_allocator else std.heap.page_allocator;
    var safe: std.heap.SafeAllocator = .init(pages, .{});
    const a = safe.allocator();
    const capture = try benchmark.loadCapture(io, arena, args[2]);
    const raw = try benchmark.loadFile(io, arena, args[3]);
    if (std.mem.eql(u8, args[1], "prepare-w6") and !std.mem.eql(
        u8,
        &std.fmt.bytesToHex(w6.sha256(raw), .lower),
        "3a09fe67d0006326ca0efecce3b0c486dc914ed2a8d71be9857eba8c6caa80ca",
    )) return error.WrongTranscript;
    const stream = try benchmark.Stream.decode(arena, raw);
    var reference: std.ArrayList(benchmark.Published) = .empty;
    var prepared = try core.Prepared.initRealization(a, capture.image, .core);
    defer prepared.deinit();
    var context: Context = .{
        .io = io,
        .a = a,
        .capture = capture,
        .stream = stream,
        .reference = &.{},
        .compiled = try benchmark.Compiled.init(a, io, &prepared),
    };
    defer context.compiled.deinit();
    try out.emit(
        .{
            .kind = "build",
            .optimize = @tagName(builtin.mode),
            .arch = @tagName(builtin.cpu.arch),
            .os = @tagName(builtin.os.tag),
        },
    );
    const command = args[1];
    if (std.mem.eql(u8, command, "replay")) return replayCommand(&context, out);
    if (std.mem.eql(u8, command, "bridge")) return bridgeCommand(&context, out);
    if (std.mem.eql(u8, command, "requirement")) return requirementCommand(&context, out);
    if (std.mem.eql(u8, command, "prepare-w6") and args.len == 5)
        return prepareCommand(&context, out, try std.fmt.parseInt(usize, args[4], 10));
    if (std.mem.eql(u8, command, "compile") and args.len == 5)
        return compileCommand(&context, out, try std.fmt.parseInt(usize, args[4], 10));
    if (!std.mem.eql(u8, command, "bench") or args.len < 6) return error.Usage;
    _ = try benchmark.residentRun(io, a, capture, .base, &reference);
    context.reference = reference.items;
    var forms: std.ArrayList(Form) = .empty;
    var names = std.mem.splitScalar(u8, args[5], ',');
    while (names.next()) |name|
        try forms.append(arena, std.meta.stringToEnum(Form, name) orelse return error.Usage);
    try benchCommand(&context, out, try std.fmt.parseInt(usize, args[4], 10), forms.items);
}
