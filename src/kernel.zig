// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const kosmos = @import("root.zig");
const errors = @import("boundary/errors.zig");
const serials = @import("boundary/serials.zig");
const invocation = @import("interpreter_v2/invocation.zig");
const Arena = @import("interpreter_v2/arena.zig").Arena;
const Budget = @import("interpreter_v2/allocation_budget.zig").Budget;
const options = @import("kernel_options");
const abi = @import("kernel/abi.zig");
const wire = @import("kernel/wire.zig");
const Host = kosmos.Host;
pub const panic = std.debug.no_panic;
const realization: wire.Realization = if (@hasDecl(options, "realization"))
    std.meta.stringToEnum(wire.Realization, options.realization) orelse
        @compileError("invalid kernel realization")
else
    @field(wire.Realization, @tagName(kosmos.default_realization));
const capacities: Host.Capacities = .{ .prepared = 16, .resident = 64, .runtime = 0 };

// The allowance is a logical limit, not an eager reservation. Larger workloads
// obtain physical pages through Workspace.grow under the same allocation budget.
var initial_working: [@min(options.working_capacity, 1 << 20)]u8 align(16) = undefined;
var envelope: [256]u8 = undefined;
var rejection: []const u8 = "";
var refusal: []const u8 = "";
var workspace: Arena = undefined;
var heap: Pages = .{};
var input_budget: Budget = undefined;
var working_budget: Budget = undefined;
var output_budget: Budget = undefined;
var input: []u8 = &.{};
var input_ready: ?usize = null;
var owned_output: ?[]u8 = null;
var output: []const u8 = &.{};
var checkpoint: ?[]const u8 = null;
var instance: u64 = 0;
var host: *Host = undefined;
var issued: u64 = 0;
var allowance: ?u64 = null;
var remainder: u64 = 0;
var work: u64 = 0;
var busy = false;
extern var __heap_base: u8;

pub fn kosmos_abi_version() callconv(.c) u32 {
    return abi.version;
}
pub fn kosmos_input_ptr() callconv(.c) u32 {
    return if (input.len == 0) 0 else @intCast(@intFromPtr(input.ptr));
}
pub fn kosmos_input_capacity() callconv(.c) u64 {
    return input.len;
}
pub fn kosmos_output_ptr() callconv(.c) u32 {
    return if (output.len == 0) 0 else @intCast(@intFromPtr(output.ptr));
}
pub fn kosmos_output_len() callconv(.c) u64 {
    return output.len;
}
pub fn kosmos_error_ptr() callconv(.c) u32 {
    return if (rejection.len == 0) 0 else @intCast(@intFromPtr(rejection.ptr));
}
pub fn kosmos_error_len() callconv(.c) u64 {
    return rejection.len;
}
pub fn kosmos_refusal_ptr() callconv(.c) u32 {
    return if (refusal.len == 0) 0 else @intCast(@intFromPtr(refusal.ptr));
}
pub fn kosmos_refusal_len() callconv(.c) u64 {
    return refusal.len;
}
pub fn kosmos_handle() callconv(.c) u64 {
    return issued;
}
pub fn kosmos_fingerprint() callconv(.c) u64 {
    return wire.fingerprint(checkpoint orelse return 0);
}
pub fn kosmos_working_live() callconv(.c) u64 {
    return if (instance == 0) 0 else working_budget.live;
}
pub fn kosmos_working_peak() callconv(.c) u64 {
    return if (instance == 0) 0 else working_budget.peak;
}
pub fn kosmos_remainder() callconv(.c) u64 {
    return remainder;
}
pub fn kosmos_work() callconv(.c) u64 {
    return work;
}

pub fn kosmos_initialize(identity: u64) callconv(.c) u32 {
    checkpoint = null;
    refusal = "";
    if (instance != 0 or identity == 0) return reject("InvalidInstance");
    heap.cursor = @intFromPtr(&__heap_base);
    workspace = Arena.init(&initial_working);
    workspace.grow_context = &heap;
    workspace.grow_with_demand = Pages.grow;
    input_budget = .{ .parent = workspace.allocator(), .limit = options.input_capacity };
    working_budget = .{
        .parent = workspace.allocator(),
        .limit = options.working_capacity,
        .discard_backing_refusal = Pages.discardRefusal,
    };
    output_budget = .{ .parent = workspace.allocator(), .limit = options.output_capacity };
    host = @import("boundary/host.zig").createHost(
        Host,
        workspace.allocator(),
        working_budget.allocator(),
        capacities,
        0,
    ) catch return reject("InvalidCapacity");
    serials.seed(identity);
    instance = identity;
    return 0;
}

