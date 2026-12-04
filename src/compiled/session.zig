// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const g = data.graph;
const base = @import("../base/session.zig");
const profile = @import("../base/profile.zig");
const Prepared = @import("../interpreter_v2/prepared.zig").Prepared;
const Store = @import("../interpreter_v2/store.zig").Store;
const repr = @import("repr.zig");
const engine = @import("engine.zig");
const codec = @import("codec.zig");
const bridge = @import("bridge.zig");
const Code = @import("code.zig").Code;
const Runner = @import("code.zig").Runner;
const Selected = @import("code.zig").Executor;
const Binding = @import("guest.zig").Binding;
const Word = repr.Word;
const Native = repr.Native;
const CapturePhase = @import("../interpreter_v2/runtime_types.zig").CapturePhase;

pub const Error = base.Error || bridge.Error || error{InvalidCompiledBridge};

pub const Limits = struct {
    main: engine.Limits = .{ .registers = 1 << 18, .frames = 1 << 12 },
    projector: engine.Limits = .{ .registers = 1 << 18, .frames = 1 << 11 },
    budget_ratio: u64 = 64,
    heap_words: u64 = 1 << 27,
};

pub const Deopts = struct {
    fuel: u64 = 0,
    depth: u64 = 0,
    allocation: u64 = 0,
    reopts: u64 = 0,
    blocked: u64 = 0,
    retired: u64 = 0,
};

const Phase = union(enum) {
    initial,
    parked,
    replied,
    finished: Finish,
    yielded,
    stored: Stored,
    fallback: base.Session,
};

const Finish = struct { failed: bool, schema: u64 };

const Stored = struct { state: []u8, replied: bool, effect: u32, schema: u64 };

const Snapshot = struct {
    phase: enum { initial, parked, replied, completed, failed },
    stored: ?[]u8 = null,
    schema: u64 = 0,
    suspension: engine.Engine.Suspension = .{},
    words: []Word = &.{},
    command: []u8 = &.{},
    event: []u8 = &.{},
    transitions: u64,

    fn native(self: *const Snapshot) bool {
        return self.stored == null and self.suspension.frames.len != 0;
    }
};

const Executor = struct {
    metered: repr.Metered,
    heap: repr.Heap,
    guest: repr.Heap,
    main: engine.Engine,
    projector: ?engine.Engine,
};

pub const Service = struct {
    function: u32,
    registers: engine.Registers,
    spills: @import("lower.zig").SpillRow,
};

