// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const profile = @import("../base/profile.zig");

pub const operands_max = 4;
pub const failure_schema: p.Id = 6;
pub const u64_schema: p.Id = 9;
pub const bytes_schema: p.Id = 10;

pub const catalog = [_]p.Schema{
    .unit,
    .boolean,
    .i8,
    .i16,
    .i32,
    .i64,
    .u8,
    .u16,
    .u32,
    .u64,
    .bytes,
    .text,
    .{ .bounded_bytes = 3 },
    .{ .bounded_text = 3 },
    .{ .array = .{ .element = 6, .length = 0 } },
    .{ .array = .{ .element = 6, .length = 4 } },
    .{ .seq = 9 },
    .{ .vector = .{ .element = 6, .maximum = 3 } },
    .{ .product = &.{ 9, 10 } },
    .{ .sum = &.{ 0, 6 } },
    .{ .enumeration = &.{ 0, 2, 7 } },
    .{ .sum = &.{ 0, 9 } },
    .{ .product = &.{ 9, 16 } },
    .{ .sum = &.{ 0, 22 } },
    .{ .product = &.{ 16, 21 } },
};

const constants = [_]p.Literal{
    .{ .schema = failure_schema, .bytes = &.{0} },
    .{ .schema = failure_schema, .bytes = &.{1} },
    .{ .schema = failure_schema, .bytes = &.{2} },
    .{ .schema = failure_schema, .bytes = &.{3} },
    .{ .schema = failure_schema, .bytes = &.{4} },
    .{ .schema = failure_schema, .bytes = &.{5} },
};

const failure_lists = [_][]const p.Fault{
    &.{},
    &.{.arithmetic_overflow},
    &.{.division_by_zero},
    &.{.capacity_exceeded},
    &.{.invalid_utf8},
    &.{.invalid_index},
    &.{.invalid_variant},
    &.{ .arithmetic_overflow, .division_by_zero },
    &.{ .capacity_exceeded, .invalid_utf8 },
};

pub const declarations: ir.Program = .{
    .roots = .{ .entry = 0, .result = 0, .failure = failure_schema },
    .schemas = &catalog,
    .constants = &constants,
    .effects = &.{},
    .functions = &.{},
    .blocks = &.{},
};

pub const Typing = struct {
    opcode: p.Opcode,
    result: p.Id,
    operands: [operands_max]p.Id = @splat(0),
    arity: usize,
    immediate: u64,
    failures: []const p.Fault,

    pub fn slots(self: *const Typing) []const p.Id {
        return self.operands[0..self.arity];
    }

    pub fn admitted(self: *const Typing, uses: data.traits.Facts) bool {
        var failures: [2]p.InstructionFailure = undefined;
        for (self.failures, failures[0..self.failures.len]) |kind, *failure|
            failure.* = .{ .kind = kind, .value = @backingInt(kind) };
        const identity = [operands_max]p.Id{ 0, 1, 2, 3 };
        data.admission.validateInstruction(declarations, 0, .{
            .opcode = self.opcode,
            .result_type = self.result,
            .operands = identity[0..self.arity],
            .immediate = self.immediate,
            .failures = failures[0..self.failures.len],
        }, self.slots(), uses) catch return false;
        return true;
    }
};

const extra_choices = 4;

fn extraOperands(typing: *Typing, fixed: usize, code: usize) bool {
    const choices = [extra_choices]p.Id{
        u64_schema,
        bytes_schema,
        typing.operands[0],
        typing.result,
    };
    var rest = code;
    for (typing.operands[fixed..typing.arity]) |*schema| {
        const index = rest % extra_choices;
        rest /= extra_choices;
        if (std.mem.indexOfScalar(p.Id, choices[0..index], choices[index]) != null) return false;
        schema.* = choices[index];
    }
    return true;
}

