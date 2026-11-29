//! Persistent numeric tables, implemented entirely as first-order Horos code.
//! The forest holds complete binary trees, newest chunk first, in increasing
//! size order. Carry merges equal chunks with the older tree on the left.
//! Append touches at most one path through the forest; update copies only its
//! forest prefix and tree path. Retained roots share every unchanged subtree.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;

pub const Definition = struct {
    element: Id,
    tree: Id,
    branch: Id,
    forest: Id,
    cons: Id,
    table: Id,
    optional: Id,
    sequence: Id,
    size: Id,
    carry: Id,
    get_tree: Id,
    get_forest: Id,
    set_tree: Id,
    set_forest: Id,
    append: Id,
    get: Id,
    set: Id,
    from_sequence: Id,
    to_sequence: Id,
    valid: Id,

    pub fn empty(self: Definition, b: *source.Builder) Error!Id {
        const e = try Author.init(b);
        return e.tuple(self.table, &.{ e.zero, try e.variant(self.forest, 0, e.unit_value) });
    }
};

pub fn define(b: *source.Builder, element: Id) Error!Definition {
    const cache = try b.specialization(Definition, "kosmos.semantic.table/1", element);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const tree = try b.reserveSchema();
    const branch = try b.schema(.{ .product = &.{ tree, tree, e.integer } });
    try b.defineSchema(tree, .{ .sum = &.{ element, branch } });
    const forest = try b.reserveSchema();
    const cons = try b.schema(.{ .product = &.{ tree, forest } });
    try b.defineSchema(forest, .{ .sum = &.{ e.unit, cons } });
    const table = try b.schema(.{ .product = &.{ e.integer, forest } });
    const optional = try b.schema(.{ .sum = &.{ e.unit, element } });
    const sequence = try b.schema(.{ .seq = element });
    const d: Definition = .{
        .element = element,
        .tree = tree,
        .branch = branch,
        .forest = forest,
        .cons = cons,
        .table = table,
        .optional = optional,
        .sequence = sequence,
        .size = try b.declare(&.{tree}, e.integer, &.{}, &.{}),
        .carry = try b.declare(&.{ tree, forest }, forest, &.{}, &.{}),
        .get_tree = try b.declare(&.{ tree, e.integer }, optional, &.{}, &.{}),
        .get_forest = try b.declare(&.{ forest, e.integer, e.integer }, optional, &.{}, &.{}),
        .set_tree = try b.declare(&.{ tree, e.integer, element }, tree, &.{}, &.{}),
        .set_forest = try b.declare(&.{ forest, e.integer, element }, forest, &.{}, &.{}),
        .append = try b.declare(&.{ table, element }, table, &.{}, &.{}),
        .get = try b.declare(&.{ table, e.integer }, optional, &.{}, &.{}),
        .set = try b.declare(&.{ table, e.integer, element }, table, &.{}, &.{}),
        .from_sequence = try b.declare(&.{sequence}, table, &.{}, &.{}),
        .to_sequence = try b.declare(&.{table}, sequence, &.{}, &.{}),
        .valid = try b.declare(&.{table}, e.boolean, &.{}, &.{}),
    };
    try emitSize(e, d);
    try emitCarry(e, d);
    try emitGet(e, d);
    try emitTreeSet(e, d);
    try emitForestSet(e, d);
    try emitPublic(e, d);
    try emitProjections(e, d);
    try emitValidation(e, d);
    return cache.finish(b, d);
}

fn emitValidation(e: Author, d: Definition) Error!void {
    const b = e.b;
    const yes = try b.pure(try b.constant(bool, true));
    const no = try b.pure(try b.constant(bool, false));
    const two = try b.constant(u64, 2);
    const tree_valid = try b.declare(&.{ d.tree, e.integer }, e.boolean, &.{}, &.{});
    const forest_valid = try b.declare(&.{ d.forest, e.integer, e.integer }, e.boolean, &.{}, &.{});
    try emitTreeValid(e, d, yes, no, two, tree_valid);
    try emitForestValid(e, d, yes, no, tree_valid, forest_valid);
    const table_value = try e.param(d.valid, 0);
    try b.define(d.valid, try e.call(forest_valid, &.{
        try e.field(table_value, 1), e.zero, try e.field(table_value, 0),
    }));
}

