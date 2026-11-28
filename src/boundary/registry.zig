// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const assert = std.debug.assert;

const errors = @import("errors.zig");
const serials = @import("serials.zig");

pub const Lookup = error{ InvalidHandle, Busy };

const serial_bits = serials.bits;
const slot_bits = 64 - serial_bits;
const serial_limit = serials.limit;
pub const capacity_max: usize = std.math.maxInt(u16);

comptime {
    assert(slot_bits == 16);
    assert(capacity_max < 1 << slot_bits);
}

pub fn Handle(comptime Object: type) type {
    return enum(u64) {
        _,

        const Owned = Object;
        const Self = @This();

        fn compose(at: u16, stamp: u64) Self {
            assert(stamp != 0);
            assert(stamp < serial_limit);
            return @fromBackingInt(@intCast(stamp << slot_bits | at));
        }
        fn slot(self: Self) u16 {
            return @truncate(@backingInt(self));
        }
        fn serial(self: Self) u64 {
            return @backingInt(self) >> slot_bits;
        }
    };
}

fn Table(comptime Object: type) type {
    return struct {
        serials: []u64,
        objects: []Object,
        vacant: []u16,
        vacant_count: usize,

        const Self = @This();

        fn init(allocator: std.mem.Allocator, capacity: usize) std.mem.Allocator.Error!Self {
            assert(capacity <= capacity_max);
            const issued = try allocator.alloc(u64, capacity);
            errdefer allocator.free(issued);
            const objects = try allocator.alloc(Object, capacity);
            errdefer allocator.free(objects);
            const vacant = try allocator.alloc(u16, capacity);
            @memset(issued, 0);
            for (vacant, 0..) |*slot, position| slot.* = @intCast(capacity - 1 - position);
            return .{
                .serials = issued,
                .objects = objects,
                .vacant = vacant,
                .vacant_count = capacity,
            };
        }
        const closed: Self = .{
            .serials = &.{},
            .objects = &.{},
            .vacant = &.{},
            .vacant_count = 0,
        };

        fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            for (self.serials, self.objects) |serial, *object| {
                if (serial != 0) object.discard();
            }
            allocator.free(self.vacant);
            allocator.free(self.objects);
            allocator.free(self.serials);
            self.* = closed;
        }
        fn live(self: *const Self) usize {
            assert(self.vacant_count <= self.serials.len);
            return self.serials.len - self.vacant_count;
        }
        fn lookup(self: *Self, handle: Handle(Object)) Lookup!*Object {
            const slot = handle.slot();
            if (slot >= self.serials.len) return errors.record(error.InvalidHandle);
            const serial = handle.serial();
            if (serial == 0 or self.serials[slot] != serial)
                return errors.record(error.InvalidHandle);
            return &self.objects[slot];
        }
    };
}

test {
    _ = serials;
}

fn discards(comptime Object: type) bool {
    if (!@hasDecl(Object, "discard")) return false;
    return @TypeOf(Object.discard) == fn (*Object) void;
}

