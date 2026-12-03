// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("compiler_options");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const ops = @import("../base/ops.zig");
const kci = @import("kci.zig");
const repr = @import("repr.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const natives = @import("natives.zig");
const Word = repr.Word;
const Native = repr.Native;
const threaded_dispatch = !builtin.cpu.arch.isWasm();

pub const Error = repr.Error || error{ InvalidProgram, FuelExhausted, DepthExhausted };

pub const tracing = @import("ahead_registry").trace;
const Trace = if (tracing) u64 else void;

pub fn traced(trace: u64, block: u64, transitions: u64) u64 {
    const step = [2]u64{ block, transitions };
    return std.hash.Wyhash.hash(trace, std.mem.asBytes(&step));
}

pub const Cause = repr.Cause;

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var hits: ?*[kci.handler_pairs.len]u64 = null;
    pub threadlocal var stopped: ?*const fn (*const Engine, Error) void = null;
} else void;

pub const Request = struct { effect: u32, payload: Native };

pub const Outcome = union(enum) {
    requested: Request,
    yielded,
    completed: Native,
    failed: Native,
};

pub const Limits = struct {
    frames: u32 = 1 << 12,
    registers: u32 = 1 << 20,
    natives: Seam(bool) = if (seam) true else {},
};

const counting = builtin.is_test or options.qualification;
const Visits = if (counting) ?[]u64 else void;

pub const seam = natives.seam;
const Seam = natives.Seam;
const absent = natives.absent;
pub const Step = if (seam) ?u32 else u32;
pub const Arrival = if (seam) union(enum) { entered: u32, returned: Word } else u32;
pub const Landing = enum { callee, caller, finished };

pub const Frame = struct { function: u32, base: u32, continuation: u32, site: u32 };

pub const Site = struct { function: u32, block: u32 };

pub const Registers = struct {
    engine: *const Engine,
    base: u32,

    pub fn get(self: Registers, slot: usize) Word {
        return self.engine.registers[self.base + slot];
    }
};

const State = enum { idle, ready, parked, yielded, finished, fuel_cut, poisoned };

const Counter = struct {
    functions: []const p.Id = &.{},
    count: u64 = 0,

    fn observe(self: *Counter, function: u32) void {
        if (std.mem.indexOfScalar(p.Id, self.functions, function) != null) self.count +|= 1;
    }
};

fn Scratch(comptime T: type, comptime capacity: usize) type {
    return union {
        common: [capacity]T,
        overflow: []T,

        fn init(allocator: std.mem.Allocator, width: u32) !@This() {
            if (width <= capacity) return .{ .common = undefined };
            return .{ .overflow = try allocator.alloc(T, width) };
        }

        fn get(self: *@This(), width: u32) []T {
            return if (width <= capacity) &self.common else self.overflow;
        }

        fn deinit(self: *@This(), allocator: std.mem.Allocator, width: u32) void {
            if (width > capacity) allocator.free(self.overflow);
        }
    };
}

