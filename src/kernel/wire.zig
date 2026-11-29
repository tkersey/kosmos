// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const assert = std.debug.assert;
const kosmos = @import("../root.zig");
const abi = @import("abi.zig");

const Host = kosmos.Host;
const handles = [_]type{ kosmos.Prepared, kosmos.Resident, kosmos.RuntimeArtifact };

pub const Realization = kosmos.Diagnostics.Realization;
pub const Drive = struct { quantum: ?u64 = null, checkpoint: bool = false };
pub const Error = error{InvalidControl};

pub const Operations = struct {
    pub const releasePrepared = Host.releasePrepared;
    pub const close = Host.close;
    pub const discard = Host.discardResident;
    pub fn prepare(
        host: *Host,
        allocator: std.mem.Allocator,
        image: []const u8,
        selected: Realization,
    ) !kosmos.Prepared {
        return switch (selected) {
            .lockstep => kosmos.Diagnostics.prepare(host, allocator, image, .lockstep),
            inline .core, .direct => |tag| host.prepare(
                allocator,
                image,
                @field(kosmos.Realization, @tagName(tag)),
            ),
        };
    }

    pub fn start(
        host: *Host,
        prepared: kosmos.Prepared,
        allocator: std.mem.Allocator,
        input: []const u8,
    ) kosmos.Error!kosmos.Resident {
        return host.start(prepared, allocator, input, null).result;
    }

    pub fn restore(
        host: *Host,
        prepared: kosmos.Prepared,
        allocator: std.mem.Allocator,
        state: []const u8,
    ) kosmos.Error!kosmos.Resident {
        return host.restore(prepared, allocator, state, kosmos.packaged_root, null).result;
    }

    pub fn checkpoint(
        host: *Host,
        resident: kosmos.Resident,
        output: std.mem.Allocator,
    ) kosmos.Error![]u8 {
        return (try host.checkpoint(resident, output, null).result).state;
    }

    pub fn takeCheckpoint(
        host: *Host,
        resident: kosmos.Resident,
        output: std.mem.Allocator,
    ) kosmos.Error![]u8 {
        return (try host.takeCheckpoint(resident, output, null).result).state;
    }

    pub fn drive(
        host: *Host,
        resident: kosmos.Resident,
        output: std.mem.Allocator,
        control: kosmos.Control,
        options: Drive,
    ) ![]u8 {
        const published = try host.publish(resident, .{ .encoded = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
        }).result;
        return published.outcome.encoded;
    }
};

pub const Supplied = struct {
    objects: std.mem.Allocator,
    results: std.mem.Allocator,
    realization: Realization,
};

const Context = struct {
    bytes: []const u8,
    allocator: std.mem.Allocator,
    realization: Realization,
};

fn Operation(comptime operation: []const u8) type {
    return @TypeOf(@field(Operations, operation));
}

fn parameters(comptime operation: []const u8) []const ?type {
    const info = @typeInfo(Operation(operation)).@"fn";
    comptime assert(!info.is_generic);
    comptime assert(info.param_types[0] == *Host);
    return info.param_types[1..];
}

pub fn Result(comptime operation: []const u8) type {
    const Returned = @typeInfo(Operation(operation)).@"fn".return_type.?;
    return switch (@typeInfo(Returned)) {
        .error_union => |info| info.payload,
        else => Returned,
    };
}

pub fn handle(comptime T: type) bool {
    inline for (handles) |Handle| {
        if (Handle == T) return true;
    }
    return false;
}

pub fn creates(comptime operation: []const u8) bool {
    return handle(Result(operation));
}

fn supplied(comptime T: type) bool {
    return T == std.mem.Allocator or T == Realization;
}

const Leaf = struct { outer: [:0]const u8, inner: ?[:0]const u8, Payload: type };

fn leaves(comptime Union: type) []const Leaf {
    comptime {
        const outer = @typeInfo(Union).@"union";
        assert(outer.tag_type != null);
        var result: []const Leaf = &.{};
        for (outer.field_names, outer.field_types) |name, Field| {
            if (Field == void or Field == []const u8) {
                result = result ++ &[_]Leaf{.{ .outer = name, .inner = null, .Payload = Field }};
                continue;
            }
            const inner = @typeInfo(Field).@"union";
            assert(inner.tag_type != null);
            for (inner.field_names, inner.field_types) |nested, Payload| {
                assert(Payload == void or Payload == []const u8);
                const entry: Leaf = .{ .outer = name, .inner = nested, .Payload = Payload };
                result = result ++ &[_]Leaf{entry};
            }
        }
        return result;
    }
}

fn staged(comptime T: type) bool {
    if (T == []const u8) return true;
    if (@typeInfo(T) != .@"union") return false;
    for (leaves(T)) |entry| {
        if (entry.Payload == []const u8) return true;
    }
    return false;
}

fn scalar(comptime T: type) []const type {
    if (handle(T) or T == u64) return &.{u64};
    if (T == bool) return &.{u32};
    if (T == ?u64) return &.{ u32, u64 };
    @compileError("no wire form for " ++ @typeName(T));
}

fn words(comptime T: type) []const type {
    if (supplied(T) or T == []const u8) return &.{};
    return switch (@typeInfo(T)) {
        .@"union" => &.{u32},
        .@"struct" => |info| fields: {
            var result: []const type = &.{};
            for (info.field_types) |Field| result = result ++ scalar(Field);
            break :fields result;
        },
        else => scalar(T),
    };
}

