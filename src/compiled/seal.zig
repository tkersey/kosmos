// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const kci = @import("kci.zig");
const lower = @import("lower.zig");
const Role = @import("role_contracts.zig").Role;
const Digest = [32]u8;

const Stream = struct {
    hash: std.crypto.hash.sha2.Sha256 = .init(.{}),
    pending: [4096]u8 = undefined,
    used: usize = 0,

    fn flush(self: *Stream) void {
        self.hash.update(self.pending[0..self.used]);
        self.used = 0;
    }

    fn number(self: *Stream, comptime T: type, n: T) void {
        if (self.used + @sizeOf(T) > self.pending.len) self.flush();
        std.mem.writeInt(T, self.pending[self.used..][0..@sizeOf(T)], n, .little);
        self.used += @sizeOf(T);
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

fn Fields(comptime T: type) type {
    return struct {
        fn write(out: *Stream, value: T) void {
            switch (@typeInfo(T)) {
                .int => out.number(T, value),
                .bool => out.number(u8, @intFromBool(value)),
                .@"enum" => out.number(u32, @intCast(@backingInt(value))),
                .@"struct" => |s| inline for (s.field_names) |field| {
                    Fields(@FieldType(T, field)).write(out, @field(value, field));
                },
                else => @compileError("unframed KCI field " ++ @typeName(T)),
            }
        }
    };
}

pub fn image(
    role: Role,
    identity: Digest,
    admitted_bytes: []const u8,
    compiled: *const lower.Compiled,
) Digest {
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
            for (field) |value| Fields(@TypeOf(value)).write(&out, value);
        } else Fields(@TypeOf(field)).write(&out, field);
    }
    return out.finish();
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
