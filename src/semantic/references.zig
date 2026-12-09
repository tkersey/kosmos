//! Generate ordinary Horos reference traversal and rebasing from the actual
//! guest record types. Blob references are a different identity domain.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const tables = @import("table.zig");
const maps = @import("map.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;
const g = data.graph;
pub const Definition = struct {
    walk: Id,
    rebase: Id,
    references: Id,
    map: maps.Definition,
    refs: tables.Definition,
};

pub const ValueRebaseDefinition = struct {
    result: Id,
    rebase: Id,
    map: maps.Definition,
};

pub fn defineValueRebase(b: *source.Builder) Error!ValueRebaseDefinition {
    comptime guardValueLayout();
    const cache = try b.specialization(
        ValueRebaseDefinition,
        "kosmos.semantic.references.value-rebase/1",
        0,
    );
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const value = try projection.schema(g.Value, b);
    const node = try define(g.NodeRef, b);
    const result = try b.schema(.{ .sum = &.{ e.unit, value } });
    const d: ValueRebaseDefinition = .{
        .result = result,
        .rebase = try b.declare(&.{ value, node.map.tree }, result, &.{}, &.{}),
        .map = node.map,
    };
    try emitValueRebase(e, d, node);
    return cache.finish(b, d);
}

fn guardFields(comptime T: type, comptime names: anytype, comptime types: anytype) void {
    const info = switch (@typeInfo(T)) {
        .@"struct" => |info| info,
        .@"union" => |info| info,
        else => @compileError("expected graph aggregate"),
    };
    if (info.field_names.len != names.len) @compileError("graph layout changed");
    inline for (names, types, 0..) |name, Field, i| {
        if (!std.mem.eql(u8, info.field_names[i], name) or info.field_types[i] != Field)
            @compileError("graph layout changed");
    }
}

fn guardValueLayout() void {
    const Body = @FieldType(g.Value, "body");
    guardFields(g.Value, .{ "schema", "body" }, .{ Id, Body });
    guardFields(g.NodeRef, .{"id"}, .{Id});
    guardFields(g.BlobRef, .{"id"}, .{Id});
    guardFields(g.OwnedRef, .{"node"}, .{g.NodeRef});
    guardFields(Body, .{ "scalar", "blob", "reference", "owned" }, .{
        [8]u8, g.BlobRef, g.NodeRef, g.OwnedRef,
    });
    const info = @typeInfo(Body).@"union";
    if (info.tag_type != g.ValueTag) @compileError("graph value tags changed");
    inline for (info.field_names, 0..) |name, i| {
        if (@backingInt(@field(g.ValueTag, name)) != i)
            @compileError("graph value tags changed");
    }
}

fn emitValueRebase(e: Author, d: ValueRebaseDefinition, node: Definition) Error!void {
    const b = e.b;
    const Body = @FieldType(g.Value, "body");
    const info = @typeInfo(Body).@"union";
    var cases: [info.field_types.len]Case = undefined;
    inline for (info.field_types, 0..) |Payload, i| {
        const variable = try b.variable(try projection.schema(Payload, b));
        const tag: g.ValueTag = @fromBackingInt(@intCast(i));
        cases[i] = .{ .variable = variable, .body = switch (tag) {
            .scalar, .blob => try b.pure(try e.variant(d.result, 0, e.unit_value)),
            .reference, .owned => try valueReferenceChange(e, d, node, tag, variable),
        } };
    }
    try b.define(d.rebase, try b.term(.{ .match_sum = .{
        .value = try e.field(try e.param(d.rebase, 0), 1),
        .cases = &cases,
    } }));
}

fn valueReferenceChange(
    e: Author,
    d: ValueRebaseDefinition,
    node: Definition,
    comptime tag: g.ValueTag,
    variable: Id,
) Error!Id {
    const b = e.b;
    const original = try e.param(d.rebase, 0);
    const payload = try b.reference(variable);
    const old = if (tag == .owned) try e.field(payload, 0) else payload;
    const mapped = try b.variable(try projection.schema(g.NodeRef, b));
    const replacement = try b.reference(mapped);
    const next = if (tag == .owned) try e.replace(payload, 0, replacement) else replacement;
    const body = try projection.schema(@FieldType(g.Value, "body"), b);
    const changed = try e.replace(original, 1, try e.variant(body, @backingInt(tag), next));
    return b.bind(mapped, try e.call(node.rebase, &.{
        old, try e.param(d.rebase, 1),
    }), try e.when(
        try e.binary(.equal, try e.field(old, 0), try e.field(replacement, 0)),
        try b.pure(try e.variant(d.result, 0, e.unit_value)),
        try b.pure(try e.variant(d.result, 1, changed)),
    ));
}

fn contains(comptime T: type, comptime Ref: type) bool {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        var pending: []const type = &.{T};
        var at: usize = 0;
        while (at < pending.len) : (at += 1) {
            const Current = pending[at];
            if (Current == g.NodeRef or Current == g.BlobRef) {
                if (Current == Ref) break :blk true;
                continue;
            }
            switch (@typeInfo(Current)) {
                .pointer => |info| pending = pending ++ .{info.child},
                .optional => |info| pending = pending ++ .{info.child},
                .array => |info| pending = pending ++ .{info.child},
                .@"struct" => |info| for (info.field_types) |Field| {
                    pending = pending ++ .{Field};
                },
                .@"union" => |info| for (info.field_types) |Field| {
                    pending = pending ++ .{Field};
                },
                else => {},
            }
        }
        break :blk false;
    };
}

