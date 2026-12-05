const std = @import("std");
const data = @import("horos_data");
const core = @import("../semantic/session.zig");
const workloads = @import("../semantic_workloads.zig");
const generate = @import("generate.zig");
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const verify = @import("verify.zig");
const a = std.testing.allocator;

test "sequence read classes require the represented option and natural widths" {
    const schemas = [_]data.program.Schema{
        .unit,
        .u64,
        .{ .seq = 0 },
        .{ .sum = &.{ 0, 0 } },
        .{ .seq = 1 },
        .{ .sum = &.{ 0, 1 } },
        .{ .sum = &.{ 1, 1 } },
        .u32,
        .{ .vector = .{ .element = 1, .maximum = 17 } },
        .{ .array = .{ .element = 1, .length = 1 << 32 } },
    };
    const minimum: [schemas.len]u64 = @splat(0);
    var catalog = try @import("repr.zig").Catalog.init(a, &schemas, &minimum);
    defer catalog.deinit(a);
    const Row = struct { source: u32, index: ?u32, result: u32, class: kci.Class };
    for ([_]Row{
        .{ .source = 2, .index = 1, .result = 3, .class = .generic },
        .{ .source = 4, .index = 1, .result = 5, .class = .plain },
        .{ .source = 4, .index = 1, .result = 6, .class = .generic },
        .{ .source = 4, .index = 7, .result = 5, .class = .generic },
        .{ .source = 4, .index = null, .result = 7, .class = .generic },
        .{ .source = 8, .index = null, .result = 7, .class = .plain },
        .{ .source = 9, .index = null, .result = 7, .class = .generic },
    }) |row| {
        const inputs = [_]kci.Operand{
            .{ .slot = 0, .schema = row.source, .owned = false, .dup = true },
            .{ .slot = 1, .schema = row.index orelse 0, .owned = false, .dup = false },
        };
        const indexed = row.index != null;
        const site: kci.Site = .{
            .instructions = &.{.{
                .opcode = if (indexed) .sequence_get else .sequence_length,
                .operands = if (indexed) &.{ 0, 1 } else &.{0},
                .destination = 2,
            }},
            .live = &.{ 0, 0 },
            .pool = &.{ .allocator = a, .limit = 3 },
        };
        const code = kci.fromOpcode(site.instructions[0].opcode).?;
        const operands = inputs[0..site.instructions[0].operands.len];
        const class = kci.classify(&catalog, 0, code, operands, row.result, site);
        try std.testing.expectEqual(row.class, class);
    }
}

pub fn packaged(images: *[5]*const data.program_image.Admitted) !core.Prepared {
    const image = try workloads.image(a, .scalar);
    defer a.free(image);
    var prepared = try core.Prepared.init(a, image);
    errdefer prepared.deinit();
    const selected = (try @import("../semantic/trusted.zig").view(&prepared.runtime)).core;
    images[0] = selected.program;
    for (selected.helpers, images[1..]) |helper, *slot| slot.* = helper;
    return prepared;
}

test "validation accepts the five packaged images and 256 generated programs" {
    var images: [5]*const data.program_image.Admitted = undefined;
    var prepared = try packaged(&images);
    defer prepared.deinit();
    for (images) |admitted| {
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        var diagnostic: verify.Diagnostic = .{};
        const report = verify.validate(a, .of(compiled), &diagnostic) catch |err| {
            std.debug.print("rejected {any}\n", .{diagnostic});
            return err;
        };
        try std.testing.expect(report.blocks != 0);
    }
    for (0..256) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(a, prng.random(), .{});
        defer case.deinit(a);
        const admitted = try data.program_image.Admitted.decode(a, case.image);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        var diagnostic: verify.Diagnostic = .{};
        _ = verify.validate(a, .of(compiled), &diagnostic) catch |err| {
            std.debug.print("seed {d} rejected {any}\n", .{ seed, diagnostic });
            return err;
        };
    }
}

const mutate = @import("mutate.zig");

pub const mutations_min = 10_000;

const classes = std.meta.tags(mutate.Class).len;

const Counts = struct { applied: u32 = 0, rejected: u32 = 0 };

