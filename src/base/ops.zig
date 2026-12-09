// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const profile = @import("profile.zig");
const operands_module = @import("../interpreter_v2/operands.zig");

pub fn Outcome(comptime Value: type) type {
    return union(enum) { value: Value, fault: p.Fault };
}

fn Produced(comptime Representation: type) type {
    return Outcome(std.meta.Child(Representation).Value);
}

fn produced(value: anytype) Outcome(@TypeOf(value)) {
    return .{ .value = value };
}

pub fn execute(
    r: anytype,
    instruction: ir.Instruction,
    result: p.Id,
    slots: anytype,
) !Produced(@TypeOf(r)) {
    switch (instruction.opcode) {
        inline else => |opcode| return if (comptime profile.permitsOpcode(opcode))
            operate(opcode, r, instruction, result, slots)
        else
            error.UnsupportedTransition,
    }
}

pub fn operate(
    comptime opcode: p.Opcode,
    r: anytype,
    instruction: ir.Instruction,
    result: p.Id,
    slots: anytype,
) !Produced(@TypeOf(r)) {
    const operands = instruction.operands;
    return switch (opcode) {
        .constant => produced(try r.constant(instruction.immediate)),
        .move => produced(try read(slots, operands[0])),
        .boolean_not => produced(r.word(result, negate(r.bits(try read(slots, operands[0]))))),
        .select => produced(try read(slots, operands[try choice(r, slots, operands[0])])),
        .product, .variant, .sequence => aggregate(
            r,
            result,
            instruction.immediate,
            slots,
            operands,
        ),
        .field => produced(try r.project(try read(slots, operands[0]), instruction.immediate)),
        .variant_tag => produced(natural(
            r,
            result,
            try r.variantTag(try read(slots, operands[0])),
        )),
        .variant_payload => variantPayload(r, try read(slots, operands[0]), instruction.immediate),
        .sequence_length,
        .sequence_get,
        .sequence_append,
        .sequence_concat,
        .sequence_set,
        .sequence_take,
        .sequence_pop,
        .sequence_pop_last,
        => sequenceOperands(opcode, r, result, slots, operands),
        .blob_length,
        .blob_concat,
        .blob_slice,
        .blob_compare,
        .blob_byte,
        .text_scalar,
        .text_integer,
        .blob_from_byte,
        .blob_span,
        => blobOperands(opcode, r, result, slots, operands),
        else => if (comptime within(&unary_scalars, opcode))
            unaryOperand(opcode, r, result, slots, operands)
        else if (comptime checked(opcode))
            binaryOperands(opcode, r, result, slots, operands)
        else
            @compileError("base operation without a body: " ++ @tagName(opcode)),
    };
}

pub const checked_scalars = [_]p.Opcode{
    .integer_add,     .integer_sub,    .integer_mul,     .integer_div, .integer_rem,
    .integer_bit_and, .integer_bit_or, .integer_bit_xor, .equal,       .less,
    .enum_tag,
};

pub const unary_scalars = [_]p.Opcode{ .integer_bit_not, .integer_convert, .enum_tag };

pub fn checked(comptime operation: anytype) bool {
    return within(&checked_scalars, operation);
}

fn within(comptime list: []const p.Opcode, comptime operation: anytype) bool {
    const Operation = @TypeOf(operation);
    for (list) |member| {
        const name = @tagName(member);
        if (@hasField(Operation, name) and @field(Operation, name) == operation) return true;
    }
    return false;
}

fn binaryOperands(
    comptime opcode: p.Opcode,
    r: anytype,
    result: p.Id,
    slots: anytype,
    operands: []const p.Id,
) !Produced(@TypeOf(r)) {
    const left = try read(slots, operands[0]);
    const right = try read(slots, operands[1]);
    return switch (r.schemas[@intCast(left.schema)]) {
        inline .boolean, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => |_, tag| @call(
            .always_inline,
            binary,
            .{ opcode, r, result, @unionInit(p.Schema, @tagName(tag), {}), left, right },
        ),
        .array => |shape| if (comptime opcode == .equal)
            arrayEqual(r, result, left, right)
        else
            binary(opcode, r, result, .{ .array = shape }, left, right),
        else => |shape| binary(opcode, r, result, shape, left, right),
    };
}

