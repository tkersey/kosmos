//! Guest records become ordinary outer values. Their numeric references retain
//! identity; guest internal-schema descriptors are data, never outer capabilities.
//! The facade obtains these projections from actual admission owners.
const std = @import("std");
const data = @import("horos_data");
const native = data.schema.native;
const wire = data.wire;
const source = @import("horos").source;

pub const Program = struct {
    identity: [32]u8,
    code: data.activation.Program,
    schemas: data.admission.SchemaFacts,
    uses: data.traits.Facts,
    /// Sorted live slot IDs at each block position, derived by the admitted
    /// owner. Private analysis-set handles never cross into the core.
    live: []const []const []const data.program.Id,
    hints: []const data.binding_time.Hint,
};
pub const Rows = []const []const []const data.program.Id;

pub fn ReleaseProgram(comptime horos: type) type {
    return struct {
        identity: [32]u8,
        code: horos.activation.Program,
        schemas: horos.admission.SchemaFacts,
        uses: horos.traits.Facts,
        live: Rows,
    };
}

pub const Route = enum(u8) {
    constant,
    word,
    move,
    binary,
    unary,
    select,
    field,
    payload,
    tag,
    index,
    equal,
    generic,
};

pub const ScalarShape = struct { mask: u64, sign: u64 };

pub const Step = struct {
    route: Route,
    result: data.program.Id,
    consume: []const data.program.Id,
    operand: ?ScalarShape,
    target: ScalarShape,
    word: u64,
};

pub const Edge = struct {
    block: data.program.Id,
    moves: []const data.activation.Assignment,
    clear: []const data.program.Id,
    kill: []const data.program.Id,
};

pub const Transfer = enum(u8) {
    jump,
    branch,
    switch_variant,
    unpack_product,
    call,
    return_value,
    generic,
};

pub const Exit = struct {
    route: Transfer,
    tail: bool,
    edges: []const Edge,
    capture: []const data.program.Id,
};

pub const Layout = struct { fixed: bool, width: u64, offsets: []const u64 };

pub const Prepared = struct {
    steps: []const []const Step,
    exits: []const Exit,
    entries: []const []const data.program.Id,
    layouts: []const Layout,
};

pub const PlannedProgram = struct {
    identity: [32]u8,
    code: data.activation.Program,
    schemas: data.admission.SchemaFacts,
    uses: data.traits.Facts,
    live: Rows,
    hints: []const data.binding_time.Hint,
    kill: Rows,
    prepared: Prepared,
};

pub fn bytesForSchema(
    a: std.mem.Allocator,
    guest: *const data.program_image.Admitted,
    schemas: []const data.program.Schema,
    input_schema: data.program.Id,
) ![]u8 {
    return encodeProgram(a, guest, try format(schemas, input_schema, null));
}

pub const Format = enum { release_9_3, public, planned };

const release_9_3_opcodes: [48]u32 = std.simd.iota(u32, 48);

fn releaseOpcodes(code: data.activation.Program) bool {
    for (code.blocks) |block| for (block.instructions) |instruction| {
        if (@backingInt(instruction.opcode) >= release_9_3_opcodes.len) return false;
    };
    return true;
}

pub fn format(schemas: anytype, root: u64, work: ?*u64) !Format {
    @setEvalBranchQuota(100_000);
    if (root >= schemas.len) return error.InvalidValue;
    const record = schemas[@intCast(root)];
    if (record != .product) return error.InvalidValue;
    const Release = ReleaseProgram(data);
    if (record.product.len == @typeInfo(Release).@"struct".field_names.len and
        try Shape(native.info(Release), &release_9_3_opcodes).matches(schemas, root, work))
        return .release_9_3;
    if (record.product.len == @typeInfo(Program).@"struct".field_names.len and
        try Shape(native.info(Program), null).matches(schemas, root, work)) return .public;
    if (record.product.len == @typeInfo(PlannedProgram).@"struct".field_names.len and
        try Shape(native.info(PlannedProgram), null).matches(schemas, root, work)) return .planned;
    return error.InvalidValue;
}

fn Shape(comptime expected: native.Info, comptime opcodes: ?[]const u32) type {
    return struct {
        fn matches(schemas: anytype, root: u64, work: ?*u64) error{RelationLimit}!bool {
            if (root >= schemas.len) return false;
            try data.admission.spend(work, 1);
            const value = schemas[@intCast(root)];
            const Tag = std.meta.Tag(@TypeOf(value));
            return switch (expected) {
                .unit => value == .unit,
                .boolean => value == .boolean,
                .integer => |T| value == @field(Tag, @typeName(T)),
                .bytes => |n| if (n) |max|
                    value == .bounded_bytes and value.bounded_bytes == max
                else
                    value == .bytes,
                .text => |n| if (n) |max|
                    value == .bounded_text and value.bounded_text == max
                else
                    value == .text,
                .enumeration => |T| eql: {
                    const frozen = opcodes != null and
                        T == native.info(data.program.Opcode).enumeration;
                    const tags = comptime if (frozen) opcodes.? else &native.enumTags(T);
                    try data.admission.spend(work, tags.len);
                    break :eql value == .enumeration and std.mem.eql(u32, value.enumeration, tags);
                },
                .array => |array| value == .array and value.array.length == array.length and
                    try Shape(array.element.contract, opcodes).matches(
                        schemas,
                        value.array.element,
                        work,
                    ),
                .sequence => |seq| eql: {
                    const child = if (seq.maximum) |max| blk: {
                        if (value != .vector or value.vector.maximum != max) return false;
                        break :blk value.vector.element;
                    } else blk: {
                        if (value != .seq) return false;
                        break :blk value.seq;
                    };
                    const Element = Shape(seq.element.contract, opcodes);
                    break :eql try Element.matches(schemas, child, work);
                },
                .product, .sum => |Children, tag| eql: {
                    if (value != @field(Tag, @tagName(tag))) return false;
                    const parts = @field(value, @tagName(tag));
                    const fields = @typeInfo(Children).@"struct".field_types;
                    if (parts.len != fields.len) return false;
                    inline for (fields, 0..) |Child, i| {
                        if (!try Shape(Child.contract, opcodes).matches(schemas, parts[i], work))
                            return false;
                    }
                    break :eql true;
                },
            };
        }
    };
}

