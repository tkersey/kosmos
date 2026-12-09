// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("compiler_options");
const data = @import("horos_data");
const ops = @import("../base/ops.zig");
const p = data.program;

pub const Word = u64;
pub const Literal = @import("../interpreter_v2/literal.zig").Literal;
pub const immortal: u32 = std.math.maxInt(u32);
pub const Error = error{ OutOfMemory, InvalidState, InvalidValue, InvalidScalar, NotInteger };

pub const Cause = enum { fuel, depth, allocation };

pub const Decision = enum {
    admission,
    pin,
    segment,
    settle,
    materialize,
    compact,
    reoptimize,
    cut,
    selection,
};

pub fn Decided(comptime T: type) type {
    return union(enum) { done: T, refused: Cause };
}

const Witness = struct { trips: std.EnumSet(Cause) = .empty };

threadlocal var armed: ?*Witness = null;

pub const DecisionHook = struct {
    strict: bool = true,
    fault: ?Decision = null,
    ordinal: usize = 0,
    raised: ?anyerror = null,
    names: usize = 0,
};

const DecisionState = if (builtin.is_test) DecisionHook else void;
pub threadlocal var decision_hook: DecisionState = if (builtin.is_test) .{} else {};

pub fn decide(
    comptime decision: Decision,
    comptime step: anytype,
    arguments: anytype,
) Failure(step)!Decided(Payload(step)) {
    var witness: Witness = .{};
    const previous = armed;
    armed = &witness;
    defer armed = previous;
    if (builtin.is_test and decision_hook.fault == decision) {
        const names = comptime ordinaries(Failure(step));
        decision_hook.fault = null;
        decision_hook.names = names.len;
        if (decision_hook.ordinal < names.len) {
            decision_hook.raised = names[decision_hook.ordinal];
            return names[decision_hook.ordinal];
        }
    }
    const strict = if (builtin.is_test) decision_hook.strict else options.strict_decisions;
    const value = @call(.auto, step, arguments) catch |err| {
        const cause = causeOf(err) orelse return err;
        if (witness.trips.contains(cause)) return .{ .refused = cause };
        if (strict) std.debug.panic("{t} without a witnessed trip", .{err});
        return err;
    };
    if (strict and witness.trips.count() != 0)
        std.debug.panic("{t} absorbed a witnessed trip", .{decision});
    return .{ .done = value };
}

pub fn exhaust(comptime cause: Cause) Exhaustion(cause) {
    if (armed) |witness| witness.trips.insert(cause);
    return switch (cause) {
        .fuel => error.FuelExhausted,
        .depth => error.DepthExhausted,
        .allocation => error.OutOfMemory,
    };
}

fn Exhaustion(comptime cause: Cause) type {
    return switch (cause) {
        .fuel => error{FuelExhausted},
        .depth => error{DepthExhausted},
        .allocation => error{OutOfMemory},
    };
}

fn causeOf(err: anyerror) ?Cause {
    return switch (err) {
        error.FuelExhausted => .fuel,
        error.DepthExhausted => .depth,
        error.OutOfMemory => .allocation,
        else => null,
    };
}

fn ordinaries(comptime E: type) []const E {
    const names = @typeInfo(E).error_set.error_names.?;
    @setEvalBranchQuota(64 * names.len + 1000);
    var result: [names.len]E = undefined;
    var count: usize = 0;
    for (names) |name| {
        if (causeOf(@field(E, name)) != null) continue;
        result[count] = @field(E, name);
        count += 1;
    }
    const final = result[0..count].*;
    return &final;
}

fn Returned(comptime step: anytype) type {
    return @typeInfo(@TypeOf(step)).@"fn".return_type.?;
}

fn Failure(comptime step: anytype) type {
    return @typeInfo(Returned(step)).error_union.error_set;
}

fn Payload(comptime step: anytype) type {
    return @typeInfo(Returned(step)).error_union.payload;
}

pub const Metered = struct {
    parent: std.mem.Allocator,

    pub fn allocator(self: *Metered) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn refuse() ?[*]u8 {
        switch (exhaust(.allocation)) {
            error.OutOfMemory => return null,
        }
    }

    fn alloc(context: *anyopaque, size: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Metered = @ptrCast(@alignCast(context));
        return self.parent.rawAlloc(size, alignment, ra) orelse refuse();
    }

    fn resize(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        size: usize,
        ra: usize,
    ) bool {
        const self: *Metered = @ptrCast(@alignCast(context));
        return self.parent.rawResize(memory, alignment, size, ra);
    }

    fn remap(
        context: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        size: usize,
        ra: usize,
    ) ?[*]u8 {
        const self: *Metered = @ptrCast(@alignCast(context));
        return self.parent.rawRemap(memory, alignment, size, ra);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Metered = @ptrCast(@alignCast(context));
        self.parent.rawFree(memory, alignment, ra);
    }
};