fn emitProjections(e: Author, d: Definition) Error!void {
    const b = e.b;
    const popped = try b.schema(.{ .product = &.{ d.element, d.sequence } });
    const optional = try b.schema(.{ .sum = &.{ e.unit, popped } });
    const fill = try b.declare(&.{ d.sequence, d.table }, d.table, &.{}, &.{});
    {
        const values = try e.param(fill, 0);
        const prior = try e.param(fill, 1);
        const missing = try b.variable(e.unit);
        const parts = try b.variable(popped);
        const next = try b.variable(d.table);
        const pair = try b.reference(parts);
        try b.define(fill, try b.term(.{ .match_sum = .{
            .value = try b.primitive(optional, .sequence_pop, &.{values}, 0),
            .cases = &.{
                .{ .variable = missing, .body = try b.pure(prior) },
                .{ .variable = parts, .body = try b.bind(next, try e.call(
                    d.append,
                    &.{ prior, try e.field(pair, 0) },
                ), try e.call(fill, &.{ try e.field(pair, 1), try b.reference(next) })) },
            },
        } }));
    }
    try b.define(d.from_sequence, try e.call(fill, &.{
        try e.param(d.from_sequence, 0), try d.empty(b),
    }));

    try emitSequence(e, d, d.sequence, null, d.to_sequence);
}

/// Fuse element conversion with the ordered tree fold. Each table node is
/// visited once; conversion does not repeatedly look up and append each ID.
pub fn mapToSequence(b: *source.Builder, d: Definition, element: Id, convert: Id) Error!Id {
    const e = try Author.init(b);
    const sequence = try b.schema(.{ .seq = element });
    const result = try b.declare(&.{d.table}, sequence, &.{}, &.{});
    try emitSequence(e, d, sequence, convert, result);
    return result;
}

fn emitSequence(e: Author, d: Definition, sequence: Id, convert: ?Id, result: Id) Error!void {
    const b = e.b;
    // Projection follows tree structure, so concatenation copies at most one
    // level per element. It does not grow a flat output one element at a time.
    const tree_sequence = try b.declare(&.{d.tree}, sequence, &.{}, &.{});
    const forest_sequence = try b.declare(&.{d.forest}, sequence, &.{}, &.{});
    {
        const leaf = try b.variable(d.element);
        const branch = try b.variable(d.branch);
        const left = try b.variable(sequence);
        const right = try b.variable(sequence);
        const pair = try b.reference(branch);
        const combine = try b.bind(left, try e.call(
            tree_sequence,
            &.{try e.field(pair, 0)},
        ), try b.bind(right, try e.call(
            tree_sequence,
            &.{try e.field(pair, 1)},
        ), try b.pure(try b.primitive(sequence, .sequence_concat, &.{
            try b.reference(left), try b.reference(right),
        }, 0))));
        const leaf_body = if (convert) |function| blk: {
            const converted = try b.variable(b.schemas.items[@intCast(sequence)].seq);
            break :blk try b.bind(converted, try e.call(
                function,
                &.{try b.reference(leaf)},
            ), try b.pure(try b.primitive(sequence, .sequence, &.{try b.reference(converted)}, 0)));
        } else try b.pure(try b.primitive(sequence, .sequence, &.{try b.reference(leaf)}, 0));
        try b.define(tree_sequence, try b.term(.{ .match_sum = .{
            .value = try e.param(tree_sequence, 0),
            .cases = &.{
                .{ .variable = leaf, .body = leaf_body },
                .{ .variable = branch, .body = combine },
            },
        } }));
    }
    {
        const nil = try b.variable(e.unit);
        const cons = try b.variable(d.cons);
        const head = try b.variable(sequence);
        const tail = try b.variable(sequence);
        const pair = try b.reference(cons);
        const combine = try b.bind(head, try e.call(
            tree_sequence,
            &.{try e.field(pair, 0)},
        ), try b.bind(tail, try e.call(
            forest_sequence,
            &.{try e.field(pair, 1)},
        ), try b.pure(try b.primitive(sequence, .sequence_concat, &.{
            try b.reference(tail), try b.reference(head),
        }, 0))));
        try b.define(forest_sequence, try b.term(.{ .match_sum = .{
            .value = try e.param(forest_sequence, 0),
            .cases = &.{
                .{ .variable = nil, .body = try b.pure(
                    try b.primitive(sequence, .sequence, &.{}, 0),
                ) },
                .{ .variable = cons, .body = combine },
            },
        } }));
    }
    try b.define(result, try e.call(forest_sequence, &.{try e.field(try e.param(result, 0), 1)}));
}

