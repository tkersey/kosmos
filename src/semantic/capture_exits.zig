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
    disposal_caller: Id,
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
        .parent = try b.declare(&.{node}, maybe, &.{}, &.{}),
        .disposal_caller = try b.declare(&.{ m.schema, maybe }, e.boolean, &.{}, &.{}),
        .segment = try b.schema(.{ .product = &.{ maybe, maybe } }),
    };
    const d: Definition = .{
        .split = try b.declare(&.{ m.schema, ref, ref, maybe }, m.schema, &.{}, &.{}),
        .attach = try b.declare(&.{
            m.schema, try projection.schema(g.Capture, b), e.boolean,
        }, m.schema, &.{}, &.{}),
    };
    const walk = try b.declare(&.{ m.schema, ref, ref, maybe, maybe, maybe }, m.schema, &.{}, &.{});
    const finish = try b.declare(&.{ m.schema, maybe, maybe, maybe }, m.schema, &.{}, &.{});
    const find = try b.declare(&.{ m.schema, ref, ref }, ctx.segment, &.{}, &.{});
    try emitParent(ctx);
    try emitDisposalCaller(ctx);
    try emitFinish(ctx, finish);
    try emitSplit(ctx, walk, finish);
    try b.define(d.split, try e.call(walk, &.{
        try e.param(d.split, 0),               try e.param(d.split, 1), try e.param(d.split, 2),
        try ctx.exit(try e.param(d.split, 0)), ctx.none,                try e.param(d.split, 3),
    }));
    try emitFind(ctx, find);
    try emitAttach(ctx, d.attach, find, try emitBoundaries(ctx));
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
        const T = @FieldType(g.Node, @tagName(tag));
        const ref = switch (tag) {
            .injection => try ctx.some(try e.field(payload, 0)),
            .attachment, .protection, .region_scope => try edges.field(e, payload, T, "return_to"),
            else => try edges.field(e, payload, T, "parent"),
        };
        select = try e.when(try unwind.is(e, record, @backingInt(tag)), try e.b.pure(ref), select);
    }
    try e.b.define(ctx.parent, select);
}

fn emitDisposalCaller(ctx: Context) Error!void {
    const e = ctx.e;
    const machine = try e.param(ctx.disposal_caller, 0);
    const cursor = try e.param(ctx.disposal_caller, 1);
    const no = try e.b.pure(try e.b.constant(bool, false));
    const yes = try e.b.pure(try e.b.constant(bool, true));
    const node = try e.b.variable(ctx.node);
    const record = try e.b.reference(node);
    const next = try e.b.variable(ctx.maybe);
    const advance = try e.b.bind(next, try e.call(ctx.parent, &.{record}), try e.call(
        ctx.disposal_caller,
        &.{ machine, try e.b.reference(next) },
    ));
    const cleanup = try unwind.is(e, record, @backingInt(g.NodeTag.cleanup_return));
    const disposal = try unwind.is(e, record, @backingInt(g.NodeTag.disposal_return));
    const search = try e.when(cleanup, no, try e.when(disposal, yes, advance));
    const visit = try e.b.bind(node, try ctx.read(machine, try e.payload(cursor, 1)), search);
    try e.b.define(ctx.disposal_caller, try e.when(try ctx.absent(cursor), no, visit));
}

