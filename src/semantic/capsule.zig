//! Two explicit checkpoint levels. Content admission is deliberately separate
//! from the enclosing host's authenticated publication and custody decision.
const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const service = @import("service.zig");
const driver = @import("driver.zig");
const code_types = @import("../compiled/code.zig");
const projection = @import("projection.zig");
const results = @import("results.zig");
const realization = @import("realization.zig");
const lineage_root = @import("lineage_root.zig");
const Fuel = lineage_root.Fuel;
const preparation = @import("../interpreter_v2/prepared.zig");

pub const identity = "kosmos.runtime-capsule/1";
pub const rooted_identity = "kosmos.runtime-capsule/2";
pub const Kind = enum { guest_cut, outer_execution };
pub const Reference = struct { digest: artifact.Digest, bytes: u64 };
pub const Provenance = struct {
    execution: artifact.Digest,
    custody: artifact.Digest,
    /// The owning host's last durable publication, if initialization has one.
    publication: ?Reference,
};
pub const Disposition = enum { initializing, consumed, completed };
pub const Record = struct {
    contract: []const u8 = identity,
    kind: Kind,
    source: artifact.Digest,
    artifact: Reference,
    realization: struct { image: Reference, identity: artifact.Digest },
    guest: struct { image: Reference, identity: artifact.Digest },
    checkpoint: Reference,
    initial: Reference,
    command: Reference,
    requirements: artifact.Requirements,
    last_cut: ?service.Cut,
    guest_revision: u64,
    outer_revision: u64,
    operation: ?driver.Operation,
    disposition: Disposition,
    dependencies: []const Reference,
    provenance: Provenance,
};
pub const Envelope = struct {
    record: Record,
    checkpoint: []const u8,
    initial: []const u8,
    command: []const u8,
};

/// Decode the retained private command for an enclosing owner to check against
/// its durable accepted control. This grants no execution or response authority.
pub fn readCommand(a: std.mem.Allocator, bytes: []const u8) !results.Owned(service.Command) {
    return results.decode(service.Command, a, bytes);
}

pub fn reference(bytes: []const u8) Reference {
    return .{ .digest = artifact.digest(bytes), .bytes = bytes.len };
}

pub fn producingRoot(record: Record) error{InvalidCapsule}!?Reference {
    const rooted = std.mem.eql(u8, record.contract, rooted_identity);
    if (!rooted and !std.mem.eql(u8, record.contract, identity)) return error.InvalidCapsule;
    const count: usize = if (rooted) 3 else 2;
    if (record.dependencies.len != count or
        !std.meta.eql(record.dependencies[0], record.artifact) or
        !std.meta.eql(record.dependencies[1], record.guest.image)) return error.InvalidCapsule;
    if (!rooted) return null;
    const producer = record.dependencies[2];
    if (producer.bytes == 0) return error.InvalidCapsule;
    return producer;
}

fn rootReference(root: lineage_root.Root) ?Reference {
    return switch (root) {
        .build => null,
        .authored => |approved| .{ .digest = approved.identity, .bytes = approved.bytes },
    };
}

/// Read-only content inspection. This supplies no custody or execution grant.
pub fn read(a: std.mem.Allocator, bytes: []const u8) !results.Owned(Envelope) {
    var decoded = try projection.decode(Envelope, a, bytes);
    errdefer decoded.deinit();
    const canonical = try projection.encode(Envelope, a, decoded.value);
    defer a.free(canonical);
    if (!std.mem.eql(u8, bytes, canonical)) return error.InvalidCapsule;
    _ = try producingRoot(decoded.value.record);
    return results.adopt(Envelope, decoded);
}

pub fn publish(
    a: std.mem.Allocator,
    pump: *driver.Driver,
    kind: Kind,
    provenance: Provenance,
) ![]u8 {
    var fuel: Fuel = .unbounded;
    return publishWithFuel(a, pump, kind, provenance, &fuel);
}

