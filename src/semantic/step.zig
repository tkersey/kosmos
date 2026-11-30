//! Staged instruction transitions. A successful result commits one guest work
//! unit; a fault leaves failure/unwind selection to the enclosing guest rule.
const data = @import("horos_data");
const source = @import("horos").source;
const projection = @import("projection.zig");
const machines = @import("machine.zig");
const instructions = @import("instructions.zig");
const Author = @import("author.zig").Author;
const Id = data.program.Id;
const Error = source.Error;

pub const Definition = struct {
    activation: Id,
    instruction: Id,
    instruction_at: Id,
    control: Id,
    control_at: Id,
    active: Id,
    activated: Id,
    result: Id,
};

pub fn define(b: *source.Builder, machine: machines.Definition) Error!Definition {
    const cache = try b.specialization(Definition, "kosmos.semantic.step/1", machine.schema);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const evaluate = try instructions.define(b, machine);
    const fault_type = try projection.schema(data.program.Fault, b);
    const failed = try b.schema(.{ .product = &.{ machine.schema, fault_type } });
    const result = try b.schema(.{ .sum = &.{ machine.schema, failed } });
    const ids = try projection.schema([]const Id, b);
    const flags = try projection.schema([]const bool, b);
    const instruction_schema = try projection.schema(data.activation.Instruction, b);
    const activation = try b.schema(.{ .product = &.{ machine.schema, machine.nodes.element } });
    const d: Definition = .{
        .activation = activation,
        .instruction = try b.declare(&.{activation}, result, &.{}, &.{}),
        .instruction_at = try b.declare(&.{
            activation,
            e.integer,
            instruction_schema,
            ids,
            e.integer,
            e.integer,
            flags,
            e.boolean,
        }, result, &.{}, &.{}),
        .control = try b.declare(&.{activation}, result, &.{}, &.{}),
        .control_at = try b.declare(&.{
            activation, try projection.schema(data.activation.Terminator, b),
        }, result, &.{}, &.{}),
        .active = try b.declare(&.{machine.schema}, result, &.{}, &.{}),
        .activated = try b.declare(&.{activation}, result, &.{}, &.{}),
        .result = result,
    };
    const controls = try @import("control.zig").define(b, machine);
    var emission: TransitionBuilder = .{
        .e = e,
        .evaluate = evaluate,
        .fault_type = fault_type,
        .result = result,
        .d = d,
        .controls = controls,
        .b = b,
        .machine = machine,
    };
    try emission.emitInstructionInput();
    try emission.emitFrameAdvance();
    try emission.emitRetainedSuccess();
    try emission.emitOperandConsumption();
    try emission.emitFailureRule();
    try emission.emitFailureLiteral();
    try emission.emitDispatch();
    return cache.finish(b, d);
}

fn emitBlobRetention(e: Author, machine: machines.Definition) Error!Id {
    const b = e.b;
    const slots = machine.frames.slots;
    const aliases = try b.declare(&.{ slots.tree, e.integer }, e.boolean, &.{}, &.{});
    try emitAliases(e, slots, aliases);
    const entry = try b.declare(&.{
        machine.schema, machine.frames.schema, machine.frames.schema, e.integer, machine.schema,
    }, machine.schema, &.{}, &.{});
    const before = try e.param(entry, 0);
    const next = try e.param(entry, 4);
    const value = try b.variable(try projection.schema(data.graph.Value, b));
    const blob_id = try e.field(try e.payload(
        try e.field(try b.reference(value), 1),
        @backingInt(data.graph.ValueTag.blob),
    ), 0);
    const blob = try b.variable(machine.blobs.optional);
    const bytes = try e.field(
        try e.payload(try b.reference(blob), 1),
        machines.index(data.graph.Blob, "bytes"),
    );
    const length = try b.primitive(e.integer, .blob_length, &.{bytes}, 0);
    const live = try b.variable(e.boolean);
    const collector = try @import("collect.zig").define(b, machine);
    const retain = try b.pure(next);
    const collect = try emitBlobRetentionCollect(
        e,

        aliases,
        entry,
        next,
        blob_id,
        live,
        collector,
        retain,
    );
    const choose = try e.when(try e.binary(
        .less,
        length,
        try b.constant(u64, 64 << 10),
    ), retain, collect);
    try b.define(entry, try b.bind(value, try e.call(machine.frames.read, &.{
        try e.param(entry, 1), try e.param(entry, 3),
    }), try b.bind(blob, try e.call(machine.blobs.get, &.{
        try machine.field(e, before, .blobs), blob_id,
    }), choose)));
    return entry;
}

fn emitConsume(e: Author, machine: machines.Definition) Error!Id {
    const b = e.b;
    const ids = try projection.schema([]const Id, b);
    const flags = try projection.schema([]const bool, b);
    const entry = try b.declare(&.{
        machine.frames.schema, ids, ids, flags,
    }, machine.frames.schema, &.{}, &.{});
    const loop = try b.declare(&.{
        machine.frames.schema, ids, ids, flags, e.integer,
    }, machine.frames.schema, &.{}, &.{});
    const frame = try e.param(loop, 0);
    const operands = try e.param(loop, 1);
    const layout = try e.param(loop, 2);
    const copy = try e.param(loop, 3);
    const index = try e.param(loop, 4);
    const next = try e.binary(.integer_add, index, e.one);
    const slot = try e.required(operands, index);
    const schema = try e.required(layout, slot);
    const cleared = try b.variable(machine.frames.schema);
    const keep = try e.call(loop, &.{ frame, operands, layout, copy, next });
    const clear = try b.bind(cleared, try e.call(
        machine.frames.clear,
        &.{ frame, slot },
    ), try e.call(loop, &.{ try b.reference(cleared), operands, layout, copy, next }));
    try b.define(loop, try e.when(try e.binary(.less, index, try b.primitive(
        e.integer,
        .sequence_length,
        &.{operands},
        0,
    )), try e.when(try e.required(copy, schema), keep, clear), try b.pure(frame)));
    try b.define(entry, try e.call(loop, &.{
        try e.param(entry, 0),
        try e.param(entry, 1),
        try e.param(entry, 2),
        try e.param(entry, 3),
        e.zero,
    }));
    return entry;
}

fn emitFindFailure(e: Author, find_failure: Id) Error!void {
    const list = try e.param(find_failure, 0);
    const wanted = try e.param(find_failure, 1);
    const at = try e.param(find_failure, 2);
    const candidate = try e.required(list, at);
    const same = try e.binary(.equal, try e.b.primitive(
        try e.b.scalar(u32),
        .enum_tag,
        &.{try e.field(candidate, 0)},
        0,
    ), try e.b.primitive(try e.b.scalar(u32), .enum_tag, &.{wanted}, 0));
    try e.b.define(
        find_failure,
        try e.when(
            same,
            try e.b.pure(try e.field(
                candidate,
                1,
            )),
            try e.call(find_failure, &.{ list, wanted, try e.binary(.integer_add, at, e.one) }),
        ),
    );
}