fn arrayEqual(
    r: anytype,
    result: p.Id,
    left: anytype,
    right: @TypeOf(left),
) !Produced(@TypeOf(r)) {
    const a = try r.collection(left);
    const b = try r.collection(right);
    if (a.count != b.count or a.element != b.element) return error.InvalidState;
    const element = r.schemas[@intCast(a.element)];
    var same = true;
    var at: u64 = 0;
    while (same and at < a.count) : (at += 1) {
        const x = try r.checkedBits(element, try r.get(a, at));
        const y = try r.checkedBits(element, try r.get(b, at));
        same = std.mem.eql(u8, &x, &y);
    }
    return produced(natural(r, result, @intFromBool(same)));
}

fn binary(
    comptime opcode: p.Opcode,
    r: anytype,
    result: p.Id,
    shape: p.Schema,
    left: anytype,
    right: @TypeOf(left),
) !Outcome(@TypeOf(left)) {
    const a = try r.checkedBits(shape, left);
    const b = try r.checkedBits(shape, right);
    return switch (try @call(.always_inline, checkedBinary, .{ opcode, shape, a, b })) {
        .fault => |fault| .{ .fault = fault },
        .value => |bits| .{ .value = natural(r, result, bits) },
    };
}

pub const Scalar = Outcome(u64);

pub fn acceptsBinary(opcode: p.Opcode, operand: p.Schema) bool {
    return switch (operand) {
        .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => true,
        .boolean => opcode == .equal,
        else => false,
    };
}

pub fn checkedBinary(
    comptime opcode: p.Opcode,
    shape: p.Schema,
    a: [8]u8,
    b: [8]u8,
) data.scalar.Error!Scalar {
    comptime std.debug.assert(checked(opcode));
    switch (shape) {
        inline .boolean, .i8, .i16, .i32, .i64, .u8, .u16, .u32, .u64 => |_, tag| {
            const operand = @unionInit(p.Schema, @tagName(tag), {});
            try data.scalar.validate(operand, a);
            if (comptime !acceptsBinary(opcode, operand)) return error.NotInteger;
            try data.scalar.validate(operand, b);
            return scalarBinary(opcode, tag, index(a), index(b));
        },
        else => {
            try data.scalar.validate(shape, a);
            std.debug.assert(!acceptsBinary(opcode, shape));
            return error.NotInteger;
        },
    }
}

fn Bits(comptime tag: p.SchemaTag) type {
    return switch (tag) {
        .boolean, .u8 => u8,
        .u16 => u16,
        .u32 => u32,
        .u64 => u64,
        .i8 => i8,
        .i16 => i16,
        .i32 => i32,
        .i64 => i64,
        else => @compileError("not a scalar operand: " ++ @tagName(tag)),
    };
}

pub fn scalarBinary(
    comptime opcode: p.Opcode,
    comptime tag: p.SchemaTag,
    left: u64,
    right: u64,
) Scalar {
    comptime std.debug.assert(checked(opcode));
    const T = Bits(tag);
    const U = @Int(.unsigned, @bitSizeOf(T));
    const a: T = @bitCast(@as(U, @truncate(left)));
    const b: T = @bitCast(@as(U, @truncate(right)));
    const overflow: Scalar = .{ .fault = .arithmetic_overflow };
    const value: T = switch (opcode) {
        .equal => return .{ .value = @intFromBool(a == b) },
        .less => return .{ .value = @intFromBool(a < b) },
        .integer_add => std.math.add(T, a, b) catch return overflow,
        .integer_sub => std.math.sub(T, a, b) catch return overflow,
        .integer_mul => std.math.mul(T, a, b) catch return overflow,
        .integer_div, .integer_rem => quotient: {
            if (b == 0) return .{ .fault = .division_by_zero };
            if (@typeInfo(T).int.signedness == .signed and b == -1 and a == std.math.minInt(T))
                return overflow;
            break :quotient if (opcode == .integer_div) @divTrunc(a, b) else @rem(a, b);
        },
        .integer_bit_and => a & b,
        .integer_bit_or => a | b,
        .integer_bit_xor => a ^ b,
        else => @compileError("not a scalar binary operation: " ++ @tagName(opcode)),
    };
    return .{ .value = @as(U, @bitCast(value)) };
}

fn unaryOperand(
    comptime opcode: p.Opcode,
    r: anytype,
    result: p.Id,
    slots: anytype,
    operands: []const p.Id,
) !Produced(@TypeOf(r)) {
    const source = try read(slots, operands[0]);
    return unary(opcode, r, result, r.schemas[@intCast(source.schema)], source);
}