const Fields = struct {
    counts: std.StringHashMapUnmanaged(Counts) = .empty,
    directed: Counts = .{},

    fn note(self: *Fields, name: []const u8, refused: bool) !void {
        const row = try self.counts.getOrPut(a, name);
        if (!row.found_existing) row.value_ptr.* = .{};
        row.value_ptr.applied += 1;
        row.value_ptr.rejected += @intFromBool(refused);
    }

    fn changed(
        self: *Fields,
        comptime prefix: []const u8,
        old: anytype,
        new: @TypeOf(old),
        refused: bool,
    ) !void {
        inline for (@typeInfo(@TypeOf(old)).@"struct".field_names) |name| {
            const field = "random." ++ prefix ++ "." ++ name;
            const x = @field(old, name);
            const y = @field(new, name);
            if (@TypeOf(x) == kci.Range) {
                if (x.start != y.start) try self.note(field ++ ".start", refused);
                if (x.len != y.len) try self.note(field ++ ".len", refused);
            } else if (x != y) try self.note(field, refused);
        }
    }

    fn mutation(self: *Fields, m: *mutate.Mutable, undo: mutate.Undo, refused: bool) !void {
        inline for (.{ "op", "block", "function", "edge", "move" }) |name| {
            if (@field(undo, name)) |s| {
                const row = @field(m, name ++ "s")[s.index];
                try self.changed(name, s.value, row, refused);
            }
        }
        if (undo.drop) |s| try self.changed("drop", s.value, m.drops.items[s.index], refused);
        if (undo.move) |s| if (s.value.source == kci.returned and
            m.moves[s.index].source != s.value.source)
            try self.note("sample.returned_move_source", refused);
        if (undo.block) |s| if (!s.value.guard and m.blocks[s.index].guard)
            try self.note("sample.extra_block_guard", refused);
        for (undo.operands) |maybe| if (maybe) |s| {
            const row = m.operands[s.index];
            try self.changed("operand", s.value, row, refused);
            if (s.value.owned != row.owned) if (undo.site) |op| switch (op.code) {
                inline .call, .tail_call => |code| {
                    try self.note("sample.owned." ++ @tagName(code), refused);
                },
                else => {},
            };
            if (s.value.owned and !row.owned and !m.compiled.catalog.counted(row.schema)) {
                if (undo.site) |op| if (!kci.terminates(op.code))
                    try self.note("sample.uncounted_owned", refused);
            }
        };
        if (undo.index) |s| if (s.value != m.indices.items[s.index])
            try self.note("random.index.value", refused);
        if (undo.drops_len != m.drops.items.len) try self.note("random.image.drops.len", refused);
        if (undo.indices_len != m.indices.items.len) {
            try self.note("random.image.indices.len", refused);
        }
        if (undo.op) |s| {
            const op = m.ops[s.index];
            if (s.value.dead != op.dead and !m.compiled.catalog.counted(op.schema))
                try self.note("sample.uncounted_dead", refused);
            if (s.value.refund != op.refund and kci.terminates(op.code))
                try self.note("sample.terminator_refund", refused);
            if (s.value.slot != op.slot) switch (op.code) {
                inline .jump, .yield_value, .call, .tail_call => |code| {
                    try self.note("sample.slot." ++ @tagName(code), refused);
                },
                else => {},
            };
            if (m.drops.items.len > undo.drops_len and (op.code == .call or op.code == .perform)) {
                const added = m.drops.items[m.drops.items.len - 1];
                if (!m.compiled.catalog.counted(added.schema))
                    try self.note("sample.uncounted_spill_drop", refused);
            }
        }
        if (undo.edge) |s| if (undo.site) |op| {
            const edge = m.edges[s.index];
            if (s.value.consume != edge.consume) {
                if (op.code != .unpack_product and op.code != .switch_variant)
                    try self.note("sample.no_scrutinee", refused);
                if ((op.code == .unpack_product or op.code == .switch_variant) and
                    !m.compiled.catalog.counted(op.schema))
                    try self.note("sample.uncounted_scrutinee", refused);
            }
            if (s.value.returned_drop != edge.returned_drop) {
                if (op.code != .call and op.code != .perform)
                    try self.note("sample.other_returned_drop", refused);
                if ((op.code == .call or op.code == .perform) and
                    !m.compiled.catalog.counted(edge.returned_schema))
                    try self.note("sample.uncounted_returned_drop", refused);
            }
        };
    }
};

const Group = enum {
    image,
    block,
    unreachable_block,
    function,
    instruction,
    return_value,
    fail,
    jump,
    yield_value,
    branch,
    switch_variant,
    unpack_product,
    call,
    tail_call,
    perform,
    edge,
    move,
    operand,
    drop,
    input_drop,
    input,
    spill,
    case_index,
    unpack_destination,
    source,
    move_order,
    drop_order,
    input_drop_order,
    register_dup_order,
    returned_dup_order,
    call_owned_order,
};

