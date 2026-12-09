// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const suite = @import("lineage_tests.zig");
const artifact = @import("../semantic/artifact.zig");
const compiler = @import("../semantic/compiler.zig");
const a = std.testing.allocator;
const Module = source.ast.Module;

const Components = struct {
    rebuilt: usize,
    decoded: usize,
    working: usize,
    catalog: usize,
    admission: usize,
};

fn moduleBytes(module: Module) ![]u8 {
    var measure: data.wire.Writer = .{};
    try data.record.write(Module, module, &measure);
    const bytes = try a.alloc(u8, measure.position);
    errdefer a.free(bytes);
    var writer: data.wire.Writer = .{ .output = bytes };
    try data.record.write(Module, module, &writer);
    return bytes;
}

fn components(module: Module) !Components {
    const bytes = try moduleBytes(module);
    defer a.free(bytes);
    var backing: InPlaceBacking = .{};
    var admission: InPlaceBacking = .{};
    var arena = std.heap.ArenaAllocator.init(backing.allocator());
    defer arena.deinit();
    const storage = arena.allocator();
    var sizes: Components = undefined;
    for (0..2) |_| {
        const previous = backing.live;
        const rebuilt = try storage.dupe(u8, bytes);
        sizes.rebuilt = backing.live - previous;
        const after_rebuild = backing.live;
        var reader: data.wire.Reader = .{ .input = rebuilt };
        var remaining: usize = std.math.maxInt(usize);
        _ = try data.record.readBounded(Module, &reader, storage, &remaining);
        try reader.finish();
        sizes.decoded = backing.live - after_rebuild;
        const after_decode = backing.live;
        _ = try source.own(Module, storage, module);
        sizes.working = backing.live - after_decode;
        const after_copy = backing.live;
        _ = try source.relation.Fold.begin(admission.allocator(), storage, module, .{
            .work = std.math.maxInt(u64),
        });
        sizes.catalog = backing.live - after_copy;
        sizes.admission = admission.peak;
    }
    try std.testing.expectEqual(0, admission.live);
    return sizes;
}

const InPlaceBacking = struct {
    const limit = 1536 * 1024 * 1024;
    const reservations_max = 8;
    reservations: usize = 0,
    live: usize = 0,
    peak: usize = 0,

    fn allocator(self: *InPlaceBacking) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = std.mem.Allocator.noRemap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, n: usize, align_: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *InPlaceBacking = @ptrCast(@alignCast(ctx));
        if (self.reservations == reservations_max or n > limit - self.live) return null;
        const ptr = std.heap.page_allocator.rawAlloc(limit, align_, ra) orelse return null;
        self.reservations += 1;
        self.live += n;
        self.peak = @max(self.peak, self.live);
        return ptr;
    }

    fn resize(ctx: *anyopaque, old: []u8, align_: std.mem.Alignment, n: usize, ra: usize) bool {
        const self: *InPlaceBacking = @ptrCast(@alignCast(ctx));
        _ = align_;
        _ = ra;
        if (n > limit - (self.live - old.len)) return false;
        self.live = self.live - old.len + n;
        self.peak = @max(self.peak, self.live);
        return true;
    }

    fn free(ctx: *anyopaque, bytes: []u8, align_: std.mem.Alignment, ra: usize) void {
        const self: *InPlaceBacking = @ptrCast(@alignCast(ctx));
        std.heap.page_allocator.rawFree(bytes.ptr[0..limit], align_, ra);
        self.live -= bytes.len;
        self.reservations -= 1;
    }
};

fn coldPeak(fx: *const suite.Fixture, module: Module, depth: usize) !usize {
    const records = try a.alloc(source.relation.RecordStep, depth);
    defer a.free(records);
    @memset(records, .{ .successor = module, .rule = .identity });
    const bytes = try suite.deriveRecord(a, fx.root, fx.guest, .{
        .selected = module,
        .steps = records,
    }, null);
    defer a.free(bytes);
    const host = try suite.hostOf(null);
    defer suite.destroyHost(host);
    const runtime = try host.admitRuntime(a, bytes, artifact.digest(bytes));
    defer host.releaseRuntime(runtime) catch @panic("lost identity lineage");
    var budget: InPlaceBacking = .{};
    try host.validateRuntime(runtime, budget.allocator(), .{});
    try std.testing.expectEqual(0, budget.live);
    return budget.peak;
}

test "cold identity lineage growth is bounded by rebuilt bytes and decoded modules" {
    const fx = try suite.fixture();
    var root = try artifact.Admitted.init(a, fx.root, artifact.digest(fx.root));
    defer root.deinit();
    var exported = try compiler.exportSource(a, &root);
    defer exported.deinit();
    const module = exported.value.selected.module;
    const sizes = try components(module);
    const shallow = 2;
    const deep = 8;
    const low = try coldPeak(fx, module, shallow);
    const high = try coldPeak(fx, module, deep);
    try std.testing.expect(high > low);
    const growth = try std.math.divCeil(usize, high - low, deep - shallow);
    std.debug.print("identity components {any}, peaks {d}/{d}, growth {d}\n", .{
        sizes, low, high, growth,
    });
    const alignment_and_headers = 16 * 1024;
    const durable = sizes.rebuilt + sizes.decoded + alignment_and_headers;
    try std.testing.expect(growth <= durable + sizes.working + sizes.catalog);
    try std.testing.expect(growth <= durable);
}
