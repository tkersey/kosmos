const std = @import("std");
const data = @import("horos_data");
const checked = @import("horos_recovery").data;
const spec = @import("semantic/recovery_specialization.zig");
const compiler = @import("semantic/recovery_compiler.zig");
const artifact = @import("semantic/artifact.zig");
const trusted = @import("semantic/trusted.zig");
const records = @import("semantic/recovery_records.zig");
const packaged = @import("semantic_packaged.zig");
const a = std.testing.allocator;
const superseded_horos_package = "horos-8.0.1-flclaJaVVgC6MoQyrPCu39bQWT4ffTRnDxam33dMB2hI";

fn admitted(bundle: artifact.Bundle) !trusted.Artifact {
    const bytes = try artifact.encode(a, bundle);
    defer a.free(bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

fn rejects(bundle: artifact.Bundle, expected: anyerror) !void {
    var actual = try admitted(bundle);
    defer actual.deinit();
    try std.testing.expectError(expected, compiler.validate(a, &actual));
}

fn checkIdentity(bundle: artifact.Bundle) !void {
    var changed = bundle;
    changed.manifest.compiler.horos_package = superseded_horos_package;
    try rejects(changed, error.UnsupportedSource);
    changed = bundle;
    changed.manifest.compiler.zig = "0.17.0";
    try rejects(changed, error.UnsupportedSource);
    changed = bundle;
    changed.manifest.source = @import("semantic/source_identity.zig").digest();
    try rejects(changed, error.UnsupportedSource);
    changed = bundle;
    changed.guest = artifact.digest("different admitted guest");
    try rejects(changed, error.InvalidRealization);
}

fn checkContext(bundle: artifact.Bundle) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var reader: checked.wire.Reader = .{ .input = bundle.evidence };
    var capacity = compiler.recovery_limits.lowering_bytes;
    var evidence = try checked.record.readBounded(
        compiler.RecoveryEvidence,
        &reader,
        arena.allocator(),
        &capacity,
    );
    try reader.finish();
    var changed = bundle;
    var submitted = evidence.derivation orelse return error.MissingDerivation;
    submitted.request.context.compiler_policy = artifact.digest(artifact.build_policy);
    evidence.derivation = submitted;
    changed.evidence = try records.encode(arena.allocator(), evidence);
    try rejects(changed, error.InvalidRealization);
}

fn checkVerifierWork(bundle: artifact.Bundle, proof: compiler.RecoveryDerivation) !void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const Definition = @import("semantic/compiler.zig").SourceDefinition;
    var definition = try Definition.init(a, true, bundle.hooks);
    defer definition.deinit();
    const original = try records.module(scratch.allocator(), definition.module());
    const limits = compiler.recovery_limits;
    const guest = bundle.guest.?;
    const known = proof.request.arguments[0].known.bytes;
    var budget = limits.source_work;
    try spec.validateGuest(a, guest, known, limits.lowering_bytes, &budget);
    const guest_cost = limits.source_work - budget;
    budget = guest_cost - 1;
    try std.testing.expectError(error.RelationLimit, spec.validateGuest(
        a,
        guest,
        known,
        limits.lowering_bytes,
        &budget,
    ));
    budget = guest_cost;
    try std.testing.expectError(error.Capacity, spec.validateGuest(a, guest, known, 1, &budget));
    const scratch_bytes = 1024 * 1024;
    budget = limits.source_work;
    try spec.validateGuest(a, guest, known, scratch_bytes, &budget);
    budget = limits.source_work;
    try std.testing.expectError(
        error.Capacity,
        spec.validate(a, &definition, original, proof, bundle, scratch_bytes, &budget),
    );
    var guest_left = guest_cost;
    _ = try @import("semantic/projection.zig").format(
        original.schemas,
        definition.machine.program,
        &guest_left,
    );
    try std.testing.expectError(
        error.RelationLimit,
        spec.validateGuest(a, guest, known, limits.lowering_bytes, &guest_left),
    );
    var work = guest_cost;
    try std.testing.expectError(
        error.RelationLimit,
        spec.validate(a, &definition, original, proof, bundle, limits.lowering_bytes, &work),
    );
    try std.testing.expectEqual(guest_left, work);
}

