// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const artifact = @import("../semantic/artifact.zig");
const service = @import("../semantic/service.zig");
const projection = @import("../semantic/projection.zig");
const p = data.program;
const ir = data.activation;
const Id = p.Id;
const Allocator = std.mem.Allocator;

pub const Role = enum(u8) { main, projector, storage, clone_context, clone_rebase };
pub const Error = error{ OutOfMemory, InvalidCallingConvention };

pub fn image(core: *const artifact.Core, role: Role) *const data.program_image.Admitted {
    return if (role == .main) core.program else core.helpers[@backingInt(role) - 1];
}

pub fn encoded(bundle: artifact.Bundle, role: Role) []const u8 {
    return switch (role) {
        .main => bundle.image,
        inline else => |helper| @field(bundle.recovery, @tagName(helper)).image,
    };
}

fn entry(program: ir.Program) ir.Function {
    return program.functions[@intCast(program.roots.entry)];
}

fn parameter(function: ir.Function, i: usize) Id {
    return function.layout.slots[@intCast(function.inputs[i])];
}

fn field(schemas: []const p.Schema, product: Id, at: Id) Error!Id {
    const shape = schemas[@intCast(product)];
    if (shape != .product or at >= shape.product.len) return error.InvalidCallingConvention;
    return shape.product[@intCast(at)];
}

const Pair = struct { left: Id, right: Id };

const Match = struct {
    a: Allocator,
    left: []const p.Schema,
    right: []const p.Schema,
    joined: []usize,
    pending: std.ArrayList(Pair) = .empty,

    fn init(a: Allocator, left: []const p.Schema, right: []const p.Schema) Allocator.Error!Match {
        const count = std.math.add(usize, left.len, right.len) catch return error.OutOfMemory;
        const parents = try a.alloc(usize, count);
        for (parents, 0..) |*parent, i| parent.* = i;
        return .{ .a = a, .left = left, .right = right, .joined = parents };
    }

    fn deinit(self: *Match) void {
        self.a.free(self.joined);
        self.pending.deinit(self.a);
    }

    fn root(self: *Match, id: usize) usize {
        var current = id;
        while (self.joined[current] != current) {
            self.joined[current] = self.joined[self.joined[current]];
            current = self.joined[current];
        }
        return current;
    }

    fn add(self: *Match, left: Id, right: Id) Error!void {
        if (left >= self.left.len or right >= self.right.len) return error.InvalidCallingConvention;
        const l = self.root(@intCast(left));
        const r = self.root(self.left.len + @as(usize, @intCast(right)));
        if (l == r) return;
        self.joined[l] = r;
        try self.pending.append(self.a, .{ .left = left, .right = right });
    }

    fn require(self: *Match, left: Id, right: Id) Error!void {
        try self.add(left, right);
        while (self.pending.pop()) |pair| {
            const l = self.left[@intCast(pair.left)];
            const r = self.right[@intCast(pair.right)];
            if (std.meta.activeTag(l) != std.meta.activeTag(r))
                return error.InvalidCallingConvention;
            switch (l) {
                inline .product, .sum => |children, tag| {
                    const other = @field(r, @tagName(tag));
                    if (children.len != other.len) return error.InvalidCallingConvention;
                    for (children, other) |x, y| try self.add(x, y);
                },
                .seq => |x| try self.add(x, r.seq),
                .array => |x| {
                    if (x.length != r.array.length) return error.InvalidCallingConvention;
                    try self.add(x.element, r.array.element);
                },
                .vector => |x| {
                    if (x.maximum != r.vector.maximum) return error.InvalidCallingConvention;
                    try self.add(x.element, r.vector.element);
                },
                .enumeration => |tags| if (!std.mem.eql(u32, tags, r.enumeration))
                    return error.InvalidCallingConvention,
                .internal => return error.InvalidCallingConvention,
                else => if (!std.meta.eql(l, r)) return error.InvalidCallingConvention,
            }
        }
    }
};

