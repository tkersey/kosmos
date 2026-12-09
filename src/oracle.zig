// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const core = @import("semantic/session.zig");
const service = @import("semantic/service.zig");
const projection = @import("semantic/projection.zig");
const trusted = @import("semantic/trusted.zig");
const artifact = @import("semantic/artifact.zig");
const runtime_compiler = @import("semantic/runtime_compiler.zig");
const workloads = @import("semantic_workloads.zig");
const fuzz = @import("direct/fuzz.zig");
const cleanup = @import("direct/cleanup_generator.zig");
const direct = @import("direct/session.zig");
const census = @import("direct/census.zig");
const lower = @import("compiled/lower.zig");
const kci = @import("compiled/kci.zig");
const w6 = @import("compiled/w6.zig");
const Hash = std.crypto.hash.sha2.Sha256;

pub const Hooks = service.instrumentation.Hooks;
pub const hooks = [_]Hooks{
    .{},
    .{ .control = true },
    .{ .storage = true },
    .{ .control = true, .storage = true },
};
pub const quanta = [_]u64{ 1, 2, 3, 7, 63, 64, 65, 256 };
pub const base_quanta = [_]u64{ 1, 65, 256 };
pub const Executor = enum { compiled, base };
pub const cuts_max = 1 << 14;
pub const fuzz_seeds = 24;
pub const blob_threshold = 64 * 1024;

pub const Origin = union(enum) { arguments: []const u8, state: []const u8 };
pub const Replies = union(enum) { captured: []const []const u8, generated: usize };

pub const Case = struct {
    name: []const u8,
    image: []const u8,
    origin: Origin,
    replies: Replies,
};

pub const Coverage = struct {
    kill_row: u64 = 0,
    non_copy_consume: u64 = 0,
    owner_established: u64 = 0,
    owner_removed: u64 = 0,
    call_depth_3: u64 = 0,
    slot_16: u64 = 0,
    large_blob: u64 = 0,
    fault_eligible: u64 = 0,
    collection_in_run: u64 = 0,
    dead_destination: u64 = 0,
    non_copy_source: u64 = 0,
    scope_change: u64 = 0,
    capture_row: u64 = 0,
    tail_call: u64 = 0,

    pub fn missing(self: Coverage) ?[]const u8 {
        inline for (@typeInfo(Coverage).@"struct".field_names) |name| {
            if (@field(self, name) == 0) return name;
        }
        return null;
    }
};

pub const Row = struct {
    case: []const u8,
    hooks: usize,
    quantum: u64,
    cuts: u64,
    guest_work: u64,
    digest: [32]u8,
};