pub const State = data.process_state.State;
pub const Error = wire.Error || std.mem.Allocator.Error || error{InvalidValue};

pub fn schema(comptime T: type, builder: *source.Builder) source.Error!data.program.Id {
    @setEvalBranchQuota(100_000);
    return native.lower(native.info(T), builder);
}

pub const Lowering = *const fn (*source.Builder) source.Error!data.program.Id;

pub fn lowering(comptime T: type) Lowering {
    return struct {
        fn lower(builder: *source.Builder) source.Error!data.program.Id {
            return schema(T, builder);
        }
    }.lower;
}

pub fn programBytes(a: std.mem.Allocator, admitted: *const data.program_image.Admitted) ![]u8 {
    return encodeProgram(a, admitted, .public);
}

pub fn plannedBytes(a: std.mem.Allocator, admitted: *const data.program_image.Admitted) ![]u8 {
    return encodeProgram(a, admitted, .planned);
}

pub fn encodeProgram(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    selected: Format,
) ![]u8 {
    var analysis = try admitted.analysis(a);
    defer analysis.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    const live = try scratch.alloc([]const []const data.program.Id, analysis.facts.live.len);
    for (live, analysis.facts.live) |*target, positions| {
        const entries = try scratch.alloc([]const data.program.Id, positions.len);
        for (entries, positions) |*entry, root| {
            var slots: std.ArrayList(data.program.Id) = .empty;
            var iterator = analysis.facts.pool.iterator(root);
            while (iterator.next()) |slot| try slots.append(scratch, slot);
            entry.* = slots.items;
        }
        target.* = entries;
    }
    const program: Program = .{
        .identity = admitted.identity(),
        .code = admitted.program(),
        .schemas = admitted.schemaFacts(),
        .uses = admitted.traits(),
        .live = live,
        .hints = admitted.image().hints,
    };
    var work: u64 = std.math.maxInt(u64);
    return encodeForFormat(a, scratch, program, selected, &work);
}

pub fn encodeForFormat(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    program: Program,
    selected: Format,
    work: *u64,
) ![]u8 {
    return switch (selected) {
        .release_9_3 => if (program.hints.len == 0 and releaseOpcodes(program.code))
            encode(ReleaseProgram(data), a, .{
                .identity = program.identity,
                .code = program.code,
                .schemas = program.schemas,
                .uses = program.uses,
                .live = program.live,
            })
        else
            error.InvalidValue,
        .public => encode(Program, a, program),
        .planned => encode(PlannedProgram, a, try plan(scratch, program, work)),
    };
}

pub fn plan(a: std.mem.Allocator, program: Program, work: *u64) !PlannedProgram {
    var selected: PlannedProgram = undefined;
    inline for (comptime std.meta.fieldNames(Program)) |name| {
        @field(selected, name) = @field(program, name);
    }
    selected.kill = try killRows(a, program.code, program.live, work);
    selected.prepared = try prepare(a, program.code, program.uses, program.live, work);
    return selected;
}

fn route(opcode: data.program.Opcode) Route {
    return switch (opcode) {
        .constant => .constant,
        .move => .move,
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
        .integer_bit_not, .integer_convert, .enum_tag, .boolean_not => .unary,
        .select => .select,
        .field => .field,
        .variant_payload => .payload,
        .variant_tag => .tag,
        .sequence_get => .index,
        .equal => .equal,
        else => .generic,
    };
}

pub fn prepare(
    a: std.mem.Allocator,
    code: data.activation.Program,
    uses: data.traits.Facts,
    live: Rows,
    work: *u64,
) !Prepared {
    if (code.blocks.len != live.len) return error.InvalidValue;
    try data.admission.spend(work, code.blocks.len);
    try data.admission.spend(work, code.functions.len);
    var slot_count: usize = 0;
    for (code.functions) |function| slot_count = @max(slot_count, function.layout.slots.len);
    const marks = try a.alloc(SlotMembership, slot_count);
    defer a.free(marks);
    const steps = try a.alloc([]const Step, code.blocks.len);
    const exits = try a.alloc(Exit, code.blocks.len);
    for (steps, exits, code.blocks, live) |*target, *exit, block, positions| {
        if (block.function >= code.functions.len) return error.InvalidValue;
        const layout = code.functions[@intCast(block.function)].layout.slots;
        try data.admission.spend(work, block.instructions.len);
        const entries = try a.alloc(Step, block.instructions.len);
        for (entries, block.instructions) |*entry, instruction|
            entry.* = try step(a, code, layout, uses.copy, instruction, work);
        target.* = entries;
        exit.* = try blockExit(
            a,
            marks[0..layout.len],
            code,
            layout,
            uses.copy,
            live,
            block,
            positions,
            work,
        );
    }
    const entries = try a.alloc([]const data.program.Id, code.functions.len);
    for (entries, code.functions) |*target, function|
        target.* = try entryKill(a, marks[0..function.layout.slots.len], function, live, work);
    return .{
        .steps = steps,
        .exits = exits,
        .entries = entries,
        .layouts = try layouts(a, code.schemas, work),
    };
}