pub fn publishWithFuel(
    a: std.mem.Allocator,
    pump: *driver.Driver,
    kind: Kind,
    provenance: Provenance,
    fuel: *Fuel,
) ![]u8 {
    if (pump.closed) return error.InvalidState;
    if (kind == .guest_cut and pump.operation != null) return error.GuestCutUnavailable;
    try fuel.admit(pump.root);
    const selected = try driver.runtime(pump);
    const checked = try realization.inspectWithFuel(
        a,
        &pump.outer,
        selected,
        try pump.realized(),
        fuel,
    );
    if (pump.operation != .initialize and
        checked.committed == 0) return error.MissingRecoveryAnchor;
    const checkpoint = if (kind == .guest_cut)
        try custodyCheckpoint(a, pump, fuel)
    else
        try pump.outer.checkpoint(a);
    defer a.free(checkpoint);
    if (pump.root == .authored) {
        if (kind == .guest_cut) {
            var candidate = try reconstruct(a, &pump.guest, &pump.selected, .{
                .checkpoint = checkpoint,
                .last_cut = pump.last_cut,
                .root = pump.root,
            }, .{
                .binding = pump.binding,
                .literals = pump.literalLease(),
                .runner = null,
            }, fuel);
            candidate.deinit();
        } else if (pump.operation == null) try sameStatus(a, pump, pump.last_cut, fuel);
    }
    return encodePublication(a, pump, kind, provenance, checkpoint);
}

fn encodePublication(
    a: std.mem.Allocator,
    pump: *driver.Driver,
    kind: Kind,
    provenance: Provenance,
    checkpoint: []const u8,
) ![]u8 {
    const selected = try driver.runtime(pump);
    const guest_bytes = try data.program_image.encodeAlloc(a, (try pump.guest.admitted()).image());
    defer a.free(guest_bytes);
    const artifact_ref: Reference = .{
        .digest = selected.identity(),
        .bytes = selected.encodedLength(),
    };
    const guest_ref = reference(guest_bytes);
    const producer = rootReference(pump.root);
    const dependencies = [_]Reference{ artifact_ref, guest_ref, producer orelse artifact_ref };
    // A completed initialization is represented by the committed evaluator
    // state. Its input is no longer needed to resume any legal operation.
    const initial: []const u8 = if (pump.operation == .initialize) pump.initial else &.{};
    return projection.encode(Envelope, a, .{
        .record = .{
            .contract = if (producer == null) identity else rooted_identity,
            .kind = kind,
            .source = selected.bundle().manifest.source,
            .artifact = artifact_ref,
            .realization = .{
                .image = reference(selected.bundle().image),
                .identity = selected.program().identity(),
            },
            .guest = .{ .image = guest_ref, .identity = (try pump.guest.admitted()).identity() },
            .checkpoint = reference(checkpoint),
            .initial = reference(initial),
            .command = reference(pump.command),
            .requirements = selected.bundle().manifest.requirements,
            .last_cut = pump.last_cut,
            .guest_revision = pump.guest_revision,
            .outer_revision = pump.revision,
            .operation = pump.operation,
            .disposition = if (pump.operation == .initialize)
                .initializing
            else if (pump.operation != null) .consumed else .completed,
            .dependencies = dependencies[0..if (producer == null) 2 else 3],
            .provenance = provenance,
        },
        .checkpoint = checkpoint,
        .initial = initial,
        .command = pump.command,
    });
}

/// This callback belongs to the conforming publication/custody owner. It must
/// authenticate this exact content and current execution scope, and reject an
/// already consumed import. Neither hash agreement nor a model-supplied name
/// supplies that authority. It runs after all fallible local preparation.
pub const ClaimError = error{UnauthorizedCapsule};
pub const Verifier = struct {
    context: *anyopaque,
    claim: *const fn (*anyopaque, Reference, Record, Reference) ClaimError!void,
};

pub const Binding = struct {
    artifact: Reference,
    guest_revision: u64,
    outer_revision: u64,
    generation: u64,
};
pub const SwitchDecision = enum { committed, rejected, uncertain };
/// The execution owner authenticates the exact target artifact, checks its
/// current work/control/disclosure authority, and publishes the binding and
/// candidate together. Repeated calls with these same bytes resolve/replay the
/// same operation. Unknown durable outcome MUST return uncertain.
pub const SwitchOwner = struct {
    context: *anyopaque,
    publish: *const fn (*anyopaque, Binding, []const u8, []const u8) SwitchDecision,
};