fn positional(comptime Slots: type) bool {
    const info = @typeInfo(Slots);
    return info == .array or (info == .pointer and
        (info.pointer.size == .slice or @typeInfo(info.pointer.child) == .array));
}

fn Slot(comptime Slots: type) type {
    return if (positional(Slots)) std.meta.Elem(Slots) else data.graph.Value;
}

fn read(slots: anytype, id: p.Id) !Slot(@TypeOf(slots)) {
    if (comptime positional(@TypeOf(slots))) {
        const slot = std.math.cast(usize, id) orelse return error.InvalidState;
        if (slot >= slots.len) return error.InvalidState;
        return slots[slot];
    }
    return operands_module.read(slots, id);
}

fn aggregate(
    r: anytype,
    result: p.Id,
    tag: p.Id,
    slots: anytype,
    operands: []const p.Id,
) !Produced(@TypeOf(r)) {
    return produced(try r.aggregate(result, .{
        .tag = tag,
        .fields = try gather(r, slots, operands),
    }));
}

fn gather(
    r: anytype,
    slots: anytype,
    operands: []const p.Id,
) ![]const std.meta.Child(@TypeOf(r)).Value {
    if (comptime positional(@TypeOf(slots))) {
        if (identity(operands) and operands.len <= slots.len) return slots[0..operands.len];
    }
    const fields = try r.allocator.alloc(std.meta.Child(@TypeOf(r)).Value, operands.len);
    for (fields, operands) |*field, slot| field.* = try read(slots, slot);
    return fields;
}

fn identity(operands: []const p.Id) bool {
    for (operands, 0..) |operand, expected| if (operand != expected) return false;
    return true;
}

fn sequenceOperands(
    comptime opcode: p.Opcode,
    r: anytype,
    result: p.Id,
    slots: anytype,
    operands: []const p.Id,
) !Produced(@TypeOf(r)) {
    const source = try read(slots, operands[0]);
    const items = try r.collection(source);
    const outcome = switch (opcode) {
        .sequence_length => produced(natural(r, result, items.count)),
        .sequence_get => try sequenceGet(r, result, items, try position(r, slots, operands[1])),
        .sequence_append => try sequenceAppend(r, result, items, try read(slots, operands[1])),
        .sequence_concat => try sequenceConcat(
            r,
            result,
            items,
            try r.collection(try read(slots, operands[1])),
        ),
        .sequence_set => try sequenceSet(
            r,
            result,
            items,
            try position(r, slots, operands[1]),
            try read(slots, operands[2]),
        ),
        .sequence_take => try sequenceTake(r, result, items, try position(r, slots, operands[1])),
        .sequence_pop => try sequencePop(r, result, source.schema, items),
        .sequence_pop_last => try sequencePopLast(r, result, source.schema, items),
        else => @compileError("not a sequence operation: " ++ @tagName(opcode)),
    };
    r.finishCollection(source, items);
    return outcome;
}

fn blobOperands(
    comptime opcode: p.Opcode,
    r: anytype,
    result: p.Id,
    slots: anytype,
    operands: []const p.Id,
) !Produced(@TypeOf(r)) {
    const left = try read(slots, operands[0]);
    return switch (opcode) {
        .text_scalar => textScalar(r, result, r.bits(left)),
        .text_integer => textInteger(r, result, r.schemas[@intCast(left.schema)], r.bits(left)),
        .blob_from_byte => blobFromByte(r, result, r.bits(left)),
        .blob_length => produced(natural(r, result, (try r.blobBytes(left)).len)),
        .blob_concat => blobConcat(r, result, try r.blobBytes(left), try r.blobBytes(
            try read(slots, operands[1]),
        )),
        .blob_compare => produced(blobCompare(r, result, try r.blobBytes(left), try r.blobBytes(
            try read(slots, operands[1]),
        ))),
        .blob_byte => blobByte(
            r,
            result,
            try r.blobBytes(left),
            try position(r, slots, operands[1]),
        ),
        .blob_slice => blobSlice(
            r,
            result,
            left,
            try position(r, slots, operands[1]),
            try position(r, slots, operands[2]),
        ),
        .blob_span => produced(natural(r, result, try blobSpan(
            r,
            left,
            try position(r, slots, operands[1]),
            try position(r, slots, operands[2]),
            try read(slots, operands[3]),
        ))),
        else => @compileError("not a blob operation: " ++ @tagName(opcode)),
    };
}

