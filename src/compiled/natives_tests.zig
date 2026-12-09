const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const facade = @import("../semantic/session.zig");
const trusted = @import("../semantic/trusted.zig");
const natives = @import("natives.zig");
const qualification = @import("native_qualification.zig");
const images = @import("native_images.zig");
const lower = @import("lower.zig");
const code = @import("code.zig");
const compiled_session = @import("session.zig");
const p = data.program;
const a = std.testing.allocator;

const Built = struct {
    scratch: std.heap.ArenaAllocator,
    admitted: *data.program_image.Admitted,
    compiled: *lower.Compiled,

    fn init(self: *Built, kind: natives.Kind, rows: []const natives.Row) !void {
        self.scratch = .init(std.heap.page_allocator);
        errdefer self.scratch.deinit();
        const arena = self.scratch.allocator();
        const bytes = try images.image(arena, kind);
        self.admitted = try data.program_image.Admitted.decode(arena, bytes);
        self.compiled = try lower.compile(arena, self.admitted, .{});
        try self.compiled.bindNatives(arena, rows);
    }

    fn deinit(self: *Built) void {
        self.compiled.deinit();
        self.admitted.deinit();
        self.scratch.deinit();
    }

    fn bound(self: *const Built, kind: natives.Kind) ?u32 {
        for (self.compiled.natives.bindings) |binding| {
            if (binding.kind == kind) return binding.function;
        }
        return null;
    }

    fn subject(self: *Built, kind: natives.Kind, function: u32) !qualification.Subject {
        var result: qualification.Subject = undefined;
        if (!try result.init(self.scratch.allocator(), kind, self.compiled, function))
            return error.NoSubject;
        return result;
    }
};

test "regenerating the natives manifest twice reproduces the committed bytes" {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const first = try qualification.manifest(scratch.allocator());
    const second = try qualification.manifest(scratch.allocator());
    try std.testing.expectEqualStrings(first, second);
    try std.testing.expectEqualStrings(@embedFile("natives_manifest.zig"), first);
}

test "every kind has a committed row that binds in its own test image" {
    for (std.meta.tags(natives.Kind)) |kind| {
        var built: Built = undefined;
        try built.init(kind, &natives.manifest.rows);
        defer built.deinit();
        errdefer std.debug.print("kind {t}\n", .{kind});
        try std.testing.expect(built.bound(kind) != null);
    }
}

fn packagedImages(candidate: *code.Code) [5]*const lower.Compiled {
    var result: [5]*const lower.Compiled = undefined;
    for (std.enums.values(code.Role), &result) |role, *image| image.* = candidate.roleImage(role).?;
    return result;
}

test "the presence check passes production kinds and names a kind absent from packaged images" {
    var runtime = try facade.builtin(a);
    defer runtime.deinit();
    var refusal: ?code.Refusal = null;
    const candidate = (try code.Code.create(a, (try trusted.view(&runtime)).core, &refusal)).?;
    defer candidate.release();
    const shipped = packagedImages(candidate);
    try qualification.presence(&shipped, &natives.production);
    try std.testing.expectError(
        error.NoBinding,
        qualification.presence(&shipped, &.{.list_reverse}),
    );
}

fn visited(observed: []const u64, compiled: *const lower.Compiled, function: u32) u64 {
    return observed[compiled.image.functions[function].entry];
}

test "natives entered by start, call and tail call skip the generic body and agree with plain T" {
    var built: Built = undefined;
    try built.init(.highest_bit, &natives.manifest.rows);
    defer built.deinit();
    const highest = built.bound(.highest_bit).?;
    const program = built.compiled.program;
    const blocks = built.compiled.image.blocks.len;
    for ([_]p.Id{ program.roots.entry, highest }) |root| {
        var subject = try built.subject(.highest_bit, @intCast(root));
        defer subject.deinit();
        for ([_]u64{ 1, 2, 1000, 1 << 40 }) |x| {
            const arguments = std.mem.asBytes(&x);
            const plain_visits = try built.scratch.allocator().alloc(u64, blocks);
            const native_visits = try built.scratch.allocator().alloc(u64, blocks);
            @memset(plain_visits, 0);
            @memset(native_visits, 0);
            const plain = try qualification.execute(&subject, arguments, .{}, false, plain_visits);
            const native = try qualification.execute(&subject, arguments, .{}, true, native_visits);
            try qualification.agree(plain, native);
            try qualification.agreeBase(try qualification.reference(&subject, arguments), native);
            try std.testing.expect(visited(plain_visits, built.compiled, highest) != 0);
            try std.testing.expectEqual(0, visited(native_visits, built.compiled, highest));
        }
    }
}

