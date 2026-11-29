//! Preparations and residents for the v2 tests, served by a `kosmos.Host`.
const std = @import("std");
const kosmos = @import("../../src/root.zig");
const protocol = @import("horos").data.invocation;

const Host = kosmos.Host;
const Allocator = std.mem.Allocator;
const capacities: Host.Capacities = .{ .prepared = 2, .resident = 16, .runtime = 0 };

pub const Statistics = kosmos.Diagnostics.Statistics;
pub const Drive = struct { quantum: ?u64 = null, checkpoint: bool = false };

pub fn expectOwnershipRefusal(result: kosmos.Error!Resident) !void {
    try std.testing.expectError(error.InvalidInput, result);
    try std.testing.expectEqualStrings("InvalidOwnership", kosmos.Diagnostics.refusal());
}

pub const Prepared = struct {
    host: *Host,
    handle: kosmos.Prepared,

    pub fn init(allocator: Allocator, image: []const u8) !Prepared {
        return initRealization(allocator, image, .direct);
    }
    pub fn initRealization(
        allocator: Allocator,
        image: []const u8,
        realization: kosmos.Diagnostics.Realization,
    ) !Prepared {
        const host = try Host.create(allocator, capacities);
        errdefer release(host);
        const prepared = try kosmos.Diagnostics.prepare(host, allocator, image, realization);
        return .{ .host = host, .handle = prepared };
    }
    pub fn deinit(self: *Prepared) void {
        release(self.host);
        self.* = undefined;
    }

    fn release(host: *Host) void {
        host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    }
};

pub const Outcome = struct {
    owned: protocol.Owned(protocol.Outcome),
    record: protocol.Outcome,

    fn decode(allocator: Allocator, bytes: []const u8) !Outcome {
        const owned = try protocol.decode(protocol.Outcome, allocator, bytes);
        return .{ .owned = owned, .record = owned.value };
    }
    pub fn deinit(self: *Outcome) void {
        self.owned.deinit();
        self.* = undefined;
    }
};

pub const Destination = union(enum) { record: Allocator, encoded: Allocator, buffer: []u8 };
pub const Published = union(enum) { record: Outcome, encoded: []u8, buffer: []const u8 };

pub const Checkpoint = struct {
    allocator: Allocator,
    receipt: kosmos.Checkpoint,

    pub fn bytes(self: Checkpoint) []const u8 {
        return self.receipt.state;
    }
    pub fn deinit(self: Checkpoint) void {
        self.allocator.free(self.receipt.state);
    }
};

pub const Publication = struct {
    outcome: Published,
    checkpoint: ?Checkpoint,
    trace: ?kosmos.Instrumentation.Output,
    guest_work: u64,
    allocator: ?Allocator,

    pub fn takeCheckpoint(self: *Publication) ?Checkpoint {
        const receipt = self.checkpoint;
        self.checkpoint = null;
        return receipt;
    }
    pub fn deinit(self: *Publication) void {
        if (self.checkpoint) |receipt| receipt.deinit();
        switch (self.outcome) {
            .record => |*record| record.deinit(),
            .encoded => |encoded| self.allocator.?.free(encoded),
            .buffer => {},
        }
        self.* = undefined;
    }
};

pub const RuntimeObservation = struct {
    allocator: Allocator,
    observation: []u8,
    guest_work: u64,
    binding: kosmos.Capsule.Binding,

    pub fn deinit(self: *RuntimeObservation) void {
        self.allocator.free(self.observation);
        self.* = undefined;
    }
};