pub const Kind = enum(u8) { scalar, empty, tag, product, sum, sequence, blob };

pub fn reference(kind: Kind) bool {
    return switch (kind) {
        .product, .sum, .sequence, .blob => true,
        .scalar, .empty, .tag => false,
    };
}

pub const Layout = struct {
    kind: Kind,
    children: []const p.Id = &.{},
    element: p.Id = 0,
    referenced: bool = false,
};

pub const Catalog = struct {
    schemas: []const p.Schema,
    layouts: []Layout,
    minimum: []const u64,

    pub fn init(
        allocator: std.mem.Allocator,
        schemas: []const p.Schema,
        minimum: []const u64,
    ) Error!Catalog {
        return initLayouts(allocator, schemas, minimum, null);
    }

    pub fn forLiterals(
        allocator: std.mem.Allocator,
        admitted: *const data.program_image.Admitted,
    ) Error!Catalog {
        const facts = admitted.schemaFacts();
        return initLayouts(allocator, admitted.program().schemas, facts.minimum, facts.exportable);
    }

    fn initLayouts(
        allocator: std.mem.Allocator,
        schemas: []const p.Schema,
        minimum: []const u64,
        exportable: ?[]const bool,
    ) Error!Catalog {
        std.debug.assert(minimum.len == schemas.len);
        if (schemas.len >= std.math.maxInt(u32)) return error.InvalidValue;
        const layouts = try allocator.alloc(Layout, schemas.len);
        errdefer allocator.free(layouts);
        for (schemas, layouts, 0..) |schema, *layout, i| {
            layout.* = if (exportable != null and !exportable.?[i])
                .{ .kind = .empty }
            else
                try direct(schema);
        }
        for (layouts) |*layout| if (layout.kind == .sum and tagOnly(schemas, layout.children)) {
            layout.kind = .tag;
        };
        for (layouts) |*layout| layout.referenced = switch (layout.kind) {
            .product, .sum => any(layouts, layout.children),
            .sequence => reference(layouts[@intCast(layout.element)].kind),
            else => false,
        };
        return .{ .schemas = schemas, .layouts = layouts, .minimum = minimum };
    }

    pub fn deinit(self: *Catalog, allocator: std.mem.Allocator) void {
        allocator.free(self.layouts);
        self.* = undefined;
    }

    pub fn kind(self: *const Catalog, schema: p.Id) Kind {
        return self.layouts[@intCast(schema)].kind;
    }

    pub fn counted(self: *const Catalog, schema: p.Id) bool {
        return reference(self.kind(schema));
    }

    fn direct(schema: p.Schema) Error!Layout {
        if (data.scalar.width(schema) != null) return .{ .kind = .scalar };
        return switch (schema) {
            .product => |children| .{
                .kind = if (children.len == 0) .empty else .product,
                .children = children,
            },
            .sum => |children| .{ .kind = .sum, .children = children },
            .seq => |element| .{ .kind = .sequence, .element = element },
            .vector => |vector| .{ .kind = .sequence, .element = vector.element },
            .array => |array| .{ .kind = .sequence, .element = array.element },
            .bytes, .text, .bounded_bytes, .bounded_text => .{ .kind = .blob },
            .unit, .boolean, .i8, .i16, .i32, .i64 => error.InvalidValue,
            .u8, .u16, .u32, .u64, .enumeration, .internal => error.InvalidValue,
        };
    }

    fn tagOnly(schemas: []const p.Schema, children: []const p.Id) bool {
        for (children) |child| switch (schemas[@intCast(child)]) {
            .unit => {},
            .product => |members| if (members.len != 0) return false,
            else => return false,
        };
        return true;
    }

    fn any(layouts: []const Layout, children: []const p.Id) bool {
        for (children) |child| if (reference(layouts[@intCast(child)].kind)) return true;
        return false;
    }
};

pub const Header = extern struct { rc: u32, len: u32 };
pub const SequenceHeader = extern struct { rc: u32, len: u32, capacity: u32, offset: u32 };

comptime {
    std.debug.assert(@sizeOf(Header) == @sizeOf(Word));
    std.debug.assert(@sizeOf(SequenceHeader) == 2 * @sizeOf(Word));
}

pub fn header(word: Word) *Header {
    std.debug.assert(word != 0);
    return @ptrFromInt(@as(usize, @intCast(word)));
}

