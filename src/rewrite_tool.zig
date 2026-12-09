// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const horos = @import("horos");
const kosmos = @import("root.zig");
const certification = @import("semantic/certification.zig");
const projection = @import("semantic/projection.zig");
const protocol = @import("horos_data").invocation;
const Guest = @import("horos_data").program_image.Admitted;
const Artifact = @import("semantic/trusted.zig").Artifact;
const compiler = @import("semantic/runtime_compiler.zig");
const derived = @import("compiled/w6_setup.zig").derived;
const sha256 = @import("compiled/w6.zig").sha256;
const encodeVerdict = @import("kernel/wire.zig").encodeVerdict;
const Certification = kosmos.Diagnostics.Certification;
const Allocator = std.mem.Allocator;
const Args = []const [:0]const u8;
const Digest = kosmos.Digest;
const Dir = std.Io.Dir;
const eviction_children = 15;

fn guest(a: Allocator, comptime example: anytype) !*Guest {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    var compiled = try horos.program.compile(a, try example(&builder));
    defer compiled.deinit();
    const image = try compiled.encode(a);
    defer a.free(image);
    return Guest.decode(a, image);
}

fn write(
    a: Allocator,
    io: std.Io,
    directory: Dir,
    name: []const u8,
    artifact: *const Artifact,
) !void {
    const bytes = try artifact.encode(a);
    defer a.free(bytes);
    try directory.writeFile(io, .{ .sub_path = name, .data = bytes });
}

fn constantGuest(a: Allocator, value: u8) ![]u8 {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    const result = try builder.scalar(u8);
    const entry = try builder.declare(&.{}, result, &.{}, &.{});
    try builder.define(entry, try builder.pure(try builder.constant(u8, value)));
    const module = builder.module(entry, try builder.scalar(void));
    var compiled = try horos.program.compile(a, module);
    defer compiled.deinit();
    return compiled.encode(a);
}

fn evictionFixtures(
    a: Allocator,
    io: std.Io,
    directory: Dir,
    root: *const Artifact,
    first_path: []const u8,
) !void {
    const first_bytes = try Dir.cwd().readFileAlloc(io, first_path, a, .limited(2 << 20));
    defer a.free(first_bytes);
    var first = try Artifact.init(a, first_bytes, sha256(first_bytes));
    defer first.deinit();
    var exported = try compiler.exportSource(a, &first);
    defer exported.deinit();
    const construction = exported.value.construction orelse return error.MissingWitness;
    const proposal: compiler.Proposal = .{
        .selected = exported.value.selected.module,
        .steps = construction.steps,
    };
    const options: compiler.DeriveOptions = .{
        .horos_package = (try root.bundle()).manifest.compiler.horos_package,
    };
    for (0..eviction_children) |index| {
        const image = try constantGuest(a, @intCast(index));
        defer a.free(image);
        const admitted = try Guest.decode(a, image);
        defer admitted.deinit();
        const bytes = try compiler.derive(a, root, admitted, proposal, options);
        defer a.free(bytes);
        var child = try Artifact.init(a, bytes, sha256(bytes));
        defer child.deinit();
        try compiler.validateAgainst(a, &child, root);
        var buffer: [32]u8 = undefined;
        const guest_name = try std.fmt.bufPrint(&buffer, "constant-{d}.bpi3", .{index});
        try directory.writeFile(io, .{ .sub_path = guest_name, .data = image });
        const child_name = try std.fmt.bufPrint(&buffer, "constant-{d}.kar", .{index});
        try directory.writeFile(io, .{ .sub_path = child_name, .data = bytes });
    }
}

fn packagedRoot(a: Allocator) !Artifact {
    const bytes = @import("packaged_runtime").bytes;
    return Artifact.init(a, bytes, sha256(bytes));
}

fn eviction(a: Allocator, io: std.Io, args: Args) !void {
    if (args.len != 2) return error.InvalidUsage;
    var directory = try Dir.cwd().createDirPathOpen(io, args[0], .{});
    defer directory.close(io);
    var root = try packagedRoot(a);
    defer root.deinit();
    try evictionFixtures(a, io, directory, &root, args[1]);
}

