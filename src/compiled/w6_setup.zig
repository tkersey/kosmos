// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const w6 = @import("w6.zig");
const boundary = @import("../boundary/host.zig");
const trusted = @import("../semantic/trusted.zig");
const projection = @import("../semantic/projection.zig");
const compiler = @import("../semantic/runtime_compiler.zig");
const transformation = @import("../semantic/transformation.zig");
const base = @import("../base/session.zig");
const source = @import("horos").source;
const Origin = struct { root: [32]u8, states: [2][]const u8 };
const arguments_hash = "a54900d1afda251d28ae9115b12738415f3360688d9a7136d4be442177b92d7e";

fn initialArguments(state: data.process_state.State) ![]const u8 {
    if (state.blobs.len != 1) return error.WrongArguments;
    const bytes = state.blobs[0].bytes;
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(w6.sha256(bytes), .lower), arguments_hash))
        return error.WrongArguments;
    return bytes;
}

pub fn start(
    a: std.mem.Allocator,
    host: *w6.Public.Host,
    root: [32]u8,
    initial: []const u8,
) !Origin {
    const prepared = try w6.prepareLane(host, a, w6.image, .base);
    defer host.releasePrepared(prepared) catch @panic("W6 base preparation");
    var saved = try data.state_image.decodeGraph(a, w6.state);
    defer saved.deinit();
    const resident = try host.start(prepared, a, try initialArguments(saved.state));
    defer host.discardResident(resident) catch @panic("W6 base resident");
    const physical = try w6.Public.Diagnostics.physical(host, resident);
    if (physical.executor != .base) return error.WrongExecutor;
    const binding = try host.runtimeBinding(resident);
    if (!std.mem.eql(u8, &root, &binding.artifact.digest)) return error.WrongOrigin;
    const first = try host.checkpoint(resident, a);
    errdefer a.free(first);
    if (!std.mem.eql(u8, first, initial)) return error.WrongStartingCut;
    const published = try host.publish(
        resident,
        .{ .encoded = a },
        .none,
        .{ .quantum = w6.quantum, .checkpoint = .receipt },
    );
    defer a.free(published.outcome.encoded);
    const receipt = published.checkpoint orelse return error.MissingCheckpoint;
    errdefer a.free(receipt.state);
    if (published.guest_work != w6.quantum or std.mem.eql(u8, first, receipt.state))
        return error.WrongSecondCut;
    return .{ .root = root, .states = .{ first, receipt.state } };
}

pub fn advance(
    a: std.mem.Allocator,
    io: std.Io,
    host: *w6.Public.Host,
    resident: boundary.Resident,
    next: []const u8,
    outcome: []const u8,
) !u64 {
    const start_time = std.Io.Clock.awake.now(io);
    const published = try host.publish(
        resident,
        .{ .encoded = a },
        .none,
        .{ .quantum = w6.quantum, .checkpoint = .receipt },
    );
    const end_time = std.Io.Clock.awake.now(io);
    defer a.free(published.outcome.encoded);
    const receipt = published.checkpoint orelse return error.MissingCheckpoint;
    defer a.free(receipt.state);
    if (published.guest_work != w6.quantum or !std.mem.eql(u8, outcome, published.outcome.encoded))
        return error.WrongOutcome;
    if (!std.mem.eql(u8, next, receipt.state))
        return error.WrongCheckpoint;
    return @intCast(start_time.durationTo(end_time).nanoseconds);
}

pub fn derived(
    a: std.mem.Allocator,
    parent: *const trusted.Artifact,
    guest: *const data.program_image.Admitted,
) !trusted.Artifact {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();
    var exported = try compiler.exportSource(temp, parent);
    defer exported.deinit();
    var builder = source.Builder.init(temp);
    defer builder.deinit();
    var lowered = try source.lower(temp, try transformation.scalar(&builder));
    defer lowered.deinit();
    const image = try temp.alloc(u8, try data.program_image.encodedLength(lowered.program));
    _ = try lowered.encode(temp, image);
    var prepared = try base.Prepared.init(temp, image);
    defer prepared.deinit();
    const input = try projection.encode(transformation.Input, temp, .{
        .module = exported.value.selected.module,
        .edits_max = 1,
    });
    var session = try base.Session.start(a, &prepared, input, .{});
    defer session.deinit();
    const outcome = try session.run(null);
    if (outcome != .completed) return error.MissingWitness;
    var proposal = try projection.decode(compiler.RecordProposal, temp, try session.bytes(
        &outcome.completed,
    ));
    defer proposal.deinit();
    if (proposal.value.steps.len != 1 or proposal.value.steps[0].rule != .scalar)
        return error.MissingWitness;
    const bundle = try parent.bundle();
    const bytes = try compiler.deriveRecord(a, parent, guest, proposal.value, .{
        .horos_package = bundle.manifest.compiler.horos_package,
    });
    defer a.free(bytes);
    var candidate = try trusted.Artifact.init(a, bytes, w6.sha256(bytes));
    errdefer candidate.deinit();
    try compiler.validateAgainst(a, &candidate, parent);
    const lineage = (try candidate.bundle()).lineage orelse return error.MissingWitness;
    if (!std.mem.eql(u8, &lineage.root, &(try parent.identity())) or
        !std.mem.eql(u8, &lineage.parent, &(try parent.identity())) or
        !std.mem.eql(u8, &(try candidate.guest()).?, &guest.identity())) return error.WrongOrigin;
    return candidate;
}