pub fn stages(comptime operation: []const u8) bool {
    comptime {
        var count: usize = 0;
        for (parameters(operation)) |Parameter| count += @intFromBool(staged(Parameter.?));
        assert(count <= 1);
        return count == 1;
    }
}

pub fn Parameters(comptime operation: []const u8) []const type {
    comptime {
        var result: []const type = &.{u64};
        for (parameters(operation)) |Parameter| result = result ++ words(Parameter.?);
        return if (stages(operation)) result ++ &[_]type{u64} else result;
    }
}

fn payload(comptime Payload: type, bytes: []const u8) Error!Payload {
    if (Payload == []const u8) return bytes;
    if (bytes.len != 0) return error.InvalidControl;
    return {};
}

fn select(comptime Union: type, tag: u64, bytes: []const u8) Error!Union {
    inline for (comptime leaves(Union), 0..) |entry, number| {
        if (tag == number) {
            const value = try payload(entry.Payload, bytes);
            const Outer = @FieldType(Union, entry.outer);
            return @unionInit(Union, entry.outer, if (entry.inner) |inner|
                @unionInit(Outer, inner, value)
            else
                value);
        }
    }
    return error.InvalidControl;
}

fn decodeScalar(comptime T: type, wire: anytype, comptime at: usize) Error!T {
    if (comptime handle(T)) return @fromBackingInt(@intCast(wire[at]));
    if (T == u64) return wire[at];
    if (T == bool) return switch (wire[at]) {
        0 => false,
        1 => true,
        else => error.InvalidControl,
    };
    comptime assert(T == ?u64);
    if (wire[at] > 1 or (wire[at] == 0 and wire[at + 1] != 0)) return error.InvalidControl;
    return if (wire[at] == 0) null else wire[at + 1];
}

fn decode(comptime T: type, wire: anytype, comptime at: usize, context: Context) Error!T {
    if (T == std.mem.Allocator) return context.allocator;
    if (T == Realization) return context.realization;
    if (T == []const u8) return context.bytes;
    switch (@typeInfo(T)) {
        .@"union" => return select(T, wire[at], context.bytes),
        .@"struct" => |info| {
            var result: T = undefined;
            comptime var offset = at;
            inline for (info.field_names, info.field_types) |name, Field| {
                @field(result, name) = try decodeScalar(Field, wire, offset);
                offset += comptime scalar(Field).len;
            }
            return result;
        },
        else => return decodeScalar(T, wire, at),
    }
}

pub fn Arguments(comptime operation: []const u8) type {
    return std.meta.ArgsTuple(Operation(operation));
}

pub fn arguments(
    comptime operation: []const u8,
    host: *Host,
    wire: anytype,
    bytes: []const u8,
    supply: Supplied,
) Error!Arguments(operation) {
    comptime assert(wire.len == Parameters(operation).len);
    assert((comptime stages(operation)) or bytes.len == 0);
    const context: Context = .{
        .bytes = bytes,
        .allocator = if (comptime creates(operation)) supply.objects else supply.results,
        .realization = supply.realization,
    };
    var result: Arguments(operation) = undefined;
    result[0] = host;
    comptime var at: usize = 1;
    inline for (comptime parameters(operation), 1..) |Parameter, index| {
        result[index] = try decode(Parameter.?, wire, at, context);
        at += comptime words(Parameter.?).len;
    }
    comptime assert(at == Parameters(operation).len - @intFromBool(stages(operation)));
    return result;
}

comptime {
    for (abi.operations) |operation| {
        const Returned = Result(operation);
        assert(Returned == void or Returned == []u8 or handle(Returned));
        assert(Parameters(operation).len <= 8);
    }
}

fn handleRole(comptime T: type) []const u8 {
    if (T == kosmos.Prepared) return "prepared";
    if (T == kosmos.Resident) return "resident";
    if (T == kosmos.RuntimeArtifact) return "runtime";
    @compileError("no role for " ++ @typeName(T));
}

fn fieldRoles(comptime name: []const u8, comptime Field: type) []const []const u8 {
    if (Field == ?u64) return &.{ name ++ ".present", name };
    return &.{name};
}

pub fn roles(comptime operation: []const u8) []const []const u8 {
    comptime {
        var result: []const []const u8 = &.{"instance"};
        for (parameters(operation)) |Parameter| {
            const T = Parameter.?;
            if (supplied(T) or T == []const u8) continue;
            if (handle(T)) {
                result = result ++ &[_][]const u8{handleRole(T)};
            } else switch (@typeInfo(T)) {
                .@"union" => result = result ++ &[_][]const u8{"control"},
                .@"struct" => |info| for (info.field_names, info.field_types) |name, Field| {
                    result = result ++ fieldRoles(name, Field);
                },
                else => @compileError("no role for " ++ @typeName(T)),
            }
        }
        if (stages(operation)) result = result ++ &[_][]const u8{"input"};
        assert(result.len == Parameters(operation).len);
        return result;
    }
}

pub const Control = struct { name: []const u8, carries: bool };

pub fn controls() []const Control {
    comptime {
        var result: []const Control = &.{};
        for (leaves(kosmos.Control)) |entry| {
            const name = if (entry.inner) |inner| entry.outer ++ "_" ++ inner else entry.outer;
            const carries = entry.Payload == []const u8;
            result = result ++ &[_]Control{.{ .name = name, .carries = carries }};
        }
        return result;
    }
}