const Probes = struct {
    fields: *Fields,
    sampled: ?*std.EnumSet(Group) = null,
    lane: usize = 0,
    lanes: usize = 1,
    ordinal: usize = 0,
    scratch: ?*std.heap.ArenaAllocator = null,
    subject: verify.Subject,
    image: *kci.Image,

    fn visit(self: *Probes, group: Group) bool {
        const seen = self.sampled orelse return true;
        if (seen.contains(group)) return false;
        seen.insert(group);
        return true;
    }

    pub fn check(self: *Probes, name: []const u8) !void {
        return self.checkReason(name, null);
    }

    pub fn checkReason(self: *Probes, name: []const u8, expected: ?verify.Reason) !void {
        const lane = self.ordinal % self.lanes;
        self.ordinal += 1;
        if (lane != self.lane) return;
        var diagnostic: verify.Diagnostic = .{};
        self.fields.directed.applied += 1;
        const allocator = if (self.scratch) |scratch| scratch.allocator() else a;
        defer if (self.scratch) |scratch| {
            _ = scratch.reset(.retain_capacity);
        };
        if (verify.validate(allocator, self.subject, &diagnostic)) |_| {
            std.debug.print("accepted KCI field {s}\n", .{name});
            try self.fields.note(name, false);
        } else |err| switch (err) {
            error.InvalidTranslation => {
                if (expected) |reason| try std.testing.expectEqual(reason, diagnostic.reason);
                self.fields.directed.rejected += 1;
                try self.fields.note(name, true);
            },
            else => return err,
        }
    }

    fn leaf(self: *Probes, comptime name: []const u8, value: anytype) !void {
        const original = value.*;
        defer value.* = original;
        value.* = switch (@typeInfo(@TypeOf(original))) {
            .bool => !original,
            .int => original ^ 1,
            .@"enum" => std.meta.tags(@TypeOf(original))[
                (@as(usize, @backingInt(original)) + 1) % std.meta.tags(@TypeOf(original)).len
            ],
            else => @compileError(name),
        };
        try self.check(name);
    }

    fn record(self: *Probes, comptime group: Group, row: anytype) !void {
        if (!self.visit(group)) return;
        inline for (@typeInfo(@TypeOf(row.*)).@"struct".field_names) |name| {
            const field = @tagName(group) ++ "." ++ name;
            const ptr = &@field(row, name);
            if (@TypeOf(ptr.*) == kci.Range) {
                try self.leaf(field ++ ".start", &ptr.start);
                try self.leaf(field ++ ".len", &ptr.len);
            } else try self.leaf(field, ptr);
        }
    }

    fn tables(self: *Probes) !void {
        const header = self.visit(.image);
        inline for (@typeInfo(kci.Image).@"struct".field_names) |name| {
            const field = &@field(self.image, name);
            if (@typeInfo(@TypeOf(field.*)) == .pointer) {
                try self.extent("extent." ++ name, field);
            } else if (header) try self.leaf("image." ++ name, field);
        }
    }

    fn extent(self: *Probes, comptime name: []const u8, field: anytype) !void {
        if (self.sampled != null and self.fields.counts.contains(name)) return;
        const original = field.*;
        const T = @TypeOf(original[0]);
        const extended = try a.alloc(T, original.len + 1);
        defer a.free(extended);
        @memcpy(extended[0..original.len], original);
        extended[original.len] = if (original.len != 0)
            original[0]
        else if (T == *const data.activation.Instruction)
            &substitute_source
        else
            std.mem.zeroes(T);
        field.* = extended;
        defer field.* = original;
        try self.check(name);
    }

    fn index(self: *Probes, comptime group: Group, range: kci.Range, indices: []u32) !void {
        for (indices[range.start..][0..range.len]) |*value| {
            if (!self.visit(group)) return;
            try self.leaf(@tagName(group) ++ ".value", value);
        }
    }

    fn swap(self: *Probes, comptime group: Group, slice: anytype) !void {
        for (slice, 0..) |*left, i| {
            for (slice[i + 1 ..]) |*right| {
                if (std.meta.eql(left.*, right.*)) continue;
                if (!self.visit(group)) return;
                std.mem.swap(@TypeOf(left.*), left, right);
                defer std.mem.swap(@TypeOf(left.*), left, right);
                try self.check(@tagName(group));
            }
        }
    }

    fn ownership(
        self: *Probes,
        comptime group: Group,
        rows: anytype,
        comptime source: []const u8,
        comptime flag: []const u8,
    ) !void {
        for (rows, 0..) |*first_row, i| {
            const value = @field(first_row, source);
            if (group == .returned_dup_order and value != kci.returned) continue;
            if (group == .register_dup_order and value == kci.returned) continue;
            for (rows[i + 1 ..]) |*next_row| {
                const x = &@field(first_row, flag);
                const y = &@field(next_row, flag);
                if (@field(next_row, source) != value or x.* == y.*) continue;
                if (!self.visit(group)) return;
                std.mem.swap(bool, x, y);
                defer std.mem.swap(bool, x, y);
                try self.check(@tagName(group));
            }
        }
    }

    const substitute_source: data.activation.Instruction = .{ .destination = 0, .opcode = .move };

    fn sources(self: *Probes) !void {
        const original = self.image.sources;
        const rows = try a.dupe(@TypeOf(original[0]), original);
        defer a.free(rows);
        self.image.sources = rows;
        defer self.image.sources = original;
        for (rows, original) |*row, expected| {
            if (!self.visit(.source)) return;
            row.* = &substitute_source;
            defer row.* = expected;
            try self.check("source.instruction");
        }
    }

    fn run(self: *Probes, m: *mutate.Mutable) !void {
        try self.tables();
        try self.sources();
        for (m.functions) |*func| {
            try self.record(.function, func);
            try self.index(.input, func.inputs, m.indices.items);
            const inputs = m.drops.items[func.input_drops.start..][0..func.input_drops.len];
            try self.swap(.input_drop_order, inputs);
            for (inputs) |*input| try self.record(.input_drop, input);
        }
        for (m.blocks, m.compiled.facts.live) |*b, rows| {
            if (rows.len == 0) {
                try self.record(.unreachable_block, b);
            } else try self.record(.block, b);
        }
        for (m.ops) |*op| {
            if (kci.terminates(op.code)) switch (op.code) {
                inline .return_value,
                .fail,
                .jump,
                .yield_value,
                .branch,
                .switch_variant,
                .unpack_product,
                .call,
                .tail_call,
                .perform,
                => |code| try self.record(@field(Group, @tagName(code)), op),
                else => unreachable,
            } else try self.record(.instruction, op);
            switch (op.code) {
                .switch_variant => try self.index(.case_index, op.list, m.indices.items),
                .unpack_product => try self.index(.unpack_destination, op.list, m.indices.items),
                .perform, .call => if (self.visit(.spill)) try self.leaf("spill.value", &op.spill),
                else => {},
            }
            if (op.code == .call or op.code == .tail_call) {
                const args = m.operands[op.operands.start..][0..op.operands.len];
                try self.ownership(.call_owned_order, args, "slot", "owned");
            }
            try self.swap(.drop_order, m.drops.items[op.drops.start..][0..op.drops.len]);
        }
        for (m.edges) |*edge| {
            try self.record(.edge, edge);
            const moves = m.moves[edge.moves.start..][0..edge.moves.len];
            try self.swap(.move_order, moves);
            try self.ownership(.register_dup_order, moves, "source", "dup");
            try self.ownership(.returned_dup_order, moves, "source", "dup");
            try self.swap(.drop_order, m.drops.items[edge.drops.start..][0..edge.drops.len]);
        }
        for (m.moves) |*move| try self.record(.move, move);
        for (m.drops.items) |*drop| try self.record(.drop, drop);
        for (m.operands) |*operand| try self.record(.operand, operand);
    }
};