test "W6 setup reconstructs both cuts on the bound root and refuses wrong origins" {
    const a = std.testing.allocator;
    const host = try w6.Public.Host.create(a, .{ .prepared = 2, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("W6 setup test");
    const root = w6.sha256(@import("packaged_runtime").bytes);
    var changed = root;
    changed[0] ^= 1;
    try std.testing.expectError(error.WrongOrigin, start(a, host, changed, w6.state));
    try std.testing.expectError(error.WrongStartingCut, start(a, host, root, &.{}));
    const origin = try start(a, host, root, w6.state);
    defer for (origin.states) |state| a.free(state);
    try std.testing.expectEqual(root, origin.root);
    try std.testing.expectEqualSlices(u8, w6.state, origin.states[0]);
    try std.testing.expect(!std.mem.eql(u8, origin.states[0], origin.states[1]));
}

fn changeCountdown(outer: *base.Session, bundle: trusted.Artifact.Bundle) !void {
    const pending = try outer.request();
    const frame = try outer.frames.get(pending.continuation.id);
    const reader = try outer.frames.slots.reader(frame.view);
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const Values = @import("../interpreter_v2/values.zig").Values;
    var values: Values = .{
        .allocator = scratch.allocator(),
        .schemas = outer.program.schemas,
        .store = &outer.store,
        .aggregate_storage = .structured,
    };
    for (bundle.recovery.anchors) |anchor| {
        if (anchor.role != .published_service or anchor.function != frame.function) continue;
        const slot: usize = @intCast(anchor.parameters[0].slot);
        const current = try reader.at(slot);
        const fields = (try values.split(current)).fields;
        if (bundle.recovery.layout.service_machine != 0 or fields.len != 2 or
            values.schemas[@intCast(fields[1].schema)] != .u64) return error.WrongLayout;
        const prior = std.mem.readInt(u64, &fields[1].body.scalar, .little);
        const replacement = Values.natural(fields[1].schema, prior ^ 1);
        const updated = try values.aggregate(current.schema, .{
            .fields = &.{ fields[0], replacement },
        });
        return outer.frames.slots.set(frame.view, slot, updated);
    }
    return error.MissingAnchor;
}

test "a changed private countdown preserves the W6 guest cut and changes the outer state" {
    const a = std.testing.allocator;
    const core = @import("../semantic/session.zig");
    var shared = try core.Prepared.initRealization(a, w6.image, .core);
    defer shared.deinit();
    var pair = try w6.Pair.init(a, &shared);
    defer pair.deinit();
    try pair.pump();
    const original_outer = try pair.reference.outer.checkpoint(a);
    defer a.free(original_outer);
    const original_guest = try pair.reference.checkpoint(a);
    defer a.free(original_guest);
    try changeCountdown(&pair.reference.outer.base, try shared.runtime.bundle());
    const next_outer = try pair.reference.outer.checkpoint(a);
    defer a.free(next_outer);
    const next_guest = try pair.reference.checkpoint(a);
    defer a.free(next_guest);
    try std.testing.expect(!std.mem.eql(u8, original_outer, next_outer));
    try std.testing.expectEqualSlices(u8, original_guest, next_guest);
}

fn shortBlockImage(a: std.mem.Allocator) ![]u8 {
    const instructions: [5]data.activation.Instruction = .{
        .{ .opcode = .constant, .destination = 0 },
        .{ .opcode = .move, .destination = 1, .operands = &.{0} },
        .{ .opcode = .move, .destination = 2, .operands = &.{1} },
        .{ .opcode = .move, .destination = 3, .operands = &.{2} },
        .{ .opcode = .move, .destination = 4, .operands = &.{3} },
    };
    const program: data.activation.Program = .{
        .roots = .{ .entry = 0, .result = 1, .failure = 0 },
        .schemas = &.{ .unit, .u8 },
        .constants = &.{.{ .schema = 1, .bytes = &.{42} }},
        .effects = &.{},
        .functions = &.{.{
            .entry = 0,
            .inputs = &.{},
            .result = 1,
            .layout = .{ .slots = &.{ 1, 1, 1, 1, 1 } },
        }},
        .blocks = &.{
            .{ .function = 0, .instructions = instructions[0..2], .terminator = .{
                .jump = .{ .block = 1, .assignments = &.{} },
            } },
            .{ .function = 0, .instructions = instructions[2..], .terminator = .{
                .return_value = 4,
            } },
        },
    };
    const bytes = try a.alloc(u8, try data.program_image.encodedLength(program));
    errdefer a.free(bytes);
    _ = try data.program_image.encode(a, program, bytes);
    return bytes;
}

test "a five-unit base grant reaches the middle of the second of two short blocks" {
    const a = std.testing.allocator;
    const image = try shortBlockImage(a);
    defer a.free(image);
    var prepared = try base.Prepared.init(a, image);
    defer prepared.deinit();
    var session = try base.Session.start(a, &prepared, &.{}, .{});
    defer session.deinit();
    try std.testing.expect(try session.run(5) == .progressed);
    try std.testing.expectEqual(5, session.transitions);
    const saved = try session.checkpoint(a);
    defer a.free(saved);
    var restored = try base.Session.restore(a, &prepared, saved, .{});
    defer restored.deinit();
    try std.testing.expect(try restored.run(1) == .progressed);
    const result = try restored.run(1);
    try std.testing.expect(result == .completed);
    try std.testing.expectEqualSlices(u8, &.{42}, try restored.bytes(&result.completed));
}