pub const Corpus = struct {
    arena: std.heap.ArenaAllocator,
    cases: []const Case,

    pub fn init(allocator: std.mem.Allocator) !Corpus {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var cases: std.ArrayList(Case) = .empty;
        try cases.append(a, .{
            .name = "w6",
            .image = w6.image,
            .origin = .{ .state = w6.state },
            .replies = .{ .captured = &w6.replies },
        });
        for (std.enums.values(workloads.Workload)) |kind| {
            const samples: usize = if (kind == .retained_bytes) 4 else 1;
            for (0..samples) |sample| try cases.append(a, .{
                .name = try std.fmt.allocPrint(a, "{t}-{d}", .{ kind, sample }),
                .image = try workloads.image(a, kind),
                .origin = .{ .arguments = try workloads.arguments(a, kind, sample) },
                .replies = .{ .generated = sample },
            });
        }
        for (0..fuzz_seeds) |seed| {
            const wide = seed % 4 == 3;
            const program = if (wide)
                try fuzz.generatePadded(a, seed, fuzz.padding_wide)
            else
                try fuzz.generate(a, seed);
            try cases.append(a, .{
                .name = try std.fmt.allocPrint(a, "fuzz-{d}", .{seed}),
                .image = program.image,
                .origin = .{ .arguments = program.arguments },
                .replies = .{ .generated = seed },
            });
        }
        for (std.enums.values(cleanup.Action)) |action| {
            for (std.enums.values(cleanup.Pause)) |pause| try cases.append(a, .{
                .name = try std.fmt.allocPrint(a, "cleanup-{t}-{t}", .{ action, pause }),
                .image = try cleanup.generate(a, action, pause),
                .origin = .{ .arguments = &.{} },
                .replies = .{ .generated = 0 },
            });
        }
        return .{ .arena = arena, .cases = try cases.toOwnedSlice(a) };
    }

    pub fn deinit(self: *Corpus) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn buildRuntime(a: std.mem.Allocator, selected: Hooks) !trusted.Artifact {
    const bytes = try runtime_compiler.compile(a, .{
        .horos_package = @import("packaged_runtime").ordinary_package,
        .hooks = selected,
    });
    defer a.free(bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

pub const Runtimes = struct {
    artifacts: [hooks.len]trusted.Artifact,

    pub fn init(a: std.mem.Allocator) !Runtimes {
        var result: Runtimes = undefined;
        var built: usize = 0;
        errdefer for (result.artifacts[0..built]) |*item| item.deinit();
        for (&result.artifacts, hooks) |*item, selected| {
            item.* = try buildRuntime(a, selected);
            built += 1;
        }
        return result;
    }

    pub fn deinit(self: *Runtimes) void {
        for (&self.artifacts) |*item| item.deinit();
        self.* = undefined;
    }
};

const integer_replies = [_][]const u8{
    "local/producer",
    "fuzz/request",
    "fuzz/ask",
    "fuzz/choose",
};

fn reply(a: std.mem.Allocator, case: Case, request: protocol.Request, ordinal: usize) ![]u8 {
    switch (case.replies) {
        .captured => |stored| {
            if (ordinal >= stored.len) return error.MissingReply;
            const bytes = try a.dupe(u8, stored[ordinal]);
            if (bytes.len < 52) return error.InvalidReply;
            @memcpy(bytes[20..52], &request.request_identity);
            return bytes;
        },
        .generated => |sample| {
            const identity = request.binding.semantic_identity;
            const integer = for (integer_replies) |name| {
                if (std.mem.eql(u8, identity, name)) break true;
            } else false;
            const value = workloads.integerBytes(41 + (sample + ordinal) * 19);
            return protocol.encodeOwned(protocol.Result, a, .{
                .request_identity = request.request_identity,
                .value = if (integer) &value else &.{},
            });
        },
    }
}

const Cuts = struct {
    hash: Hash = .init(.{}),
    cuts: u64 = 0,
    guest_work: u64 = 0,
    owners: ?u64 = null,
    storage: ?service.instrumentation.Storage = null,

    fn field(self: *Cuts, bytes: []const u8) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, bytes.len, .little);
        self.hash.update(&length);
        self.hash.update(bytes);
    }
};

fn observeState(a: std.mem.Allocator, bytes: []const u8, cuts: *Cuts, coverage: *Coverage) !void {
    var owned = try data.state_image.decodeGraph(a, bytes);
    defer owned.deinit();
    const state = owned.state;
    var owners: u64 = 0;
    for (state.nodes) |node| {
        const activation = node.activation orelse continue;
        owners += activation.owners.len;
        for (activation.bindings) |binding| {
            if (binding.slot >= 16) coverage.slot_16 += 1;
            if (binding.value.body != .blob) continue;
            const id: usize = @intCast(binding.value.body.blob.id);
            if (id < state.blobs.len and state.blobs[id].bytes.len >= blob_threshold)
                coverage.large_blob += 1;
        }
    }
    var depth: u64 = 0;
    var at = state.roots.current;
    while (at) |ref| : (depth += 1) {
        if (depth == state.nodes.len) return error.InvalidState;
        at = switch (state.nodes[@intCast(ref.id)].record) {
            .control => |control| control.parent,
            .continuation => |continuation| continuation.parent,
            else => null,
        };
    }
    if (depth >= 3) coverage.call_depth_3 += 1;
    if (cuts.owners) |previous| {
        if (owners > previous) coverage.owner_established += 1;
        if (owners < previous) coverage.owner_removed += 1;
    }
    cuts.owners = owners;
}

fn recordCut(
    a: std.mem.Allocator,
    session: *core.Session,
    observation: core.Observation,
    cuts: *Cuts,
    coverage: ?*Coverage,
) !void {
    const cut = session.driver.last_cut orelse return error.MissingCut;
    const encoded = try projection.encode(service.Cut, a, cut);
    defer a.free(encoded);
    cuts.field(encoded);
    cuts.field(@tagName(observation));
    switch (observation) {
        .progressed, .yielded => {},
        .requested => |event| {
            cuts.field(try session.bytes(&event.payload));
            var pending = try session.pendingRequest(a);
            defer pending.deinit();
            const request = try protocol.encodeOwned(protocol.Request, a, pending.request);
            defer a.free(request);
            cuts.field(request);
        },
        .completed, .failed => |value| cuts.field(try session.bytes(&value)),
        .cancelled => |reason| switch (reason) {
            .text => |text| cuts.field(text),
            .bytes => |bytes| cuts.field(bytes),
        },
    }
    const state = try session.checkpoint(a);
    defer a.free(state);
    cuts.field(state);
    cuts.cuts += 1;
    cuts.guest_work += cut.guest_work;
    const counted = coverage orelse return;
    try observeState(a, state, cuts, counted);
    const trace = cut.trace orelse return;
    const storage = trace.storage orelse return;
    if (cuts.storage) |previous| {
        if (cut.guest_work != 0 and (storage.node_slots < previous.node_slots or
            storage.blob_slots < previous.blob_slots)) counted.collection_in_run += 1;
    }
    cuts.storage = storage;
}

pub fn run(
    a: std.mem.Allocator,
    runtimes: *const Runtimes,
    case: Case,
    hook: usize,
    quantum: u64,
    executor: Executor,
    coverage: ?*Coverage,
) !Row {
    var prepared = try prepare(a, runtimes, case, hook, executor);
    defer prepared.deinit();
    return drive(a, &prepared, case, hook, quantum, coverage, null);
}

pub fn prepare(
    a: std.mem.Allocator,
    runtimes: *const Runtimes,
    case: Case,
    hook: usize,
    executor: Executor,
) !core.Prepared {
    var prepared = try core.Prepared.initWithRuntime(a, case.image, &runtimes.artifacts[hook]);
    errdefer prepared.deinit();
    if (executor == .compiled) {
        try prepared.selectCompiled(a);
        if (prepared.selection() != .compiled) return error.CompiledUnavailable;
    }
    return prepared;
}

pub const Interrupt = struct {
    at: ?enum { request, yield } = null,
};

pub fn drive(
    a: std.mem.Allocator,
    prepared: *core.Prepared,
    case: Case,
    hook: usize,
    quantum: u64,
    coverage: ?*Coverage,
    interrupt: ?*Interrupt,
) !Row {
    var session = switch (case.origin) {
        .arguments => |bytes| try core.Session.start(a, prepared, bytes),
        .state => |bytes| try core.Session.restore(a, prepared, bytes),
    };
    defer session.deinit();
    var cuts: Cuts = .{};
    var replies: usize = 0;
    for (0..cuts_max) |_| {
        const observation = try session.run(quantum);
        try recordCut(a, &session, observation, &cuts, coverage);
        if (interrupt) |command| if (command.at == null) {
            if (try interruptBoundary(a, &session, observation, command, &cuts)) continue;
        };
        switch (observation) {
            .progressed => {},
            .yielded => try session.resumeYield(),
            .requested => {
                var pending = try session.pendingRequest(a);
                defer pending.deinit();
                const answer = try reply(a, case, pending.request, replies);
                defer a.free(answer);
                cuts.field(answer);
                replies += 1;
                try session.answer(answer);
            },
            .completed, .failed, .cancelled => break,
        }
    } else return error.Runaway;
    return .{
        .case = case.name,
        .hooks = hook,
        .quantum = quantum,
        .cuts = cuts.cuts,
        .guest_work = cuts.guest_work,
        .digest = cuts.hash.finalResult(),
    };
}

fn interruptBoundary(
    a: std.mem.Allocator,
    session: *core.Session,
    observation: core.Observation,
    command: *Interrupt,
    cuts: *Cuts,
) !bool {
    switch (observation) {
        .yielded => command.at = .yield,
        .requested => {
            var pending = try session.pendingRequest(a);
            defer pending.deinit();
            var stale = pending.request.request_identity;
            stale[0] ^= 1;
            const response = try protocol.encodeOwned(protocol.Result, a, .{
                .request_identity = stale,
                .value = &.{},
            });
            defer a.free(response);
            if (session.answer(response)) |_| return error.AcceptedStaleReply else |err| {
                if (err != error.InvalidResult) return err;
            }
            const retained = try session.observe();
            if (retained != .requested) return error.LostRequest;
            try recordCut(a, session, retained, cuts, null);
            command.at = .request;
        },
        else => return false,
    }
    try session.cancel(.{ .text = "oracle cancellation" });
    try recordCut(a, session, try session.observe(), cuts, null);
    return true;
}

fn eligible(opcode: data.program.Opcode) bool {
    return switch (opcode) {
        .constant, .move, .select, .field, .variant_payload, .variant_tag, .enum_tag => true,
        .integer_add, .integer_sub, .integer_mul, .integer_div, .integer_rem => true,
        .integer_bit_and, .integer_bit_or, .integer_bit_xor, .integer_bit_not => true,
        .integer_convert, .equal, .less, .boolean_not, .sequence_get => true,
        else => false,
    };
}

pub fn coverDirect(a: std.mem.Allocator, case: Case, coverage: *Coverage) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var prepared = try core.Prepared.initRealization(a, case.image, .direct);
    defer prepared.deinit();
    var session = switch (case.origin) {
        .arguments => |bytes| try direct.Session.start(a, &prepared, bytes),
        .state => |bytes| try direct.Session.restore(a, &prepared, bytes),
    };
    defer session.deinit();
    try session.observeCensus();
    session.census.?.exits = try observedExits(arena.allocator(), session.program);
    var replies: usize = 0;
    var failed = false;
    for (0..cuts_max) |_| switch (try session.run(256)) {
        .progressed => {},
        .yielded => try session.resumeYield(),
        .requested => {
            var pending = try session.pendingRequest(a);
            defer pending.deinit();
            const answer = try reply(a, case, pending.request, replies);
            defer a.free(answer);
            replies += 1;
            try session.answer(answer);
        },
        .failed => {
            failed = true;
            break;
        },
        .completed, .cancelled => break,
    } else return error.Runaway;
    const counted = session.census.?;
    const program = session.program;
    if (failed) if (counted.last) |site| {
        const code = program.blocks[site.block];
        if (site.position < code.instructions.len and
            eligible(code.instructions[site.position].opcode)) coverage.fault_eligible += 1;
    };
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    try coverEdges(a, admitted, counted.exits.?, coverage);
    const compiled = lower.compile(a, admitted, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return,
    };
    defer compiled.deinit();
    const image = &compiled.image;
    for (counted.blocks, 0..) |steps, block| {
        if (steps == 0) continue;
        const lowered = image.blocks[block];
        for (image.ops[lowered.ip..][0..lowered.charge]) |op| {
            if (kci.terminates(op.code)) continue;
            if (op.drops.len != 0) coverage.kill_row += 1;
            for (op.operands.of(kci.Operand, image.operands), 0..) |operand, position| {
                if (operand.owned and kci.consumes(op.code, position) and
                    compiled.catalog.counted(operand.schema)) coverage.non_copy_consume += 1;
            }
        }
    }
}

