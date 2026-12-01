const std = @import("std");
const source = @import("horos").source;
const compiler = @import("compiler.zig");
const Allocator = std.mem.Allocator;
const Module = source.ast.Module;
const Bundle = compiler.SourceBundle;
const assert = std.debug.assert;

pub const alignment: std.mem.Alignment = .@"16";
pub const Block = []align(alignment.toByteUnits()) u8;

const Task = struct {
    address: *anyopaque,
    apply: *const fn (*Walker, *anyopaque) Allocator.Error!void,
};

const Walker = struct {
    work: Allocator,
    pending: std.ArrayList(Task) = .empty,
    used: usize = 0,
    block: ?Block,

    fn deinit(self: *Walker) void {
        self.pending.deinit(self.work);
        self.* = undefined;
    }

    fn enqueue(self: *Walker, comptime T: type, address: *const T) Allocator.Error!void {
        if (comptime !owned(T)) return;
        try self.pending.append(self.work, .{
            .address = @ptrCast(@constCast(address)),
            .apply = Visit(T).apply,
        });
    }

    fn place(self: *Walker, comptime T: type, count: usize) Allocator.Error!?[]T {
        comptime assert(@alignOf(T) <= alignment.toByteUnits());
        const start = std.mem.alignForward(usize, self.used, @alignOf(T));
        const bytes = std.math.mul(usize, @sizeOf(T), count) catch return error.OutOfMemory;
        self.used = std.math.add(usize, start, bytes) catch return error.OutOfMemory;
        const block = self.block orelse return null;
        assert(self.used <= block.len);
        const first: [*]T = @ptrCast(@alignCast(block.ptr + start));
        return first[0..count];
    }

    fn run(self: *Walker) Allocator.Error!void {
        while (self.pending.pop()) |task| try task.apply(self, task.address);
    }
};

fn owned(comptime T: type) bool {
    @setEvalBranchQuota(owned_visits_max * 64);
    comptime var pending: [owned_depth_max]type = undefined;
    comptime var count: usize = 1;
    pending[0] = T;
    inline for (0..owned_visits_max) |_| {
        if (count == 0) return false;
        count -= 1;
        switch (@typeInfo(pending[count])) {
            .pointer => |pointer| {
                if (pointer.size != .slice) @compileError("compact sources hold only slices");
                return true;
            },
            .@"struct" => |info| inline for (info.field_types) |Field| {
                pending[count] = Field;
                count += 1;
            },
            .@"union" => |info| inline for (info.field_types) |Field| {
                pending[count] = Field;
                count += 1;
            },
            .optional => |optional| {
                pending[count] = optional.child;
                count += 1;
            },
            .array => |array| {
                pending[count] = array.child;
                count += 1;
            },
            else => {},
        }
    }
    @compileError("compact source type exceeds its walk bound: " ++ @typeName(T));
}

const owned_depth_max = 256;
const owned_visits_max = 1024;

fn Visit(comptime T: type) type {
    return struct {
        fn apply(walker: *Walker, address: *anyopaque) Allocator.Error!void {
            const value: *T = @ptrCast(@alignCast(address));
            switch (@typeInfo(T)) {
                .pointer => |pointer| try slice(pointer.child, walker, value),
                .@"struct" => |info| inline for (info.field_names) |name| {
                    try walker.enqueue(@FieldType(T, name), &@field(value.*, name));
                },
                .@"union" => switch (value.*) {
                    inline else => |*payload| try walker.enqueue(@TypeOf(payload.*), payload),
                },
                .optional => |optional| if (value.*) |*present| {
                    try walker.enqueue(optional.child, present);
                },
                .array => |array| for (value) |*element| try walker.enqueue(array.child, element),
                else => comptime unreachable,
            }
        }

        fn slice(comptime Element: type, walker: *Walker, value: *T) Allocator.Error!void {
            const placed = try walker.place(Element, value.len);
            if (placed) |elements| {
                @memcpy(elements, value.*);
                value.* = elements;
            }
            if (comptime owned(Element))
                for (value.*) |*element| try walker.enqueue(Element, element);
        }
    };
}