const Visit = struct { id: usize, child: usize };
const Mark = enum { unknown, visiting, done };

fn children(selected: *const data.program.Schema) []const data.program.Id {
    return switch (selected.*) {
        .product => |fields| fields,
        .array => |*array| (&array.element)[0..1],
        else => &.{},
    };
}

fn resolved(widths: []const ?u64, marks: []const Mark, id: data.program.Id) ?u64 {
    if (marks[@intCast(id)] != .done) return null;
    return widths[@intCast(id)];
}

fn fixedWidth(
    schemas: []const data.program.Schema,
    widths: []const ?u64,
    marks: []const Mark,
    id: usize,
) ?u64 {
    const selected = schemas[id];
    if (scalarWidth(selected)) |width| return width;
    return switch (selected) {
        .product => |fields| total: {
            var width: u64 = 0;
            for (fields) |child| width = std.math.add(
                u64,
                width,
                resolved(widths, marks, child) orelse return null,
            ) catch return null;
            break :total width;
        },
        .array => |array| if (array.length == 0) 0 else std.math.mul(
            u64,
            resolved(widths, marks, array.element) orelse return null,
            array.length,
        ) catch null,
        else => null,
    };
}

fn layouts(
    a: std.mem.Allocator,
    schemas: []const data.program.Schema,
    work: *u64,
) ![]const Layout {
    try data.admission.spend(work, schemas.len);
    const widths = try a.alloc(?u64, schemas.len);
    const marks = try a.alloc(Mark, schemas.len);
    @memset(marks, .unknown);
    var stack: std.ArrayList(Visit) = .empty;
    for (0..schemas.len) |root| {
        if (marks[root] != .unknown) continue;
        marks[root] = .visiting;
        try stack.append(a, .{ .id = root, .child = 0 });
        while (stack.items.len != 0) {
            const top = stack.items.len - 1;
            const visit = stack.items[top];
            const edges = children(&schemas[visit.id]);
            if (visit.child < edges.len) {
                stack.items[top].child += 1;
                try data.admission.spend(work, 1);
                const child = edges[visit.child];
                if (child >= schemas.len) return error.InvalidValue;
                const parent = schemas[visit.id];
                if (parent == .array and parent.array.length == 0) continue;
                if (marks[@intCast(child)] != .unknown) continue;
                marks[@intCast(child)] = .visiting;
                try stack.append(a, .{ .id = @intCast(child), .child = 0 });
                continue;
            }
            widths[visit.id] = fixedWidth(schemas, widths, marks, visit.id);
            marks[visit.id] = .done;
            _ = stack.pop();
        }
    }
    const result = try a.alloc(Layout, schemas.len);
    for (result, schemas, widths) |*layout, selected, width| layout.* = .{
        .fixed = width != null,
        .width = width orelse 0,
        .offsets = try offsets(a, selected, widths, work),
    };
    return result;
}

fn offsets(
    a: std.mem.Allocator,
    selected: data.program.Schema,
    widths: []const ?u64,
    work: *u64,
) ![]const u64 {
    const fields = switch (selected) {
        .product => |fields| fields,
        else => return &.{},
    };
    try data.admission.spend(work, fields.len);
    var starts: std.ArrayList(u64) = .empty;
    var start: u64 = 0;
    for (fields) |field| {
        try starts.append(a, start);
        const width = widths[@intCast(field)] orelse break;
        start = std.math.add(u64, start, width) catch break;
    }
    return starts.items;
}

fn transfer(terminator: data.activation.Terminator) Transfer {
    return switch (terminator) {
        .jump => .jump,
        .branch => .branch,
        .switch_variant => .switch_variant,
        .unpack_product => .unpack_product,
        .call => .call,
        .return_value => .return_value,
        else => .generic,
    };
}

pub fn successors(
    a: std.mem.Allocator,
    terminator: data.activation.Terminator,
) ![]const data.activation.Edge {
    const Edges = []const data.activation.Edge;
    return switch (terminator) {
        .return_value, .fail => @as(Edges, &.{}),
        .branch => |branch| try a.dupe(data.activation.Edge, &.{
            branch.when_true, branch.when_false,
        }),
        .switch_variant => |selected| selected.cases,
        inline else => |operation| try a.dupe(data.activation.Edge, &.{
            if (@TypeOf(operation) == data.activation.Edge) operation else operation.next,
        }),
    };
}

pub fn captures(terminator: data.activation.Terminator) bool {
    return switch (terminator) {
        .return_value, .fail, .jump, .yield_value, .branch, .switch_variant => false,
        .unpack_product => false,
        else => true,
    };
}