const native = data.schema.native;

fn ShapeSize(comptime description: native.Info) type {
    return struct {
        const count = switch (description) {
            .product, .sum => |Children| sum: {
                var n: usize = 1;
                for (@typeInfo(Children).@"struct".field_types) |Child|
                    n += ShapeSize(Child.contract).count;
                break :sum n;
            },
            .array => |array| 1 + ShapeSize(array.element.contract).count,
            .sequence => |seq| 1 + ShapeSize(seq.element.contract).count,
            else => 1,
        };
    };
}

const schema_count = count: {
    @setEvalBranchQuota(3_000_000);
    var count: usize = 0;
    const types = .{
        service.Initial, projection.State, service.Event, service.Command,
    };
    for (types) |T|
        count += ShapeSize(native.info(T)).count;
    break :count count;
};

const Protocol = struct {
    schemas: [schema_count]p.Schema = undefined,
    keys: [schema_count]type = undefined,
    length: usize = 0,
    initial: Id = 0,
    state: Id = 0,
    event: Id = 0,
    command: Id = 0,

    inline fn add(self: *Protocol, comptime description: data.schema.native.Info) Id {
        const key = ShapeSize(description);
        for (self.keys[0..self.length], 0..) |prior, id| if (prior == key) return id;
        const shape: p.Schema = switch (description) {
            .unit => .unit,
            .boolean => .boolean,
            .integer => |T| @unionInit(p.Schema, @typeName(T), {}),
            .bytes => |bound| if (bound) |n| .{ .bounded_bytes = n } else .bytes,
            .text => |bound| if (bound) |n| .{ .bounded_text = n } else .text,
            .enumeration => |T| .{ .enumeration = &data.schema.native.enumTags(T) },
            .array => |array| .{ .array = .{
                .length = array.length,
                .element = self.add(array.element.contract),
            } },
            .sequence => |seq| blk: {
                const child = self.add(seq.element.contract);
                break :blk if (seq.maximum) |n|
                    .{ .vector = .{ .element = child, .maximum = n } }
                else
                    .{ .seq = child };
            },
            inline .product, .sum => |Children, tag| blk: {
                const fields = @typeInfo(Children).@"struct".field_types;
                var ids: [fields.len]Id = undefined;
                for (fields, &ids) |child, *id| id.* = self.add(child.contract);
                const saved = ids;
                break :blk @unionInit(p.Schema, @tagName(tag), &saved);
            },
        };
        const id = self.length;
        self.keys[id] = key;
        self.schemas[id] = shape;
        self.length += 1;
        return id;
    }
};

const protocol = blk: {
    @setEvalBranchQuota(3_000_000);
    var types: Protocol = .{};
    types.initial = types.add(native.info(service.Initial));
    types.state = types.add(native.info(projection.State));
    types.event = types.add(native.info(service.Event));
    types.command = types.add(native.info(service.Command));
    break :blk .{
        .schemas = types.schemas[0..types.length].*,
        .initial = types.initial,
        .state = types.state,
        .event = types.event,
        .command = types.command,
    };
};

const protocol_schemas: [protocol.schemas.len]p.Schema = protocol.schemas;

pub fn check(a: Allocator, core: *const artifact.Core, role: Role) Error!void {
    const owner = image(core, role);
    const bundle = core.content.value;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(data.program_image.identity_domain);
    hash.update(encoded(bundle, role));
    if (!std.mem.eql(u8, &hash.finalResult(), &owner.identity()))
        return error.InvalidCallingConvention;
    return if (role == .main) checkMain(a, core) else checkHelper(a, core, role);
}

pub fn machineSchema(core: *const artifact.Core) Error!Id {
    const program = core.program.program();
    const index = core.content.value.recovery.layout.service_machine;
    return field(program.schemas, entry(program).result, index);
}

