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
    address: [*]u8,
    remaining: usize,
    stride: usize,
    apply: *const fn (*Walker, *anyopaque) Allocator.Error!void,
};

const local_tasks = 32;

const Walker = struct {
    work: Allocator,
    pending: []Task,
    count: usize = 0,
    used: usize = 0,
    block: ?Block,

    fn grow(self: *Walker) Allocator.Error!void {
        const capacity = std.math.mul(usize, self.pending.len, 2) catch return error.OutOfMemory;
        const fresh = try self.work.alloc(Task, capacity);
        @memcpy(fresh[0..self.count], self.pending);
        if (self.pending.len > local_tasks) self.work.free(self.pending);
        self.pending = fresh;
    }

    fn enqueue(self: *Walker, comptime T: type, address: *const T) Allocator.Error!void {
        try self.range(T, @ptrCast(address), 1);
    }

    fn range(
        self: *Walker,
        comptime T: type,
        first: [*]const T,
        length: usize,
    ) Allocator.Error!void {
        if (comptime !owned(T)) return;
        if (length == 0) return;
        if (self.count == self.pending.len) try self.grow();
        self.pending[self.count] = .{
            .address = @ptrCast(@constCast(first)),
            .remaining = length,
            .stride = @sizeOf(T),
            .apply = Visit(T).apply,
        };
        self.count += 1;
    }

    fn place(self: *Walker, comptime T: type, count: usize) Allocator.Error!?[]T {
        comptime assert(@alignOf(T) <= alignment.toByteUnits());
        const rounded = std.math.add(usize, self.used, @alignOf(T) - 1) catch
            return error.OutOfMemory;
        const start = std.mem.alignBackward(usize, rounded, @alignOf(T));
        const bytes = std.math.mul(usize, @sizeOf(T), count) catch return error.OutOfMemory;
        self.used = std.math.add(usize, start, bytes) catch return error.OutOfMemory;
        const block = self.block orelse return null;
        assert(self.used <= block.len);
        const first: [*]T = @ptrCast(@alignCast(block.ptr + start));
        return first[0..count];
    }

    fn run(self: *Walker) Allocator.Error!void {
        while (self.count != 0) {
            const cursor = &self.pending[self.count - 1];
            const task = cursor.*;
            if (task.remaining == 1) {
                self.count -= 1;
            } else {
                cursor.remaining -= 1;
                cursor.address += task.stride;
            }
            try task.apply(self, task.address);
        }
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
                .array => |array| try walker.range(array.child, value, array.len),
                else => comptime unreachable,
            }
        }

        fn slice(comptime Element: type, walker: *Walker, value: *T) Allocator.Error!void {
            const placed = try walker.place(Element, value.len);
            if (placed) |elements| {
                @memcpy(elements, value.*);
                value.* = elements;
            }
            try walker.range(Element, value.ptr, value.len);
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
    return measureValue(Bundle, work, shallow);
}

pub fn copy(work: Allocator, value: Bundle, block: Block) Allocator.Error!Bundle {
    var output = value;
    const shares = share(&output);
    output = try copyValue(Bundle, work, output, block);
    restore(&output, shares);
    return output;
}

pub fn owning(a: Allocator, value: Bundle) Allocator.Error!Bundle {
    const size = try measure(a, value);
    const block = try a.alignedAlloc(u8, alignment, size);
    errdefer a.free(block);
    return copy(a, value, block);
}

fn walk(comptime T: type, work: Allocator, value: *T, block: ?Block) Allocator.Error!usize {
    var stack: [local_tasks]Task = undefined;
    var walker: Walker = .{ .work = work, .pending = &stack, .block = block };
    defer if (walker.pending.len > local_tasks) work.free(walker.pending);
    try walker.enqueue(T, value);
    try walker.run();
    return walker.used;
}

pub fn measureValue(comptime T: type, work: Allocator, value: T) Allocator.Error!usize {
    var shallow = value;
    return walk(T, work, &shallow, null);
}

pub fn copyValue(comptime T: type, work: Allocator, value: T, block: Block) Allocator.Error!T {
    var output = value;
    const size = try walk(T, work, &output, block);
    assert(size == block.len);
    return output;
}