pub const Enumeration = struct {
    allocator: std.mem.Allocator,
    typings: std.ArrayList(Typing) = .empty,
    counts: std.EnumArray(p.Opcode, u64) = .initFill(0),
    uses: data.traits.Facts,

    pub fn init(allocator: std.mem.Allocator) !Enumeration {
        return .{ .allocator = allocator, .uses = try data.traits.derive(allocator, &catalog) };
    }

    pub fn deinit(self: *Enumeration) void {
        self.typings.deinit(self.allocator);
        self.allocator.free(self.uses.copy);
        self.allocator.free(self.uses.drop);
        self.allocator.free(self.uses.clone);
    }

    pub fn run(self: *Enumeration) !void {
        for (std.meta.tags(p.Opcode)) |opcode| {
            if (!profile.permitsOpcode(opcode)) continue;
            for (0..operands_max + 1) |arity| for (0..catalog.len) |result| {
                var typing: Typing = .{
                    .opcode = opcode,
                    .result = result,
                    .arity = arity,
                    .immediate = 0,
                    .failures = &.{},
                };
                try self.operands(&typing);
            };
        }
    }

    fn operands(self: *Enumeration, typing: *Typing) !void {
        const fixed = @min(typing.arity, 2);
        const free = typing.arity - fixed;
        const candidates = std.math.pow(usize, catalog.len, fixed) *
            std.math.pow(usize, extra_choices, free);
        for (0..candidates) |code| {
            var rest = code;
            for (typing.operands[0..fixed]) |*schema| {
                schema.* = rest % catalog.len;
                rest /= catalog.len;
            }
            if (!extraOperands(typing, fixed, rest)) continue;
            try self.finish(typing);
        }
    }

    fn finish(self: *Enumeration, typing: *Typing) !void {
        for ([_]u64{ 0, 1 }) |immediate| for (failure_lists) |failures| {
            typing.immediate = immediate;
            typing.failures = failures;
            if (!typing.admitted(self.uses)) continue;
            try self.typings.append(self.allocator, typing.*);
            self.counts.getPtr(typing.opcode).* += 1;
        };
    }
};

pub const Image = struct {
    layout: [operands_max + 1]p.Id = @splat(0),
    inputs: [operands_max]p.Id = .{ 0, 1, 2, 3 },
    failures: [2]p.InstructionFailure = undefined,
    instructions: [1]ir.Instruction = undefined,
    functions: [1]ir.Function = undefined,
    blocks: [1]ir.Block = undefined,

    pub fn encode(self: *Image, allocator: std.mem.Allocator, typing: *const Typing) ![]u8 {
        const destination = typing.arity;
        @memcpy(self.layout[0..typing.arity], typing.slots());
        self.layout[destination] = typing.result;
        for (typing.failures, self.failures[0..typing.failures.len]) |kind, *failure|
            failure.* = .{ .kind = kind, .value = @backingInt(kind) };
        self.instructions[0] = .{
            .destination = destination,
            .opcode = typing.opcode,
            .operands = self.inputs[0..typing.arity],
            .immediate = typing.immediate,
            .failures = self.failures[0..typing.failures.len],
        };
        self.functions[0] = .{
            .entry = 0,
            .inputs = self.inputs[0..typing.arity],
            .layout = .{ .slots = self.layout[0 .. destination + 1] },
            .result = typing.result,
        };
        self.blocks[0] = .{
            .function = 0,
            .instructions = &self.instructions,
            .terminator = .{ .return_value = destination },
        };
        var program = declarations;
        program.roots.result = typing.result;
        program.functions = &self.functions;
        program.blocks = &self.blocks;
        const image = data.program_image.Image.unhinted(program);
        return data.program_image.encodeAlloc(allocator, image);
    }
};

pub fn blobAdmits(shape: p.Schema, bytes: []const u8) bool {
    const text = shape == .text or shape == .bounded_text;
    if (text and !std.unicode.utf8ValidateSlice(bytes)) return false;
    return switch (shape) {
        .bounded_bytes, .bounded_text => |maximum| bytes.len <= maximum,
        else => true,
    };
}