pub fn define(comptime T: type, b: *source.Builder) Error!Definition {
    return ReferenceDomain(T, g.NodeRef).define(b);
}
pub fn defineBlobs(comptime T: type, b: *source.Builder) Error!Definition {
    return ReferenceDomain(T, g.BlobRef).define(b);
}

const Case = std.meta.Elem(@FieldType(@FieldType(source.ast.Term, "match_sum"), "cases"));

const Form = enum { absent, reference, product, sum, optional, sequence };

const Child = struct {
    bearing: bool,
    schema: projection.Lowering,
    define: ?*const fn (*source.Builder) Error!Definition,
};

const Shape = struct {
    record: []const u8,
    reference: []const u8,
    form: Form,
    schema: projection.Lowering,
    reference_schema: projection.Lowering,
    children: []const Child,
};

const Lookup = struct {
    reference: []const u8,
    record: []const u8,
    schema: Id,
};

fn ReferenceDomain(comptime T: type, comptime Ref: type) type {
    _ = data.schema.native.info(T);
    return struct {
        const shape = shapeOf(T, Ref);
        fn define(b: *source.Builder) Error!Definition {
            const count = shape.children.len;
            var ids: [if (shape.form == .product) 3 * count else 0]Id = undefined;
            var cases: [if (shape.form == .sum) 2 * count else 0]Case = undefined;
            return defineShape(b, &shape, &ids, &cases);
        }
    };
}

fn formOf(comptime T: type, comptime Ref: type) Form {
    if (!contains(T, Ref)) return .absent;
    if (T == Ref) return .reference;
    return switch (@typeInfo(T)) {
        .@"struct" => .product,
        .@"union" => .sum,
        .optional => .optional,
        .pointer => .sequence,
        else => @compileError("unsupported reference-bearing guest record " ++ @typeName(T)),
    };
}

fn childTypes(comptime T: type, comptime form: Form) []const type {
    return switch (form) {
        .absent, .reference => &.{},
        .product => @typeInfo(T).@"struct".field_types,
        .sum => @typeInfo(T).@"union".field_types,
        .optional => &.{@typeInfo(T).optional.child},
        .sequence => &.{@typeInfo(T).pointer.child},
    };
}

fn shapeOf(comptime T: type, comptime Ref: type) Shape {
    const form = comptime formOf(T, Ref);
    const types = comptime childTypes(T, form);
    const children = comptime blk: {
        var result: [types.len]Child = undefined;
        for (types, &result) |Field, *child| {
            const bearing = form != .product or contains(Field, Ref);
            child.* = .{
                .bearing = bearing,
                .schema = projection.lowering(Field),
                .define = if (bearing) ReferenceDomain(Field, Ref).define else null,
            };
        }
        break :blk result;
    };
    return .{
        .record = @typeName(T),
        .reference = @typeName(Ref),
        .form = form,
        .schema = projection.lowering(T),
        .reference_schema = projection.lowering(Ref),
        .children = &children,
    };
}

