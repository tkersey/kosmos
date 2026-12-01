// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const w6 = @import("compiled/w6.zig");
const setup = @import("compiled/w6_setup.zig");
const workloads = @import("semantic_workloads.zig");
const session = @import("semantic/session.zig");
const measure = @import("rewrite_measure.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Command = enum { generate, sample, replay, refusal };

const Description = struct {
    name: Bytes,
    guest: Bytes,
    initial: Bytes,
    restore: bool,
    replies: []const Bytes,
    cuts: []const u64,
    quantum: u64 = w6.quantum,
    issuer: u64 = 1,
    checkpoint: enum { inline_state } = .inline_state,
    capture: enum { every_cut } = .every_cut,
    kar: Bytes,
    sha256: Bytes = "",
};

const DescriptionFile = struct { workloads: []const Description };
const fixtures = [_]Description{
    .{
        .name = "agent-turn replay",
        .guest = "agent-turn.bpi3",
        .initial = "agent-turn.pst3",
        .restore = true,
        .replies = &.{ "0.ers3", "1.ers3", "2.ers3" },
        .cuts = &.{ 256, 256, 95, 13, 256, 252, 256, 256, 256, 256, 168 },
        .kar = "agent-turn.kar",
    },
    .{
        .name = "short-turn benchmark",
        .guest = "short-turn.bpi3",
        .initial = "short-turn.args",
        .restore = false,
        .replies = &.{},
        .cuts = &.{97},
        .kar = "short-turn.kar",
    },
};

fn write(dir: Io.Dir, io: Io, name: Bytes, bytes: Bytes) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes });
}

fn generate(a: Allocator, io: Io, path: Bytes) !void {
    var dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{});
    defer dir.close(io);
    var parent = try session.builtin(a);
    defer parent.deinit();
    var descriptions = fixtures;
    var digests: [fixtures.len][64]u8 = undefined;
    for (&descriptions, &digests) |*item, *digest| {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const guest = if (item.restore) w6.image else try workloads.image(temp, .scalar_chain);
        const initial = if (item.restore) w6.state else try workloads.arguments(
            temp,
            .scalar_chain,
            0,
        );
        const admitted = try data.program_image.Admitted.decode(a, guest);
        defer admitted.deinit();
        var child = try setup.derived(a, &parent, admitted);
        defer child.deinit();
        const kar = try child.encode(temp);
        digest.* = std.fmt.bytesToHex(try child.identity(), .lower);
        if (!std.mem.eql(u8, digest, &std.fmt.bytesToHex(w6.sha256(kar), .lower)))
            return error.DigestMismatch;
        item.sha256 = digest;
        try write(dir, io, item.kar, kar);
        try write(dir, io, item.guest, guest);
        try write(dir, io, item.initial, initial);
        for (item.replies, 0..) |name, i| try write(dir, io, name, w6.replies[i]);
    }
    const json = try std.json.Stringify.valueAlloc(a, DescriptionFile{
        .workloads = &descriptions,
    }, .{ .whitespace = .indent_2 });
    defer a.free(json);
    try write(dir, io, "inputs.json", json);
}

fn load(dir: Io.Dir, a: Allocator, io: Io, path: Bytes) !Bytes {
    return dir.readFileAlloc(io, path, a, .limited(64 << 20));
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.ExpectedCommand;
    const command = std.meta.stringToEnum(Command, args[1]) orelse return error.UnknownCommand;
    const cwd = Io.Dir.cwd();
    if (command == .generate and args.len == 3) return generate(init.gpa, init.io, args[2]);
    if (command == .refusal and args.len == 4) return @import("rewrite_refusal.zig").native(
        init.gpa,
        init.io,
        try load(cwd, arena, init.io, args[2]),
        try load(cwd, arena, init.io, args[3]),
    );
    if (!((command == .sample and args.len == 5) or (command == .replay and args.len == 6)))
        return error.InvalidArguments;
    const raw = try load(cwd, arena, init.io, args[3]);
    const file = try std.json.parseFromSliceLeaky(DescriptionFile, arena, raw, .{});
    const index = try std.fmt.parseInt(usize, args[4], 10);
    if (index >= file.workloads.len) return error.InvalidIndex;
    var dir = try cwd.openDir(init.io, args[2], .{});
    defer dir.close(init.io);
    var input = file.workloads[index];
    const kar = try load(dir, arena, init.io, input.kar);
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(w6.sha256(kar), .lower), input.sha256))
        return error.DigestMismatch;
    input.guest = try load(dir, arena, init.io, input.guest);
    input.initial = try load(dir, arena, init.io, input.initial);
    const replies = try arena.alloc(Bytes, input.replies.len);
    for (input.replies, replies) |name, *bytes| bytes.* = try load(dir, arena, init.io, name);
    input.replies = replies;
    if (command == .sample) return measure.sample(init.gpa, init.io, input, kar);
    return measure.replay(init.gpa, init.io, input, kar, args[5]);
}