fn checkMain(a: Allocator, core: *const artifact.Core) Error!void {
    const program = core.program.program();
    const function = entry(program);
    const bundle = core.content.value;
    const has_program = artifact.hasProgramArgument(bundle);
    const arity: usize = if (has_program) 2 else 1;
    if (function.inputs.len != arity or !std.mem.eql(Id, function.effects, &.{0}) or
        program.effects.len != 1) return error.InvalidCallingConvention;
    var fixed = try Match.init(a, program.schemas, &protocol_schemas);
    defer fixed.deinit();
    const layout = bundle.recovery.layout;
    const machine = try machineSchema(core);
    const stored = try field(program.schemas, machine, layout.machine_program);
    _ = projection.format(program.schemas, stored, null) catch
        return error.InvalidCallingConvention;
    try fixed.require(parameter(function, arity - 1), protocol.initial);
    const bridge = program.effects[0];
    if (!bridge.external or !std.mem.eql(u8, bridge.identity, service.identity) or
        bridge.result != bundle.manifest.bridge.result or
        bridge.payload != bundle.manifest.bridge.payload) return error.InvalidCallingConvention;
    try fixed.require(bridge.payload, protocol.event);
    try fixed.require(bridge.result, protocol.command);
    var local = try Match.init(a, program.schemas, program.schemas);
    defer local.deinit();
    if (has_program) try local.require(parameter(function, 0), stored);
    for (bundle.recovery.anchors) |anchor| {
        for (anchor.parameters, 0..) |arg, i| if (arg.ordinal != i)
            return error.InvalidCallingConvention;
        const first = anchor.parameters[0].schema;
        switch (anchor.role) {
            .published_service, .committed_service => try local.require(first, function.result),
            .committed_machine, .clone_rebase => try local.require(first, machine),
            .clone_context => try local.require(
                try field(program.schemas, first, layout.clone_machine),
                machine,
            ),
        }
    }
}

fn checkHelper(a: Allocator, core: *const artifact.Core, role: Role) Error!void {
    const program = image(core, role).program();
    const main = core.program.program();
    const function = entry(program);
    const arity: usize = switch (role) {
        .main => unreachable,
        .projector, .storage => 1,
        .clone_context => 2,
        .clone_rebase => 4,
    };
    if (function.inputs.len != arity or function.effects.len != 0 or program.effects.len != 0)
        return error.InvalidCallingConvention;
    if (role == .projector) {
        var fixed = try Match.init(a, program.schemas, &protocol_schemas);
        defer fixed.deinit();
        try fixed.require(function.result, protocol.state);
    } else if (program.schemas[@intCast(function.result)] != .boolean)
        return error.InvalidCallingConvention;
    const recovery = core.content.value.recovery;
    const layout = recovery.layout;
    const machine = try machineSchema(core);
    var relative = try Match.init(a, main.schemas, program.schemas);
    defer relative.deinit();
    const first = parameter(function, 0);
    try relative.require(machine, if (role == .clone_context)
        try field(program.schemas, first, layout.clone_machine)
    else
        first);
    if (role == .clone_context or role == .clone_rebase) {
        if (program.schemas[@intCast(parameter(function, arity - 1))] != .u64)
            return error.InvalidCallingConvention;
        const kind: artifact.Role = if (role == .clone_context) .clone_context else .clone_rebase;
        for (recovery.anchors) |anchor| {
            if (anchor.role != kind) continue;
            if (anchor.parameters.len != arity) return error.InvalidCallingConvention;
            for (anchor.parameters, 0..) |arg, i| try relative.require(arg.schema, parameter(
                function,
                i,
            ));
        }
    }
}

pub fn sameSchema(
    a: Allocator,
    left: []const p.Schema,
    left_root: Id,
    right: []const p.Schema,
    right_root: Id,
) error{OutOfMemory}!bool {
    var matched = try Match.init(a, left, right);
    defer matched.deinit();
    matched.require(left_root, right_root) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidCallingConvention => false,
    };
    return true;
}