fn clearOutput() void {
    if (owned_output) |bytes| output_budget.allocator().free(bytes);
    owned_output = null;
    output = &.{};
    rejection = "";
    issued = 0;
}
fn enter(identity: u64) bool {
    checkpoint = null;
    refusal = "";
    if (busy) {
        _ = reject("Busy");
        return false;
    }
    if (instance == 0 or instance != identity) {
        _ = reject("InvalidInstance");
        return false;
    }
    busy = true;
    clearOutput();
    input_budget.resetObservation();
    working_budget.resetObservation();
    output_budget.resetObservation();
    workspace.growth_demand = .{};
    return true;
}
fn takeInput(length: u64) ![]const u8 {
    const ready = input_ready orelse return error.InputNotPrepared;
    input_ready = null;
    if (length != ready or length > input.len) return error.InvalidInputLength;
    return input[0..@intCast(length)];
}
fn publish(bytes: []u8) u32 {
    owned_output = bytes;
    output = bytes;
    return 0;
}

pub fn kosmos_set_limits(
    identity: u64,
    input_limit: u64,
    working_limit: u64,
    output_limit: u64,
) callconv(.c) u32 {
    if (!enter(identity)) return 2;
    defer busy = false;
    if (input_limit > std.math.maxInt(usize) or
        working_limit > std.math.maxInt(usize) or output_limit > std.math.maxInt(usize) or
        working_limit < working_budget.live) return reject("InvalidCapacity");
    input_budget.allocator().free(input);
    input = &.{};
    input_ready = null;
    input_budget.limit = @intCast(input_limit);
    working_budget.limit = @intCast(working_limit);
    output_budget.limit = @intCast(output_limit);
    return 0;
}
pub fn kosmos_prepare_input(identity: u64, length: u64) callconv(.c) u32 {
    if (!enter(identity)) return 2;
    defer busy = false;
    input_ready = null;
    if (length > std.math.maxInt(usize)) return reject("InvalidInputLength");
    if (length > input.len) {
        input_budget.allocator().free(input);
        input = &.{};
        input = input_budget.allocator().alloc(u8, @intCast(length)) catch return capacity();
    }
    input_ready = @intCast(length);
    return 0;
}
pub fn kosmos_prepare_allowance(identity: u64, amount: u64) callconv(.c) u32 {
    if (!enter(identity)) return 2;
    defer busy = false;
    allowance = amount;
    return 0;
}
fn meter() ?u64 {
    const granted = allowance;
    allowance = null;
    remainder = granted orelse 0;
    work = 0;
    return granted;
}
pub fn kosmos_invoke(identity: u64, length: u64) callconv(.c) u32 {
    if (!enter(identity)) return 2;
    defer busy = false;
    _ = meter();
    const bytes = takeInput(length) catch |err| return reject(@errorName(err));
    const root = @import("root");
    const probing = @hasDecl(root, "one_shot_probe");
    return publish(errors.stable(invocation.invokePackaged(
        working_budget.allocator(),
        output_budget.allocator(),
        bytes,
        if (probing) root.one_shot_probe.selected else realization,
        if (probing) &root.one_shot_probe else {},
    )) catch |err| return refused(err));
}

