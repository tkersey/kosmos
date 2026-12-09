//! Total structural equality for ordinary projected records, authored as Horos
//! data algorithms. Reference IDs are compared, never dereferenced or merged.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;

pub fn define(comptime T: type, b: *source.Builder) source.Error!Id {
    return Equality(T).define(b);
}

const Case = std.meta.Elem(@FieldType(@FieldType(source.ast.Term, "match_sum"), "cases"));

const Form = enum { unit, scalar, enumeration, product, sum, optional, array, bytes, sequence };

const Child = struct {
    schema: projection.Lowering,
    define: *const fn (*source.Builder) source.Error!Id,
};

const Shape = struct {
    record: []const u8,
    form: Form,
    schema: projection.Lowering,
    length: usize,
    children: []const Child,
};

const Lookup = struct {
    record: []const u8,
    schema: Id,
};

fn Equality(comptime T: type) type {
    _ = data.schema.native.info(T);
    return struct {
        const shape = shapeOf(T);
        fn define(b: *source.Builder) source.Error!Id {
            var cases: [if (shape.form == .sum) shape.children.len else 0]Case = undefined;
            return defineShape(b, &shape, &cases);
        }
    };
}

fn formOf(comptime T: type) Form {
    return switch (@typeInfo(T)) {
        .void => .unit,
        .bool, .int => .scalar,
        .@"enum" => .enumeration,
        .@"struct" => .product,
        .@"union" => .sum,
        .optional => .optional,
        .array => .array,
        .pointer => |info| if (info.size != .slice)
            @compileError("projected records contain only slices")
        else if (info.child == u8) .bytes else .sequence,
        else => @compileError("not an ordinary record: " ++ @typeName(T)),
    };
}

fn childTypes(comptime T: type, comptime form: Form) []const type {
    return switch (form) {
        .unit, .scalar, .enumeration, .bytes => &.{},
        .product => @typeInfo(T).@"struct".field_types,
        .sum => @typeInfo(T).@"union".field_types,
        .optional => &.{@typeInfo(T).optional.child},
        .array => &.{@typeInfo(T).array.child},
        .sequence => &.{@typeInfo(T).pointer.child},
    };
}

fn shapeOf(comptime T: type) Shape {
    const form = comptime formOf(T);
    const types = comptime childTypes(T, form);
    const children = comptime blk: {
        var result: [types.len]Child = undefined;
        for (types, &result) |Field, *child| child.* = .{
            .schema = projection.lowering(Field),
            .define = Equality(Field).define,
        };
        break :blk result;
    };
    return .{
        .record = @typeName(T),
        .form = form,
        .schema = projection.lowering(T),
        .length = if (form == .array) @typeInfo(T).array.len else 0,
        .children = &children,
    };
}

fn defineShape(b: *source.Builder, shape: *const Shape, cases: []Case) source.Error!Id {
    const schema = try shape.schema(b);
    const cache = try b.specialization(Id, "kosmos.semantic.record-equal/2", Lookup{
        .record = shape.record,
        .schema = schema,
    });
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const entry = try b.declare(&.{ schema, schema }, e.boolean, &.{}, &.{});
    const left = try e.param(entry, 0);
    const right = try e.param(entry, 1);
    const yes = try b.pure(try b.constant(bool, true));
    const no = try b.pure(try b.constant(bool, false));
    const body = switch (shape.form) {
        .unit => yes,
        .scalar => try b.pure(try e.binary(.equal, left, right)),
        .enumeration => try b.pure(try e.binary(.equal, try b.primitive(
            try b.scalar(u32),
            .enum_tag,
            &.{left},
            0,
        ), try b.primitive(try b.scalar(u32), .enum_tag, &.{right}, 0))),
        .product => try structure(shape.children, b, e, left, right, yes, no),
        .sum => try unionRecord(shape.children, cases, b, e, left, right, no),
        .optional => try optionalRecord(shape.children[0], b, e, left, right, yes, no),
        .array => try arrayRecord(shape.children[0], shape.length, b, e, left, right, yes, no),
        .bytes => try bytesRecord(b, e, left, right),
        .sequence => try sliceRecord(shape.children[0], b, e, schema, entry, .{
            .left = left,
            .right = right,
            .yes = yes,
            .no = no,
        }),
    };
    try b.define(entry, body);
    return cache.finish(b, entry);
}

