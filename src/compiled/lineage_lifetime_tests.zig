// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const suite = @import("lineage_tests.zig");
const artifact = @import("../semantic/artifact.zig");
const checks = @import("../boundary/checks.zig");
const functions = @import("../boundary/functions.zig");
const compiler = @import("../semantic/compiler.zig");
const construction = @import("../semantic/construction.zig");
const exports = @import("../semantic/root_exports.zig");
const LineageLease = @import("../semantic/lineage_checks.zig").Lease;
const Allocator = std.mem.Allocator;
const a = std.testing.allocator;

const Trace = struct {
    backing: Allocator,
    allocations: std.ArrayList(Allocation) = .empty,
    next: ?Hook = null,
    observed_free: ?struct { bytes: []const u8, checks: *checks.Checks } = null,

    const Allocation = struct { bytes: []u8, alignment: std.mem.Alignment, live: bool };
    const Hook = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

    fn deinit(self: *Trace) void {
        for (self.allocations.items) |item| {
            std.debug.assert(!item.live);
            self.backing.rawFree(item.bytes, item.alignment, @returnAddress());
        }
        self.allocations.deinit(self.backing);
    }

    fn allocator(self: *Trace) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .free = free,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
        } };
    }

    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        if (self.next) |hook| {
            self.next = null;
            hook.call(hook.context);
        }
        self.allocations.ensureUnusedCapacity(self.backing, 1) catch return null;
        const p = self.backing.rawAlloc(n, alignment, ra) orelse return null;
        self.allocations.appendAssumeCapacity(.{
            .bytes = p[0..n],
            .alignment = alignment,
            .live = true,
        });
        return p;
    }

    fn free(ctx: *anyopaque, bytes: []u8, alignment: std.mem.Alignment, _: usize) void {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        for (self.allocations.items) |*item| {
            if (item.bytes.ptr != bytes.ptr) continue;
            std.debug.assert(item.live and item.bytes.len == bytes.len);
            std.debug.assert(item.alignment == alignment);
            if (self.observed_free) |watch| {
                if (watch.bytes.ptr == bytes.ptr) {
                    std.debug.assert(checks.statistics(watch.checks).lineages.?.records == 1);
                    self.observed_free = null;
                }
            }
            item.live = false;
            @memset(bytes, 0);
            return;
        }
        unreachable;
    }

    fn live(self: *const Trace, bytes: []const u8) bool {
        for (self.allocations.items) |item| {
            if (!item.live or @intFromPtr(bytes.ptr) < @intFromPtr(item.bytes.ptr)) continue;
            const offset = @intFromPtr(bytes.ptr) - @intFromPtr(item.bytes.ptr);
            if (offset <= item.bytes.len and bytes.len <= item.bytes.len - offset) return true;
        }
        return false;
    }
};

fn zeroStep(fx: *const suite.Fixture) ![]u8 {
    var root = try artifact.Admitted.init(a, fx.root, artifact.digest(fx.root));
    defer root.deinit();
    var source = try compiler.exportSource(a, &root);
    defer source.deinit();
    return suite.deriveRecord(a, fx.root, fx.guest, .{
        .selected = source.value.selected.module,
        .steps = &.{},
    }, null);
}

fn recorded(shared: *checks.Checks, child: []const u8) !LineageLease {
    const owner = checks.ledger(shared);
    return owner.retained().?.find(artifact.digest(child), functions.shared(.{}, owner)) orelse
        error.MissingLineage;
}

fn reference(shared: *checks.Checks, child: []const u8) !LineageLease {
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    try suite.expectOutcome(.{}, try suite.standalone(host, child, .{}));
    return recorded(shared, child);
}

fn check(shared: *checks.Checks, root: []const u8, child: []const u8, scratch: Allocator) !void {
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    const parent = try host.admitRuntime(a, root, artifact.digest(root));
    defer host.releaseRuntime(parent) catch @panic("lost parent runtime");
    const candidate = try host.admitRuntime(a, child, artifact.digest(child));
    defer host.releaseRuntime(candidate) catch @panic("lost child runtime");
    try host.validateRuntimeAgainst(candidate, parent, scratch, .{});
}

const ArenaWitness = struct {
    caller: *Trace,
    shared: *checks.Checks,
    header: ?[]const u8 = null,

    fn observe(ctx: *anyopaque) void {
        const self: *ArenaWitness = @ptrCast(@alignCast(ctx));
        for (self.caller.allocations.items) |item| {
            if (item.live and item.bytes.len == @sizeOf(std.heap.ArenaAllocator)) {
                self.header = item.bytes;
                self.caller.observed_free = .{ .bytes = item.bytes, .checks = self.shared };
                return;
            }
        }
    }
};

