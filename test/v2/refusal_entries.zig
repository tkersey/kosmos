// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kosmos = @import("../../src/root.zig");
const errors = @import("../../src/boundary/errors.zig");

const Host = kosmos.Host;
const Checks = kosmos.Checks;
const Certification = kosmos.Diagnostics.Certification;
const Fences = Certification.Fences;
const Measurement = Certification.Measurement;
const Allocator = std.mem.Allocator;
const a = std.testing.allocator;
const capacities: Host.Capacities = .{ .prepared = 1, .resident = 1, .runtime = 1 };
const owners_max = 256;

const Entry = struct { owner: type, name: [:0]const u8 };

const entries = collect();

test "every public function enters and leaves the boundary and drops an earlier reason" {
    var missing: usize = 0;
    inline for (entries) |entry| {
        if (!try crosses(entry)) {
            std.debug.print("{s}.{s} does not cross the boundary\n", .{
                @typeName(entry.owner),
                entry.name,
            });
            missing += 1;
        }
    }
    try std.testing.expectEqual(0, missing);
}

fn crosses(comptime entry: Entry) !bool {
    const function = @field(entry.owner, entry.name);
    const Function = @TypeOf(function);
    var probe: Probe = undefined;
    try probe.init();
    var arguments: std.meta.ArgsTuple(Function) = undefined;
    inline for (&arguments) |*argument| argument.* = probe.fill(@TypeOf(argument.*));
    try std.testing.expectEqual(error.StaleReason, errors.record(error.StaleReason));
    try std.testing.expect(!errors.Test.open());
    const before = errors.Test.entries;
    const returned = @call(.auto, function, arguments);
    const crossed = errors.Test.entries != before and !errors.Test.open() and
        !std.mem.eql(u8, errors.refusal(), "StaleReason");
    dispose(returned);
    probe.deinit(comptime consumed(entry, Function));
    return crossed;
}

fn consumed(comptime entry: Entry, comptime Function: type) type {
    const ends = std.mem.eql(u8, entry.name, "destroy") or std.mem.eql(u8, entry.name, "release");
    return if (ends) @typeInfo(Function).@"fn".param_types[0].? else void;
}

fn destroy(host: *Host) void {
    host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
}

fn dispose(returned: anytype) void {
    const Returned = @TypeOf(returned);
    const value = if (@typeInfo(Returned) == .error_union) returned catch return else returned;
    switch (@TypeOf(value)) {
        *Host => destroy(value),
        *Checks => value.release(),
        *Fences => value.release(),
        else => {},
    }
}

const Probe = struct {
    host: *Host,
    checks: *Checks,
    fences: *Fences,
    measurement: Measurement,
    failing: std.testing.FailingAllocator,

    fn init(self: *Probe) !void {
        const host = try Host.create(a, capacities);
        errdefer destroy(host);
        const checks = try Checks.create(.{ .plans = 1 });
        errdefer checks.release();
        self.* = .{
            .host = host,
            .checks = checks,
            .fences = try Fences.create(a),
            .measurement = std.mem.zeroes(Measurement),
            .failing = .init(a, .{ .fail_index = 0 }),
        };
    }

    fn deinit(self: *Probe, comptime spent: type) void {
        if (spent != *Host) destroy(self.host);
        if (spent != *Checks) self.checks.release();
        if (spent != *Fences) self.fences.release();
        self.* = undefined;
    }

    fn fill(self: *Probe, comptime T: type) T {
        return switch (T) {
            *Host => self.host,
            *Checks => self.checks,
            *Fences => self.fences,
            *Measurement, *const Measurement => &self.measurement,
            Allocator => self.failing.allocator(),
            kosmos.Capsule.Verifier => .{ .context = self, .claim = Unused.claim },
            kosmos.Capsule.SwitchOwner => .{ .context = self, .publish = Unused.publish },
            Certification.ReplayAuthority => .{ .context = self, .verify = Unused.verify },
            else => switch (@typeInfo(T)) {
                .@"union" => |info| @unionInit(
                    T,
                    info.field_names[0],
                    self.part(info.field_types[0]),
                ),
                .@"struct" => self.record(T),
                else => std.mem.zeroes(T),
            },
        };
    }

    fn record(self: *Probe, comptime T: type) T {
        const info = @typeInfo(T).@"struct";
        var value: T = undefined;
        inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, field| {
            if (!field.@"comptime") @field(value, name) = self.part(Field);
        }
        return value;
    }

    fn part(self: *Probe, comptime T: type) T {
        if (T == Allocator) return self.failing.allocator();
        return switch (@typeInfo(T)) {
            .@"union" => |info| @unionInit(
                T,
                info.field_names[0],
                std.mem.zeroes(info.field_types[0]),
            ),
            else => std.mem.zeroes(T),
        };
    }
};

const Unused = struct {
    fn verify(_: *anyopaque, _: [32]u8) error{UnauthorizedCapsule}!void {
        @panic("a probe ran its replay authority");
    }
    fn claim(
        _: *anyopaque,
        _: kosmos.Capsule.Reference,
        _: kosmos.Capsule.Record,
        _: kosmos.Capsule.Reference,
    ) kosmos.Capsule.ClaimError!void {
        @panic("a probe ran its verifier");
    }
    fn publish(
        _: *anyopaque,
        _: kosmos.Capsule.Binding,
        _: []const u8,
        _: []const u8,
    ) kosmos.Capsule.SwitchDecision {
        @panic("a probe ran its switch owner");
    }
};

fn collect() []const Entry {
    comptime {
        @setEvalBranchQuota(1_000_000);
        var owners: []const type = &.{kosmos};
        var found: []const Entry = &.{};
        for (0..owners_max) |at| {
            if (at == owners.len) return found;
            const Owner = owners[at];
            for (declNames(Owner)) |name| {
                const value = @field(Owner, name);
                const Value = @TypeOf(value);
                if (Value == type) {
                    if (native(value) and !contains(owners, value)) owners = owners ++ .{value};
                } else if (@typeInfo(Value) == .@"fn" and !exempt(Owner, name)) {
                    found = found ++ .{Entry{ .owner = Owner, .name = name }};
                }
            }
        }
        @compileError("the public surface has more than owners_max namespaces");
    }
}

fn exempt(comptime Owner: type, comptime name: []const u8) bool {
    if (Owner == kosmos.Diagnostics) return std.mem.eql(u8, name, "refusal");
    return Owner == kosmos.Instrumentation.Hooks and std.mem.eql(u8, name, "enabled");
}

fn native(comptime T: type) bool {
    const root = @typeName(kosmos);
    const prefix = root[0 .. std.mem.lastIndexOfScalar(u8, root, '.').? + 1];
    return declNames(T).len != 0 and std.mem.startsWith(u8, @typeName(T), prefix);
}

fn contains(comptime found: []const type, comptime T: type) bool {
    for (found) |known| if (known == T) return true;
    return false;
}

fn declNames(comptime T: type) []const [:0]const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"union", .@"enum", .@"opaque" => |info| info.decl_names,
        else => &.{},
    };
}