const Tally = struct {
    fields: Fields = .{},
    seen: std.EnumSet(Group) = .empty,
    applied: [classes]u32 = @splat(0),
    rejected: [classes]u32 = @splat(0),

    fn total(self: *const Tally) u32 {
        var sum: u32 = 0;
        for (self.applied) |count| sum += count;
        return sum;
    }
};

fn corpus(compiled: *const lower.Compiled, seed: u64, per_class: u32, tally: *Tally) !void {
    var mutable = try mutate.Mutable.init(a, compiled);
    defer mutable.deinit();
    var candidate = mutable.image();
    var bound: verify.Subject = .of(compiled);
    bound.image = &candidate;
    var probes: Probes = .{
        .fields = &tally.fields,
        .sampled = &tally.seen,
        .subject = bound,
        .image = &candidate,
    };
    try probes.run(&mutable);
    try @import("canonical_tests.zig").probe(&probes, &mutable);
    var prng = std.Random.DefaultPrng.init(seed);
    for (std.meta.tags(mutate.Class)) |class| {
        for (0..per_class) |_| {
            const undo = try mutate.apply(&mutable, class, prng.random()) orelse continue;
            defer undo.revert(&mutable);
            tally.applied[@backingInt(class)] += 1;
            var image = mutable.image();
            var subject: verify.Subject = .of(compiled);
            subject.image = &image;
            var diagnostic: verify.Diagnostic = .{};
            if (verify.validate(a, subject, &diagnostic)) |_| {
                try tally.fields.mutation(&mutable, undo, false);
                std.debug.print("accepted {s} seed {d}\n", .{ @tagName(class), seed });
            } else |err| switch (err) {
                error.InvalidTranslation => {
                    const reason = diagnostic.reason;
                    switch (class) {
                        .wrong_class,
                        .forged_plain_pair,
                        .forged_counted_pair,
                        .forged_update_class,
                        => try std.testing.expectEqual(.class, reason),
                        .wrong_immediate => try std.testing.expectEqual(.immediate, reason),
                        .wrong_handler => try std.testing.expectEqual(.handler, reason),
                        else => {},
                    }
                    tally.rejected[@backingInt(class)] += 1;
                    try tally.fields.mutation(&mutable, undo, true);
                },
                else => return err,
            }
        }
    }
    var image = mutable.image();
    var subject: verify.Subject = .of(compiled);
    subject.image = &image;
    var diagnostic: verify.Diagnostic = .{};
    _ = try verify.validate(a, subject, &diagnostic);
}

fn aliased(tally: *Tally) !void {
    const slots = [_]data.program.Id{ 1, 1, 1, 1, 1, 1, 2 };
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .bytes, .boolean },
        .constants = &.{},
        .effects = &.{},
        .functions = &.{
            .{ .entry = 0, .inputs = &.{ 0, 6 }, .result = 1, .layout = .{ .slots = &slots } },
            .{
                .entry = 3,
                .inputs = &.{ 0, 1, 2, 6 },
                .result = 1,
                .layout = .{ .slots = &slots },
            },
        },
        .blocks = &.{
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .jump = .{
                .block = 1,
                .assignments = &.{
                    .{ .destination = 1, .source = .{ .slot = 0 } },
                    .{ .destination = 2, .source = .{ .slot = 0 } },
                },
            } } },
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .call = .{
                .function = 1,
                .arguments = &.{ 1, 1, 2, 6 },
                .next = .{ .block = 2, .assignments = &.{
                    .{ .destination = 3, .source = .returned },
                    .{ .destination = 4, .source = .returned },
                } },
            } } },
            .{ .function = 0, .instructions = &.{.{
                .opcode = .select,
                .destination = 5,
                .operands = &.{ 6, 3, 4 },
            }}, .terminator = .{ .return_value = 5 } },
            .{ .function = 1, .instructions = &.{}, .terminator = .{ .branch = .{
                .condition = 6,
                .when_true = .{ .block = 5 },
                .when_false = .{ .block = 5 },
            } } },
            .{ .function = 0, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
            .{ .function = 1, .instructions = &.{}, .terminator = .{ .return_value = 0 } },
        },
    };
    const bytes = try data.program_image.encodeAlloc(a, data.program_image.Image.unhinted(program));
    defer a.free(bytes);
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    try corpus(compiled, 0, 0, tally);
}