/// Construct only a private candidate. Guest equality is checked independently
/// of hydration, using the canonical guest codec at both ends.
pub fn rehydrate(
    a: std.mem.Allocator,
    original: *driver.Driver,
    target: *const trusted.Artifact,
) !driver.Driver {
    var fuel: Fuel = .unbounded;
    return rehydrateWithCodeAndFuel(a, original, target, null, .base, &fuel);
}

pub fn rehydrateWithCodeAndFuel(
    a: std.mem.Allocator,
    original: *driver.Driver,
    target: *const trusted.Artifact,
    code: ?*driver.CompiledCode,
    executor: code_types.Executor,
    fuel: *Fuel,
) !driver.Driver {
    if (original.operation != null or original.closed) return error.GuestCutUnavailable;
    const destination = try trusted.view(target);
    if (!lineage_root.same(original.root, try lineage_root.of(a, destination)))
        return error.RootMismatch;
    if (!data.record.equal(
        artifact.Requirements,
        (try driver.runtime(original)).bundle().manifest.requirements,
        destination.bundle().manifest.requirements,
    )) return error.IncompatibleRuntime;
    const revision = try std.math.add(u64, original.revision, 1);
    const before = try custodyCheckpoint(a, original, fuel);
    defer a.free(before);
    var candidate = try reconstruct(a, &original.guest, target, .{
        .checkpoint = before,
        .last_cut = original.last_cut,
        .root = original.root,
    }, .{
        .binding = original.binding,
        .literals = if (code) |owner| owner.literalLease() else original.literalLease(),
        .runner = executor.runner(),
    }, fuel);
    errdefer candidate.deinit();
    try candidate.prepareContinuation(destination, code, executor.runner());
    candidate.guest_revision = original.guest_revision;
    candidate.revision = revision;
    return candidate;
}

/// No unverified outer-restoration entry point is exported by the public API.
/// A failed verifier destroys only this private candidate and performs no guest
/// step or environmental operation. Successful return consumes host custody.
pub fn restore(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    selected: *const trusted.Artifact,
    bytes: []const u8,
    verifier: Verifier,
) !driver.Driver {
    return restoreSelected(a, guest, selected, selected, bytes, verifier);
}

/// Guest cuts can hydrate an independently approved target realization. Outer
/// execution requires the exact origin artifact. The custody owner approves
/// the target reference as well as consuming the authenticated source capsule.
pub fn restoreSelected(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    origin: *const trusted.Artifact,
    target: *const trusted.Artifact,
    bytes: []const u8,
    verifier: Verifier,
) !driver.Driver {
    return restoreWithPreparation(a, guest, origin, target, bytes, verifier, .{ .runner = null });
}

pub fn restoreWithPreparation(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    origin: *const trusted.Artifact,
    target: *const trusted.Artifact,
    bytes: []const u8,
    verifier: Verifier,
    selected_plan: driver.Preparation,
) !driver.Driver {
    var fuel: Fuel = .unbounded;
    return restoreWithPreparationAndFuel(
        a,
        guest,
        origin,
        target,
        bytes,
        verifier,
        selected_plan,
        &fuel,
    );
}

pub fn restoreWithCodeAndFuel(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    origin: *const trusted.Artifact,
    target: *const trusted.Artifact,
    bytes: []const u8,
    verifier: Verifier,
    code: ?*driver.CompiledCode,
    fuel: *Fuel,
) !driver.Driver {
    return restoreWithPreparationAndFuel(a, guest, origin, target, bytes, verifier, .{
        .code = code,
        .literals = if (code) |owner| owner.literalLease() else null,
        .runner = code_types.decide(code, .{}).runner(),
    }, fuel);
}