fn emitInstruction(machine: machines.Definition, e: Author, d: Definition) Error!void {
    const activation = try e.param(d.instruction, 0);
    const state = try e.field(activation, 0);
    const selected_program = try machine.field(e, state, .program);
    const selected_code = try e.field(
        selected_program,
        machines.index(projection.Program, "code"),
    );
    const record = try e.field(activation, 1);
    const active_control = try e.payload(try e.field(record, 0), 0);
    const active_frame = try e.payload(try e.field(record, 1), 1);
    const address = try e.field(active_control, machines.index(data.graph.Control, "block"));
    const at = try e.field(active_frame, 0);
    const block = try e.required(try e.field(
        selected_code,
        machines.index(data.activation.Program, "blocks"),
    ), address);
    const function = try e.required(try e.field(selected_code, machines.index(
        data.activation.Program,
        "functions",
    )), try e.field(block, machines.index(data.activation.Block, "function")));
    const slots = try e.field(try e.field(
        function,
        machines.index(data.activation.Function, "layout"),
    ), 0);
    const descriptor = try e.required(try e.field(block, machines.index(
        data.activation.Block,
        "instructions",
    )), at);
    const destination_type = try e.required(slots, try e.field(descriptor, machines.index(
        data.activation.Instruction,
        "destination",
    )));
    const copies = try e.field(try e.field(
        selected_program,
        machines.index(projection.Program, "uses"),
    ), machines.index(data.traits.Facts, "copy"));
    try e.b.define(d.instruction, try e.call(d.instruction_at, &.{
        activation,                    at, descriptor, slots, destination_type, address, copies,
        try e.b.constant(bool, false),
    }));
}

fn emitControl(
    machine: machines.Definition,
    e: Author,
    result: Id,
    d: Definition,
    controls: anytype,
    comptime descriptor: bool,
) Error!void {
    const function = if (descriptor) d.control_at else d.control;
    const activation = try e.param(function, 0);
    const state = try e.field(activation, 0);
    const node = try e.field(activation, 1);
    const changed = try e.b.variable(machine.schema);
    const counted = try e.replace(
        try e.b.reference(changed),
        @backingInt(machines.Field.work),
        try e.binary(.integer_add, try machine.field(e, state, .work), e.one),
    );
    try e.b.define(function, try e.b.bind(
        changed,
        if (descriptor)
            try e.call(controls.execute_at, &.{ state, try e.param(function, 1), node })
        else
            try e.call(controls.execute, &.{ state, node }),
        try e.b.pure(try e.variant(result, 0, counted)),
    ));
}

fn emitActivated(machine: machines.Definition, e: Author, d: Definition) Error!void {
    const activation = try e.param(d.activated, 0);
    const state = try e.field(activation, 0);
    const record = try e.field(activation, 1);
    const active_control = try e.payload(try e.field(record, 0), 0);
    const active_frame = try e.payload(try e.field(record, 1), 1);
    const active_block = try @import("edges.zig").block(
        e,
        try machine.field(e, state, .program),
        try e.field(active_control, 0),
    );
    const count = try e.b.primitive(
        e.integer,
        .sequence_length,
        &.{try e.field(active_block, machines.index(
            data.activation.Block,
            "instructions",
        ))},
        0,
    );
    try e.b.define(d.activated, try e.when(try e.binary(
        .less,
        try e.field(active_frame, 0),
        count,
    ), try e.call(d.instruction, &.{activation}), try e.call(d.control, &.{activation})));
}

fn emitActive(
    machine: machines.Definition,
    e: Author,
    result: Id,
    d: Definition,
    controls: anytype,
) Error!void {
    const state = try e.param(d.active, 0);
    const root = try @import("control.zig").roots(e, machine, state);
    const id = try e.field(try e.payload(try e.field(
        root,
        machines.index(data.graph.Roots, "current"),
    ), 1), 0);
    const selected = try e.b.variable(machine.nodes.optional);
    const record = try e.payload(try e.b.reference(selected), 1);
    try emitActivated(machine, e, d);
    const activation = try e.tuple(d.activation, &.{ state, record });
    const active = try e.b.bind(selected, try e.call(machine.nodes.get, &.{
        try machine.field(e, state, .nodes), id,
    }), try e.call(d.activated, &.{activation}));
    const unwound = try e.b.variable(machine.schema);
    const counted = try e.replace(
        try e.b.reference(unwound),
        @backingInt(machines.Field.work),
        try e.binary(.integer_add, try machine.field(e, state, .work), e.one),
    );
    const unwind = try e.b.bind(
        unwound,
        try e.call(controls.unwind.step, &.{state}),
        try e.b.pure(try e.variant(result, 0, counted)),
    );
    const status = try e.field(
        try machine.field(e, state, .header),
        machines.index(machines.Header, "status"),
    );
    try e.b.define(d.active, try e.when(try e.binary(.equal, try e.b.primitive(
        try e.b.scalar(u32),
        .enum_tag,
        &.{status},
        0,
    ), try e.b.constant(u32, @backingInt(
        data.process_state.Status.unwinding,
    ))), unwind, active));
}

fn defineFailureBody(
    e: Author,
    result: Id,
    controls: anytype,
    literal_value: Id,
    fault_unwound: Id,
    counted_failure: Id,
) Error!Id {
    return try e.b.bind(fault_unwound, try e.call(controls.unwind.fail_current, &.{
        try e.field(try e.b.reference(
            literal_value,
        ), 0),
        try e.field(try e.b.reference(
            literal_value,
        ), 1),
    }), try e.b.pure(try e.variant(result, 0, counted_failure)));
}

fn emitBlobRetentionCollect(
    e: Author,
    aliases: Id,
    entry: Id,
    next: Id,
    blob_id: Id,
    live: Id,
    collector: anytype,
    retain: Id,
) Error!Id {
    return try e.b.bind(
        live,
        try e.call(
            aliases,
            &.{
                try e.field(
                    try e.param(entry, 2),
                    @backingInt(@import("frames.zig").Field.bindings),
                ),
                blob_id,
            },
        ),
        try e.when(try e.b.reference(live), retain, try e.call(collector.run, &.{next})),
    );
}