fn checkHostEvidenceLimit(bundle: artifact.Bundle) !void {
    const limits = compiler.recovery_limits;
    const count = @max(limits.evidence_bytes, limits.structural_evidence_bytes) + 1;
    const payload = try a.alloc(u8, count);
    defer a.free(payload);
    @memset(payload, 0);
    const evidence = try records.encode(a, @as([]const u8, payload));
    defer a.free(evidence);
    var oversized = bundle;
    oversized.evidence = evidence;
    const bytes = try artifact.encode(a, oversized);
    defer a.free(bytes);
    const api = @import("boundary/surface.zig").Surface(compiler);
    const host = try api.Host.create(a, .{ .prepared = 0, .resident = 0, .runtime = 1 });
    defer host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    const handle = try host.admitRuntime(a, bytes, artifact.digest(bytes));
    try std.testing.expectError(error.Limit, host.validateRuntime(handle, a, .{}));
    try std.testing.expectEqualStrings("ScalarFieldLimit", api.Diagnostics.refusal());
}

fn checkEvidenceLimits(bundle: artifact.Bundle) !void {
    const limits = compiler.recovery_limits;
    var exact: u64 = bundle.evidence.len;
    var decoded = try records.decodeEvidence(a, bundle.evidence, true, limits, &exact);
    defer decoded.deinit();
    try std.testing.expectEqual(0, exact);
    const proof = decoded.value.derivation.?;
    try std.testing.expectEqual(1, proof.request.policy.keys_per_function);
    try std.testing.expectEqual(limits.source_work + 1, proof.request.policy.work);
    try checkVerifierWork(bundle, proof);
    const encoded = try records.encodeEvidence(a, a, decoded.value, limits);
    defer a.free(encoded);
    try std.testing.expectEqualSlices(u8, bundle.evidence, encoded);
    var smaller = limits;
    smaller.lowering_bytes = encoded.len - 1;
    var remaining = limits.source_work;
    try std.testing.expectError(error.Capacity, records.decodeEvidence(
        a,
        bundle.evidence,
        true,
        smaller,
        &remaining,
    ));
    try std.testing.expectError(
        error.Capacity,
        records.encodeEvidence(a, a, decoded.value, smaller),
    );
}

fn hintedGuestImage() ![]u8 {
    const plain = try @import("semantic/test_support.zig").guestImage();
    defer a.free(plain);
    const guest = try data.program_image.Admitted.decode(a, plain);
    defer guest.deinit();
    return data.program_image.encodeAlloc(a, .{
        .program = guest.program(),
        .hints = &.{.{ .function = 0, .slot = 0, .kind = .residual }},
    });
}

test "specialized scalar recovery binds the guest compiler package and residual context" {
    const image = try hintedGuestImage();
    defer a.free(image);
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    try std.testing.expectError(error.Capacity, spec.projectGuest(a, guest, 1));
    const projected = try spec.projectGuest(a, guest, compiler.recovery_limits.lowering_bytes);
    defer a.free(projected);
    const expected = try @import("semantic/projection.zig").plannedBytes(a, guest);
    defer a.free(expected);
    try std.testing.expectEqualSlices(u8, expected, projected);
    const same = try checked.program_image.Admitted.decode(a, image);
    defer same.deinit();
    try records.checkImage(guest, same.image());
    var different = same.image();
    different.hints = &.{};
    try std.testing.expectError(error.InvalidRecovery, records.checkImage(guest, different));
    different = same.image();
    const constants = try a.dupe(
        @TypeOf(different.program.constants[0]),
        different.program.constants,
    );
    defer a.free(constants);
    constants[0].bytes = &std.mem.toBytes(@as(u64, 8));
    different.program.constants = constants;
    _ = try checked.program_image.identity(a, different);
    try std.testing.expectError(error.InvalidRecovery, records.checkImage(guest, different));
    const policy = @import("horos").source.specialize.Policy{
        .work = compiler.recovery_limits.source_work + 1,
        .keys_per_function = 1,
        .depth = 1024,
    };
    const bytes = try compiler.compile(a, .{
        .horos_package = packaged.horos_package,
        .guest = guest,
        .scalar_field_reuse = true,
        .policy = policy,
    });
    defer a.free(bytes);
    var candidate = try trusted.Artifact.init(a, bytes, artifact.digest(bytes));
    defer candidate.deinit();
    try compiler.validateAgainst(a, &candidate, &candidate);
    const bundle = try candidate.bundle();
    try std.testing.expectEqualStrings(compiler.recovery_policy, bundle.manifest.compiler.policy);
    try std.testing.expectEqualStrings(
        @import("recovery_options").horos_package,
        bundle.manifest.compiler.horos_package,
    );
    try checkEvidenceLimits(bundle);
    try checkHostEvidenceLimit(bundle);
    try checkIdentity(bundle);
    try checkContext(bundle);
}