pub fn Registry(comptime owned: []const type) type {
    comptime {
        assert(owned.len > 0);
        for (owned, 0..) |Object, position| {
            if (!discards(Object)) @compileError(@typeName(Object) ++
                " has no infallible discard");
            for (owned[position + 1 ..]) |Other| {
                if (Object == Other) @compileError("an owned type is listed twice: " ++
                    @typeName(Object));
            }
        }
    }
    const tables = comptime tables: {
        var types: [owned.len]type = undefined;
        for (owned, &types) |Object, *Slot| Slot.* = Table(Object);
        break :tables types;
    };
    return struct {
        tables: @Tuple(&tables),
        busy: bool,

        const Self = @This();
        pub const Capacities = [owned.len]usize;

        fn Reservation(comptime Object: type) type {
            return struct {
                slot: u16,
                serial: u64,
                const Owned = Object;
            };
        }

        fn position(comptime Object: type) usize {
            inline for (owned, 0..) |Listed, index| {
                if (Listed == Object) return index;
            }
            @compileError(@typeName(Object) ++ " is not owned by this registry");
        }
        fn table(self: *Self, comptime Object: type) *Table(Object) {
            return &self.tables[comptime position(Object)];
        }

        pub fn init(
            allocator: std.mem.Allocator,
            capacities: Capacities,
        ) std.mem.Allocator.Error!Self {
            var self: Self = .{ .tables = undefined, .busy = false };
            var initialized: usize = 0;
            errdefer inline for (0..owned.len) |index| {
                if (index < initialized) self.tables[index].deinit(allocator);
            };
            inline for (owned, 0..) |Object, index| {
                self.tables[index] = try Table(Object).init(allocator, capacities[index]);
                initialized = index + 1;
            }
            assert(initialized == owned.len);
            return self;
        }
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) error{Busy}!void {
            try self.enter();
            inline for (0..owned.len) |index| self.tables[index].deinit(allocator);
            assert(self.busy);
        }
        pub fn live(self: *Self, comptime Object: type) usize {
            return self.table(Object).live();
        }

        pub fn enter(self: *Self) error{Busy}!void {
            if (self.busy) return errors.record(error.Busy);
            self.busy = true;
        }
        pub fn leave(self: *Self) void {
            assert(self.busy);
            self.busy = false;
        }

        pub fn resolve(self: *Self, comptime Object: type, handle: Handle(Object)) Lookup!*Object {
            assert(self.busy);
            return self.table(Object).lookup(handle);
        }

        fn reserve(self: *Self, comptime Object: type) errors.Error!Reservation(Object) {
            assert(self.busy);
            const owner = self.table(Object);
            if (owner.vacant_count == 0) return errors.record(error.RegistryFull);
            const serial = try errors.stable(serials.issue());
            owner.vacant_count -= 1;
            const slot = owner.vacant[owner.vacant_count];
            assert(owner.serials[slot] == 0);
            return .{ .slot = slot, .serial = serial };
        }
        fn commit(
            self: *Self,
            comptime Object: type,
            reservation: Reservation(Object),
            object: Object,
        ) Handle(Object) {
            assert(self.busy);
            const owner = self.table(Object);
            assert(owner.serials[reservation.slot] == 0);
            owner.objects[reservation.slot] = object;
            owner.serials[reservation.slot] = reservation.serial;
            return .compose(reservation.slot, reservation.serial);
        }
        fn cancel(self: *Self, comptime Object: type, reservation: Reservation(Object)) void {
            assert(self.busy);
            const owner = self.table(Object);
            assert(owner.serials[reservation.slot] == 0);
            assert(owner.vacant_count < owner.vacant.len);
            owner.vacant[owner.vacant_count] = reservation.slot;
            owner.vacant_count += 1;
        }
        fn vacate(self: *Self, comptime Object: type, handle: Handle(Object)) void {
            assert(self.busy);
            const owner = self.table(Object);
            const slot = handle.slot();
            assert(owner.serials[slot] == handle.serial());
            assert(owner.vacant_count < owner.vacant.len);
            owner.serials[slot] = 0;
            owner.objects[slot] = undefined;
            owner.vacant[owner.vacant_count] = slot;
            owner.vacant_count += 1;
        }

        pub fn Lease(comptime Object: type) type {
            return struct {
                registry: *Self,
                handle: Handle(Object),
                object: *Object,

                pub fn leave(held: @This()) void {
                    held.registry.leave();
                }
                pub fn run(held: @This(), result: anytype) errors.Result(@TypeOf(result)) {
                    return held.registry.run(result);
                }
                pub fn create(
                    held: @This(),
                    comptime Target: type,
                    comptime construct: anytype,
                    arguments: anytype,
                ) errors.Error!Handle(Target) {
                    return held.registry.register(held, Target, construct, arguments);
                }
                pub fn retire(held: @This()) void {
                    held.registry.vacate(Object, held.handle);
                }
            };
        }

        pub fn lease(
            self: *Self,
            comptime Object: type,
            handle: Handle(Object),
        ) Lookup!Lease(Object) {
            try self.enter();
            errdefer self.leave();
            const object = try self.resolve(Object, handle);
            return .{ .registry = self, .handle = handle, .object = object };
        }

        pub fn create(
            self: *Self,
            comptime Object: type,
            comptime construct: anytype,
            arguments: anytype,
        ) errors.Error!Handle(Object) {
            return self.register(self, Object, construct, arguments);
        }
        fn run(self: *Self, result: anytype) errors.Result(@TypeOf(result)) {
            assert(self.busy);
            return errors.stable(result);
        }
        fn register(
            self: *Self,
            guard: anytype,
            comptime Object: type,
            comptime construct: anytype,
            arguments: anytype,
        ) errors.Error!Handle(Object) {
            const reservation = try self.reserve(Object);
            errdefer self.cancel(Object, reservation);
            const object = try guard.run(@call(.auto, construct, arguments));
            return self.commit(Object, reservation, object);
        }
        pub fn call(
            self: *Self,
            comptime Object: type,
            handle: Handle(Object),
            comptime method: anytype,
            arguments: anytype,
        ) Called(@TypeOf(method)) {
            const held = try self.lease(Object, handle);
            defer held.leave();
            return held.run(@call(.auto, method, .{held.object} ++ arguments));
        }
        pub fn consume(
            self: *Self,
            comptime Object: type,
            handle: Handle(Object),
            comptime method: anytype,
            arguments: anytype,
        ) Called(@TypeOf(method)) {
            const held = try self.lease(Object, handle);
            defer held.leave();
            const result = try settled(held.run(@call(.auto, method, .{held.object} ++ arguments)));
            held.retire();
            return result;
        }
    };
}