fn children(a: Allocator, io: std.Io, args: Args) !void {
    if (args.len != 1) return error.InvalidUsage;
    var directory = try Dir.cwd().createDirPathOpen(io, args[0], .{});
    defer directory.close(io);
    var root = try packagedRoot(a);
    defer root.deinit();
    const recursive = try guest(a, horos.source.examples.recursive);
    defer recursive.deinit();
    var c1 = try derived(a, &root, recursive);
    defer c1.deinit();
    var c2 = try derived(a, &c1, recursive);
    defer c2.deinit();
    const resource = try guest(a, horos.source.examples.resourceScalar);
    defer resource.deinit();
    var resource_child = try derived(a, &root, resource);
    defer resource_child.deinit();

    try write(a, io, directory, "c1.kar", &c1);
    try write(a, io, directory, "c2.kar", &c2);
    try write(a, io, directory, "resource.kar", &resource_child);
}

const Cursor = union(enum) {
    none,
    save: []const u8,
    restore: struct { path: []const u8, digest: Digest },
};

const Options = struct {
    fuel: u64,
    cursor: Cursor,

    fn parse(args: Args) !Options {
        var fuel: ?u64 = null;
        var cursor: Cursor = .none;
        var index: usize = 0;
        while (index < args.len) {
            const option = args[index];
            index += 1;
            if (index == args.len) return error.InvalidUsage;
            const argument = args[index];
            index += 1;
            if (std.mem.eql(u8, option, "--fuel") and fuel == null) {
                fuel = try std.fmt.parseInt(u64, argument, 10);
            } else if (std.mem.eql(u8, option, "--save") and cursor == .none) {
                cursor = .{ .save = argument };
            } else if (std.mem.eql(u8, option, "--restore") and cursor == .none) {
                if (index == args.len or args[index].len != 64) return error.InvalidUsage;
                var digest: Digest = undefined;
                _ = try std.fmt.hexToBytes(&digest, args[index]);
                index += 1;
                cursor = .{ .restore = .{ .path = argument, .digest = digest } };
            } else return error.InvalidUsage;
        }
        if (fuel == 0 and cursor != .save) return error.InvalidUsage;
        return .{ .fuel = fuel orelse std.math.maxInt(u64), .cursor = cursor };
    }
};

fn readFile(a: Allocator, io: std.Io, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(io, path, a, .unlimited);
}

fn verify(context: *anyopaque, digest: Digest) error{UnauthorizedCapsule}!void {
    const expected: *const Digest = @ptrCast(@alignCast(context));
    if (!std.mem.eql(u8, expected, &digest)) return error.UnauthorizedCapsule;
}

fn open(
    a: Allocator,
    io: std.Io,
    host: *kosmos.Host,
    prepared: kosmos.Prepared,
    record: []const u8,
    cursor: Cursor,
) !Certification.Replay {
    if (cursor != .restore) return Certification.openReplay(host, prepared, a, record);
    const saved = try readFile(a, io, cursor.restore.path);
    defer a.free(saved);
    var expected = cursor.restore.digest;
    return Certification.restoreReplay(host, prepared, a, record, saved, .{
        .context = &expected,
        .verify = verify,
    });
}

fn replay(a: Allocator, io: std.Io, args: Args) ![]u8 {
    if (args.len < 3) return error.InvalidUsage;
    const options = try Options.parse(args[3..]);
    const capacity: kosmos.Host.Capacities = .{ .runtime = 1, .prepared = 1, .resident = 0 };
    const host = try Certification.createHost(a, capacity, 1);
    defer host.destroy() catch |err| @panic(@errorName(err));
    const artifact = try readFile(a, io, args[1]);
    defer a.free(artifact);
    const runtime = try host.admitRuntime(a, artifact, certification.digest(artifact));
    defer host.releaseRuntime(runtime) catch |err| @panic(@errorName(err));
    const image = try readFile(a, io, args[0]);
    defer a.free(image);
    const prepared = try host.prepareWithRuntime(a, image, runtime, .{});
    defer host.releasePrepared(prepared) catch |err| @panic(@errorName(err));
    const record = try readFile(a, io, args[2]);
    defer a.free(record);
    const job = try open(a, io, host, prepared, record, options.cursor);
    defer Certification.abandonReplay(host, job) catch |err| @panic(@errorName(err));

    var slice = try Certification.advanceReplay(host, job, options.fuel, null);
    while (slice.verdict == null) {
        if (options.cursor == .save) {
            const bytes = try Certification.saveReplay(host, job, a);
            defer a.free(bytes);
            const path = options.cursor.save;
            var file = try Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
            defer file.deinit(io);
            try file.file.writeStreamingAll(io, bytes);
            try file.replace(io);
            break;
        }
        slice = try Certification.advanceReplay(host, job, options.fuel, null);
    }
    return encodeVerdict(a, slice.verdict);
}

