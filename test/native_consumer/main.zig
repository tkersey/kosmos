//! A source-package consumer of the actual public native module.
const std = @import("std");
const kosmos = @import("kosmos");
pub fn main(init: std.process.Init) !void {
    const host = try kosmos.Host.create(init.gpa, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    const prepared = try host.prepare(init.gpa, @embedFile("image"), kosmos.default_realization);
    const resident = try host.start(prepared, init.gpa, &.{});
    const published = try host.publish(resident, .{ .encoded = init.gpa }, .none, .{});
    const outcome = published.outcome.encoded;
    defer init.gpa.free(outcome);
    try host.close(resident);
    const value = [_]u8{ 0x20, 8, 0, 0, 0, 0, 0, 0 };
    if (!std.mem.endsWith(u8, outcome, &value)) return error.UnexpectedValue;
}
