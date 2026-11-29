// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const source = @import("horos").source;
const Id = data.program.Id;
const seed = @embedFile("../../test/direct/cleanup-disposal-owned.json");

pub const Action = enum { dispose, fail, resume_value, inject, reinstall, shallow_fail };
pub const Pause = enum { none, yields, request };

pub fn generate(a: std.mem.Allocator, action: Action, pause: Pause) ![]u8 {
    var b = source.Builder.init(a);
    defer b.deinit();
    const baseline = try std.json.parseFromSliceLeaky(source.Module, b.allocator(), seed, .{});
    const fields = .{
        "schemas",   "constants", "effects", "handlers",  "resources",
        "variables", "values",    "terms",   "functions",
    };
    inline for (fields) |field|
        try @field(b, field).appendSlice(b.allocator(), @field(baseline, field));
    b.region_count = baseline.region_count;
    const writer_id = for (b.handlers.items, 0..) |handler, index| {
        const op = b.effects.items[handler.clauses[0].effect];
        if (std.mem.eql(u8, op.identity, "example/cleanup-owner-writer")) break index;
    } else return error.MissingWriter;
    const writer = &b.handlers.items[writer_id];
    const clause = writer.clauses[0];
    const body = b.functions.items[clause.function].body.?;
    const branch = b.terms.items[b.terms.items[body].bind.next].conditional;
    const resume_value = b.terms.items[branch.when_false].resume_value;
    const state = try b.reference(b.parameter(clause.function, 0));
    const message = try b.reference(b.parameter(clause.function, 1));
    const continuation = switch (action) {
        .reinstall, .shallow_fail => try reinstall(&b, writer_id, branch.when_false, state),
        else => branch.when_false,
    };
    var replacement = switch (action) {
        .dispose => branch.when_true,
        .fail, .shallow_fail => try b.term(.{ .fail = try b.constant(void, {}) }),
        .resume_value => try yieldAfterResume(&b, writer.answer, continuation),
        .reinstall => continuation,
        .inject => try injection(&b, resume_value.resumption),
    };
    replacement = switch (pause) {
        .none => replacement,
        .yields => try b.term(.{ .yield_then = try b.term(.{ .yield_then = replacement }) }),
        .request => try requestBefore(&b, baseline, message, replacement),
    };
    const updated = try b.term(.{ .conditional = .{
        .condition = branch.condition,
        .when_true = replacement,
        .when_false = continuation,
    } });
    const entry = b.terms.items[body].bind;
    const clause_body = try b.bind(entry.variable, entry.value, updated);
    b.functions.items[clause.function].body = clause_body;
    var compiled = try source.lower(a, b.module(baseline.entry, baseline.failure));
    defer compiled.deinit();
    return compiled.encode(a);
}

fn yieldAfterResume(b: *source.Builder, schema: Id, resume_term: Id) !Id {
    const answer = try b.variable(schema);
    const result = try b.pure(try b.reference(answer));
    return b.bind(answer, resume_term, try b.term(.{ .yield_then = result }));
}

fn injection(b: *source.Builder, token: Id) !Id {
    const unit = try b.scalar(void);
    const computation = try b.schema(.{ .internal = .{ .computation = .{
        .parameters = &.{},
        .result = unit,
    } } });
    const thunk = try b.declare(&.{}, unit, &.{}, &.{});
    try b.define(thunk, try b.pure(try b.constant(void, {})));
    return b.term(.{ .resume_computation = .{
        .resumption = token,
        .computation = try b.lambda(thunk, computation),
    } });
}

fn reinstall(b: *source.Builder, writer_id: Id, resumed: Id, state: Id) !Id {
    const writer = &b.handlers.items[writer_id];
    const clause = writer.clauses[0];
    const signature = &b.schemas.items[clause.resumption].internal.resumption;
    writer.mode = .shallow;
    signature.mode = .shallow;
    signature.answer = writer.input;
    signature.effects = try b.allocator().dupe(Id, &.{clause.effect});
    const region = b.schemas.items[writer.state[0]].internal.cell.region;
    signature.owned_regions = try b.allocator().dupe(Id, &.{region});
    const previous = b.terms.items[resumed].resume_value;
    const term = try b.term(.{ .resume_with = .{
        .resumption = previous.resumption,
        .argument = previous.argument,
        .handler = writer_id,
        .state = &.{state},
    } });
    b.terms.items[resumed] = b.terms.items[term];
    return term;
}

fn appendEffect(b: *source.Builder, row: []const Id, effect: Id) ![]const Id {
    return std.mem.concat(b.allocator(), Id, &.{ row, &.{effect} });
}

fn requestBefore(b: *source.Builder, base: source.Module, payload: Id, next: Id) !Id {
    const unit = try b.scalar(void);
    const effect = try b.effect(.{
        .identity = "fuzz/finalize",
        .payload = try b.scalar(u64),
        .result = unit,
    });
    for (b.functions.items[0..base.functions.len]) |*f|
        f.effects = try appendEffect(b, f.effects, effect);
    for (b.handlers.items) |*h| h.effects = try appendEffect(b, h.effects, effect);
    for (b.schemas.items[0..base.schemas.len]) |*shape| {
        if (shape.* != .internal) continue;
        switch (shape.internal) {
            .computation => |*c| c.effects = try appendEffect(b, c.effects, effect),
            .resumption => |*r| {
                r.effects = try appendEffect(b, r.effects, effect);
                if (r.mode == .shallow) r.escaping = try appendEffect(b, r.escaping, effect);
            },
            else => {},
        }
    }
    return b.bind(try b.variable(unit), try b.term(.{ .perform = .{
        .effect = effect,
        .payload = payload,
    } }), next);
}
