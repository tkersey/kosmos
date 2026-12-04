// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const kci = @import("kci.zig");
const repr = @import("repr.zig");

pub fn field(comptime T: type) []const u8 {
    return switch (T) {
        kci.Op => "ops",
        kci.Move => "moves",
        kci.Drop => "drops",
        kci.Operand => "operands",
        u32 => "indices",
        else => @compileError("no KCI table holds " ++ @typeName(T)),
    };
}

pub const Layouts = struct {
    kinds: []const repr.Kind,
    children: []const []const p.Id,
};

pub const Tables = struct {
    ops: []const kci.Op,
    blocks: []const kci.Block,
    functions: []const kci.Function,
    edges: []const kci.Edge,
    moves: []const kci.Move,
    drops: []const kci.Drop,
    operands: []const kci.Operand,
    indices: []const u32,
    entry: u32,
    slots_max: u32,
    moves_max: u32,
    operands_max: u32,
    layouts: Layouts,
    homes: []const u32,
    reachable: []const bool,
    faults: []const bool,
    rows: []const u32,
    live: []const kci.Range,
    stops: []const kci.Range,
    spills: []const kci.Range,
};

pub const Corpus = struct {
    seed: u64,
    tables: Tables,
};

pub const Entry = struct {
    artifact: [32]u8,
    plan: [32]u8,
    main: Tables,
    projector: Tables,
};

pub fn copy(comptime T: type, comptime table: []const T, comptime range: kci.Range) []const T {
    comptime {
        var copied: [range.len]T = undefined;
        for (&copied, 0..) |*item, k| item.* = table[range.start + k];
        const frozen = copied;
        return &frozen;
    }
}

pub fn Fixed(comptime K: *const Tables) type {
    return struct {
        pub const fixed = true;

        pub fn items(comptime T: type, comptime range: kci.Range) []const T {
            return comptime copy(T, @field(K, field(T)), range);
        }

        pub inline fn op(_: @This(), comptime ip: u32) *const kci.Op {
            return comptime &copy(kci.Op, K.ops, .{ .start = ip, .len = 1 })[0];
        }

        pub fn kind(comptime schema: p.Id) repr.Kind {
            return comptime K.layouts.kinds[@intCast(schema)];
        }

        pub fn counted(comptime schema: p.Id) bool {
            return comptime repr.reference(K.layouts.kinds[@intCast(schema)]);
        }

        pub fn child(comptime schema: p.Id, comptime index: anytype) p.Id {
            return comptime K.layouts.children[@intCast(schema)][@intCast(index)];
        }

        pub fn children(comptime schema: p.Id) []const p.Id {
            return comptime K.layouts.children[@intCast(schema)];
        }

        pub inline fn block(_: @This(), _: anytype, comptime id: u32) kci.Block {
            return comptime K.blocks[id];
        }

        pub inline fn edge(_: @This(), _: anytype, comptime id: u32) kci.Edge {
            return comptime K.edges[id];
        }

        pub inline fn function(_: @This(), _: anytype, comptime id: u32) kci.Function {
            return comptime K.functions[id];
        }
    };
}