fn settled(result: anytype) Settled(@TypeOf(result)) {
    return result;
}

fn Settled(comptime Result: type) type {
    return switch (@typeInfo(Result)) {
        .error_union => Result,
        else => error{}!Result,
    };
}

pub fn Called(comptime Method: type) type {
    const Returned = @typeInfo(Method).@"fn".return_type.?;
    return switch (@typeInfo(Returned)) {
        .error_union => |info| errors.Error!info.payload,
        else => Lookup!Returned,
    };
}

const testing = std.testing;

const Image = struct {
    allocator: std.mem.Allocator,
    bytes: []u8,

    fn init(allocator: std.mem.Allocator, bytes: []const u8) !Image {
        return .{ .allocator = allocator, .bytes = try allocator.dupe(u8, bytes) };
    }
    pub fn discard(self: *Image) void {
        self.allocator.free(self.bytes);
    }
    fn length(self: *Image) usize {
        return self.bytes.len;
    }
};

const Counter = struct {
    allocator: std.mem.Allocator,
    steps: *u64,
    terminal: bool = false,

    fn start(allocator: std.mem.Allocator, image: *Image) !Counter {
        const steps = try allocator.create(u64);
        steps.* = image.bytes.len;
        return .{ .allocator = allocator, .steps = steps };
    }
    pub fn discard(self: *Counter) void {
        self.allocator.destroy(self.steps);
    }
    fn step(self: *Counter, amount: u64) error{Overflow}!u64 {
        self.steps.* = try std.math.add(u64, self.steps.*, amount);
        return self.steps.*;
    }
    fn end(self: *Counter) void {
        self.terminal = true;
    }
    fn finish(self: *Counter) error{UnfinishedSession}!u64 {
        if (!self.terminal) return error.UnfinishedSession;
        const total = self.steps.*;
        self.discard();
        return total;
    }
};

const Toy = Registry(&.{ Image, Counter });

fn prepareImage(registry: *Toy, allocator: std.mem.Allocator, bytes: []const u8) !Handle(Image) {
    try registry.enter();
    defer registry.leave();
    return registry.create(Image, Image.init, .{ allocator, bytes });
}