fn emitAliases(e: Author, slots: anytype, aliases: Id) Error!void {
    const input = try e.param(aliases, 0);
    const wanted = try e.param(aliases, 1);
    const nil = try e.b.variable(e.unit);
    const leaf = try e.b.variable(slots.entry);
    const fork = try e.b.variable(slots.branch);
    const slot = try e.field(try e.b.reference(leaf), 1);
    const body = try e.field(try e.payload(slot, 0), 1);
    const absent = try e.b.pure(try e.b.constant(bool, false));
    const is_value = try @import("unwind.zig").is(e, slot, 0);
    const is_blob = try @import("unwind.zig").is(
        e,
        body,
        @backingInt(data.graph.ValueTag.blob),
    );
    const same = try e.b.pure(try e.binary(.equal, try e.field(try e.payload(
        body,
        @backingInt(data.graph.ValueTag.blob),
    ), 0), wanted));
    const left = try e.b.variable(e.boolean);
    const branch = try e.b.reference(fork);
    const search = try e.b.bind(left, try e.call(
        aliases,
        &.{ try e.field(branch, 1), wanted },
    ), try e.when(try e.b.reference(left), try e.b.pure(try e.b.reference(left)), try e.call(
        aliases,
        &.{ try e.field(branch, 2), wanted },
    )));
    try e.b.define(aliases, try e.b.term(.{ .match_sum = .{ .value = input, .cases = &.{
        .{ .variable = nil, .body = absent },
        .{ .variable = leaf, .body = try e.when(
            is_value,
            try e.when(is_blob, same, absent),
            absent,
        ) },
        .{ .variable = fork, .body = search },
    } } }));
}

const TransitionBuilder = struct {
    e: Author,
    evaluate: instructions.Definition,
    fault_type: Id,
    result: Id,
    d: Definition,
    controls: @import("control.zig").Definition,
    b: *source.Builder,
    machine: machines.Definition,
    input: Id = undefined,
    current_id: Id = undefined,
    node: Id = undefined,
    frame: Id = undefined,
    code: Id = undefined,
    position: Id = undefined,
    instruction: Id = undefined,
    layout: Id = undefined,
    result_schema: Id = undefined,
    block: Id = undefined,
    copy_facts: Id = undefined,
    virtualize: Id = undefined,
    opcode: Id = undefined,
    destination: Id = undefined,
    evaluated: Id = undefined,
    computed: Id = undefined,
    changed_machine: Id = undefined,
    value: Id = undefined,
    fault: Id = undefined,
    raw: Id = undefined,
    cleared: Id = undefined,
    written: Id = undefined,
    pruned: Id = undefined,
    nodes: Id = undefined,
    updated_node: Id = undefined,
    advanced: Id = undefined,
    success: Id = undefined,
    raw_success: Id = undefined,
    find_failure: Id = undefined,
    literal_id: Id = undefined,
    value_ops: @import("values.zig").Definition = undefined,
    literal_value: Id = undefined,
    failure_body: Id = undefined,

    fn emitInstructionInput(self: *TransitionBuilder) Error!void {
        const e = self.e;
        const activation = try e.param(self.d.instruction_at, 0);
        self.input = try e.field(activation, 0);
        const header = try self.machine.field(e, self.input, .header);
        const roots = try e.field(header, machines.index(machines.Header, "roots"));
        const current = try e.payload(try e.field(
            roots,
            machines.index(data.graph.Roots, "current"),
        ), 1);
        self.current_id = try e.field(current, 0);
        self.node = try e.field(activation, 1);
        self.frame = try e.payload(try e.field(self.node, 1), 1);
        const program = try self.machine.field(e, self.input, .program);
        self.code = try e.field(program, machines.index(projection.Program, "code"));
        self.position = try e.param(self.d.instruction_at, 1);
        self.instruction = try e.param(self.d.instruction_at, 2);
        self.layout = try e.param(self.d.instruction_at, 3);
        self.result_schema = try e.param(self.d.instruction_at, 4);
        self.block = try e.param(self.d.instruction_at, 5);
        self.copy_facts = try e.param(self.d.instruction_at, 6);
        self.virtualize = try e.param(self.d.instruction_at, 7);
        self.opcode = try e.field(self.instruction, machines.index(
            data.activation.Instruction,
            "opcode",
        ));
        self.destination = try e.field(self.instruction, machines.index(
            data.activation.Instruction,
            "destination",
        ));
    }

    fn emitFrameAdvance(self: *TransitionBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        self.evaluated = try b.variable(self.evaluate.result);
        self.computed = try b.reference(self.evaluated);
        self.changed_machine = try e.field(self.computed, 0);
        self.value = try b.variable(try projection.schema(data.graph.Value, b));
        self.fault = try b.variable(self.fault_type);
        self.raw = try b.variable(try projection.schema(@import("frames.zig").Scalar, b));
        self.cleared = try b.variable(self.machine.frames.schema);
        self.written = try b.variable(self.machine.frames.schema);
        self.pruned = try b.variable(self.machine.frames.schema);
        self.nodes = try b.variable(self.machine.nodes.table);
        const next_position = try e.binary(.integer_add, self.position, e.one);
        const updated_frame = try e.replace(try b.reference(self.pruned), 0, next_position);
        const optional_frame = b.schemas.items[@intCast(self.machine.nodes.element)].product[1];
        self.updated_node = try e.replace(
            self.node,
            1,
            try e.variant(optional_frame, 1, updated_frame),
        );
        self.advanced = try e.replace(
            self.changed_machine,
            @backingInt(machines.Field.nodes),
            try b.reference(self.nodes),
        );
        self.advanced = try e.replace(self.advanced, @backingInt(machines.Field.work), try e.binary(
            .integer_add,
            try self.machine.field(e, self.input, .work),
            e.one,
        ));
    }

    fn emitRetainedSuccess(self: *TransitionBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const retained = try b.variable(self.machine.schema);
        const blob_retention = try emitBlobRetention(e, self.machine);
        const operand = try e.required(try e.field(self.instruction, machines.index(
            data.activation.Instruction,
            "operands",
        )), e.zero);
        const finish = try e.when(
            try instructions.is(e, self.opcode, .blob_length),
            try e.call(
                blob_retention,
                &.{ self.input, self.frame, try b.reference(self.pruned), operand, self.advanced },
            ),
            try b.pure(self.advanced),
        );
        self.success = try b.bind(self.nodes, try e.call(self.machine.nodes.set, &.{
            try self.machine.field(e, self.changed_machine, .nodes),
            self.current_id,
            self.updated_node,
        }), try b.bind(retained, finish, try b.pure(try e.variant(
            self.result,
            0,
            try b.reference(retained),
        ))));
        const program = try self.machine.field(e, self.input, .program);
        const rows = try e.field(program, machines.index(projection.PlannedProgram, "kill"));
        const kill = try e.required(try e.required(rows, self.block), self.position);
        self.success = try b.bind(self.pruned, try e.call(
            self.machine.frames.drop,
            &.{ try b.reference(self.written), kill },
        ), self.success);
        self.raw_success = try b.bind(self.written, try e.call(self.machine.frames.write_raw, &.{
            try b.reference(self.cleared), self.destination, try b.reference(self.raw),
        }), self.success);
        self.success = try b.bind(self.written, try e.call(self.machine.frames.write, &.{
            try b.reference(self.cleared), self.destination, try b.reference(self.value),
        }), self.success);
    }

    fn emitOperandConsumption(self: *TransitionBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const consume = try emitConsume(e, self.machine);
        var consume_term = try e.call(consume, &.{
            self.frame,
            try e.field(self.instruction, machines.index(
                data.activation.Instruction,
                "operands",
            )),
            self.layout,
            self.copy_facts,
        });
        inline for (.{
            data.program.Opcode.variant_tag, .sequence_length, .sequence_get,
        }) |borrowed|
            consume_term = try e.when(
                try instructions.is(e, self.opcode, borrowed),
                try b.pure(self.frame),
                consume_term,
            );
        self.success = try b.bind(self.cleared, consume_term, self.success);
        self.raw_success = try b.bind(self.cleared, consume_term, self.raw_success);
    }

    fn emitFailureRule(self: *TransitionBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const failure_list = try projection.schema([]const data.program.InstructionFailure, b);
        self.find_failure = try b.declare(&.{
            failure_list, self.fault_type, e.integer,
        }, e.integer, &.{}, &.{});
        try emitFindFailure(e, self.find_failure);
        self.literal_id = try b.variable(e.integer);
        self.value_ops = try @import("values.zig").define(b, self.machine);
        self.literal_value = try b.variable(self.value_ops.result);
        const fault_unwound = try b.variable(self.machine.schema);
        const counted_failure = try e.replace(
            try b.reference(fault_unwound),
            @backingInt(machines.Field.work),
            try e.binary(.integer_add, try self.machine.field(e, self.input, .work), e.one),
        );
        self.failure_body = try defineFailureBody(
            e,
            self.result,
            self.controls,
            self.literal_value,
            fault_unwound,
            counted_failure,
        );
    }

    fn emitFailureLiteral(self: *TransitionBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        self.failure_body = try b.bind(
            self.literal_value,
            try e.call(
                self.value_ops.literal,
                &.{
                    self.changed_machine,
                    try e.required(
                        try e.field(self.code, machines.index(
                            data.activation.Program,
                            "constants",
                        )),
                        try b.reference(self.literal_id),
                    ),
                },
            ),
            self.failure_body,
        );
        self.failure_body = try b.bind(
            self.literal_id,
            try e.call(
                self.find_failure,
                &.{
                    try e.field(
                        self.instruction,
                        machines.index(data.activation.Instruction, "failures"),
                    ),
                    try b.reference(self.fault),
                    e.zero,
                },
            ),
            self.failure_body,
        );
    }

    fn emitDispatch(self: *TransitionBuilder) Error!void {
        const b = self.b;
        const e = self.e;
        const dispatch = try b.term(.{ .match_sum = .{
            .value = try e.field(self.computed, 1),
            .cases = &.{
                .{ .variable = self.value, .body = self.success },
                .{ .variable = self.fault, .body = self.failure_body },
                .{ .variable = self.raw, .body = self.raw_success },
            },
        } });
        try b.define(self.d.instruction_at, try b.bind(self.evaluated, try e.call(
            self.evaluate.evaluate,
            &.{
                self.input,         self.frame,  self.instruction,
                self.result_schema, self.layout, self.virtualize,
            },
        ), dispatch));
        try emitInstruction(self.machine, e, self.d);
        inline for (.{ false, true }) |descriptor|
            try emitControl(self.machine, e, self.result, self.d, self.controls, descriptor);
        try emitActive(self.machine, e, self.result, self.d, self.controls);
    }
};