const forwarding_programs = 512;
const pinned_forward_seed = 0;
const forwarding: generate.Settings = .{ .compound_chance = 4, .forward_chance = 2 };

fn rejected(
    compiled: *const lower.Compiled,
    mutable: *const mutate.Mutable,
    reason: verify.Reason,
) !bool {
    var image = mutable.image();
    var subject: verify.Subject = .of(compiled);
    subject.image = &image;
    var diagnostic: verify.Diagnostic = .{};
    if (verify.validate(a, subject, &diagnostic)) |_| return false else |err| switch (err) {
        error.InvalidTranslation => return diagnostic.reason == reason,
        else => return err,
    }
}

test "validation rejects a forged integer conversion class and its matching handler" {
    const cases = @import("typing_cases.zig");
    const typing: cases.Typing = .{
        .opcode = .integer_convert,
        .operands = .{ cases.u64_schema, 0, 0, 0 },
        .result = cases.u64_schema,
        .arity = 1,
        .immediate = 0,
        .failures = &.{},
    };
    var built: cases.Image = .{};
    const image = try built.encode(a, &typing);
    defer a.free(image);
    const admitted = try data.program_image.Admitted.decode(a, image);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var mutable = try mutate.Mutable.init(a, compiled);
    defer mutable.deinit();
    const op = &mutable.ops[compiled.image.blocks[0].ip];
    try std.testing.expectEqual(.integer_convert, op.code);
    try std.testing.expectEqual(.generic, op.class);
    op.class = .u64_to_u8;
    op.handler = kci.handler(op.code, op.class);
    try std.testing.expect(op.handler != .integer_convert);
    try std.testing.expect(try rejected(compiled, &mutable, .class));
}

fn forwarded(seed: u64, tally: *Tally) !void {
    var prng = std.Random.DefaultPrng.init(seed);
    var case = try generate.case(a, prng.random(), forwarding);
    defer case.deinit(a);
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var mutable = try mutate.Mutable.init(a, compiled);
    defer mutable.deinit();
    const class = @backingInt(mutate.Class.consumed_read);
    for (0..mutable.forwards.len) |index| {
        const undo = mutate.consumedReadAt(&mutable, index);
        defer undo.revert(&mutable);
        tally.applied[class] += 1;
        const refused = try rejected(compiled, &mutable, .released);
        try tally.fields.mutation(&mutable, undo, refused);
        if (refused) {
            tally.rejected[class] += 1;
        } else std.debug.print("accepted consumed read seed {d} at {d}\n", .{ seed, index });
    }
}

fn crossed(tally: *Tally) !void {
    const bytes = try @import("../semantic/control_image_fixture.zig").imageBytes();
    defer a.free(bytes);
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var mutable = try mutate.Mutable.init(a, compiled);
    defer mutable.deinit();
    const entry = mutable.functions[compiled.image.entry].entry;
    const jump = mutable.ops[mutable.blocks[entry].terminator()];
    try std.testing.expectEqual(.jump, jump.code);
    const edge = &mutable.edges[jump.target];
    try std.testing.expect(!edge.straight);
    edge.straight = true;
    const class = @backingInt(mutate.Class.wrong_class);
    tally.applied[class] += 1;
    const refused = try rejected(compiled, &mutable, .class);
    if (refused) tally.rejected[class] += 1;
    try tally.fields.note("random.edge.straight", refused);
}

test "applied and rejected mutation counts match in each seeded class" {
    var images: [5]*const data.program_image.Admitted = undefined;
    var prepared = try packaged(&images);
    defer prepared.deinit();
    var tally: Tally = .{};
    defer tally.fields.counts.deinit(a);
    for (images, 0..) |admitted, index| {
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        try corpus(compiled, index, if (index == 0) 600 else 150, &tally);
    }
    for (0..96) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        var case = try generate.case(a, prng.random(), .{});
        defer case.deinit(a);
        const admitted = try data.program_image.Admitted.decode(a, case.image);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        try corpus(compiled, 1000 + seed, 8, &tally);
    }
    for (0..forwarding_programs) |seed| try forwarded(seed, &tally);
    try crossed(&tally);
    try aliased(&tally);
    std.debug.print("KCI applied {any} rejected {any}\n", .{ tally.applied, tally.rejected });
    try checkCoverage(&tally);
    try std.testing.expect(tally.total() >= mutations_min);
    try std.testing.expectEqualSlices(u32, &tally.applied, &tally.rejected);
    for (tally.applied) |count| try std.testing.expect(count >= mutations_min / 10);
}