fn emitSize(e: Author, d: Definition) Error!void {
    const leaf = try e.b.variable(d.element);
    const branch = try e.b.variable(d.branch);
    try e.b.define(d.size, try e.b.term(.{ .match_sum = .{
        .value = try e.param(d.size, 0),
        .cases = &.{
            .{ .variable = leaf, .body = try e.b.pure(e.one) },
            .{ .variable = branch, .body = try e.b.pure(
                try e.field(try e.b.reference(branch), 2),
            ) },
        },
    } }));
}

fn emitCarry(e: Author, d: Definition) Error!void {
    const b = e.b;
    const tree = try e.param(d.carry, 0);
    const forest = try e.param(d.carry, 1);
    const nil = try b.variable(e.unit);
    const pair = try b.variable(d.cons);
    const head = try e.field(try b.reference(pair), 0);
    const tail = try e.field(try b.reference(pair), 1);
    const size = try b.variable(e.integer);
    const head_size = try b.variable(e.integer);
    const size_ref = try b.reference(size);
    const head_size_ref = try b.reference(head_size);
    const prepend = try b.pure(try e.variant(d.forest, 1, try e.tuple(d.cons, &.{ tree, forest })));
    const merged = try e.variant(d.tree, 1, try e.tuple(d.branch, &.{ head, tree, try e.binary(
        .integer_add,
        size_ref,
        head_size_ref,
    ) }));
    const carry = try b.bind(
        size,
        try e.call(d.size, &.{
            tree,
        }),
        try b.bind(
            head_size,
            try e.call(d.size, &.{
                head,
            }),
            try e.when(
                try e.binary(.equal, size_ref, head_size_ref),
                try e.call(d.carry, &.{ merged, tail }),
                prepend,
            ),
        ),
    );
    try b.define(d.carry, try b.term(.{ .match_sum = .{ .value = forest, .cases = &.{
        .{ .variable = nil, .body = prepend },
        .{ .variable = pair, .body = carry },
    } } }));
}

fn emitGet(e: Author, d: Definition) Error!void {
    const b = e.b;
    const tree_index = try e.param(d.get_tree, 1);
    const leaf = try b.variable(d.element);
    const branch = try b.variable(d.branch);
    const node = try b.reference(branch);
    const half = try e.binary(.integer_div, try e.field(node, 2), try b.constant(u64, 2));
    const bit = try e.binary(.integer_bit_and, tree_index, half);
    const present = try b.pure(try e.variant(d.optional, 1, try b.reference(leaf)));
    const descend = try e.when(
        try e.binary(.equal, bit, e.zero),
        try e.call(d.get_tree, &.{ try e.field(node, 0), tree_index }),
        try e.call(d.get_tree, &.{ try e.field(node, 1), tree_index }),
    );
    try b.define(d.get_tree, try b.term(.{ .match_sum = .{
        .value = try e.param(d.get_tree, 0),
        .cases = &.{
            .{ .variable = leaf, .body = present },
            .{ .variable = branch, .body = descend },
        },
    } }));

    const nil = try b.variable(e.unit);
    const cons = try b.variable(d.cons);
    const pair = try b.reference(cons);
    const index = try e.param(d.get_forest, 1);
    const end = try e.param(d.get_forest, 2);
    const start = try b.variable(e.integer);
    const start_ref = try b.reference(start);
    const chunk = try b.bind(start, try b.pure(try e.binary(
        .integer_bit_and,
        end,
        try e.binary(.integer_sub, end, e.one),
    )), try e.when(
        try e.binary(.less, index, start_ref),
        try e.call(d.get_forest, &.{ try e.field(pair, 1), index, start_ref }),
        try e.call(d.get_tree, &.{ try e.field(pair, 0), index }),
    ));
    try b.define(d.get_forest, try b.term(.{ .match_sum = .{
        .value = try e.param(d.get_forest, 0),
        .cases = &.{
            .{ .variable = nil, .body = try e.fail() },
            .{ .variable = cons, .body = chunk },
        },
    } }));

    const table = try e.param(d.get, 0);
    const requested = try e.param(d.get, 1);
    const count = try e.field(table, 0);
    try b.define(d.get, try e.when(
        try e.binary(.less, requested, count),
        try e.call(d.get_forest, &.{ try e.field(table, 1), requested, count }),
        try b.pure(try e.variant(d.optional, 0, e.unit_value)),
    ));
}

