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

pub const Image = struct {
    image: *const kci.Image,
    catalog: *const repr.Catalog,

    pub const fixed = false;

    pub inline fn op(_: Image, handle: *const kci.Op) *const kci.Op {
        return handle;
    }

    pub inline fn block(self: Image, id: u32) kci.Block {
        return self.image.blocks[id];
    }

    pub inline fn edge(self: Image, id: u32) kci.Edge {
        return self.image.edges[id];
    }

    pub inline fn function(self: Image, id: u32) kci.Function {
        return self.image.functions[id];
    }

    pub inline fn list(self: Image, comptime T: type, range: kci.Range) []const T {
        return range.of(T, @field(self.image, field(T)));
    }

    pub inline fn kind(self: Image, schema: p.Id) repr.Kind {
        return self.catalog.kind(schema);
    }

    pub inline fn counted(self: Image, schema: p.Id) bool {
        return self.catalog.counted(schema);
    }

    pub inline fn child(self: Image, schema: p.Id, index: anytype) p.Id {
        return self.catalog.layouts[@intCast(schema)].children[@intCast(index)];
    }

    pub inline fn children(self: Image, schema: p.Id) []const p.Id {
        return self.catalog.layouts[@intCast(schema)].children;
    }

    pub inline fn each(_: Image, items: anytype, visitor: anytype, extra: anytype) void {
        for (items, 0..) |item, k| visitor.visit(k, item, extra);
    }

    pub inline fn eachPair(
        _: Image,
        left: anytype,
        right: anytype,
        visitor: anytype,
        extra: anytype,
    ) void {
        for (left, right, 0..) |a, b, k| visitor.visit(k, a, b, extra);
    }
};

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

pub fn Fixed(comptime K: *const Tables) type {
    return struct {
        pub const fixed = true;

        pub inline fn op(_: @This(), comptime ip: usize) kci.Op {
            return K.ops[ip];
        }

        pub inline fn block(_: @This(), comptime id: u32) kci.Block {
            return K.blocks[id];
        }

        pub inline fn edge(_: @This(), comptime id: u32) kci.Edge {
            return K.edges[id];
        }

        pub inline fn function(_: @This(), comptime id: u32) kci.Function {
            return K.functions[id];
        }

        pub inline fn list(
            _: @This(),
            comptime T: type,
            comptime range: kci.Range,
        ) []const T {
            return comptime range.of(T, @field(K, field(T)));
        }

        pub inline fn kind(_: @This(), comptime schema: p.Id) repr.Kind {
            return comptime K.layouts.kinds[@intCast(schema)];
        }

        pub inline fn counted(_: @This(), comptime schema: p.Id) bool {
            return comptime repr.reference(K.layouts.kinds[@intCast(schema)]);
        }

        pub inline fn child(_: @This(), comptime schema: p.Id, comptime index: anytype) p.Id {
            return comptime K.layouts.children[@intCast(schema)][@intCast(index)];
        }

        pub inline fn children(_: @This(), comptime schema: p.Id) []const p.Id {
            return comptime K.layouts.children[@intCast(schema)];
        }

        pub inline fn each(
            _: @This(),
            comptime items: anytype,
            visitor: anytype,
            extra: anytype,
        ) void {
            @setEvalBranchQuota(1 << 20);
            inline for (items, 0..) |item, k| visitor.visit(k, item, extra);
        }

        pub inline fn eachPair(
            _: @This(),
            comptime left: anytype,
            comptime right: anytype,
            visitor: anytype,
            extra: anytype,
        ) void {
            @setEvalBranchQuota(1 << 20);
            inline for (left, right, 0..) |a, b, k| visitor.visit(k, a, b, extra);
        }
    };
}

comptime {
    std.debug.assert(!Image.fixed);
}
