// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const artifact = @import("../semantic/artifact.zig");
const code_module = @import("code.zig");
const lower = @import("lower.zig");
const tables = @import("tables.zig");
const plan = @import("ahead_plan.zig");

pub const compact: std.zon.stringify.SerializeOptions = .{
    .whitespace = false,
    .emit_strings_as_containers = true,
    .emit_default_optional_fields = false,
};

pub const Error = error{ Usage, NameHashMismatch, InvalidTranslation, MissingProjector };

pub fn named(bytes: []const u8, name: []const u8) bool {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), name);
}

pub const Role = struct {
    derived: plan.Derived,
    layouts: tables.Layouts,

    pub fn init(allocator: std.mem.Allocator, compiled: *const lower.Compiled) !Role {
        return .{
            .derived = try plan.Derived.of(allocator, compiled),
            .layouts = try plan.layouts(allocator, compiled),
        };
    }

    pub fn of(self: *const Role, compiled: *const lower.Compiled) tables.Tables {
        return plan.tablesOf(compiled, self.layouts, &self.derived);
    }
};

pub fn emit(allocator: std.mem.Allocator, bytes: []const u8, out: *std.Io.Writer) !void {
    @setEvalBranchQuota(100_000);
    var admitted = try artifact.Admitted.init(allocator, bytes, artifact.digest(bytes));
    defer admitted.deinit();
    var refusal: ?code_module.Refusal = null;
    const code = try code_module.Code.create(allocator, admitted.core.?, &refusal) orelse
        return error.InvalidTranslation;
    defer code.release();
    const projector = code.roleImage(.projector) orelse return error.MissingProjector;
    const primary = try Role.init(allocator, code.main);
    const helper = try Role.init(allocator, projector);
    const entry: tables.Entry = .{
        .artifact = code.artifact orelse return error.InvalidTranslation,
        .plan = code.plan_digest,
        .main = primary.of(code.main),
        .projector = helper.of(projector),
    };
    try std.zon.stringify.serialize(entry, compact, out);
}