fn structure(
    children: []const Child,
    b: *source.Builder,
    e: Author,
    left: Id,
    right: Id,
    yes: Id,
    no: Id,
) source.Error!Id {
    var next = yes;
    for (0..children.len) |reverse| {
        const i = children.len - 1 - reverse;
        const same = try b.variable(e.boolean);
        next = try b.bind(same, try e.call(try children[i].define(b), &.{
            try e.field(left, i), try e.field(right, i),
        }), try e.when(try b.reference(same), next, no));
    }
    return next;
}

fn unionRecord(
    children: []const Child,
    cases: []Case,
    b: *source.Builder,
    e: Author,
    left: Id,
    right: Id,
    no: Id,
) source.Error!Id {
    for (children, cases, 0..) |child, *case, i| {
        const variable = try b.variable(try child.schema(b));
        case.* = .{ .variable = variable, .body = try e.call(try child.define(b), &.{
            try b.reference(variable), try e.payload(right, i),
        }) };
    }
    const same_tag = try e.binary(.equal, try b.primitive(
        e.integer,
        .variant_tag,
        &.{left},
        0,
    ), try b.primitive(e.integer, .variant_tag, &.{right}, 0));
    return try e.when(same_tag, try b.term(.{
        .match_sum = .{ .value = left, .cases = cases },
    }), no);
}

fn optionalRecord(
    child: Child,
    b: *source.Builder,
    e: Author,
    left: Id,
    right: Id,
    yes: Id,
    no: Id,
) source.Error!Id {
    const same_tag = try e.binary(.equal, try b.primitive(
        e.integer,
        .variant_tag,
        &.{left},
        0,
    ), try b.primitive(e.integer, .variant_tag, &.{right}, 0));
    const empty = try e.binary(.equal, try b.primitive(
        e.integer,
        .variant_tag,
        &.{left},
        0,
    ), e.zero);
    return try e.when(
        same_tag,
        try e.when(
            empty,
            yes,
            try e.call(
                try child.define(b),
                &.{ try e.payload(left, 1), try e.payload(right, 1) },
            ),
        ),
        no,
    );
}

fn arrayRecord(
    child: Child,
    length: usize,
    b: *source.Builder,
    e: Author,
    left: Id,
    right: Id,
    yes: Id,
    no: Id,
) source.Error!Id {
    var next = yes;
    for (0..length) |reverse| {
        const at = try b.constant(u64, length - 1 - reverse);
        const same = try b.variable(e.boolean);
        next = try b.bind(same, try e.call(try child.define(b), &.{
            try e.required(left, at), try e.required(right, at),
        }), try e.when(try b.reference(same), next, no));
    }
    return next;
}

fn bytesRecord(b: *source.Builder, e: Author, left: Id, right: Id) source.Error!Id {
    const compared = try b.primitive(
        try b.scalar(i8),
        .blob_compare,
        &.{ left, right },
        0,
    );
    return try b.pure(try e.binary(.equal, compared, try b.constant(i8, 0)));
}

const Operands = struct { left: Id, right: Id, yes: Id, no: Id };

fn sliceRecord(
    child: Child,
    b: *source.Builder,
    e: Author,
    schema: Id,
    entry: Id,
    operands: Operands,
) source.Error!Id {
    const left = operands.left;
    const right = operands.right;
    const element = try child.schema(b);
    const pair = try b.schema(.{ .product = &.{ element, schema } });
    const option = try b.schema(.{ .sum = &.{ e.unit, pair } });
    const lhs = try b.variable(option);
    const rhs = try b.variable(option);
    const l = try b.reference(lhs);
    const r = try b.reference(rhs);
    const lp = try e.payload(l, 1);
    const rp = try e.payload(r, 1);
    const same = try b.variable(e.boolean);
    const next = try e.call(entry, &.{ try e.field(lp, 1), try e.field(rp, 1) });
    const elements = try b.bind(same, try e.call(try child.define(b), &.{
        try e.field(lp, 0), try e.field(rp, 0),
    }), try e.when(try b.reference(same), next, operands.no));
    const same_tag = try e.binary(
        .equal,
        try b.primitive(e.integer, .variant_tag, &.{l}, 0),
        try b.primitive(e.integer, .variant_tag, &.{r}, 0),
    );
    const empty = try e.binary(
        .equal,
        try b.primitive(e.integer, .variant_tag, &.{l}, 0),
        e.zero,
    );
    return try b.bind(lhs, try b.pure(
        try b.primitive(option, .sequence_pop, &.{left}, 0),
    ), try b.bind(rhs, try b.pure(try b.primitive(
        option,
        .sequence_pop,
        &.{right},
        0,
    )), try e.when(same_tag, try e.when(empty, operands.yes, elements), operands.no)));
}
