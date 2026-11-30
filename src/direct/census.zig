// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;

pub const opcode_kinds = span(p.Opcode);
pub const terminator_kinds = span(p.TerminatorTag);
pub const kinds = opcode_kinds + terminator_kinds;

fn span(comptime Tag: type) usize {
    var result: usize = 0;
    for (std.enums.values(Tag)) |tag| result = @max(result, @as(usize, @backingInt(tag)) + 1);
    return result;
}

pub const Function = struct {
    steps: u64 = 0,
    entries: u64 = 0,
    kinds: [kinds]u64 = @splat(0),
};

pub const Site = struct { block: u32, position: u32 };

pub const Exit = struct { terminated: bool = false, edges: []bool };

pub const Census = struct {
    allocator: std.mem.Allocator,
    functions: []Function,
    blocks: []u64,
    steps: u64 = 0,
    unwinding: u64 = 0,
    segments: u64 = 0,
    last: ?Site = null,
    exits: ?[]Exit = null,

    pub fn init(allocator: std.mem.Allocator, program: ir.Program) error{OutOfMemory}!Census {
        const functions = try allocator.alloc(Function, program.functions.len);
        errdefer allocator.free(functions);
        const blocks = try allocator.alloc(u64, program.blocks.len);
        @memset(functions, .{});
        @memset(blocks, 0);
        return .{ .allocator = allocator, .functions = functions, .blocks = blocks };
    }

    pub fn deinit(self: *Census) void {
        self.allocator.free(self.blocks);
        self.allocator.free(self.functions);
        self.* = undefined;
    }

    pub fn encode(self: *const Census, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const words = header_words + self.functions.len * function_words + self.blocks.len;
        const bytes = try allocator.alloc(u8, words * 8);
        var at: usize = 0;
        const header = [header_words]u64{
            self.steps,
            self.unwinding,
            self.segments,
            self.functions.len,
            self.blocks.len,
            kinds,
        };
        for (header) |value| put(bytes, &at, value);
        for (self.functions) |function| {
            put(bytes, &at, function.steps);
            put(bytes, &at, function.entries);
            for (function.kinds) |count| put(bytes, &at, count);
        }
        for (self.blocks) |count| put(bytes, &at, count);
        std.debug.assert(at == bytes.len);
        return bytes;
    }

    pub fn edge(self: *Census, block: p.Id, ordinal: usize) void {
        if (self.exits) |exits| exits[@intCast(block)].edges[ordinal] = true;
    }

    pub fn record(self: *Census, program: ir.Program, site: ?Site, units: u8) void {
        self.steps += units;
        const at = site orelse {
            self.unwinding += units;
            return;
        };
        const code = program.blocks[at.block];
        const function = &self.functions[@intCast(code.function)];
        self.blocks[at.block] += units;
        function.steps += units;
        if (at.position == 0 and program.functions[@intCast(code.function)].entry == at.block)
            function.entries += 1;
        for (0..units) |offset| {
            const position = at.position + offset;
            if (position < code.instructions.len) {
                function.kinds[@backingInt(code.instructions[position].opcode)] += 1;
            } else {
                if (self.exits) |exits| exits[at.block].terminated = true;
                const terminator = std.meta.activeTag(code.terminator);
                function.kinds[opcode_kinds + @backingInt(terminator)] += 1;
            }
        }
        self.last = .{ .block = at.block, .position = at.position + units - 1 };
    }
};

const header_words = 6;
const function_words = 2 + kinds;

fn put(bytes: []u8, at: *usize, value: u64) void {
    std.mem.writeInt(u64, bytes[at.*..][0..8], value, .little);
    at.* += 8;
}

pub const View = struct {
    bytes: []const u8,
    functions: usize,
    blocks: usize,

    pub fn init(bytes: []const u8) error{InvalidCensus}!View {
        if (bytes.len < header_words * 8 or bytes.len % 8 != 0) return error.InvalidCensus;
        const functions = std.math.cast(usize, word(bytes, 3)) orelse return error.InvalidCensus;
        const blocks = std.math.cast(usize, word(bytes, 4)) orelse return error.InvalidCensus;
        if (word(bytes, 5) != kinds) return error.InvalidCensus;
        const total = std.math.add(
            usize,
            header_words + blocks,
            std.math.mul(usize, functions, function_words) catch return error.InvalidCensus,
        ) catch return error.InvalidCensus;
        if (bytes.len / 8 != total) return error.InvalidCensus;
        return .{ .bytes = bytes, .functions = functions, .blocks = blocks };
    }

    pub fn steps(self: View) u64 {
        return word(self.bytes, 0);
    }

    pub fn unwinding(self: View) u64 {
        return word(self.bytes, 1);
    }

    pub fn segments(self: View) u64 {
        return word(self.bytes, 2);
    }

    pub fn functionSteps(self: View, function: usize) u64 {
        std.debug.assert(function < self.functions);
        return word(self.bytes, header_words + function * function_words);
    }

    pub fn functionEntries(self: View, function: usize) u64 {
        std.debug.assert(function < self.functions);
        return word(self.bytes, header_words + function * function_words + 1);
    }

    pub fn functionKind(self: View, function: usize, index: usize) u64 {
        std.debug.assert(function < self.functions and index < kinds);
        return word(self.bytes, header_words + function * function_words + 2 + index);
    }

    pub fn kind(self: View, index: usize) u64 {
        var total: u64 = 0;
        for (0..self.functions) |function| total += self.functionKind(function, index);
        return total;
    }

    pub fn block(self: View, index: usize) u64 {
        std.debug.assert(index < self.blocks);
        return word(self.bytes, header_words + self.functions * function_words + index);
    }
};

fn word(bytes: []const u8, index: usize) u64 {
    return std.mem.readInt(u64, bytes[index * 8 ..][0..8], .little);
}