fn observedExits(a: std.mem.Allocator, program: data.activation.Program) ![]census.Exit {
    const result = try a.alloc(census.Exit, program.blocks.len);
    for (result, program.blocks) |*item, block| {
        const successors = try projection.successors(a, block.terminator);
        item.* = .{ .edges = try a.alloc(bool, successors.len) };
        @memset(item.edges, false);
    }
    return result;
}

fn coverEdges(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    executed: []const census.Exit,
    coverage: *Coverage,
) !void {
    const bytes = try projection.plannedBytes(a, admitted);
    defer a.free(bytes);
    var planned = try projection.decode(projection.PlannedProgram, a, bytes);
    defer planned.deinit();
    const program = admitted.program();
    const exits = planned.value.prepared.exits;
    for (program.blocks, exits, executed) |block, exit, observed| {
        if (observed.terminated and exit.capture.len != 0) coverage.capture_row += 1;
        if (observed.terminated and exit.route == .call and exit.tail) coverage.tail_call += 1;
        const targets = try projection.successors(planned.arena.allocator(), block.terminator);
        if (exit.edges.len != targets.len) continue;
        for (exit.edges, targets, observed.edges) |row, edge, selected| {
            if (!selected) continue;
            if (row.moves.len < edge.assignments.len) coverage.dead_destination += 1;
            if (row.clear.len != 0) coverage.non_copy_source += 1;
            if (program.blocks[@intCast(row.block)].custody != block.custody)
                coverage.scope_change += 1;
        }
    }
}

pub fn writeRow(writer: *std.Io.Writer, row: Row) !void {
    try writer.print("{s} {d} {d} {d} {d} {x}\n", .{
        row.case,
        row.hooks,
        row.quantum,
        row.cuts,
        row.guest_work,
        &row.digest,
    });
}

pub fn baseSelected(case: Case, quantum: u64) bool {
    if (std.mem.eql(u8, case.name, "w6")) return quantum == 256;
    for (base_quanta) |selected| if (selected == quantum) return true;
    return false;
}