pub const Resident = struct {
    host: *Host,
    handle: kosmos.Resident,
    allocator: Allocator,
    live: bool = true,
    statistics: ?*Statistics = null,

    pub fn start(allocator: Allocator, prepared: *const Prepared, arguments: []const u8) !Resident {
        const handle = try prepared.host.start(prepared.handle, allocator, arguments, null).result;
        return .{ .host = prepared.host, .handle = handle, .allocator = allocator };
    }
    pub fn restore(allocator: Allocator, prepared: *const Prepared, state: []const u8) !Resident {
        const handle = try prepared.host.restore(
            prepared.handle,
            allocator,
            state,
            kosmos.packaged_root,
            null,
        ).result;
        return .{ .host = prepared.host, .handle = handle, .allocator = allocator };
    }

    pub fn publish(
        self: *Resident,
        destination: Destination,
        control: kosmos.Control,
        options: kosmos.Publish,
    ) !Publication {
        defer self.observe();
        const selected: kosmos.Destination = switch (destination) {
            .record, .encoded => |allocator| .{ .encoded = allocator },
            .buffer => |buffer| .{ .buffer = buffer },
        };
        const published = try self.host.publish(self.handle, selected, control, options).result;
        errdefer if (published.checkpoint) |receipt| self.allocator.free(receipt.state);
        const outcome: Published = switch (destination) {
            .record => |allocator| record: {
                defer allocator.free(published.outcome.encoded);
                break :record .{ .record = try .decode(allocator, published.outcome.encoded) };
            },
            .encoded => .{ .encoded = published.outcome.encoded },
            .buffer => |buffer| .{ .buffer = buffer[0..published.outcome.buffer] },
        };
        return .{
            .outcome = outcome,
            .checkpoint = if (published.checkpoint) |receipt|
                .{ .allocator = self.allocator, .receipt = receipt }
            else
                null,
            .trace = published.trace,
            .guest_work = published.guest_work,
            .allocator = switch (destination) {
                .record, .encoded => |allocator| allocator,
                .buffer => null,
            },
        };
    }
    pub fn drive(
        self: *Resident,
        allocator: Allocator,
        control: kosmos.Control,
        options: Drive,
    ) !Outcome {
        const bytes = try self.driveEncoded(allocator, control, options);
        defer allocator.free(bytes);
        return .decode(allocator, bytes);
    }
    pub fn driveEncoded(
        self: *Resident,
        allocator: Allocator,
        control: kosmos.Control,
        options: Drive,
    ) ![]u8 {
        defer self.observe();
        const published = try self.host.publish(self.handle, .{ .encoded = allocator }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
        }).result;
        return published.outcome.encoded;
    }
    pub fn beginAdvance(self: *Resident, control: kosmos.Control, quantum: u64) !void {
        defer self.observe();
        return self.host.beginAdvance(self.handle, control, quantum, null).result;
    }
    pub fn pump(self: *Resident, quantum: u64) !kosmos.Pump {
        defer self.observe();
        return self.host.pump(self.handle, quantum).result;
    }
    pub fn checkpoint(self: *Resident, allocator: Allocator) ![]u8 {
        return (try self.host.checkpoint(self.handle, allocator, null).result).state;
    }
    pub fn runtimeBinding(self: *Resident) !kosmos.Capsule.Binding {
        return self.host.runtimeBinding(self.handle, null).result;
    }
    pub fn runtimeObservation(self: *Resident, allocator: Allocator) !RuntimeObservation {
        const observed = try self.host.runtimeObservation(self.handle, allocator, null).result;
        return .{
            .allocator = allocator,
            .observation = observed.observation,
            .guest_work = observed.guest_work,
            .binding = observed.binding,
        };
    }
    pub fn setStatistics(self: *Resident, statistics: ?*Statistics) !void {
        if (statistics != null) try kosmos.Diagnostics.observeStatistics(self.host, self.handle);
        self.statistics = statistics;
    }
    pub fn takeCheckpoint(self: *Resident, allocator: Allocator) ![]u8 {
        self.observe();
        const state = (try self.host.takeCheckpoint(self.handle, allocator, null).result).state;
        self.live = false;
        return state;
    }
    pub fn transferCheckpoint(self: *Resident, receipt: Checkpoint) !void {
        self.observe();
        try self.host.transferCheckpoint(self.handle, receipt.receipt);
        self.live = false;
    }
    pub fn close(self: *Resident) !void {
        self.observe();
        try self.host.close(self.handle);
        self.live = false;
    }

    fn observe(self: *Resident) void {
        const counters = self.statistics orelse return;
        counters.* = kosmos.Diagnostics.statistics(self.host, self.handle) catch return;
    }
};
