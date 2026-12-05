// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const Author = @import("../semantic/author.zig").Author;
const natives = @import("natives.zig");
const Id = data.program.Id;
const Case = std.meta.Elem(@FieldType(@FieldType(source.ast.Term, "match_sum"), "cases"));

pub const effect_identity = "kosmos.compiled.natives/list";

pub fn image(allocator: std.mem.Allocator, kind: natives.Kind) ![]u8 {
    var b = source.Builder.init(allocator);
    defer b.deinit();
    const e = try Author.init(&b);
    const entry = switch (kind) {
        .highest_bit, .highest_bit_loop => try highestBit(e),
        .list_reverse => try listReverse(e),
    };
    var lowered = try source.lower(allocator, b.module(entry, e.unit));
    defer lowered.deinit();
    return lowered.encode(allocator);
}

fn highestBit(e: Author) !Id {
    const b = e.b;
    const highest = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const loop = try b.declare(&.{ e.integer, e.integer }, e.integer, &.{}, &.{});
    const x = try e.param(loop, 0);
    const bit = try e.param(loop, 1);
    const two = try b.constant(u64, 2);
    try b.define(loop, try e.when(
        try e.binary(.less, e.one, x),
        try e.call(loop, &.{
            try e.binary(.integer_div, x, two),
            try e.binary(.integer_mul, bit, two),
        }),
        try b.pure(bit),
    ));
    const value = try e.param(highest, 0);
    try b.define(highest, try e.when(
        try e.binary(.equal, value, e.zero),
        try b.pure(e.zero),
        try e.call(loop, &.{ value, e.one }),
    ));
    const tail = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const next = try e.binary(.integer_add, try e.param(tail, 0), e.one);
    try b.define(tail, try e.call(highest, &.{next}));
    const entry = try b.declare(&.{e.integer}, e.integer, &.{}, &.{});
    const first = try b.variable(e.integer);
    const second = try b.variable(e.integer);
    const third = try b.variable(e.integer);
    const shifted = try e.binary(.integer_add, try b.reference(first), e.one);
    const sum = try e.binary(.integer_add, try b.reference(second), try b.reference(third));
    try b.define(entry, try b.bind(
        first,
        try e.call(highest, &.{try e.param(entry, 0)}),
        try b.bind(second, try e.call(tail, &.{shifted}), try b.bind(
            third,
            try e.call(loop, &.{ try b.reference(first), e.one }),
            try b.pure(sum),
        )),
    ));
    return entry;
}

const List = struct { list: Id, pair: Id, byte: Id };

fn listSchemas(e: Author) !List {
    const b = e.b;
    const list = try b.reserveSchema();
    const byte = try b.scalar(u8);
    const pair = try b.schema(.{ .product = &.{ byte, list } });
    try b.defineSchema(list, .{ .sum = &.{ e.unit, pair } });
    return .{ .list = list, .pair = pair, .byte = byte };
}

fn match(e: Author, value: Id, cases: []const Case) !Id {
    return e.b.term(.{ .match_sum = .{ .value = value, .cases = cases } });
}

fn listReverse(e: Author) !Id {
    const b = e.b;
    const s = try listSchemas(e);
    const loop = try b.declare(&.{ s.list, s.list }, s.list, &.{}, &.{});
    const nil = try b.variable(e.unit);
    const cons = try b.variable(s.pair);
    const cell = try b.reference(cons);
    const acc = try e.param(loop, 1);
    const head = try e.field(cell, 0);
    const prepended = try e.variant(s.list, 1, try e.tuple(s.pair, &.{ head, acc }));
    try b.define(loop, try match(e, try e.param(loop, 0), &.{
        .{ .variable = nil, .body = try b.pure(acc) },
        .{ .variable = cons, .body = try e.call(loop, &.{ try e.field(cell, 1), prepended }) },
    }));
    const reverse = try b.declare(&.{s.list}, s.list, &.{}, &.{});
    const empty = try e.variant(s.list, 0, e.unit_value);
    try b.define(reverse, try e.call(loop, &.{ try e.param(reverse, 0), empty }));
    const forget = try b.declare(&.{s.list}, s.list, &.{}, &.{});
    try b.define(forget, try b.pure(try e.variant(s.list, 0, e.unit_value)));
    const effect = try b.effect(.{
        .identity = effect_identity,
        .payload = e.integer,
        .result = s.list,
    });
    const both = try b.schema(.{ .product = &.{ s.list, s.list } });
    const entry = try b.declare(&.{e.integer}, both, &.{effect}, &.{});
    const count = try e.param(entry, 0);
    const asked = try b.term(.{ .perform = .{ .effect = effect, .payload = count } });
    const received = try b.variable(s.list);
    const once = try b.variable(s.list);
    const cleared = try b.variable(s.list);
    const twice = try b.variable(s.list);
    const pair = try e.tuple(both, &.{ try b.reference(twice), try b.reference(received) });
    const reversed = try b.bind(
        once,
        try e.call(reverse, &.{try b.reference(received)}),
        try b.bind(twice, try e.call(reverse, &.{try b.reference(once)}), try b.pure(pair)),
    );
    const nil_value = try e.variant(s.list, 0, e.unit_value);
    const kept = try b.bind(cleared, try e.call(forget, &.{nil_value}), reversed);
    try b.define(entry, try b.bind(received, asked, kept));
    return entry;
}

pub fn listBytes(out: *std.ArrayList(u8), allocator: std.mem.Allocator, values: []const u8) !void {
    for (values) |value| try out.appendSlice(allocator, &.{ 1, value });
    try out.append(allocator, 0);
}

const integers = [_]u64{
    0,       1,             2,       3,             4,                        5,
    7,       8,             255,     256,           1 << 31,                  (1 << 32) - 1,
    1 << 62, (1 << 62) + 1, 1 << 63, (1 << 63) + 1, std.math.maxInt(u64) - 1, std.math.maxInt(u64),
};

pub fn corpusLength(kind: natives.Kind) usize {
    return switch (kind) {
        .highest_bit => integers.len,
        .highest_bit_loop => integers.len * integers.len,
        .list_reverse => natives_list_length_max + 1,
    };
}

const natives_list_length_max = @import("natives_list_reverse.zig").nodes_max + 6;

pub fn input(
    kind: natives.Kind,
    index: usize,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
) !void {
    switch (kind) {
        .highest_bit => try out.appendSlice(allocator, &std.mem.toBytes(integers[index])),
        .highest_bit_loop => {
            const x = integers[index / integers.len];
            const bit = integers[index % integers.len];
            try out.appendSlice(allocator, &std.mem.toBytes(x));
            try out.appendSlice(allocator, &std.mem.toBytes(bit));
        },
        .list_reverse => {
            var values: [natives_list_length_max]u8 = undefined;
            for (values[0..index], 0..) |*value, k| value.* = @truncate(k *% 37 +% index);
            try listBytes(out, allocator, values[0..index]);
        },
    }
}