const slot_count = 7;
const Slots = [slot_count]?*Module;
const Shares = [slot_count]?usize;

fn slots(value: *Bundle) Slots {
    var result: Slots = .{
        &value.generic.module,
        &value.selected.module,
        &value.helpers[0].source.module,
        &value.helpers[1].source.module,
        &value.helpers[2].source.module,
        &value.helpers[3].source.module,
        null,
    };
    if (value.evidence.derivation) |*derivation| result[slot_count - 1] = &derivation.residual;
    return result;
}

fn sameStorage(left: Module, right: Module) bool {
    inline for (@typeInfo(Module).@"struct".field_names) |name| {
        if (comptime @typeInfo(@FieldType(Module, name)) == .pointer) {
            const first = @field(left, name);
            const second = @field(right, name);
            if (first.ptr != second.ptr or first.len != second.len) return false;
        }
    }
    return true;
}

fn blank(target: *Module) void {
    inline for (@typeInfo(Module).@"struct".field_names) |name| {
        if (comptime @typeInfo(@FieldType(Module, name)) == .pointer) @field(target, name) = &.{};
    }
}

fn adopt(target: *Module, storage: Module) void {
    inline for (@typeInfo(Module).@"struct".field_names) |name| {
        if (comptime @typeInfo(@FieldType(Module, name)) == .pointer)
            @field(target, name) = @field(storage, name);
    }
}

fn share(value: *Bundle) Shares {
    const modules = slots(value);
    var shares: Shares = @splat(null);
    for (modules, 0..) |candidate, index| {
        const module = candidate orelse continue;
        for (modules[0..index], shares[0..index], 0..) |earlier, shared, owner| {
            const primary = earlier orelse continue;
            if (shared != null or !sameStorage(module.*, primary.*)) continue;
            shares[index] = owner;
            blank(module);
            break;
        }
    }
    return shares;
}

fn restore(value: *Bundle, shares: Shares) void {
    const modules = slots(value);
    for (modules, shares) |candidate, shared| {
        const owner = shared orelse continue;
        adopt(candidate.?, modules[owner].?.*);
    }
}

pub fn measure(work: Allocator, value: Bundle) Allocator.Error!usize {
    var shallow = value;
    _ = share(&shallow);
    var walker: Walker = .{ .work = work, .block = null };
    defer walker.deinit();
    try walker.enqueue(Bundle, &shallow);
    try walker.run();
    return walker.used;
}

pub fn copy(work: Allocator, value: Bundle, block: Block) Allocator.Error!Bundle {
    var output = value;
    const shares = share(&output);
    var walker: Walker = .{ .work = work, .block = block };
    defer walker.deinit();
    try walker.enqueue(Bundle, &output);
    try walker.run();
    assert(walker.used == block.len);
    restore(&output, shares);
    return output;
}

pub fn owning(a: Allocator, value: Bundle) Allocator.Error!Bundle {
    const size = try measure(a, value);
    const block = try a.alignedAlloc(u8, alignment, size);
    errdefer a.free(block);
    return copy(a, value, block);
}

pub fn measureValue(comptime T: type, work: Allocator, value: T) Allocator.Error!usize {
    var shallow = value;
    var walker: Walker = .{ .work = work, .block = null };
    defer walker.deinit();
    try walker.enqueue(T, &shallow);
    try walker.run();
    return walker.used;
}

pub fn copyValue(comptime T: type, work: Allocator, value: T, block: Block) Allocator.Error!T {
    var output = value;
    var walker: Walker = .{ .work = work, .block = block };
    defer walker.deinit();
    try walker.enqueue(T, &output);
    try walker.run();
    assert(walker.used == block.len);
    return output;
}
