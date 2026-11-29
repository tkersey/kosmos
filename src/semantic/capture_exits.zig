const data = @import("horos_data");
const source = @import("horos").source;
const machines = @import("machine.zig");
const graphs = @import("graph.zig");
const projection = @import("projection.zig");
const control = @import("control.zig");
const edges = @import("edges.zig");
const unwind = @import("unwind.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;
const g = data.graph;

pub const Definition = struct { split: Id, attach: Id };

const Context = struct {
    e: Author,
    m: machines.Definition,
    graph: graphs.Definition,
    node: Id,
    ref: Id,
    maybe: Id,
    none: Id,
    parent: Id,
    segment: Id,

    fn read(self: Context, machine: Id, ref: Id) Error!Id {
        return self.e.call(self.graph.record, &.{ machine, ref });
    }

    fn exit(self: Context, machine: Id) Error!Id {
        return edges.field(self.e, try control.roots(self.e, self.m, machine), g.Roots, "exit");
    }

    fn some(self: Context, ref: Id) Error!Id {
        return self.e.variant(self.maybe, 1, ref);
    }

    fn same(self: Context, left: Id, right: Id) Error!Id {
        return self.e.binary(.equal, try self.e.field(left, 0), try self.e.field(right, 0));
    }

    fn absent(self: Context, ref: Id) Error!Id {
        return unwind.is(self.e, ref, 0);
    }

    fn replaceOuter(self: Context, machine: Id, ref: Id, exit_record: Id, outer: Id) Error!Id {
        const e = self.e;
        const exit_value = try e.payload(exit_record, @backingInt(g.NodeTag.exit));
        const result = try e.replace(exit_value, machines.index(g.Exit, "outer"), outer);
        return e.call(self.graph.replace, &.{
            machine, ref, try e.variant(self.node, @backingInt(g.NodeTag.exit), result),
        });
    }
};

pub fn define(b: *source.Builder, m: machines.Definition) Error!Definition {
    const e = try Author.init(b);
    const node = try projection.schema(g.Node, b);
    const ref = try projection.schema(g.NodeRef, b);
    const maybe = try projection.schema(?g.NodeRef, b);
    const ctx: Context = .{
        .e = e,
        .m = m,
        .graph = try graphs.define(b, m),
        .node = node,
        .ref = ref,
        .maybe = maybe,
        .none = try e.literal(?g.NodeRef, null),
        .parent = try b.declare(&.{node}, ref, &.{}, &.{}),
        .segment = try b.schema(.{ .product = &.{ maybe, maybe } }),
    };
    const d: Definition = .{
        .split = try b.declare(&.{ m.schema, ref, ref }, m.schema, &.{}, &.{}),
        .attach = try b.declare(&.{
            m.schema, try projection.schema(g.Capture, b), e.boolean,
        }, m.schema, &.{}, &.{}),
    };
    const walk = try b.declare(&.{ m.schema, ref, ref, maybe, maybe }, m.schema, &.{}, &.{});
    const finish = try b.declare(&.{ m.schema, maybe, maybe }, m.schema, &.{}, &.{});
    const find = try b.declare(&.{ m.schema, ref, ref }, ctx.segment, &.{}, &.{});
    try emitParent(ctx);
    try emitFinish(ctx, finish);
    try emitSplit(ctx, walk, finish);
    try b.define(d.split, try e.call(walk, &.{
        try e.param(d.split, 0),               try e.param(d.split, 1), try e.param(d.split, 2),
        try ctx.exit(try e.param(d.split, 0)), ctx.none,
    }));
    try emitFind(ctx, find);
    try emitAttach(ctx, d.attach, find);
    return d;
}

fn emitParent(ctx: Context) Error!void {
    const e = ctx.e;
    const record = try e.param(ctx.parent, 0);
    var select = try e.fail();
    inline for ([_]g.NodeTag{
        .control,   .continuation,   .attachment,      .region_scope, .protection,
        .injection, .cleanup_return, .disposal_return,
    }) |tag| {
        const payload = try e.payload(record, @backingInt(tag));
        const ref = if (tag == .injection) try e.field(payload, 0) else try e.payload(
            try edges.field(e, payload, @FieldType(g.Node, @tagName(tag)), switch (tag) {
                .attachment, .protection, .region_scope => "return_to",
                else => "parent",
            }),
            1,
        );
        select = try e.when(try unwind.is(e, record, @backingInt(tag)), try e.b.pure(ref), select);
    }
    try e.b.define(ctx.parent, select);
}

fn emitFinish(ctx: Context, finish: Id) Error!void {
    const e = ctx.e;
    const machine = try e.param(finish, 0);
    const tail = try e.param(finish, 1);
    const ambient = try e.param(finish, 2);
    const ref = try e.payload(tail, 1);
    const node = try e.b.variable(ctx.node);
    const changed = try unwind.root(e, ctx.m, machine, "exit", ambient);
    const cut = try e.b.bind(node, try ctx.read(machine, ref), try ctx.replaceOuter(
        changed,
        ref,
        try e.b.reference(node),
        ctx.none,
    ));
    try e.b.define(finish, try e.when(try ctx.absent(tail), try e.b.pure(machine), try e.when(
        try ctx.absent(ambient),
        try e.b.pure(changed),
        cut,
    )));
}

fn emitSplit(ctx: Context, walk: Id, finish: Id) Error!void {
    const e = ctx.e;
    const machine = try e.param(walk, 0);
    const cursor = try e.param(walk, 1);
    const delimiter = try e.param(walk, 2);
    const expected = try e.param(walk, 3);
    const tail = try e.param(walk, 4);
    const node = try e.b.variable(ctx.node);
    const record = try e.b.reference(node);
    const next = try e.b.variable(ctx.ref);
    const parent = try e.b.reference(next);
    const skip = try e.call(walk, &.{ machine, parent, delimiter, expected, tail });
    const frame = try e.payload(record, @backingInt(g.NodeTag.cleanup_return));
    const saved = try e.field(frame, 2);
    const exit_var = try e.b.variable(ctx.node);
    const exit_record = try e.payload(try e.b.reference(exit_var), @backingInt(g.NodeTag.exit));
    const keep = try e.b.bind(exit_var, try ctx.read(machine, saved), try e.call(walk, &.{
        machine,                                          try e.b.reference(next), delimiter,
        try edges.field(e, exit_record, g.Exit, "outer"), try ctx.some(saved),
    }));
    const match = try e.when(try ctx.same(saved, try e.payload(expected, 1)), keep, skip);
    const step = try e.b.bind(node, try ctx.read(machine, cursor), try e.b.bind(
        next,
        try e.call(ctx.parent, &.{record}),
        try e.when(
            try unwind.is(e, record, @backingInt(g.NodeTag.cleanup_return)),
            match,
            skip,
        ),
    ));
    const done = try e.call(finish, &.{ machine, tail, expected });
    try e.b.define(walk, try e.when(try ctx.absent(expected), done, try e.when(
        try ctx.same(cursor, delimiter),
        done,
        step,
    )));
}

fn emitFind(ctx: Context, find: Id) Error!void {
    const e = ctx.e;
    const machine = try e.param(find, 0);
    const cursor = try e.param(find, 1);
    const delimiter = try e.param(find, 2);
    const node = try e.b.variable(ctx.node);
    const record = try e.b.reference(node);
    const next = try e.b.variable(ctx.ref);
    const segment = try e.b.variable(ctx.segment);
    const outer = try e.call(find, &.{ machine, try e.b.reference(next), delimiter });
    const extended = try extend(ctx, machine, cursor, record, try e.b.reference(next), segment);
    const step = try e.b.bind(node, try ctx.read(machine, cursor), try e.b.bind(
        next,
        try e.call(ctx.parent, &.{record}),
        try e.when(
            try unwind.is(e, record, @backingInt(g.NodeTag.cleanup_return)),
            try e.b.bind(segment, outer, extended),
            outer,
        ),
    ));
    try e.b.define(find, try e.when(try ctx.same(cursor, delimiter), try e.b.pure(
        try e.tuple(ctx.segment, &.{ ctx.none, ctx.none }),
    ), step));
}

fn extend(ctx: Context, machine: Id, cursor: Id, record: Id, parent: Id, segment_var: Id) Error!Id {
    const e = ctx.e;
    const segment = try e.b.reference(segment_var);
    const head = try e.field(segment, 0);
    const saved = try e.field(try e.payload(record, @backingInt(g.NodeTag.cleanup_return)), 2);
    const exit_var = try e.b.variable(ctx.node);
    const exit_value = try e.payload(try e.b.reference(exit_var), @backingInt(g.NodeTag.exit));
    const outer = try edges.field(e, exit_value, g.Exit, "outer");
    const keep = try e.b.pure(segment);
    const first = try e.b.pure(try e.tuple(ctx.segment, &.{ try ctx.some(saved), try ctx.some(
        cursor,
    ) }));
    const prepend = try e.b.pure(try e.replace(segment, 0, try ctx.some(saved)));
    const choose = try e.when(try ctx.absent(outer), try e.when(
        try ctx.absent(head),
        first,
        keep,
    ), try e.when(try ctx.absent(head), keep, try e.when(
        try ctx.same(try e.payload(outer, 1), try e.payload(head, 1)),
        prepend,
        keep,
    )));
    const parent_var = try e.b.variable(ctx.node);
    return e.b.bind(parent_var, try ctx.read(machine, parent), try e.when(
        try unwind.is(e, try e.b.reference(parent_var), @backingInt(g.NodeTag.disposal_return)),
        keep,
        try e.b.bind(exit_var, try ctx.read(machine, saved), choose),
    ));
}

fn emitAttach(ctx: Context, attach: Id, find: Id) Error!void {
    const e = ctx.e;
    const machine = try e.param(attach, 0);
    const token = try e.param(attach, 1);
    const disposing = try e.param(attach, 2);
    const segment = try e.b.variable(ctx.segment);
    const head = try e.field(try e.b.reference(segment), 0);
    const tail_owner = try e.payload(try e.field(try e.b.reference(segment), 1), 1);
    const owner_var = try e.b.variable(ctx.node);
    const owner_record = try e.b.reference(owner_var);
    const owner = try e.payload(owner_record, @backingInt(g.NodeTag.cleanup_return));
    const tail = try e.field(owner, 2);
    const exit_var = try e.b.variable(ctx.node);
    const record = try e.b.reference(exit_var);
    const exit_value = try e.payload(record, @backingInt(g.NodeTag.exit));
    const mark = try markDisposal(ctx, machine, token, tail_owner, owner, exit_value);
    const splice = try reenter(ctx, machine, head, tail, record, exit_value);
    const settle = try e.b.bind(owner_var, try ctx.read(machine, tail_owner), try e.b.bind(
        exit_var,
        try ctx.read(machine, tail),
        try e.when(disposing, mark, splice),
    ));
    const search = try e.b.bind(segment, try e.call(find, &.{
        machine, try e.payload(try e.field(token, 1), 1), try e.field(token, 2),
    }), try e.when(try ctx.absent(head), try e.b.pure(machine), settle));
    const program = try edges.code(e, try ctx.m.field(e, machine, .program));
    const schemas = try edges.field(e, program, data.activation.Program, "schemas");
    const signature = try e.payload(try e.payload(
        try e.required(schemas, try e.field(token, 0)),
        @backingInt(data.program.SchemaTag.internal),
    ), @backingInt(data.program.InternalTag.resumption));
    try e.b.define(attach, try e.when(try edges.field(
        e,
        signature,
        data.program.ResumptionType,
        "obligations",
    ), search, try e.b.pure(machine)));
}

fn reenter(ctx: Context, machine: Id, head: Id, tail: Id, record: Id, exit_value: Id) Error!Id {
    const e = ctx.e;
    const ambient = try ctx.exit(machine);
    const live = try unwind.root(e, ctx.m, machine, "exit", head);
    const defer_exit = try e.b.pure(machine);
    const failures = try edges.field(e, exit_value, g.Exit, "cleanup_failures");
    const count = try e.b.primitive(e.integer, .sequence_length, &.{failures}, 0);
    const cancellation = try edges.field(e, exit_value, g.Exit, "cancellation");
    const linked = try ctx.replaceOuter(live, tail, record, ambient);
    return e.when(try ctx.absent(ambient), try e.b.pure(live), try e.when(
        try ctx.absent(cancellation),
        try e.when(try e.binary(.equal, count, e.zero), linked, defer_exit),
        defer_exit,
    ));
}

fn markDisposal(
    ctx: Context,
    machine: Id,
    token: Id,
    owner_ref: Id,
    owner: Id,
    exit_value: Id,
) Error!Id {
    const e = ctx.e;
    const marker = try graphs.record(e, .disposal_return, &.{
        try e.field(token, 0), try e.field(owner, 1), try unwind.empty(e),
    });
    const pair = try e.b.variable(ctx.graph.appended);
    const result = try e.b.reference(pair);
    const changed = try e.replace(owner, 1, try ctx.some(try e.field(result, 1)));
    const replace = try e.call(ctx.graph.replace, &.{
        try e.field(result, 0),                                                  owner_ref,
        try e.variant(ctx.node, @backingInt(g.NodeTag.cleanup_return), changed),
    });
    const mark = try e.b.bind(pair, try e.call(ctx.graph.append, &.{ machine, marker }), replace);
    const stop = try edges.field(e, exit_value, g.Exit, "stop");
    return e.when(try ctx.absent(stop), mark, try e.b.pure(machine));
}