fn startCounter(
    registry: *Toy,
    allocator: std.mem.Allocator,
    image: Handle(Image),
) !Handle(Counter) {
    const held = try registry.lease(Image, image);
    defer held.leave();
    return registry.create(Counter, Counter.start, .{ allocator, held.object });
}

test "the registry distinguishes a missing engine slot from its own invalid handle" {
    const Engine = struct {
        fn drive(_: *Counter) error{InvalidHandle}!void {
            return error.InvalidHandle;
        }
    };
    var registry: Toy = try .init(testing.allocator, .{ 1, 1 });
    defer release(&registry);
    const image = try prepareImage(&registry, testing.allocator, "a");
    const counter = try startCounter(&registry, testing.allocator, image);
    try testing.expectError(error.Failure, registry.call(Counter, counter, Engine.drive, .{}));
    const invalid = registry.call(Counter, @fromBackingInt(0), Engine.drive, .{});
    try testing.expectError(error.InvalidHandle, invalid);
}

fn expectRefused(registry: *Toy, counter: Handle(Counter)) !void {
    const refused = registry.call(Counter, counter, Counter.step, .{1});
    try testing.expectError(error.InvalidHandle, refused);
}

test "a registry refuses stale, forged, cross-type and double-released handles" {
    var registry: Toy = try .init(testing.allocator, .{ 2, 2 });
    defer release(&registry);
    const image = try prepareImage(&registry, testing.allocator, "abc");
    const counter = try startCounter(&registry, testing.allocator, image);
    const copy = counter;
    try testing.expectEqual(4, try registry.call(Counter, copy, Counter.step, .{1}));
    try registry.call(Counter, counter, Counter.end, .{});
    try testing.expectEqual(4, try registry.consume(Counter, counter, Counter.finish, .{}));
    try testing.expectEqual(0, registry.live(Counter));
    try testing.expectError(
        error.InvalidHandle,
        registry.consume(Counter, copy, Counter.finish, .{}),
    );
    try expectRefused(&registry, copy);
    const live = try startCounter(&registry, testing.allocator, image);
    const forged = [_]Handle(Counter){
        @fromBackingInt(@intCast(@backingInt(live) | 0xffff)),
        @fromBackingInt(@intCast(@backingInt(live) +% (1 << slot_bits))),
        @fromBackingInt(@intCast(@backingInt(live) ^ (1 << 63))),
        @fromBackingInt(@intCast(live.slot())),
        @fromBackingInt(@intCast(0)),
        @fromBackingInt(@intCast(std.math.maxInt(u64))),
    };
    for (forged) |handle| try expectRefused(&registry, handle);
    try expectRefused(&registry, @fromBackingInt(@intCast(@backingInt(image))));
    const punned: Handle(Image) = @fromBackingInt(@intCast(@backingInt(live)));
    try testing.expectError(error.InvalidHandle, registry.call(Image, punned, Image.length, .{}));
    try testing.expectEqual(4, try registry.call(Counter, live, Counter.step, .{1}));
    try testing.expectEqual(3, try registry.call(Image, image, Image.length, .{}));
}

test "a registry refuses a handle that another registry issued" {
    var registry: Toy = try .init(testing.allocator, .{ 1, 1 });
    defer release(&registry);
    var other: Toy = try .init(testing.allocator, .{ 1, 1 });
    defer release(&other);
    const image = try prepareImage(&registry, testing.allocator, "ab");
    const foreign = try prepareImage(&other, testing.allocator, "xyz");
    try testing.expectEqual(image.slot(), foreign.slot());
    try testing.expectError(error.InvalidHandle, registry.call(Image, foreign, Image.length, .{}));
    try testing.expectError(error.InvalidHandle, other.call(Image, image, Image.length, .{}));
    try testing.expectError(
        error.InvalidHandle,
        other.consume(Image, image, Image.discard, .{}),
    );
    try testing.expectEqual(2, try registry.call(Image, image, Image.length, .{}));
    try testing.expectEqual(3, try other.call(Image, foreign, Image.length, .{}));
}