pub fn sequenceHeader(word: Word) *SequenceHeader {
    std.debug.assert(word != 0);
    return @ptrFromInt(@as(usize, @intCast(word)));
}

pub fn fields(word: Word) [*]Word {
    return @ptrFromInt(@as(usize, @intCast(word)) + @sizeOf(Header));
}

pub fn elements(word: Word) [*]Word {
    const base: [*]Word = @ptrFromInt(@as(usize, @intCast(word)) + @sizeOf(SequenceHeader));
    return base + sequenceHeader(word).offset;
}

pub fn repeated(word: Word) bool {
    return word != 0 and sequenceHeader(word).capacity == 0;
}

pub fn storage(word: Word) [*]Word {
    return @ptrFromInt(@as(usize, @intCast(word)) + @sizeOf(SequenceHeader));
}

pub fn length(word: Word) u32 {
    return if (word == 0) 0 else header(word).len;
}

pub fn borrowedElement(word: Word, at: u64) Word {
    std.debug.assert(at < length(word));
    return elements(word)[if (repeated(word)) 0 else @intCast(at)];
}

fn octets(word: Word) [*]u8 {
    return @ptrFromInt(@as(usize, @intCast(word)) + @sizeOf(Header));
}

pub fn bytes(word: Word) []const u8 {
    if (word == 0) return &.{};
    return octets(word)[0..header(word).len];
}

pub fn blobWords(len: usize) usize {
    return 1 + len / @sizeOf(Word) + @intFromBool(len % @sizeOf(Word) != 0);
}

pub const empty: Word = 0;

pub fn tagged(tag: u64) Word {
    return tag;
}

pub fn member(word: Word, index: usize, counted: bool) Word {
    const result = fields(word)[index];
    if (counted) dup(result);
    return result;
}

pub fn discriminant(word: Word, kind: Kind) Word {
    std.debug.assert(kind == .tag or kind == .sum);
    return if (kind == .sum) header(word).len else word;
}

pub fn carried(word: Word, kind: Kind, counted: bool) Word {
    std.debug.assert(kind == .tag or kind == .sum);
    return if (kind == .sum) member(word, 0, counted) else empty;
}

pub fn unique(word: Word) bool {
    return word != 0 and header(word).rc == 1;
}

fn cellSlice(word: Word, words: usize) []Word {
    const base: [*]Word = @ptrFromInt(@as(usize, @intCast(word)));
    return base[0..words];
}

pub fn dup(word: Word) void {
    if (word == 0) return;
    const cell = header(word);
    if (cell.rc == immortal) return;
    std.debug.assert(cell.rc != 0 and cell.rc < immortal - 1);
    cell.rc += 1;
}

pub const Statistics = struct {
    allocations: u64 = 0,
    reused: u64 = 0,
    copied: u64 = 0,
    copied_words: u64 = 0,
    in_place: u64 = 0,
    shells: u64 = 0,
    peak_words: u64 = 0,
};

const small_words = 64;
const chunk_words_min = 256;
const chunk_words_max = 1 << 16;

