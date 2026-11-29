// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const core = @import("src/semantic/session.zig");
const benchmark = @import("src/compiled_benchmark.zig");
const lower = @import("src/compiled/lower.zig");
const verify = @import("src/compiled/verify.zig");
const code_types = @import("src/compiled/code.zig");
const trusted = @import("src/semantic/trusted.zig");
const engine = @import("src/compiled/engine.zig");
const w6 = @import("src/compiled/w6.zig");
const data = @import("horos_data");
const repr = @import("src/compiled/repr.zig");
const codec = @import("src/compiled/codec.zig");
const projection = @import("src/semantic/projection.zig");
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

fn compilePair(context: *Context, out: Output, selected: trusted.View, round: usize) !void {
    var meter: Counting = .{ .backing = context.a };
    var refusal: ?code_types.Refusal = null;
    const started = std.Io.Clock.awake.now(context.io);
    const pair = try code_types.Shared.create(meter.allocator(), selected.core, &refusal) orelse
        return error.CompilationRefused;
    const total_ns = benchmark.since(context.io, started);
    defer pair.release();
    if (!pair.qualifies(selected.identity())) return error.CompilationRefused;
    try out.emit(.{
        .kind = "compile_pair",
        .round = round,
        .total_ns = total_ns,
        .peak_bytes = meter.peak,
    });
}

fn compileCommand(context: *Context, out: Output, runs: usize) !void {
    const selected = try trusted.view(&context.compiled.selected);
    const program = context.compiled.main.program;
    const entry = program.functions[@intCast(program.roots.entry)];
    const schema = entry.layout.slots[@intCast(entry.inputs[0])];
    const bytes = try projection.programBytes(context.a, try context.compiled.guest.admitted());
    defer context.a.free(bytes);
    for (0..runs) |round| {
        try compilePair(context, out, selected, round);
        var counting: Counting = .{ .backing = context.a };
        const allocator = counting.allocator();
        const started = std.Io.Clock.awake.now(context.io);
        var images: [5]*lower.Compiled = undefined;
        images[0] = try lower.compile(allocator, selected.program(), .{});
        defer images[0].deinit();
        var built: usize = 1;
        defer for (images[1..built]) |compiled| compiled.deinit();
        for (selected.helpers(), images[1..]) |helper, *compiled| {
            compiled.* = try lower.compile(allocator, helper, .{});
            built += 1;
        }
        const lowered_ns = benchmark.since(context.io, started);
        const lowered_peak = counting.peak;
        const validating = std.Io.Clock.awake.now(context.io);
        for (images) |compiled| {
            var diagnostic: verify.Diagnostic = .{};
            _ = try verify.validate(allocator, .of(compiled), &diagnostic);
        }
        const validate_ns = benchmark.since(context.io, validating);
        const decoding = std.Io.Clock.awake.now(context.io);
        var immortal: repr.Heap = .{ .backing = allocator, .mortal = false };
        defer immortal.deinit();
        var decoder: codec.Codec = .{ .catalog = &images[0].catalog, .heap = &immortal };
        defer decoder.deinit();
        _ = try decoder.decode(schema, bytes);
        const decode_ns = benchmark.since(context.io, decoding);
        try out.emit(.{
            .kind = "compile",
            .round = round,
            .lower_ns = lowered_ns,
            .validate_ns = validate_ns,
            .decode_ns = decode_ns,
            .total_ns = lowered_ns + validate_ns + decode_ns,
            .peak_bytes = counting.peak,
            .lowered_peak_bytes = lowered_peak,
            .program_bytes = bytes.len,
            .program_words = immortal.live_words,
            .ops = images[0].image.ops.len,
            .blocks = images[0].image.blocks.len,
        });
    }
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
    const stream = try benchmark.Stream.decode(arena, try benchmark.loadFile(io, arena, args[3]));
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
    if (std.mem.eql(u8, command, "compile"))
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