fn choice(r: anytype, slots: anytype, condition: p.Id) !usize {
    return selected(r.bits(try read(slots, condition)));
}

fn position(r: anytype, slots: anytype, operand: p.Id) !u64 {
    return index(r.bits(try read(slots, operand)));
}

pub fn index(bits: [8]u8) u64 {
    return std.mem.readInt(u64, &bits, .little);
}

pub fn bitsOf(word: u64) [8]u8 {
    var result: [8]u8 = undefined;
    std.mem.writeInt(u64, &result, word, .little);
    return result;
}

pub fn truth(bits: [8]u8) bool {
    return bits[0] == 1;
}

pub fn selected(condition: [8]u8) usize {
    return if (truth(condition)) 1 else 2;
}

pub fn negate(bits: [8]u8) [8]u8 {
    var result: [8]u8 = @splat(0);
    result[0] = 1 - bits[0];
    return result;
}

fn natural(r: anytype, schema: p.Id, n: u64) std.meta.Child(@TypeOf(r)).Value {
    return r.word(schema, bitsOf(n));
}

pub fn unary(
    comptime opcode: p.Opcode,
    r: anytype,
    result: p.Id,
    shape: p.Schema,
    source: anytype,
) !Outcome(@TypeOf(source)) {
    const target = r.schemas[@intCast(result)];
    const bits = r.bits(source);
    if (comptime checked(opcode))
        return .{ .value = natural(r, result, try checkedTag(shape, target, bits)) };
    return scalar(r, result, try data.scalar.unary(opcode, shape, target, bits));
}

pub fn acceptsTag(source: p.Schema, target: p.Schema) bool {
    return source == .enumeration and target == .u32;
}

pub fn checkedTag(source: p.Schema, target: p.Schema, input: [8]u8) data.scalar.Error!u64 {
    comptime std.debug.assert(checked(p.Opcode.enum_tag));
    try data.scalar.validate(source, input);
    if (!acceptsTag(source, target)) return error.InvalidScalar;
    return enumTag(index(input));
}

pub fn enumTag(word: u64) u64 {
    return word;
}

fn scalar(r: anytype, result: p.Id, outcome: data.scalar.Result) Produced(@TypeOf(r)) {
    return switch (outcome) {
        .fault => |fault| .{ .fault = fault },
        .value => |bits| .{ .value = r.word(result, bits) },
    };
}

pub fn variantPayload(r: anytype, source: anytype, expected: p.Id) !Outcome(@TypeOf(source)) {
    const tag = try r.variantTag(source);
    if (!selects(expected, tag)) return .{ .fault = .invalid_variant };
    return produced(try r.variantPayload(source, tag));
}

pub fn selects(expected: u64, tag: u64) bool {
    return tag == expected;
}

pub fn fits(shape: p.Schema, count: u64, extra: u64) bool {
    if (shape != .vector) return true;
    return count <= shape.vector.maximum and extra <= shape.vector.maximum - count;
}

pub fn sequenceGet(r: anytype, result: p.Id, items: anytype, at: u64) !Produced(@TypeOf(r)) {
    const shape = r.schemas[@intCast(result)].sum;
    const item = try r.find(items, at);
    return produced(try r.aggregate(result, .{
        .tag = @intFromBool(item != null),
        .fields = &.{item orelse natural(r, shape[0], 0)},
    }));
}

pub fn sequenceAppend(
    r: anytype,
    result: p.Id,
    items: anytype,
    item: std.meta.Child(@TypeOf(r)).Value,
) !Produced(@TypeOf(r)) {
    if (!fits(r.schemas[@intCast(result)], items.count, 1)) return .{ .fault = .capacity_exceeded };
    return produced(try r.appended(result, items, item));
}

pub fn sequenceConcat(
    r: anytype,
    result: p.Id,
    items: anytype,
    other: @TypeOf(items),
) !Produced(@TypeOf(r)) {
    if (!fits(r.schemas[@intCast(result)], items.count, other.count))
        return .{ .fault = .capacity_exceeded };
    return produced(try r.concatenated(result, items, other));
}

pub fn sequenceSet(
    r: anytype,
    result: p.Id,
    items: anytype,
    at: u64,
    item: std.meta.Child(@TypeOf(r)).Value,
) !Produced(@TypeOf(r)) {
    if (at >= items.count) return .{ .fault = .invalid_index };
    return produced(try r.replaced(result, items, at, item));
}