pub const Heap = struct {
    backing: std.mem.Allocator,
    limit_words: u64 = std.math.maxInt(u64),
    mortal: bool = true,
    refuse_allocation: if (builtin.is_test) ?u64 else void = if (builtin.is_test) null else {},
    free: [small_words + 1]Word = @splat(0),
    chunk: []Word = &.{},
    chunks: std.ArrayList([]Word) = .empty,
    large: std.AutoHashMapUnmanaged(Word, usize) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    live_words: u64 = 0,
    live_cells: u64 = 0,
    statistics: Statistics = .{},

    const Pending = struct { word: Word, schema: p.Id };

    pub fn deinit(self: *Heap) void {
        for (self.chunks.items) |chunk| self.backing.free(chunk);
        var cells = self.large.iterator();
        while (cells.next()) |entry| self.backing.free(
            cellSlice(entry.key_ptr.*, entry.value_ptr.*),
        );
        self.chunks.deinit(self.backing);
        self.large.deinit(self.backing);
        self.pending.deinit(self.backing);
        self.* = undefined;
    }

    fn refuse() error{OutOfMemory} {
        return exhaust(.allocation);
    }

    pub fn addExtent(count: usize, extra: usize) error{OutOfMemory}!usize {
        return std.math.add(usize, count, extra) catch refuse();
    }

    pub fn extentBytes(comptime T: type, count: usize) error{OutOfMemory}!usize {
        return std.math.mul(usize, count, @sizeOf(T)) catch refuse();
    }

    pub fn extent(_: *const Heap, count: u64) error{OutOfMemory}!u32 {
        return std.math.cast(u32, count) orelse refuse();
    }

    pub fn allocate(self: *Heap, words: usize) Error!Word {
        std.debug.assert(words >= 2);
        if (builtin.is_test and self.refuse_allocation == self.statistics.allocations)
            return refuse();
        _ = try extentBytes(Word, words);
        if (words > self.limit_words -| self.live_words) return refuse();
        const cell = self.claim(words) catch return refuse();
        self.live_words += words;
        self.live_cells += 1;
        self.statistics.allocations += 1;
        self.statistics.peak_words = @max(self.statistics.peak_words, self.live_words);
        return cell;
    }

    fn claim(self: *Heap, words: usize) error{OutOfMemory}!Word {
        if (self.mortal) {
            const capacity = std.math.cast(usize, self.live_cells + 1) orelse return refuse();
            try self.pending.ensureTotalCapacity(self.backing, capacity);
        }
        return if (words <= small_words) self.small(words) else self.big(words);
    }

    fn small(self: *Heap, words: usize) error{OutOfMemory}!Word {
        const head = self.free[words];
        if (head != 0) {
            const link: [*]Word = @ptrFromInt(@as(usize, @intCast(head)));
            self.free[words] = link[1];
            self.statistics.reused += 1;
            return head;
        }
        if (self.chunk.len < words) {
            const previous = if (self.chunks.items.len == 0) 0 else self.chunks.getLast().len;
            const size = std.math.clamp(previous * 2, chunk_words_min, chunk_words_max);
            try self.chunks.ensureUnusedCapacity(self.backing, 1);
            const chunk = try self.backing.alloc(Word, size);
            self.chunks.appendAssumeCapacity(chunk);
            self.chunk = chunk;
        }
        const cell = self.chunk[0..words];
        self.chunk = self.chunk[words..];
        return @intFromPtr(cell.ptr);
    }

    fn big(self: *Heap, words: usize) error{OutOfMemory}!Word {
        try self.large.ensureUnusedCapacity(self.backing, 1);
        const cell = try self.backing.alloc(Word, words);
        const word: Word = @intFromPtr(cell.ptr);
        self.large.putAssumeCapacityNoClobber(word, words);
        return word;
    }

    pub fn release(self: *Heap, word: Word, words: usize) void {
        std.debug.assert(self.live_words >= words and self.live_cells != 0);
        self.live_words -= words;
        self.live_cells -= 1;
        const cell: [*]Word = @ptrFromInt(@as(usize, @intCast(word)));
        cell[0] = 0;
        if (words <= small_words) {
            cell[1] = self.free[words];
            self.free[words] = word;
            return;
        }
        const removed = self.large.fetchRemove(word) orelse unreachable;
        std.debug.assert(removed.value == words);
        self.backing.free(cellSlice(word, words));
    }

    pub fn product(self: *Heap, count: usize) Error!Word {
        const word = try self.uninitializedProduct(count);
        @memset(fields(word)[0..count], 0);
        return word;
    }

    pub fn uninitializedProduct(self: *Heap, count: usize) Error!Word {
        std.debug.assert(count != 0);
        const len = try self.extent(count);
        const words = try addExtent(count, 1);
        const word = try self.allocate(words);
        header(word).* = .{ .rc = self.birth(), .len = len };
        return word;
    }

    pub fn sum(self: *Heap, tag: u32, payload: Word) Error!Word {
        const word = try self.allocate(2);
        header(word).* = .{ .rc = self.birth(), .len = tag };
        fields(word)[0] = payload;
        return word;
    }

    pub fn sequence(self: *Heap, count: usize, capacity: usize) Error!Word {
        std.debug.assert(count <= capacity and capacity != 0);
        const cells = try self.extent(capacity);
        const words = try addExtent(capacity, 2);
        const word = try self.allocate(words);
        sequenceHeader(word).* = .{
            .rc = self.birth(),
            .len = @intCast(count),
            .capacity = cells,
            .offset = 0,
        };
        @memset(storage(word)[0..capacity], 0);
        return word;
    }

    pub fn repeatedSequence(self: *Heap, count: u32) Error!Word {
        std.debug.assert(!self.mortal and count != 0);
        const word = try self.allocate(3);
        sequenceHeader(word).* = .{ .rc = immortal, .len = count, .capacity = 0, .offset = 0 };
        storage(word)[0] = 0;
        return word;
    }

    pub fn blob(self: *Heap, count: usize) Error!Word {
        std.debug.assert(count != 0);
        const counted = try self.extent(count);
        const word = try self.allocate(blobWords(count));
        header(word).* = .{ .rc = self.birth(), .len = counted };
        return word;
    }

    pub fn filled(self: *Heap, parts: []const []const u8) Error!Word {
        var measured: u64 = 0;
        for (parts) |part| measured +|= part.len;
        if (measured == 0) return 0;
        const cell = try self.blob(try self.extent(measured));
        var at: usize = 0;
        for (parts) |part| {
            @memcpy(octets(cell)[at..][0..part.len], part);
            at += part.len;
        }
        return cell;
    }

    fn birth(self: *const Heap) u32 {
        return if (self.mortal) 1 else immortal;
    }

    pub fn drop(self: *Heap, catalog: *const Catalog, schema: p.Id, word: Word) void {
        if (catalog.counted(schema)) self.dropCounted(catalog, schema, word);
    }

    pub inline fn dropCounted(self: *Heap, catalog: *const Catalog, schema: p.Id, word: Word) void {
        if (word == 0) return;
        const cell = header(word);
        if (cell.rc -% 2 < immortal - 2) {
            cell.rc -= 1;
            return;
        }
        self.collect(catalog, schema, word);
    }

    fn collect(self: *Heap, catalog: *const Catalog, schema: p.Id, word: Word) void {
        if (!decrement(catalog, schema, word)) return;
        self.pending.appendAssumeCapacity(.{ .word = word, .schema = schema });
        while (self.pending.pop()) |item| self.dispose(catalog, item);
    }

    fn decrement(catalog: *const Catalog, schema: p.Id, word: Word) bool {
        if (word == 0 or !catalog.counted(schema)) return false;
        const cell = header(word);
        if (cell.rc == immortal) return false;
        std.debug.assert(cell.rc != 0);
        cell.rc -= 1;
        return cell.rc == 0;
    }

    fn dispose(self: *Heap, catalog: *const Catalog, item: Pending) void {
        const layout = catalog.layouts[@intCast(item.schema)];
        const word = item.word;
        switch (layout.kind) {
            .product => {
                if (layout.referenced) for (layout.children, 0..) |child, i| {
                    self.schedule(catalog, child, fields(word)[i]);
                };
                self.release(word, 1 + layout.children.len);
            },
            .sum => {
                self.schedule(catalog, layout.children[header(word).len], fields(word)[0]);
                self.release(word, 2);
            },
            .sequence => {
                const cell = sequenceHeader(word);
                if (layout.referenced) for (elements(word)[0..cell.len]) |element| {
                    self.schedule(catalog, layout.element, element);
                };
                self.release(word, 2 + @as(usize, cell.capacity));
            },
            .blob => self.release(word, blobWords(header(word).len)),
            .scalar, .empty, .tag => unreachable,
        }
    }

    fn schedule(self: *Heap, catalog: *const Catalog, schema: p.Id, word: Word) void {
        if (!decrement(catalog, schema, word)) return;
        self.pending.appendAssumeCapacity(.{ .word = word, .schema = schema });
    }

    pub fn shell(self: *Heap, catalog: *const Catalog, schema: p.Id, word: Word) void {
        std.debug.assert(unique(word));
        self.statistics.shells += 1;
        const layout = catalog.layouts[@intCast(schema)];
        switch (layout.kind) {
            .product => self.release(word, 1 + layout.children.len),
            .sum => self.release(word, 2),
            else => unreachable,
        }
    }
};