test "a declining native leaves the generic body to run and plain T's observations" {
    var built: Built = undefined;
    try built.init(.highest_bit_loop, &natives.manifest.rows);
    defer built.deinit();
    const loop = built.bound(.highest_bit_loop).?;
    var subject = try built.subject(.highest_bit_loop, loop);
    defer subject.deinit();
    const overflowing = [2]u64{ 8, 1 << 63 };
    const arguments = std.mem.sliceAsBytes(&overflowing);
    const blocks = built.compiled.image.blocks.len;
    const native_visits = try built.scratch.allocator().alloc(u64, blocks);
    @memset(native_visits, 0);
    const plain = try qualification.execute(&subject, arguments, .{}, false, null);
    const native = try qualification.execute(&subject, arguments, .{}, true, native_visits);
    try std.testing.expectEqual(.failed, plain.terminal);
    try qualification.agree(plain, native);
    try std.testing.expect(visited(native_visits, built.compiled, loop) != 0);
}

test "a fuel sweep from zero to one past the charge matches plain T at every limit" {
    var built: Built = undefined;
    try built.init(.highest_bit, &natives.manifest.rows);
    defer built.deinit();
    const entry: u32 = @intCast(built.compiled.program.roots.entry);
    var subject = try built.subject(.highest_bit, entry);
    defer subject.deinit();
    for ([_]u64{ 0, 1, 1000, 1 << 40 }) |x| {
        const arguments = std.mem.asBytes(&x);
        const plain = try qualification.execute(&subject, arguments, .{}, false, null);
        const charge = plain.transitions;
        for (0..charge + 2) |fuel| for ([_]bool{ false, true }) |hard| {
            const settings: qualification.Settings = .{ .fuel = fuel, .hard = hard };
            try qualification.agree(
                try qualification.execute(&subject, arguments, settings, false, null),
                try qualification.execute(&subject, arguments, settings, true, null),
            );
        };
    }
}

test "counting a bound closure's function makes its native decline" {
    var built: Built = undefined;
    try built.init(.highest_bit_loop, &natives.manifest.rows);
    defer built.deinit();
    const loop = built.bound(.highest_bit_loop).?;
    var subject = try built.subject(.highest_bit_loop, loop);
    defer subject.deinit();
    const input = [2]u64{ 1 << 20, 1 };
    const arguments = std.mem.sliceAsBytes(&input);
    const native_visits = try built.scratch.allocator().alloc(u64, built.compiled.image.blocks.len);
    @memset(native_visits, 0);
    const settings: qualification.Settings = .{ .protect = true };
    const plain = try qualification.execute(&subject, arguments, settings, false, null);
    const native = try qualification.execute(&subject, arguments, settings, true, native_visits);
    try std.testing.expectEqual(21, plain.entries);
    try qualification.agree(plain, native);
    try std.testing.expectEqual(21, visited(native_visits, built.compiled, loop));
}

fn committed(kind: natives.Kind) natives.Row {
    for (natives.manifest.rows) |row| {
        if (row.kind == kind) return row;
    }
    unreachable;
}

fn forgeable(built: *Built, function: u32) !natives.Row {
    const arena = built.scratch.allocator();
    var context = try @import("closure.zig").Context.init(arena, built.compiled.program);
    var walked: @import("closure.zig").Closure = undefined;
    const fingerprint = (try context.fingerprint(function, &walked)).?;
    return .{ .kind = .list_reverse, .fingerprint = fingerprint, .visits = &.{} };
}

test "a forged row for a function that drops its input binds nothing" {
    var built: Built = undefined;
    try built.init(.list_reverse, &.{});
    defer built.deinit();
    const program = built.compiled.program;
    const forget = for (0..program.functions.len) |function| {
        if (built.compiled.image.functions[function].input_drops.len != 0) break function;
    } else return error.NoForget;
    var rows = [_]natives.Row{try forgeable(&built, @intCast(forget))};
    try built.compiled.bindNatives(built.scratch.allocator(), &rows);
    try std.testing.expectEqual(null, built.compiled.natives.slot(@intCast(forget)));
    rows[0] = committed(.list_reverse);
    try built.compiled.bindNatives(built.scratch.allocator(), &rows);
    try std.testing.expect(built.bound(.list_reverse) != null);
}

const Killed = struct { fault: natives.Fault, kind: natives.Kind, check: anyerror };