pub fn sequenceTake(r: anytype, result: p.Id, items: anytype, count: u64) !Produced(@TypeOf(r)) {
    return produced(try r.taken(result, items, @min(count, items.count)));
}

pub fn sequencePop(
    r: anytype,
    result: p.Id,
    source: p.Id,
    items: anytype,
) !Produced(@TypeOf(r)) {
    const shape = r.schemas[@intCast(result)].sum;
    const present = items.count != 0;
    if (!present) return produced(try r.aggregate(result, .{
        .fields = &.{natural(r, shape[0], 0)},
    }));
    const pair = try r.prepareAggregate(shape[1], 0, 2);
    errdefer pair.cancel(r);
    const option = try r.prepareAggregate(result, 1, 1);
    errdefer option.cancel(r);
    const split = try r.popParts(source, items, false);
    const payload = try pair.finish(r, &.{ split.item.?, split.rest });
    return produced(try option.finish(r, &.{payload}));
}

pub fn sequencePopLast(
    r: anytype,
    result: p.Id,
    source: p.Id,
    items: anytype,
) !Produced(@TypeOf(r)) {
    const shape = r.schemas[@intCast(result)].product;
    const optional = r.schemas[@intCast(shape[1])].sum;
    const present = items.count != 0;
    const option = try r.prepareAggregate(shape[1], @intFromBool(present), 1);
    errdefer option.cancel(r);
    const pair = try r.prepareAggregate(result, 0, 2);
    errdefer pair.cancel(r);
    const split = try r.popParts(source, items, true);
    const item = split.item orelse natural(r, optional[0], 0);
    const last = try option.finish(r, &.{item});
    return produced(try pair.finish(r, &.{ split.rest, last }));
}

fn bound(shape: p.Schema, size: u64) ?p.Fault {
    return switch (shape) {
        .bounded_text, .bounded_bytes => |n| if (size > n) .capacity_exceeded else null,
        else => null,
    };
}

pub fn blob(r: anytype, schema: p.Id, parts: []const []const u8) !Produced(@TypeOf(r)) {
    var size: usize = 0;
    for (parts) |part| size = std.math.add(usize, size, part.len) catch return error.OutOfMemory;
    if (bound(r.schemas[@intCast(schema)], size)) |fault| return .{ .fault = fault };
    return produced(try r.blob(schema, parts));
}

pub fn textScalar(r: anytype, result: p.Id, bits: [8]u8) !Produced(@TypeOf(r)) {
    const raw: u32 = @truncate(index(bits));
    if (raw > std.math.maxInt(u21)) return .{ .fault = .invalid_utf8 };
    var encoded: [4]u8 = undefined;
    const count = std.unicode.utf8Encode(@intCast(raw), &encoded) catch
        return .{ .fault = .invalid_utf8 };
    return blob(r, result, &.{encoded[0..count]});
}

pub fn textInteger(r: anytype, result: p.Id, shape: p.Schema, bits: [8]u8) !Produced(@TypeOf(r)) {
    const n = try data.scalar.integer(shape, bits);
    var digits: [40]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{n}) catch return error.InvalidValue;
    return blob(r, result, &.{text});
}

pub fn blobFromByte(r: anytype, result: p.Id, bits: [8]u8) !Produced(@TypeOf(r)) {
    return blob(r, result, &.{bits[0..1]});
}

pub fn blobConcat(r: anytype, result: p.Id, a: []const u8, b: []const u8) !Produced(@TypeOf(r)) {
    return blob(r, result, &.{ a, b });
}

pub fn blobCompare(
    r: anytype,
    result: p.Id,
    a: []const u8,
    b: []const u8,
) std.meta.Child(@TypeOf(r)).Value {
    const order: i8 = switch (std.mem.order(u8, a, b)) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    };
    return r.word(result, data.scalar.fromInteger(.i8, order).?);
}

pub fn blobByte(r: anytype, result: p.Id, a: []const u8, at: u64) !Produced(@TypeOf(r)) {
    const shape = r.schemas[@intCast(result)].sum;
    const present = at < a.len;
    const child = if (present) natural(r, shape[1], a[@intCast(at)]) else natural(r, shape[0], 0);
    return produced(try r.aggregate(result, .{
        .tag = @intFromBool(present),
        .fields = &.{child},
    }));
}