test "every record field and table extent in the W6 guest KCI rejects a directed mutation" {
    if (!@import("compiled_coverage").exhaustive) return error.SkipZigTest;
    const bytes = @import("w6.zig").image;
    const admitted = try data.program_image.Admitted.decode(a, bytes);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var jobs: [4]MutationJob = undefined;
    for (&jobs, 0..) |*job, lane|
        job.* = .{ .compiled = compiled, .lane = lane, .lanes = jobs.len };
    {
        var threads: [jobs.len - 1]std.Thread = undefined;
        var started: usize = 0;
        defer for (threads[0..started]) |thread| thread.join();
        for (jobs[1..], &threads) |*job, *thread| {
            thread.* = try std.Thread.spawn(.{}, MutationJob.run, .{job});
            started += 1;
        }
        jobs[0].run();
    }
    var total: Counts = .{};
    var expected = imageFieldCount(&compiled.image);
    for (jobs) |job| {
        const counts = try job.result;
        expected += job.pairs;
        total.applied += counts.applied;
        total.rejected += counts.rejected;
    }
    std.debug.print("W6 KCI directed {d}/{d}\n", .{ total.rejected, total.applied });
    try std.testing.expectEqual(expected, total.applied);
    try std.testing.expectEqual(total.applied, total.rejected);
}

const MutationJob = struct {
    compiled: *const lower.Compiled,
    lane: usize,
    lanes: usize,
    pairs: usize = 0,
    result: anyerror!Counts = error.MissingMutationResult,

    fn run(self: *MutationJob) void {
        self.result = self.sweep();
    }

    fn sweep(self: *MutationJob) !Counts {
        var mutable = try mutate.Mutable.init(a, self.compiled);
        defer mutable.deinit();
        var image = mutable.image();
        var subject: verify.Subject = .of(self.compiled);
        subject.image = &image;
        var fields: Fields = .{};
        defer fields.counts.deinit(a);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var probes: Probes = .{
            .fields = &fields,
            .subject = subject,
            .image = &image,
            .lane = self.lane,
            .lanes = self.lanes,
            .scratch = &scratch,
        };
        try probes.run(&mutable);
        inline for (.{
            "move_order",         "drop_order",         "input_drop_order",
            "register_dup_order", "returned_dup_order", "call_owned_order",
        }) |pair| {
            if (fields.counts.get(pair)) |counts| self.pairs += counts.applied;
        }
        var diagnostic: verify.Diagnostic = .{};
        _ = try verify.validate(a, subject, &diagnostic);
        return fields.directed;
    }
};

fn imageFieldCount(image: *const kci.Image) usize {
    var total = fieldCount(kci.Image);
    inline for (@typeInfo(kci.Image).@"struct".field_names) |name| {
        const F = @FieldType(kci.Image, name);
        if (@typeInfo(F) == .pointer) {
            const rows = @field(image, name);
            total += rows.len * fieldCount(@typeInfo(F).pointer.child);
        }
    }
    for (image.functions) |function|
        total += function.input_drops.len * fieldCount(kci.Drop);
    for (image.ops) |op| total += @intFromBool(op.code == .call or op.code == .perform);
    return total;
}

fn fieldCount(comptime T: type) usize {
    if (@typeInfo(T) != .@"struct") return 1;
    var total: usize = 0;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        total += 1 + @as(usize, @intFromBool(@FieldType(T, name) == kci.Range));
    }
    return total;
}

fn seeded(fields: *const Fields, name: []const u8) bool {
    if (fields.counts.contains(name)) return true;
    std.debug.print("missing KCI field {s}\n", .{name});
    return false;
}

fn recordCovered(fields: *const Fields, comptime group: Group) bool {
    const prefix = @tagName(group);
    const T = switch (group) {
        .image => kci.Image,
        .block, .unreachable_block => kci.Block,
        .function => kci.Function,
        .edge => kci.Edge,
        .move => kci.Move,
        .operand => kci.Operand,
        .drop, .input_drop => kci.Drop,
        .input, .spill, .case_index, .unpack_destination => {
            return seeded(fields, prefix ++ ".value");
        },
        .source => return seeded(fields, "source.instruction"),
        .move_order,
        .drop_order,
        .input_drop_order,
        .register_dup_order,
        .returned_dup_order,
        .call_owned_order,
        => {
            return seeded(fields, prefix);
        },
        else => kci.Op,
    };
    var covered = true;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const field = prefix ++ "." ++ name;
        const F = @FieldType(T, name);
        if (F == kci.Range) {
            covered = seeded(fields, field ++ ".start") and covered;
            covered = seeded(fields, field ++ ".len") and covered;
        } else if (@typeInfo(F) == .pointer) {
            covered = seeded(fields, "extent." ++ name) and covered;
        } else covered = seeded(fields, field) and covered;
    }
    return covered;
}

