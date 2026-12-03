// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const assert = std.debug.assert;
const kosmos = @import("../root.zig");
const abi = @import("abi.zig");
const data = @import("horos_data");

const Host = kosmos.Host;
const access = @import("../boundary/host.zig").Access(Host);
const handles = [_]type{ kosmos.Prepared, kosmos.Resident, kosmos.RuntimeArtifact };

pub const Realization = kosmos.Diagnostics.Realization;
pub const Drive = struct { quantum: ?u64 = null, checkpoint: bool = false };
pub const Error = error{InvalidControl};
pub const admitAndPrepare = access.admitAndPrepare;
const Certification = kosmos.Diagnostics.Certification;
pub const Key = Certification.Key;
pub const Owner = struct { issuer: u64 };
pub const Budget = struct { budget: u64, measure: u64 };
pub const Target = struct { handle: u64 };
pub const Info = union(enum) {
    prepared,
    resident,

    pub const role = "kind";
};
pub const info_version = 1;
pub const info_bytes = 4 + 32 * 4;
pub const verdict_bytes = 1 + 8 + 8 + 1 + 8 + 8 + 32 * 3;
pub const measurement_bytes = 32 + 8 + 8 + 1 + 8 + 32 + 8 + 4;
pub const measured_bytes = 8 * 4 + 4 + 4 + 32 * 3;

pub fn outcomeCheckpoint(published: []const u8) ?[]const u8 {
    const header = data.wire.header_length;
    assert(published.len > header);
    const tag = Certification.outcomeKind(published) catch @panic("invalid published outcome");
    switch (tag) {
        .progressed, .requested, .yielded => {
            const present = published[header + 1];
            assert(present <= 1);
            if (present == 0) return null;
            var reader: data.wire.Reader = .{ .input = published, .position = header + 2 };
            return reader.bytes() catch @panic("invalid published checkpoint length");
        },
        .completed, .failed, .cancelled, .needs_capacity => return null,
    }
}

pub fn fingerprint(bytes: []const u8) u64 {
    return @max(1, std.hash.XxHash64.hash(0, bytes));
}

pub const Call = struct {
    objects: std.mem.Allocator,
    allowance: ?u64,
    remaining: ?u64 = null,
    work: u64 = 0,
    checkpoint: ?[]const u8 = null,

    fn take(self: *Call, metered: anytype) @TypeOf(metered.result) {
        self.remaining = metered.remaining;
        self.work = metered.work;
        return metered.result;
    }
};

