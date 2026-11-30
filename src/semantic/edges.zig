//! Simultaneous edge assignment over prepared edge rows, authored in Horos.
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const machines = @import("machine.zig");
const tables = @import("table.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;
const ir = data.activation;
const g = data.graph;

pub const Definition = struct {
    assign: Id,
    collect: Id,
    write: Id,
};

pub fn field(e: Author, value: Id, comptime T: type, comptime name: []const u8) Error!Id {
    return e.field(value, machines.index(T, name));
}
pub fn code(e: Author, program: Id) Error!Id {
    return field(e, program, projection.Program, "code");
}
pub fn block(e: Author, program: Id, id: Id) Error!Id {
    return e.required(try field(e, try code(e, program), ir.Program, "blocks"), id);
}
pub fn function(e: Author, program: Id, id: Id) Error!Id {
    return e.required(try field(e, try code(e, program), ir.Program, "functions"), id);
}
pub fn prepared(e: Author, program: Id) Error!Id {
    return field(e, program, projection.PlannedProgram, "prepared");
}
pub fn exit(e: Author, program: Id, id: Id) Error!Id {
    return e.required(try field(e, try prepared(e, program), projection.Prepared, "exits"), id);
}
pub fn exitEdge(e: Author, program: Id, id: Id, ordinal: Id) Error!Id {
    return e.required(try field(e, try exit(e, program, id), projection.Exit, "edges"), ordinal);
}

// A sequence cursor is ordinary source data, not a native traversal callback.
const Cursor = struct {
    expression: Id,
    nil: Id,
    pair: Id,
    head: Id,
    rest: Id,
    fn init(e: Author, input: Id) Error!Cursor {
        const b = e.b;
        const schema = b.values.items[@intCast(input)].schema;
        const element = b.schemas.items[@intCast(schema)].seq;
        const parts = try b.schema(.{ .product = &.{ element, schema } });
        const optional = try b.schema(.{ .sum = &.{ e.unit, parts } });
        const pair = try b.variable(parts);
        return .{ .expression = try b.primitive(
            optional,
            .sequence_pop,
            &.{input},
            0,
        ), .nil = try b.variable(e.unit), .pair = pair, .head = try e.field(try b.reference(
            pair,
        ), 0), .rest = try e.field(try b.reference(
            pair,
        ), 1) };
    }
    fn match(c: Cursor, e: Author, empty: Id, present: Id) Error!Id {
        return e.b.term(
            .{
                .match_sum = .{
                    .value = c.expression,
                    .cases = &.{
                        .{ .variable = c.nil, .body = empty },
                        .{ .variable = c.pair, .body = present },
                    },
                },
            },
        );
    }
};

pub fn define(b: *source.Builder, m: machines.Definition) Error!Definition {
    const cache = try b.specialization(Definition, "kosmos.semantic.edges/1", m.schema);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const row = try projection.schema(projection.Edge, b);
    const value = try projection.schema(g.Value, b);
    const maybe_value = try projection.schema(?g.Value, b);
    const ids = try projection.schema([]const Id, b);
    const values = try projection.schema([]const g.Value, b);
    const assignments = try projection.schema([]const ir.Assignment, b);
    const binding = try b.schema(.{ .product = &.{ e.integer, m.frames.slot } });
    const bindings = try tables.define(b, binding);
    const d: Definition = .{
        .assign = try b.declare(&.{
            m.program, m.frames.schema, row, maybe_value,
        }, m.frames.schema, &.{}, &.{}),
        .collect = try b.declare(&.{ m.frames.schema, ids }, values, &.{}, &.{}),
        .write = try b.declare(&.{ m.frames.schema, ids, values }, m.frames.schema, &.{}, &.{}),
    };
    const gather = try b.declare(&.{
        m.frames.schema, assignments, maybe_value, bindings.table,
    }, bindings.table, &.{}, &.{});
    try emitGather(m, e, binding, bindings, gather);
    const clear = try b.declare(&.{ m.frames.schema, ids }, m.frames.schema, &.{}, &.{});
    try emitClear(m, e, clear);
    const write_bindings = try b.declare(&.{
        m.frames.schema, bindings.sequence,
    }, m.frames.schema, &.{}, &.{});
    try emitWriteBindings(m, e, write_bindings);
    try emitAssign(m, e, bindings, d, gather, clear, write_bindings);
    try emitLoop(m, e, value, ids, d);
    try emitWrite(m, e, d);
    return cache.finish(b, d);
}

fn emitGather(
    m: machines.Definition,
    e: Author,
    binding: Id,
    bindings: tables.Definition,
    gather: Id,
) Error!void {
    const frame = try e.param(gather, 0);
    const cursor = try Cursor.init(e, try e.param(gather, 1));
    const returned = try e.param(gather, 2);
    const prior = try e.param(gather, 3);
    const destination = try e.field(cursor.head, 0);
    const source_value = try e.field(cursor.head, 1);
    const selected = try e.b.variable(m.frames.slot);
    const next = try e.b.variable(bindings.table);
    const slot = try e.b.variable(e.integer);
    const unit = try e.b.variable(e.unit);
    const select = try e.b.term(.{ .match_sum = .{ .value = source_value, .cases = &.{
        .{ .variable = slot, .body = try e.call(
            m.frames.take,
            &.{ frame, try e.b.reference(slot) },
        ) },
        .{ .variable = unit, .body = try e.b.pure(
            try e.variant(m.frames.slot, 1, try e.payload(returned, 1)),
        ) },
    } } });
    const append = try e.b.bind(
        selected,
        select,
        try e.b.bind(
            next,
            try e.call(
                bindings.append,
                &.{ prior, try e.tuple(binding, &.{
                    destination,
                    try e.b.reference(selected),
                }) },
            ),
            try e.call(gather, &.{ frame, cursor.rest, returned, try e.b.reference(next) }),
        ),
    );
    try e.b.define(gather, try cursor.match(e, try e.b.pure(prior), append));
}

fn emitClear(m: machines.Definition, e: Author, clear: Id) Error!void {
    const frame = try e.param(clear, 0);
    const cursor = try Cursor.init(e, try e.param(clear, 1));
    const changed = try e.b.variable(m.frames.schema);
    try e.b.define(clear, try cursor.match(e, try e.b.pure(frame), try e.b.bind(
        changed,
        try e.call(m.frames.clear, &.{ frame, cursor.head }),
        try e.call(clear, &.{ try e.b.reference(changed), cursor.rest }),
    )));
}

fn emitWriteBindings(m: machines.Definition, e: Author, write_bindings: Id) Error!void {
    const frame = try e.param(write_bindings, 0);
    const cursor = try Cursor.init(e, try e.param(write_bindings, 1));
    const changed = try e.b.variable(m.frames.schema);
    try e.b.define(
        write_bindings,
        try cursor.match(
            e,
            try e.b.pure(frame),
            try e.b.bind(
                changed,
                try e.call(
                    m.frames.put,
                    &.{ frame, try e.field(cursor.head, 0), try e.field(cursor.head, 1) },
                ),
                try e.call(write_bindings, &.{
                    try e.b.reference(changed),
                    cursor.rest,
                }),
            ),
        ),
    );
}

fn emitAssign(
    m: machines.Definition,
    e: Author,
    bindings: tables.Definition,
    d: Definition,
    gather: Id,
    clear: Id,
    write_bindings: Id,
) Error!void {
    const program = try e.param(d.assign, 0);
    const frame = try e.param(d.assign, 1);
    const row = try e.param(d.assign, 2);
    const target = try block(e, program, try field(e, row, projection.Edge, "block"));
    const fn_code = try function(e, program, try field(e, target, ir.Block, "function"));
    const collected = try e.b.variable(bindings.table);
    const materialized = try e.b.variable(bindings.sequence);
    const cleared = try e.b.variable(m.frames.schema);
    const scoped = try e.b.variable(m.frames.schema);
    const written = try e.b.variable(m.frames.schema);
    const pruned = try e.b.variable(m.frames.schema);
    var body = try e.b.bind(pruned, try e.call(m.frames.drop, &.{
        try e.b.reference(written), try field(e, row, projection.Edge, "kill"),
    }), try e.b.pure(try e.replace(try e.b.reference(pruned), 0, e.zero)));
    body = try e.b.bind(written, try e.call(write_bindings, &.{
        try e.b.reference(scoped), try e.b.reference(materialized),
    }), body);
    body = try e.b.bind(scoped, try e.call(m.frames.scope, &.{
        try e.b.reference(cleared),
        try field(e, fn_code, ir.Function, "custody"),
        try field(e, target, ir.Block, "custody"),
    }), body);
    body = try e.b.bind(cleared, try e.call(clear, &.{
        frame, try field(e, row, projection.Edge, "clear"),
    }), body);
    body = try e.b.bind(materialized, try e.call(
        bindings.to_sequence,
        &.{try e.b.reference(collected)},
    ), body);
    try e.b.define(d.assign, try e.b.bind(collected, try e.call(gather, &.{
        frame,
        try field(e, row, projection.Edge, "moves"),
        try e.param(d.assign, 3),
        try bindings.empty(e.b),
    }), body));
}

fn emitLoop(m: machines.Definition, e: Author, value: Id, ids: Id, d: Definition) Error!void {
    const output = try tables.define(e.b, value);
    const loop = try e.b.declare(&.{
        m.frames.schema, ids, output.table,
    }, output.table, &.{}, &.{});
    const frame = try e.param(loop, 0);
    const cursor = try Cursor.init(e, try e.param(loop, 1));
    const prior = try e.param(loop, 2);
    const selected = try e.b.variable(value);
    const appended = try e.b.variable(output.table);
    try e.b.define(loop, try cursor.match(e, try e.b.pure(prior), try e.b.bind(selected, try e.call(
        m.frames.read,
        &.{ frame, cursor.head },
    ), try e.b.bind(appended, try e.call(
        output.append,
        &.{ prior, try e.b.reference(selected) },
    ), try e.call(loop, &.{
        frame,
        cursor.rest,
        try e.b.reference(appended),
    })))));
    const collected = try e.b.variable(output.table);
    try e.b.define(d.collect, try e.b.bind(collected, try e.call(loop, &.{
        try e.param(d.collect, 0), try e.param(d.collect, 1), try output.empty(e.b),
    }), try e.call(output.to_sequence, &.{try e.b.reference(collected)})));
}

fn emitWrite(m: machines.Definition, e: Author, d: Definition) Error!void {
    const frame = try e.param(d.write, 0);
    const slots = try Cursor.init(e, try e.param(d.write, 1));
    const args = try Cursor.init(e, try e.param(d.write, 2));
    const changed = try e.b.variable(m.frames.schema);
    try e.b.define(
        d.write,
        try slots.match(
            e,
            try e.b.pure(frame),
            try args.match(
                e,
                try e.fail(),
                try e.b.bind(
                    changed,
                    try e.call(m.frames.write, &.{ frame, slots.head, args.head }),
                    try e.call(d.write, &.{ try e.b.reference(changed), slots.rest, args.rest }),
                ),
            ),
        ),
    );
}