fn defineShape(b: *source.Builder, shape: *const Shape, ids: []Id, cases: []Case) Error!Definition {
    const schema = try shape.schema(b);
    // NodeRef and BlobRef have the same ordinary shape but different meaning.
    const cache = try b.specialization(Definition, "kosmos.semantic.references/2", Lookup{
        .reference = shape.reference,
        .record = shape.record,
        .schema = schema,
    });
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const reference = try shape.reference_schema(b);
    const refs = try tables.define(b, reference);
    const map = try maps.define(b, reference);
    const d: Definition = .{
        .walk = try b.declare(&.{ schema, refs.table }, refs.table, &.{}, &.{}),
        .rebase = try b.declare(&.{ schema, map.tree }, schema, &.{}, &.{}),
        .references = try b.declare(&.{schema}, refs.table, &.{}, &.{}),
        .refs = refs,
        .map = map,
    };
    try b.define(d.references, try e.call(d.walk, &.{
        try e.param(d.references, 0), try refs.empty(b),
    }));
    const walk_input = try e.param(d.walk, 0);
    const prior = try e.param(d.walk, 1);
    const input = try e.param(d.rebase, 0);
    const mapping = try e.param(d.rebase, 1);
    const domain: Domain = .{
        .b = b,
        .e = e,
        .schema = schema,
        .d = d,
        .refs = refs,
        .map = map,
        .walk_input = walk_input,
        .prior = prior,
        .input = input,
        .mapping = mapping,
    };
    try emitDomain(shape, domain, reference, ids, cases);
    return cache.finish(b, d);
}

fn emitDomain(
    shape: *const Shape,
    domain: Domain,
    reference: Id,
    ids: []Id,
    cases: []Case,
) Error!void {
    const b = domain.b;
    const e = domain.e;
    const d = domain.d;
    const refs = domain.refs;
    const map = domain.map;
    const prior = domain.prior;
    const input = domain.input;
    const mapping = domain.mapping;
    const walk_input = domain.walk_input;
    switch (shape.form) {
        .absent => {
            try b.define(d.walk, try b.pure(prior));
            try b.define(d.rebase, try b.pure(input));
        },
        .reference => {
            try b.define(d.walk, try e.call(refs.append, &.{ prior, walk_input }));
            const found = try b.variable(map.optional);
            const nil = try b.variable(e.unit);
            const present = try b.variable(reference);
            try b.define(d.rebase, try b.bind(found, try e.call(
                map.get,
                &.{ mapping, try e.field(input, 0) },
            ), try b.term(.{ .match_sum = .{ .value = try b.reference(found), .cases = &.{
                .{ .variable = nil, .body = try b.pure(input) },
                .{ .variable = present, .body = try b.pure(try b.reference(present)) },
            } } })));
        },
        .product => try emitStruct(shape.children, ids, domain),
        .sum => try emitUnion(shape.children, cases, domain),
        .optional => try emitOptional(shape.children[0], domain),
        .sequence => try emitSlice(shape.children[0], domain),
    }
}
fn defineDomainRebaseDefinition(
    schema: Id,
    e: Author,
    d: Definition,
    input: Id,
    mapping: Id,
    nil: Id,
    present: Id,
    changed: Id,
    child: anytype,
    value: Id,
) Error!void {
    try e.b.define(d.rebase, try e.b.term(.{ .match_sum = .{ .value = input, .cases = &.{
        .{ .variable = nil, .body = try e.b.pure(input) },
        .{
            .variable = present,
            .body = try e.b.bind(
                changed,
                try e.call(child.rebase, &.{
                    value,
                    mapping,
                }),
                try e.b.pure(try e.variant(
                    schema,
                    1,
                    try e.b.reference(changed),
                )),
            ),
        },
    } } }));
}

