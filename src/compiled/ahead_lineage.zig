// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const packaged = @import("../semantic_packaged.zig");
const generate = @import("ahead_generate.zig");
const backend = if (@import("kosmos_selection").checked)
    @import("../semantic/recovery_compiler.zig")
else
    @import("../semantic/runtime_compiler.zig");

pub const Error = error{OldCore};

pub fn prove(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    name: []const u8,
    core: []const u8,
) !void {
    if (!generate.named(bytes, name)) return generate.Error.NameHashMismatch;
    var entry = try trusted.Artifact.init(allocator, bytes, artifact.digest(bytes));
    defer entry.deinit();
    const root = try entry.approvedRoot();
    if (!std.mem.eql(u8, &root, &artifact.digest(core))) return Error.OldCore;
    if ((try entry.bundle()).lineage == null) return;
    try backend.validateWithPolicy(allocator, &entry, .{ .horos_package = packaged.horos_package });
}
