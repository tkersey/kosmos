// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kci = @import("kci.zig");
const repr = @import("repr.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const plan = @import("ahead_plan.zig");
const engine = @import("engine.zig");
const Engine = engine.Engine;
const Error = engine.Error;
const Outcome = engine.Outcome;
const Word = repr.Word;

pub const generate = @import("ahead_generate.zig");
const registry = @import("ahead_registry");
pub const entries: []const tables.Entry = &registry.load(tables.Entry);

pub const run_bit: u32 = 1 << 31;
pub const trap_word: Word = 0xdead_beef_dead_beef;

pub const Mode = enum { plain, trapped };

pub const Exit = union(enum) {
    frame,
    done: Error!Outcome,

    pub inline fn stop(self: *Exit, result: Error!Outcome) void {
        self.* = .{ .done = result };
    }
};

pub const Departure = enum {
    fuel,
    fault,
    call,
    tail,
    local_tail,
    returned,
    completed,
    perform,
    fail,
    yield,
};

pub const Coverage = struct {
    codes: std.EnumSet(kci.Code) = .empty,
    exits: std.EnumSet(Departure) = .empty,
};

pub var coverage: Coverage = .{};

pub const mode: Mode = if (registry.trap) .trapped else .plain;

const Shape = struct {
    entered: []const bool,
    members: []const []const u32,
    continuations: []const u32,
};

fn shapeOf(comptime K: *const tables.Tables) Shape {
    comptime {
        @setEvalBranchQuota(1 << 26);
        var entered: [K.blocks.len]bool = @splat(false);
        for (K.functions) |function| {
            if (K.reachable[function.entry]) entered[function.entry] = true;
        }
        var seen: [K.edges.len]bool = @splat(false);
        var continuations: [K.edges.len]u32 = undefined;
        var count: usize = 0;
        for (K.blocks, 0..) |block, bid| {
            if (!K.reachable[bid]) continue;
            const op = K.ops[block.terminator()];
            const edge = switch (op.code) {
                .call, .perform => op.alternate,
                .yield_value => op.target,
                else => continue,
            };
            entered[K.edges[edge].block] = true;
            if (op.code != .call or seen[edge]) continue;
            seen[edge] = true;
            continuations[count] = edge;
            count += 1;
        }
        const frozen_entered = entered;
        const frozen_continuations: [count]u32 = continuations[0..count].*;
        return .{
            .entered = &frozen_entered,
            .members = membersOf(K),
            .continuations = &frozen_continuations,
        };
    }
}

fn membersOf(comptime K: *const tables.Tables) []const []const u32 {
    comptime {
        @setEvalBranchQuota(1 << 26);
        var counts: [K.functions.len]usize = @splat(0);
        for (K.homes, K.reachable) |home, reachable| {
            if (reachable) counts[home] += 1;
        }
        var starts: [K.functions.len + 1]usize = undefined;
        starts[0] = 0;
        for (counts, 0..) |count, f| starts[f + 1] = starts[f] + count;
        var order: [starts[K.functions.len]]u32 = undefined;
        var cursor = starts;
        for (K.homes, K.reachable, 0..) |home, reachable, bid| {
            if (!reachable) continue;
            order[cursor[home]] = bid;
            cursor[home] += 1;
        }
        const frozen = order;
        var members: [K.functions.len][]const u32 = undefined;
        for (&members, 0..) |*member, f| {
            const range: kci.Range = .{ .start = starts[f], .len = starts[f + 1] - starts[f] };
            member.* = tables.copy(u32, &frozen, range);
        }
        const result = members;
        return &result;
    }
}

fn Tags(comptime values: []const u32) type {
    comptime {
        @setEvalBranchQuota(1 << 26);
        var names: [values.len][]const u8 = undefined;
        for (values, &names) |value, *name| name.* = std.fmt.comptimePrint("{d}", .{value});
        const frozen = values[0..values.len].*;
        return @Enum(u32, .nonexhaustive, &names, &frozen);
    }
}

pub fn Skeleton(comptime K: *const tables.Tables, comptime form: Mode) type {
    return struct {
        const s: tables.Fixed(K) = .{};
        const shape = shapeOf(K);
        const Continuations = Tags(shape.continuations);
        const Local = *const fn (*Engine, *Exit) void;
        const locals: [K.functions.len]?Local = table: {
            @setEvalBranchQuota(1 << 26);
            var result: [K.functions.len]?Local = @splat(null);
            for (K.functions, &result, 0..) |function, *entry, f| {
                if (K.reachable[function.entry]) entry.* = &Function(f).run;
            }
            break :table result;
        };

        fn Function(comptime f: u32) type {
            return struct {
                fn run(e: *Engine, exit: *Exit) void {
                    @call(.always_inline, local, .{ f, e, exit });
                }
            };
        }

        pub fn run(e: *Engine) Error!Outcome {
            while (true) { // tiger: event-loop
                const function = e.frames[e.depth].function;
                if (function >= locals.len) return error.InvalidState;
                const entry = locals[function] orelse return error.InvalidState;
                var exit: Exit = .frame;
                entry(e, &exit);
                switch (exit) {
                    .frame => {},
                    .done => |result| return result,
                }
            }
        }

        fn Labels(comptime f: u32) type {
            comptime {
                @setEvalBranchQuota(1 << 26);
                const members = shape.members[f];
                var values: [members.len * 2]u32 = undefined;
                var count: usize = 0;
                for (members) |bid| {
                    if (shape.entered[bid]) {
                        values[count] = bid;
                        count += 1;
                    }
                    values[count] = bid | run_bit;
                    count += 1;
                }
                return Tags(values[0..count]);
            }
        }

        fn width(comptime f: u32) usize {
            return @max(K.functions[f].slots, 1);
        }

        fn local(comptime f: u32, e: *Engine, exit: *Exit) void {
            @setEvalBranchQuota(1 << 26);
            const L = Labels(f);
            var words: [width(f)]Word = undefined;
            if (form == .trapped) @memset(&words, trap_word);
            const frame: Engine.Locals = .{ .words = &words };
            b: switch (@as(L, @fromBackingInt(@intCast(e.entering)))) {
                inline else => |tag| {
                    const value = @backingInt(tag);
                    if (comptime value & run_bit == 0) {
                        load(e, &words, K.live[value]);
                        continue :b @as(L, @fromBackingInt(@intCast(value | run_bit)));
                    }
                    const bid = comptime value & ~run_bit;
                    const stopped = body(f, e, &words, bid) catch |err| return exit.stop(err);
                    if (stopped) |outcome| return exit.stop(outcome);
                    const op = comptime K.ops[K.blocks[bid].terminator()];
                    switch (comptime op.code) {
                        .jump => continue :b jump(L, e, &words, op.target),
                        .branch => if (e.truth(op, &words))
                            continue :b jump(L, e, &words, op.target)
                        else
                            continue :b jump(L, e, &words, op.alternate),
                        .unpack_product => {
                            const unpacked = .{ e, s, op, &words, Engine.Stay{} };
                            _ = @call(.always_inline, Engine.unpack, unpacked) catch |err|
                                return exit.stop(err);
                            continue :b label(L, K.edges[op.target].block);
                        },
                        .switch_variant => {
                            const cases = comptime tables.copy(u32, K.indices, op.list);
                            const case = e.variantTag(s, op, &words) catch |err|
                                return exit.stop(err);
                            switch (case) {
                                inline 0...cases.len - 1 => |t| {
                                    const chosen = .{ e, s, op, t, &words, Engine.Stay{} };
                                    const taken = @call(.always_inline, Engine.variantCase, chosen);
                                    _ = taken catch |err| return exit.stop(err);
                                    continue :b label(L, K.edges[cases[t]].block);
                                },
                                else => return exit.stop(error.InvalidState),
                            }
                        },
                        .tail_call, .call => {
                            if (comptime op.code == .tail_call and op.target == f) {
                                var buffer: [op.operands.len]Word = undefined;
                                const staged: Engine.Locals = .{ .words = &buffer };
                                const looped = .{ e, s, op, frame, frame, staged, Engine.Stay{} };
                                const replaced = @call(.always_inline, Engine.replace, looped);
                                const arrival = replaced catch |err| return exit.stop(err);
                                mark(.local_tail);
                                if (comptime engine.seam) if (!landed(e, exit, arrival)) return;
                                continue :b label(L, K.functions[f].entry);
                            }
                            const arrival = leave(f, e, &words, bid, op) catch |err|
                                return exit.stop(err);
                            if (!landed(e, exit, arrival)) return;
                            return @call(.always_tail, comptime locals[op.target].?, .{ e, exit });
                        },
                        else => {
                            const result = stop(f, e, &words, bid, op) catch |err|
                                return exit.stop(err);
                            if (result) |outcome| exit.stop(outcome);
                            return;
                        },
                    }
                },
                _ => continue :b resumed(L, f, e, &words) catch |err| return exit.stop(err),
            }
        }

        fn resumed(comptime L: type, comptime f: u32, e: *Engine, words: []Word) Error!L {
            const bid = e.entering;
            if (!resumes(f, bid)) return error.InvalidState;
            const window = e.window();
            const row = K.live[bid];
            for (K.rows[row.start..][0..row.len]) |slot| words[slot] = window[slot];
            return @fromBackingInt(@intCast(bid | run_bit));
        }

        fn resumes(comptime f: u32, bid: u32) bool {
            return bid < K.blocks.len and K.reachable[bid] and K.homes[bid] == f;
        }

        inline fn label(comptime L: type, comptime bid: u32) L {
            return @fromBackingInt(@intCast(bid | run_bit));
        }

        inline fn jump(comptime L: type, e: *Engine, words: [*]Word, comptime edge: u32) L {
            _ = @call(.always_inline, Engine.transferEdge, .{ e, s, words, edge, 0, null });
            return label(L, K.edges[edge].block);
        }

        inline fn body(
            comptime f: u32,
            e: *Engine,
            words: *[width(f)]Word,
            comptime bid: u32,
        ) Error!?Outcome {
            const block = comptime K.blocks[bid];
            if (form == .trapped) coverage.codes.setUnion(comptime codes(bid));
            _ = @call(.always_inline, Engine.enter, .{ e, s, bid }) catch |err| {
                store(f, e, words, K.live[bid]);
                mark(.fuel);
                return err;
            };
            comptime var ip = block.ip;
            inline while (ip < comptime block.terminator()) {
                const width_ip = comptime kci.instructionWidth(K.ops[ip].handler);
                const last = comptime ip + (width_ip - 1);
                const op = comptime K.ops[ip];
                const view: Engine.Locals = .{ .words = words };
                const arguments = .{ e, s, op.handler, ip, view };
                const outcome = try @call(.always_inline, Engine.execute, arguments);
                if (outcome) |failure| {
                    if (comptime K.faults[last]) store(f, e, words, K.stops[last]);
                    mark(.fault);
                    return e.failAt(last, failure);
                }
                ip += width_ip;
            }
            return null;
        }

        inline fn leave(
            comptime f: u32,
            e: *Engine,
            words: *[width(f)]Word,
            comptime bid: u32,
            comptime op: kci.Op,
        ) Error!engine.Arrival {
            const frame: Engine.Locals = .{ .words = words };
            return switch (op.code) {
                .call => arrival: {
                    store(f, e, words, K.spills[bid]);
                    mark(.call);
                    const invoked = .{ e, s, op, frame, Engine.Stay{} };
                    break :arrival try @call(.always_inline, Engine.invoke, invoked);
                },
                .tail_call => arrival: {
                    mark(.tail);
                    const into: Engine.Window = .{};
                    const tail = .{ e, s, op, frame, into, Engine.Arguments{}, Engine.Stay{} };
                    break :arrival try @call(.always_inline, Engine.replace, tail);
                },
                else => comptime unreachable,
            };
        }

        inline fn landed(e: *Engine, exit: *Exit, arrival: engine.Arrival) bool {
            if (comptime !engine.seam) {
                e.entering = arrival;
                return true;
            }
            switch (e.land(arrival)) {
                .callee => return true,
                .caller => return false,
                .finished => {
                    exit.stop(.{ .completed = e.returned });
                    return false;
                },
            }
        }

        inline fn stop(
            comptime f: u32,
            e: *Engine,
            words: *[width(f)]Word,
            comptime bid: u32,
            comptime op: kci.Op,
        ) Error!?Outcome {
            const ip = comptime K.blocks[bid].terminator();
            switch (op.code) {
                .return_value => {
                    const returned = .{ e, s, op, words, Resumed{} };
                    const entering = try @call(.always_inline, Engine.finish, returned) orelse {
                        mark(.completed);
                        return .{ .completed = .{ .word = words[op.slot], .schema = op.schema } };
                    };
                    mark(.returned);
                    e.entering = entering;
                    return null;
                },
                .perform => {
                    store(f, e, words, K.spills[bid]);
                    mark(.perform);
                    return e.request(s, op, words);
                },
                .fail => {
                    store(f, e, words, K.stops[ip]);
                    mark(.fail);
                    return e.fail(s, ip, op, words);
                },
                .yield_value => {
                    const destination = comptime K.edges[op.target].block;
                    const edge = .{ e, s, words, op.target, 0, null };
                    _ = @call(.always_inline, Engine.transferEdge, edge);
                    store(f, e, words, K.live[destination]);
                    e.entering = destination;
                    mark(.yield);
                    return .yielded;
                },
                else => comptime unreachable,
            }
        }

        inline fn mark(comptime kind: Departure) void {
            if (form == .trapped) coverage.exits.insert(kind);
        }

        fn codes(comptime bid: u32) std.EnumSet(kci.Code) {
            var result: std.EnumSet(kci.Code) = .empty;
            const block = K.blocks[bid];
            for (block.ip..block.terminator() + 1) |ip| result.insert(K.ops[ip].code);
            return result;
        }

        const Resumed = struct {
            pub inline fn go(_: Resumed, e: *Engine, continuation: u32, returned: Word) Error!u32 {
                return resumeEdge(e, continuation, returned);
            }
        };

        fn resumeEdge(e: *Engine, continuation: u32, returned: Word) Error!u32 {
            if (comptime shape.continuations.len == 0) return error.InvalidState;
            return switch (@as(Continuations, @fromBackingInt(@intCast(continuation)))) {
                inline else => |edge| @call(.always_inline, Engine.transferEdge, .{
                    e,
                    s,
                    e.window(),
                    @backingInt(edge),
                    returned,
                    null,
                }),
                _ => error.InvalidState,
            };
        }

        inline fn load(e: *Engine, words: [*]Word, comptime row: kci.Range) void {
            const window = e.window();
            inline for (comptime tables.copy(u32, K.rows, row)) |slot| words[slot] = window[slot];
        }

        inline fn store(
            comptime f: u32,
            e: *Engine,
            words: *[width(f)]Word,
            comptime row: kci.Range,
        ) void {
            const window = e.window();
            if (form == .trapped) @memset(window[0..K.functions[f].slots], trap_word);
            inline for (comptime tables.copy(u32, K.rows, row)) |slot| window[slot] = words[slot];
        }
    };
}

pub const Pair = struct { main: Engine.Ahead, projector: Engine.Ahead };

fn shared(comptime value: tables.Tables) *const tables.Tables {
    const frozen = value;
    return &frozen;
}

pub fn functions(comptime entry: tables.Entry) Pair {
    return .{
        .main = Skeleton(shared(entry.main), mode).run,
        .projector = Skeleton(shared(entry.projector), mode).run,
    };
}

pub fn bind(
    artifact: [32]u8,
    code_plan: [32]u8,
    main: *const lower.Compiled,
    projector: *const lower.Compiled,
) ?Pair {
    inline for (entries) |*entry| {
        if (std.mem.eql(u8, &entry.artifact, &artifact) and
            std.mem.eql(u8, &entry.plan, &code_plan))
        {
            const main_tables = comptime shared(entry.main);
            const projector_tables = comptime shared(entry.projector);
            if (!plan.matches(main_tables, main)) return null;
            if (!plan.matches(projector_tables, projector)) return null;
            return comptime functions(entry.*);
        }
    }
    return null;
}