pub fn admits(schema: p.Id, bytes: []const u8) bool {
    return switch (catalog[@intCast(schema)]) {
        .array => |array| bytes.len == array.length,
        else => |shape| blobAdmits(shape, bytes),
    };
}

pub fn natural(allocator: std.mem.Allocator, out: *std.ArrayList(u8), number: u64) !void {
    var remaining = number;
    for (0..data.wire.naturalLength(number)) |_| {
        const low: u8 = @intCast(remaining & 0x7f);
        remaining >>= 7;
        try out.append(allocator, if (remaining == 0) low else low | 0x80);
    }
}

pub fn putBlob(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    schema: p.Id,
    bytes: []const u8,
) !void {
    if (catalog[@intCast(schema)] != .array) try natural(allocator, out, bytes.len);
    try out.appendSlice(allocator, bytes);
}

pub fn putWord(allocator: std.mem.Allocator, out: *std.ArrayList(u8), word: u64) !void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, word, .little);
    try out.appendSlice(allocator, &bytes);
}

const Expected = union(enum) { value: []const u8, fault: p.Fault };

fn sliceExpected(target: p.Schema, bytes: []const u8, start: u64, end: u64) Expected {
    if (start > end or end > bytes.len) return .{ .fault = .capacity_exceeded };
    const width = end - start;
    switch (target) {
        .bounded_bytes, .bounded_text => |maximum| if (width > maximum)
            return .{ .fault = .capacity_exceeded },
        .array => |array| if (width != array.length) return .{ .fault = .capacity_exceeded },
        else => {},
    }
    const window = bytes[@intCast(start)..@intCast(end)];
    const text = target == .text or target == .bounded_text;
    if (text and !std.unicode.utf8ValidateSlice(window)) return .{ .fault = .invalid_utf8 };
    return .{ .value = window };
}

fn spanExpected(blob: []const u8, start: u64, limit: u64, class: []const u8) u64 {
    const end = @min(@as(u64, blob.len), limit);
    var at = start;
    while (at < end) : (at += 1) {
        const byte = blob[@intCast(at)];
        if (byte >> 3 >= class.len or (class[byte >> 3] >> @as(u3, @truncate(byte))) & 1 == 0)
            return at;
    }
    return @max(start, end);
}

pub const crafted_utf8 = [_][]const u8{
    "",
    "abcd",
    "\xed\x9f\xbf",
    "\xed\xa0\x80",
    "\xed\xbf\xbf",
    "\xee\x80\x80",
    "\xc0\x80",
    "\xc1\xbf",
    "\xe0\x80\x80",
    "\xe0\x9f\xbf",
    "\xf0\x80\x80\x80",
    "\xf0\x8f\xbf\xbf",
    "\xf4\x8f\xbf\xbf",
    "\xf4\x90\x80\x80",
    "\xf5\x80\x80\x80",
    "\xc3",
    "\xe2\x82",
    "\xf0\x9f\x98",
    "\x80",
    "\xbf",
    "a\x80b",
    "a\xf0\x9f\x98\x80",
    "\xff\xff\xff\xff",
};

pub const span_lengths = [_]usize{ 0, 1, 7, 8, 9, 64, 16384 };
pub const class_lengths = [_]usize{ 0, 1, 16, 31, 32, 33 };
const exhaustive_span_length = 9;

pub const Outcome = struct { failed: bool, bytes: []const u8 };