pub fn blobSlice(
    r: anytype,
    result: p.Id,
    source: std.meta.Child(@TypeOf(r)).Value,
    start: u64,
    end: u64,
) !Produced(@TypeOf(r)) {
    const view = try r.byteView(source);
    defer r.endByteView(view);
    return switch (data.blob.sliceAs(r.schemas[@intCast(result)], view.bytes, start, end)) {
        .fault => |fault| .{ .fault = fault },
        .bytes => |window| produced(try r.byteValue(result, window)),
    };
}

pub fn blobSpan(
    r: anytype,
    source: std.meta.Child(@TypeOf(r)).Value,
    start: u64,
    limit: u64,
    class: @TypeOf(source),
) !u64 {
    return data.blob.span(try r.blobBytes(source), start, limit, try r.blobBytes(class));
}

pub fn blobFault(shape: p.Schema, bytes: []const u8) ?p.Fault {
    if (bound(shape, bytes.len)) |fault| return fault;
    if ((shape == .text or shape == .bounded_text) and
        !std.unicode.utf8ValidateSlice(bytes)) return .invalid_utf8;
    return null;
}

pub fn failure(instruction: ir.Instruction, fault: p.Fault) ?p.Id {
    for (instruction.failures) |declared| if (declared.kind == fault) return declared.value;
    return null;
}

pub fn transfer(
    c: anytype,
    r: anytype,
    program: ir.Program,
    terminator: ir.Terminator,
    slots: anytype,
) !void {
    switch (terminator) {
        inline else => |operation, tag| return if (comptime profile.permitsTerminator(tag))
            terminate(tag, c, r, program, operation, slots)
        else
            error.UnsupportedTransition,
    }
}

fn terminate(
    comptime tag: p.TerminatorTag,
    c: anytype,
    r: anytype,
    program: ir.Program,
    operation: @FieldType(ir.Terminator, @tagName(tag)),
    slots: anytype,
) !void {
    switch (tag) {
        .return_value => {
            const value = try read(slots, operation);
            if (c.caller()) |caller| return c.resumeCaller(caller, value);
            return c.complete(value);
        },
        .fail => return c.fail(try read(slots, operation)),
        .jump => return c.jump(operation, null),
        .yield_value => {
            try c.jump(operation, null);
            c.yielded();
        },
        .branch => {
            const condition = r.bits(try read(slots, operation.condition));
            return c.jump(branchEdge(operation, condition), null);
        },
        .call => return c.call(operation, slots, isTail(program, operation.next)),
        .perform => return c.perform(operation, try read(slots, operation.payload)),
        .switch_variant => {
            const parts = try r.split(try read(slots, operation.value));
            try c.consume(operation.value, c.slotSchema(operation.value));
            return c.jump(operation.cases[@intCast(parts.tag)], parts.fields[0]);
        },
        .unpack_product => {
            const value = try read(slots, operation.value);
            const parts = try r.split(value);
            try c.consume(operation.value, value.schema);
            try c.scope(operation.next.block);
            for (parts.fields, operation.destinations) |field, slot| try c.bind(slot, field);
            return c.jump(operation.next, null);
        },
        else => @compileError("base terminator without a body: " ++ @tagName(tag)),
    }
}

pub fn branchEdge(operation: @FieldType(ir.Terminator, "branch"), condition: [8]u8) ir.Edge {
    return if (truth(condition)) operation.when_true else operation.when_false;
}

pub fn isTail(program: ir.Program, edge: ir.Edge) bool {
    const target = program.blocks[@intCast(edge.block)];
    return target.instructions.len == 0 and target.terminator == .return_value and
        edge.assignments.len == 1 and edge.assignments[0].source == .returned and
        edge.assignments[0].destination == target.terminator.return_value;
}

pub fn retained(
    pool: *data.analysis_sets.Pool,
    live: []const []const data.analysis_sets.Root,
    edge: ir.Edge,
) data.analysis_sets.Error!data.analysis_sets.Root {
    const after = live[@intCast(edge.block)][0];
    var root = after;
    for (edge.assignments) |assignment| root = try pool.remove(root, assignment.destination);
    for (edge.assignments) |assignment| {
        if (assignment.source == .slot and pool.contains(after, assignment.destination))
            root = try pool.insert(root, assignment.source.slot);
    }
    return root;
}

pub fn continuation(terminator: ir.Terminator) ?ir.Edge {
    return switch (terminator) {
        .call => |operation| operation.next,
        .perform => |operation| operation.next,
        else => null,
    };
}