pub fn restoreWithPreparationAndFuel(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    origin: *const trusted.Artifact,
    target: *const trusted.Artifact,
    bytes: []const u8,
    verifier: Verifier,
    selected_plan: driver.Preparation,
    fuel: *Fuel,
) !driver.Driver {
    const selected = try trusted.view(origin);
    const destination = try trusted.view(target);
    var envelope = try read(a, bytes);
    defer envelope.deinit();
    const value = envelope.value;
    const record = value.record;
    const target_ref: Reference = .{
        .digest = destination.identity(),
        .bytes = destination.encodedLength(),
    };
    if (record.kind == .outer_execution and !std.mem.eql(
        u8,
        &selected.identity(),
        &destination.identity(),
    )) return error.IncompatibleRuntime;
    if (!data.record.equal(
        artifact.Requirements,
        selected.bundle().manifest.requirements,
        destination.bundle().manifest.requirements,
    )) return error.IncompatibleRuntime;
    const admitted = try guest.admitted();
    const root = try lineage_root.of(a, selected);
    const guest_bytes = try data.program_image.encodeAlloc(a, admitted.image());
    defer a.free(guest_bytes);
    try validateBindings(selected, root, admitted, guest_bytes, value);
    if (!lineage_root.same(root, try lineage_root.of(a, destination))) return error.RootMismatch;
    try fuel.admit(root);
    try disposition(a, value);
    // Older capsules carried initialization input at later cuts too. Admit it
    // when present, but retain it only for an unfinished initialization.
    if (record.operation == .initialize or value.initial.len != 0) {
        var initial = try projection.decode(service.Initial, a, value.initial);
        defer initial.deinit();
        try driver.admitInitial(a, admitted, initial.value);
    }
    var result = if (record.kind == .guest_cut)
        try reconstruct(a, guest, target, .{
            .checkpoint = value.checkpoint,
            .last_cut = record.last_cut,
            .root = root,
        }, selected_plan, fuel)
    else
        try restoreOuterExecution(
            a,
            guest,
            destination,
            value,
            root,
            selected_plan,
        );
    errdefer result.deinit();
    try validateRestored(a, &result, record, fuel);
    try result.prepareContinuation(destination, selected_plan.code, selected_plan.runner);
    try verifier.claim(verifier.context, reference(bytes), record, target_ref);
    return result;
}

fn disposition(a: std.mem.Allocator, value: Envelope) !void {
    const record = value.record;
    if (record.kind == .guest_cut and (record.operation != null or
        record.disposition != .completed or record.last_cut == null)) return error.InvalidCapsule;
    if (record.operation == .initialize) {
        if (record.disposition != .initializing or
            record.last_cut != null or
            record.guest_revision != 0 or value.command.len != 0) return error.InvalidCapsule;
        return;
    }
    const expected_disposition = if (record.operation == null)
        Disposition.completed
    else
        Disposition.consumed;
    if (record.last_cut == null or record.disposition != expected_disposition)
        return error.InvalidCapsule;
    if (value.command.len == 0) {
        if (record.operation != null) return error.InvalidCapsule;
        return;
    }
    var command = try projection.decode(service.Command, a, value.command);
    defer command.deinit();
    if (record.operation) |operation| {
        const expected: driver.Operation = switch (command.value) {
            .advance => .advance,
            .observe => .observe,
            .project => .project,
            .finish => .finish,
        };
        if (operation != expected) return error.InvalidCapsule;
    }
}

fn validateBindings(
    selected: trusted.View,
    root: lineage_root.Root,
    admitted: *const data.program_image.Admitted,
    guest_bytes: []const u8,
    value: Envelope,
) !void {
    const record = value.record;
    const bundle = selected.bundle();
    const expected_artifact: Reference = .{
        .digest = selected.identity(),
        .bytes = selected.encodedLength(),
    };
    if (!std.meta.eql(try producingRoot(record), rootReference(root))) return error.InvalidCapsule;
    if (!std.meta.eql(record.artifact, expected_artifact) or !std.meta.eql(
        record.guest.image,
        reference(guest_bytes),
    ) or
        !std.mem.eql(u8, &record.guest.identity, &admitted.identity()) or
        !std.mem.eql(u8, &record.source, &bundle.manifest.source) or
        !std.meta.eql(record.realization.image, reference(bundle.image)) or
        !std.mem.eql(u8, &record.realization.identity, &selected.program().identity()) or
        !data.record.equal(
            artifact.Requirements,
            record.requirements,
            bundle.manifest.requirements,
        ) or
        !std.meta.eql(record.checkpoint, reference(value.checkpoint)) or !std.meta.eql(
        record.initial,
        reference(value.initial),
    ) or
        !std.meta.eql(record.command, reference(value.command))) return error.InvalidCapsule;
    if (selected.guest()) |binding| if (!std.mem.eql(
        u8,
        &binding,
        &record.guest.identity,
    )) return error.GuestIdentityMismatch;
}