fn dispatch(comptime operation: []const u8, values: anytype) u32 {
    if (!enter(values[0])) return 2;
    defer busy = false;
    var metered: wire.Call = .{ .objects = working_budget.allocator(), .allowance = meter() };
    defer {
        work = metered.work;
        if (metered.allowance != null) remainder = metered.remaining orelse remainder;
    }
    const bytes: []const u8 = if (comptime wire.stages(operation))
        takeInput(values[values.len - 1]) catch |err| return reject(@errorName(err))
    else
        &.{};
    const arguments = errors.stable(wire.arguments(operation, host, values, bytes, .{
        .objects = working_budget.allocator(),
        .results = output_budget.allocator(),
        .realization = realization,
        .call = &metered,
    })) catch |err| return refused(err);
    const call = @field(wire.Operations, operation);
    const result = @call(.auto, call, arguments) catch |err| return refused(err);
    checkpoint = metered.checkpoint;
    return deliver(result);
}
fn deliver(result: anytype) u32 {
    const Result = @TypeOf(result);
    if (comptime Result == void) return 0;
    if (comptime Result == []u8) return publish(result);
    comptime std.debug.assert(wire.handle(Result));
    issued = @backingInt(result);
    std.debug.assert(issued != 0);
    return 0;
}
fn Export(comptime operation: []const u8) type {
    const W = wire.Parameters(operation);
    return switch (W.len) {
        2 => struct {
            fn call(a: W[0], b: W[1]) callconv(.c) u32 {
                return dispatch(operation, .{ a, b });
            }
        },
        3 => struct {
            fn call(a: W[0], b: W[1], c: W[2]) callconv(.c) u32 {
                return dispatch(operation, .{ a, b, c });
            }
        },
        4 => struct {
            fn call(a: W[0], b: W[1], c: W[2], d: W[3]) callconv(.c) u32 {
                return dispatch(operation, .{ a, b, c, d });
            }
        },
        5 => struct {
            fn call(a: W[0], b: W[1], c: W[2], d: W[3], e: W[4]) callconv(.c) u32 {
                return dispatch(operation, .{ a, b, c, d, e });
            }
        },
        7 => struct {
            fn call(
                a: W[0],
                b: W[1],
                c: W[2],
                d: W[3],
                e: W[4],
                f: W[5],
                g: W[6],
            ) callconv(.c) u32 {
                return dispatch(operation, .{ a, b, c, d, e, f, g });
            }
        },
        else => @compileError("no export arity for " ++ operation),
    };
}

fn reject(message: []const u8) u32 {
    output = &.{};
    issued = 0;
    rejection = message;
    return 2;
}
fn refused(err: kosmos.Error) u32 {
    refusal = kosmos.Diagnostics.refusal();
    return switch (err) {
        error.OutOfMemory, error.Capacity => capacity(),
        else => reject(@errorName(err)),
    };
}
fn capacity() u32 {
    const required: protocol.Capacity = if (workspace.growth_demand.required != 0) .{
        .arena = .memory,
        .memory_pages = .{
            .bytes = @max(workspace.growth_demand.required, @wasmMemorySize(0)),
            .provenance = .lower_bound,
        },
    } else if (input_budget.failed) .{
        .arena = .input,
        .input = .{ .bytes = input_budget.required, .provenance = .lower_bound },
    } else if (output_budget.failed) .{
        .arena = .output,
        .output = .{ .bytes = output_budget.required, .provenance = .exact },
    } else .{
        .arena = .working,
        .working = if (working_budget.failed) .{
            .bytes = working_budget.required,
            .provenance = .lower_bound,
        } else .{},
    };
    var empty: [0]u8 = .{};
    var allocator = std.heap.FixedBufferAllocator.init(&empty);
    output = protocol.encode(
        protocol.Outcome,
        allocator.allocator(),
        .{ .needs_capacity = required },
        &envelope,
    ) catch return reject("CapacityEnvelopeUnavailable");
    return 1;
}

const Pages = struct {
    cursor: usize = 0,
    fn discardRefusal() void {
        workspace.growth_demand.discard();
    }
    fn grow(context: *anyopaque, minimum: usize, demand_pages: *u64) ?[]u8 {
        const self: *Pages = @ptrCast(@alignCast(context));
        const start = (@as(u64, self.cursor) + 15) & ~@as(u64, 15);
        const length = (@as(u64, minimum) + 65535) & ~@as(u64, 65535);
        const end = start + length;
        const pages = (end + 65535) / 65536;
        if (end > std.math.maxInt(usize) or (pages > @wasmMemorySize(0) and @wasmMemoryGrow(
            0,
            @intCast(pages - @wasmMemorySize(0)),
        ) == -1)) {
            demand_pages.* = pages;
            return null;
        }
        self.cursor = @intCast(end);
        const pointer: [*]u8 = @ptrFromInt(@as(usize, @intCast(start)));
        return pointer[0..@intCast(length)];
    }
};

comptime {
    for (abi.fixed) |entry| {
        const function = &@field(@This(), "kosmos_" ++ entry.name["world_".len..]);
        if (@TypeOf(function.*) != entry.Signature)
            @compileError(entry.name ++ " differs from its declared signature");
        @export(function, .{ .name = entry.name });
    }
    for (abi.operations) |operation| {
        @export(&Export(operation).call, .{ .name = abi.exportName(operation) });
    }
}