pub const Engine = struct {
    pub const Ahead = *const fn (*Engine) Error!Outcome;

    allocator: std.mem.Allocator,
    compiled: *const lower.Compiled,
    image: *const kci.Image,
    catalog: *const repr.Catalog,
    heap: *repr.Heap,
    values: repr.Repr,
    limits: Limits,
    registers: []Word = &.{},
    frames: []Frame = &.{},
    depth: u32 = 0,
    base: u32 = 0,
    ip: u32 = 0,
    entering: u32 = 0,
    pending: u32 = 0,
    site: u32 = 0,
    effect: u32 = 0,
    failed_at: u32 = 0,
    payload: Native = .{ .word = 0, .schema = 0 },
    transitions: u64 = 0,
    trace: Trace = if (tracing) 0 else {},
    entries: Counter = .{},
    returns: Counter = .{},
    fuel: u64 = 0,
    hard_limit: bool = false,
    state: State = .idle,
    ahead: ?Ahead = null,
    scratch_ready: bool = false,
    arriving: Seam(bool) = absent(bool),
    declined: Seam([]bool) = absent([]bool),
    returned: Seam(Native) = absent(Native),
    visits: Visits = if (counting) null else {},
    operand_scratch: Scratch(Native, kci.operands_max) = .{ .common = undefined },
    word_scratch: Scratch(Word, kci.operands_max) = .{ .common = undefined },
    move_scratch: Scratch(Word, lower.moves_max) = .{ .common = undefined },

    pub fn init(
        allocator: std.mem.Allocator,
        compiled: *const lower.Compiled,
        heap: *repr.Heap,
        limits: Limits,
    ) Error!Engine {
        var machine = dormant(allocator, compiled, heap, limits);
        try machine.prepareScratch();
        return machine;
    }

    pub fn dormant(
        allocator: std.mem.Allocator,
        compiled: *const lower.Compiled,
        heap: *repr.Heap,
        limits: Limits,
    ) Engine {
        return .{
            .allocator = allocator,
            .compiled = compiled,
            .image = &compiled.image,
            .catalog = &compiled.catalog,
            .heap = heap,
            .values = compiled.representation(heap),
            .limits = limits,
            .scratch_ready = compiled.image.operands_max <= kci.operands_max and
                compiled.image.moves_max <= lower.moves_max and
                boundOf(compiled, limits) == 0,
        };
    }

    fn boundOf(compiled: *const lower.Compiled, limits: Limits) usize {
        return if (seam and limits.natives) compiled.natives.bindings.len else 0;
    }

    pub fn prepareScratch(self: *Engine) Error!void {
        if (self.scratch_ready) return;
        const width = self.image.operands_max;
        var operands = try Scratch(Native, kci.operands_max).init(self.allocator, width);
        errdefer operands.deinit(self.allocator, width);
        var words = try Scratch(Word, kci.operands_max).init(self.allocator, width);
        errdefer words.deinit(self.allocator, width);
        var moves = try Scratch(Word, lower.moves_max).init(self.allocator, self.image.moves_max);
        errdefer moves.deinit(self.allocator, self.image.moves_max);
        if (seam) {
            self.declined = try self.allocator.alloc(bool, boundOf(self.compiled, self.limits));
        }
        self.move_scratch = moves;
        self.operand_scratch = operands;
        self.word_scratch = words;
        self.protect();
        self.scratch_ready = true;
    }

    pub fn deinit(self: *Engine) void {
        if (self.scratch_ready) {
            const width = self.image.operands_max;
            self.operand_scratch.deinit(self.allocator, width);
            self.word_scratch.deinit(self.allocator, width);
            self.move_scratch.deinit(self.allocator, self.image.moves_max);
        }
        if (seam) self.allocator.free(self.declined);
        self.freeFile(Frame, self.frames);
        self.freeFile(Word, self.registers);
        self.* = undefined;
    }

    fn moveWords(self: *Engine) []Word {
        return self.move_scratch.get(self.image.moves_max);
    }

    fn wordScratch(self: *Engine) []Word {
        return self.word_scratch.get(self.image.operands_max);
    }

    pub fn count(self: *Engine, entries: []const p.Id, returns: []const p.Id) void {
        self.entries = .{ .functions = entries };
        self.returns = .{ .functions = returns };
        self.protect();
    }

    fn protect(self: *Engine) void {
        if (comptime !seam) return;
        const bindings = self.compiled.natives.bindings;
        if (self.declined.len == 0) return;
        for (bindings, self.declined) |*binding, *declined| {
            const protected = binding.intersects(self.entries.functions) or
                binding.intersects(self.returns.functions);
            declined.* = protected and !natives.faulty(.protected);
        }
    }

    pub fn reset(self: *Engine) void {
        self.depth = 0;
        self.ip = 0;
        self.transitions = 0;
        self.payload = .{ .word = 0, .schema = 0 };
        self.state = .idle;
    }

    pub const Parked = struct { function: u32, registers: Registers };

    pub fn parked(self: *const Engine) Error!Parked {
        if (self.state != .parked) return error.InvalidState;
        const frame = self.frames[self.depth];
        return .{ .function = frame.function, .registers = self.registersOf(self.depth) };
    }

    pub fn isParked(self: *const Engine) bool {
        return self.state == .parked;
    }

    pub inline fn end(self: *const Engine, frame: Frame) u32 {
        return frame.base + self.image.functions[frame.function].slots;
    }

    pub fn registersOf(self: *const Engine, index: usize) Registers {
        return .{ .engine = self, .base = self.frames[index].base };
    }

    pub fn setRegister(self: *Engine, frame: usize, slot: usize, word: Word) void {
        self.registers[self.frames[frame].base + slot] = word;
    }

    pub fn spillsAt(self: *const Engine, index: usize) lower.SpillRow {
        return self.compiled.spills(self.suspension().siteAt(index));
    }

    pub fn discard(self: *Engine) void {
        std.debug.assert(self.state == .parked);
        self.dropFrames(self.compiled.spills(self.site));
        self.values.release(self.payload);
        self.abandon();
    }

    pub fn discardCut(self: *Engine) void {
        std.debug.assert(self.state == .fuel_cut);
        const facts = self.compiled.facts;
        self.dropFrames(.{ .pool = facts.pool, .root = facts.live[self.entering][0] });
        self.abandon();
    }

    fn dropFrames(self: *Engine, top: lower.SpillRow) void {
        for (0..self.depth) |index| {
            const site = self.frames[index + 1].site;
            self.dropRow(index, self.compiled.spills(site));
        }
        self.dropRow(self.depth, top);
    }

    fn dropRow(self: *Engine, index: usize, row: lower.SpillRow) void {
        const function = self.frames[index].function;
        const layout = self.compiled.program.functions[function].layout.slots;
        const registers = self.registersOf(index);
        var slots = row.iterator();
        while (slots.next()) |slot| {
            const at: usize = @intCast(slot);
            self.heap.drop(self.catalog, @intCast(layout[at]), registers.get(at));
        }
    }

    pub const Suspension = struct {
        frames: []const Frame = &.{},
        site: u32 = 0,
        pending: u32 = 0,
        effect: u32 = 0,
        payload: Native = .{ .word = 0, .schema = 0 },

        pub fn siteAt(self: Suspension, index: usize) u32 {
            std.debug.assert(index < self.frames.len);
            return if (index + 1 == self.frames.len) self.site else self.frames[index + 1].site;
        }
    };

    pub fn suspension(self: *const Engine) Suspension {
        std.debug.assert(self.state == .parked);
        return .{
            .frames = self.frames[0 .. self.depth + 1],
            .site = self.site,
            .pending = self.pending,
            .effect = self.effect,
            .payload = self.payload,
        };
    }

    pub fn reinstate(self: *Engine, suspended: Suspension) void {
        std.debug.assert(self.state == .idle and suspended.frames.len != 0);
        const top = suspended.frames[suspended.frames.len - 1];
        std.debug.assert(self.end(top) <= self.registers.len);
        @memcpy(self.frames[0..suspended.frames.len], suspended.frames);
        self.depth = @intCast(suspended.frames.len - 1);
        self.site = suspended.site;
        self.pending = suspended.pending;
        self.effect = suspended.effect;
        self.payload = suspended.payload;
        self.focus();
        self.state = .parked;
    }

    pub fn abandon(self: *Engine) void {
        self.payload = .{ .word = 0, .schema = 0 };
        self.depth = 0;
        self.state = .idle;
    }

    pub fn park(self: *Engine, sites: []const Site, payload: Native) Error!void {
        if (self.state != .idle or sites.len == 0) return error.InvalidState;
        try within(sites.len, self.limits.frames, 0, self.limits.registers);
        var total: u64 = 0;
        for (sites, 0..) |item, index| {
            const op = try self.siteOp(item, index + 1 == sites.len);
            if (index + 1 < sites.len and !self.returnsAs(sites[index + 1].function, op.target))
                return error.InvalidState;
            total += self.image.functions[item.function].slots;
            try within(sites.len, self.limits.frames, total, self.limits.registers);
        }
        try self.prepareScratch();
        try self.reach(sites.len, total);
        var base: u32 = 0;
        var continuation: u32 = 0;
        var caller: u32 = 0;
        for (sites, 0..) |item, index| {
            const op = self.image.terminator(item.block);
            const slots = self.image.functions[item.function].slots;
            self.frames[index] = .{
                .function = item.function,
                .base = base,
                .continuation = continuation,
                .site = caller,
            };
            var spills = self.compiled.spills(item.block).iterator();
            while (spills.next()) |slot| self.registers[base + @as(u32, @intCast(slot))] = 0;
            continuation = op.alternate;
            caller = item.block;
            base += slots;
        }
        self.depth = @intCast(sites.len - 1);
        self.pending = continuation;
        self.site = caller;
        self.effect = self.image.terminator(caller).target;
        self.focus();
        self.payload = payload;
        self.state = .parked;
    }

    fn returnsAs(self: *const Engine, function: u32, callee: u32) bool {
        const functions = self.compiled.program.functions;
        if (function >= functions.len or callee >= functions.len) return false;
        return functions[function].result == functions[callee].result;
    }

    fn siteOp(self: *const Engine, site: Site, top: bool) Error!kci.Op {
        if (site.function >= self.image.functions.len or
            site.block >= self.image.blocks.len) return error.InvalidState;
        if (self.compiled.program.blocks[site.block].function != site.function or
            self.compiled.facts.live[site.block].len == 0)
            return error.InvalidState;
        const op = self.image.terminator(site.block);
        const expected: kci.Code = if (top) .perform else .call;
        if (op.code != expected or op.block != site.block) return error.InvalidState;
        return op;
    }

    pub fn start(self: *Engine, function: u32, arguments: []const Native) Error!void {
        if (self.state != .idle) return error.InvalidState;
        if (function >= self.image.functions.len) return error.InvalidState;
        const callee = self.image.functions[function];
        if (self.compiled.facts.live[callee.entry].len == 0) return error.InvalidState;
        try self.prepareScratch();
        try self.reach(1, callee.slots);
        if (arguments.len != callee.inputs.len) return error.InvalidState;
        const words = self.wordScratch();
        if (arguments.len > words.len) return error.InvalidState;
        for (arguments, 0..) |argument, k| words[k] = self.values.adopt(argument);
        self.frames[0] = .{ .function = function, .base = 0, .continuation = 0, .site = 0 };
        self.depth = 0;
        self.focus();
        const into: Based = .{ .base = 0 };
        self.entering = self.enterFunction(self.image, function, into, words[0..arguments.len]);
        if (seam) self.arriving = true;
        self.state = .ready;
    }

    pub fn run(self: *Engine, fuel: u64) Error!Outcome {
        return self.runWithLimit(fuel, false, {});
    }

    pub fn runHard(self: *Engine, fuel: u64) Error!Outcome {
        return self.runWithLimit(fuel, true, {});
    }

    pub fn runObserved(self: *Engine, fuel: u64, observer: anytype) Error!Outcome {
        return self.runWithLimit(fuel, false, observer);
    }

    fn runWithLimit(self: *Engine, fuel: u64, hard_limit: bool, observer: anytype) Error!Outcome {
        if (self.state != .ready) return error.InvalidState;
        self.hard_limit = hard_limit;
        self.fuel = fuel;
        const outcome = self.launch(observer) catch |err| {
            if (comptime builtin.is_test) if (Test.stopped) |observe| observe(self, err);
            self.state = if (err == error.FuelExhausted) .fuel_cut else .poisoned;
            return err;
        };
        self.state = switch (outcome) {
            .requested => .parked,
            .yielded => .yielded,
            .completed, .failed => .finished,
        };
        return outcome;
    }

    inline fn launch(self: *Engine, observer: anytype) Error!Outcome {
        if (comptime seam) if (self.arriving) {
            self.arriving = false;
            const function = self.frames[0].function;
            const into: Based = .{ .base = 0 };
            if (try self.native(function, into)) |word| {
                _ = self.unwind(word);
                return .{ .completed = self.returned };
            }
        };
        return if (@TypeOf(observer) == void and self.ahead != null)
            self.ahead.?(self)
        else
            self.dispatch(observer);
    }

    pub fn reply(self: *Engine, value: Native) Error!void {
        if (self.state != .parked) return error.InvalidState;
        errdefer self.state = .poisoned;
        const word = self.values.adopt(value);
        self.values.release(self.payload);
        self.payload = .{ .word = 0, .schema = 0 };
        self.entering = self.applyEdge(self.image, self.window(), self.pending, word);
        if (seam) self.arriving = false;
        self.state = .ready;
    }

    pub fn resumeYield(self: *Engine) Error!void {
        if (self.state != .yielded) return error.InvalidState;
        if (seam) self.arriving = false;
        self.state = .ready;
    }

    pub fn window(self: *const Engine) [*]Word {
        return self.registers.ptr + self.base;
    }

    fn focus(self: *Engine) void {
        self.base = self.frames[self.depth].base;
    }

    pub const Window = struct {
        pub inline fn at(_: Window, engine: *const Engine) [*]Word {
            return engine.window();
        }
    };

    pub const Locals = struct {
        words: [*]Word,

        pub inline fn at(self: Locals, _: *const Engine) [*]Word {
            return self.words;
        }
    };

    const Based = struct {
        base: u32,

        inline fn at(self: Based, engine: *const Engine) [*]Word {
            return engine.registers.ptr + self.base;
        }
    };

    pub const Arguments = struct {
        pub inline fn at(_: Arguments, engine: *Engine) [*]Word {
            return engine.wordScratch().ptr;
        }
    };

    inline fn isFixed(comptime Source: type) bool {
        return Source != *const kci.Image;
    }

    inline fn blockOf(s: anytype, id: anytype) kci.Block {
        if (comptime isFixed(@TypeOf(s))) return s.block({}, id);
        return s.blocks[id];
    }

    inline fn edgeOf(s: anytype, id: anytype) kci.Edge {
        if (comptime isFixed(@TypeOf(s))) return s.edge({}, id);
        return s.edges[id];
    }

    inline fn functionOf(s: anytype, id: anytype) kci.Function {
        if (comptime isFixed(@TypeOf(s))) return s.function({}, id);
        return s.functions[id];
    }

    const Enter = struct {
        const Result = Step;

        inline fn go(_: Enter, engine: *Engine, block: u32) Error!u32 {
            return engine.enter(engine.image, block);
        }

        inline fn arrived(_: Enter, engine: *Engine, arrival: Arrival) Error!Step {
            if (comptime !seam) return engine.enter(engine.image, arrival);
            return switch (arrival) {
                .entered => |block| try engine.enter(engine.image, block),
                .returned => |word| if (engine.unwind(word)) |block|
                    try engine.enter(engine.image, block)
                else
                    null,
            };
        }
    };

    pub const Stay = struct {
        pub const Result = Arrival;

        pub inline fn go(_: Stay, _: *Engine, block: u32) Error!u32 {
            return block;
        }

        pub inline fn arrived(_: Stay, _: *Engine, arrival: Arrival) Error!Arrival {
            return arrival;
        }
    };

    const Resume = struct {
        image: *const kci.Image,

        inline fn go(self: Resume, engine: *Engine, continuation: u32, returned: Word) Error!u32 {
            const block = engine.applyEdge(self.image, engine.window(), continuation, returned);
            return engine.enter(engine.image, block);
        }
    };

    pub fn enter(self: *Engine, s: anytype, block: anytype) Error!u32 {
        if (counting) if (self.visits) |visits| {
            visits[block] +%= 1;
        };
        const lowered = blockOf(s, block);
        if ((lowered.guard or self.hard_limit) and lowered.charge > self.fuel) {
            self.ip = lowered.ip;
            self.entering = block;
            return outOfFuel();
        }
        self.fuel -|= lowered.charge;
        self.transitions +%= lowered.charge;
        if (comptime tracing) self.trace = traced(self.trace, block, self.transitions);
        return lowered.ip;
    }

    fn outOfFuel() error{FuelExhausted} {
        return repr.exhaust(.fuel);
    }

    inline fn reach(self: *Engine, frames: u64, words: u64) Error!void {
        if (frames <= self.frames.len and words <= self.registers.len) return;
        try within(frames, self.limits.frames, words, self.limits.registers);
        try self.grow(@intCast(frames), @intCast(words));
    }

    fn grow(self: *Engine, frames: usize, words: usize) Error!void {
        const depth = if (self.state == .idle) 0 else self.depth + 1;
        const used = if (depth == 0) 0 else self.end(self.frames[depth - 1]);
        const stack = try self.replacement(Frame, self.frames, frames, self.limits.frames, depth);
        errdefer if (stack) |next| self.freeFile(Frame, next);
        const file = try self.replacement(Word, self.registers, words, self.limits.registers, used);
        if (stack) |next| {
            self.freeFile(Frame, self.frames);
            self.frames = next;
        }
        if (file) |next| {
            self.freeFile(Word, self.registers);
            self.registers = next;
        }
    }

    fn replacement(
        self: *Engine,
        comptime T: type,
        old: []T,
        required: usize,
        limit: u32,
        used: usize,
    ) Error!?[]T {
        if (required <= old.len) return null;
        const capacity = @min(limit, @max(required, old.len *| 2));
        const bytes = try repr.Heap.extentBytes(T, capacity);
        const raw = self.allocator.rawAlloc(bytes, .of(T), @returnAddress()) orelse
            return error.OutOfMemory;
        const next: [*]T = @ptrCast(@alignCast(raw));
        @memcpy(next[0..used], old[0..used]);
        return next[0..capacity];
    }

    fn freeFile(self: *Engine, comptime T: type, file: []T) void {
        if (file.len == 0) return;
        self.allocator.rawFree(std.mem.sliceAsBytes(file), .of(T), @returnAddress());
    }

    pub inline fn within(
        frames: u64,
        frames_max: usize,
        words: u64,
        words_max: usize,
    ) error{DepthExhausted}!void {
        if (frames > frames_max or words > words_max) return outOfDepth();
    }

    fn outOfDepth() error{DepthExhausted} {
        return repr.exhaust(.depth);
    }

    fn dropList(self: *Engine, registers: [*]Word, drops: []const kci.Drop) void {
        for (drops) |item| self.dropOne(registers, item);
    }

    inline fn release(self: *Engine, s: anytype, registers: [*]Word, drops: kci.Range) void {
        if (comptime isFixed(@TypeOf(s))) {
            inline for (comptime @TypeOf(s).items(kci.Drop, drops)) |item|
                self.dropOne(registers, item);
        } else self.dropList(registers, drops.of(kci.Drop, s.drops));
    }

    inline fn dropOne(self: *Engine, registers: [*]Word, item: kci.Drop) void {
        self.heap.dropCounted(self.catalog, item.schema, registers[item.slot]);
    }

    fn enterFunction(
        self: *Engine,
        s: anytype,
        function: anytype,
        into: anytype,
        arguments: ?[]const Word,
    ) u32 {
        self.entries.observe(function);
        const callee = functionOf(s, function);
        const registers = into.at(self);
        if (comptime isFixed(@TypeOf(s))) {
            const inputs = comptime @TypeOf(s).items(u32, callee.inputs);
            if (arguments) |words| inline for (inputs, 0..) |slot, k| {
                registers[slot] = words[k];
            };
            inline for (comptime @TypeOf(s).items(kci.Drop, callee.input_drops)) |item|
                self.heap.drop(self.catalog, item.schema, registers[inputs[item.slot]]);
            return callee.entry;
        }
        const inputs = callee.inputs.of(u32, s.indices);
        if (arguments) |words| for (inputs, words) |slot, word| {
            registers[slot] = word;
        };
        for (callee.input_drops.of(kci.Drop, s.drops)) |item|
            self.heap.drop(self.catalog, item.schema, registers[inputs[item.slot]]);
        return callee.entry;
    }

    pub const Scrutinee = struct { value: Native, moved: bool };

    fn Transfer(comptime straight: bool) type {
        return struct {
            engine: *Engine,
            registers: [*]Word,
            returned: Word,
            scratch: []Word,
            scrutinee: ?Scrutinee,

            const Self = @This();
            pub const Failure = error{};

            pub inline fn consume(self: *Self) Failure!void {
                const scrutinee = self.scrutinee.?;
                const value = scrutinee.value;
                if (scrutinee.moved) {
                    self.engine.heap.shell(self.engine.catalog, value.schema, value.word);
                } else self.engine.values.release(value);
            }

            pub inline fn read(self: *Self, k: usize, move: kci.Move) Failure!void {
                const word = if (move.source == kci.returned)
                    self.returned
                else
                    self.registers[move.source];
                if (move.dup) repr.dup(word);
                if (straight) {
                    self.registers[move.destination] = word;
                } else self.scratch[k] = word;
            }

            pub inline fn release(self: *Self, schema: u32) Failure!void {
                self.engine.heap.drop(self.engine.catalog, schema, self.returned);
            }

            pub inline fn drop(self: *Self, item: kci.Drop) Failure!void {
                self.engine.dropOne(self.registers, item);
            }

            pub inline fn write(self: *Self, k: usize, move: kci.Move) Failure!void {
                if (!straight) self.registers[move.destination] = self.scratch[k];
            }
        };
    }

    fn applyEdge(
        self: *Engine,
        image: *const kci.Image,
        registers: [*]Word,
        index: u32,
        returned: Word,
    ) u32 {
        return self.transferEdge(image, registers, index, returned, null);
    }

    pub fn transferEdge(
        self: *Engine,
        s: anytype,
        registers: [*]Word,
        index: anytype,
        returned: Word,
        scrutinee: ?Scrutinee,
    ) u32 {
        const edge = edgeOf(s, index);
        if (comptime isFixed(@TypeOf(s))) {
            const moves = comptime @TypeOf(s).items(kci.Move, edge.moves);
            const drops = comptime @TypeOf(s).items(kci.Drop, edge.drops);
            const scratch: []Word = if (edge.straight) &.{} else self.moveWords();
            std.debug.assert(edge.straight or moves.len <= scratch.len);
            var machine: Transfer(edge.straight) = .{
                .engine = self,
                .registers = registers,
                .returned = returned,
                .scratch = scratch,
                .scrutinee = scrutinee,
            };
            return kci.transferFixed(edge, moves, drops, &machine) catch |err| switch (err) {};
        }
        const moves = edge.moves.of(kci.Move, s.moves);
        const scratch = self.moveWords();
        std.debug.assert(moves.len <= scratch.len);
        const drops = edge.drops.of(kci.Drop, s.drops);
        switch (edge.straight) {
            inline else => |straight| {
                var machine: Transfer(straight) = .{
                    .engine = self,
                    .registers = registers,
                    .returned = returned,
                    .scratch = scratch,
                    .scrutinee = scrutinee,
                };
                return kci.transfer(edge, moves, drops, &machine) catch |err| switch (err) {};
            },
        }
    }

    inline fn transferOf(
        self: *Engine,
        s: anytype,
        registers: [*]Word,
        index: anytype,
        returned: Word,
        scrutinee: ?Scrutinee,
    ) u32 {
        if (comptime isFixed(@TypeOf(s))) return @call(.always_inline, transferEdge, .{
            self,
            s,
            registers,
            index,
            returned,
            scrutinee,
        });
        return self.transferEdge(s, registers, index, returned, scrutinee);
    }

    fn native(self: *Engine, function: u32, into: anytype) Error!?Word {
        if (self.declined.len == 0) return null;
        const slot = self.compiled.natives.slot(function) orelse return null;
        if (self.declined[slot]) return null;
        const binding = &self.compiled.natives.bindings[slot];
        const callee = self.image.functions[function];
        const inputs = callee.inputs.of(u32, self.image.indices);
        const registers = into.at(self);
        var words: [natives.inputs_max]Word = undefined;
        for (inputs, words[0..inputs.len]) |slot_id, *word| word.* = registers[slot_id];
        var context: natives.Context = .{
            .heap = self.heap,
            .catalog = self.catalog,
            .inputs = words[0..inputs.len],
            .parameters = binding.parameters,
        };
        const accepted = try natives.attempt(binding, &context, self.fuel) orelse return null;
        self.fuel -|= accepted.charge;
        self.transitions +%= accepted.charge;
        return accepted.word;
    }

    pub fn unwind(self: *Engine, word: Word) ?u32 {
        const function = self.frames[self.depth].function;
        self.returns.observe(function);
        if (self.depth == 0) {
            const schema = self.compiled.program.functions[function].result;
            self.returned = .{ .word = word, .schema = @intCast(schema) };
            return null;
        }
        const continuation = self.frames[self.depth].continuation;
        self.depth -= 1;
        self.focus();
        return self.applyEdge(self.image, self.window(), continuation, word);
    }

    pub fn land(self: *Engine, arrival: Arrival) Landing {
        switch (arrival) {
            .entered => |block| {
                self.entering = block;
                return .callee;
            },
            .returned => |word| {
                self.entering = self.unwind(word) orelse return .finished;
                return .caller;
            },
        }
    }

    fn dispatch(self: *Engine, observer: anytype) Error!Outcome {
        @setEvalBranchQuota(10_000);
        const image = self.image.*;
        const s = &image;
        const code = image.ops;
        var registers = self.window();
        var ip = try self.enter(self.image, self.entering);
        while (true) { // tiger: event-loop
            dispatch: switch (code[ip].handler) {
                .jump => {
                    const next = self.applyEdge(s, registers, code[ip].target, 0);
                    ip = try self.enter(self.image, next);
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .branch => {
                    ip = try self.branch(s, registers, code[ip]);
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .switch_variant => {
                    ip = try self.switchVariant(s, registers, code[ip]);
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .unpack_product => {
                    ip = try self.unpackProduct(s, registers, code[ip]);
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .call => {
                    if (@TypeOf(observer) != void) observer.before(self, ip);
                    ip = try self.call(s, code[ip]);
                    registers = self.window();
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .tail_call => {
                    if (@TypeOf(observer) != void) observer.before(self, ip);
                    const step = try self.tailCall(s, code[ip]);
                    ip = if (comptime seam)
                        step orelse return .{ .completed = self.returned }
                    else
                        step;
                    registers = self.window();
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .return_value => {
                    ip = try self.returnValue(s, registers, code[ip]) orelse
                        return .{ .completed = result(registers, code[ip]) };
                    registers = self.window();
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
                .yield_value => {
                    self.entering = self.applyEdge(s, registers, code[ip].target, 0);
                    return .yielded;
                },
                .perform => return self.perform(s, registers, code[ip]),
                .fail => return self.fail(s, ip, code[ip], registers),
                inline else => |instruction| {
                    if (@TypeOf(observer) != void) observer.before(self, ip);
                    const view: Locals = .{ .words = registers };
                    const width = comptime kci.instructionWidth(instruction);
                    if (try self.execute(s, instruction, ip, view)) |failure|
                        return self.failAt(ip + (width - 1), failure);
                    ip += width;
                    if (threaded_dispatch) continue :dispatch code[ip].handler;
                },
            }
        }
    }

    fn result(registers: [*]Word, op: kci.Op) Native {
        return .{ .word = registers[op.slot], .schema = op.schema };
    }

    pub inline fn failAt(self: *Engine, ip: u32, failure: Native) Outcome {
        self.failed_at = ip;
        return .{ .failed = failure };
    }

    pub inline fn fail(
        self: *Engine,
        s: anytype,
        ip: u32,
        op: anytype,
        registers: [*]Word,
    ) Outcome {
        self.release(s, registers, op.drops);
        return self.failAt(ip, .{ .word = registers[op.slot], .schema = op.schema });
    }

    pub inline fn execute(
        self: *Engine,
        s: anytype,
        comptime instruction: kci.Handler,
        ip: anytype,
        view: anytype,
    ) Error!?Native {
        errdefer self.ip = ip;
        const op = opAt(s, ip);
        if (comptime kci.instructionWidth(instruction) == 2) {
            const counted = instruction == .@"sequence_get.payload_counted";
            const args = .{ self, s, view.at(self), op, opAt(s, ip + 1), counted };
            if (comptime isFixed(@TypeOf(s))) return @call(.always_inline, sequencePayload, args);
            return @call(.auto, sequencePayload, args);
        }
        errdefer self.transitions -%= @as(u64, op.refund) + 1;
        const pair = comptime kci.handler_pairs[@backingInt(instruction)];
        const registers = view.at(self);
        if (comptime pair.class != .generic) {
            const args = .{ self, pair.code, pair.class, s, registers, op };
            const handled = if (comptime isFixed(@TypeOf(s)))
                try @call(.always_inline, special, args)
            else
                try self.special(pair.code, pair.class, s, registers, op);
            if (handled) {
                if (comptime builtin.is_test) {
                    if (Test.hits) |hits| hits[@backingInt(instruction)] += 1;
                }
                return null;
            }
        }
        const opcode = comptime kci.opcode(pair.code);
        if (comptime isFixed(@TypeOf(s)))
            return @call(.always_inline, generic, .{ self, opcode, s, registers, op });
        return self.generic(opcode, s, registers, op);
    }

    fn special(
        self: *Engine,
        comptime code: kci.Code,
        comptime class: kci.Class,
        s: anytype,
        registers: [*]Word,
        op: anytype,
    ) Error!bool {
        comptime std.debug.assert(kci.handles(code, class));
        const operands = listOf(s, kci.Operand, op.operands);
        const word: Word = switch (code) {
            .constant => self.values.literal(@intCast(op.immediate)),
            .enum_tag => ops.enumTag(registers[operands[0].slot]),
            .field => repr.member(
                registers[operands[0].slot],
                @intCast(op.immediate),
                class == .counted,
            ),
            .variant_tag => repr.discriminant(registers[operands[0].slot], comptime kind(class)),
            .variant_payload => payload: {
                const source = registers[operands[0].slot];
                const tag = repr.discriminant(source, comptime kind(class));
                if (!ops.selects(op.immediate, tag)) return false;
                break :payload repr.carried(source, comptime kind(class), class == .counted);
            },
            .product => if (class == .plain) repr.empty else try self.product(registers, operands),
            .variant => if (class == .tag) repr.tagged(op.immediate) else variant: {
                const operand = operands[0];
                const payload = registers[operand.slot];
                const cell = try self.heap.sum(@intCast(op.immediate), payload);
                if (operand.dup) repr.dup(payload);
                break :variant cell;
            },
            .sequence_set => self.updateSequence(registers, operands, class == .counted) orelse
                return false,
            .sequence_pop => try self.popFront(registers[operands[0].slot], operands[0].schema),
            .integer_convert => try convertInteger(class, registers[operands[0].slot]) orelse
                return false,
            .sequence_length => repr.length(registers[operands[0].slot]),
            .sequence_get => try self.sequenceGet(
                registers[operands[0].slot],
                registers[operands[1].slot],
                class == .counted,
            ),
            else => switch (ops.scalarBinary(
                kci.opcode(code),
                comptime kci.scalarTag(class).?,
                registers[operands[0].slot],
                registers[operands[1].slot],
            )) {
                .fault => return false,
                .value => |bits| bits,
            },
        };
        self.settle(s, registers, op, word);
        return true;
    }

    fn product(self: *Engine, registers: [*]const Word, operands: []const kci.Operand) Error!Word {
        const cell = try self.heap.uninitializedProduct(operands.len);
        for (repr.fields(cell)[0..operands.len], operands) |*field, operand| {
            const word = registers[operand.slot];
            if (operand.dup) repr.dup(word);
            field.* = word;
        }
        return cell;
    }

    fn updateSequence(
        self: *Engine,
        registers: [*]Word,
        operands: []const kci.Operand,
        comptime counted: bool,
    ) ?Word {
        const sequence = registers[operands[0].slot];
        const index = registers[operands[1].slot];
        if (index >= repr.length(sequence)) return null;
        const item = operands[2];
        return self.values.replaceUnique(sequence, operands[0].owned, @intCast(index), .{
            .word = registers[item.slot],
            .schema = item.schema,
            .owned = item.owned,
        }, self.catalog.layouts[operands[0].schema].element, counted);
    }

    fn popFront(self: *Engine, source: Word, schema: u32) Error!Word {
        const length = repr.length(source);
        if (length == 0) {
            const option = try self.heap.sum(0, repr.empty);
            self.heap.dropCounted(self.catalog, schema, source);
            return option;
        }
        const items: repr.Items = .{
            .word = source,
            .schema = schema,
            .element = self.catalog.layouts[schema].element,
            .count = length,
            .owned = true,
        };
        const pair = try self.heap.uninitializedProduct(2);
        errdefer self.heap.release(pair, 3);
        const option = try self.heap.sum(1, pair);
        errdefer self.heap.release(option, 2);
        const split = try self.values.popParts(schema, items, false);
        repr.fields(pair)[0] = split.item.?.word;
        repr.fields(pair)[1] = split.rest.word;
        return option;
    }

    fn convertInteger(comptime class: kci.Class, word: Word) Error!?Word {
        const pair = comptime kci.conversion(class).?;
        const value = try data.scalar.integer(pair.source, ops.bitsOf(word));
        const encoded = data.scalar.fromInteger(pair.target, value);
        if (comptime pair.fallible) return ops.index(encoded orelse return null);
        return ops.index(encoded.?);
    }

    fn sequenceGet(self: *Engine, sequence: Word, at: u64, comptime counted: bool) Error!Word {
        if (at >= repr.length(sequence)) return self.heap.sum(0, repr.empty);
        const payload = repr.borrowedElement(sequence, at);
        const cell = try self.heap.sum(1, payload);
        if (counted) repr.dup(payload);
        return cell;
    }

    inline fn opAt(s: anytype, ip: anytype) *const kci.Op {
        if (comptime isFixed(@TypeOf(s))) return s.op(ip);
        return &s.ops[ip];
    }

    fn sequencePayload(
        self: *Engine,
        s: anytype,
        registers: [*]Word,
        get: *const kci.Op,
        payload: *const kci.Op,
        comptime counted: bool,
    ) Error!?Native {
        const operands = listOf(s, kci.Operand, get.operands);
        const sequence = registers[operands[0].slot];
        const at = registers[operands[1].slot];
        if (at >= repr.length(sequence)) {
            errdefer self.transitions -%= @as(u64, get.refund) + 1;
            const failure = try self.instructionFailure(s, payload, .invalid_variant);
            self.release(s, registers, get.drops);
            return failure;
        }
        const word = repr.borrowedElement(sequence, at);
        if (counted) repr.dup(word);
        self.release(s, registers, get.drops);
        self.writeResult(registers, payload, word);
        return null;
    }

    fn kind(comptime class: kci.Class) repr.Kind {
        return if (class == .tag) .tag else .sum;
    }

    pub fn inputScratch(self: *Engine) Error![]Native {
        try self.prepareScratch();
        return self.operand_scratch.get(self.image.operands_max);
    }

    fn marshal(self: *Engine, registers: [*]Word, operands: []const kci.Operand) []const Native {
        const values = self.operand_scratch.get(self.image.operands_max);
        for (operands, 0..) |operand, k| values[k] = .{
            .word = registers[operand.slot],
            .schema = operand.schema,
            .owned = operand.owned,
        };
        return values[0..operands.len];
    }

    inline fn aheadValues(self: *Engine) *repr.AheadRepr {
        return @ptrCast(&self.values);
    }

    inline fn marshalFixed(
        self: *Engine,
        registers: [*]Word,
        comptime operands: []const kci.Operand,
    ) *const [operands.len]Native {
        const values = self.operand_scratch.get(self.image.operands_max);
        inline for (operands, 0..) |operand, k| values[k] = .{
            .word = registers[operand.slot],
            .schema = operand.schema,
            .owned = operand.owned,
        };
        return values[0..operands.len];
    }

    inline fn settle(self: *Engine, s: anytype, registers: [*]Word, op: anytype, word: Word) void {
        self.release(s, registers, op.drops);
        self.writeResult(registers, op, word);
    }

    inline fn writeResult(self: *Engine, registers: [*]Word, op: anytype, word: Word) void {
        if (op.dead) {
            self.heap.drop(self.catalog, op.schema, word);
        } else registers[op.slot] = word;
    }

    fn generic(
        self: *Engine,
        comptime opcode: p.Opcode,
        s: anytype,
        registers: [*]Word,
        op: anytype,
    ) Error!?Native {
        const operands = listOf(s, kci.Operand, op.operands);
        const positions: []const p.Id = if (operands.len <= kci.operands_max)
            &lower.positions
        else blk: {
            const wide = self.wordScratch()[0..operands.len];
            for (wide, 0..) |*position, index| position.* = index;
            break :blk wide;
        };
        const instruction: ir.Instruction = .{
            .destination = 0,
            .opcode = opcode,
            .operands = positions[0..operands.len],
            .immediate = op.immediate,
        };
        const outcome = if (comptime isFixed(@TypeOf(s))) try ops.operate(
            opcode,
            self.aheadValues(),
            instruction,
            op.schema,
            self.marshalFixed(registers, operands),
        ) else try ops.operate(
            opcode,
            &self.values,
            instruction,
            op.schema,
            self.marshal(registers, operands),
        );
        switch (outcome) {
            .fault => |fault| return try self.instructionFailure(s, op, fault),
            .value => |value| {
                self.settle(s, registers, op, self.values.adopt(value));
                return null;
            },
        }
    }

    fn instructionFailure(self: *Engine, s: anytype, op: anytype, fault: p.Fault) Error!Native {
        const image = if (comptime isFixed(@TypeOf(s))) self.image else s;
        const source = image.sources[op.instruction].*;
        const id = ops.failure(source, fault) orelse return error.InvalidProgram;
        const failure = try self.values.constant(id);
        self.transitions -%= op.refund;
        return failure;
    }

    pub inline fn truth(self: *Engine, op: anytype, registers: [*]Word) bool {
        const condition = self.values.bits(.{ .word = registers[op.slot], .schema = op.schema });
        return ops.truth(condition);
    }

    fn branch(
        self: *Engine,
        s: *const kci.Image,
        registers: [*]Word,
        op: kci.Op,
    ) Error!u32 {
        const edge = if (self.truth(op, registers)) op.target else op.alternate;
        return self.enter(self.image, self.applyEdge(s, registers, edge, 0));
    }

    pub inline fn variantTag(
        self: *Engine,
        s: anytype,
        op: anytype,
        registers: [*]Word,
    ) Error!p.Id {
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        if (comptime !isFixed(@TypeOf(s))) return self.values.variantTag(value);
        return switch (comptime @TypeOf(s).kind(op.schema)) {
            .tag, .sum => |form| @intCast(repr.discriminant(value.word, form)),
            else => error.InvalidState,
        };
    }

    pub fn variantCase(
        self: *Engine,
        s: anytype,
        op: anytype,
        tag: anytype,
        registers: [*]Word,
        then: anytype,
    ) Error!u32 {
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        const cases = listOf(s, u32, op.list);
        if (tag >= cases.len) return error.InvalidState;
        const edge = cases[@intCast(tag)];
        const form = self.kindOf(s, op.schema);
        if (form != .sum) return then.go(
            self,
            self.transferOf(s, registers, edge, repr.carried(value.word, form, false), null),
        );
        const child = self.childOf(s, op.schema, tag);
        const moved = edgeOf(s, edge).consume and repr.unique(value.word);
        const payload = repr.carried(value.word, form, !moved and self.countedOf(s, child));
        const scrutinee: Scrutinee = .{ .value = value, .moved = moved };
        return then.go(self, self.transferOf(s, registers, edge, payload, scrutinee));
    }

    fn switchVariant(
        self: *Engine,
        s: *const kci.Image,
        registers: [*]Word,
        op: kci.Op,
    ) Error!u32 {
        const tag = try self.variantTag(s, op, registers);
        return self.variantCase(s, op, tag, registers, Enter{});
    }

    inline fn listOf(
        s: anytype,
        comptime T: type,
        range: kci.Range,
    ) []const T {
        if (comptime isFixed(@TypeOf(s))) return comptime @TypeOf(s).items(T, range);
        return range.of(T, @field(s, tables.field(T)));
    }

    inline fn kindOf(self: *const Engine, s: anytype, schema: p.Id) repr.Kind {
        if (comptime isFixed(@TypeOf(s))) return comptime @TypeOf(s).kind(schema);
        return self.catalog.kind(schema);
    }

    inline fn countedOf(self: *const Engine, s: anytype, schema: p.Id) bool {
        if (comptime isFixed(@TypeOf(s))) return comptime @TypeOf(s).counted(schema);
        return self.catalog.counted(schema);
    }

    inline fn childOf(self: *const Engine, s: anytype, schema: u32, index: anytype) p.Id {
        if (comptime isFixed(@TypeOf(s))) return comptime @TypeOf(s).child(schema, index);
        return self.catalog.layouts[schema].children[@intCast(index)];
    }

    inline fn childrenOf(self: *const Engine, s: anytype, schema: u32) []const p.Id {
        if (comptime isFixed(@TypeOf(s))) return comptime @TypeOf(s).children(schema);
        return self.catalog.layouts[schema].children;
    }

    pub fn unpack(
        self: *Engine,
        s: anytype,
        op: anytype,
        registers: [*]Word,
        then: anytype,
    ) Error!u32 {
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        const destinations = listOf(s, u32, op.list);
        if (self.kindOf(s, op.schema) != .product)
            return then.go(self, self.transferOf(s, registers, op.target, 0, null));
        const children = self.childrenOf(s, op.schema);
        const moved = edgeOf(s, op.target).consume and repr.unique(value.word);
        if (comptime isFixed(@TypeOf(s))) {
            inline for (destinations, children, 0..) |destination, child, k|
                registers[destination] = repr.member(
                    value.word,
                    k,
                    !moved and comptime @TypeOf(s).counted(child),
                );
        } else for (destinations, children, 0..) |destination, child, k| registers[destination] =
            repr.member(value.word, k, !moved and self.catalog.counted(child));
        const scrutinee: Scrutinee = .{ .value = value, .moved = moved };
        return then.go(self, self.transferOf(s, registers, op.target, 0, scrutinee));
    }

    fn unpackProduct(
        self: *Engine,
        s: *const kci.Image,
        registers: [*]Word,
        op: kci.Op,
    ) Error!u32 {
        return self.unpack(s, op, registers, Enter{});
    }

    inline fn gather(
        self: *Engine,
        s: anytype,
        op: anytype,
        view: anytype,
        into: [*]Word,
        places: ?[]const u32,
    ) void {
        const registers = view.at(self);
        if (comptime isFixed(@TypeOf(s))) {
            inline for (comptime @TypeOf(s).items(kci.Operand, op.operands), 0..) |operand, k| {
                into[if (places) |map| map[k] else k] = self.values.adopt(.{
                    .word = registers[operand.slot],
                    .schema = operand.schema,
                    .owned = operand.owned,
                });
            }
            return;
        }
        for (op.operands.of(kci.Operand, s.operands), 0..) |operand, k| {
            into[if (places) |map| map[k] else k] = self.values.adopt(.{
                .word = registers[operand.slot],
                .schema = operand.schema,
                .owned = operand.owned,
            });
        }
    }

    inline fn arrive(
        self: *Engine,
        s: anytype,
        function: anytype,
        into: anytype,
        arguments: ?[]const Word,
        comptime always: bool,
    ) Error!Arrival {
        const arrival = .{ self, s, function, into, arguments };
        const inlined = comptime isFixed(@TypeOf(s)) or always;
        const entry = if (inlined)
            @call(.always_inline, enterFunction, arrival)
        else
            self.enterFunction(s, function, into, arguments);
        if (comptime !seam) return entry;
        const word = try self.native(function, into) orelse return .{ .entered = entry };
        return .{ .returned = word };
    }

    pub fn invoke(
        self: *Engine,
        s: anytype,
        op: anytype,
        view: anytype,
        then: anytype,
    ) Error!@TypeOf(then).Result {
        const frame = self.frames[self.depth];
        const base = self.end(frame);
        const callee = functionOf(s, op.target);
        if (op.guard) {
            errdefer {
                self.ip = blockOf(s, op.block).terminator();
                self.transitions -%= 1;
            }
            try self.reach(@as(u64, self.depth) + 2, @as(u64, base) + callee.slots);
        }
        const inputs = listOf(s, u32, callee.inputs);
        self.gather(s, op, view, self.registers.ptr + base, inputs);
        self.release(s, view.at(self), op.drops);
        self.depth += 1;
        self.frames[self.depth] = .{
            .function = op.target,
            .base = base,
            .continuation = op.alternate,
            .site = op.block,
        };
        self.focus();
        const into: Based = .{ .base = base };
        return then.arrived(self, try self.arrive(s, op.target, into, null, true));
    }

    fn call(
        self: *Engine,
        s: *const kci.Image,
        op: kci.Op,
    ) Error!u32 {
        const step = try self.invoke(s, op, Window{}, Enter{});
        return if (comptime seam) step.? else step;
    }

    pub fn replace(
        self: *Engine,
        s: anytype,
        op: anytype,
        view: anytype,
        into: anytype,
        buffer: anytype,
        then: anytype,
    ) Error!@TypeOf(then).Result {
        const base = self.frames[self.depth].base;
        const callee = functionOf(s, op.target);
        if (op.guard) {
            errdefer {
                self.ip = blockOf(s, op.block).terminator();
                self.transitions -%= 1;
            }
            try self.reach(@as(u64, self.depth) + 1, @as(u64, base) + callee.slots);
        }
        const arguments = buffer.at(self)[0..op.operands.len];
        self.gather(s, op, view, arguments.ptr, null);
        self.release(s, view.at(self), op.drops);
        self.frames[self.depth].function = op.target;
        const target = if (@TypeOf(into) == Window) Based{ .base = base } else into;
        return then.arrived(self, try self.arrive(s, op.target, target, arguments, false));
    }

    fn tailCall(
        self: *Engine,
        s: *const kci.Image,
        op: kci.Op,
    ) Error!Step {
        return self.replace(s, op, Window{}, Window{}, Arguments{}, Enter{});
    }

    pub fn finish(
        self: *Engine,
        s: anytype,
        op: anytype,
        registers: [*]Word,
        then: anytype,
    ) Error!?u32 {
        self.returns.observe(self.frames[self.depth].function);
        self.release(s, registers, op.drops);
        if (self.depth == 0) return null;
        const returned = registers[op.slot];
        const continuation = self.frames[self.depth].continuation;
        self.depth -= 1;
        self.focus();
        return try then.go(self, continuation, returned);
    }

    fn returnValue(
        self: *Engine,
        s: *const kci.Image,
        registers: [*]Word,
        op: kci.Op,
    ) Error!?u32 {
        return self.finish(s, op, registers, Resume{ .image = s });
    }

    pub inline fn request(self: *Engine, s: anytype, op: anytype, registers: [*]Word) Outcome {
        const payload: Native = .{ .word = registers[op.slot], .schema = op.schema };
        if (self.countedOf(s, op.schema)) repr.dup(payload.word);
        self.payload = payload;
        self.release(s, registers, op.drops);
        self.pending = op.alternate;
        self.site = op.block;
        self.effect = op.target;
        return .{ .requested = .{
            .effect = op.target,
            .payload = .{ .word = payload.word, .schema = payload.schema, .owned = false },
        } };
    }

    fn perform(
        self: *Engine,
        s: *const kci.Image,
        registers: [*]Word,
        op: kci.Op,
    ) Error!Outcome {
        return self.request(s, op, registers);
    }
};