fn emitTreeSet(e: Author, d: Definition) Error!void {
    const b = e.b;
    const tree = try e.param(d.set_tree, 0);
    const offset = try e.param(d.set_tree, 1);
    const replacement = try e.param(d.set_tree, 2);
    const leaf = try b.variable(d.element);
    const branch = try b.variable(d.branch);
    const node = try b.reference(branch);
    const left = try e.field(node, 0);
    const right = try e.field(node, 1);
    const right_size = try b.variable(e.integer);
    const size = try b.reference(right_size);
    const changed = try b.variable(d.tree);
    const in_right = try b.bind(changed, try e.call(
        d.set_tree,
        &.{ right, offset, replacement },
    ), try b.pure(try e.variant(d.tree, 1, try e.replace(node, 1, try b.reference(changed)))));
    const left_offset = try e.binary(.integer_sub, offset, size);
    const in_left = try b.bind(changed, try e.call(
        d.set_tree,
        &.{ left, left_offset, replacement },
    ), try b.pure(try e.variant(d.tree, 1, try e.replace(node, 0, try b.reference(changed)))));
    const descend = try b.bind(right_size, try e.call(d.size, &.{right}), try e.when(
        try e.binary(.less, offset, size),
        in_right,
        in_left,
    ));
    try b.define(d.set_tree, try b.term(.{ .match_sum = .{ .value = tree, .cases = &.{
        .{ .variable = leaf, .body = try e.when(try e.binary(.equal, offset, e.zero), try b.pure(
            try e.variant(d.tree, 0, replacement),
        ), try e.fail()) },
        .{ .variable = branch, .body = descend },
    } } }));
}

fn emitForestSet(e: Author, d: Definition) Error!void {
    const b = e.b;
    const forest = try e.param(d.set_forest, 0);
    const offset = try e.param(d.set_forest, 1);
    const replacement = try e.param(d.set_forest, 2);
    const nil = try b.variable(e.unit);
    const cons = try b.variable(d.cons);
    const pair = try b.reference(cons);
    const head = try e.field(pair, 0);
    const tail = try e.field(pair, 1);
    const head_size = try b.variable(e.integer);
    const size = try b.reference(head_size);
    const next_offset = try e.binary(.integer_sub, offset, size);
    const changed_tree = try b.variable(d.tree);
    const changed_tail = try b.variable(d.forest);
    const here = try b.bind(
        changed_tree,
        try e.call(d.set_tree, &.{ head, offset, replacement }),
        try b.pure(try e.variant(d.forest, 1, try e.replace(
            pair,
            0,
            try b.reference(changed_tree),
        ))),
    );
    const rest = try b.bind(
        changed_tail,
        try e.call(d.set_forest, &.{ tail, next_offset, replacement }),
        try b.pure(try e.variant(d.forest, 1, try e.replace(
            pair,
            1,
            try b.reference(changed_tail),
        ))),
    );
    const descend = try b.bind(head_size, try e.call(d.size, &.{head}), try e.when(
        try e.binary(.less, offset, size),
        here,
        rest,
    ));
    try b.define(d.set_forest, try b.term(.{ .match_sum = .{ .value = forest, .cases = &.{
        .{ .variable = nil, .body = try e.fail() },
        .{ .variable = cons, .body = descend },
    } } }));
}

fn emitPublic(e: Author, d: Definition) Error!void {
    const b = e.b;
    {
        const table = try e.param(d.append, 0);
        const value = try e.param(d.append, 1);
        const count = try e.field(table, 0);
        const forest = try b.variable(d.forest);
        const appended = try b.bind(forest, try e.call(d.carry, &.{
            try e.variant(d.tree, 0, value), try e.field(table, 1),
        }), try b.pure(try e.tuple(d.table, &.{
            try e.binary(.integer_add, count, e.one), try b.reference(forest),
        })));
        // u64 exhaustion is representation exhaustion, never an arbitrary quota.
        try b.define(d.append, try e.when(try e.binary(
            .less,
            count,
            try b.constant(u64, std.math.maxInt(u64)),
        ), appended, try e.fail()));
    }
    const table = try e.param(d.set, 0);
    const index = try e.param(d.set, 1);
    const count = try e.field(table, 0);
    const offset = try e.binary(.integer_sub, try e.binary(.integer_sub, count, e.one), index);
    const result = try b.variable(d.forest);
    const body = try b.bind(result, try e.call(d.set_forest, &.{
        try e.field(table, 1), offset, try e.param(d.set, 2),
    }), try b.pure(try e.tuple(d.table, &.{ count, try b.reference(result) })));
    try b.define(d.set, try e.when(try e.binary(.less, index, count), body, try e.fail()));
}