fn tailOf(code: data.activation.Program, terminator: data.activation.Terminator) !bool {
    const next = switch (terminator) {
        .call => |call| call.next,
        .apply => |apply| apply.next,
        else => return false,
    };
    if (next.block >= code.blocks.len) return error.InvalidValue;
    const target = code.blocks[@intCast(next.block)];
    if (target.instructions.len != 0 or target.terminator != .return_value) return false;
    if (next.assignments.len != 1) return false;
    const assignment = next.assignments[0];
    return assignment.source == .returned and
        assignment.destination == target.terminator.return_value;
}

fn blockExit(
    a: std.mem.Allocator,
    marks: []SlotMembership,
    code: data.activation.Program,
    layout: []const data.program.Id,
    copy: []const bool,
    live: Rows,
    block: data.activation.Block,
    positions: []const []const data.program.Id,
    work: *u64,
) !Exit {
    const terminator = block.terminator;
    var exit: Exit = .{
        .route = transfer(terminator),
        .tail = try tailOf(code, terminator),
        .edges = &.{},
        .capture = &.{},
    };
    if (positions.len == 0) return exit;
    if (positions.len - 1 != block.instructions.len) return error.InvalidValue;
    const before = positions[block.instructions.len];
    const written: []const data.program.Id = switch (terminator) {
        .unpack_product => |unpack| unpack.destinations,
        else => &.{},
    };
    const targets = try successors(a, terminator);
    try data.admission.spend(work, targets.len);
    const edges = try a.alloc(Edge, targets.len);
    for (edges, targets) |*edge, target| edge.* = try edgeRow(
        a,
        marks,
        layout,
        copy,
        live,
        before,
        written,
        target,
        work,
        if (captures(terminator)) &exit.capture else null,
        SlotOrder{},
    );
    exit.edges = edges;
    return exit;
}

fn targetLive(live: Rows, block: data.program.Id) ![]const data.program.Id {
    if (block >= live.len) return error.InvalidValue;
    const positions = live[@intCast(block)];
    if (positions.len == 0) return error.InvalidValue;
    return positions[0];
}

const SlotOrder = struct {
    fn compare(_: @This(), left: u64, right: u64) std.math.Order {
        return std.math.order(left, right);
    }
};

const SlotMembership = packed struct(u8) {
    live: bool = false,
    held: bool = false,
    retained: bool = false,
    padding: u5 = 0,

    fn at(marks: []SlotMembership, slot: u64) !*SlotMembership {
        if (slot >= marks.len) return error.InvalidValue;
        return &marks[@intCast(slot)];
    }
};

fn edgeRow(
    a: std.mem.Allocator,
    marks: []SlotMembership,
    layout: []const data.program.Id,
    copy: []const bool,
    live: Rows,
    before: []const data.program.Id,
    written: []const data.program.Id,
    edge: data.activation.Edge,
    work: *u64,
    capture: ?*[]const data.program.Id,
    ordering: anytype,
) !Edge {
    const after = try targetLive(live, edge.block);
    try data.admission.spend(work, edge.assignments.len);
    try data.admission.spend(work, written.len);
    try data.admission.spend(work, before.len);
    try data.admission.spend(work, after.len);
    var kill = try orderedDifference(a, before, after, ordering);
    var moves: std.ArrayList(data.activation.Assignment) = .empty;
    var clear: std.ArrayList(data.program.Id) = .empty;
    if (edge.assignments.len != 0 or written.len != 0 or capture != null) {
        for (written) |slot| (try SlotMembership.at(marks, slot)).* = .{};
        for (edge.assignments) |assignment| {
            (try SlotMembership.at(marks, assignment.destination)).* = .{};
            if (assignment.source == .slot)
                (try SlotMembership.at(marks, assignment.source.slot)).* = .{};
        }
        for (before) |slot| (try SlotMembership.at(marks, slot)).* = .{ .held = true };
        for (after) |slot| (try SlotMembership.at(marks, slot)).* = .{
            .live = true,
            .retained = true,
        };
        const ordered_count = kill.items.len;
        for (written) |slot| try appendDead(a, marks, slot, &kill);
        for (edge.assignments) |assignment| {
            if (marks[@intCast(assignment.destination)].live) try moves.append(a, assignment);
            if (assignment.source != .slot) continue;
            try data.admission.spend(work, 1);
            const slot = assignment.source.slot;
            const slot_schema = layout[@intCast(slot)];
            if (slot_schema >= copy.len) return error.InvalidValue;
            if (!copy[@intCast(slot_schema)]) try clear.append(a, slot);
            try appendDead(a, marks, slot, &kill);
        }
        if (ordered_count != kill.items.len) try orderBySlot(a, kill.items);
        if (capture) |out| out.* = try captureKill(a, marks, before, after.len, edge, work);
    }
    return .{ .block = edge.block, .moves = moves.items, .clear = clear.items, .kill = kill.items };
}

fn appendDead(
    a: std.mem.Allocator,
    marks: []SlotMembership,
    slot: u64,
    dead: *std.ArrayList(u64),
) !void {
    const mark = &marks[@intCast(slot)];
    if (mark.live or mark.held) return;
    try dead.append(a, slot);
    mark.held = true;
}

fn orderedDifference(
    a: std.mem.Allocator,
    before: []const u64,
    after: []const u64,
    ordering: anytype,
) !std.ArrayList(u64) {
    var result: std.ArrayList(u64) = .empty;
    var left: usize = 0;
    var right: usize = 0;
    while (left < before.len and right < after.len) {
        switch (ordering.compare(before[left], after[right])) {
            .lt => {
                try result.append(a, before[left]);
                left += 1;
            },
            .gt => right += 1,
            .eq => {
                left += 1;
                right += 1;
            },
        }
    }
    try result.appendSlice(a, before[left..]);
    return result;
}