pub const Staged = struct {
    guest: []const u8,
    artifact: []const u8,
    expected: kosmos.Digest,
    roots: []align(1) const kosmos.Digest,

    pub fn read(bytes: []const u8) error{InvalidInput}!Staged {
        var at: usize = 0;
        const guest = try field(bytes, &at);
        const artifact = try field(bytes, &at);
        const expected = (try take(bytes, &at, 32))[0..32].*;
        const count = try length(bytes, &at);
        if (count > (bytes.len - at) / 32) return error.InvalidInput;
        const roots = try take(bytes, &at, count * 32);
        if (at != bytes.len) return error.InvalidInput;
        return .{
            .guest = guest,
            .artifact = artifact,
            .expected = expected,
            .roots = std.mem.bytesAsSlice(kosmos.Digest, roots),
        };
    }

    fn length(bytes: []const u8, at: *usize) error{InvalidInput}!usize {
        const word = try take(bytes, at, 8);
        const value = std.mem.readInt(u64, word[0..8], .little);
        if (value > bytes.len) return error.InvalidInput;
        return @intCast(value);
    }

    fn field(bytes: []const u8, at: *usize) error{InvalidInput}![]const u8 {
        return take(bytes, at, try length(bytes, at));
    }

    fn take(bytes: []const u8, at: *usize, count: usize) error{InvalidInput}![]const u8 {
        if (count > bytes.len - at.*) return error.InvalidInput;
        const result = bytes[at.*..][0..count];
        at.* += count;
        return result;
    }
};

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
        const unowned = !Certification.attached(host);
        return access.prepareBuiltin(host, allocator, image, selected, unowned);
    }

    pub fn prepareRuntime(
        host: *Host,
        allocator: std.mem.Allocator,
        record: []const u8,
    ) kosmos.Error!kosmos.Prepared {
        const input = try Staged.read(record);
        const guest = input.guest;
        const artifact = input.artifact;
        const roots = input.roots;
        return access.admitAndPrepare(host, allocator, guest, artifact, input.expected, roots);
    }

    pub fn start(
        host: *Host,
        prepared: kosmos.Prepared,
        allocator: std.mem.Allocator,
        input: []const u8,
        call: *Call,
    ) kosmos.Error!kosmos.Resident {
        return call.take(host.start(prepared, allocator, input, call.allowance));
    }

    pub fn restore(
        host: *Host,
        prepared: kosmos.Prepared,
        allocator: std.mem.Allocator,
        state: []const u8,
        call: *Call,
    ) kosmos.Error!kosmos.Resident {
        const producer = kosmos.packaged_root;
        const restored = host.restore(prepared, allocator, state, producer, call.allowance);
        const resident = try call.take(restored);
        call.checkpoint = state;
        return resident;
    }

    pub fn checkpoint(
        host: *Host,
        resident: kosmos.Resident,
        output: std.mem.Allocator,
        call: *Call,
    ) kosmos.Error![]u8 {
        const published = try call.take(host.checkpoint(resident, output, call.allowance));
        call.checkpoint = published.state;
        return published.state;
    }

    pub fn takeCheckpoint(
        host: *Host,
        resident: kosmos.Resident,
        output: std.mem.Allocator,
        call: *Call,
    ) kosmos.Error![]u8 {
        const published = try call.take(host.takeCheckpoint(resident, output, call.allowance));
        call.checkpoint = published.state;
        return published.state;
    }

    pub fn drive(
        host: *Host,
        resident: kosmos.Resident,
        output: std.mem.Allocator,
        control: kosmos.Control,
        options: Drive,
        call: *Call,
    ) ![]u8 {
        const published = try call.take(host.publish(resident, .{ .encoded = output }, control, .{
            .quantum = options.quantum,
            .checkpoint = if (options.checkpoint) .inline_state else .none,
            .base_transitions = call.allowance,
            .evidence = .held,
        }));
        const encoded = published.outcome.encoded;
        call.checkpoint = outcomeCheckpoint(encoded);
        return encoded;
    }

    pub fn runtimeInfo(
        host: *Host,
        kind: Info,
        target: Target,
        output: std.mem.Allocator,
    ) kosmos.Error![]u8 {
        const described = switch (kind) {
            .prepared => try Certification.describePrepared(host, @fromBackingInt(target.handle)),
            .resident => try Certification.describeResident(host, @fromBackingInt(target.handle)),
        };
        const bytes = try output.alloc(u8, info_bytes);
        const pair = described.pair orelse Certification.Pair{
            .artifact = @splat(0),
            .compiler = @splat(0),
            .code = @splat(0),
        };
        bytes[0] = info_version;
        bytes[1] = @backingInt(kind);
        bytes[2] = @backingInt(described.executor);
        bytes[3] = @as(u8, @intFromBool(described.pair != null)) |
            @as(u8, @intFromBool(described.fenced)) << 1 |
            @as(u8, @intFromBool(described.owner)) << 2;
        bytes[4..36].* = described.artifact;
        bytes[36..68].* = pair.artifact;
        bytes[68..100].* = pair.compiler;
        bytes[100..132].* = pair.code;
        return bytes;
    }

    pub fn attachOwner(host: *Host, owner: Owner) kosmos.Error!void {
        return Certification.attach(host, owner.issuer);
    }

    pub fn arm(host: *Host, resident: kosmos.Resident, key: Key) kosmos.Error!void {
        return Certification.arm(host, resident, key);
    }

    pub fn evidence(
        host: *Host,
        resident: kosmos.Resident,
        key: Key,
        output: std.mem.Allocator,
    ) kosmos.Error![]u8 {
        return (try Certification.takeRecord(host, resident, output, key)) orelse
            try output.alloc(u8, 0);
    }

    pub fn adopt(host: *Host, resident: kosmos.Resident, record: []const u8) kosmos.Error!void {
        return Certification.adopt(host, resident, record);
    }

    pub fn replay(
        host: *Host,
        prepared: kosmos.Prepared,
        budget: Budget,
        record: []const u8,
        output: std.mem.Allocator,
        call: *Call,
    ) kosmos.Error![]u8 {
        if (budget.measure > 1) return error.InvalidInput;
        const objects = call.objects;
        const measure: ?std.mem.Allocator = if (budget.measure == 1) objects else null;
        var replayed = try Certification.replay(
            host,
            prepared,
            objects,
            record,
            budget.budget,
            measure,
        );
        defer if (replayed.measurement) |*owned| owned.release(objects);
        call.work = replayed.work;
        const verdict = try encodeVerdict(output, replayed.verdict);
        const measured = replayed.measurement orelse return verdict;
        defer output.free(verdict);
        return encodeMeasurement(output, verdict, &measured);
    }

    pub fn fence(host: *Host, pair: []const u8) kosmos.Error!void {
        if (pair.len != 96) return error.InvalidInput;
        return Certification.importFence(host, .{
            .artifact = pair[0..32].*,
            .compiler = pair[32..64].*,
            .code = pair[64..96].*,
        });
    }
};

