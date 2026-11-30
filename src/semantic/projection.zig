//! Guest records become ordinary outer values. Their numeric references retain
//! identity; guest internal-schema descriptors are data, never outer capabilities.
//! The facade obtains these projections from actual admission owners.
const std = @import("std");
const data = @import("horos_data");
const native = data.schema.native;
const profile = @import("../base/profile.zig");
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

pub const Step = struct {
    route: Route,
    result: data.program.Id,
    consume: []const data.program.Id,
};

pub const Prepared = struct {
    steps: []const []const Step,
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

pub fn format(schemas: anytype, root: u64, work: ?*u64) !Format {
    @setEvalBranchQuota(100_000);
    if (root >= schemas.len) return error.InvalidValue;
    const record = schemas[@intCast(root)];
    if (record != .product) return error.InvalidValue;
    const Release = ReleaseProgram(data);
    if (record.product.len == @typeInfo(Release).@"struct".field_names.len and
        try Shape(native.info(Release)).matches(schemas, root, work)) return .release_9_3;
    if (record.product.len == @typeInfo(Program).@"struct".field_names.len and
        try Shape(native.info(Program)).matches(schemas, root, work)) return .public;
    if (record.product.len == @typeInfo(PlannedProgram).@"struct".field_names.len and
        try Shape(native.info(PlannedProgram)).matches(schemas, root, work)) return .planned;
    return error.InvalidValue;
}

fn Shape(comptime expected: native.Info) type {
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
                    const tags = comptime native.enumTags(T);
                    if (comptime T == native.info(data.program.Opcode).enumeration) {
                        const supported = tags[0..profile.guest_opcodes];
                        if (value == .enumeration and value.enumeration.len == supported.len) {
                            try data.admission.spend(work, supported.len);
                            break :eql std.mem.eql(u32, value.enumeration, supported);
                        }
                    }
                    try data.admission.spend(work, tags.len);
                    break :eql value == .enumeration and std.mem.eql(u32, value.enumeration, &tags);
                },
                .array => |array| value == .array and value.array.length == array.length and
                    try Shape(array.element.contract).matches(schemas, value.array.element, work),
                .sequence => |seq| eql: {
                    const child = if (seq.maximum) |max| blk: {
                        if (value != .vector or value.vector.maximum != max) return false;
                        break :blk value.vector.element;
                    } else blk: {
                        if (value != .seq) return false;
                        break :blk value.seq;
                    };
                    break :eql try Shape(seq.element.contract).matches(schemas, child, work);
                },
                .product, .sum => |Children, tag| eql: {
                    if (value != @field(Tag, @tagName(tag))) return false;
                    const parts = @field(value, @tagName(tag));
                    const fields = @typeInfo(Children).@"struct".field_types;
                    if (parts.len != fields.len) return false;
                    inline for (fields, 0..) |Child, i| {
                        if (!try Shape(Child.contract).matches(schemas, parts[i], work))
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
    try profile.guestOperations(program.code);
    return switch (selected) {
        .release_9_3 => if (program.hints.len == 0) encode(ReleaseProgram(data), a, .{
            .identity = program.identity,
            .code = program.code,
            .schemas = program.schemas,
            .uses = program.uses,
            .live = program.live,
        }) else error.InvalidValue,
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
    selected.prepared = try prepare(a, program.code, program.uses, work);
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
    work: *u64,
) !Prepared {
    try data.admission.spend(work, code.blocks.len);
    const steps = try a.alloc([]const Step, code.blocks.len);
    for (steps, code.blocks) |*target, block| {
        if (block.function >= code.functions.len) return error.InvalidValue;
        const layout = code.functions[@intCast(block.function)].layout.slots;
        try data.admission.spend(work, block.instructions.len);
        const entries = try a.alloc(Step, block.instructions.len);
        for (entries, block.instructions) |*entry, instruction|
            entry.* = try step(a, layout, uses.copy, instruction, work);
        target.* = entries;
    }
    return .{ .steps = steps };
}

fn step(
    a: std.mem.Allocator,
    layout: []const data.program.Id,
    copy: []const bool,
    instruction: data.activation.Instruction,
    work: *u64,
) !Step {
    if (instruction.destination >= layout.len) return error.InvalidValue;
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
    return .{
        .route = route(instruction.opcode),
        .result = layout[@intCast(instruction.destination)],
        .consume = consume.items,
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