fn orderBySlot(a: std.mem.Allocator, slots: []u64) !void {
    if (slots.len < 2) return;
    var varying: u64 = 0;
    for (slots) |slot| varying |= slot ^ slots[0];
    var source_slots = slots;
    var scratch = try a.alloc(u64, slots.len);
    const buffer = scratch;
    defer a.free(buffer);
    var shift: u6 = 0;
    while (varying != 0) : (varying >>= 8) {
        if (@as(u8, @truncate(varying)) != 0) {
            var positions: [256]usize = @splat(0);
            for (source_slots) |slot| positions[@as(u8, @truncate(slot >> shift))] += 1;
            var total: usize = 0;
            for (&positions) |*offset| {
                const count = offset.*;
                offset.* = total;
                total += count;
            }
            for (source_slots) |slot| {
                const bucket = &positions[@as(u8, @truncate(slot >> shift))];
                scratch[bucket.*] = slot;
                bucket.* += 1;
            }
            std.mem.swap([]u64, &scratch, &source_slots);
        }
        shift +%= 8;
    }
    if (source_slots.ptr != slots.ptr) @memcpy(slots, source_slots);
}

fn captureKill(
    a: std.mem.Allocator,
    marks: []SlotMembership,
    before: []const data.program.Id,
    after_count: usize,
    next: data.activation.Edge,
    work: *u64,
) ![]const data.program.Id {
    try data.admission.spend(work, next.assignments.len);
    try data.admission.spend(work, after_count);
    var unchanged = after_count;
    for (next.assignments) |assignment| {
        const destination = &marks[@intCast(assignment.destination)];
        if (destination.retained) unchanged -= 1;
        destination.retained = false;
    }
    try data.admission.spend(work, before.len);
    try data.admission.spend(work, unchanged);
    for (next.assignments) |assignment| {
        if (assignment.source != .slot or !marks[@intCast(assignment.destination)].live) continue;
        try data.admission.spend(work, 1);
        marks[@intCast(assignment.source.slot)].retained = true;
    }
    var kill: std.ArrayList(data.program.Id) = .empty;
    for (before) |slot| if (!marks[@intCast(slot)].retained) try kill.append(a, slot);
    return kill.items;
}

fn entryKill(
    a: std.mem.Allocator,
    marks: []SlotMembership,
    function: data.activation.Function,
    live: Rows,
    work: *u64,
) ![]const data.program.Id {
    if (function.entry >= live.len) return error.InvalidValue;
    const positions = live[@intCast(function.entry)];
    if (positions.len == 0) return &.{};
    try data.admission.spend(work, function.inputs.len);
    try data.admission.spend(work, positions[0].len);
    for (function.inputs) |slot| (try SlotMembership.at(marks, slot)).* = .{};
    for (positions[0]) |slot| (try SlotMembership.at(marks, slot)).* = .{ .live = true };
    var kill: std.ArrayList(u64) = .empty;
    for (function.inputs) |slot| try appendDead(a, marks, slot, &kill);
    try orderBySlot(a, kill.items);
    return kill.items;
}

pub fn scalarShape(selected: data.program.Schema) ?ScalarShape {
    return switch (selected) {
        .boolean => .{ .mask = 1, .sign = 0 },
        .enumeration => .{ .mask = std.math.maxInt(u32), .sign = 0 },
        .i8 => integerShape(i8),
        .i16 => integerShape(i16),
        .i32 => integerShape(i32),
        .i64 => integerShape(i64),
        .u8 => integerShape(u8),
        .u16 => integerShape(u16),
        .u32 => integerShape(u32),
        .u64 => integerShape(u64),
        else => null,
    };
}

fn integerShape(comptime T: type) ScalarShape {
    const info = @typeInfo(T).int;
    return .{
        .mask = if (info.bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << info.bits) - 1,
        .sign = if (info.signedness == .signed) @as(u64, 1) << (info.bits - 1) else 0,
    };
}

pub fn scalarWidth(selected: data.program.Schema) ?u64 {
    return switch (selected) {
        .unit => 0,
        .boolean, .i8, .u8 => 1,
        .i16, .u16 => 2,
        .i32, .u32, .enumeration => 4,
        .i64, .u64 => 8,
        else => null,
    };
}

fn schemaOf(code: data.activation.Program, id: data.program.Id) !data.program.Schema {
    if (id >= code.schemas.len) return error.InvalidValue;
    return code.schemas[@intCast(id)];
}

fn word(code: data.activation.Program, immediate: data.program.Id) !?Step {
    if (immediate >= code.constants.len) return error.InvalidValue;
    const constant = code.constants[@intCast(immediate)];
    const width = scalarWidth(try schemaOf(code, constant.schema)) orelse return null;
    if (constant.bytes.len < width) return null;
    var bits: u64 = 0;
    for (constant.bytes[0..@intCast(width)], 0..) |byte, at|
        bits |= @as(u64, byte) << @intCast(8 * at);
    return .{
        .route = .word,
        .result = constant.schema,
        .consume = &.{},
        .operand = null,
        .target = .{ .mask = 0, .sign = 0 },
        .word = bits,
    };
}

