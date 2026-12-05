const data = @import("horos_data");
const source = @import("horos").source;
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;

const Range = struct { low: u8, high: u8 };
const continuation: Range = .{ .low = 0x80, .high = 0xbf };

const Scan = struct {
    e: Author,
    function: Id,
    input: Id,
    at: Id,
    end: Id,

    fn rejected(self: Scan) Error!Id {
        return self.e.b.pure(try self.e.b.constant(bool, false));
    }

    fn byte(self: Scan, offset: u64) Error!Id {
        const b = self.e.b;
        const position = if (offset == 0)
            self.at
        else
            try self.e.binary(.integer_add, self.at, try b.constant(u64, offset));
        const octet = try b.scalar(u8);
        const optional = try b.schema(.{ .sum = &.{ self.e.unit, octet } });
        return self.e.payload(try b.primitive(
            optional,
            .blob_byte,
            &.{ self.input, position },
            0,
        ), 1);
    }

    fn below(self: Scan, value: Id, bound: u8) Error!Id {
        return self.e.binary(.less, value, try self.e.b.constant(u8, bound));
    }

    fn within(self: Scan, offset: u64, range: Range, accepted: Id) Error!Id {
        const value = try self.byte(offset);
        const above = try self.e.binary(.less, try self.e.b.constant(u8, range.high), value);
        return self.e.when(
            try self.below(value, range.low),
            try self.rejected(),
            try self.e.when(above, try self.rejected(), accepted),
        );
    }

    fn sequence(self: Scan, comptime width: u64, second: Range) Error!Id {
        const e = self.e;
        const next = try e.binary(.integer_add, self.at, try e.b.constant(u64, width));
        var accepted = try e.call(self.function, &.{ self.input, next, self.end });
        var offset: u64 = width - 1;
        while (offset != 0) : (offset -= 1)
            accepted = try self.within(offset, if (offset == 1) second else continuation, accepted);
        const room = try e.binary(.integer_sub, self.end, self.at);
        return e.when(
            try e.binary(.less, room, try e.b.constant(u64, width)),
            try self.rejected(),
            accepted,
        );
    }

    fn leading(self: Scan) Error!Id {
        const e = self.e;
        const first = try self.byte(0);
        const ascii = try e.call(self.function, &.{
            self.input,
            try e.binary(.integer_add, self.at, e.one),
            self.end,
        });
        const choices = [_]struct { bound: u8, term: Id }{
            .{ .bound = 0x80, .term = ascii },
            .{ .bound = 0xc2, .term = try self.rejected() },
            .{ .bound = 0xe0, .term = try self.sequence(2, continuation) },
            .{ .bound = 0xe1, .term = try self.sequence(3, .{ .low = 0xa0, .high = 0xbf }) },
            .{ .bound = 0xed, .term = try self.sequence(3, continuation) },
            .{ .bound = 0xee, .term = try self.sequence(3, .{ .low = 0x80, .high = 0x9f }) },
            .{ .bound = 0xf0, .term = try self.sequence(3, continuation) },
            .{ .bound = 0xf1, .term = try self.sequence(4, .{ .low = 0x90, .high = 0xbf }) },
            .{ .bound = 0xf4, .term = try self.sequence(4, continuation) },
            .{ .bound = 0xf5, .term = try self.sequence(4, .{ .low = 0x80, .high = 0x8f }) },
        };
        var decision = try self.rejected();
        var index: usize = choices.len;
        while (index != 0) {
            index -= 1;
            const choice = choices[index];
            decision = try e.when(try self.below(first, choice.bound), choice.term, decision);
        }
        return decision;
    }
};

pub fn define(b: *source.Builder) Error!Id {
    const cache = try b.specialization(Id, "kosmos.semantic.utf8/1", 0);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const bytes = try b.schema(.bytes);
    const parameters = [_]Id{ bytes, e.integer, e.integer };
    const scan_function = try b.declare(&parameters, e.boolean, &.{}, &.{});
    const valid = try b.declare(&parameters, e.boolean, &.{}, &.{});
    const skipped = try b.variable(e.integer);
    const scan: Scan = .{
        .e = e,
        .function = scan_function,
        .input = try e.param(scan_function, 0),
        .at = try b.reference(skipped),
        .end = try e.param(scan_function, 2),
    };
    const ascii_class: [16]u8 = @splat(0xff);
    const ascii = try e.literal([]const u8, &ascii_class);
    const span = try b.primitive(e.integer, .blob_span, &.{
        scan.input, try e.param(scan_function, 1), scan.end, ascii,
    }, 0);
    try b.define(scan_function, try b.bind(skipped, try b.pure(span), try e.when(
        try e.binary(.less, scan.at, scan.end),
        try scan.leading(),
        try b.pure(try e.binary(.equal, scan.at, scan.end)),
    )));
    const input = try e.param(valid, 0);
    const length = try b.primitive(e.integer, .blob_length, &.{input}, 0);
    try b.define(valid, try e.when(
        try e.binary(.less, length, try e.param(valid, 2)),
        try scan.rejected(),
        try e.call(scan_function, &.{ input, try e.param(valid, 1), try e.param(valid, 2) }),
    ));
    return cache.finish(b, valid);
}