fn defineDomainWalkDefinition(
    e: Author,
    d: Definition,
    walk_input: Id,
    prior: Id,
    nil: Id,
    child: anytype,
    optional: Id,
    pair_var: Id,
    head: Id,
    rest: Id,
    walked: Id,
) Error!void {
    try e.b.define(d.walk, try e.b.term(.{ .match_sum = .{ .value = try e.b.primitive(
        optional,
        .sequence_pop,
        &.{walk_input},
        0,
    ), .cases = &.{
        .{ .variable = nil, .body = try e.b.pure(prior) },
        .{
            .variable = pair_var,
            .body = try e.b.bind(
                walked,
                try e.call(child.walk, &.{
                    head,
                    prior,
                }),
                try e.call(d.walk, &.{ rest, try e.b.reference(walked) }),
            ),
        },
    } } }));
}

fn defineDomainLoopDefinition(
    e: Author,
    nil: Id,
    changed: Id,
    child: anytype,
    output: anytype,
    optional: Id,
    pair_var: Id,
    head: Id,
    rest: Id,
    loop: Id,
    source_values: Id,
    map_value: Id,
    prior_values: Id,
    appended: Id,
) Error!void {
    try e.b.define(loop, try e.b.term(.{ .match_sum = .{ .value = try e.b.primitive(
        optional,
        .sequence_pop,
        &.{source_values},
        0,
    ), .cases = &.{
        .{ .variable = nil, .body = try e.b.pure(prior_values) },
        .{ .variable = pair_var, .body = try e.b.bind(changed, try e.call(
            child.rebase,
            &.{ head, map_value },
        ), try e.b.bind(appended, try e.call(output.append, &.{
            prior_values, try e.b.reference(changed),
        }), try e.call(loop, &.{ rest, map_value, try e.b.reference(appended) }))) },
    } } }));
}

fn emitStruct(children: []const Child, ids: []Id, c: Domain) Error!void {
    const b = c.b;
    const e = c.e;
    const refs = c.refs;
    const prior = c.prior;
    const input = c.input;

    const count = children.len;
    const result_fields = ids[0..count];
    const changed = ids[count .. 2 * count];
    const accumulators = ids[2 * count .. 3 * count];
    var current = prior;
    for (children, 0..) |child, i| {
        if (child.bearing) {
            changed[i] = try b.variable(try child.schema(b));
            accumulators[i] = try b.variable(refs.table);
            result_fields[i] = try b.reference(changed[i]);
            current = try b.reference(accumulators[i]);
        } else result_fields[i] = try e.field(input, i);
    }
    const walk = try b.pure(current);
    const rebase = try b.pure(try e.tuple(c.schema, result_fields));
    try emitStructFields(children, changed, accumulators, walk, rebase, c);
}

fn emitStructFields(
    children: []const Child,
    changed: []const Id,
    accumulators: []const Id,
    tail_walk: Id,
    tail_rebase: Id,
    c: Domain,
) Error!void {
    const b = c.b;
    const e = c.e;
    var walk = tail_walk;
    var rebase = tail_rebase;
    for (0..children.len) |reverse| {
        const i = children.len - 1 - reverse;
        const define_child = children[i].define orelse continue;
        const child = try define_child(b);
        var previous = c.prior;
        for (children[0..i], accumulators[0..i]) |earlier, accumulator| {
            if (earlier.bearing) previous = try b.reference(accumulator);
        }
        walk = try b.bind(accumulators[i], try e.call(child.walk, &.{
            try e.field(c.walk_input, i), previous,
        }), walk);
        rebase = try b.bind(changed[i], try e.call(
            child.rebase,
            &.{ try e.field(c.input, i), c.mapping },
        ), rebase);
    }
    try b.define(c.d.walk, walk);
    try b.define(c.d.rebase, rebase);
}