pub fn encodeVerdict(
    output: std.mem.Allocator,
    verdict: ?Certification.Verdict,
) error{OutOfMemory}![]u8 {
    const bytes = try output.alloc(u8, verdict_bytes);
    @memset(bytes, 0);
    const known = verdict orelse {
        bytes[0] = 3;
        return bytes;
    };
    const key = switch (known) {
        inline else => |value| value.key,
    };
    std.mem.writeInt(u64, bytes[1..9], key.issuer, .little);
    std.mem.writeInt(u64, bytes[9..17], key.sequence, .little);
    const pair: ?Certification.Pair = switch (known) {
        .agreement => |agreement| pair: {
            bytes[0] = 0;
            std.mem.writeInt(u64, bytes[18..26], agreement.steps, .little);
            std.mem.writeInt(u64, bytes[26..34], agreement.compiled, .little);
            break :pair agreement.pair;
        },
        .mismatch => |mismatch| pair: {
            bytes[0] = 1;
            bytes[17] = @backingInt(mismatch.field);
            std.mem.writeInt(u64, bytes[18..26], mismatch.step, .little);
            break :pair mismatch.pair;
        },
        .incomplete => |incomplete| pair: {
            bytes[0] = 2;
            bytes[17] = @backingInt(incomplete.reason);
            break :pair null;
        },
    };
    if (pair) |value| {
        bytes[34..66].* = value.artifact;
        bytes[66..98].* = value.compiler;
        bytes[98..130].* = value.code;
    }
    return bytes;
}

pub fn encodeMeasurement(
    output: std.mem.Allocator,
    verdict: []const u8,
    measurement: *const Certification.Measurement,
) error{OutOfMemory}![]u8 {
    const records = measurement.measured();
    var length: usize = verdict.len + measurement_bytes + records.len * measured_bytes;
    for (records) |record| length += refusalName(record.result).len;
    const bytes = try output.alloc(u8, length);
    @memset(bytes, 0);
    @memcpy(bytes[0..verdict.len], verdict);
    var at: usize = verdict.len;
    bytes[at..][0..32].* = measurement.binding.capture;
    std.mem.writeInt(u64, bytes[at + 32 ..][0..8], measurement.binding.key.issuer, .little);
    std.mem.writeInt(u64, bytes[at + 40 ..][0..8], measurement.binding.key.sequence, .little);
    if (measurement.end) |end| switch (end) {
        .checkpoint => |value| {
            bytes[at + 48] = 1;
            bytes[at + 57 ..][0..32].* = value;
        },
        .terminal => |value| {
            bytes[at + 48] = 2;
            std.mem.writeInt(u64, bytes[at + 49 ..][0..8], value.schema, .little);
            bytes[at + 57 ..][0..32].* = value.result;
        },
    };
    std.mem.writeInt(u64, bytes[at + 89 ..][0..8], measurement.next, .little);
    std.mem.writeInt(u32, bytes[at + 97 ..][0..4], @intCast(records.len), .little);
    at += measurement_bytes;
    for (records) |*record| at += encodeMeasured(bytes[at..], record);
    assert(at == bytes.len);
    return bytes;
}

fn refusalName(result: Certification.Result) []const u8 {
    return if (result == .refused) result.refused else "";
}

fn encodeMeasured(bytes: []u8, record: *const Certification.Measured) usize {
    std.mem.writeInt(u64, bytes[0..8], record.step, .little);
    std.mem.writeInt(u64, bytes[8..16], record.grant orelse 0, .little);
    std.mem.writeInt(u64, bytes[16..24], record.work, .little);
    bytes[32] = @backingInt(std.meta.activeTag(record.result));
    bytes[34] = @intFromBool(record.grant != null);
    switch (record.result) {
        .refused, .begun => {},
        .physical => unreachable,
        .published => |value| {
            std.mem.writeInt(u64, bytes[24..32], value.guest_work, .little);
            bytes[33] = @backingInt(record.kind.?);
            bytes[40..72].* = value.outcome;
            if (value.checkpoint) |digest| bytes[72..104].* = digest;
            if (value.trace) |digest| bytes[104..136].* = digest;
            bytes[34] |= @as(u8, @intFromBool(value.checkpoint != null)) << 1;
            bytes[34] |= @as(u8, @intFromBool(value.trace != null)) << 2;
        },
        .pumped => |value| {
            bytes[33] = @backingInt(std.meta.activeTag(value));
            if (value == .event) bytes[40..72].* = value.event;
        },
    }
    const name = refusalName(record.result);
    std.mem.writeInt(u32, bytes[36..40], @intCast(name.len), .little);
    @memcpy(bytes[measured_bytes..][0..name.len], name);
    return measured_bytes + name.len;
}

pub const Supplied = struct {
    objects: std.mem.Allocator,
    results: std.mem.Allocator,
    realization: Realization,
    call: *Call,
};

const Context = struct {
    bytes: []const u8,
    allocator: std.mem.Allocator,
    realization: Realization,
    call: *Call,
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
    return T == std.mem.Allocator or T == Realization or T == *Call;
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
    if (T == *Call) return context.call;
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
        .call = supply.call,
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
                .@"union" => result = result ++ &[_][]const u8{
                    if (@hasDecl(T, "role")) T.role else "control",
                },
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