fn emitValidationBranchBody(
    e: Author,
    no: Id,
    two: Id,
    expected: Id,
    pair: Id,
    descend: Id,
) Error!Id {
    return try e.when(
        try e.binary(.less, e.one, expected),
        try e.when(
            try e.binary(.equal, try e.field(pair, 2), expected),
            try e.when(try e.binary(
                .equal,
                try e.binary(.integer_rem, expected, two),
                e.zero,
            ), descend, no),
            no,
        ),
        no,
    );
}

fn emitValidationDescend(
    e: Author,
    no: Id,
    tree_valid: Id,
    forest_valid: Id,
    pair: Id,
    remaining: Id,
    head: Id,
    size_ref: Id,
    checked: Id,
) Error!Id {
    return try e.b.bind(
        checked,
        try e.call(tree_valid, &.{
            head,
            size_ref,
        }),
        try e.when(
            try e.b.reference(checked),
            try e.call(
                forest_valid,
                &.{
                    try e.field(pair, 1),
                    size_ref,
                    try e.binary(.integer_sub, remaining, size_ref),
                },
            ),
            no,
        ),
    );
}

fn emitValidationBody(
    e: Author,
    d: Definition,
    no: Id,
    descend: Id,
    previous: Id,
    remaining: Id,
    head: Id,
    size: Id,
    size_ref: Id,
) Error!Id {
    return try e.b.bind(
        size,
        try e.call(d.size, &.{
            head,
        }),
        try e.when(
            try e.binary(.less, previous, size_ref),
            try e.when(try e.binary(.less, remaining, size_ref), no, descend),
            no,
        ),
    );
}

fn emitTreeValid(e: Author, d: Definition, yes: Id, no: Id, two: Id, tree_valid: Id) Error!void {
    const expected = try e.param(tree_valid, 1);
    const leaf = try e.b.variable(d.element);
    const branch = try e.b.variable(d.branch);
    const pair = try e.b.reference(branch);
    const half = try e.binary(.integer_div, expected, two);
    const left = try e.b.variable(e.boolean);
    const descend = try e.b.bind(left, try e.call(
        tree_valid,
        &.{ try e.field(pair, 0), half },
    ), try e.when(try e.b.reference(left), try e.call(
        tree_valid,
        &.{ try e.field(pair, 1), half },
    ), no));
    const branch_body = try emitValidationBranchBody(e, no, two, expected, pair, descend);
    try e.b.define(tree_valid, try e.b.term(.{ .match_sum = .{
        .value = try e.param(tree_valid, 0),
        .cases = &.{
            .{ .variable = leaf, .body = try e.when(
                try e.binary(.equal, expected, e.one),
                yes,
                no,
            ) },
            .{ .variable = branch, .body = branch_body },
        },
    } }));
}

fn emitForestValid(
    e: Author,
    d: Definition,
    yes: Id,
    no: Id,
    tree_valid: Id,
    forest_valid: Id,
) Error!void {
    const previous = try e.param(forest_valid, 1);
    const remaining = try e.param(forest_valid, 2);
    const nil = try e.b.variable(e.unit);
    const cons = try e.b.variable(d.cons);
    const pair = try e.b.reference(cons);
    const head = try e.field(pair, 0);
    const size = try e.b.variable(e.integer);
    const size_ref = try e.b.reference(size);
    const checked = try e.b.variable(e.boolean);
    const descend = try emitValidationDescend(
        e,
        no,
        tree_valid,
        forest_valid,
        pair,
        remaining,
        head,
        size_ref,
        checked,
    );
    const body = try emitValidationBody(
        e,
        d,
        no,
        descend,
        previous,
        remaining,
        head,
        size,
        size_ref,
    );
    try e.b.define(forest_valid, try e.b.term(.{ .match_sum = .{
        .value = try e.param(forest_valid, 0),
        .cases = &.{
            .{ .variable = nil, .body = try e.when(
                try e.binary(.equal, remaining, e.zero),
                yes,
                no,
            ) },
            .{ .variable = cons, .body = body },
        },
    } }));
}