pub const Run = struct { run: Id, result: Id };

pub fn defineRun(
    b: *source.Builder,
    machine: machines.Definition,
    step: Definition,
    fallback: Id,
) Error!Run {
    const cache = try b.specialization(Run, "kosmos.semantic.run/1", fallback);
    if (cache.cached) |saved| return saved;
    const e = try Author.init(b);
    const result = try b.schema(.{ .product = &.{ machine.schema, e.integer } });
    const run = try b.declare(&.{ machine.schema, e.integer }, result, &.{}, &.{});
    if (fallback != step.active) {
        try emitSingle(e, run, result, fallback, step.result);
        return cache.finish(b, .{ .run = run, .result = result });
    }
    const ids = try projection.schema([]const Id, b);
    const rows = try projection.schema([]const []const Id, b);
    const descriptors = try projection.schema([]const data.activation.Instruction, b);
    const steps = try projection.schema([]const projection.Step, b);
    const control = try projection.schema(data.graph.Control, b);
    const looped = try b.schema(.{ .product = &.{
        machine.schema, machine.frames.schema, control, e.integer, e.integer, e.integer,
    } });
    const controls = try @import("control.zig").define(b, machine);
    const edge = try @import("edges.zig").define(b, machine);
    const parts: RunParts = .{
        .run = run,
        .loop = try b.declare(&.{
            machine.schema, machine.frames.schema, control,   e.integer,
            descriptors,    steps,                 rows,      ids,
            e.integer,      e.integer,             e.integer,
        }, looped, &.{}, &.{}),
        .release = try b.declare(
            &.{ machine.frames.schema, ids, e.integer },
            machine.frames.schema,
            &.{},
            &.{},
        ),
        .looped = looped,
        .result = result,
        .fallback = fallback,
        .fallback_result = step.result,
        .activated = step.activated,
        .activation = step.activation,
        .local = controls.local,
        .local_result = controls.local_result,
        .start = controls.start,
        .collect = edge.collect,
        .assign = edge.assign,
    };
    try emitRelease(e, machine, parts.release);
    try emitLoop(e, machine, parts);
    try emitRun(e, machine, parts);
    return cache.finish(b, .{ .run = parts.run, .result = result });
}

fn emitSingle(e: Author, run: Id, result: Id, fallback: Id, fallback_result: Id) Error!void {
    const stepped = try e.b.variable(fallback_result);
    const after = try e.payload(try e.b.reference(stepped), 0);
    const counted = try e.b.pure(try e.tuple(result, &.{ after, e.one }));
    const state = try e.param(run, 0);
    try e.b.define(run, try e.b.bind(stepped, try e.call(fallback, &.{state}), counted));
}

