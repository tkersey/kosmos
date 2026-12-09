const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const machines = @import("machine.zig");
const projection = @import("projection.zig");
const graphs = @import("graph.zig");
const control = @import("control.zig");
const unwind = @import("unwind.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;
const g = data.graph;
const is = unwind.is;
const Reason = @FieldType(g.Exit, "reason");

pub const Definition = struct { live: Id, crossed: Id, returned: Id };

const Context = struct {
    e: Author,
    m: machines.Definition,
    graph: graphs.Definition,
    u: unwind.Definition,
    node: Id,
    ref: Id,
    exit: Id,
    reason: Id,
    cancellation: Id,
    values: Id,
    none: Id,
    owner: Id,

    fn head(c: Context, input: Id) Error!Id {
        return c.e.field(try control.roots(c.e, c.m, input), machines.index(g.Roots, "exit"));
    }

    fn read(c: Context, input: Id, ref: Id) Error!Id {
        return c.e.call(c.graph.record, &.{ input, ref });
    }

    fn write(c: Context, input: Id, ref: Id, exit: Id) Error!Id {
        return c.e.call(c.graph.replace, &.{
            input, ref, try c.e.variant(c.node, @backingInt(g.NodeTag.exit), exit),
        });
    }

    fn payload(c: Context, variable: Id) Error!Id {
        return c.e.payload(try c.e.b.reference(variable), @backingInt(g.NodeTag.exit));
    }

    fn same(c: Context, a: Id, b: Id) Error!Id {
        return c.e.binary(.equal, try c.e.field(a, 0), try c.e.field(b, 0));
    }
};

pub fn define(m: machines.Definition, u: unwind.Definition, e: Author) Error!Definition {
    const b = e.b;
    const maybe = try projection.schema(?g.NodeRef, b);
    const ref = try projection.schema(g.NodeRef, b);
    const c: Context = .{
        .e = e,
        .m = m,
        .graph = try graphs.define(b, m),
        .u = u,
        .node = try projection.schema(g.Node, b),
        .ref = ref,
        .exit = try projection.schema(g.Exit, b),
        .reason = try projection.schema(Reason, b),
        .cancellation = try projection.schema(?data.invocation.Reason, b),
        .values = try projection.schema([]const g.Value, b),
        .none = try e.literal(?g.NodeRef, null),
        .owner = try b.declare(&.{ m.schema, maybe, ref }, e.boolean, &.{}, &.{}),
    };
    const d: Definition = .{
        .live = try b.declare(&.{ m.schema, c.ref, maybe }, e.boolean, &.{}, &.{}),
        .crossed = try b.declare(&.{ m.schema, c.exit, c.exit }, m.schema, &.{}, &.{}),
        .returned = try b.declare(&.{ m.schema, c.ref, maybe }, m.schema, &.{}, &.{}),
    };
    try emitOwner(c);
    try emitLive(c, d.live);
    try emitCrossed(c, d.crossed);
    try emitReturned(c, d.returned);
    return d;
}

fn emitLive(c: Context, f: Id) Error!void {
    const e = c.e;
    const input = try e.param(f, 0);
    const ref = try e.param(f, 1);
    const cursor = try e.param(f, 2);
    const current = try e.payload(cursor, 1);
    const node = try e.b.variable(c.node);
    const outer = try e.field(try c.payload(node), machines.index(g.Exit, "outer"));
    const next = try e.b.bind(node, try c.read(input, current), try e.call(f, &.{
        input, ref, outer,
    }));
    try e.b.define(f, try e.when(try is(e, cursor, 0), try e.b.pure(try e.b.constant(
        bool,
        false,
    )), try e.when(try c.same(ref, current), try e.b.pure(try e.b.constant(bool, true)), next)));
}

fn firstCancellation(e: Author, first: Id, fallback: Id) Error!Id {
    return e.when(try is(e, first, 0), try e.b.pure(fallback), try e.b.pure(first));
}

fn foldedReason(e: Author, saved: Id, incoming: Id, cancellation: Id) Error!Id {
    const keep = try e.b.pure(saved);
    const use = try e.b.pure(incoming);
    return e.when(try is(e, saved, 1), keep, try e.when(try is(e, incoming, 1), try e.when(
        try is(e, saved, 2),
        keep,
        use,
    ), try e.when(
        try is(e, cancellation, 1),
        try e.b.pure(try e.literal(Reason, .cancellation)),
        use,
    )));
}

const ExitFields = std.enums.EnumFieldStruct(std.meta.FieldEnum(g.Exit), ?Id, @as(?Id, null));

fn exitWith(c: Context, exit: Id, updates: ExitFields) Error!Id {
    const fields = @typeInfo(g.Exit).@"struct".field_names;
    var values: [fields.len]Id = undefined;
    inline for (fields, 0..) |field, i| {
        values[i] = @field(updates, field) orelse try c.e.field(exit, i);
    }
    return c.e.tuple(c.exit, &values);
}

fn setOutcome(
    c: Context,
    exit: Id,
    reason: Id,
    replace: Id,
    discarded: Id,
) Error!Id {
    const e = c.e;
    const keep = try e.b.pure(exit);
    const update = try e.b.pure(try exitWith(c, exit, .{
        .reason = reason,
        .stop = c.none,
        .discarded = discarded,
    }));
    const abrupt = try e.when(try is(e, reason, 1), update, try e.when(
        try is(e, reason, 2),
        update,
        keep,
    ));
    const prior = try e.field(exit, 0);
    return e.when(replace, abrupt, try e.when(try is(e, prior, 0), abrupt, try e.when(
        try is(e, prior, 3),
        abrupt,
        keep,
    )));
}

fn emitCrossed(c: Context, f: Id) Error!void {
    const e = c.e;
    const input = try e.param(f, 0);
    const saved = try e.param(f, 1);
    const incoming = try e.param(f, 2);
    const active = try e.payload(try c.head(input), 1);
    const tail = try e.b.variable(c.ref);
    const tail_ref = try e.b.reference(tail);
    const node = try e.b.variable(c.node);
    const root = try c.payload(node);
    const cancellation = try e.b.variable(c.cancellation);
    const reason = try e.b.variable(c.reason);
    const failures = try e.b.variable(c.values);
    const discarded = try e.b.variable(c.values);
    const outcome = try e.b.variable(c.exit);
    const changed = try e.b.variable(c.m.schema);
    const primary = try e.b.reference(reason);
    const same = try c.same(active, tail_ref);
    const local = try exitWith(c, incoming, .{ .reason = primary, .stop = c.none });
    const keep = try e.b.pure(try e.b.reference(changed));
    var body = try e.when(same, keep, try e.when(try is(e, primary, 1), try c.write(
        try e.b.reference(changed),
        active,
        local,
    ), keep));
    body = try e.b.bind(changed, try c.write(input, tail_ref, try e.b.reference(outcome)), body);
    const cancel_index = machines.index(g.Exit, "cancellation");
    const fail_index = machines.index(g.Exit, "cleanup_failures");
    const merged = try exitWith(c, root, .{
        .cancellation = try e.b.reference(cancellation),
        .cleanup_failures = try e.b.reference(failures),
    });
    body = try e.b.bind(outcome, try setOutcome(
        c,
        merged,
        primary,
        same,
        try e.b.reference(discarded),
    ), body);
    body = try e.b.bind(discarded, try e.call(c.u.discarded, &.{root}), body);
    const prefix = try e.field(saved, fail_index);
    const suffix = try e.field(root, fail_index);
    const incoming_reason = try e.field(incoming, 0);
    const failure = try unwind.seq(e, &.{try e.payload(incoming_reason, 1)});
    body = try e.b.bind(failures, try e.when(try is(e, incoming_reason, 1), try e.b.pure(
        try unwind.concat(e, prefix, try unwind.concat(e, failure, suffix)),
    ), try e.b.pure(try unwind.concat(e, prefix, suffix))), body);
    const folded = try foldedReason(
        e,
        try e.field(saved, 0),
        incoming_reason,
        try e.b.reference(cancellation),
    );
    body = try e.b.bind(reason, folded, body);
    const cancel = try firstCancellation(
        e,
        try e.field(saved, cancel_index),
        try e.field(root, cancel_index),
    );
    body = try e.b.bind(cancellation, cancel, body);
    body = try e.b.bind(node, try c.read(input, tail_ref), body);
    try e.b.define(f, try e.b.bind(tail, try e.call(c.u.outermost, &.{ input, active }), body));
}

fn emitOwner(c: Context) Error!void {
    const e = c.e;
    const input = try e.param(c.owner, 0);
    const cursor = try e.param(c.owner, 1);
    const ref = try e.param(c.owner, 2);
    const node = try e.b.variable(c.node);
    const record = try e.b.reference(node);
    const yes = try e.b.pure(try e.b.constant(bool, true));
    const no = try e.b.pure(try e.b.constant(bool, false));
    var path = try e.fail();
    inline for ([_]g.NodeTag{
        .control,   .continuation,   .attachment,      .region_scope, .protection,
        .injection, .cleanup_return, .disposal_return,
    }) |tag| {
        const v = try e.payload(record, @backingInt(tag));
        const parent = try frameParent(e, tag, v);
        var step = try e.call(c.owner, &.{ input, parent, ref });
        if (tag == .cleanup_return) {
            const match = try c.same(try e.field(v, 2), ref);
            step = try e.when(match, yes, step);
        }
        path = try e.when(try is(e, record, @backingInt(tag)), step, path);
    }
    try e.b.define(c.owner, try e.when(try is(e, cursor, 0), no, try e.b.bind(
        node,
        try c.read(input, try e.payload(cursor, 1)),
        path,
    )));
}

fn frameParent(e: Author, comptime tag: g.NodeTag, v: Id) Error!Id {
    if (tag == .injection) return unwind.some(e, try e.field(v, 0));
    const index = machines.index(@FieldType(g.Node, @tagName(tag)), switch (tag) {
        .attachment, .protection, .region_scope => "return_to",
        else => "parent",
    });
    return e.field(v, index);
}

fn restored(c: Context, input: Id, ref: Id) Error!Id {
    return unwind.root(c.e, c.m, input, "exit", try unwind.some(c.e, ref));
}

fn separateDriver(c: Context, input: Id, saved: Id, parent: Id, active: Id, tail: Id) Error!Id {
    const e = c.e;
    const yes = try e.b.constant(bool, true);
    const separate = try e.b.pure(yes);
    const reason = try e.field(saved, 0);
    const abrupt = try e.b.primitive(e.boolean, .select, &.{
        try is(e, reason, 1), yes, try is(e, reason, 2),
    }, 0);
    const owned = try e.call(c.owner, &.{ input, parent, active });
    return e.when(try c.same(active, tail), try e.when(abrupt, owned, separate), separate);
}

fn resumeTerminal(
    c: Context,
    input: Id,
    saved: Id,
    ref: Id,
    separate: Id,
    tail: Id,
    outcome: Id,
    driver: Id,
) Error!Id {
    const e = c.e;
    const reason = try e.field(outcome, 0);
    const failure = try e.replace(driver, 0, reason);
    const linked = try restored(c, input, ref);
    const local = try c.write(linked, ref, failure);
    const inherited = try e.when(try is(e, reason, 1), local, try e.fail());
    const saved_reason = try e.field(saved, 0);
    const fallback = try e.when(try is(e, saved_reason, 2), inherited, try c.write(
        linked,
        ref,
        driver,
    ));
    const index = machines.index(g.Exit, "discarded");
    const values = try unwind.concat(e, try e.field(saved, index), try e.field(outcome, index));
    const reuse = try c.write(input, tail, try e.replace(outcome, index, values));
    return e.when(separate, fallback, reuse);
}

fn transferDeferred(
    c: Context,
    input: Id,
    saved: Id,
    ref: Id,
    ambient: Id,
    tail: Id,
    root: Id,
    separate: Id,
) Error!Id {
    const e = c.e;
    const cancellation = try e.b.variable(c.cancellation);
    const discarded = try e.b.variable(c.values);
    const outcome = try e.b.variable(c.exit);
    const changed = try e.b.variable(c.m.schema);
    const fail_index = machines.index(g.Exit, "cleanup_failures");
    const cancel_index = machines.index(g.Exit, "cancellation");
    const transferred = try exitWith(c, saved, .{
        .outer = ambient,
        .cleanup_failures = try unwind.empty(e),
        .cancellation = try e.literal(?data.invocation.Reason, null),
    });
    const result = try e.b.reference(changed);
    const tail_exit = try e.b.reference(outcome);
    const store = try c.write(input, tail, tail_exit);
    const resumed = try resumeTerminal(
        c,
        result,
        saved,
        ref,
        separate,
        tail,
        tail_exit,
        transferred,
    );
    var body = try e.b.bind(changed, store, resumed);
    const merged = try exitWith(c, root, .{
        .cleanup_failures = try unwind.concat(
            e,
            try e.field(root, fail_index),
            try e.field(saved, fail_index),
        ),
        .cancellation = try e.b.reference(cancellation),
    });
    const primary = try e.field(saved, 0);
    const preserve = try e.b.constant(bool, false);
    const selected = try setOutcome(c, merged, primary, preserve, try e.b.reference(discarded));
    body = try e.b.bind(outcome, selected, body);
    body = try e.b.bind(discarded, try e.call(c.u.discarded, &.{root}), body);
    const cancel = try firstCancellation(
        e,
        try e.field(root, cancel_index),
        try e.field(saved, cancel_index),
    );
    return e.b.bind(cancellation, cancel, body);
}

fn restoreDeferred(c: Context, input: Id, saved: Id, ref: Id, ambient: Id, parent: Id) Error!Id {
    const e = c.e;
    const active = try e.payload(ambient, 1);
    const tail = try e.b.variable(c.ref);
    const tail_ref = try e.b.reference(tail);
    const node = try e.b.variable(c.node);
    const root = try c.payload(node);
    const separate = try e.b.variable(e.boolean);
    const separate_ref = try e.b.reference(separate);
    const failures = try e.field(saved, machines.index(g.Exit, "cleanup_failures"));
    const count = try e.b.primitive(e.integer, .sequence_length, &.{failures}, 0);
    const empty_failures = try e.binary(.equal, count, e.zero);
    const no = try e.b.constant(bool, false);
    const link = try c.write(try restored(c, input, ref), ref, try e.replace(
        saved,
        machines.index(g.Exit, "outer"),
        ambient,
    ));
    const local = try e.b.primitive(e.boolean, .select, &.{
        try is(e, try e.field(root, 0), 1), no, separate_ref,
    }, 0);
    const clean = try e.b.primitive(e.boolean, .select, &.{ empty_failures, local, no }, 0);
    const own = try e.b.primitive(e.boolean, .select, &.{
        try is(e, try e.field(saved, 0), 2), clean, no,
    }, 0);
    const transfer = try transferDeferred(
        c,
        input,
        saved,
        ref,
        ambient,
        tail_ref,
        root,
        separate_ref,
    );
    const driver = try separateDriver(c, input, saved, parent, active, tail_ref);
    var body = try e.b.bind(separate, driver, try e.when(own, link, transfer));
    body = try e.b.bind(node, try c.read(input, tail_ref), body);
    body = try e.b.bind(tail, try e.call(c.u.outermost, &.{ input, active }), body);
    const cancellation = try e.field(saved, machines.index(g.Exit, "cancellation"));
    const unannotated = try e.b.primitive(e.boolean, .select, &.{
        try is(e, cancellation, 0), empty_failures, no,
    }, 0);
    return e.when(unannotated, link, body);
}

fn emitReturned(c: Context, f: Id) Error!void {
    const e = c.e;
    const input = try e.param(f, 0);
    const ref = try e.param(f, 1);
    const head = try c.head(input);
    const node = try e.b.variable(c.node);
    const keep = try e.b.pure(try restored(c, input, ref));
    const restore = try e.b.bind(node, try c.read(input, ref), try restoreDeferred(
        c,
        input,
        try c.payload(node),
        ref,
        head,
        try e.param(f, 2),
    ));
    try e.b.define(f, try e.when(try is(e, head, 0), keep, try e.when(
        try c.same(ref, try e.payload(head, 1)),
        keep,
        restore,
    )));
}
