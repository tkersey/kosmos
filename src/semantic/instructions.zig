//! Guest instruction evaluation. The evolving machine and guest fault are
//! explicit ordinary values; native guest execution is never called here.
const data = @import("horos_data");
const source = @import("horos").source;
const machines = @import("machine.zig");
const projection = @import("projection.zig");
const values = @import("values.zig");
const scalar = @import("scalar.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;

pub const Outcome = values.Outcome;
pub const Definition = struct { evaluate: Id, result: Id, outcome: Id };

pub fn define(b: *source.Builder, machine: machines.Definition) Error!Definition {
    const cache = try b.specialization(
        Definition,
        "kosmos.semantic.instructions/1",
        machine.schema,
    );
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const ordinary = try values.define(b, machine);
    const scalars = try scalar.define(b);
    const aggregate = try @import("aggregate.zig").define(b, machine);
    const edges = try @import("edges.zig").define(b, machine);
    const collection = try @import("collection_instructions.zig").define(b, machine);
    const memory = try @import("memory_instructions.zig").define(b, machine);
    const blobs = try @import("blob_instructions.zig").define(b, machine);
    const instruction = try projection.schema(data.activation.Instruction, b);
    const outcome = try projection.schema(Outcome, b);
    const result = try b.schema(.{ .product = &.{ machine.schema, outcome } });
    const d: Definition = .{
        .evaluate = try b.declare(&.{
            machine.schema,                            machine.frames.schema, instruction,
            try projection.schema(projection.Step, b),
        }, result, &.{}, &.{}),
        .result = result,
        .outcome = outcome,
    };

    var emission: EvaluationBuilder = .{
        .e = e,
        .ordinary = ordinary,
        .scalars = scalars,
        .aggregate = aggregate,
        .edges = edges,
        .collection = collection,
        .memory = memory,
        .blobs = blobs,
        .outcome = outcome,
        .result = result,
        .d = d,
        .b = b,
        .machine = machine,
    };
    try emission.emitOperands();
    try emission.emitScalarResult();
    try emission.emitRawOperations();
    try emission.emitScalarDispatch();
    try emission.emitLiteralDispatch();
    try emission.emitAggregateDispatch();
    try emission.emitVariantDispatch();
    try emission.emitSelectionDispatch();
    try emission.emitFamilyDispatch();
    try b.define(d.evaluate, try emission.emitIndexedDispatch());
    return cache.finish(b, d);
}

pub fn is(e: Author, opcode: Id, expected: data.program.Opcode) Error!Id {
    const tag = try e.b.primitive(try e.b.scalar(u32), .enum_tag, &.{opcode}, 0);
    return e.binary(.equal, tag, try e.b.constant(u32, @backingInt(expected)));
}

const Slot = @typeInfo(Route).@"union".tag_type.?;
const slot_count = @typeInfo(Slot).@"enum".field_names.len;
const Route = union(enum) {
    binary: void,
    equal: void,
    unary: void,
    move: void,
    constant: void,
    construct: void,
    field: void,
    variant_tag: void,
    variant_payload: void,
    select: void,
    collection: void,
    memory: void,
    blob: void,
};

fn slotOf(opcode: data.program.Opcode) ?Slot {
    return switch (opcode) {
        .blob_span => null,
        .integer_add,
        .integer_sub,
        .integer_mul,
        .integer_div,
        .integer_rem,
        .integer_bit_and,
        .integer_bit_or,
        .integer_bit_xor,
        .less,
        => .binary,
        .equal => .equal,
        .integer_bit_not, .integer_convert, .enum_tag, .boolean_not => .unary,
        .move => .move,
        .constant => .constant,
        .product, .variant, .sequence => .construct,
        .field => .field,
        .variant_tag => .variant_tag,
        .variant_payload => .variant_payload,
        .select => .select,
        .sequence_length,
        .sequence_get,
        .sequence_append,
        .sequence_concat,
        .sequence_pop,
        .sequence_set,
        .sequence_take,
        .sequence_pop_last,
        => .collection,
        .computation,
        .cell_new,
        .cell_get,
        .cell_set,
        .package,
        .unpack,
        .resource_pack,
        .resource_unpack,
        .clone_resumption,
        => .memory,
        .blob_length,
        .blob_concat,
        .blob_slice,
        .blob_compare,
        .blob_byte,
        .text_scalar,
        .text_integer,
        .blob_from_byte,
        => .blob,
    };
}

const Prepared = union(enum) {
    constant: void,
    word: void,
    move: void,
    binary: void,
    unary: void,
    select: void,
    field: void,
    payload: void,
    tag: void,
    index: void,
    equal: void,
    generic: void,
};
const prepared_count = @typeInfo(Prepared).@"union".field_names.len;
const prepared_table = table: {
    const names = @typeInfo(projection.Route).@"enum".field_names;
    if (names.len != prepared_count) @compileError("prepared routes differ");
    var table: [prepared_count]Prepared = undefined;
    for (names, 0..) |name, at| {
        if (@backingInt(@field(projection.Route, name)) != at) @compileError("sparse route");
        table[at] = @unionInit(Prepared, name, {});
    }
    break :table table;
};

const route_table = table: {
    const info = @typeInfo(data.program.Opcode).@"enum";
    var table: [@import("../base/profile.zig").guest_opcodes]Route = undefined;
    var filled: [table.len]bool = @splat(false);
    for (info.field_names, info.field_values) |name, value| {
        const slot = slotOf(@field(data.program.Opcode, name)) orelse continue;
        table[value] = @unionInit(Route, @tagName(slot), {});
        filled[value] = true;
    }
    for (filled) |present| if (!present) @compileError("opcode tags are not dense");
    break :table table;
};

fn defineRawFinish(
    e: Author,
    outcome: Id,
    result: Id,
    input: Id,
    result_type: Id,
    fault: Id,
    raw_result: Id,
    raw_bits: Id,
    raw_scalar: Id,
) Error!Id {
    return try e.b.term(
        .{
            .match_sum = .{
                .value = try e.b.reference(raw_result),
                .cases = &.{
                    .{
                        .variable = raw_bits,
                        .body = try e.b.pure(
                            try e.tuple(
                                result,
                                &.{
                                    input,
                                    try e.variant(
                                        outcome,
                                        2,
                                        try e.tuple(
                                            raw_scalar,
                                            &.{ result_type, try e.b.reference(raw_bits) },
                                        ),
                                    ),
                                },
                            ),
                        ),
                    },
                    .{ .variable = fault, .body = try e.b.pure(try e.tuple(result, &.{
                        input, try e.variant(outcome, 1, try e.b.reference(fault)),
                    })) },
                },
            },
        },
    );
}

fn defineLiteral(
    e: Author,
    ordinary: anytype,
    outcome: Id,
    result: Id,
    input: Id,
    literal_result: Id,
    constant: Id,
) Error!Id {
    return try e.b.bind(literal_result, try e.call(
        ordinary.literal,
        &.{ input, constant },
    ), try e.b.pure(
        try e.tuple(
            result,
            &.{
                try e.field(try e.b.reference(
                    literal_result,
                ), 0),
                try e.variant(outcome, 0, try e.field(try e.b.reference(literal_result), 1)),
            },
        ),
    ));
}

fn defineSuccess(e: Author, outcome: Id, result: Id, produced_value: Id) Error!Id {
    return try e.b.pure(
        try e.tuple(
            result,
            &.{
                try e.field(produced_value, 0),
                try e.variant(outcome, 0, try e.field(produced_value, 1)),
            },
        ),
    );
}

fn defineVariantTag(
    e: Author,
    ordinary: anytype,
    outcome: Id,
    result: Id,
    input: Id,
    result_type: Id,
    left: Id,
    read_left: Id,
    tag: Id,
    tag_result: Id,
    read_tag: Id,
) Error!Id {
    return try e.b.bind(
        left,
        read_left,
        try e.b.bind(
            tag,
            read_tag,
            try e.b.bind(
                tag_result,
                try e.call(ordinary.natural, &.{
                    result_type,
                    try e.b.reference(tag),
                }),
                try e.b.pure(try e.tuple(result, &.{ input, try e.variant(
                    outcome,
                    0,
                    try e.b.reference(tag_result),
                ) })),
            ),
        ),
    );
}

fn defineMismatch(e: Author, outcome: Id, result: Id, input: Id) Error!Id {
    return try e.b.pure(
        try e.tuple(
            result,
            &.{
                input,
                try e.variant(outcome, 1, try e.literal(data.program.Fault, .invalid_variant)),
            },
        ),
    );
}

const EvaluationBuilder = struct {
    e: Author,
    ordinary: values.Definition,
    scalars: scalar.Definition,
    aggregate: @import("aggregate.zig").Definition,
    edges: @import("edges.zig").Definition,
    collection: @import("collection_instructions.zig").Definition,
    memory: @import("memory_instructions.zig").Definition,
    blobs: @import("blob_instructions.zig").Definition,
    outcome: Id,
    result: Id,
    d: Definition,
    b: *source.Builder,
    machine: machines.Definition,
    input: Id = undefined,
    frame: Id = undefined,
    code: Id = undefined,
    result_type: Id = undefined,
    step: Id = undefined,
    opcode: Id = undefined,
    operands: Id = undefined,
    schemas: Id = undefined,
    literals: Id = undefined,
    left: Id = undefined,
    right: Id = undefined,
    l: Id = undefined,
    r: Id = undefined,
    fault: Id = undefined,
    read_left: Id = undefined,
    read_right: Id = undefined,
    raw_binary: Id = undefined,
    word: Id = undefined,
    raw_unary: Id = undefined,
    routes: [slot_count]?Id = @splat(null),
    produced: Id = undefined,
    success: Id = undefined,
    immediate: Id = undefined,

    fn emitOperands(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        self.input = try e.param(self.d.evaluate, 0);
        self.frame = try e.param(self.d.evaluate, 1);
        self.code = try e.param(self.d.evaluate, 2);
        self.step = try e.param(self.d.evaluate, 3);
        self.result_type = try e.field(self.step, machines.index(projection.Step, "result"));
        self.opcode = try e.field(self.code, machines.index(data.activation.Instruction, "opcode"));
        self.operands = try e.field(self.code, machines.index(
            data.activation.Instruction,
            "operands",
        ));
        const program = try e.field(
            try self.machine.field(e, self.input, .program),
            machines.index(projection.Program, "code"),
        );
        self.schemas = try e.field(program, machines.index(data.activation.Program, "schemas"));
        self.literals = try e.field(program, machines.index(data.activation.Program, "constants"));
        self.left = try b.variable(self.ordinary.value);
        self.right = try b.variable(self.ordinary.value);
        self.l = try b.reference(self.left);
        self.r = try b.reference(self.right);
    }

    fn emitScalarResult(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        self.fault = try b.variable(try projection.schema(data.program.Fault, b));
        self.read_left = try e.call(self.machine.frames.read, &.{
            self.frame, try e.required(self.operands, e.zero),
        });
        self.read_right = try e.call(self.machine.frames.read, &.{
            self.frame, try e.required(self.operands, e.one),
        });
    }

    fn slotOutcome(self: *EvaluationBuilder, taken: Id) Error!Id {
        const b = self.b;
        const e = self.e;
        const found = try b.variable(try projection.schema(@import("frames.zig").Slot, b));
        const absent = try b.variable(e.unit);
        const held = try b.variable(self.ordinary.value);
        const raw = try b.variable(try projection.schema(@import("frames.zig").Scalar, b));
        const finish = struct {
            fn outcome(s: *EvaluationBuilder, tag: u64, payload: Id) Error!Id {
                return s.b.pure(try s.e.tuple(s.result, &.{
                    s.input, try s.e.variant(s.outcome, tag, payload),
                }));
            }
        };
        return b.bind(found, taken, try b.term(.{ .match_sum = .{
            .value = try b.reference(found),
            .cases = &.{
                .{ .variable = absent, .body = try e.fail() },
                .{ .variable = held, .body = try finish.outcome(self, 0, try b.reference(held)) },
                .{ .variable = raw, .body = try finish.outcome(self, 2, try b.reference(raw)) },
            },
        } }));
    }

    fn emitRawOperations(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const raw_left = try b.variable(e.integer);
        const raw_right = try b.variable(e.integer);
        const raw_result = try b.variable(self.scalars.raw_result);
        const raw_bits = try b.variable(e.integer);
        const raw_scalar = try projection.schema(@import("frames.zig").Scalar, b);
        const raw_finish = try defineRawFinish(
            e,
            self.outcome,
            self.result,
            self.input,
            self.result_type,
            self.fault,
            raw_result,
            raw_bits,
            raw_scalar,
        );
        const operand = try e.payload(
            try e.field(self.step, machines.index(projection.Step, "operand")),
            1,
        );
        const read = struct {
            fn at(s: *EvaluationBuilder, ordinal: Id) Error!Id {
                return s.e.call(s.machine.frames.read_raw, &.{
                    s.frame, try s.e.required(s.operands, ordinal),
                });
            }
        };
        self.raw_binary = try b.bind(raw_left, try read.at(self, e.zero), try b.bind(
            raw_right,
            try read.at(self, e.one),
            try b.bind(raw_result, try e.call(self.scalars.binary_shaped, &.{
                self.opcode, operand, try b.reference(raw_left), try b.reference(raw_right),
            }), raw_finish),
        ));
        self.raw_unary = try b.bind(raw_left, try read.at(self, e.zero), try b.bind(
            raw_result,
            try e.call(self.scalars.unary_shaped, &.{
                self.opcode,
                operand,
                try e.field(self.step, machines.index(projection.Step, "target")),
                try b.reference(raw_left),
            }),
            raw_finish,
        ));
        self.word = try b.pure(try e.tuple(self.result, &.{ self.input, try e.variant(
            self.outcome,
            2,
            try e.tuple(raw_scalar, &.{
                self.result_type,
                try e.field(self.step, machines.index(projection.Step, "word")),
            }),
        ) }));
    }

    fn arrayEqual(self: *EvaluationBuilder) Error!Id {
        const b = self.b;
        const e = self.e;
        const bytes = try b.schema(.bytes);
        const left = try b.variable(bytes);
        const right = try b.variable(bytes);
        const order = try b.primitive(try b.scalar(i8), .blob_compare, &.{
            try b.reference(left), try b.reference(right),
        }, 0);
        const same = try e.binary(.equal, order, try b.constant(i8, 0));
        const bits = try b.primitive(e.integer, .select, &.{ same, e.one, e.zero }, 0);
        const raw_scalar = try projection.schema(@import("frames.zig").Scalar, b);
        const finish = try b.pure(try e.tuple(self.result, &.{
            self.input,
            try e.variant(self.outcome, 2, try e.tuple(raw_scalar, &.{ self.result_type, bits })),
        }));
        const lhs = try e.call(self.ordinary.bytes, &.{ self.input, self.l });
        const rhs = try e.call(self.ordinary.bytes, &.{ self.input, self.r });
        const compare = try b.bind(left, lhs, try b.bind(right, rhs, finish));
        return b.bind(self.left, self.read_left, try b.bind(self.right, self.read_right, compare));
    }

    fn emitScalarDispatch(self: *EvaluationBuilder) Error!void {
        const e = self.e;
        self.routes[@backingInt(Slot.binary)] = try e.fail();
        self.routes[@backingInt(Slot.equal)] = try e.fail();
        self.routes[@backingInt(Slot.unary)] = try e.fail();
        self.routes[@backingInt(Slot.move)] = try self.slotOutcome(try e.call(
            self.machine.frames.take,
            &.{ self.frame, try e.required(self.operands, e.zero) },
        ));
    }

    fn emitLiteralDispatch(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const literal_result = try b.variable(self.ordinary.result);
        const constant = try e.required(self.literals, try e.field(self.code, machines.index(
            data.activation.Instruction,
            "immediate",
        )));
        const literal = try defineLiteral(
            e,
            self.ordinary,
            self.outcome,
            self.result,
            self.input,
            literal_result,
            constant,
        );
        self.routes[@backingInt(Slot.constant)] = literal;
    }

    fn emitAggregateDispatch(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        self.produced = try b.variable(self.ordinary.result);
        const produced_value = try b.reference(self.produced);
        self.success = try defineSuccess(e, self.outcome, self.result, produced_value);
        self.immediate = try e.field(self.code, machines.index(
            data.activation.Instruction,
            "immediate",
        ));
        const children = try b.variable(try projection.schema([]const data.graph.Value, b));
        const construct = try b.bind(children, try e.call(
            self.edges.collect,
            &.{ self.frame, self.operands },
        ), try b.bind(self.produced, try e.call(self.aggregate.construct, &.{
            self.input, self.result_type, self.immediate, try b.reference(children),
        }), self.success));
        self.routes[@backingInt(Slot.construct)] = construct;
        const project_field = try b.bind(
            self.left,
            self.read_left,
            try b.bind(self.produced, try e.call(
                self.aggregate.field,
                &.{ self.input, self.l, self.immediate },
            ), self.success),
        );
        self.routes[@backingInt(Slot.field)] = project_field;
    }

    fn emitVariantDispatch(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const tag = try b.variable(e.integer);
        const tag_result = try b.variable(self.ordinary.value);
        const read_tag = try e.call(self.aggregate.tag, &.{ self.input, self.l });
        const variant_tag = try defineVariantTag(
            e,
            self.ordinary,
            self.outcome,
            self.result,
            self.input,
            self.result_type,
            self.left,
            self.read_left,
            tag,
            tag_result,
            read_tag,
        );
        self.routes[@backingInt(Slot.variant_tag)] = variant_tag;
        const mismatch = try defineMismatch(e, self.outcome, self.result, self.input);
        const payload = try b.bind(
            self.left,
            self.read_left,
            try b.bind(tag, read_tag, try e.when(try e.binary(
                .equal,
                try b.reference(tag),
                self.immediate,
            ), try b.bind(
                self.produced,
                try e.call(self.aggregate.payload, &.{ self.input, self.l }),
                self.success,
            ), mismatch)),
        );
        self.routes[@backingInt(Slot.variant_payload)] = payload;
    }

    fn emitSelectionDispatch(self: *EvaluationBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const condition = try b.variable(e.integer);
        const selected = try b.primitive(e.integer, .select, &.{
            try e.binary(.equal, try b.reference(condition), e.one),
            try e.required(self.operands, e.one),
            try e.required(self.operands, try b.constant(u64, 2)),
        }, 0);
        self.routes[@backingInt(Slot.select)] = try b.bind(condition, try e.call(
            self.machine.frames.read_raw,
            &.{ self.frame, try e.required(self.operands, e.zero) },
        ), try self.slotOutcome(try e.call(self.machine.frames.take, &.{ self.frame, selected })));
    }

    fn emitFamilyDispatch(self: *EvaluationBuilder) Error!void {
        const arguments = &.{ self.input, self.frame, self.code, self.result_type };
        self.routes[@backingInt(Slot.collection)] = try self.e.call(
            self.collection.evaluate,
            arguments,
        );
        self.routes[@backingInt(Slot.memory)] = try self.e.call(self.memory.evaluate, arguments);
        self.routes[@backingInt(Slot.blob)] = try self.e.call(self.blobs.evaluate, arguments);
    }

    fn emitIndexedDispatch(self: *EvaluationBuilder) Error!Id {
        const generic = try self.dispatch(Route, &route_table, self.opcode, &self.routes);
        var prepared: [prepared_count]?Id = undefined;
        const r = self.routes;
        prepared[@backingInt(projection.Route.constant)] = r[@backingInt(Slot.constant)];
        prepared[@backingInt(projection.Route.word)] = self.word;
        prepared[@backingInt(projection.Route.move)] = r[@backingInt(Slot.move)];
        prepared[@backingInt(projection.Route.binary)] = self.raw_binary;
        prepared[@backingInt(projection.Route.unary)] = self.raw_unary;
        prepared[@backingInt(projection.Route.select)] = r[@backingInt(Slot.select)];
        prepared[@backingInt(projection.Route.field)] = r[@backingInt(Slot.field)];
        prepared[@backingInt(projection.Route.payload)] = r[@backingInt(Slot.variant_payload)];
        prepared[@backingInt(projection.Route.tag)] = r[@backingInt(Slot.variant_tag)];
        prepared[@backingInt(projection.Route.index)] = r[@backingInt(Slot.collection)];
        prepared[@backingInt(projection.Route.equal)] = try self.arrayEqual();
        prepared[@backingInt(projection.Route.generic)] = generic;
        return self.dispatch(Prepared, &prepared_table, try self.e.field(
            self.step,
            machines.index(projection.Step, "route"),
        ), &prepared);
    }

    fn dispatch(
        self: *EvaluationBuilder,
        comptime Union: type,
        comptime entries: []const Union,
        selector: Id,
        bodies: []const ?Id,
    ) Error!Id {
        const b = self.b;
        const e = self.e;
        const route = try projection.schema(Union, b);
        const table = try e.literal([]const Union, entries);
        const tag = try b.primitive(try b.scalar(u32), .enum_tag, &.{selector}, 0);
        const index = try e.convert(tag, e.integer, false);
        const optional = try b.schema(.{ .sum = &.{ e.unit, route } });
        const found = try b.primitive(optional, .sequence_get, &.{ table, index }, 0);
        const Case = @typeInfo(@FieldType(
            @FieldType(source.ast.Term, "match_sum"),
            "cases",
        )).pointer.child;
        var cases: [@typeInfo(Union).@"union".field_names.len]Case = undefined;
        for (&cases, bodies) |*case, target| case.* = .{
            .variable = try b.variable(e.unit),
            .body = target orelse return error.InvalidSource,
        };
        const selected = try b.variable(route);
        const routed = try b.term(.{ .match_sum = .{
            .value = try b.reference(selected),
            .cases = &cases,
        } });
        return b.term(.{ .match_sum = .{ .value = found, .cases = &.{
            .{ .variable = try b.variable(e.unit), .body = try e.fail() },
            .{ .variable = selected, .body = routed },
        } } });
    }
};