const Cut = struct { checkpoint: []const u8, last_cut: ?service.Cut, root: lineage_root.Root };

fn reconstruct(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    destination: *const trusted.Artifact,
    cut: Cut,
    plan: driver.Preparation,
    fuel: *Fuel,
) !driver.Driver {
    var state = try data.state_image.decodeGraph(a, cut.checkpoint);
    defer state.deinit();
    if (cut.last_cut == null or
        state.state.status != cut.last_cut.?.status) return error.InvalidCapsule;
    var restored = try driver.Driver.startBound(
        a,
        guest,
        destination,
        .{ .state = state.state },
        cut.root,
        .{ .binding = plan.binding, .literals = plan.literals, .runner = plan.runner },
    );
    errdefer restored.deinit();
    var first = try restored.runOperation(fuel);
    if (first != .event) return error.InvalidCapsule;
    first.event.deinit();
    const reconstructed = try custodyCheckpoint(a, &restored, fuel);
    defer a.free(reconstructed);
    if (!std.mem.eql(u8, cut.checkpoint, reconstructed)) return error.ReconstructionMismatch;
    return restored;
}

pub const Outer = struct {
    checkpoint: []const u8,
    initial: []const u8,
    command: []const u8,
    operation: ?driver.Operation,
    last_cut: ?service.Cut,
    outer_revision: u64,
    guest_revision: u64,
};
pub const OuterMetadata = struct {
    initial: []const u8,
    command: []const u8,
    operation: ?driver.Operation,
    last_cut: ?service.Cut,
    outer_revision: u64,
    guest_revision: u64,
};

fn restoreOuterExecution(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    selected: trusted.View,
    value: Envelope,
    root: lineage_root.Root,
    plan: driver.Preparation,
) !driver.Driver {
    const record = value.record;
    var retained = try selected.retain();
    errdefer retained.deinit();
    var guest_lease = try guest.clone();
    errdefer guest_lease.deinit();
    const initial_copy = try a.dupe(
        u8,
        if (record.operation == .initialize) value.initial else &.{},
    );
    errdefer a.free(initial_copy);
    const command_copy = try a.dupe(u8, value.command);
    errdefer a.free(command_copy);
    const binding = try driver.Driver.bind(a, guest, selected, plan.binding);
    errdefer if (binding) |owned| owned.release();
    var outer: driver.Outer = .{ .base = try base.Session.restore(
        a,
        selected.executable(),
        value.checkpoint,
        selected.bridge(),
    ) };
    driver.Driver.attachBaseLiterals(&outer, selected, plan.literals);
    return driver.Driver{
        .allocator = a,
        .guest = guest_lease,
        .selected = retained,
        .root = root,
        .outer = outer,
        .binding = binding,
        .initial = initial_copy,
        .command = command_copy,
        .operation = record.operation,
        .last_cut = record.last_cut,
        .revision = record.outer_revision,
        .guest_revision = record.guest_revision,
    };
}

pub fn restoreOuter(
    a: std.mem.Allocator,
    guest: *const preparation.Prepared,
    selected: trusted.View,
    parts: Outer,
    root: lineage_root.Root,
    plan: driver.Preparation,
) !driver.Driver {
    var retained = try selected.retain();
    errdefer retained.deinit();
    var guest_lease = try guest.clone();
    errdefer guest_lease.deinit();
    const initial_copy = try a.dupe(u8, parts.initial);
    errdefer a.free(initial_copy);
    const command_copy = try a.dupe(u8, parts.command);
    errdefer a.free(command_copy);
    const binding = try driver.Driver.bind(a, guest, selected, plan.binding);
    errdefer if (binding) |owned| owned.release();
    var outer: driver.Outer = .{ .base = try base.Session.restore(
        a,
        selected.executable(),
        parts.checkpoint,
        selected.bridge(),
    ) };
    driver.Driver.attachBaseLiterals(&outer, selected, plan.literals);
    return driver.Driver{
        .allocator = a,
        .guest = guest_lease,
        .selected = retained,
        .root = root,
        .outer = outer,
        .binding = binding,
        .initial = initial_copy,
        .command = command_copy,
        .operation = parts.operation,
        .last_cut = parts.last_cut,
        .revision = parts.outer_revision,
        .guest_revision = parts.guest_revision,
    };
}