const RunParts = struct {
    run: Id,
    loop: Id,
    release: Id,
    looped: Id,
    result: Id,
    fallback: Id,
    fallback_result: Id,
    activated: Id,
    activation: Id,
    local: Id,
    local_result: Id,
    start: Id,
    collect: Id,
    assign: Id,
};

fn emitRelease(e: Author, machine: machines.Definition, release: Id) Error!void {
    const frame = try e.param(release, 0);
    const slots = try e.param(release, 1);
    const index = try e.param(release, 2);
    const cleared = try e.b.variable(machine.frames.schema);
    const more = try e.b.bind(cleared, try e.call(machine.frames.clear, &.{
        frame, try e.required(slots, index),
    }), try e.call(release, &.{
        try e.b.reference(cleared), slots, try e.binary(.integer_add, index, e.one),
    }));
    const length = try e.b.primitive(e.integer, .sequence_length, &.{slots}, 0);
    try e.b.define(release, try e.when(
        try e.binary(.less, index, length),
        more,
        try e.b.pure(frame),
    ));
}

const LoopParams = struct {
    machine: Id,
    frame: Id,
    control: Id,
    current: Id,
    descriptors: Id,
    steps: Id,
    kills: Id,
    layout: Id,
    position: Id,
    budget: Id,
    done: Id,
};

fn loopParams(e: Author, loop: Id) Error!LoopParams {
    var params: LoopParams = undefined;
    inline for (@typeInfo(LoopParams).@"struct".field_names, 0..) |name, i|
        @field(params, name) = try e.param(loop, i);
    return params;
}

const LoopVariables = struct {
    record: Id,
    descriptor: Id,
    evaluated: Id,
    value: Id,
    fault: Id,
    raw: Id,
    cleared: Id,
    written: Id,
    pruned: Id,
    localized: Id,
    arguments: Id,
    started: Id,
    saved: Id,
    parked: Id,
    appended: Id,
    returned: Id,
    found: Id,
    absent: Id,
    present: Id,

    fn init(
        e: Author,
        machine: machines.Definition,
        evaluated: Id,
        localized: Id,
    ) Error!LoopVariables {
        const b = e.b;
        return .{
            .localized = try b.variable(localized),
            .arguments = try b.variable(try projection.schema([]const data.graph.Value, b)),
            .started = try b.variable(machine.frames.schema),
            .saved = try b.variable(machine.frames.schema),
            .parked = try b.variable(machine.nodes.table),
            .appended = try b.variable(machine.nodes.table),
            .returned = try b.variable(try projection.schema(data.graph.Value, b)),
            .found = try b.variable(machine.nodes.optional),
            .absent = try b.variable(e.unit),
            .present = try b.variable(try projection.schema(data.graph.NodeRef, b)),
            .record = try b.variable(try projection.schema(projection.Step, b)),
            .descriptor = try b.variable(try projection.schema(data.activation.Instruction, b)),
            .evaluated = try b.variable(evaluated),
            .value = try b.variable(try projection.schema(data.graph.Value, b)),
            .fault = try b.variable(try projection.schema(data.program.Fault, b)),
            .raw = try b.variable(try projection.schema(@import("frames.zig").Scalar, b)),
            .cleared = try b.variable(machine.frames.schema),
            .written = try b.variable(machine.frames.schema),
            .pruned = try b.variable(machine.frames.schema),
        };
    }
};

fn loopNext(
    e: Author,
    machine: machines.Definition,
    d: RunParts,
    p: LoopParams,
    v: LoopVariables,
) Error!Id {
    const b = e.b;
    const computed = try b.reference(v.evaluated);
    const next_machine = try e.replace(
        try e.field(computed, 0),
        @backingInt(machines.Field.work),
        try e.binary(.integer_add, try machine.field(e, p.machine, .work), e.one),
    );
    return e.call(d.loop, &.{
        next_machine,
        try b.reference(v.pruned),
        p.control,
        p.current,
        p.descriptors,
        p.steps,
        p.kills,
        p.layout,
        try e.binary(.integer_add, p.position, e.one),
        try e.binary(.integer_sub, p.budget, e.one),
        try e.binary(.integer_add, p.done, e.one),
    });
}

fn loopWrite(
    e: Author,
    machine: machines.Definition,
    d: RunParts,
    p: LoopParams,
    v: LoopVariables,
    comptime raw: bool,
) Error!Id {
    const b = e.b;
    const destination = try e.field(try b.reference(v.descriptor), machines.index(
        data.activation.Instruction,
        "destination",
    ));
    const drop = try b.bind(v.pruned, try e.call(machine.frames.drop, &.{
        try b.reference(v.written), try e.required(p.kills, p.position),
    }), try loopNext(e, machine, d, p, v));
    const consume = try e.call(d.release, &.{
        p.frame,
        try e.field(try b.reference(v.record), machines.index(projection.Step, "consume")),
        e.zero,
    });
    const write = try e.call(if (raw) machine.frames.write_raw else machine.frames.write, &.{
        try b.reference(v.cleared),
        destination,
        try b.reference(if (raw) v.raw else v.value),
    });
    return b.bind(v.cleared, consume, try b.bind(v.written, write, drop));
}

fn emitLoop(e: Author, machine: machines.Definition, d: RunParts) Error!void {
    const b = e.b;
    const p = try loopParams(e, d.loop);
    const evaluate = try instructions.define(b, machine);
    const v = try LoopVariables.init(e, machine, evaluate.result, d.local_result);
    const exit = try b.pure(try e.tuple(d.looped, &.{
        p.machine, p.frame, p.control, p.current, p.position, p.done,
    }));
    const record = try b.reference(v.record);
    const dispatch = try b.term(.{ .match_sum = .{
        .value = try e.field(try b.reference(v.evaluated), 1),
        .cases = &.{
            .{ .variable = v.value, .body = try loopWrite(e, machine, d, p, v, false) },
            .{ .variable = v.fault, .body = exit },
            .{ .variable = v.raw, .body = try loopWrite(e, machine, d, p, v, true) },
        },
    } });
    const evaluation = try b.bind(v.evaluated, try e.call(evaluate.evaluate, &.{
        p.machine,
        p.frame,
        try b.reference(v.descriptor),
        try e.field(record, machines.index(projection.Step, "result")),
        p.layout,
        try b.constant(bool, false),
    }), dispatch);
    const instruction = try e.required(p.descriptors, p.position);
    const step = try e.required(p.steps, p.position);
    const fetched = try b.bind(v.record, try b.pure(step), try e.when(
        try generic(e, record),
        exit,
        try b.bind(v.descriptor, try b.pure(instruction), evaluation),
    ));
    const length = try b.primitive(e.integer, .sequence_length, &.{p.steps}, 0);
    try b.define(d.loop, try e.when(try e.binary(.equal, p.budget, e.zero), exit, try e.when(
        try e.binary(.less, p.position, length),
        fetched,
        try loopControl(e, machine, d, p, v, exit),
    )));
}