const killed = [_]Killed{
    .{ .fault = .cost, .kind = .highest_bit_loop, .check = error.Transitions },
    .{ .fault = .structure, .kind = .list_reverse, .check = error.Words },
    .{ .fault = .canonical, .kind = .list_reverse, .check = error.Words },
    .{ .fault = .missing_dup, .kind = .list_reverse, .check = error.Heap },
    .{ .fault = .shared_write, .kind = .list_reverse, .check = error.Heap },
    .{ .fault = .faulting, .kind = .highest_bit_loop, .check = error.Faulting },
    .{ .fault = .impure_decline, .kind = .list_reverse, .check = error.Decline },
    .{ .fault = .fuel, .kind = .highest_bit_loop, .check = error.Fuel },
    .{ .fault = .absorb, .kind = .list_reverse, .check = error.Allocation },
    .{ .fault = .protected, .kind = .highest_bit_loop, .check = error.Counters },
};

test "every native mutant fails its named qualification check" {
    defer natives.Test.fault = null;
    var covered: std.EnumSet(natives.Fault) = .empty;
    for (killed) |mutant| {
        errdefer std.debug.print("mutant {t}\n", .{mutant.fault});
        covered.insert(mutant.fault);
        var built: Built = undefined;
        try built.init(mutant.kind, &natives.manifest.rows);
        defer built.deinit();
        var subject = try built.subject(mutant.kind, built.bound(mutant.kind).?);
        defer subject.deinit();
        natives.Test.fault = mutant.fault;
        defer natives.Test.fault = null;
        try std.testing.expectError(mutant.check, qualification.qualify(&subject));
    }
    try std.testing.expect(covered.eql(.full));
}

test "a hand-edited or forged manifest row fails regeneration equality" {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const source = @embedFile("natives_manifest.zig");
    const rows = try arena.dupe(natives.Row, &natives.manifest.rows);
    try std.testing.expectEqualStrings(source, try qualification.render(arena, rows));
    const visits = try arena.dupe(natives.Visit, rows[0].visits);
    visits[0].count += 1;
    rows[0].visits = visits;
    try std.testing.expect(!std.mem.eql(u8, source, try qualification.render(arena, rows)));
    var built: Built = undefined;
    try built.init(.highest_bit, &.{});
    defer built.deinit();
    const entry: u32 = @intCast(built.compiled.program.roots.entry);
    var subject = try built.subject(.highest_bit, entry);
    defer subject.deinit();
    const forged = natives.Row{
        .kind = .highest_bit,
        .fingerprint = subject.fingerprint,
        .visits = committed(.highest_bit).visits,
    };
    const committed_rows: []const natives.Row = &natives.manifest.rows;
    const extended = try std.mem.concat(arena, natives.Row, &.{ committed_rows, &.{forged} });
    try std.testing.expect(!std.mem.eql(u8, source, try qualification.render(arena, extended)));
    const failed = qualification.qualify(&subject);
    try std.testing.expect(if (failed) |_| false else |err| qualification.isFailure(err));
}

fn listSession(prepared: *base.Prepared, heap_words: u64) !compiled_session.Session {
    const admitted = prepared.core.?.admitted();
    const owned = try code.Code.createImage(a, admitted);
    defer owned.release();
    var arguments: [8]u8 = std.mem.toBytes(@as(u64, 1));
    return compiled_session.Session.start(
        a,
        owned,
        prepared,
        &arguments,
        .{ .effects = admitted.program().effects },
        false,
        .{
            .main = .{ .registers = 1 << 14, .frames = 64 },
            .budget_ratio = 1,
            .heap_words = heap_words,
        },
        .ahead,
    );
}

test "a capacity trip inside a native commit deopts to the base result" {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const bytes = try images.image(arena, .list_reverse);
    var prepared = try base.Prepared.init(a, bytes);
    defer prepared.deinit();
    var reply: std.ArrayList(u8) = .empty;
    const values = [_]u8{ 3, 1, 4, 1, 5, 9, 2, 6 };
    try images.listBytes(&reply, arena, &values);
    const effects = prepared.core.?.admitted().program().effects;
    var reference = try base.Session.start(a, &prepared, &std.mem.toBytes(@as(u64, 1)), .{
        .effects = effects,
    });
    defer reference.deinit();
    try std.testing.expect(try reference.run(null) == .requested);
    try reference.replyBridge(reference.program_identity, 0, reply.items);
    const expected = try reference.run(null);
    const expected_bytes = try reference.bytes(&expected.completed);
    var tripped: usize = 0;
    for (8..160) |heap_words| {
        var session = try listSession(&prepared, heap_words);
        defer session.deinit();
        if (try session.run(null) != .requested) continue;
        try session.replyBridge(session.program_identity, 0, reply.items);
        const before = natives.Test.trips;
        const actual = try session.run(null);
        try std.testing.expectEqual(reference.transitions, session.transitions);
        try std.testing.expectEqualSlices(u8, expected_bytes, try session.bytes(&actual.completed));
        if (natives.Test.trips != before) tripped += session.deopts.allocation;
    }
    try std.testing.expect(tripped != 0);
}