fn step(
    a: std.mem.Allocator,
    code: data.activation.Program,
    layout: []const data.program.Id,
    copy: []const bool,
    instruction: data.activation.Instruction,
    work: *u64,
) !Step {
    if (instruction.destination >= layout.len) return error.InvalidValue;
    if (instruction.opcode == .constant) if (try word(code, instruction.immediate)) |found|
        return found;
    const borrowed = switch (instruction.opcode) {
        .variant_tag, .sequence_length, .sequence_get => true,
        else => false,
    };
    try data.admission.spend(work, instruction.operands.len);
    var consume: std.ArrayList(data.program.Id) = .empty;
    if (!borrowed) for (instruction.operands) |slot| {
        if (slot >= layout.len) return error.InvalidValue;
        const slot_schema = layout[@intCast(slot)];
        if (slot_schema >= copy.len) return error.InvalidValue;
        if (!copy[@intCast(slot_schema)]) try consume.append(a, slot);
    };
    const result = layout[@intCast(instruction.destination)];
    var selected = route(instruction.opcode);
    var operand: ?ScalarShape = null;
    var target: ScalarShape = .{ .mask = 0, .sign = 0 };
    if (selected == .binary or selected == .unary or selected == .equal) {
        if (instruction.operands.len == 0) return error.InvalidValue;
        const first = instruction.operands[0];
        if (first >= layout.len) return error.InvalidValue;
        const operand_schema = try schemaOf(code, layout[@intCast(first)]);
        if (selected == .equal and operand_schema != .array) selected = .binary;
        operand = scalarShape(operand_schema);
    }
    if (selected == .binary or selected == .unary or selected == .equal or
        selected == .field or selected == .payload)
    {
        target = scalarShape(try schemaOf(code, result)) orelse target;
    }
    return .{
        .route = selected,
        .result = result,
        .consume = consume.items,
        .operand = operand,
        .target = target,
        .word = 0,
    };
}

pub fn killRows(a: std.mem.Allocator, code: anytype, live: Rows, work: *u64) !Rows {
    if (code.blocks.len != live.len) return error.InvalidValue;
    try data.admission.spend(work, live.len);
    const result = try a.alloc([]const []const data.program.Id, live.len);
    for (result, code.blocks, live) |*rows, block, positions| {
        if (positions.len == 0) {
            rows.* = &.{};
            continue;
        }
        if (positions.len - 1 != block.instructions.len) return error.InvalidValue;
        try data.admission.spend(work, block.instructions.len);
        const entries = try a.alloc([]const data.program.Id, block.instructions.len);
        for (block.instructions, entries, 0..) |instruction, *entry, at|
            entry.* = try row(a, positions[at], positions[at + 1], instruction.destination, work);
        rows.* = entries;
    }
    return result;
}

fn row(
    a: std.mem.Allocator,
    before: []const data.program.Id,
    after: []const data.program.Id,
    destination: data.program.Id,
    work: *u64,
) ![]const data.program.Id {
    try data.admission.spend(work, before.len);
    try data.admission.spend(work, after.len);
    var result: std.ArrayList(data.program.Id) = .empty;
    var at: usize = 0;
    var destination_live = false;
    for (before) |slot| {
        while (at < after.len and after[at] < slot) : (at += 1)
            destination_live = destination_live or after[at] == destination;
        if (slot != destination and (at == after.len or after[at] != slot))
            try result.append(a, slot);
    }
    const tail = std.mem.indexOfScalar(data.program.Id, after[at..], destination);
    if (!destination_live and tail == null) try result.append(a, destination);
    return result.items;
}

pub fn stateBytes(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    state: State,
) ![]u8 {
    try data.state_admission.validateAdmitted(a, admitted, state);
    return encode(State, a, state);
}

/// Ordinary data admission is followed by guest program-relative admission.
/// Neither establishes execution history, semantic correspondence, or custody.
pub fn readState(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    bytes: []const u8,
) !data.state_image.Owned {
    var decoded = try decode(State, a, bytes);
    defer decoded.deinit();
    var canonical = try data.state_image.canonicalize(a, decoded.value);
    errdefer canonical.deinit();
    try data.state_admission.validateAdmitted(a, admitted, canonical.state);
    return canonical;
}

pub fn encode(comptime T: type, a: std.mem.Allocator, value: T) Error![]u8 {
    var measure: wire.Writer = .{};
    try Writer(T).write(value, &measure);
    const bytes = try a.alloc(u8, measure.position);
    errdefer a.free(bytes);
    var output: wire.Writer = .{ .output = bytes };
    try Writer(T).write(value, &output);
    return bytes;
}

pub fn encodeInto(comptime T: type, buffer: []u8, value: T) Error![]const u8 {
    var writer: wire.Writer = .{ .output = buffer };
    try Writer(T).write(value, &writer);
    return buffer[0..writer.position];
}