const Entered = struct { descriptors: Id, steps: Id, kills: Id };

fn entered(e: Author, program: Id, block: Id) Error!Entered {
    const edges = @import("edges.zig");
    return .{
        .descriptors = try e.field(try edges.block(e, program, block), machines.index(
            data.activation.Block,
            "instructions",
        )),
        .steps = try e.required(try e.field(
            try edges.prepared(e, program),
            machines.index(projection.Prepared, "steps"),
        ), block),
        .kills = try e.required(try e.field(
            program,
            machines.index(projection.PlannedProgram, "kill"),
        ), block),
    };
}

fn transferTag(e: Author, program: Id, block: Id) Error!Id {
    return e.b.primitive(try e.b.scalar(u32), .enum_tag, &.{try e.field(
        try @import("edges.zig").exit(e, program, block),
        machines.index(projection.Exit, "route"),
    )}, 0);
}

fn local(e: Author, route: Id) Error!Id {
    return e.binary(.less, route, try e.b.constant(
        u32,
        @backingInt(projection.Transfer.call),
    ));
}

fn loopControl(
    e: Author,
    machine: machines.Definition,
    d: RunParts,
    p: LoopParams,
    v: LoopVariables,
    exit: Id,
) Error!Id {
    const b = e.b;
    const program = try machine.field(e, p.machine, .program);
    const block = try e.field(p.control, 0);
    const outcome = try b.reference(v.localized);
    const target = try e.field(outcome, 2);
    const next = try entered(e, program, target);
    const moved = try e.call(d.loop, &.{
        try e.replace(
            try e.field(outcome, 0),
            @backingInt(machines.Field.work),
            try e.binary(.integer_add, try machine.field(e, p.machine, .work), e.one),
        ),
        try e.field(outcome, 1),
        try e.replace(p.control, 0, target),
        p.current,
        next.descriptors,
        next.steps,
        next.kills,
        p.layout,
        e.zero,
        try e.binary(.integer_sub, p.budget, e.one),
        try e.binary(.integer_add, p.done, e.one),
    });
    const terminator = try e.field(
        try @import("edges.zig").block(e, program, block),
        machines.index(data.activation.Block, "terminator"),
    );
    const route = try transferTag(e, program, block);
    const s: Site = .{ .e = e, .m = machine, .d = d, .p = p, .v = v, .program = program };
    return e.when(try local(e, route), try b.bind(
        v.localized,
        try e.call(d.local, &.{ p.machine, p.frame, block, terminator }),
        moved,
    ), try e.when(try s.is(route, .call), try s.call(block, terminator), try e.when(
        try s.is(route, .return_value),
        try s.returned(terminator, exit),
        exit,
    )));
}