fn newDriver(ctx: Context, machine: Id, saved: Id) Error!Id {
    const e = ctx.e;
    const reason = try edges.field(e, saved, g.Exit, "reason");
    const cancellation = try e.b.variable(try projection.schema(?data.invocation.Reason, e.b));
    const value = try e.payload(reason, @backingInt(g.ExitReasonTag.normal));
    const stop = try edges.field(e, saved, g.Exit, "stop");
    const empty = try unwind.empty(e);
    const record = try graphs.record(e, .exit, &.{
        reason, empty, try e.b.reference(cancellation), stop, ctx.none, empty,
    });
    const appended = try e.b.variable(ctx.graph.appended);
    const result = try e.b.reference(appended);
    const head = try ctx.some(try e.field(result, 1));
    const live = try unwind.root(e, ctx.m, try e.field(result, 0), "exit", head);
    const append = try e.call(ctx.graph.append, &.{ machine, record });
    const install = try e.b.bind(appended, append, try e.b.pure(live));
    const copy = try e.when(
        try unwind.is(e, reason, @backingInt(g.ExitReasonTag.cancellation)),
        try e.b.pure(try edges.field(e, saved, g.Exit, "cancellation")),
        try e.b.pure(try e.literal(?data.invocation.Reason, null)),
    );
    const choose = try e.b.bind(cancellation, copy, install);
    const owned = try unwind.is(e, try e.field(value, 1), @backingInt(g.ValueTag.owned));
    const normal = try e.when(owned, try e.fail(), choose);
    return e.when(try unwind.is(e, reason, @backingInt(g.ExitReasonTag.normal)), normal, choose);
}

fn emitFinish(ctx: Context, finish: Id) Error!void {
    const e = ctx.e;
    const machine = try e.param(finish, 0);
    const tail = try e.param(finish, 1);
    const ambient = try e.param(finish, 2);
    const ref = try e.payload(tail, 1);
    const node = try e.b.variable(ctx.node);
    const changed = try unwind.root(e, ctx.m, machine, "exit", ambient);
    const cut = try ctx.replaceOuter(changed, ref, try e.b.reference(node), ctx.none);
    const driver = try e.b.variable(e.boolean);
    const saved = try e.payload(try e.b.reference(node), @backingInt(g.NodeTag.exit));
    const keep = try e.when(
        try e.b.reference(driver),
        try newDriver(ctx, changed, saved),
        try e.b.pure(changed),
    );
    const keep_driver = try e.b.bind(driver, try e.call(ctx.disposal_caller, &.{
        machine, try e.param(finish, 3),
    }), keep);
    const split = try e.b.bind(node, try ctx.read(machine, ref), try e.when(
        try ctx.absent(ambient),
        keep_driver,
        cut,
    ));
    try e.b.define(finish, try e.when(try ctx.absent(tail), try e.b.pure(machine), split));
}