pub fn Owned(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        value: T,
        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub fn decode(comptime T: type, a: std.mem.Allocator, bytes: []const u8) Error!Owned(T) {
    var input: wire.Reader = .{ .input = bytes };
    var owned = try decodeFrom(T, a, &input);
    errdefer owned.deinit();
    try input.finish();
    return owned;
}

pub fn decodePrefix(comptime T: type, a: std.mem.Allocator, bytes: []const u8) Error!Owned(T) {
    var input: wire.Reader = .{ .input = bytes };
    return decodeFrom(T, a, &input);
}

fn decodeFrom(comptime T: type, a: std.mem.Allocator, input: *wire.Reader) Error!Owned(T) {
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const value = try Reader(T).read(arena.allocator(), input);
    return .{ .arena = arena, .value = value };
}

pub fn decodeCompact(comptime T: type, a: std.mem.Allocator, bytes: []const u8) Error!Owned(T) {
    const limit = std.mem.alignForward(usize, try requestedBytes(T, a, bytes), 2);
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    if (limit != 0) {
        _ = try arena.allocator().alloc(u8, limit);
        _ = arena.reset(.{ .retain_with_limit = limit });
    }
    var input: wire.Reader = .{ .input = bytes };
    const value = try Reader(T).read(arena.allocator(), &input);
    try input.finish();
    return .{ .arena = arena, .value = value };
}

fn requestedBytes(comptime T: type, a: std.mem.Allocator, bytes: []const u8) Error!usize {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var requested: Requested = .{ .parent = scratch.allocator() };
    var input: wire.Reader = .{ .input = bytes };
    _ = try Reader(T).read(requested.allocator(), &input);
    try input.finish();
    return requested.bytes;
}

const Requested = struct {
    parent: std.mem.Allocator,
    bytes: usize = 0,

    fn allocator(self: *Requested) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = std.mem.Allocator.noFree,
        } };
    }

    fn alloc(context: *anyopaque, length: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Requested = @ptrCast(@alignCast(context));
        self.bytes +|= length +| (alignment.toByteUnits() - 1);
        return self.parent.rawAlloc(length, alignment, ra);
    }
};

// This is the existing schema-directed value encoding, with no new envelope.
// Reflection follows record fields, so record additions cannot be silently lost.
fn Writer(comptime T: type) type {
    _ = native.info(T);
    return struct {
        fn write(value: T, output: *wire.Writer) Error!void {
            return writeValue(T, value, output);
        }
    };
}

fn writeValue(comptime T: type, value: T, output: *wire.Writer) Error!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try output.byte(@intFromBool(value)),
        .int => try output.fixed(T, value),
        .@"enum" => try output.fixed(u32, @intCast(@backingInt(value))),
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Child|
            try Writer(Child).write(@field(value, name), output),
        .@"union" => |info| inline for (
            info.field_names,
            info.field_types,
            0..,
        ) |name, Child, index| {
            if (std.meta.activeTag(value) == @field(info.tag_type.?, name)) {
                try output.natural(index);
                return Writer(Child).write(@field(value, name), output);
            }
        },
        .optional => |info| {
            try output.natural(if (value == null) 0 else 1);
            if (value) |present| try Writer(info.child).write(present, output);
        },
        .array => |info| for (value) |element|
            try Writer(info.child).write(element, output),
        .pointer => |info| {
            try output.natural(value.len);
            if (info.child == u8) return output.put(value);
            if (comptime Minimum(info.child).value == 0) return;
            for (value) |element|
                try Writer(info.child).write(element, output);
        },
        else => @compileError("unsupported guest projection field " ++ @typeName(T)),
    }
}

fn Minimum(comptime T: type) type {
    return struct {
        const value = minimumBytes(T);
    };
}

fn minimumBytes(comptime T: type) usize {
    return switch (@typeInfo(T)) {
        .void => 0,
        .bool => 1,
        .int => @sizeOf(T),
        .@"enum" => 4,
        .@"struct" => |info| blk: {
            var size: usize = 0;
            for (info.field_types) |Child| size += Minimum(Child).value;
            break :blk size;
        },
        .array => |info| info.len * Minimum(info.child).value,
        .@"union", .optional, .pointer => 1,
        else => @compileError("unsupported guest projection field " ++ @typeName(T)),
    };
}

fn Reader(comptime T: type) type {
    _ = native.info(T);
    return struct {
        fn read(a: std.mem.Allocator, input: *wire.Reader) Error!T {
            return readValue(T, a, input);
        }
    };
}

fn readValue(comptime T: type, a: std.mem.Allocator, input: *wire.Reader) Error!T {
    return switch (@typeInfo(T)) {
        .void => {},
        .bool => switch (try input.byte()) {
            0 => false,
            1 => true,
            else => error.InvalidValue,
        },
        .int => input.fixed(T),
        .@"enum" => |info| blk: {
            const tag = try input.fixed(u32);
            inline for (info.field_names, info.field_values) |name, value|
                if (tag == value) break :blk @field(T, name);
            break :blk error.InvalidValue;
        },
        .@"struct" => |info| blk: {
            var result: T = undefined;
            inline for (info.field_names, info.field_types) |name, Child|
                @field(result, name) = try Reader(Child).read(a, input);
            break :blk result;
        },
        .@"union" => |info| blk: {
            const tag = try input.natural();
            inline for (info.field_names, info.field_types, 0..) |name, Child, index|
                if (tag == index) break :blk @unionInit(
                    T,
                    name,
                    try Reader(Child).read(a, input),
                );
            break :blk error.InvalidValue;
        },
        .optional => |info| switch (try input.natural()) {
            0 => null,
            1 => try Reader(info.child).read(a, input),
            else => error.InvalidValue,
        },
        .array => |info| blk: {
            var result: T = undefined;
            for (&result) |*element|
                element.* = try Reader(info.child).read(a, input);
            break :blk result;
        },
        .pointer => |info| readSlice(info.child, a, input),
        else => @compileError("unsupported guest projection field " ++ @typeName(T)),
    };
}