test "a registry reuses a vacated slot under a new serial" {
    var registry: Toy = try .init(testing.allocator, .{ 1, 1 });
    defer release(&registry);
    const image = try prepareImage(&registry, testing.allocator, "a");
    var previous = try startCounter(&registry, testing.allocator, image);
    for (0..8) |_| {
        try registry.call(Counter, previous, Counter.end, .{});
        _ = try registry.consume(Counter, previous, Counter.finish, .{});
        const next = try startCounter(&registry, testing.allocator, image);
        try testing.expectEqual(previous.slot(), next.slot());
        try testing.expect(next.serial() > previous.serial());
        try expectRefused(&registry, previous);
        try testing.expectEqual(2, try registry.call(Counter, next, Counter.step, .{1}));
        previous = next;
    }
    try testing.expectEqual(1, registry.live(Counter));
}

const Reentry = struct {
    var registry: ?*Toy = null;
    var observed: ?anyerror = null;

    fn probe(counter: *Counter, image: Handle(Image)) void {
        counter.terminal = true;
        const nested = registry.?.call(Image, image, Image.length, .{});
        observed = if (nested) |_| null else |err| err;
    }
};

test "a registry refuses re-entry while an operation is in flight" {
    var registry: Toy = try .init(testing.allocator, .{ 1, 1 });
    defer release(&registry);
    const image = try prepareImage(&registry, testing.allocator, "ab");
    const counter = try startCounter(&registry, testing.allocator, image);
    Reentry.registry = &registry;
    defer Reentry.registry = null;
    try registry.call(Counter, counter, Reentry.probe, .{image});
    try testing.expectEqual(error.Busy, Reentry.observed.?);
    try registry.enter();
    try testing.expectError(error.Busy, registry.call(Image, image, Image.length, .{}));
    try testing.expectError(error.Busy, registry.lease(Counter, counter));
    try testing.expectError(error.Busy, prepareImage(&registry, testing.allocator, "c"));
    registry.leave();
    try testing.expectEqual(2, try registry.consume(Counter, counter, Counter.finish, .{}));
    try testing.expectEqual(2, try registry.call(Image, image, Image.length, .{}));
}

test "a registry refuses a full table and cancels a failed creation" {
    var registry: Toy = try .init(testing.allocator, .{ 1, 1 });
    defer release(&registry);
    const image = try prepareImage(&registry, testing.allocator, "ab");
    try testing.expectError(error.RegistryFull, prepareImage(&registry, testing.allocator, "cd"));
    try testing.expectEqual(1, registry.live(Image));
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    try testing.expectError(
        error.OutOfMemory,
        startCounter(&registry, failing.allocator(), image),
    );
    try testing.expectEqual(0, registry.live(Counter));
    const counter = try startCounter(&registry, testing.allocator, image);
    try testing.expectError(
        error.InvalidState,
        registry.consume(Counter, counter, Counter.finish, .{}),
    );
    try testing.expectEqual(1, registry.live(Counter));
    try testing.expectError(error.Limit, registry.call(Counter, counter, Counter.step, .{
        std.math.maxInt(u64),
    }));
    try testing.expectEqual(3, try registry.call(Counter, counter, Counter.step, .{1}));
}

test "a registry refuses creation once serials are exhausted" {
    var registry: Toy = try .init(testing.allocator, .{ 2, 1 });
    defer release(&registry);
    const image = try prepareImage(&registry, testing.allocator, "ab");
    const saved = serials.simulation.exhaustAfter(1);
    defer serials.simulation.restore(saved);
    const last = try prepareImage(&registry, testing.allocator, "c");
    try testing.expectEqual(serial_limit - 1, last.serial());
    const exhausted = startCounter(&registry, testing.allocator, image);
    try testing.expectError(error.Limit, exhausted);
    try testing.expectEqual(0, registry.live(Counter));
    try testing.expectEqual(1, try registry.call(Image, last, Image.length, .{}));
    try registry.consume(Image, last, Image.discard, .{});
    try testing.expectError(
        error.Limit,
        prepareImage(&registry, testing.allocator, "d"),
    );
    try testing.expectEqual(1, registry.live(Image));
}