const Mutation = enum { end, outcome, reply, lost, v2 };
const RecordV2 = struct {
    contract: []const u8,
    key: certification.Key,
    pair: ?certification.Pair,
    start: ?[]const u8,
    expected: @FieldType(certification.Record, "expected"),
    reply: @FieldType(certification.Record, "reply"),
    view: bool,
    transitions: u64,
    steps: []const certification.Step,
    end: ?Digest,
    open: bool,
    lost: bool,
    compiled: u64,
};

fn encodeV2(a: Allocator, record: certification.Record) ![]u8 {
    var old: RecordV2 = undefined;
    inline for (comptime std.meta.fieldNames(RecordV2)) |name| {
        if (comptime std.mem.eql(u8, name, "end")) {
            old.end = if (record.end) |end| switch (end) {
                .checkpoint => |digest| digest,
                .terminal => null,
            } else null;
        } else @field(old, name) = @field(record, name);
    }
    old.contract = "kosmos.certification/2";
    return projection.encode(RecordV2, a, old);
}

fn mutateReply(a: Allocator, step: *certification.Step) !bool {
    const control = switch (step.input) {
        .publish => |*input| &input.control,
        .begin => |*input| &input.control,
        .pump => return false,
    };
    if (control.* != .reply) return false;
    var decoded = try protocol.decode(protocol.Result, a, control.reply);
    defer decoded.deinit();
    if (decoded.value.value.len == 0) return false;
    const payload = try a.dupe(u8, decoded.value.value);
    defer a.free(payload);
    payload[0] ^= 1;
    control.* = .{ .reply = try protocol.encodeOwned(protocol.Result, a, .{
        .request_identity = decoded.value.request_identity,
        .value = payload,
    }) };
    return true;
}

fn mutate(a: Allocator, io: std.Io, args: Args) ![]u8 {
    if (args.len != 2) return error.InvalidUsage;
    const mutation = std.meta.stringToEnum(Mutation, args[0]) orelse return error.InvalidUsage;
    const bytes = try readFile(a, io, args[1]);
    defer a.free(bytes);
    var decoded = try certification.read(a, bytes);
    defer decoded.deinit();
    const arena = decoded.arena.allocator();
    var record = decoded.value;
    switch (mutation) {
        .v2 => return encodeV2(a, record),
        .lost => record.lost = true,
        .end => switch (record.end orelse return error.NoEnd) {
            .checkpoint => record.end.?.checkpoint[0] ^= 1,
            .terminal => record.end.?.terminal.result[0] ^= 1,
        },
        .reply, .outcome => {
            const steps = try arena.dupe(certification.Step, record.steps);
            record.steps = steps;
            for (steps) |*step| {
                if (mutation == .reply) {
                    if (try mutateReply(arena, step)) break;
                } else if (step.result == .published) {
                    step.result.published.outcome[0] ^= 1;
                    break;
                }
            } else return error.NoMatchingStep;
        },
    }
    return projection.encode(certification.Record, a, record);
}

const Command = enum { children, eviction, replay, mutate };

fn output(a: Allocator, io: std.Io, bytes: []u8) !void {
    defer a.free(bytes);
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
}

fn run(init: std.process.Init) !void {
    const args = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (args.len == 0) return error.InvalidUsage;
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.InvalidUsage;
    const a = init.gpa;
    switch (command) {
        .children => try children(a, init.io, args[1..]),
        .eviction => try eviction(a, init.io, args[1..]),
        .replay => try output(a, init.io, try replay(a, init.io, args[1..])),
        .mutate => try output(a, init.io, try mutate(a, init.io, args[1..])),
    }
}

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        const cause = @import("boundary/errors.zig").refusal();
        if (cause.len == 0) {
            std.debug.print("{s}\n", .{@errorName(err)});
        } else {
            std.debug.print("{s} ({s})\n", .{ @errorName(err), cause });
        }
        return 1;
    };
    return 0;
}
