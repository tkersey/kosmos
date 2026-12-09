// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const lower = @import("lower.zig");
const repr = @import("repr.zig");
const verify = @import("verify.zig");
const literals = @import("literals.zig");

pub fn validate(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    compiled: *const lower.Compiled,
    at: *verify.Diagnostic,
) (lower.Error || verify.Error)!verify.Report {
    at.* = .{ .reason = .source };
    const program = admitted.program();
    if (!std.meta.eql(compiled.program, program)) return error.InvalidTranslation;
    var analysis = try admitted.analysis(a);
    defer analysis.deinit();
    var facts = analysis.facts;
    if (compiled.facts.pool.base != facts.pool.base or
        !std.meta.eql(compiled.facts.positions, facts.positions) or
        !std.meta.eql(compiled.facts.live, facts.live)) return error.InvalidTranslation;
    facts.pool = compiled.facts.pool;
    const minimum = admitted.schemaFacts().minimum;
    var catalog = try repr.Catalog.init(a, program.schemas, minimum);
    defer catalog.deinit(a);
    if (!std.meta.eql(compiled.catalog.schemas, program.schemas) or
        !std.meta.eql(compiled.catalog.minimum, minimum) or
        compiled.catalog.layouts.len != catalog.layouts.len) return error.InvalidTranslation;
    for (compiled.catalog.layouts, catalog.layouts) |got, expected| {
        if (!std.meta.eql(got, expected)) return error.InvalidTranslation;
    }
    if (!literals.bound(compiled.prepared_literals.entries, admitted))
        return error.InvalidTranslation;
    return verify.validate(a, .{
        .program = program,
        .catalog = &catalog,
        .facts = facts,
        .image = &compiled.image,
        .anchored = compiled.anchored,
    }, at);
}