test "a registry discards every live object when it is released" {
    var registry: Toy = try .init(testing.allocator, .{ 3, 3 });
    const image = try prepareImage(&registry, testing.allocator, "abc");
    _ = try prepareImage(&registry, testing.allocator, "de");
    _ = try startCounter(&registry, testing.allocator, image);
    _ = try startCounter(&registry, testing.allocator, image);
    try testing.expectEqual(2, registry.live(Image));
    try testing.expectEqual(2, registry.live(Counter));
    try registry.deinit(testing.allocator);
    try testing.expectEqual(0, registry.live(Image));
    try testing.expectError(error.Busy, registry.call(Image, image, Image.length, .{}));
    try testing.expectError(error.Busy, prepareImage(&registry, testing.allocator, "f"));
    try testing.expectError(error.Busy, registry.deinit(testing.allocator));
}

const Teardown = struct {
    const Echo = struct {
        tag: u8,
        pub fn discard(self: *Echo) void {
            const nested = registry.?.call(Echo, other, Echo.read, .{});
            observed[self.tag] = if (nested) |_| null else |err| err;
        }
        fn read(self: *Echo) u8 {
            return self.tag;
        }
        fn release(self: *Echo) void {
            const nested = registry.?.deinit(testing.allocator);
            observed[self.tag] = if (nested) null else |err| err;
        }
    };
    const Echoes = Registry(&.{Echo});
    var registry: ?*Echoes = null;
    var other: Handle(Echo) = undefined;
    var observed: [2]?anyerror = .{ null, null };

    fn make(tag: u8) error{}!Echo {
        return .{ .tag = tag };
    }
    fn add(echoes: *Echoes, tag: u8) !Handle(Echo) {
        try echoes.enter();
        defer echoes.leave();
        return echoes.create(Echo, make, .{tag});
    }
};

test "a registry refuses release inside an operation and every call while it releases" {
    var echoes: Teardown.Echoes = try .init(testing.allocator, .{2});
    Teardown.registry = &echoes;
    defer Teardown.registry = null;
    const first = try Teardown.add(&echoes, 0);
    Teardown.other = try Teardown.add(&echoes, 1);
    try echoes.call(Teardown.Echo, first, Teardown.Echo.release, .{});
    try testing.expectEqual(error.Busy, Teardown.observed[0].?);
    Teardown.observed[0] = null;
    try testing.expectEqual(2, echoes.live(Teardown.Echo));
    try testing.expectEqual(0, try echoes.call(Teardown.Echo, first, Teardown.Echo.read, .{}));
    try echoes.deinit(testing.allocator);
    try testing.expectEqual(error.Busy, Teardown.observed[0].?);
    try testing.expectEqual(error.Busy, Teardown.observed[1].?);
}

test "a registry with a zero capacity refuses creation and every handle" {
    var registry: Toy = try .init(testing.allocator, .{ 0, 1 });
    defer release(&registry);
    try testing.expectError(error.RegistryFull, prepareImage(&registry, testing.allocator, "a"));
    try testing.expectEqual(0, registry.live(Image));
    const forged = [_]Handle(Image){
        @fromBackingInt(@intCast(0)),
        @fromBackingInt(@intCast(1 << slot_bits)),
        @fromBackingInt(@intCast(std.math.maxInt(u64))),
    };
    for (forged) |handle| try testing.expectError(
        error.InvalidHandle,
        registry.call(Image, handle, Image.length, .{}),
    );
}

fn release(registry: anytype) void {
    registry.deinit(testing.allocator) catch |err| std.debug.panic("{s}", .{@errorName(err)});
}

fn initToy(allocator: std.mem.Allocator) !void {
    var registry: Toy = try .init(allocator, .{ 3, 3 });
    try registry.deinit(allocator);
}

test "registry init releases every table it built when a later table fails" {
    try testing.checkAllAllocationFailures(testing.allocator, initToy, .{});
}