pub fn Crafted(comptime Visitor: type) type {
    return struct {
        allocator: std.mem.Allocator,
        typing: *const Typing,
        visitor: Visitor,
        arguments: std.ArrayList(u8) = .empty,
        expected: std.ArrayList(u8) = .empty,

        const Self = @This();

        pub fn deinit(self: *Self) void {
            self.arguments.deinit(self.allocator);
            self.expected.deinit(self.allocator);
        }

        pub fn run(self: *Self) !void {
            switch (self.typing.opcode) {
                .blob_slice => for (crafted_utf8) |case| try self.slices(case),
                .blob_span => try self.spans(),
                else => return error.InvalidState,
            }
        }

        fn slices(self: *Self, case: []const u8) !void {
            const a = self.allocator;
            const origin = self.typing.operands[0];
            const target = catalog[@intCast(self.typing.result)];
            var padded: [16]u8 = @splat('a');
            const width = switch (catalog[@intCast(origin)]) {
                .array => |array| array.length,
                else => case.len,
            };
            if (case.len > width) return;
            const bytes = padded[0..@intCast(width)];
            @memcpy(bytes[bytes.len - case.len ..], case);
            if (!admits(origin, bytes)) return;
            const n: u64 = bytes.len;
            const windows = [_][2]u64{
                .{ 0, n },          .{ 0, 0 },                                       .{ 0, n -| 1 },
                .{ @min(1, n), n }, .{ n, n },                                       .{ 2, 1 },
                .{ 0, n + 1 },      .{ std.math.maxInt(u64), std.math.maxInt(u64) },
            };
            for (windows) |window| {
                self.arguments.clearRetainingCapacity();
                try putBlob(a, &self.arguments, origin, bytes);
                try putWord(a, &self.arguments, window[0]);
                try putWord(a, &self.arguments, window[1]);
                self.expected.clearRetainingCapacity();
                const failed = switch (sliceExpected(target, bytes, window[0], window[1])) {
                    .value => |value| failed: {
                        try putBlob(a, &self.expected, self.typing.result, value);
                        break :failed false;
                    },
                    .fault => |fault| failed: {
                        try self.expected.append(a, @intCast(@backingInt(fault)));
                        break :failed true;
                    },
                };
                try self.visitor.case(self.arguments.items, .{
                    .failed = failed,
                    .bytes = self.expected.items,
                });
            }
        }

        fn spans(self: *Self) !void {
            const origin = self.typing.operands[0];
            const shape = catalog[@intCast(origin)];
            const text = shape == .text or shape == .bounded_text;
            const blob = try self.allocator.alloc(u8, span_lengths[span_lengths.len - 1]);
            defer self.allocator.free(blob);
            for (blob, 0..) |*byte, index| byte.* = if (text)
                'a' + @as(u8, @intCast(index % 26))
            else
                @truncate(index *% 37 +% 11);
            var class: [33]u8 = undefined;
            for (span_lengths) |length| for (class_lengths, 0..) |class_length, variant| {
                for (class[0..class_length], 0..) |*byte, index| byte.* = if (variant % 2 == 0)
                    0xff
                else
                    @truncate((index *% 29 +% 0x5a) ^ 0xa5);
                try self.spanWindows(blob[0..length], class[0..class_length]);
            };
        }

        fn spanWindows(self: *Self, content: []const u8, members: []const u8) !void {
            const a = self.allocator;
            const origin = self.typing.operands[0];
            const class_schema = self.typing.operands[3];
            if (!admits(origin, content) or !admits(class_schema, members)) return;
            const n: u64 = content.len;
            const positions = [_]u64{ 0, n -| 1, n, n + 1, 1 << 32, std.math.maxInt(u64) };
            for (positions) |start| for (positions) |limit| {
                if (content.len > exhaustive_span_length and start != limit -| 1 and start != 0)
                    continue;
                self.arguments.clearRetainingCapacity();
                try putBlob(a, &self.arguments, origin, content);
                try putWord(a, &self.arguments, start);
                try putWord(a, &self.arguments, limit);
                try putBlob(a, &self.arguments, class_schema, members);
                self.expected.clearRetainingCapacity();
                try putWord(a, &self.expected, spanExpected(content, start, limit, members));
                try self.visitor.case(self.arguments.items, .{
                    .failed = false,
                    .bytes = self.expected.items,
                });
            };
        }
    };
}