test "actual guest program and state records derive only ordinary outer schemas" {
    const a = std.testing.allocator;
    var b = source.Builder.init(a);
    defer b.deinit();
    _ = try schema(Program, &b);
    _ = try schema(State, &b);
    for (b.schemas.items) |shape|
        try std.testing.expect(
            @import("../base/profile.zig").permitsSchema(std.meta.activeTag(shape)),
        );
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    _ = try data.admission.schemas(arena.allocator(), b.schemas.items);
}

test "projection preserves aliases cycles owners and dormant control as data" {
    const state: State = .{
        .program_identity = @splat(42),
        .status = .yielded,
        .roots = .{ .current = .{ .id = 0 } },
        .nodes = &.{
            .{ .record = .{ .environment = .{ .values = &.{
                .{ .schema = 1, .body = .{ .reference = .{ .id = 1 } } },
                .{ .schema = 1, .body = .{ .reference = .{ .id = 1 } } },
                .{ .schema = 1, .body = .{ .owned = .{ .node = .{ .id = 2 } } } },
            }, .tail = .{ .id = 0 } } } },
            .{ .record = .{ .obligation = .{
                .source_block = 3,
                .cleanup = null,
                .status = .pending,
            } } },
            .{ .record = .{ .obligation = .{
                .source_block = 3,
                .cleanup = null,
                .status = .pending,
            } } },
        },
    };
    // This deliberately cyclic record tests projection, not guest admission.
    const a = std.testing.allocator;
    const bytes = try encode(State, a, state);
    defer a.free(bytes);
    var decoded = try decode(State, a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(state, decoded.value);
    var b = source.Builder.init(a);
    defer b.deinit();
    const root = try schema(State, &b);
    try data.schema.validateReachableValue(a, b.schemas.items, root, bytes);
}

test "projection distinguishes enum values from union case positions" {
    const Record = struct { tag: data.program.TerminatorTag, term: data.activation.Terminator };
    const record: Record = .{ .tag = .dispose, .term = .{ .dispose = .{
        .owned = 0,
        .next = .{ .block = 1 },
    } } };
    const a = std.testing.allocator;
    const bytes = try encode(Record, a, record);
    defer a.free(bytes);
    try std.testing.expectEqual(@as(u8, 15), bytes[0]);
    try std.testing.expectEqual(@as(u8, 14), bytes[4]);
    var decoded = try decode(Record, a, bytes);
    defer decoded.deinit();
    try std.testing.expectEqualDeep(record, decoded.value);
    var b = source.Builder.init(a);
    defer b.deinit();
    const root = try schema(Record, &b);
    try data.schema.validateReachableValue(a, b.schemas.items, root, bytes);
}

test "projection rejects hostile counts before container allocation" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.Truncated, decode(
        []const State,
        a,
        &.{ 255, 255, 255, 255, 15 },
    ));
    try std.testing.expectError(error.InvalidValue, decode(bool, a, &.{2}));
    try std.testing.expectError(error.InvalidValue, decode(?u64, a, &.{2}));
}

fn readSlice(comptime Child: type, a: std.mem.Allocator, input: *wire.Reader) Error![]Child {
    const count = try input.count();
    const size = comptime Minimum(Child).value;
    if (size != 0 and count > (input.input.len - input.position) / size)
        return error.Truncated;
    _ = std.math.mul(usize, count, @sizeOf(Child)) catch return error.Capacity;
    const result = try a.alloc(Child, count);
    if (Child == u8) {
        @memcpy(result, try input.take(count));
    } else if (comptime Minimum(Child).value == 0) {
        // A zero-byte contract has exactly one value. Avoid a loop
        // proportional to a compressed unit count.
        if (count != 0)
            @memset(result, try Reader(Child).read(a, input));
    } else for (result) |*element|
        element.* = try Reader(Child).read(a, input);
    return result;
}

test "zero repetitions of variable width elements have a fixed product offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const schemas: []const data.program.Schema = &.{
        .bytes,
        .{ .array = .{ .element = 0, .length = 0 } },
        .u32,
        .{ .product = &.{ 1, 2 } },
    };
    var work: u64 = std.math.maxInt(u64);
    const prepared = try layouts(arena.allocator(), schemas, &work);
    try std.testing.expectEqualSlices(u64, &.{ 0, 0 }, prepared[3].offsets);
    try std.testing.expect(prepared[3].fixed);
    try std.testing.expectEqual(4, prepared[3].width);
}

test "jump retaining distinct slots keeps comparisons within its linear charge" {
    const Count = struct {
        comparisons: usize = 0,

        fn compare(self: *@This(), left: u64, right: u64) std.math.Order {
            self.comparisons += 1;
            return std.math.order(left, right);
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_]usize{ 8, 64, 512, 4096 }) |length| {
        const slots = try allocator.alloc(u64, length);
        for (slots, 0..) |*slot, index| slot.* = index;
        const after = try allocator.dupe(u64, slots);
        const charged = 2 * length;
        var work: u64 = charged;
        var count: Count = .{};
        const row_result = try edgeRow(allocator, &.{}, slots, &.{}, &.{&.{after}}, slots, &.{}, .{
            .block = 0,
        }, &work, null, &count);
        try std.testing.expectEqual(0, work);
        try std.testing.expectEqual(0, row_result.kill.len);
        try std.testing.expect(count.comparisons > 0);
        try std.testing.expect(count.comparisons <= charged);
    }
}
