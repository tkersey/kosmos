// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const code = @import("compiled/code.zig");
const lower = @import("compiled/lower.zig");
const alterations = @import("compiled/plan_alterations.zig");
var altered_role: code.Role = .main;
var alteration: alterations.Alteration = .constant;
var altered: u32 = 0;

comptime {
    _ = @import("kernel_rewrite_probe.zig");
}

fn alter(role: code.Role, compiled: *lower.Compiled) void {
    if (role != altered_role) return;
    if (alterations.apply(alteration, compiled)) altered += 1;
}

export fn probe_alter(role: u32, mutation: u32) u32 {
    const roles = std.enums.values(code.Role);
    if (role >= roles.len) return 0;
    alteration = std.enums.fromInt(alterations.Alteration, mutation) orelse return 0;
    altered_role = roles[role];
    altered = 0;
    code.Test.alter = alter;
    return 1;
}

export fn probe_altered() u32 {
    return altered;
}
