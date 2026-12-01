// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const ops = @import("../base/ops.zig");
const kci = @import("kci.zig");
const repr = @import("repr.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const Word = repr.Word;
const Native = repr.Native;

pub const Error = repr.Error || error{ InvalidProgram, FuelExhausted, DepthExhausted };

pub const tracing = @import("ahead_registry").trace;

pub fn traced(trace: u64, block: u64, transitions: u64) u64 {
    const step = [2]u64{ block, transitions };
    return std.hash.Wyhash.hash(trace, std.mem.asBytes(&step));
}

pub const Cause = repr.Cause;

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
};

pub const Frame = struct { function: u32, base: u32, continuation: u32, site: u32 };

pub const Site = struct { function: u32, block: u32 };

pub const Registers = struct {
    engine: *const Engine,
    base: u32,

    pub fn get(self: Registers, slot: usize) Word {
        return self.engine.registers[self.base + slot];
    }
};

const State = enum { idle, ready, parked, yielded, finished, poisoned };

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
    trace: u64 = 0,
    entries: Counter = .{},
    returns: Counter = .{},
    fuel: u64 = 0,
    hard_limit: bool = false,
    state: State = .idle,
    ahead: ?Ahead = null,
    scratch_ready: bool = false,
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
                compiled.image.moves_max <= lower.moves_max,
        };
    }

    pub fn prepareScratch(self: *Engine) Error!void {
        if (self.scratch_ready) return;
        const width = self.image.operands_max;
        var operands = try Scratch(Native, kci.operands_max).init(self.allocator, width);
        errdefer operands.deinit(self.allocator, width);
        var words = try Scratch(Word, kci.operands_max).init(self.allocator, width);
        errdefer words.deinit(self.allocator, width);
        self.move_scratch = try .init(self.allocator, self.image.moves_max);
        self.operand_scratch = operands;
        self.word_scratch = words;
        self.scratch_ready = true;
    }

    pub fn deinit(self: *Engine) void {
        if (self.scratch_ready) {
            const width = self.image.operands_max;
            self.operand_scratch.deinit(self.allocator, width);
            self.word_scratch.deinit(self.allocator, width);
            self.move_scratch.deinit(self.allocator, self.image.moves_max);
        }
        self.freeFile(Frame, self.frames);
        self.freeFile(Word, self.registers);
        self.* = undefined;
    }

    fn moveWords(self: *Engine) []Word {
        return self.move_scratch.get(self.image.moves_max);
    }

    pub fn wordScratch(self: *Engine) []Word {
        return self.word_scratch.get(self.image.operands_max);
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
        for (0..self.depth + 1) |index| {
            const function = self.frames[index].function;
            const layout = self.compiled.program.functions[function].layout.slots;
            const registers = self.registersOf(index);
            var spills = self.spillsAt(index).iterator();
            while (spills.next()) |slot| {
                const at: usize = @intCast(slot);
                self.heap.drop(self.catalog, @intCast(layout[at]), registers.get(at));
            }
        }
        self.values.release(self.payload);
        self.payload = .{ .word = 0, .schema = 0 };
        self.depth = 0;
        self.state = .idle;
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
        const registers = self.registers.ptr;
        self.entering = self.arriveImage(function, registers, words[0..arguments.len]);
        self.state = .ready;
    }

    pub fn run(self: *Engine, fuel: u64) Error!Outcome {
        return self.runWithLimit(fuel, false);
    }

    pub fn runHard(self: *Engine, fuel: u64) Error!Outcome {
        return self.runWithLimit(fuel, true);
    }

    fn runWithLimit(self: *Engine, fuel: u64, hard_limit: bool) Error!Outcome {
        if (self.state != .ready) return error.InvalidState;
        self.hard_limit = hard_limit;
        self.fuel = fuel;
        errdefer self.state = .poisoned;
        const outcome = if (self.ahead) |ahead| try ahead(self) else try self.dispatch();
        self.state = switch (outcome) {
            .requested => .parked,
            .yielded => .yielded,
            .completed, .failed => .finished,
        };
        return outcome;
    }

    pub fn reply(self: *Engine, value: Native) Error!void {
        if (self.state != .parked) return error.InvalidState;
        errdefer self.state = .poisoned;
        const word = self.values.adopt(value);
        self.values.release(self.payload);
        self.payload = .{ .word = 0, .schema = 0 };
        self.entering = self.applyEdge(self.window(), self.pending, word);
        self.state = .ready;
    }

    pub fn resumeYield(self: *Engine) Error!void {
        if (self.state != .yielded) return error.InvalidState;
        self.state = .ready;
    }

    pub fn window(self: *const Engine) [*]Word {
        return self.registers.ptr + self.base;
    }

    pub fn focus(self: *Engine) void {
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

    fn source(self: *const Engine) tables.Image {
        return .{ .image = self.image, .catalog = self.catalog };
    }

    pub inline fn charge(self: *Engine, s: anytype, block: anytype) Error!u32 {
        const lowered = s.block(block);
        if ((lowered.guard or self.hard_limit) and lowered.charge > self.fuel) {
            self.entering = block;
            return outOfFuel();
        }
        self.fuel -|= lowered.charge;
        self.transitions +%= lowered.charge;
        if (comptime tracing) self.trace = traced(self.trace, block, self.transitions);
        return lowered.ip;
    }

    fn enter(self: *Engine, block: u32) Error!u32 {
        return self.charge(self.source(), block);
    }

    pub fn outOfFuel() error{FuelExhausted} {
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

    pub inline fn dropList(self: *Engine, s: anytype, registers: [*]Word, drops: kci.Range) void {
        if (comptime !@TypeOf(s).fixed) return self.dropRange(registers, drops);
        s.each(s.list(kci.Drop, drops), Dropping{ .engine = self, .registers = registers }, {});
    }

    fn dropRange(self: *Engine, registers: [*]Word, drops: kci.Range) void {
        for (drops.of(kci.Drop, self.image.drops)) |item| self.dropOne(registers, item);
    }

    inline fn dropOne(self: *Engine, registers: [*]Word, item: kci.Drop) void {
        self.heap.dropCounted(self.catalog, item.schema, registers[item.slot]);
    }

    const Dropping = struct {
        engine: *Engine,
        registers: [*]Word,

        pub inline fn visit(self: Dropping, _: usize, item: kci.Drop, _: void) void {
            self.engine.dropOne(self.registers, item);
        }
    };

    fn arriveImage(self: *Engine, function: u32, registers: [*]Word, arguments: ?[]const Word) u32 {
        return self.arrive(self.source(), function, registers, arguments);
    }

    pub inline fn arrive(
        self: *Engine,
        s: anytype,
        function: anytype,
        registers: [*]Word,
        arguments: ?[]const Word,
    ) u32 {
        self.entries.observe(function);
        const callee = s.function(function);
        const inputs = s.list(u32, callee.inputs);
        if (arguments) |words| {
            s.each(inputs, Placing{ .registers = registers, .words = words }, {});
        }
        const releasing: Releasing = .{ .engine = self, .registers = registers };
        s.each(s.list(kci.Drop, callee.input_drops), releasing, inputs);
        return callee.entry;
    }

    const Placing = struct {
        registers: [*]Word,
        words: []const Word,

        pub inline fn visit(self: Placing, k: usize, slot: u32, _: void) void {
            self.registers[slot] = self.words[k];
        }
    };

    const Releasing = struct {
        engine: *Engine,
        registers: [*]Word,

        pub inline fn visit(self: Releasing, _: usize, item: kci.Drop, inputs: anytype) void {
            const word = self.registers[inputs[item.slot]];
            self.engine.heap.drop(self.engine.catalog, item.schema, word);
        }
    };

    pub const Scrutinee = struct { value: Native, moved: bool };

    fn Transfer(comptime straight: bool) type {
        return struct {
            engine: *Engine,
            registers: [*]Word,
            returned: Word,
            scratch: []Word,
            scrutinee: ?Scrutinee,

            const Self = @This();

            pub inline fn consume(self: *Self) void {
                const scrutinee = self.scrutinee.?;
                const value = scrutinee.value;
                if (scrutinee.moved) {
                    self.engine.heap.shell(self.engine.catalog, value.schema, value.word);
                } else self.engine.values.release(value);
            }

            pub inline fn read(self: *Self, k: usize, move: kci.Move) void {
                const word = if (move.source == kci.returned)
                    self.returned
                else
                    self.registers[move.source];
                if (move.dup) repr.dup(word);
                if (straight) {
                    self.registers[move.destination] = word;
                } else self.scratch[k] = word;
            }

            pub inline fn release(self: *Self, schema: u32) void {
                self.engine.heap.drop(self.engine.catalog, schema, self.returned);
            }

            pub inline fn drop(self: *Self, item: kci.Drop) void {
                self.engine.dropOne(self.registers, item);
            }

            pub inline fn write(self: *Self, k: usize, move: kci.Move) void {
                if (!straight) self.registers[move.destination] = self.scratch[k];
            }
        };
    }

    pub inline fn transfer(
        self: *Engine,
        s: anytype,
        registers: [*]Word,
        index: anytype,
        returned: Word,
        scrutinee: ?Scrutinee,
    ) u32 {
        if (comptime !@TypeOf(s).fixed)
            return self.transferEdge(registers, index, returned, scrutinee);
        return self.traverse(s, registers, index, returned, scrutinee);
    }

    inline fn traverse(
        self: *Engine,
        s: anytype,
        registers: [*]Word,
        index: anytype,
        returned: Word,
        scrutinee: ?Scrutinee,
    ) u32 {
        const edge = s.edge(index);
        const moves = s.list(kci.Move, edge.moves);
        const scratch: []Word = if (comptime @TypeOf(s).fixed and edge.straight)
            &.{}
        else
            self.moveWords();
        const unused = comptime @TypeOf(s).fixed and edge.straight;
        std.debug.assert(unused or moves.len <= scratch.len);
        const drops = s.list(kci.Drop, edge.drops);
        switch (edge.straight) {
            inline else => |straight| {
                var machine: Transfer(straight) = .{
                    .engine = self,
                    .registers = registers,
                    .returned = returned,
                    .scratch = scratch,
                    .scrutinee = scrutinee,
                };
                const fixed = comptime @TypeOf(s).fixed;
                if (fixed) return kci.transferFixed(s, edge, moves, drops, &machine);
                return kci.transfer(s, edge, moves, drops, &machine);
            },
        }
    }

    fn applyEdge(self: *Engine, registers: [*]Word, index: u32, returned: Word) u32 {
        return self.transferEdge(registers, index, returned, null);
    }

    fn transferEdge(
        self: *Engine,
        registers: [*]Word,
        index: u32,
        returned: Word,
        scrutinee: ?Scrutinee,
    ) u32 {
        return self.traverse(self.source(), registers, index, returned, scrutinee);
    }

    pub fn resumeEdge(self: *Engine, registers: [*]Word, index: u32, returned: Word) u32 {
        return self.applyEdge(registers, index, returned);
    }

    fn dispatch(self: *Engine) Error!Outcome {
        const code = self.image.ops;
        var ip = try self.enter(self.entering);
        dispatch: switch (code[ip].code) {
            .jump => {
                ip = try self.enter(self.applyEdge(self.window(), code[ip].target, 0));
                continue :dispatch code[ip].code;
            },
            .branch => {
                ip = try self.branch(code[ip]);
                continue :dispatch code[ip].code;
            },
            .switch_variant => {
                ip = try self.switchVariant(code[ip]);
                continue :dispatch code[ip].code;
            },
            .unpack_product => {
                ip = try self.unpackProduct(code[ip]);
                continue :dispatch code[ip].code;
            },
            .call => {
                ip = try self.call(code[ip]);
                continue :dispatch code[ip].code;
            },
            .tail_call => {
                ip = try self.tailCall(code[ip]);
                continue :dispatch code[ip].code;
            },
            .return_value => {
                ip = try self.returnValue(code[ip]) orelse
                    return .{ .completed = self.result(code[ip]) };
                continue :dispatch code[ip].code;
            },
            .yield_value => {
                self.entering = self.applyEdge(self.window(), code[ip].target, 0);
                return .yielded;
            },
            .perform => return self.perform(code[ip]),
            .fail => return self.failing(self.source(), ip, code[ip], self.window()),
            inline else => |instruction| {
                const op = &code[ip];
                const outcome = try self.evaluate(self.source(), instruction, op, Window{});
                if (outcome) |failure| return self.failAt(ip, failure);
                ip += 1;
                continue :dispatch code[ip].code;
            },
        }
    }

    fn result(self: *const Engine, op: kci.Op) Native {
        return .{ .word = self.window()[op.slot], .schema = op.schema };
    }

    pub fn evaluate(
        self: *Engine,
        s: anytype,
        comptime code: kci.Code,
        handle: anytype,
        view: anytype,
    ) Error!?Native {
        const op = s.op(handle);
        errdefer self.transitions -%= @as(u64, op.refund) + 1;
        const fixed = comptime @TypeOf(s).fixed;
        switch (op.class) {
            inline else => |class| {
                const arguments = .{ self, s, code, class, handle, view };
                const handled = if (fixed)
                    try @call(.always_inline, Engine.special, arguments)
                else
                    try self.special(s, code, class, handle, view);
                if (handled) return null;
            },
        }
        const opcode = comptime kci.opcode(code);
        if (fixed) return @call(.always_inline, Engine.generic, .{ self, s, opcode, handle, view });
        return self.generic(s, opcode, handle, view);
    }

    fn special(
        self: *Engine,
        s: anytype,
        comptime code: kci.Code,
        comptime class: kci.Class,
        handle: anytype,
        view: anytype,
    ) Error!bool {
        if (comptime !handles(code, class)) return false;
        const op = s.op(handle);
        const registers = view.at(self);
        const operands = s.list(kci.Operand, op.operands);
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
                const source_word = registers[operands[0].slot];
                const tag = repr.discriminant(source_word, comptime kind(class));
                if (!ops.selects(op.immediate, tag)) return false;
                break :payload repr.carried(source_word, comptime kind(class), class == .counted);
            },
            .product => if (class == .plain) repr.empty else try self.values.product(
                self.marshal(s, registers, operands),
            ),
            .variant => if (class == .tag) repr.tagged(op.immediate) else try self.values.sum(
                @intCast(op.immediate),
                self.marshal(s, registers, operands)[0],
            ),
            else => switch (ops.scalarBinary(
                kci.opcode(code),
                comptime scalarTag(class).?,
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

    fn handles(comptime code: kci.Code, comptime class: kci.Class) bool {
        return switch (code) {
            .constant => class == .plain,
            .enum_tag => class == .enumeration,
            .field => class == .plain or class == .counted,
            .variant_tag => class == .tag or class == .counted,
            .variant_payload => class == .tag or class == .plain or class == .counted,
            .product => class == .plain or class == .counted,
            .variant => class == .tag or class == .counted,
            else => if (comptime !ops.checked(code)) false else if (scalarTag(class)) |tag|
                ops.acceptsBinary(kci.opcode(code), @unionInit(p.Schema, @tagName(tag), {}))
            else
                false,
        };
    }

    fn scalarTag(comptime class: kci.Class) ?p.SchemaTag {
        return switch (class) {
            .u8, .u16, .u32, .u64, .i8, .i16, .i32, .i64, .boolean => @field(
                p.SchemaTag,
                @tagName(class),
            ),
            else => null,
        };
    }

    fn kind(comptime class: kci.Class) repr.Kind {
        return if (class == .tag) .tag else .sum;
    }

    pub fn inputScratch(self: *Engine) Error![]Native {
        try self.prepareScratch();
        return self.operand_scratch.get(self.image.operands_max);
    }

    inline fn marshal(
        self: *Engine,
        s: anytype,
        registers: [*]Word,
        operands: anytype,
    ) []const Native {
        if (comptime !@TypeOf(s).fixed) return self.marshalRange(registers, operands);
        const values = self.operand_scratch.get(self.image.operands_max);
        s.each(operands, Marshalling{ .values = values, .registers = registers }, {});
        return values[0..operands.len];
    }

    fn marshalRange(
        self: *Engine,
        registers: [*]Word,
        operands: []const kci.Operand,
    ) []const Native {
        const values = self.operand_scratch.get(self.image.operands_max);
        for (operands, 0..) |operand, k| values[k] = .{
            .word = registers[operand.slot],
            .schema = operand.schema,
            .owned = operand.owned,
        };
        return values[0..operands.len];
    }

    const Marshalling = struct {
        values: []Native,
        registers: [*]Word,

        pub inline fn visit(self: Marshalling, k: usize, operand: kci.Operand, _: void) void {
            self.values[k] = .{
                .word = self.registers[operand.slot],
                .schema = operand.schema,
                .owned = operand.owned,
            };
        }
    };

    inline fn settle(self: *Engine, s: anytype, registers: [*]Word, op: anytype, word: Word) void {
        self.dropList(s, registers, op.drops);
        if (op.dead) {
            self.heap.drop(self.catalog, op.schema, word);
        } else registers[op.slot] = word;
    }

    fn generic(
        self: *Engine,
        s: anytype,
        comptime opcode: p.Opcode,
        handle: anytype,
        view: anytype,
    ) Error!?Native {
        const op = s.op(handle);
        const registers = view.at(self);
        const operands = s.list(kci.Operand, op.operands);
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
        const outcome = try ops.operate(
            opcode,
            &self.values,
            instruction,
            op.schema,
            self.marshal(s, registers, operands),
        );
        switch (outcome) {
            .fault => |fault| {
                const origin = self.image.sources[op.instruction].*;
                const id = ops.failure(origin, fault) orelse return error.InvalidProgram;
                const failure = try self.values.constant(id);
                self.transitions -%= op.refund;
                return failure;
            },
            .value => |value| {
                self.settle(s, registers, op, self.values.adopt(value));
                return null;
            },
        }
    }

    pub inline fn truth(self: *Engine, op: anytype, registers: [*]Word) bool {
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        return ops.truth(self.values.bits(value));
    }

    fn branch(self: *Engine, op: kci.Op) Error!u32 {
        const registers = self.window();
        const edge = if (self.truth(op, registers)) op.target else op.alternate;
        return self.enter(self.applyEdge(registers, edge, 0));
    }

    pub inline fn variantCase(
        self: *Engine,
        s: anytype,
        op: anytype,
        registers: [*]Word,
    ) Error!u64 {
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        const tag: u64 = if (comptime @TypeOf(s).fixed) switch (s.kind(op.schema)) {
            .tag, .sum => |form| repr.discriminant(value.word, form),
            else => return error.InvalidState,
        } else try self.values.variantTag(value);
        if (tag >= op.list.len) return error.InvalidState;
        return tag;
    }

    pub inline fn variantEdge(
        self: *Engine,
        s: anytype,
        op: anytype,
        tag: anytype,
        registers: [*]Word,
    ) u32 {
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        const edge = s.list(u32, op.list)[@intCast(tag)];
        const form = s.kind(op.schema);
        if (form != .sum) {
            const carried = repr.carried(value.word, form, false);
            return self.transfer(s, registers, edge, carried, null);
        }
        const child = s.child(op.schema, tag);
        const moved = s.edge(edge).consume and repr.unique(value.word);
        const payload = repr.carried(value.word, form, !moved and s.counted(child));
        return self.transfer(s, registers, edge, payload, .{ .value = value, .moved = moved });
    }

    fn switchVariant(self: *Engine, op: kci.Op) Error!u32 {
        const s = self.source();
        const registers = self.window();
        const tag = try self.variantCase(s, op, registers);
        return self.enter(self.variantEdge(s, op, tag, registers));
    }

    pub inline fn unpack(self: *Engine, s: anytype, op: anytype, registers: [*]Word) u32 {
        if (s.kind(op.schema) != .product) return self.transfer(s, registers, op.target, 0, null);
        const value: Native = .{ .word = registers[op.slot], .schema = op.schema };
        const moved = s.edge(op.target).consume and repr.unique(value.word);
        const unpacking: Unpacking = .{
            .registers = registers,
            .word = value.word,
            .moved = moved,
        };
        s.eachPair(s.list(u32, op.list), s.children(op.schema), unpacking, s);
        return self.transfer(s, registers, op.target, 0, .{ .value = value, .moved = moved });
    }

    const Unpacking = struct {
        registers: [*]Word,
        word: Word,
        moved: bool,

        pub inline fn visit(
            self: Unpacking,
            k: usize,
            destination: u32,
            child: p.Id,
            s: anytype,
        ) void {
            const counted = !self.moved and s.counted(child);
            self.registers[destination] = repr.member(self.word, k, counted);
        }
    };

    fn unpackProduct(self: *Engine, op: kci.Op) Error!u32 {
        return self.enter(self.unpack(self.source(), op, self.window()));
    }

    inline fn gather(
        self: *Engine,
        s: anytype,
        op: anytype,
        registers: [*]Word,
        into: [*]Word,
        places: anytype,
    ) void {
        const gathering: Gathering = .{ .engine = self, .registers = registers, .into = into };
        s.each(s.list(kci.Operand, op.operands), gathering, places);
    }

    const Gathering = struct {
        engine: *Engine,
        registers: [*]Word,
        into: [*]Word,

        pub inline fn visit(self: Gathering, k: usize, operand: kci.Operand, places: anytype) void {
            self.into[if (places) |map| map[k] else k] = self.engine.values.adopt(.{
                .word = self.registers[operand.slot],
                .schema = operand.schema,
                .owned = operand.owned,
            });
        }
    };

    pub inline fn invoke(self: *Engine, s: anytype, op: anytype, view: anytype) Error!u32 {
        const frame = self.frames[self.depth];
        const base = self.end(frame);
        const callee = s.function(op.target);
        if (op.guard) {
            errdefer self.transitions -%= 1;
            try self.reach(@as(u64, self.depth) + 2, @as(u64, base) + callee.slots);
        }
        const inputs: ?[]const u32 = s.list(u32, callee.inputs);
        self.gather(s, op, view.at(self), self.registers.ptr + base, inputs);
        self.dropList(s, view.at(self), op.drops);
        self.depth += 1;
        self.frames[self.depth] = .{
            .function = op.target,
            .base = base,
            .continuation = op.alternate,
            .site = op.block,
        };
        self.focus();
        const callee_registers = self.registers.ptr + base;
        return self.arrive(s, op.target, callee_registers, null);
    }

    fn call(self: *Engine, op: kci.Op) Error!u32 {
        return self.enter(try self.invoke(self.source(), op, Window{}));
    }

    pub inline fn replace(
        self: *Engine,
        s: anytype,
        op: anytype,
        view: anytype,
        into: anytype,
        buffer: [*]Word,
    ) Error!u32 {
        const base = self.frames[self.depth].base;
        const callee = s.function(op.target);
        if (op.guard) {
            errdefer self.transitions -%= 1;
            try self.reach(@as(u64, self.depth) + 1, @as(u64, base) + callee.slots);
        }
        const arguments = buffer[0..op.operands.len];
        self.gather(s, op, view.at(self), arguments.ptr, @as(?[]const u32, null));
        self.dropList(s, view.at(self), op.drops);
        self.frames[self.depth].function = op.target;
        if (comptime @TypeOf(s).fixed) return self.arrive(s, op.target, into.at(self), arguments);
        return self.arriveImage(op.target, into.at(self), arguments);
    }

    fn tailCall(self: *Engine, op: kci.Op) Error!u32 {
        const buffer = self.wordScratch().ptr;
        return self.enter(try self.replace(self.source(), op, Window{}, Window{}, buffer));
    }

    pub const Return = struct { continuation: u32, returned: Word };

    pub inline fn finish(self: *Engine, s: anytype, op: anytype, registers: [*]Word) ?Return {
        self.returns.observe(self.frames[self.depth].function);
        self.dropList(s, registers, op.drops);
        if (self.depth == 0) return null;
        const returned = registers[op.slot];
        const continuation = self.frames[self.depth].continuation;
        self.depth -= 1;
        self.focus();
        return .{ .continuation = continuation, .returned = returned };
    }

    fn returnValue(self: *Engine, op: kci.Op) Error!?u32 {
        const back = self.finish(self.source(), op, self.window()) orelse return null;
        return try self.enter(self.applyEdge(self.window(), back.continuation, back.returned));
    }

    fn perform(self: *Engine, op: kci.Op) Outcome {
        return self.request(self.source(), op, self.window());
    }

    pub inline fn request(self: *Engine, s: anytype, op: anytype, registers: [*]Word) Outcome {
        const payload: Native = .{ .word = registers[op.slot], .schema = op.schema };
        if (s.counted(op.schema)) repr.dup(payload.word);
        self.payload = payload;
        self.dropList(s, registers, op.drops);
        self.pending = op.alternate;
        self.site = op.block;
        self.effect = op.target;
        return .{ .requested = .{
            .effect = op.target,
            .payload = .{ .word = payload.word, .schema = payload.schema, .owned = false },
        } };
    }

    pub inline fn failAt(self: *Engine, ip: anytype, failure: Native) Outcome {
        self.failed_at = ip;
        return .{ .failed = failure };
    }

    pub inline fn failing(
        self: *Engine,
        s: anytype,
        ip: anytype,
        op: anytype,
        registers: [*]Word,
    ) Outcome {
        self.dropList(s, registers, op.drops);
        return self.failAt(ip, .{ .word = registers[op.slot], .schema = op.schema });
    }
};
