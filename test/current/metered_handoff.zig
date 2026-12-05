const std = @import("std");
const probe = @import("probe");

pub fn main(init: std.process.Init) !void {
    const sample = try probe.emitHandoff(init.gpa);
    defer init.gpa.free(sample.capsule);
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    try output.interface.writeAll(&probe.compilerDigest());
    try output.interface.writeAll(&sample.expected);
    try output.interface.writeAll(sample.capsule);
    try output.interface.flush();
}
