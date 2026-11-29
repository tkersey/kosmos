//! A source-package consumer of the actual public native module.
const std = @import("std");
const kosmos = @import("kosmos");
const horos = @import("horos");
const protocol = @import("horos_data").invocation;

pub fn main(init: std.process.Init) !void {
    comptime std.debug.assert(protocol.Control == kosmos.Control);
    const host = try kosmos.Host.create(init.gpa, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    const image = @embedFile("image");
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const interpretation = try kosmos.Analysis.interpretation(arena.allocator(), image, null);
    var lowered = try horos.program.compile(init.gpa, interpretation);
    defer lowered.deinit();
    const selected = if (@import("selection").candidate_core) .core else kosmos.default_realization;
    const prepared = try host.prepare(init.gpa, image, selected);
    const resident = try host.start(prepared, init.gpa, &.{}, null).result;
    const published = try host.publish(resident, .{ .encoded = init.gpa }, .none, .{}).result;
    const outcome = published.outcome.encoded;
    defer init.gpa.free(outcome);
    try host.close(resident);
    const value = [_]u8{ 0x20, 8, 0, 0, 0, 0, 0, 0 };
    var decoded = try protocol.decode(protocol.Outcome, init.gpa, outcome);
    defer decoded.deinit();
    if (decoded.value != .completed or !std.mem.eql(u8, decoded.value.completed, &value))
        return error.UnexpectedValue;
}
