const std = @import("std");
const horos = @import("horos");
const Guest = @import("horos_data").program_image.Admitted;
const Artifact = @import("semantic/trusted.zig").Artifact;
const derived = @import("compiled/w6_setup.zig").derived;

fn guest(a: std.mem.Allocator, comptime example: anytype) !*Guest {
    var builder = horos.source.Builder.init(a);
    defer builder.deinit();
    var compiled = try horos.program.compile(a, try example(&builder));
    defer compiled.deinit();
    const image = try compiled.encode(a);
    defer a.free(image);
    return Guest.decode(a, image);
}

fn write(
    a: std.mem.Allocator,
    io: std.Io,
    directory: std.Io.Dir,
    name: []const u8,
    artifact: *const Artifact,
) !void {
    const bytes = try artifact.encode(a);
    defer a.free(bytes);
    try directory.writeFile(io, .{ .sub_path = name, .data = bytes });
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var args = try init.minimal.args.iterateAllocator(a);
    defer args.deinit();
    _ = args.skip();
    const path = args.next() orelse return error.MissingDirectory;
    var directory = try std.Io.Dir.cwd().createDirPathOpen(init.io, path, .{});
    defer directory.close(init.io);

    const bytes = @import("packaged_runtime").bytes;
    var root = try Artifact.init(a, bytes, @import("compiled/w6.zig").sha256(bytes));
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

    try write(a, init.io, directory, "c1.kar", &c1);
    try write(a, init.io, directory, "c2.kar", &c2);
    try write(a, init.io, directory, "resource.kar", &resource_child);
}