pub const Session = struct {
    pub const ExecutionError = Error;
    allocator: std.mem.Allocator,
    code: *Code,
    program: ir.Program,
    program_identity: [32]u8,
    executable: *const Prepared,
    facts: data.admission.SchemaFacts,
    effects: profile.Bridge,
    limits: Limits,
    executor: ?*Executor = null,
    program_argument: bool,
    program_word: ?Word = null,
    program_bytes: []const u8 = &.{},
    binding: ?*Binding = null,
    verified_guest: ?[32]u8 = null,
    phase: Phase = .initial,
    arguments: []u8 = &.{},
    literals: []p.Literal = &.{},
    command: []u8 = &.{},
    event: std.ArrayList(u8) = .empty,
    pinned: ?Snapshot = null,
    tainted: bool = false,
    poisoned: bool = false,
    transitions: u64 = 0,
    deopts: Deopts = .{},
    segments: u64 = 0,
    cuts: u64 = 0,
    discarded_transitions: u64 = 0,
    conversion_bytes: u64 = 0,
    retired: bool = false,
    runner: Runner,

    storage_statistics: @FieldType(@FieldType(base.Session, "store"), "statistics") = null,
    entry_counter: ?base.Counter = null,
    return_counter: ?base.Counter = null,

    pub const Transaction = struct {
        issuer: *Session,
        fallback: ?base.Session.Transaction,
        poisoned: bool,
        transitions: u64,

        pub fn commit(self: *Transaction) void {
            const session = self.issuer;
            if (self.fallback) |*active| active.commit();
            session.unpin();
            self.* = undefined;
        }

        pub fn rollback(self: *Transaction) void {
            const session = self.issuer;
            if (self.fallback) |*active| {
                active.rollback();
            } else session.restorePin();
            session.poisoned = self.poisoned;
            session.transitions = self.transitions;
            self.* = undefined;
        }
    };

    pub fn start(
        resident: std.mem.Allocator,
        code: *Code,
        executable: *const Prepared,
        arguments: []const u8,
        effects: profile.Bridge,
        program_argument: bool,
        limits: Limits,
        runner: Runner,
    ) Error!Session {
        const admitted = try executable.admitted();
        _ = try profile.check(admitted, effects);
        code.retain();
        var result: Session = .{
            .allocator = resident,
            .code = code,
            .program = code.main.program,
            .program_identity = code.image,
            .executable = executable,
            .facts = admitted.schemaFacts(),
            .effects = effects,
            .limits = limits,
            .program_argument = program_argument,
            .runner = runner,
        };
        errdefer result.deinit();
        const admission = try repr.decide(.admission, admitArguments, .{
            &result,
            admitted,
            arguments,
        });
        if (admission == .done) return result;
        const fallback = try result.startBase(arguments);
        result.phase = .{ .fallback = fallback };
        return result;
    }

    pub fn startBound(
        resident: std.mem.Allocator,
        code: *Code,
        executable: *const Prepared,
        initial: []const u8,
        effects: profile.Bridge,
        binding: *Binding,
        runner: Runner,
    ) Error!Session {
        const admitted = try executable.admitted();
        if (!code.boundTo(binding.artifact_id) or
            binding.state.load(.acquire) != .ready or
            !std.mem.eql(u8, &code.image, &admitted.identity())) return error.InvalidState;
        code.retain();
        var self: Session = .{
            .allocator = resident,
            .code = code,
            .program = admitted.program(),
            .program_identity = code.image,
            .executable = executable,
            .facts = admitted.schemaFacts(),
            .effects = effects,
            .limits = .{},
            .program_argument = true,
            .runner = runner,
        };
        errdefer self.deinit();
        self.useBinding(binding);
        const admission = try repr.decide(.admission, admitInitial, .{ &self, initial });
        if (admission == .refused) {
            const fallback = try self.startBase(initial);
            self.phase = .{ .fallback = fallback };
        }
        return self;
    }

    pub fn useBinding(self: *Session, binding: *Binding) void {
        std.debug.assert(self.binding == null and self.program_word == null);
        std.debug.assert(binding.state.load(.acquire) == .ready);
        self.binding = binding.retain();
        self.program_word = binding.word;
        self.program_bytes = binding.admittedLiteral().bytes;
        self.verified_guest = binding.guest_id;
    }

    fn admitInitial(self: *Session, input: []const u8) Error!void {
        var metered: repr.Metered = .{ .parent = self.allocator };
        const a = metered.allocator();
        const owned = try a.dupe(u8, input);
        errdefer a.free(owned);
        const entry = self.program.functions[@intCast(self.program.roots.entry)];
        if (entry.inputs.len != 2) return error.InvalidState;
        const literals = try a.alloc(p.Literal, 2);
        errdefer a.free(literals);
        literals[0] = self.binding.?.admittedLiteral();
        if (literals[0].schema != entry.layout.slots[@intCast(entry.inputs[0])])
            return error.InvalidState;
        literals[1] = .{ .schema = entry.layout.slots[@intCast(entry.inputs[1])], .bytes = owned };
        try data.admission.value(a, self.program.schemas, self.facts, literals[1]);
        self.arguments = owned;
        self.literals = literals;
    }

    pub fn fromBase(
        code: *Code,
        executable: *const Prepared,
        fallback: base.Session,
        effects: profile.Bridge,
        program_argument: bool,
        runner: Runner,
    ) Session {
        code.retain();
        var bound = fallback;
        bound.bindLiterals(code.literalLease(), 0);
        return .{
            .allocator = if (fallback.backing) |owned| owned.parent else fallback.allocator,
            .code = code,
            .program = code.main.program,
            .program_identity = code.image,
            .executable = executable,
            .facts = fallback.value_facts,
            .effects = effects,
            .limits = .{},
            .program_argument = program_argument,
            .transitions = fallback.transitions,
            .phase = .{ .fallback = bound },
            .runner = runner,
        };
    }

    pub fn attachCounters(self: *Session) void {
        if (self.fallbackSession()) |session| {
            session.store.statistics = self.storage_statistics;
            session.entry_counter = self.entry_counter;
            session.return_counter = self.return_counter;
        }
    }

    fn admitArguments(
        self: *Session,
        admitted: *const data.program_image.Admitted,
        arguments: []const u8,
    ) Error!void {
        var metered: repr.Metered = .{ .parent = self.allocator };
        const allocator = metered.allocator();
        const owned = try allocator.dupe(u8, arguments);
        errdefer allocator.free(owned);
        const entry = admitted.program().functions[@intCast(admitted.program().roots.entry)];
        const literals = try allocator.alloc(p.Literal, entry.inputs.len);
        errdefer allocator.free(literals);
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        try Store.admitArguments(admitted, owned, scratch.allocator(), literals);
        self.arguments = owned;
        self.literals = literals;
    }

    pub fn deinit(self: *Session) void {
        switch (self.phase) {
            .fallback => |*fallback| fallback.deinit(),
            .stored => |stored| self.allocator.free(stored.state),
            else => {},
        }
        if (self.pinned) |*pinned| self.forget(pinned);
        self.dropExecutor();
        if (self.binding) |binding| binding.release();
        self.code.release();
        self.event.deinit(self.allocator);
        self.allocator.free(self.arguments);
        self.allocator.free(self.literals);
        self.allocator.free(self.command);
        self.* = undefined;
    }

    fn machine(self: *Session) *engine.Engine {
        return &self.executor.?.main;
    }

    fn charged(self: *Session) std.mem.Allocator {
        const executor = self.executor orelse return self.allocator;
        return executor.metered.allocator();
    }

    fn executorFor(self: *Session) Error!*Executor {
        if (self.executor) |executor| return executor;
        var metered: repr.Metered = .{ .parent = self.allocator };
        const executor = try metered.allocator().create(Executor);
        errdefer self.allocator.destroy(executor);
        executor.metered = .{ .parent = self.allocator };
        const resident = executor.metered.allocator();
        executor.heap = .{ .backing = resident, .limit_words = self.limits.heap_words };
        executor.guest = .{ .backing = resident, .mortal = false };
        executor.main = try engine.Engine.init(
            resident,
            self.code.main,
            &executor.heap,
            self.limits.main,
        );
        const runners = self.code.runners(self.runner);
        executor.main.ahead = if (runners) |pair| pair.main else null;
        executor.projector = null;
        if (self.code.roleImage(.projector)) |helper| {
            executor.projector = engine.Engine.dormant(
                resident,
                helper,
                &executor.heap,
                self.limits.projector,
            );
            executor.projector.?.ahead = if (runners) |pair| pair.projector else null;
        }
        self.executor = executor;
        return executor;
    }

    fn dropExecutor(self: *Session) void {
        const executor = self.executor orelse return;
        executor.main.deinit();
        if (executor.projector) |*projector| projector.deinit();
        executor.heap.deinit();
        executor.guest.deinit();
        self.allocator.destroy(executor);
        self.executor = null;
        if (self.binding == null) {
            self.program_word = null;
            self.allocator.free(self.program_bytes);
            self.program_bytes = &.{};
        }
        self.tainted = false;
    }

    pub fn catalog(self: *const Session) *const repr.Catalog {
        return &self.code.main.catalog;
    }

    pub fn exact(self: *const Session) bridge.Exact {
        const program = self.program.functions[@intCast(self.program.roots.entry)];
        const known: ?bridge.Known = if (self.program_word) |word| .{
            .word = word,
            .schema = program.layout.slots[@intCast(program.inputs[0])],
            .bytes = self.program_bytes,
        } else null;
        return .{ .compiled = self.code.main, .identity = self.program_identity, .known = known };
    }

    fn releaseArguments(self: *Session) void {
        if (self.phase == .initial) return;
        if (self.pinned) |pinned| if (pinned.phase == .initial) return;
        self.allocator.free(self.arguments);
        self.allocator.free(self.literals);
        self.arguments = &.{};
        self.literals = &.{};
    }

    pub fn fallbackSession(self: *Session) ?*base.Session {
        return if (self.phase == .fallback) &self.phase.fallback else null;
    }

    pub fn executing(self: *const Session) Selected {
        if (self.retired) return .base;
        return self.code.executor(self.runner);
    }

    pub fn select(self: *Session, runner: Runner) void {
        if (runner == self.runner) return;
        std.debug.assert(runner == .compiled);
        self.runner = runner;
        const executor = self.executor orelse return;
        executor.main.ahead = null;
        if (executor.projector) |*projector| projector.ahead = null;
    }

    pub fn observe(self: *Session) Error!base.Observation {
        if (self.poisoned) return error.InvalidState;
        return switch (self.phase) {
            .initial, .replied => .progressed,
            .yielded => .yielded,
            .parked => .{ .requested = .{
                .effect = self.machine().suspension().effect,
                .payload = self.encoded(self.machine().suspension().payload.schema),
            } },
            .stored => |stored| if (stored.replied) .progressed else .{ .requested = .{
                .effect = stored.effect,
                .payload = self.encoded(stored.schema),
            } },
            .finished => |finish| if (finish.failed)
                .{ .failed = self.encoded(finish.schema) }
            else
                .{ .completed = self.encoded(finish.schema) },
            .fallback => |*fallback| fallback.observe(),
        };
    }

    fn encoded(self: *const Session, schema: u64) g.Value {
        if (data.scalar.width(self.program.schemas[@intCast(schema)]) != null) {
            var bits: [8]u8 = @splat(0);
            @memcpy(bits[0..self.event.items.len], self.event.items);
            return .{ .schema = schema, .body = .{ .scalar = bits } };
        }
        return .{ .schema = schema, .body = .{ .blob = .{ .id = 0 } } };
    }

    pub fn bytes(self: *Session, value: *const g.Value) Error![]const u8 {
        if (self.phase == .fallback) return self.phase.fallback.bytes(value);
        if (value.schema >= self.program.schemas.len) return error.InvalidValue;
        return switch (value.body) {
            .scalar => |*bits| bits[0 .. data.scalar.width(
                self.program.schemas[@intCast(value.schema)],
            ) orelse return error.InvalidValue],
            .blob => |blob| if (blob.id == 0) self.event.items else error.InvalidValue,
            else => error.InvalidValue,
        };
    }

    fn encode(self: *Session, value: Native) Error!void {
        self.event.clearRetainingCapacity();
        var encoder: codec.Encoder = .{ .catalog = self.catalog(), .allocator = self.charged() };
        defer encoder.deinit();
        try encoder.encode(value.schema, value.word, &self.event);
    }

    pub fn replyBridge(
        self: *Session,
        image: [32]u8,
        effect_id: p.Id,
        bytes_value: []const u8,
    ) Error!void {
        if (self.phase == .fallback)
            return self.phase.fallback.replyBridge(image, effect_id, bytes_value);
        if (!std.mem.eql(u8, &image, &self.program_identity)) return error.InvalidBridge;
        if (self.poisoned) return error.InvalidState;
        const pending: u32 = switch (self.phase) {
            .parked => self.machine().suspension().effect,
            .stored => |stored| if (stored.replied) return error.InvalidState else stored.effect,
            else => return error.InvalidState,
        };
        _ = try base.admitReply(self.allocator, self.program, self.facts, .{
            .pending = pending,
            .effect = effect_id,
            .bytes = bytes_value,
        });
        const owned = try self.allocator.dupe(u8, bytes_value);
        self.allocator.free(self.command);
        self.command = owned;
        switch (self.phase) {
            .parked => self.phase = .replied,
            .stored => |*stored| stored.replied = true,
            else => unreachable,
        }
    }

    pub fn run(self: *Session, budget: ?u64) Error!base.Observation {
        if (self.poisoned) return error.InvalidState;
        const fuel = if (budget) |quantum|
            quantum *| self.limits.budget_ratio
        else
            std.math.maxInt(u64);
        try self.advance(fuel, false);
        if (self.phase == .fallback) return self.runFallback(budget);
        return self.observe();
    }

    pub fn runBounded(self: *Session, steps: u64) Error!base.Observation {
        if (self.poisoned) return error.InvalidState;
        if (steps == 0) return self.observe();
        try self.advance(steps, true);
        if (self.phase == .fallback) return self.runFallback(steps);
        return self.observe();
    }

    fn advance(self: *Session, fuel: u64, hard_limit: bool) Error!void {
        errdefer self.poisoned = true;
        switch (self.phase) {
            .initial, .replied => {},
            .stored => |stored| {
                if (!stored.replied) return;
                try self.materialize();
                if (self.phase == .fallback) return;
            },
            .parked, .finished, .yielded, .fallback => return,
        }
        if (hard_limit and self.entryCharge() > fuel) {
            if (self.phase == .replied) try self.store();
            return self.fallBack();
        }
        var anchor = switch (try repr.decide(.pin, intervalStart, .{ self, hard_limit })) {
            .done => |snapshot| snapshot,
            .refused => |cause| return self.deopt(null, cause),
        };
        var work: u64 = 0;
        const refused: ?engine.Cause = refused: {
            errdefer self.transitions +%= work;
            errdefer self.release(&anchor);
            const attempt = try repr.decide(.segment, segment, .{ self, fuel, hard_limit, &work });
            const outcome = switch (attempt) {
                .done => |value| value,
                .refused => |cause| break :refused cause,
            };
            break :refused switch (try repr.decide(.settle, settle, .{ self, outcome })) {
                .done => null,
                .refused => |cause| cause,
            };
        };
        if (refused) |cause| {
            self.discarded_transitions +|= work;
            return self.deopt(&anchor, cause);
        }
        self.segments += 1;
        if (self.entry_counter) |counter| counter.count.* +|= self.machine().entries.count;
        if (self.return_counter) |counter| counter.count.* +|= self.machine().returns.count;
        self.release(&anchor);
        self.releaseArguments();
    }

    fn runFallback(self: *Session, budget: ?u64) Error!base.Observation {
        const fallback = &self.phase.fallback;
        defer self.transitions = fallback.transitions;
        return fallback.run(budget);
    }

    fn entryCharge(self: *Session) u64 {
        const image = &self.code.main.image;
        const block = if (self.phase == .initial)
            image.functions[image.entry].entry
        else
            image.edges[self.machine().suspension().pending].block;
        return image.blocks[block].charge;
    }

    fn segment(self: *Session, fuel: u64, hard_limit: bool, work: *u64) Error!engine.Outcome {
        const executor = try self.executorFor();
        const machine_ = &executor.main;
        machine_.count(
            if (self.entry_counter) |counter| counter.functions else &.{},
            if (self.return_counter) |counter| counter.functions else &.{},
        );
        machine_.transitions = self.transitions;
        if (self.phase == .initial) {
            const inputs = try self.decodeArguments(try machine_.inputScratch());
            try machine_.start(self.code.main.image.entry, inputs);
        } else {
            const schema = self.program.effects[@intCast(machine_.suspension().effect)].result;
            var decoder: codec.Codec = .{ .catalog = self.catalog(), .heap = &executor.heap };
            defer decoder.deinit();
            const word = try decoder.decode(schema, self.command);
            try machine_.reply(.{ .word = word, .schema = schema });
        }
        defer work.* = machine_.transitions -% self.transitions;
        return if (hard_limit) machine_.runHard(fuel) else machine_.run(fuel);
    }

    fn decodeArguments(self: *Session, out: []Native) Error![]Native {
        if (self.literals.len > out.len) return error.InvalidState;
        for (self.literals, out[0..self.literals.len], 0..) |literal, *native, index| {
            const guest = self.program_argument and index == 0;
            native.* = .{ .schema = literal.schema, .word = if (guest)
                try self.guestProgram(literal)
            else
                try self.decode(&self.executor.?.heap, literal) };
        }
        return out[0..self.literals.len];
    }

    fn decode(self: *Session, heap: *repr.Heap, literal: p.Literal) Error!Word {
        var decoder: codec.Codec = .{ .catalog = self.catalog(), .heap = heap };
        defer decoder.deinit();
        return decoder.decode(literal.schema, literal.bytes);
    }

    fn guestProgram(self: *Session, literal: p.Literal) Error!Word {
        if (self.program_word) |word| return word;
        const word = try self.decode(&self.executor.?.guest, literal);
        self.program_bytes = try self.charged().dupe(u8, literal.bytes);
        self.program_word = word;
        return word;
    }

    fn settle(self: *Session, outcome: engine.Outcome) Error!void {
        switch (outcome) {
            .requested => |request| {
                try self.encode(request.payload);
                self.phase = .parked;
            },
            .completed, .failed => |result| {
                try self.encode(result);
                self.executor.?.heap.drop(self.catalog(), result.schema, result.word);
                const failed = outcome == .failed;
                self.phase = .{ .finished = .{ .failed = failed, .schema = result.schema } };
            },
            .yielded => self.phase = .yielded,
        }
        self.transitions = self.machine().transitions;
    }

    fn pin(self: *Session) Error!Snapshot {
        return switch (self.phase) {
            .initial => .{ .phase = .initial, .transitions = self.transitions },
            .parked, .replied => self.capture(),
            .finished => |finish| .{
                .phase = if (finish.failed) .failed else .completed,
                .schema = finish.schema,
                .event = try self.charged().dupe(u8, self.event.items),
                .transitions = self.transitions,
            },
            .stored => |stored| self.copyStored(stored),
            .yielded, .fallback => error.InvalidState,
        };
    }

    fn intervalStart(self: *Session, hard_limit: bool) Error!Snapshot {
        if (!hard_limit or (self.phase != .replied and self.phase != .parked)) return self.pin();
        const suspended = self.machine().suspension();
        const state = try self.bridgeBytes(self.charged());
        errdefer self.allocator.free(state);
        if (self.pinned) |*rollback| if (rollback.native()) {
            const rollback_state = try self.rollbackBytes(rollback);
            self.dropSnapshotWords(rollback);
            rollback.stored = rollback_state;
        };
        return .{
            .phase = if (self.phase == .replied) .replied else .parked,
            .transitions = self.transitions,
            .stored = state,
            .suspension = .{ .effect = suspended.effect, .payload = suspended.payload },
        };
    }

    fn rollbackBytes(self: *Session, rollback: *const Snapshot) Error![]u8 {
        var current = try self.capture();
        defer self.release(&current);
        self.machine().abandon();
        self.install(rollback);
        defer {
            self.machine().abandon();
            self.install(&current);
        }
        return self.bridgeBytes(self.charged());
    }

    fn copyStored(self: *Session, stored: Stored) Error!Snapshot {
        const allocator = self.charged();
        var result: Snapshot = .{
            .phase = if (stored.replied) .replied else .parked,
            .suspension = .{
                .effect = stored.effect,
                .payload = .{ .word = 0, .schema = stored.schema },
            },
            .transitions = self.transitions,
        };
        const state = try allocator.dupe(u8, stored.state);
        errdefer self.allocator.free(state);
        result.command = try allocator.dupe(u8, if (stored.replied) self.command else &.{});
        errdefer self.allocator.free(result.command);
        result.event = try allocator.dupe(u8, self.event.items);
        result.stored = state;
        return result;
    }

    fn capture(self: *Session) Error!Snapshot {
        const allocator = self.charged();
        const suspended = self.machine().suspension();
        var result: Snapshot = .{
            .phase = if (self.phase == .replied) .replied else .parked,
            .suspension = suspended,
            .transitions = self.transitions,
        };
        result.suspension.frames = try allocator.dupe(engine.Frame, suspended.frames);
        errdefer self.allocator.free(result.suspension.frames);
        var count: usize = 0;
        for (0..suspended.frames.len) |index| count += self.machine().spillsAt(index).count();
        result.words = try allocator.alloc(Word, count);
        errdefer self.allocator.free(result.words);
        const command = if (self.phase == .replied) self.command else &.{};
        result.command = try allocator.dupe(u8, command);
        errdefer self.allocator.free(result.command);
        result.event = try allocator.dupe(u8, self.event.items);
        var at: usize = 0;
        for (suspended.frames, 0..) |frame, index| {
            const registers = self.machine().registersOf(index);
            var spills = self.machine().spillsAt(index).iterator();
            while (spills.next()) |member| {
                const slot: u32 = @intCast(member);
                result.words[at] = registers.get(slot);
                self.dupCounted(self.slotSchema(frame.function, slot), result.words[at]);
                at += 1;
            }
        }
        self.dupCounted(suspended.payload.schema, suspended.payload.word);
        return result;
    }

    fn slotSchema(self: *const Session, function: u32, slot: u32) u64 {
        return self.program.functions[function].layout.slots[slot];
    }

    fn dupCounted(self: *const Session, schema: u64, word: Word) void {
        if (self.catalog().counted(schema)) repr.dup(word);
    }

    fn release(self: *Session, pinned: *Snapshot) void {
        if (pinned.native()) self.dropSnapshotWords(pinned);
        self.forget(pinned);
    }

    fn dropSnapshotWords(self: *Session, pinned: *Snapshot) void {
        const heap = &self.executor.?.heap;
        const suspended = pinned.suspension;
        var at: usize = 0;
        for (suspended.frames, 0..) |frame, index| {
            var spills = self.code.main.spills(suspended.siteAt(index)).iterator();
            while (spills.next()) |member| {
                const schema = self.slotSchema(frame.function, @intCast(member));
                heap.drop(self.catalog(), schema, pinned.words[at]);
                at += 1;
            }
        }
        heap.drop(self.catalog(), suspended.payload.schema, suspended.payload.word);
        self.allocator.free(suspended.frames);
        self.allocator.free(pinned.words);
        pinned.suspension.frames = &.{};
        pinned.suspension.payload.word = 0;
        pinned.words = &.{};
    }

    fn forget(self: *Session, pinned: *Snapshot) void {
        self.allocator.free(pinned.suspension.frames);
        self.allocator.free(pinned.words);
        self.allocator.free(pinned.command);
        self.allocator.free(pinned.event);
        if (pinned.stored) |state| self.allocator.free(state);
        pinned.* = undefined;
    }

    fn install(self: *Session, pinned: *const Snapshot) void {
        self.machine().reinstate(pinned.suspension);
        var at: usize = 0;
        for (0..pinned.suspension.frames.len) |index| {
            var spills = self.machine().spillsAt(index).iterator();
            while (spills.next()) |member| {
                const slot: u32 = @intCast(member);
                self.machine().setRegister(index, slot, pinned.words[at]);
                at += 1;
            }
        }
        self.machine().transitions = pinned.transitions;
    }

    fn unpin(self: *Session) void {
        if (self.pinned) |*pinned| self.release(pinned);
        self.pinned = null;
        self.releaseArguments();
    }

    fn discardLive(self: *Session) void {
        switch (self.phase) {
            .fallback => |*fallback| fallback.deinit(),
            .stored => |stored| self.allocator.free(stored.state),
            .parked, .replied => if (!self.poisoned) return self.machine().discard(),
            .initial, .finished, .yielded => {},
        }
        if (self.executor == null) return;
        self.machine().abandon();
        self.tainted = true;
    }

    fn restorePin(self: *Session) void {
        var pinned = self.pinned.?;
        self.pinned = null;
        self.discardLive();
        switch (pinned.phase) {
            .initial => {
                self.phase = .initial;
                self.dropExecutor();
            },
            .parked, .replied => if (pinned.stored) |state| {
                self.dropExecutor();
                self.phase = .{ .stored = .{
                    .state = state,
                    .replied = pinned.phase == .replied,
                    .effect = pinned.suspension.effect,
                    .schema = pinned.suspension.payload.schema,
                } };
                pinned.stored = null;
            } else {
                self.phase = if (pinned.phase == .replied) .replied else .parked;
                self.install(&pinned);
            },
            .completed, .failed => self.phase = .{ .finished = .{
                .failed = pinned.phase == .failed,
                .schema = pinned.schema,
            } },
        }
        std.mem.swap([]u8, &self.command, &pinned.command);
        self.event.deinit(self.allocator);
        self.event = .fromOwnedSlice(pinned.event);
        pinned.event = &.{};
        self.forget(&pinned);
    }

    fn tally(self: *Session, cause: engine.Cause) void {
        switch (cause) {
            .fuel => self.deopts.fuel += 1,
            .depth => self.deopts.depth += 1,
            .allocation => self.deopts.allocation += 1,
        }
    }

    fn deopt(self: *Session, anchor: ?*Snapshot, cause: engine.Cause) Error!void {
        self.tally(cause);
        if (anchor) |pinned| if (pinned.stored) |state| {
            self.phase = .{ .stored = .{
                .state = state,
                .replied = pinned.phase == .replied,
                .effect = pinned.suspension.effect,
                .schema = pinned.suspension.payload.schema,
            } };
            pinned.stored = null;
            self.forget(pinned);
            return self.fallBack();
        };
        if (self.phase == .replied) {
            if (anchor) |pinned| {
                self.machine().abandon();
                self.install(pinned);
                self.forget(pinned);
            }
            errdefer self.tainted = true;
            try self.store();
        } else if (anchor) |pinned| self.forget(pinned);
        try self.fallBack();
    }

    fn store(self: *Session) Error!void {
        const suspended = self.machine().suspension();
        const stored: Stored = .{
            .state = try self.bridgeBytes(self.charged()),
            .replied = self.phase == .replied,
            .effect = suspended.effect,
            .schema = suspended.payload.schema,
        };
        self.phase = .{ .stored = stored };
    }

    fn shed(self: *Session) Error!void {
        if (self.pinned) |*pinned| if (pinned.native()) {
            self.machine().abandon();
            self.install(pinned);
            const state = state: {
                errdefer {
                    self.machine().abandon();
                    self.tainted = true;
                }
                break :state try self.bridgeBytes(self.charged());
            };
            self.machine().abandon();
            self.allocator.free(pinned.suspension.frames);
            self.allocator.free(pinned.words);
            pinned.suspension.frames = &.{};
            pinned.words = &.{};
            pinned.suspension.payload.word = 0;
            pinned.stored = state;
        };
        self.dropExecutor();
    }

    fn fallBack(self: *Session) Error!void {
        try self.shed();
        const fallback = switch (self.phase) {
            .initial => try self.startBase(self.arguments),
            .stored => |stored| try self.restored(stored.state, stored.replied, stored.effect),
            else => unreachable,
        };
        if (self.phase == .stored) self.allocator.free(self.phase.stored.state);
        self.phase = .{ .fallback = fallback };
        self.attachCounters();
        self.allocator.free(self.command);
        self.command = &.{};
        self.event.clearAndFree(self.allocator);
        self.releaseArguments();
    }

    fn materialize(self: *Session) Error!void {
        const promotion = try repr.decide(.materialize, tryPromotion, .{self});
        if (promotion == .refused) self.tally(promotion.refused);
        if (self.phase == .stored) try self.fallBack();
    }

    fn bridgeBytes(self: *Session, allocator: std.mem.Allocator) Error![]u8 {
        return (try self.serializeBridge(.{ .allocate = allocator }, null)).bytes.?;
    }

    fn serializeBridge(
        self: *Session,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        const serialized = self.exact().serialize(
            self.charged(),
            self.machine(),
            destination,
            hasher,
        ) catch |err| return internalBridge(err);
        self.conversion_bytes +|= serialized.length;
        return serialized;
    }

    fn internalBridge(err: Error) Error {
        return if (err == error.InvalidBridge) error.InvalidCompiledBridge else err;
    }

    fn startBase(self: *Session, arguments: []const u8) Error!base.Session {
        const joined = if (self.binding) |binding|
            try std.mem.concat(self.allocator, u8, &.{ binding.admittedLiteral().bytes, arguments })
        else
            arguments;
        defer if (self.binding != null) self.allocator.free(joined);
        var result = try base.Session.start(self.allocator, self.executable, joined, self.effects);
        result.bindLiterals(self.code.literalLease(), 0);
        result.transitions = self.transitions;
        return result;
    }

    fn restored(self: *Session, state: []const u8, replied: bool, effect: u32) Error!base.Session {
        var result = base.Session.restore(
            self.allocator,
            self.executable,
            state,
            self.effects,
        ) catch |err| return internalBridge(err);
        errdefer result.deinit();
        result.transitions = self.transitions;
        result.bindLiterals(self.code.literalLease(), 0);
        if (replied) result.replyBridge(self.program_identity, effect, self.command) catch |err|
            return internalBridge(err);
        return result;
    }

    pub fn viewable(self: *const Session) bool {
        if (self.poisoned) return false;
        return switch (self.phase) {
            .initial, .parked, .replied, .stored => true,
            .finished, .yielded, .fallback => false,
        };
    }

    pub fn baseView(self: *Session) Error!base.Session {
        if (!self.viewable()) return error.InvalidState;
        switch (self.phase) {
            .initial => return self.startBase(self.arguments),
            .parked, .replied => {
                const effect = self.machine().suspension().effect;
                const state = try self.bridgeBytes(self.allocator);
                defer self.allocator.free(state);
                return self.restored(state, self.phase == .replied, effect);
            },
            .stored => |stored| return self.restored(stored.state, stored.replied, stored.effect),
            .finished, .yielded, .fallback => unreachable,
        }
    }

    pub fn checkpoint(self: *Session, allocator: std.mem.Allocator) Error![]u8 {
        return (try self.serializeCheckpoint(.{ .allocate = allocator }, null)).bytes.?;
    }

    pub fn capturePhase(self: *const Session) CapturePhase {
        return switch (self.phase) {
            .initial => .initial,
            .parked => .parked,
            .replied => .replied,
            .stored => |stored| if (stored.replied) .stored_replied else .stored,
            .finished => .finished,
            .yielded => .yielded,
            .fallback => .fallback,
        };
    }

    pub fn checkpointDigest(self: *Session) Error![32]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        _ = try self.serializeCheckpoint(.none, &hasher);
        return hasher.finalResult();
    }

    pub fn serializeCheckpoint(
        self: *Session,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        if (self.poisoned) return error.InvalidState;
        switch (self.phase) {
            .fallback => |*fallback| return fallback.serializeCheckpoint(destination, hasher),
            .parked => return self.serializeBridge(destination, hasher),
            .stored => |stored| if (!stored.replied) {
                const state = stored.state;
                const output = switch (destination) {
                    .none => null,
                    .allocate => |a| try a.dupe(u8, state),
                    .allocate_if_granted => |a| a.dupe(u8, state) catch |err| switch (err) {
                        error.OutOfMemory => null,
                    },
                    .buffer => |buffer| copy: {
                        if (buffer.len < state.len) return error.Capacity;
                        @memmove(buffer[0..state.len], state);
                        break :copy buffer[0..state.len];
                    },
                };
                if (hasher) |hash| hash.update(output orelse state);
                return .{ .bytes = output, .length = state.len };
            },
            else => {},
        }
        var view = try self.baseView();
        defer view.deinit();
        return view.serializeCheckpoint(destination, hasher);
    }

    pub fn begin(self: *Session) Error!Transaction {
        if (self.poisoned or self.transacting()) return error.InvalidState;
        try self.recover();
        if (self.phase == .fallback) return .{
            .issuer = self,
            .fallback = try self.phase.fallback.begin(),
            .poisoned = self.poisoned,
            .transitions = self.transitions,
        };
        self.pinned = try self.pin();
        return .{
            .issuer = self,
            .fallback = null,
            .poisoned = self.poisoned,
            .transitions = self.transitions,
        };
    }

    fn transacting(self: *const Session) bool {
        if (self.pinned != null) return true;
        return self.phase == .fallback and self.phase.fallback.transacting();
    }

    pub fn retire(self: *Session) Error!void {
        if (self.poisoned or self.transacting()) return error.InvalidState;
        if (self.retired) return;
        switch (self.phase) {
            .initial, .stored => try self.fallBack(),
            .parked, .replied => {
                try self.store();
                try self.fallBack();
            },
            .finished, .yielded, .fallback => {},
        }
        self.retired = true;
        self.deopts.retired += 1;
    }

    fn recover(self: *Session) Error!void {
        if (self.tainted and (try repr.decide(.compact, compact, .{self})) == .refused) return;
        if (self.retired) return;
        const promotion = try repr.decide(.reoptimize, tryPromotion, .{self});
        if (promotion == .refused) self.deopts.blocked += 1;
    }

    fn tryPromotion(self: *Session) Error!void {
        self.reoptimize() catch |err| switch (err) {
            error.InvalidBridge, error.UnsupportedValue => {},
            else => return err,
        };
    }

    fn reoptimize(self: *Session) Error!void {
        switch (self.phase) {
            .fallback => |*fallback| {
                if (!fallback.parked()) return;
                try self.fits(fallback);
                try self.loadFallback(fallback);
                fallback.deinit();
                self.phase = .parked;
            },
            .stored => |stored| {
                const created = self.executor == null;
                _ = try self.executorFor();
                errdefer self.abandonExecutor(created);
                var state = try data.state_image.decodeGraph(self.charged(), stored.state);
                defer state.deinit();
                try self.adopt(state.state);
                self.allocator.free(stored.state);
                self.phase = if (stored.replied) .replied else .parked;
            },
            else => return,
        }
        self.machine().transitions = self.transitions;
        self.deopts.reopts += 1;
    }

    fn fits(self: *const Session, fallback: *const base.Session) Error!void {
        const pending = fallback.request() catch return;
        const limits = self.limits.main;
        var frames: u64 = 0;
        var words: u64 = 0;
        var reference: ?g.NodeRef = pending.continuation;
        while (reference) |current| {
            const record = fallback.store.get(current) catch return;
            const at = bridge.continuationSite(self.program, record) orelse return;
            frames += 1;
            words += self.code.main.image.functions[at.function].slots;
            try engine.Engine.within(frames, limits.frames, words, limits.registers);
            reference = record.continuation.parent;
        }
    }

    fn loadFallback(self: *Session, fallback: *base.Session) Error!void {
        const created = self.executor == null;
        errdefer self.abandonExecutor(created);
        {
            var metered: repr.Metered = .{ .parent = self.allocator };
            const scratch = metered.allocator();
            var arena = std.heap.ArenaAllocator.init(scratch);
            defer arena.deinit();
            var reached = try fallback.reachable(arena.allocator(), scratch);
            defer reached.deinit();
            const executor = try self.executorFor();
            executor.main.abandon();
            try self.exact().fromReachable(scratch, &executor.heap, &reached, &executor.main);
        }
        errdefer self.event.clearAndFree(self.allocator);
        try self.encode(self.machine().suspension().payload);
        self.transitions = fallback.transitions;
    }

    fn abandonExecutor(self: *Session, created: bool) void {
        if (created) self.dropExecutor() else self.tainted = true;
    }

    fn adopt(self: *Session, state: data.process_state.State) Error!void {
        const executor = self.executor.?;
        executor.main.abandon();
        try self.exact().fromState(self.charged(), &executor.heap, state, &executor.main);
    }

    fn compact(self: *Session) Error!void {
        std.debug.assert(!self.transacting());
        switch (self.phase) {
            .parked, .replied => {},
            .initial, .finished, .stored => return self.dropExecutor(),
            .yielded, .fallback => return,
        }
        try self.store();
        self.dropExecutor();
    }

    pub fn service(self: *Session) ?Service {
        if (self.poisoned or self.phase != .parked) return null;
        const machine_ = self.machine();
        const frames = machine_.suspension().frames;
        const depth = frames.len - 1;
        return .{
            .function = frames[depth].function,
            .registers = machine_.registersOf(depth),
            .spills = machine_.spillsAt(depth),
        };
    }

    pub fn guestProgramWord(self: *const Session) ?Word {
        return self.program_word;
    }

    pub const Projection = enum { projected, rejected };

    pub const ProjectionWork = struct {
        grant: ?u64,
        transitions: u64 = 0,
        anchor: ?Snapshot = null,

        pub fn release(self: *ProjectionWork, session: *Session) void {
            if (self.anchor) |*anchor| session.release(anchor);
        }

        pub fn retry(self: *ProjectionWork, session: *Session, cause: engine.Cause) Error!void {
            if (self.anchor) |*anchor| {
                defer self.anchor = null;
                try session.deopt(anchor, cause);
            }
        }
    };

    pub fn project(
        self: *Session,
        allocator: std.mem.Allocator,
        machine_value: Native,
        out: *std.ArrayList(u8),
        work: *ProjectionWork,
    ) (Error || error{InvalidRecovery})!Projection {
        const helper = self.code.roleImage(.projector) orelse return .rejected;
        const entry = helper.program.functions[@intCast(helper.program.roots.entry)];
        if (entry.inputs.len != 1) return error.InvalidState;
        const input = entry.layout.slots[@intCast(entry.inputs[0])];
        if (work.grant != null) work.anchor = try self.intervalStart(true);
        const projector = &self.executor.?.projector.?;
        try projector.prepareScratch();
        const heap = &self.executor.?.heap;
        projector.reset();
        const outcome = outcome: {
            errdefer {
                projector.reset();
                self.tainted = true;
            }
            try projector.start(helper.image.entry, &.{.{
                .word = machine_value.word,
                .schema = input,
                .owned = false,
            }});
            defer work.transitions = projector.transitions;
            break :outcome if (work.grant) |grant|
                try projector.runHard(grant)
            else
                try projector.run(std.math.maxInt(u64));
        };
        switch (outcome) {
            .completed => |result| {
                defer heap.drop(&helper.catalog, result.schema, result.word);
                var encoder: codec.Encoder = .{
                    .catalog = &helper.catalog,
                    .allocator = allocator,
                };
                defer encoder.deinit();
                try encoder.encode(result.schema, result.word, out);
                return .projected;
            },
            .failed, .requested, .yielded => {
                projector.reset();
                self.tainted = true;
                return error.InvalidRecovery;
            },
        }
    }
};
