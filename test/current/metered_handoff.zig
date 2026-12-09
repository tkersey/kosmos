const std = @import("std");
const probe = @import("probe");

pub fn main(init: std.process.Init) !void {
    const sample = try probe.emitHandoff(init.gpa);
    defer init.gpa.free(sample.capsule);
    const root = try probe.loopingProjector(init.gpa);
    defer init.gpa.free(root);
    const refusal = try probe.authoredRefusal(init.gpa, root);
    if (refusal.work != refusal.bound) return error.AuthoredRefusalWork;
    var buffer: [4096]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buffer);
    try output.interface.writeAll(&probe.compilerDigest());
    try output.interface.writeAll(&sample.expected);
    try output.interface.writeInt(u64, refusal.work, .little);
    try output.interface.writeInt(u64, refusal.bound, .little);
    try output.interface.writeInt(u64, sample.capsule.len, .little);
    try output.interface.writeAll(sample.capsule);
    try output.interface.writeAll(root);
    try output.interface.flush();
}