fn custodyCut(
    a: std.mem.Allocator,
    owner: *driver.Driver,
    fuel: *Fuel,
) !data.state_image.Owned {
    if (owner.operation != null) return error.GuestCutUnavailable;
    return realization.custodyCutWithFuel(
        a,
        &owner.outer,
        try driver.runtime(owner),
        try owner.realized(),
        fuel,
    );
}

fn custodyCheckpoint(a: std.mem.Allocator, owner: *driver.Driver, fuel: *Fuel) ![]u8 {
    var cut = try custodyCut(owner.allocator, owner, fuel);
    defer cut.deinit();
    return data.state_image.emitWith(owner.allocator, cut.state, a);
}

fn sameStatus(
    a: std.mem.Allocator,
    owner: *driver.Driver,
    expected: ?service.Cut,
    fuel: *Fuel,
) !void {
    var cut = try custodyCut(a, owner, fuel);
    defer cut.deinit();
    if (expected == null or cut.state.status != expected.?.status) return error.InvalidCapsule;
}

fn validateRestored(
    a: std.mem.Allocator,
    result: *driver.Driver,
    record: Record,
    fuel: *Fuel,
) !void {
    if (record.kind == .outer_execution) {
        const checked = try realization.inspectWithFuel(
            a,
            &result.outer,
            try driver.runtime(result),
            try result.realized(),
            fuel,
        );
        if (result.operation != .initialize and
            checked.committed == 0) return error.MissingRecoveryAnchor;
        if (result.operation == null) try sameStatus(a, result, record.last_cut, fuel);
    } else {
        result.guest_revision = record.guest_revision;
        // Hydration is a new realization revision, never a guest transition.
        result.revision = try std.math.add(u64, record.outer_revision, 1);
    }
}

pub const OuterView = struct {
    contract: []const u8 = "kosmos.outer-view/1",
    capsule: Record,
    state: @import("views.zig").DetailedView,
};

pub const OuterInspection = struct {
    envelope: results.Owned(Envelope),
    details: @import("views.zig").Detailed,
    value: OuterView,

    pub fn deinit(self: *OuterInspection) void {
        self.details.deinit();
        self.envelope.deinit();
        self.* = undefined;
    }
};

pub fn inspectOuter(
    a: std.mem.Allocator,
    guest: *const data.program_image.Admitted,
    selected: *const trusted.Artifact,
    bytes: []const u8,
    disclosure: @import("views.zig").Disclosure,
    disclosure_identity: artifact.Digest,
) !OuterInspection {
    if (disclosure.snapshot) return error.InvalidDisclosure;
    const view = try trusted.view(selected);
    var envelope = try read(a, bytes);
    errdefer envelope.deinit();
    const value = envelope.value;
    const record = value.record;
    if (record.kind != .outer_execution) return error.InvalidCapsule;
    const guest_bytes = try data.program_image.encodeAlloc(a, guest.image());
    defer a.free(guest_bytes);
    try validateBindings(view, try lineage_root.of(a, view), guest, guest_bytes, value);
    try disposition(a, value);
    var details = try @import("views.zig").captureDetailed(
        a,
        view.program(),
        value.checkpoint,
        .{
            .guest = record.realization.identity,
            .core = record.realization.identity,
            .realization = record.artifact.digest,
            .checkpoint = record.checkpoint.digest,
            .execution = record.provenance.execution,
            .guest_revision = record.guest_revision,
            .realization_revision = record.outer_revision,
            .disclosure = disclosure_identity,
        },
        disclosure,
    );
    errdefer details.deinit();
    return .{
        .envelope = envelope,
        .details = details,
        .value = .{ .capsule = record, .state = details.value },
    };
}

pub fn encodeOuterView(a: std.mem.Allocator, value: OuterView) ![]u8 {
    return projection.encode(OuterView, a, value);
}

pub fn outerViewSchemaBytes(a: std.mem.Allocator) ![]u8 {
    var builder = @import("horos").source.Builder.init(a);
    defer builder.deinit();
    const root = try projection.schema(OuterView, &builder);
    return data.schema.encodeOwned(a, builder.schemas.items, root);
}