fn expectOwnedArena(child: []const u8) !void {
    var caller: Trace = .{ .backing = a };
    defer caller.deinit();
    var storage: Trace = .{ .backing = a };
    defer storage.deinit();
    const shared = checks.handle(try checks.Ledger.sharing(storage.allocator()));
    defer shared.release();
    var witness: ArenaWitness = .{ .caller = &caller, .shared = shared };
    storage.next = .{ .context = &witness, .call = ArenaWitness.observe };
    const host = try suite.hostOf(shared);
    defer suite.destroyHost(host);
    const runtime = try host.admitRuntime(a, child, artifact.digest(child));
    defer host.releaseRuntime(runtime) catch @panic("lost standalone runtime");
    try host.validateRuntime(runtime, caller.allocator(), .{});
    const header = witness.header orelse return error.RootArenaHiddenFromCaller;
    try std.testing.expect(!caller.live(header));
}

test "zero-step lineage keeps the cold root through the copy" {
    const fx = try suite.fixture();
    const child = try zeroStep(fx);
    defer a.free(child);
    try expectOwnedArena(child);
    const plain = try checks.Checks.create();
    defer plain.release();
    var expected = try reference(plain, child);
    defer expected.release();
    var storage: Trace = .{ .backing = a };
    defer storage.deinit();
    const shared = checks.handle(try checks.Ledger.sharing(storage.allocator()));
    defer shared.release();
    var caller: Trace = .{ .backing = a };
    defer caller.deinit();
    var witness: ArenaWitness = .{ .caller = &caller, .shared = shared };
    storage.next = .{ .context = &witness, .call = ArenaWitness.observe };
    try check(shared, fx.root, child, caller.allocator());
    try std.testing.expect(witness.header != null and caller.observed_free == null);
    var actual = try recorded(shared, child);
    defer actual.release();
    try std.testing.expect(try data.record.equalAlloc(
        construction.Lineage,
        a,
        expected.state().*,
        actual.state().*,
    ));
}

const Reader = struct {
    shared: *checks.Checks,
    storage: *Trace,
    guard: ?exports.Lease,
    source: *const compiler.ExportedSource,
    held: bool = false,

    fn observe(ctx: *anyopaque) void {
        const self: *Reader = @ptrCast(@alignCast(ctx));
        const guard = &self.guard.?;
        const entry = guard.entry.?;
        if (entry.references.load(.acquire) != 3) return;
        const roles = std.mem.sliceAsBytes(guard.root().value.selected_roles);
        var policy = functions.shared(.{}, checks.ledger(self.shared));
        for (0..exports.Exports.capacity) |_| {
            policy.work += 1;
            exports.retain(policy, guard.root().identity, self.source);
        }
        if (entry.references.load(.acquire) != 2) return;
        guard.release();
        self.guard = null;
        self.held = roles.len > 0 and self.storage.live(roles);
    }
};

test "zero-step lineage holds a shared root while recording" {
    const fx = try suite.fixture();
    const child = try zeroStep(fx);
    defer a.free(child);
    const plain = try checks.Checks.create();
    defer plain.release();
    var expected = try reference(plain, child);
    defer expected.release();
    var storage: Trace = .{ .backing = a };
    defer storage.deinit();
    const shared = checks.handle(try checks.Ledger.sharing(storage.allocator()));
    defer shared.release();
    var root = try artifact.Admitted.init(a, fx.root, artifact.digest(fx.root));
    defer root.deinit();
    const policy = functions.shared(.{}, checks.ledger(shared));
    var source = try compiler.exportRoot(a, &root, policy);
    defer source.deinit();
    var reader: Reader = .{
        .shared = shared,
        .storage = &storage,
        .guard = try exports.lease(a, &root, policy),
        .source = &source,
    };
    defer if (reader.guard) |*guard| guard.release();
    try std.testing.expect(reader.guard.?.shared());
    storage.next = .{ .context = &reader, .call = Reader.observe };
    try check(shared, fx.root, child, a);
    try std.testing.expect(reader.held);
    var actual = try recorded(shared, child);
    defer actual.release();
    try std.testing.expect(try data.record.equalAlloc(
        construction.Lineage,
        a,
        expected.state().*,
        actual.state().*,
    ));
}