fn emitSplit(ctx: Context, walk: Id, finish: Id) Error!void {
    const e = ctx.e;
    const machine = try e.param(walk, 0);
    const cursor = try e.param(walk, 1);
    const delimiter = try e.param(walk, 2);
    const expected = try e.param(walk, 3);
    const tail = try e.param(walk, 4);
    const caller = try e.param(walk, 5);
    const node = try e.b.variable(ctx.node);
    const record = try e.b.reference(node);
    const next = try e.b.variable(ctx.maybe);
    const parent = try e.payload(try e.b.reference(next), 1);
    const skip = try e.call(walk, &.{ machine, parent, delimiter, expected, tail, caller });
    const frame = try e.payload(record, @backingInt(g.NodeTag.cleanup_return));
    const saved = try e.field(frame, 2);
    const exit_var = try e.b.variable(ctx.node);
    const exit_record = try e.payload(try e.b.reference(exit_var), @backingInt(g.NodeTag.exit));
    const keep = try e.b.bind(exit_var, try ctx.read(machine, saved), try e.call(walk, &.{
        machine,                                          parent,              delimiter,
        try edges.field(e, exit_record, g.Exit, "outer"), try ctx.some(saved), caller,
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
    const done = try e.call(finish, &.{ machine, tail, expected, caller });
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
    const next = try e.b.variable(ctx.maybe);
    const parent = try e.payload(try e.b.reference(next), 1);
    const segment = try e.b.variable(ctx.segment);
    const outer = try e.call(find, &.{ machine, parent, delimiter });
    const extended = try extend(ctx, machine, cursor, record, parent, segment);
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

fn emitAttach(ctx: Context, attach: Id, find: Id, boundary: Id) Error!void {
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
    const mark = try markDisposal(
        ctx,
        boundary,
        machine,
        token,
        tail_owner,
        owner,
        disposing,
        exit_value,
    );
    const splice = try reenter(ctx, machine, head, tail, record, exit_value, mark);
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

fn reenter(
    ctx: Context,
    machine: Id,
    head: Id,
    tail: Id,
    record: Id,
    exit_value: Id,
    defer_exit: Id,
) Error!Id {
    const e = ctx.e;
    const ambient = try ctx.exit(machine);
    const live = try unwind.root(e, ctx.m, machine, "exit", head);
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
    boundary: Id,
    machine: Id,
    token: Id,
    owner_ref: Id,
    owner: Id,
    disposing: Id,
    exit_value: Id,
) Error!Id {
    const e = ctx.e;
    const optional = try projection.schema(?Id, e.b);
    const found = try e.b.variable(optional);
    const schema = try e.b.reference(found);
    const fallback = try e.b.variable(optional);
    const fallback_term = try e.when(
        disposing,
        try e.b.pure(try e.variant(optional, 1, try e.field(token, 0))),
        try e.b.pure(try e.literal(?Id, null)),
    );
    const search = try e.call(boundary, &.{
        machine, try e.field(owner, 1), try e.field(token, 2), try e.b.reference(fallback),
    });
    const marker = try graphs.record(e, .disposal_return, &.{
        try e.payload(schema, 1), try e.field(owner, 1), try unwind.empty(e),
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
    const unchanged = try e.b.pure(machine);
    const selected = try e.b.bind(
        found,
        search,
        try e.when(try ctx.absent(schema), unchanged, mark),
    );
    return e.when(try ctx.absent(stop), try e.b.bind(fallback, fallback_term, selected), unchanged);
}

const ir = data.activation;
const p = data.program;

const Boundaries = struct {
    ctx: Context,
    walk: Id,
    classify: Id,
    clauses: Id,
    disposition: Id,
    optional_schema: Id,

    fn select(b: Boundaries, machine: Id, frame: Id, comptime tag: g.NodeTag) Error!Id {
        const e = b.ctx.e;
        const payload = try e.payload(frame, @backingInt(tag));
        if (tag == .continuation) return e.call(b.classify, &.{ machine, frame, b.ctx.none });
        const after = try edges.field(e, payload, @FieldType(g.Node, "attachment"), "return_to");
        const handler = try e.field(payload, 0);
        const caller = try e.b.variable(b.ctx.node);
        const read = try b.ctx.read(machine, try e.payload(after, 1));
        const inspect = try e.b.bind(caller, read, try e.call(b.classify, &.{
            machine, try e.b.reference(caller), try b.ctx.some(handler),
        }));
        return e.when(try b.ctx.absent(after), try b.miss(), inspect);
    }

    fn miss(b: Boundaries) Error!Id {
        return b.ctx.e.b.pure(try b.ctx.e.variant(b.disposition, 0, b.ctx.e.unit_value));
    }

    fn eligible(b: Boundaries, program: Id, schema: Id, yes: Id) Error!Id {
        const e = b.ctx.e;
        const signature = try signatureOf(e, program, schema);
        const multi = try enumIs(
            e,
            try edges.field(e, signature, p.ResumptionType, "use"),
            @backingInt(p.Use.multi),
        );
        const single = try e.when(multi, try b.miss(), yes);
        return e.when(
            try edges.field(e, signature, p.ResumptionType, "obligations"),
            single,
            try b.miss(),
        );
    }

    fn matched(b: Boundaries, program: Id, definition: Id, schema: Id, yes: Id) Error!Id {
        const e = b.ctx.e;
        const handlers = try edges.field(e, try edges.code(e, program), ir.Program, "handlers");
        const handler = try e.required(handlers, definition);
        const clauses = try edges.field(e, handler, ir.Handler, "clauses");
        const found = try e.b.variable(e.boolean);
        return e.b.bind(
            found,
            try e.call(b.clauses, &.{ clauses, schema, e.zero }),
            try e.when(try e.b.reference(found), yes, try b.miss()),
        );
    }
};

fn signatureOf(e: Author, program: Id, schema: Id) Error!Id {
    const code = try edges.code(e, program);
    const schemas = try edges.field(e, code, ir.Program, "schemas");
    const internal = try e.payload(
        try e.required(schemas, schema),
        @backingInt(p.SchemaTag.internal),
    );
    return e.payload(internal, @backingInt(p.InternalTag.resumption));
}

fn enumIs(e: Author, value: Id, expected: u32) Error!Id {
    const tag = try e.b.primitive(try e.b.scalar(u32), .enum_tag, &.{value}, 0);
    return e.binary(.equal, tag, try e.b.constant(u32, expected));
}

fn emitBoundaries(ctx: Context) Error!Id {
    const e = ctx.e;
    const optional = try projection.schema(?Id, e.b);
    const disposition = try e.b.schema(.{ .sum = &.{ e.unit, e.unit, e.integer } });
    const b: Boundaries = .{
        .ctx = ctx,
        .walk = try e.b.declare(
            &.{ ctx.m.schema, ctx.maybe, ctx.ref, optional },
            optional,
            &.{},
            &.{},
        ),
        .classify = try e.b.declare(
            &.{ ctx.m.schema, ctx.node, ctx.maybe },
            disposition,
            &.{},
            &.{},
        ),
        .clauses = try e.b.declare(
            &.{ try projection.schema([]const ir.Clause, e.b), e.integer, e.integer },
            e.boolean,
            &.{},
            &.{},
        ),
        .disposition = disposition,
        .optional_schema = optional,
    };
    try emitClauses(b);
    try emitClassify(b);
    try emitBoundaryWalk(b);
    return b.walk;
}

fn emitClauses(b: Boundaries) Error!void {
    const e = b.ctx.e;
    const clauses = try e.param(b.clauses, 0);
    const schema = try e.param(b.clauses, 1);
    const index = try e.param(b.clauses, 2);
    const len = try e.b.primitive(e.integer, .sequence_length, &.{clauses}, 0);
    const after = try e.binary(.integer_add, index, e.one);
    const next = try e.call(b.clauses, &.{ clauses, schema, after });
    const clause = try e.required(clauses, index);
    const matched = try e.binary(
        .equal,
        schema,
        try edges.field(e, clause, ir.Clause, "resumption"),
    );
    const search = try e.when(matched, try e.b.pure(try e.b.constant(bool, true)), next);
    try e.b.define(
        b.clauses,
        try e.when(
            try e.binary(.less, index, len),
            search,
            try e.b.pure(try e.b.constant(bool, false)),
        ),
    );
}

fn emitBoundaryWalk(b: Boundaries) Error!void {
    const ctx = b.ctx;
    const e = ctx.e;
    const machine = try e.param(b.walk, 0);
    const cursor = try e.param(b.walk, 1);
    const delimiter = try e.param(b.walk, 2);
    const fallback = try e.param(b.walk, 3);
    const ref = try e.payload(cursor, 1);
    const node = try e.b.variable(ctx.node);
    const frame = try e.b.reference(node);
    const outcome = try e.b.variable(b.disposition);
    const result = try e.b.reference(outcome);
    const next = try e.b.variable(ctx.maybe);
    const advance = try e.b.bind(next, try e.call(ctx.parent, &.{frame}), try e.call(
        b.walk,
        &.{ machine, try e.b.reference(next), delimiter, fallback },
    ));
    const absent = try e.b.pure(try e.literal(?Id, null));
    const present = try e.b.pure(try e.variant(b.optional_schema, 1, try e.payload(result, 2)));
    const found = try e.when(try unwind.is(e, result, 1), absent, present);
    const apply = try e.when(try unwind.is(e, result, 0), advance, found);
    var classify = try b.miss();
    inline for (.{ g.NodeTag.continuation, g.NodeTag.attachment }) |tag| {
        classify = try e.when(
            try unwind.is(e, frame, @backingInt(tag)),
            try b.select(machine, frame, tag),
            classify,
        );
    }
    const step = try e.b.bind(
        node,
        try ctx.read(machine, ref),
        try e.b.bind(outcome, classify, apply),
    );
    const end = try e.b.pure(fallback);
    try e.b.define(
        b.walk,
        try e.when(
            try ctx.absent(cursor),
            end,
            try e.when(try ctx.same(ref, delimiter), end, step),
        ),
    );
}

fn emitClassify(b: Boundaries) Error!void {
    const ctx = b.ctx;
    const e = ctx.e;
    const machine = try e.param(b.classify, 0);
    const frame = try e.param(b.classify, 1);
    const attached = try e.param(b.classify, 2);
    const handler_var = try e.b.variable(ctx.node);
    const handler = try e.payload(try e.b.reference(handler_var), @backingInt(g.NodeTag.handler));
    const definition = try e.field(handler, 0);
    const program = try ctx.m.field(e, machine, .program);
    const dispose = try e.payload(frame, @backingInt(g.NodeTag.disposal_return));
    const schema = try e.field(dispose, 0);
    const matched = try b.matched(
        program,
        definition,
        schema,
        try e.b.pure(try e.variant(b.disposition, 2, schema)),
    );
    const present = try e.b.bind(
        handler_var,
        try ctx.read(machine, try e.payload(attached, 1)),
        try b.eligible(program, schema, matched),
    );
    const disposed = try e.when(try ctx.absent(attached), try b.miss(), present);
    const saved = try e.payload(frame, @backingInt(g.NodeTag.continuation));
    const block = try edges.block(e, program, try e.field(saved, 0));
    const term = try edges.field(e, block, ir.Block, "terminator");
    var select = try b.miss();
    inline for ([_]p.TerminatorTag{
        .resume_value,
        .resume_computation,
        .resume_with,
        .dispose,
    }) |tag| {
        const index = machines.index(ir.Terminator, @tagName(tag));
        const operation = try e.payload(term, index);
        const yes = try continuationBoundary(b, machine, program, attached, block, operation, tag);
        select = try e.when(try unwind.is(e, term, index), yes, select);
    }
    const choose = try e.when(
        try unwind.is(e, frame, @backingInt(g.NodeTag.continuation)),
        select,
        try b.miss(),
    );
    try e.b.define(b.classify, try e.when(
        try unwind.is(e, frame, @backingInt(g.NodeTag.disposal_return)),
        disposed,
        choose,
    ));
}

fn continuationBoundary(
    b: Boundaries,
    machine: Id,
    program: Id,
    attached: Id,
    block: Id,
    operation: Id,
    comptime tag: p.TerminatorTag,
) Error!Id {
    const e = b.ctx.e;
    const function_id = try edges.field(e, block, ir.Block, "function");
    const function = try edges.function(e, program, function_id);
    const layout = try edges.field(e, function, ir.Function, "layout");
    const slots = try edges.field(e, layout, ir.Layout, "slots");
    const schema = try e.required(slots, try e.field(operation, 0));
    const outcome = switch (tag) {
        .dispose => try e.variant(b.disposition, 2, schema),
        else => try e.variant(b.disposition, 1, e.unit_value),
    };
    const yes = try e.b.pure(outcome);
    const handler_var = try e.b.variable(b.ctx.node);
    const handler = try e.payload(try e.b.reference(handler_var), @backingInt(g.NodeTag.handler));
    const definition = try e.field(handler, 0);
    const expected = if (tag == .resume_with) blk: {
        const reinstall = @FieldType(ir.Terminator, "resume_with");
        const target = try edges.field(e, operation, reinstall, "handler");
        break :blk try e.when(try e.binary(.equal, definition, target), yes, try b.miss());
    } else try b.matched(program, definition, schema, yes);
    const installed = try e.b.bind(
        handler_var,
        try b.ctx.read(machine, try e.payload(attached, 1)),
        expected,
    );
    const shallow = if (tag == .dispose or tag == .resume_with) try b.miss() else blk: {
        const signature = try signatureOf(e, program, schema);
        const mode = try edges.field(e, signature, p.ResumptionType, "mode");
        break :blk try e.when(try enumIs(e, mode, @backingInt(p.Mode.shallow)), yes, try b.miss());
    };
    return b.eligible(program, schema, try e.when(try b.ctx.absent(attached), shallow, installed));
}