fn checkCoverage(tally: *Tally) !void {
    std.debug.print("KCI directed {d}/{d}\n", .{
        tally.fields.directed.rejected, tally.fields.directed.applied,
    });
    var complete = true;
    var entries = tally.fields.counts.iterator();
    while (entries.next()) |entry| {
        const counts = entry.value_ptr.*;
        std.debug.print("KCI field {s} {d}/{d}\n", .{
            entry.key_ptr.*, counts.rejected, counts.applied,
        });
        complete = complete and counts.applied == counts.rejected;
    }
    inline for (@typeInfo(Group).@"enum".field_names) |group|
        complete = recordCovered(&tally.fields, @field(Group, group)) and complete;
    for ([_][]const u8{
        "sample.returned_move_source",
        "sample.extra_block_guard",
        "sample.uncounted_owned",
        "sample.uncounted_dead",
        "sample.terminator_refund",
        "sample.slot.jump",
        "sample.slot.yield_value",
        "sample.slot.call",
        "sample.slot.tail_call",
        "sample.uncounted_spill_drop",
        "sample.no_scrutinee",
        "sample.uncounted_scrutinee",
        "sample.other_returned_drop",
        "sample.uncounted_returned_drop",
        "sample.owned.call",
        "sample.owned.tail_call",
    }) |name| complete = seeded(&tally.fields, name) and complete;
    inline for (@import("canonical_tests.zig").cases) |name|
        complete = seeded(&tally.fields, name) and complete;
    try std.testing.expect(complete);
}

test "consuming the forwarded scrutinee in the pinned fixture reports a released read" {
    var prng = std.Random.DefaultPrng.init(pinned_forward_seed);
    var case = try generate.case(a, prng.random(), forwarding);
    defer case.deinit(a);
    const admitted = try data.program_image.Admitted.decode(a, case.image);
    defer admitted.deinit();
    const compiled = try lower.compile(a, admitted, .{});
    defer compiled.deinit();
    var mutable = try mutate.Mutable.init(a, compiled);
    defer mutable.deinit();
    try std.testing.expect(mutable.forwards.len != 0);
    const forward = mutable.forwards[0];
    const before = mutable.edges[forward.edge];
    try std.testing.expect(!before.consume and !mutable.moves[forward.move].dup);
    const undo = mutate.consumedReadAt(&mutable, 0);
    defer undo.revert(&mutable);
    try std.testing.expect(try rejected(compiled, &mutable, .released));
}

test "straightness agrees for four registers and up to three nonduplicating moves" {
    const registers = 4;
    const sites = (registers + 1) * registers;
    var pool: data.analysis_sets.Pool = .{ .allocator = a, .limit = registers };
    defer pool.deinit();
    var marks: std.DynamicBitSetUnmanaged = try .initEmpty(a, registers);
    defer marks.deinit(a);
    var reads: std.DynamicBitSetUnmanaged = try .initEmpty(a, registers);
    defer reads.deinit(a);
    var moves: [3]kci.Move = undefined;
    for (0..moves.len + 1) |count| for (0..std.math.pow(usize, sites, count)) |code| {
        var rest = code;
        reads.unsetAll();
        for (moves[0..count]) |*move| {
            const source: u32 = @intCast(rest % (registers + 1));
            const destination: u32 = @intCast(rest / (registers + 1) % registers);
            move.* = .{ .destination = destination, .source = source, .dup = false };
            if (source == registers) move.source = kci.returned else reads.set(source);
            rest /= sites;
        }
        for (0..1 << registers) |dropped| {
            var root = data.analysis_sets.empty;
            for (0..registers) |slot| if (dropped >> @intCast(slot) & 1 != 0) {
                root = try pool.insert(root, slot);
            };
            const lowered = kci.straight(moves[0..count], &pool, root, &marks);
            const derived = verify.straight(moves[0..count], &pool, root, &reads);
            try std.testing.expectEqual(lowered, derived);
        }
    };
}

const Primitive = struct {
    code: kci.Code,
    opcode: data.program.Opcode,
    layout: []const data.program.Id,
    failures: []const data.program.InstructionFailure,
};

const primitive_schemas = [_]data.program.Schema{
    .unit,
    .u8,
    .u64,
    .bytes,
    .text,
    .{ .array = .{ .element = 1, .length = 4 } },
};

const primitive_constants = [_]data.program.Literal{
    .{ .schema = 1, .bytes = &.{0} },
    .{ .schema = 1, .bytes = &.{1} },
};

const primitives = [_]Primitive{
    .{ .code = .blob_span, .opcode = .blob_span, .layout = &.{ 3, 2, 2, 3, 2 }, .failures = &.{} },
    .{ .code = .blob_slice, .opcode = .blob_slice, .layout = &.{ 5, 2, 2, 4 }, .failures = &.{
        .{ .kind = .capacity_exceeded, .value = 0 },
        .{ .kind = .invalid_utf8, .value = 1 },
    } },
};

fn primitiveImage(primitive: Primitive) ![]u8 {
    const inputs = [_]data.program.Id{ 0, 1, 2, 3 };
    const arity = primitive.layout.len - 1;
    const instructions = [_]data.activation.Instruction{.{
        .destination = arity,
        .opcode = primitive.opcode,
        .operands = inputs[0..arity],
        .failures = primitive.failures,
    }};
    const result = primitive.layout[arity];
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = result, .failure = 1 },
        .schemas = &primitive_schemas,
        .constants = &primitive_constants,
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = inputs[0..arity],
            .layout = .{ .slots = primitive.layout },
            .result = result,
        }},
        .blocks = &.{.{
            .function = 0,
            .instructions = &instructions,
            .terminator = .{ .return_value = arity },
        }},
    };
    return data.program_image.encodeAlloc(a, data.program_image.Image.unhinted(program));
}

