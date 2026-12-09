const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const utf8 = @import("utf8.zig");
const projection = @import("projection.zig");
const base = @import("../base/session.zig");
const Author = @import("author.zig").Author;
const a = std.testing.allocator;

const alphabet = [_]u8{
    0x00, 0x41, 0x7f, 0x80, 0x8f, 0x90, 0x9f, 0xa0, 0xbf, 0xc0, 0xc1, 0xc2, 0xdf,
    0xe0, 0xe1, 0xec, 0xed, 0xee, 0xef, 0xf0, 0xf1, 0xf3, 0xf4, 0xf5, 0xff,
};

const Windows = struct { all: []const u8, width: u64, expected: []const u8 };
const Window = struct { input: []const u8, start: u64, end: u64 };

fn prepare(module: source.Module) !base.Prepared {
    var diagnostic: source.Diagnostic = .{};
    var compiled = try source.lowerObserved(a, module, .{ .diagnostic = &diagnostic });
    defer compiled.deinit();
    const image = try compiled.encode(a);
    defer a.free(image);
    return base.Prepared.init(a, image);
}

fn prepareWindows() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const valid = try utf8.define(&b);
    const bytes = try b.schema(.bytes);
    const scan = try b.declare(&.{ bytes, e.integer, bytes, e.integer }, e.integer, &.{}, &.{});
    const entry = try b.declare(&.{ bytes, e.integer, bytes }, e.integer, &.{}, &.{});
    const all = try e.param(scan, 0);
    const width = try e.param(scan, 1);
    const expected = try e.param(scan, 2);
    const index = try e.param(scan, 3);
    const count = try b.primitive(e.integer, .blob_length, &.{expected}, 0);
    const start = try e.binary(.integer_mul, index, width);
    const actual = try e.call(valid, &.{ all, start, try e.binary(.integer_add, start, width) });
    const answered = try b.variable(e.boolean);
    const wanted = try e.payload(try b.primitive(
        try b.schema(.{ .sum = &.{ e.unit, try b.scalar(u8) } }),
        .blob_byte,
        &.{ expected, index },
        0,
    ), 1);
    const agree = try e.binary(.equal, try b.reference(answered), try e.binary(
        .equal,
        wanted,
        try b.constant(u8, 1),
    ));
    const following = try e.binary(.integer_add, index, e.one);
    const next = try e.call(scan, &.{ all, width, expected, following });
    try b.define(scan, try e.when(try e.binary(.equal, index, count), try b.pure(index), try b.bind(
        answered,
        actual,
        try e.when(agree, next, try b.pure(index)),
    )));
    try b.define(entry, try e.call(scan, &.{
        try e.param(entry, 0), try e.param(entry, 1), try e.param(entry, 2), e.zero,
    }));
    return prepare(b.module(entry, e.unit));
}

fn prepareWindow() !base.Prepared {
    var b = source.Builder.init(a);
    defer b.deinit();
    const e = try Author.init(&b);
    const valid = try utf8.define(&b);
    const bytes = try b.schema(.bytes);
    const entry = try b.declare(&.{ bytes, e.integer, e.integer }, e.boolean, &.{}, &.{});
    try b.define(entry, try e.call(valid, &.{
        try e.param(entry, 0), try e.param(entry, 1), try e.param(entry, 2),
    }));
    return prepare(b.module(entry, e.unit));
}

fn run(comptime Result: type, prepared: *const base.Prepared, input: anytype) !Result {
    const arguments = try projection.encode(@TypeOf(input), a, input);
    defer a.free(arguments);
    var session = try base.Session.start(a, prepared, arguments, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    try std.testing.expect(outcome == .completed);
    var decoded = try projection.decode(Result, a, try session.bytes(&outcome.completed));
    defer decoded.deinit();
    return decoded.value;
}

fn windows(width: usize) !struct { all: []u8, expected: []u8 } {
    const count = std.math.pow(usize, alphabet.len, width);
    const all = try a.alloc(u8, count * width);
    errdefer a.free(all);
    const expected = try a.alloc(u8, count);
    errdefer a.free(expected);
    for (0..count) |index| {
        var rest = index;
        const window = all[index * width ..][0..width];
        for (window) |*byte| {
            byte.* = alphabet[rest % alphabet.len];
            rest /= alphabet.len;
        }
        expected[index] = @intFromBool(std.unicode.utf8ValidateSlice(window));
    }
    return .{ .all = all, .expected = expected };
}

test "authored UTF-8 predicate on base equals the standard validator up to four bytes" {
    var prepared = try prepareWindows();
    defer prepared.deinit();
    for (0..5) |width| {
        const generated = try windows(width);
        defer a.free(generated.all);
        defer a.free(generated.expected);
        const agreed = try run(u64, &prepared, Windows{
            .all = generated.all,
            .width = width,
            .expected = generated.expected,
        });
        try std.testing.expectEqual(@as(u64, generated.expected.len), agreed);
    }
}

test "authored UTF-8 predicate answers false outside its window instead of failing" {
    var prepared = try prepareWindow();
    defer prepared.deinit();
    const text = "a\xc3\xa9";
    const cases = [_]struct { window: Window, valid: bool }{
        .{ .window = .{ .input = text, .start = 0, .end = 3 }, .valid = true },
        .{ .window = .{ .input = text, .start = 3, .end = 3 }, .valid = true },
        .{ .window = .{ .input = text, .start = 0, .end = 2 }, .valid = false },
        .{ .window = .{ .input = text, .start = 2, .end = 3 }, .valid = false },
        .{ .window = .{ .input = text, .start = 2, .end = 1 }, .valid = false },
        .{ .window = .{ .input = text, .start = 0, .end = 4 }, .valid = false },
        .{ .window = .{ .input = text, .start = 4, .end = 4 }, .valid = false },
        .{ .window = .{ .input = text, .start = std.math.maxInt(u64), .end = 3 }, .valid = false },
        .{ .window = .{ .input = "", .start = 0, .end = std.math.maxInt(u64) }, .valid = false },
    };
    for (cases) |case|
        try std.testing.expectEqual(case.valid, try run(bool, &prepared, case.window));
}