pub const Native = struct { word: Word, schema: p.Id, owned: bool = true };
pub const Parts = struct { tag: p.Id = 0, fields: []const Native };
pub const Items = struct { schema: p.Id, element: p.Id, word: Word, count: u64, owned: bool };

fn growth(needed: usize) usize {
    return @max(4, needed +| needed / 2);
}

pub const Tier = enum { lowered, ahead };

pub const Repr = Representation(.lowered);
pub const AheadRepr = Representation(.ahead);

comptime {
    std.debug.assert(@sizeOf(Repr) == @sizeOf(AheadRepr));
    for (@typeInfo(Repr).@"struct".field_names) |name| {
        std.debug.assert(@offsetOf(Repr, name) == @offsetOf(AheadRepr, name));
    }
}

pub fn Representation(comptime tier: Tier) type {
    return struct {
        const Self = @This();
        pub const form = tier;
        pub const Value = Native;
        allocator: std.mem.Allocator = .failing,
        schemas: []const p.Schema,
        catalog: *const Catalog,
        heap: *Heap,
        literals: []const Literal = &.{},

        pub fn adopt(self: *const Self, value: Native) Word {
            if (!value.owned and self.catalog.counted(value.schema)) dup(value.word);
            return value.word;
        }

        pub fn release(self: *Self, value: Native) void {
            self.heap.drop(self.catalog, value.schema, value.word);
        }

        pub fn constant(self: *Self, id: p.Id) Error!Native {
            const index = std.math.cast(usize, id) orelse return error.InvalidState;
            if (index >= self.literals.len) return error.InvalidState;
            return .{ .word = self.literal(index), .schema = self.literals[index].source.schema };
        }

        pub fn literal(self: *const Self, index: usize) Word {
            return self.literals[index].word;
        }

        pub fn checkedBits(_: *Self, _: p.Schema, value: Native) Error![8]u8 {
            return ops.bitsOf(value.word);
        }

        pub fn bits(_: *const Self, value: Native) [8]u8 {
            return ops.bitsOf(value.word);
        }

        pub fn word(_: *const Self, schema: p.Id, scalar: [8]u8) Native {
            return .{ .word = ops.index(scalar), .schema = schema };
        }

        pub const Aggregate = struct {
            value: Native,
            slots: []Word,

            pub fn cancel(self: Aggregate, r: *Self) void {
                if (self.slots.len == 0) return;
                const sequence = r.catalog.kind(self.value.schema) == .sequence;
                r.heap.release(self.value.word, self.slots.len + 1 + @intFromBool(sequence));
            }

            pub fn finish(self: Aggregate, r: *Self, parts: []const Native) error{}!Native {
                for (self.slots, parts[0..self.slots.len]) |*slot, part| slot.* = r.adopt(part);
                return self.value;
            }
        };

        pub fn prepareAggregate(
            self: *Self,
            schema: p.Id,
            tag: p.Id,
            count: usize,
        ) Error!Aggregate {
            const layout = self.catalog.layouts[@intCast(schema)];
            var slots: []Word = &.{};
            const result: Word = switch (layout.kind) {
                .empty => empty,
                .tag => tag_only: {
                    if (tag >= layout.children.len) return error.InvalidState;
                    break :tag_only tagged(tag);
                },
                .product => product: {
                    if (count != layout.children.len) return error.InvalidState;
                    const cell = try self.heap.product(count);
                    slots = fields(cell)[0..count];
                    break :product cell;
                },
                .sum => sum: {
                    if (tag >= layout.children.len or count != 1) return error.InvalidState;
                    const cell = try self.heap.sum(@intCast(tag), 0);
                    slots = fields(cell)[0..count];
                    break :sum cell;
                },
                .sequence => if (count == 0) 0 else sequence: {
                    const cell = try self.heap.sequence(count, count);
                    slots = elements(cell)[0..count];
                    break :sequence cell;
                },
                .scalar, .blob => return error.InvalidState,
            };
            return .{ .value = .{ .word = result, .schema = schema }, .slots = slots };
        }

        pub fn aggregate(self: *Self, schema: p.Id, parts: Parts) Error!Native {
            const shell = try self.prepareAggregate(schema, parts.tag, parts.fields.len);
            return shell.finish(self, parts.fields);
        }

        pub fn product(self: *Self, parts: []const Native) Error!Word {
            const cell = try self.heap.product(parts.len);
            for (parts, 0..) |field, i| fields(cell)[i] = self.adopt(field);
            return cell;
        }

        pub fn sum(self: *Self, tag: u32, payload: Native) Error!Word {
            const cell = try self.heap.sum(tag, 0);
            fields(cell)[0] = self.adopt(payload);
            return cell;
        }

        pub fn project(self: *Self, value: Native, index: p.Id) Error!Native {
            const layout = self.catalog.layouts[@intCast(value.schema)];
            if (layout.kind != .product or index >= layout.children.len) return error.InvalidState;
            const child = layout.children[@intCast(index)];
            const result = member(value.word, @intCast(index), self.catalog.counted(child));
            return .{ .word = result, .schema = child };
        }

        pub fn variantTag(self: *Self, value: Native) Error!p.Id {
            return switch (self.catalog.kind(value.schema)) {
                .tag, .sum => |kind| discriminant(value.word, kind),
                else => error.InvalidState,
            };
        }

        pub fn variantPayload(self: *Self, value: Native, tag: p.Id) Error!Native {
            const layout = self.catalog.layouts[@intCast(value.schema)];
            if (tag >= layout.children.len) return error.InvalidState;
            const child = layout.children[@intCast(tag)];
            if (layout.kind != .tag and layout.kind != .sum) return error.InvalidState;
            const counted = self.catalog.counted(child);
            return .{ .word = carried(value.word, layout.kind, counted), .schema = child };
        }

        pub fn collection(self: *Self, value: Native) Error!Items {
            const layout = self.catalog.layouts[@intCast(value.schema)];
            if (layout.kind != .sequence) return error.InvalidState;
            return .{
                .schema = value.schema,
                .element = layout.element,
                .word = if (value.owned and length(value.word) == 0) 0 else value.word,
                .count = length(value.word),
                .owned = value.owned,
            };
        }

        pub fn finishCollection(self: *Self, value: Native, items: Items) void {
            if (items.word != value.word) self.release(value);
        }

        pub fn find(_: *Self, items: Items, at: u64) Error!?Native {
            if (at >= items.count) return null;
            return .{
                .word = borrowedElement(items.word, at),
                .schema = items.element,
                .owned = false,
            };
        }

        pub fn get(self: *Self, items: Items, at: u64) Error!Native {
            return try self.find(items, at) orelse error.InvalidState;
        }

        fn retained(schema: p.Id, items: Items) Native {
            if (!items.owned) dup(items.word);
            return .{ .word = items.word, .schema = schema };
        }

        fn duplicate(self: *Self, items: Items, to: [*]Word, from: usize, count: usize) void {
            if (repeated(items.word)) {
                @memset(to[0..count], storage(items.word)[0]);
            } else {
                const source = elements(items.word)[from..][0..count];
                @memcpy(to[0..count], source);
                if (self.catalog.counted(items.element)) for (source) |element| dup(element);
            }
            self.heap.statistics.copied += 1;
            self.heap.statistics.copied_words += count;
        }

        fn consume(self: *Self, items: Items) void {
            if (items.owned) self.heap.drop(self.catalog, items.schema, items.word);
        }

        fn reserve(self: *Self, items: Items, extra: usize) Error!Word {
            const count: usize = @intCast(items.count);
            const needed = try Heap.addExtent(count, extra);
            if (items.owned and unique(items.word)) {
                const cell = sequenceHeader(items.word);
                self.heap.statistics.in_place += 1;
                if (needed <= cell.capacity - cell.offset) return items.word;
                if (needed <= cell.capacity) {
                    const base = storage(items.word);
                    std.mem.copyForwards(Word, base[0..count], base[cell.offset..][0..count]);
                    cell.offset = 0;
                    return items.word;
                }
                const grown = try self.heap.sequence(count, growth(needed));
                @memcpy(storage(grown)[0..count], elements(items.word)[0..count]);
                self.heap.release(items.word, 2 + @as(usize, cell.capacity));
                return grown;
            }
            const copy = try self.heap.sequence(count, growth(needed));
            if (count != 0) self.duplicate(items, storage(copy), 0, count);
            self.consume(items);
            return copy;
        }

        pub fn appended(self: *Self, schema: p.Id, items: Items, item: Native) Error!Native {
            const cell = try self.reserve(items, 1);
            const head = sequenceHeader(cell);
            elements(cell)[head.len] = self.adopt(item);
            head.len += 1;
            return .{ .word = cell, .schema = schema };
        }

        pub fn concatenated(self: *Self, schema: p.Id, items: Items, other: Items) Error!Native {
            if (other.count == 0) return retained(schema, items);
            const extra: usize = @intCast(other.count);
            const cell = try self.reserve(items, extra);
            const head = sequenceHeader(cell);
            self.duplicate(other, elements(cell) + head.len, 0, extra);
            head.len += @intCast(extra);
            return .{ .word = cell, .schema = schema };
        }

        pub fn replaceUnique(
            self: *Self,
            sequence: Word,
            owned: bool,
            index: usize,
            item: Native,
            element: p.Id,
            counted: bool,
        ) ?Word {
            if (!owned or !unique(sequence)) return null;
            const slot = &elements(sequence)[index];
            const old = slot.*;
            if (counted and !item.owned) dup(item.word);
            slot.* = item.word;
            self.heap.statistics.in_place += 1;
            if (counted) self.heap.dropCounted(self.catalog, element, old);
            return sequence;
        }

        pub fn replaced(
            self: *Self,
            schema: p.Id,
            items: Items,
            at: u64,
            item: Native,
        ) Error!Native {
            const index: usize = @intCast(at);
            if (self.replaceUnique(
                items.word,
                items.owned,
                index,
                item,
                items.element,
                self.catalog.counted(items.element),
            )) |sequence| return .{ .word = sequence, .schema = schema };
            const count: usize = @intCast(items.count);
            const copy = try self.heap.sequence(count, count);
            self.duplicate(items, elements(copy), 0, index);
            self.duplicate(items, elements(copy) + index + 1, index + 1, count - index - 1);
            elements(copy)[index] = self.adopt(item);
            self.consume(items);
            return .{ .word = copy, .schema = schema };
        }

        pub fn taken(self: *Self, schema: p.Id, items: Items, count: u64) Error!Native {
            return self.slice(schema, items, 0, @intCast(count), null);
        }

        pub fn dropped(self: *Self, schema: p.Id, items: Items, start: u64) Error!Native {
            if (start != 0 and start >= items.count) {
                self.consume(items);
                return .{ .schema = schema, .word = 0 };
            }
            return self.slice(schema, items, @intCast(start), @intCast(items.count - start), null);
        }

        pub fn popParts(self: *Self, schema: p.Id, items: Items, comptime last: bool) Error!struct {
            item: ?Native,
            rest: Native,
        } {
            if (!last and items.owned and unique(items.word)) {
                const sequence = items.word;
                const item = elements(sequence)[0];
                const cell = sequenceHeader(sequence);
                std.debug.assert(cell.len != 0);
                const singleton = cell.len == 1;
                if (singleton) {
                    self.heap.release(sequence, 2 + @as(usize, cell.capacity));
                } else self.shortenSequence(sequence, 1, cell.len - 1);
                return .{
                    .item = .{ .word = item, .schema = items.element },
                    .rest = .{ .word = if (singleton) 0 else sequence, .schema = schema },
                };
            }
            const present = items.count != 0;
            std.debug.assert(present or last);
            const count: usize = @intCast(items.count - @intFromBool(present));
            const item = if (present) try self.get(items, if (last) count else 0) else null;
            const rest = try self.slice(schema, items, @intFromBool(!last), count, item);
            return .{
                .item = if (item) |v| .{ .schema = v.schema, .word = v.word } else null,
                .rest = rest,
            };
        }

        fn shortenSequence(self: *Self, sequence: Word, start: usize, kept: usize) void {
            const cell = sequenceHeader(sequence);
            cell.offset += @intCast(start);
            cell.len = @intCast(kept);
            self.heap.statistics.in_place += 1;
        }

        fn slice(
            self: *Self,
            schema: p.Id,
            items: Items,
            start: usize,
            kept: usize,
            extracted: ?Native,
        ) Error!Native {
            const full = start == 0 and kept == items.count;
            const shorten = !full and (start == 0 or kept != 0) and
                items.owned and unique(items.word);
            const copy = if (full or shorten or kept == 0)
                0
            else
                try self.heap.sequence(kept, kept);
            if (extracted) |item| _ = self.adopt(item);
            if (full) return retained(schema, items);
            if (shorten) {
                const cell = sequenceHeader(items.word);
                const removed = if (start == 0)
                    elements(items.word)[kept..cell.len]
                else
                    elements(items.word)[0..start];
                self.shortenSequence(items.word, start, kept);
                for (removed) |element| self.heap.drop(self.catalog, items.element, element);
                return .{ .word = items.word, .schema = schema };
            }
            if (copy != 0) self.duplicate(items, elements(copy), start, kept);
            self.consume(items);
            return .{ .word = copy, .schema = schema };
        }

        pub fn blobBytes(_: *Self, value: Native) Error![]const u8 {
            return bytes(value.word);
        }

        pub fn blob(self: *Self, schema: p.Id, parts: []const []const u8) Error!Native {
            return .{ .word = try self.heap.filled(parts), .schema = schema };
        }

        pub const ByteView = struct { bytes: []const u8, cell: Word = 0 };

        pub fn byteView(self: *Self, value: Native) Error!ByteView {
            if (self.catalog.kind(value.schema) == .blob) return .{ .bytes = bytes(value.word) };
            if (self.catalog.kind(value.schema) != .sequence) return error.InvalidState;
            const count = length(value.word);
            if (count == 0) return .{ .bytes = &.{} };
            const cell = try self.heap.blob(count);
            errdefer self.heap.release(cell, blobWords(count));
            const out = octets(cell)[0..count];
            const source = if (repeated(value.word)) storage(value.word) else elements(value.word);
            for (out, 0..) |*byte, index| {
                const element = source[if (repeated(value.word)) 0 else index];
                byte.* = std.math.cast(u8, element) orelse return error.InvalidState;
            }
            return .{ .bytes = out, .cell = cell };
        }

        pub fn endByteView(self: *Self, view: ByteView) void {
            if (view.cell != 0) self.heap.release(view.cell, blobWords(view.bytes.len));
        }

        pub fn byteValue(self: *Self, schema: p.Id, window: []const u8) Error!Native {
            if (self.catalog.kind(schema) == .blob) return self.blob(schema, &.{window});
            if (self.catalog.kind(schema) != .sequence) return error.InvalidState;
            if (window.len == 0) return .{ .word = 0, .schema = schema };
            const cell = try self.heap.sequence(window.len, window.len);
            for (window, elements(cell)[0..window.len]) |byte, *element| element.* = byte;
            return .{ .word = cell, .schema = schema };
        }
    };
}