test "validation refuses misencoded blob_span and blob_slice re-typings" {
    for (primitives) |primitive| {
        const image = try primitiveImage(primitive);
        defer a.free(image);
        const admitted = try data.program_image.Admitted.decode(a, image);
        defer admitted.deinit();
        const compiled = try lower.compile(a, admitted, .{});
        defer compiled.deinit();
        var mutable = try mutate.Mutable.init(a, compiled);
        defer mutable.deinit();
        var image_view = mutable.image();
        var subject: verify.Subject = .of(compiled);
        subject.image = &image_view;
        var diagnostic: verify.Diagnostic = .{};
        _ = try verify.validate(a, subject, &diagnostic);
        const index = for (mutable.ops, 0..) |op, position| {
            if (op.code == primitive.code) break position;
        } else return error.TestUnexpectedResult;
        const original = mutable.ops[index];
        mutable.ops[index].code = if (primitive.code == .blob_span) .blob_slice else .blob_span;
        try std.testing.expect(try rejected(compiled, &mutable, .code));
        mutable.ops[index] = original;
        mutable.ops[index].refund += 1;
        try std.testing.expect(try rejected(compiled, &mutable, .refund));
        mutable.ops[index] = original;
        mutable.ops[index].class = .u64;
        try std.testing.expect(try rejected(compiled, &mutable, .class));
        mutable.ops[index] = original;
        const operands = mutable.operands[original.operands.start..][0..original.operands.len];
        std.mem.swap(kci.Operand, &operands[1], &operands[2]);
        try std.testing.expect(try rejected(compiled, &mutable, .operand));
        std.mem.swap(kci.Operand, &operands[1], &operands[2]);
        std.mem.swap(kci.Operand, &operands[0], &operands[operands.len - 1]);
        try std.testing.expect(try rejected(compiled, &mutable, .operand));
    }
}

test "sequence updates and conversions classify only their checked layouts" {
    const schemas = [_]data.program.Schema{
        .unit,
        .u8,
        .u64,
        .{ .seq = 1 },
        .{ .product = &.{ 1, 3 } },
        .{ .sum = &.{ 0, 4 } },
        .{ .array = .{ .element = 1, .length = 1 } },
        .{ .product = &.{ 1, 6 } },
        .{ .sum = &.{ 0, 7 } },
        .{ .sum = &.{ 1, 4 } },
        .{ .sum = &.{ 0, 1 } },
    };
    const minimum: [schemas.len]u64 = @splat(0);
    var catalog = try @import("repr.zig").Catalog.init(a, &schemas, &minimum);
    defer catalog.deinit(a);
    const Row = struct { data.program.Opcode, []const u32, u32, u64, bool, bool };
    for ([_]Row{
        .{ .sequence_set, &.{ 3, 2, 1 }, 3, 0, true, true },
        .{ .sequence_set, &.{ 3, 2, 1 }, 3, 7, true, false },
        .{ .sequence_set, &.{ 3, 2 }, 3, 0, true, false },
        .{ .sequence_set, &.{ 3, 2, 1 }, 6, 0, true, false },
        .{ .sequence_set, &.{ 3, 1, 1 }, 3, 0, true, false },
        .{ .sequence_set, &.{ 3, 2, 2 }, 3, 0, true, false },
        .{ .sequence_set, &.{ 3, 2, 1 }, 3, 0, false, false },
        .{ .sequence_pop, &.{3}, 5, 0, true, true },
        .{ .sequence_pop, &.{3}, 5, 1, true, false },
        .{ .sequence_pop, &.{ 3, 3 }, 5, 0, true, false },
        .{ .sequence_pop, &.{3}, 5, 0, false, false },
        .{ .sequence_pop, &.{3}, 4, 0, true, false },
        .{ .sequence_pop, &.{6}, 8, 0, true, false },
        .{ .sequence_pop, &.{3}, 8, 0, true, false },
        .{ .sequence_pop, &.{3}, 9, 0, true, false },
        .{ .sequence_pop, &.{3}, 10, 0, true, false },
        .{ .integer_convert, &.{1}, 2, 0, false, true },
        .{ .integer_convert, &.{1}, 2, 4, false, false },
        .{ .integer_convert, &.{}, 2, 0, false, false },
        .{ .integer_convert, &.{ 1, 2 }, 2, 0, false, false },
        .{ .integer_convert, &.{1}, 3, 0, false, false },
    }) |row| {
        const opcode, const ids, const result, const immediate, const owned, const eligible = row;
        var operands: [3]kci.Operand = undefined;
        for (ids, 0..) |id, i| operands[i] = .{
            .slot = @intCast(i),
            .schema = id,
            .owned = i == 0 and owned,
            .dup = i == 0 and !owned and catalog.counted(id),
        };
        const site: kci.Site = .{
            .instructions = &.{.{
                .opcode = opcode,
                .immediate = immediate,
                .operands = (&[_]data.program.Id{ 0, 1, 2 })[0..ids.len],
                .destination = 0,
            }},
            .live = &.{},
            .pool = &.{ .allocator = a, .limit = 3 },
        };
        const code = kci.fromOpcode(opcode).?;
        const class = kci.classify(&catalog, 0, code, operands[0..ids.len], result, site);
        try std.testing.expectEqual(eligible, class != .generic);
    }
}