test {
    _ = @import("semantic/recovery_specialization.zig");
}

test "the recovery identity binds every source its emitter and validator import" {
    for ([_][]const u8{
        "recovery_compiler.zig",
        "recovery_backend.zig",
        "recovery_specialization.zig",
        "runtime_compiler.zig",
        "trusted.zig",
        "../semantic_packaged.zig",
        "../interpreter_v2/prepared.zig",
        "../runtime_sources.zig",
    }) |required| {
        for (spec.sources) |path| {
            if (std.mem.eql(u8, path, required)) break;
        } else return error.UnboundRecoverySource;
    }
    for (spec.sources) |path| {
        try std.testing.expect(!std.mem.eql(u8, path, "compiler.zig"));
        try std.testing.expect(!std.mem.eql(u8, path, "session.zig"));
        try std.testing.expect(!std.mem.eql(u8, path, "../direct/session.zig"));
    }
    const core = @import("semantic/source_identity.zig").digest();
    var inputs = spec.embedded;
    const baseline = spec.identityOver(core, &inputs);
    try std.testing.expectEqual(spec.identity(), baseline);
    for (&inputs, spec.embedded) |*input, original| {
        const edited = try a.dupe(u8, original.bytes);
        defer a.free(edited);
        edited[edited.len / 2] ^= 1;
        input.bytes = edited;
        try std.testing.expect(!std.mem.eql(u8, &spec.identityOver(core, &inputs), &baseline));
        input.bytes = original.bytes;
    }
}

test "specialization binds the complete original or planned projection schema" {
    const projection = @import("semantic/projection.zig");
    const image = try @import("semantic/test_support.zig").guestImage();
    defer a.free(image);
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const public = try projection.schema(projection.Program, &builder);
    const planned = try projection.schema(projection.PlannedProgram, &builder);
    const fields: [5]u64 = @splat(public);
    const unrelated = try builder.schema(.{ .product = &fields });
    const schemas = builder.schemas.items;
    const capture = compiler.recovery_limits.lowering_bytes;
    var work = compiler.recovery_limits.source_work;
    const original_format = try projection.format(schemas, public, &work);
    try std.testing.expectEqual(projection.Format.public, original_format);
    const planned_format = try projection.format(schemas, planned, &work);
    try std.testing.expectEqual(projection.Format.planned, planned_format);
    try std.testing.expectError(error.InvalidValue, projection.format(schemas, unrelated, &work));
    try std.testing.expectError(error.InvalidValue, projection.format(schemas, schemas.len, &work));
    const bytes = try spec.projectForFormat(a, guest, capture, .public);
    defer a.free(bytes);
    const old = try projection.programBytes(a, guest);
    defer a.free(old);
    try std.testing.expectEqualSlices(u8, old, bytes);
    try spec.validateForFormat(a, guest.identity(), bytes, capture, &work, .public);
    const selected = try spec.projectForFormat(a, guest, capture, .planned);
    defer a.free(selected);
    try spec.validateForFormat(a, guest.identity(), selected, capture, &work, .planned);
}

test "the specialization check refuses a planned program with a changed prepared step" {
    const projection = @import("semantic/projection.zig");
    const image = try @import("semantic/test_support.zig").guestImage();
    defer a.free(image);
    const guest = try data.program_image.Admitted.decode(a, image);
    defer guest.deinit();
    const capture = compiler.recovery_limits.lowering_bytes;
    const exact = try projection.plannedBytes(a, guest);
    defer a.free(exact);
    var work = compiler.recovery_limits.source_work;
    try spec.validateForFormat(a, guest.identity(), exact, capture, &work, .planned);
    var record = try projection.decode(projection.PlannedProgram, a, exact);
    defer record.deinit();
    const step = for (record.value.prepared.steps) |block| {
        if (block.len != 0) break &block[0];
    } else return error.MissingPreparedStep;
    for (std.enums.values(projection.Route)) |route| {
        if (route == step.route) continue;
        const original = step.route;
        @constCast(step).route = route;
        defer @constCast(step).route = original;
        const forged = try projection.encode(projection.PlannedProgram, a, record.value);
        defer a.free(forged);
        work = compiler.recovery_limits.source_work;
        try std.testing.expectError(
            error.InvalidRealization,
            spec.validateForFormat(a, guest.identity(), forged, capture, &work, .planned),
        );
    }
}