const Site = struct {
    e: Author,
    m: machines.Definition,
    d: RunParts,
    p: LoopParams,
    v: LoopVariables,
    program: Id,

    fn is(s: Site, route: Id, comptime transfer: projection.Transfer) Error!Id {
        return s.e.binary(.equal, route, try s.e.b.constant(u32, @backingInt(transfer)));
    }

    fn roots(s: Site, current: Id, evidence: Id) Error!Id {
        const e = s.e;
        const header = try s.m.field(e, s.p.machine, .header);
        const index = machines.index(machines.Header, "roots");
        const selected = try e.replace(try e.replace(
            try e.field(header, index),
            machines.index(data.graph.Roots, "current"),
            current,
        ), machines.index(data.graph.Roots, "evidence"), evidence);
        return e.replace(header, index, selected);
    }

    fn machine(s: Site, nodes: ?Id, current: Id, evidence: Id) Error!Id {
        const e = s.e;
        var result = try e.replace(
            s.p.machine,
            @backingInt(machines.Field.header),
            try s.roots(current, evidence),
        );
        if (nodes) |table| result = try e.replace(result, @backingInt(machines.Field.nodes), table);
        return e.replace(result, @backingInt(machines.Field.work), try e.binary(
            .integer_add,
            try s.m.field(e, s.p.machine, .work),
            e.one,
        ));
    }

    fn layout(s: Site, function: Id) Error!Id {
        const e = s.e;
        const code = try @import("edges.zig").function(e, s.program, function);
        return e.field(try e.field(code, machines.index(data.activation.Function, "layout")), 0);
    }

    fn enter(
        s: Site,
        machine_value: Id,
        frame: Id,
        control: Id,
        current: Id,
        block: Id,
        layout_value: Id,
    ) Error!Id {
        const e = s.e;
        const next = try entered(e, s.program, block);
        return e.call(s.d.loop, &.{
            machine_value,
            frame,
            control,
            current,
            next.descriptors,
            next.steps,
            next.kills,
            layout_value,
            e.zero,
            try e.binary(.integer_sub, s.p.budget, e.one),
            try e.binary(.integer_add, s.p.done, e.one),
        });
    }

    fn node(s: Site, tag: data.graph.NodeTag, record: Id, frame: ?Id) Error!Id {
        const node_type = try projection.schema(data.graph.Node, s.e.b);
        return @import("control.zig").node(
            s.e,
            s.m,
            try s.e.variant(node_type, @backingInt(tag), record),
            frame,
        );
    }

    fn here(s: Site) Error!Id {
        const control = @import("control.zig");
        return control.optionalRef(s.e, try control.reference(s.e, s.p.current));
    }

    fn call(s: Site, block: Id, terminator: Id) Error!Id {
        const e = s.e;
        const b = e.b;
        const v = s.v;
        const p = s.p;
        const T = @FieldType(data.activation.Terminator, "call");
        const operation = try e.payload(terminator, @backingInt(data.program.TerminatorTag.call));
        const function = try e.field(operation, machines.index(T, "function"));
        const entry = try e.field(
            try @import("edges.zig").function(e, s.program, function),
            machines.index(data.activation.Function, "entry"),
        );
        const evidence = try e.field(p.control, 2);
        const started = try b.reference(v.started);
        const layout_value = try s.layout(function);
        const tail = try s.enter(
            try s.machine(null, try s.here(), evidence),
            started,
            try e.replace(p.control, 0, entry),
            p.current,
            entry,
            layout_value,
        );
        const saved_call = try s.nested(block, entry, layout_value);
        const tail_flag = try e.field(
            try @import("edges.zig").exit(e, s.program, block),
            machines.index(projection.Exit, "tail"),
        );
        return b.bind(v.arguments, try e.call(s.d.collect, &.{
            p.frame, try e.field(operation, machines.index(T, "arguments")),
        }), try b.bind(v.started, try e.call(s.d.start, &.{
            s.program, function, try b.reference(v.arguments),
        }), try e.when(tail_flag, tail, saved_call)));
    }

    fn nested(s: Site, block: Id, entry: Id, layout_value: Id) Error!Id {
        const e = s.e;
        const b = e.b;
        const v = s.v;
        const p = s.p;
        const control = @import("control.zig");
        const evidence = try e.field(p.control, 2);
        const continuation = try e.tuple(try projection.schema(data.graph.Continuation, b), &.{
            try e.field(p.control, 0),
            try e.field(p.control, 1),
            evidence,
            try e.field(p.control, 3),
        });
        const saved = try e.call(s.m.frames.drop, &.{
            try e.replace(p.frame, @backingInt(@import("frames.zig").Field.position), p.position),
            try control.captureRow(e, s.program, block),
        });
        const callee = try e.tuple(try projection.schema(data.graph.Control, b), &.{
            entry, try s.here(), evidence, try e.field(p.control, 3),
        });
        const count = try e.field(try b.reference(v.parked), 0);
        const called = try s.enter(
            try s.machine(
                try b.reference(v.appended),
                try control.optionalRef(e, try control.reference(e, count)),
                evidence,
            ),
            try b.reference(v.started),
            callee,
            count,
            entry,
            layout_value,
        );
        return b.bind(v.saved, saved, try b.bind(v.parked, try e.call(s.m.nodes.set, &.{
            try s.m.field(e, p.machine, .nodes),
            p.current,
            try s.node(.continuation, continuation, try b.reference(v.saved)),
        }), try b.bind(v.appended, try e.call(s.m.nodes.append, &.{
            try b.reference(v.parked), try s.node(.control, callee, null),
        }), called)));
    }

    fn resumed(s: Site, saved_node: Id, saved: Id, parent_id: Id) Error!Id {
        const e = s.e;
        const b = e.b;
        const v = s.v;
        const p = s.p;
        const edges = @import("edges.zig");
        const row = try edges.exitEdge(e, s.program, try e.field(saved, 0), e.zero);
        const target = try e.field(row, machines.index(projection.Edge, "block"));
        const control = try e.tuple(try projection.schema(data.graph.Control, b), &.{
            target, try e.field(saved, 1), try e.field(saved, 2), try e.field(saved, 3),
        });
        const callee = try s.node(.control, p.control, try e.replace(
            p.frame,
            @backingInt(@import("frames.zig").Field.position),
            p.position,
        ));
        const maybe_value = try projection.schema(?data.graph.Value, b);
        const function = try e.field(try edges.block(e, s.program, target), machines.index(
            data.activation.Block,
            "function",
        ));
        return b.bind(v.parked, try e.call(s.m.nodes.set, &.{
            try s.m.field(e, p.machine, .nodes), p.current, callee,
        }), try b.bind(v.started, try e.call(s.d.assign, &.{
            s.program,
            try e.payload(try e.field(saved_node, 1), 1),
            row,
            try e.variant(maybe_value, 1, try b.reference(v.returned)),
        }), try b.bind(v.appended, try e.call(s.m.nodes.set, &.{
            try b.reference(v.parked), parent_id, try s.node(.control, control, null),
        }), try s.enter(
            try s.machine(try b.reference(v.appended), try e.field(p.control, 1), try e.field(
                saved,
                2,
            )),
            try b.reference(v.started),
            control,
            parent_id,
            target,
            try s.layout(function),
        ))));
    }

    fn returned(s: Site, terminator: Id, exit: Id) Error!Id {
        const e = s.e;
        const b = e.b;
        const v = s.v;
        const p = s.p;
        const slot = try e.payload(
            terminator,
            @backingInt(data.program.TerminatorTag.return_value),
        );
        const parent = try b.reference(v.present);
        const parent_id = try e.field(parent, 0);
        const saved_node = try e.payload(try b.reference(v.found), 1);
        const tag = try b.primitive(e.integer, .variant_tag, &.{try e.field(saved_node, 0)}, 0);
        const saved = try e.payload(
            try e.field(saved_node, 0),
            @backingInt(data.graph.NodeTag.continuation),
        );
        const source_block = try e.field(saved, 0);
        const resumption = try s.resumed(saved_node, saved, parent_id);
        const read = try b.bind(v.returned, try e.call(s.m.frames.read, &.{
            p.frame, slot,
        }), resumption);
        const continued = try e.when(try e.binary(.equal, tag, try b.constant(
            u64,
            @backingInt(data.graph.NodeTag.continuation),
        )), try e.when(
            try s.is(try transferTag(e, s.program, source_block), .call),
            read,
            exit,
        ), exit);
        const present = try b.bind(v.found, try e.call(s.m.nodes.get, &.{
            try s.m.field(e, p.machine, .nodes), parent_id,
        }), continued);
        return b.term(.{ .match_sum = .{ .value = try e.field(p.control, 1), .cases = &.{
            .{ .variable = v.absent, .body = exit },
            .{ .variable = v.present, .body = present },
        } } });
    }
};

fn generic(e: Author, record: Id) Error!Id {
    const route = try e.b.primitive(try e.b.scalar(u32), .enum_tag, &.{
        try e.field(record, machines.index(projection.Step, "route")),
    }, 0);
    return e.binary(.equal, route, try e.b.constant(u32, @backingInt(projection.Route.generic)));
}

const RunVariables = struct {
    stepped: Id,
    current: Id,
    selected: Id,
    record: Id,
    steps: Id,
    taken: Id,
    looped: Id,
    restored: Id,
};

