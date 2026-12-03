// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const natives = @import("natives.zig");
const Role = @import("role_contracts.zig").Role;
const Digest = [32]u8;

pub const Sealed = struct { plan: Digest, code: Digest };

const Stream = struct {
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    pending: [buffer_size]u8 = undefined,
    used: usize = 0,

    const buffer_size = 4096;

    fn flush(self: *Stream) void {
        self.hash.update(self.pending[0..self.used]);
        self.used = 0;
    }

    fn number(self: *Stream, comptime T: type, n: T) void {
        if (self.used + @sizeOf(T) > self.pending.len) self.flush();
        std.mem.writeInt(T, self.pending[self.used..][0..@sizeOf(T)], n, .little);
        self.used += @sizeOf(T);
    }

    fn rows(self: *Stream, comptime T: type, values: []const T) void {
        const Row = Fields(T);
        comptime std.debug.assert(Row.width > 0 and Row.width <= buffer_size);
        var rest = values;
        while (rest.len != 0) {
            if (self.used + Row.width > self.pending.len) self.flush();
            const n = @min(rest.len, (self.pending.len - self.used) / Row.width);
            const end = self.used + n * Row.width;
            var offset = self.used;
            for (rest[0..n]) |value| {
                Row.write(self.pending[offset..][0..Row.width], value);
                offset += Row.width;
            }
            self.used = end;
            rest = rest[n..];
        }
    }

    fn frame(self: *Stream, bytes: []const u8) void {
        self.number(u64, bytes.len);
        self.flush();
        self.hash.update(bytes);
    }

    fn finish(self: *Stream) Digest {
        self.flush();
        return self.hash.finalResult();
    }
};

fn derived(comptime T: type, comptime name: []const u8) bool {
    if (T == kci.Operand) return std.mem.eql(u8, name, "dup");
    return @FieldType(T, name) == kci.Handler;
}

fn Fields(comptime T: type) type {
    return struct {
        const width = switch (@typeInfo(T)) {
            .int => @sizeOf(T),
            .bool => 1,
            .@"enum" => 4,
            .@"struct" => |s| sum: {
                var size: usize = 0;
                for (s.field_names) |name| {
                    if (!derived(T, name)) size += Fields(@FieldType(T, name)).width;
                }
                break :sum size;
            },
            else => @compileError("unframed KCI field " ++ @typeName(T)),
        };

        inline fn write(bytes: *[width]u8, value: T) void {
            switch (@typeInfo(T)) {
                .int => std.mem.writeInt(T, bytes, value, .little),
                .bool => bytes[0] = @intFromBool(value),
                .@"enum" => std.mem.writeInt(u32, bytes, @intCast(@backingInt(value)), .little),
                .@"struct" => |s| {
                    comptime var at = 0;
                    inline for (s.field_names) |name| {
                        if (comptime derived(T, name)) continue;
                        const Field = Fields(@FieldType(T, name));
                        Field.write(bytes[at..][0..Field.width], @field(value, name));
                        at += Field.width;
                    }
                },
                else => unreachable,
            }
        }
    };
}

pub fn image(
    role: Role,
    identity: Digest,
    admitted_bytes: []const u8,
    compiled: *const lower.Compiled,
) Sealed {
    var out: Stream = .{};
    out.frame(@tagName(role));
    out.frame(&identity);
    out.frame(admitted_bytes);
    const translation = compiled.image;
    inline for (@typeInfo(kci.Image).@"struct".field_names) |name| {
        const field = @field(translation, name);
        if (comptime std.mem.eql(u8, name, "sources")) {
            out.number(u64, field.len);
            for (compiled.program.blocks, 0..) |block, b| {
                if (compiled.facts.live[b].len == 0) continue;
                for (0..block.instructions.len) |i| {
                    out.number(u32, @intCast(b));
                    out.number(u32, @intCast(i));
                }
            }
        } else if (@typeInfo(@TypeOf(field)) == .pointer) {
            out.number(u64, field.len);
            out.rows(@typeInfo(@TypeOf(field)).pointer.child, field);
        } else out.number(@TypeOf(field), field);
    }
    if (!natives.seam or compiled.natives.bindings.len == 0) {
        const digest = out.finish();
        return .{ .plan = digest, .code = digest };
    }
    var planned = out;
    const plan = planned.finish();
    const bindings = compiled.natives.bindings;
    out.frame("natives");
    out.number(u64, bindings.len);
    for (bindings) |binding| {
        out.number(u32, binding.function);
        out.number(u8, @backingInt(binding.kind));
        for (binding.cost) |cost| out.number(u64, cost);
        for (binding.parameters) |parameter| out.number(u32, parameter);
    }
    return .{ .plan = plan, .code = out.finish() };
}

pub fn artifact(identity: Digest, images: [5]Digest) Digest {
    var out: Stream = .{};
    out.frame("kosmos.checked-plan/1");
    out.frame(&identity);
    out.number(u64, images.len);
    for (std.enums.values(Role), images) |role, digest| {
        out.frame(@tagName(role));
        out.frame(&digest);
    }
    return out.finish();
}