fn emitUnion(children: []const Child, cases: []Case, c: Domain) Error!void {
    const b = c.b;
    const e = c.e;
    const walk_cases = cases[0..children.len];
    const rebase_cases = cases[children.len..][0..children.len];
    for (children, walk_cases, rebase_cases, 0..) |field, *walk_case, *rebase_case, i| {
        const variable = try b.variable(try field.schema(b));
        const value = try b.reference(variable);
        const child = try field.define.?(b);
        const changed = try b.variable(try field.schema(b));
        walk_case.* = .{
            .variable = variable,
            .body = try e.call(child.walk, &.{ value, c.prior }),
        };
        rebase_case.* = .{
            .variable = variable,
            .body = try b.bind(
                changed,
                try e.call(child.rebase, &.{
                    value,
                    c.mapping,
                }),
                try b.pure(try e.variant(
                    c.schema,
                    @intCast(i),
                    try b.reference(changed),
                )),
            ),
        };
    }
    try b.define(c.d.walk, try b.term(.{ .match_sum = .{
        .value = c.walk_input,
        .cases = walk_cases,
    } }));
    try b.define(c.d.rebase, try b.term(.{ .match_sum = .{
        .value = c.input,
        .cases = rebase_cases,
    } }));
}

fn emitOptional(field: Child, c: Domain) Error!void {
    const b = c.b;
    const e = c.e;
    const schema = c.schema;
    const d = c.d;
    const walk_input = c.walk_input;
    const prior = c.prior;
    const input = c.input;
    const mapping = c.mapping;

    const child = try field.define.?(b);
    const nil = try b.variable(e.unit);
    const present = try b.variable(try field.schema(b));
    const value = try b.reference(present);
    const changed = try b.variable(try field.schema(b));
    try b.define(d.walk, try b.term(.{ .match_sum = .{ .value = walk_input, .cases = &.{
        .{ .variable = nil, .body = try b.pure(prior) },
        .{ .variable = present, .body = try e.call(child.walk, &.{ value, prior }) },
    } } }));
    try defineDomainRebaseDefinition(
        schema,
        e,
        d,
        input,
        mapping,
        nil,
        present,
        changed,
        child,
        value,
    );
}

fn emitSlice(field: Child, c: Domain) Error!void {
    const b = c.b;
    const e = c.e;
    const schema = c.schema;
    const d = c.d;
    const refs = c.refs;
    const map = c.map;
    const walk_input = c.walk_input;
    const prior = c.prior;
    const input = c.input;
    const mapping = c.mapping;

    const child = try field.define.?(b);
    const child_type = try field.schema(b);
    const output = try tables.define(b, child_type);
    const pair_type = try b.schema(.{ .product = &.{ child_type, schema } });
    const optional = try b.schema(.{ .sum = &.{ e.unit, pair_type } });
    const nil = try b.variable(e.unit);
    const pair_var = try b.variable(pair_type);
    const pair = try b.reference(pair_var);
    const head = try e.field(pair, 0);
    const rest = try e.field(pair, 1);
    const walked = try b.variable(refs.table);
    try defineDomainWalkDefinition(
        e,
        d,
        walk_input,
        prior,
        nil,
        child,
        optional,
        pair_var,
        head,
        rest,
        walked,
    );
    const loop = try b.declare(
        &.{ schema, map.tree, output.table },
        output.table,
        &.{},
        &.{},
    );
    const source_values = try e.param(loop, 0);
    const map_value = try e.param(loop, 1);
    const prior_values = try e.param(loop, 2);
    const changed = try b.variable(child_type);
    const appended = try b.variable(output.table);
    try defineDomainLoopDefinition(
        e,
        nil,
        changed,
        child,
        output,
        optional,
        pair_var,
        head,
        rest,
        loop,
        source_values,
        map_value,
        prior_values,
        appended,
    );
    const collected = try b.variable(output.table);
    try b.define(d.rebase, try b.bind(collected, try e.call(loop, &.{
        input, mapping, try output.empty(b),
    }), try e.call(output.to_sequence, &.{try b.reference(collected)})));
}

const Domain = struct {
    b: *source.Builder,
    e: Author,
    schema: Id,
    d: Definition,
    refs: tables.Definition,
    map: maps.Definition,
    walk_input: Id,
    prior: Id,
    input: Id,
    mapping: Id,
};