fn emitRun(e: Author, machine: machines.Definition, d: RunParts) Error!void {
    const b = e.b;
    const state = try e.param(d.run, 0);
    const v: RunVariables = .{
        .stepped = try b.variable(d.fallback_result),
        .current = try b.variable(e.integer),
        .selected = try b.variable(machine.nodes.optional),
        .record = try b.variable(machine.nodes.element),
        .steps = try b.variable(try projection.schema([]const projection.Step, b)),
        .taken = try b.variable(machine.nodes.table),
        .looped = try b.variable(d.looped),
        .restored = try b.variable(machine.nodes.table),
    };
    const stepped = try e.payload(try b.reference(v.stepped), 0);
    const fallback = try b.bind(v.stepped, try e.call(d.fallback, &.{state}), try b.pure(
        try e.tuple(d.result, &.{ stepped, e.one }),
    ));
    const record = try b.reference(v.record);
    const stepped_at = try b.bind(v.stepped, try e.call(
        d.activated,
        &.{try e.tuple(d.activation, &.{ state, record })},
    ), try b.pure(try e.tuple(d.result, &.{ stepped, e.one })));
    const frame = try e.payload(try e.field(record, 1), 1);
    const position = try e.field(frame, @backingInt(@import("frames.zig").Field.position));
    const steps = try b.reference(v.steps);
    const looping = try emitRunLoop(e, machine, d, v, state, stepped_at);
    const block = try e.field(try e.payload(try e.field(record, 0), 0), 0);
    const routed = try e.binary(
        .less,
        try transferTag(e, try machine.field(e, state, .program), block),
        try b.constant(u32, @backingInt(projection.Transfer.generic)),
    );
    const eligible = try e.when(try e.binary(
        .less,
        position,
        try b.primitive(e.integer, .sequence_length, &.{steps}, 0),
    ), try e.when(
        try generic(e, try e.required(steps, position)),
        stepped_at,
        looping,
    ), try e.when(routed, looping, stepped_at));
    const fetched = try emitRunFetch(e, machine, v, state, record, eligible);
    const status = try b.primitive(try b.scalar(u32), .enum_tag, &.{try e.field(
        try machine.field(e, state, .header),
        machines.index(machines.Header, "status"),
    )}, 0);
    try b.define(d.run, try e.when(try e.binary(.equal, status, try b.constant(
        u32,
        @backingInt(data.process_state.Status.active),
    )), fetched, fallback));
}

fn emitRunFetch(
    e: Author,
    machine: machines.Definition,
    v: RunVariables,
    state: Id,
    record: Id,
    eligible: Id,
) Error!Id {
    const b = e.b;
    const block = try e.field(
        try e.payload(try e.field(record, 0), 0),
        machines.index(data.graph.Control, "block"),
    );
    const prepared = try e.field(
        try machine.field(e, state, .program),
        machines.index(projection.PlannedProgram, "prepared"),
    );
    const steps_of = try e.required(
        try e.field(prepared, machines.index(projection.Prepared, "steps")),
        block,
    );
    const roots = try @import("control.zig").roots(e, machine, state);
    const id = try e.field(try e.payload(try e.field(
        roots,
        machines.index(data.graph.Roots, "current"),
    ), 1), 0);
    return b.bind(v.current, try b.pure(id), try b.bind(
        v.selected,
        try e.call(machine.nodes.get, &.{
            try machine.field(e, state, .nodes), try b.reference(v.current),
        }),
        try b.bind(
            v.record,
            try b.pure(try e.payload(try b.reference(v.selected), 1)),
            try b.bind(v.steps, try b.pure(steps_of), eligible),
        ),
    ));
}

fn emitRunFinish(e: Author, machine: machines.Definition, d: RunParts, v: RunVariables) Error!Id {
    const b = e.b;
    const optional_frame = b.schemas.items[@intCast(machine.nodes.element)].product[1];
    const node_type = try projection.schema(data.graph.Node, b);
    const outcome = try b.reference(v.looped);
    const after = try e.field(outcome, 0);
    const placed = try e.tuple(machine.nodes.element, &.{
        try e.variant(node_type, @backingInt(data.graph.NodeTag.control), try e.field(outcome, 2)),
        try e.variant(optional_frame, 1, try e.replace(
            try e.field(outcome, 1),
            @backingInt(@import("frames.zig").Field.position),
            try e.field(outcome, 4),
        )),
    });
    const restored = try e.replace(
        after,
        @backingInt(machines.Field.nodes),
        try b.reference(v.restored),
    );
    const done = try e.field(outcome, 5);
    const counted = try b.variable(e.integer);
    const stopped = try b.bind(v.stepped, try e.call(d.activated, &.{
        try e.tuple(d.activation, &.{ restored, placed }),
    }), try b.bind(counted, try b.pure(try e.binary(.integer_add, done, e.one)), try b.pure(
        try e.tuple(d.result, &.{
            try e.payload(try b.reference(v.stepped), 0),
            try b.reference(counted),
        }),
    )));
    return b.bind(v.restored, try e.call(machine.nodes.set, &.{
        try machine.field(e, after, .nodes), try e.field(outcome, 3), placed,
    }), try e.when(
        try e.binary(.less, done, try e.param(d.run, 1)),
        stopped,
        try b.pure(try e.tuple(d.result, &.{ restored, done })),
    ));
}

fn emitRunLoop(
    e: Author,
    machine: machines.Definition,
    d: RunParts,
    v: RunVariables,
    state: Id,
    fallback: Id,
) Error!Id {
    const b = e.b;
    const record = try b.reference(v.record);
    const frame = try e.payload(try e.field(record, 1), 1);
    const program = try machine.field(e, state, .program);
    const code = try e.field(program, machines.index(projection.PlannedProgram, "code"));
    const block = try e.field(
        try e.payload(try e.field(record, 0), 0),
        machines.index(data.graph.Control, "block"),
    );
    const code_block = try e.required(try e.field(
        code,
        machines.index(data.activation.Program, "blocks"),
    ), block);
    const function = try e.required(try e.field(
        code,
        machines.index(data.activation.Program, "functions"),
    ), try e.field(code_block, machines.index(data.activation.Block, "function")));
    const layout = try e.field(try e.field(
        function,
        machines.index(data.activation.Function, "layout"),
    ), 0);
    const kills = try e.required(try e.field(
        program,
        machines.index(projection.PlannedProgram, "kill"),
    ), block);
    const optional_frame = b.schemas.items[@intCast(machine.nodes.element)].product[1];
    const done = try e.field(try b.reference(v.looped), 5);
    const finish = try emitRunFinish(e, machine, d, v);
    const taken = try e.call(machine.nodes.set, &.{
        try machine.field(e, state, .nodes),
        try b.reference(v.current),
        try e.replace(record, 1, try e.variant(optional_frame, 0, e.unit_value)),
    });
    return b.bind(v.taken, taken, try b.bind(v.looped, try e.call(d.loop, &.{
        try e.replace(state, @backingInt(machines.Field.nodes), try b.reference(v.taken)),
        frame,
        try e.payload(try e.field(record, 0), 0),
        try b.reference(v.current),
        try e.field(code_block, machines.index(data.activation.Block, "instructions")),
        try b.reference(v.steps),
        kills,
        layout,
        try e.field(frame, @backingInt(@import("frames.zig").Field.position)),
        try e.param(d.run, 1),
        e.zero,
    }), try e.when(try e.binary(.equal, done, e.zero), fallback, finish)));
}
