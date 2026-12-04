# Kosmos host API

This reference is generated from the public declarations of `src/root.zig` by
`zig build generate-host-api`; `zig build check-host-api` fails when it differs from them.
Struct fields show their defaults.

The stable contract of Kosmos 10.0.0 is every declaration under `kosmos` except
`kosmos.Diagnostics` and `kosmos.Programs`. Those two namespaces are outside the stable
contract and may change in any 10.x release. The laws behind these declarations are in
[executable semantics](executable-semantics.md#host-algebra).
## Stable contract

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.package_version` | value | `*const [6:0]u8 = "10.0.0"` |
| `kosmos.Host` | opaque |  |
| `kosmos.Host.Capacities` | struct | `{ prepared: u16, resident: u16, runtime: u16, experiment: u16 = 0 }` |
| `kosmos.Host.create` | fn | `fn (Allocator, Host.Capacities) error{OutOfMemory}!*Host` |
| `kosmos.Host.createWithChecks` | fn | `fn (Allocator, Host.Capacities, *Checks) error{Capacity, OutOfMemory}!*Host` |
| `kosmos.Host.destroy` | fn | `fn (*Host) error{Busy}!void` |
| `kosmos.Host.admitRuntime` | fn | `fn (*Host, Allocator, []const u8, Digest) Error!RuntimeArtifact` |
| `kosmos.Host.copyRuntime` | fn | `fn (*Host, RuntimeArtifact) Error!RuntimeArtifact` |
| `kosmos.Host.releaseRuntime` | fn | `fn (*Host, RuntimeArtifact) error{Busy, InvalidHandle}!void` |
| `kosmos.Host.artifactIdentity` | fn | `fn (*Host, RuntimeArtifact) Error!Digest` |
| `kosmos.Host.approvedRootIdentity` | fn | `fn (*Host, RuntimeArtifact) Error!Digest` |
| `kosmos.Host.encodeRuntime` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error![]u8` |
| `kosmos.Host.runtimeManifest` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error!Manifest` |
| `kosmos.Host.runtimeImage` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error![]u8` |
| `kosmos.Host.validateRuntime` | fn | `fn (*Host, RuntimeArtifact, Allocator, Compiler.ValidationPolicy) Error!void` |
| `kosmos.Host.validateRuntimeAgainst` | fn | `fn (*Host, RuntimeArtifact, RuntimeArtifact, Allocator, Compiler.ValidationPolicy) Error!void` |
| `kosmos.Host.deriveRecord` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, Compiler.RecordProposal, Compiler.ValidationPolicy) Error![]u8` |
| `kosmos.Host.prepare` | fn | `fn (*Host, Allocator, []const u8, Realization) Error!Prepared` |
| `kosmos.Host.prepareWithRuntime` | fn | `fn (*Host, Allocator, []const u8, RuntimeArtifact, Compiler.ValidationPolicy) Error!Prepared` |
| `kosmos.Host.derive` | fn | `fn (*Host, Prepared, Realization) Error!Prepared` |
| `kosmos.Host.releasePrepared` | fn | `fn (*Host, Prepared) error{Busy, InvalidHandle}!void` |
| `kosmos.Host.hooksEnabled` | fn | `fn (*Host, Prepared) Error!bool` |
| `kosmos.Host.retainRuntime` | fn | `fn (*Host, Prepared) Error!RuntimeArtifact` |
| `kosmos.Host.inspect` | fn | `fn (*Host, Prepared, Allocator, []const u8, Views.Scope, ?[]const bool) Error![]u8` |
| `kosmos.Host.inspectDetailed` | fn | `fn (*Host, Prepared, Allocator, []const u8, Views.Scope, Views.Disclosure) Error![]u8` |
| `kosmos.Host.inspectOuter` | fn | `fn (*Host, Prepared, Allocator, []const u8, Views.Disclosure, Digest) Error![]u8` |
| `kosmos.Host.start` | fn | `fn (*Host, Prepared, Allocator, []const u8, ?u64) struct { result: Error!Resident, remaining: ?u64, work: u64 }` |
| `kosmos.Host.restore` | fn | `fn (*Host, Prepared, Allocator, []const u8, ProducingRoot, ?u64) struct { result: Error!Resident, remaining: ?u64, work: u64 }` |
| `kosmos.Host.restoreCapsule` | fn | `fn (*Host, Prepared, Allocator, []const u8, Capsule.Verifier, ?RuntimeArtifact, Compiler.ValidationPolicy, ?u64) struct { result: Error!Resident, remaining: ?u64, work: u64 }` |
| `kosmos.Host.publish` | fn | `fn (*Host, Resident, Destination, Control, Publish) struct { result: Error!Publication, remaining: ?u64, work: u64 }` |
| `kosmos.Host.beginAdvance` | fn | `fn (*Host, Resident, Control, u64, ?u64) struct { result: Error!void, remaining: ?u64, work: u64 }` |
| `kosmos.Host.pump` | fn | `fn (*Host, Resident, u64) struct { result: Error!Pump, remaining: ?u64, work: u64 }` |
| `kosmos.Host.checkpoint` | fn | `fn (*Host, Resident, Allocator, ?u64) struct { result: Error!RootedCheckpoint, remaining: ?u64, work: u64 }` |
| `kosmos.Host.residentRealization` | fn | `fn (*Host, Resident) Error!Realization` |
| `kosmos.Host.residentRuntime` | fn | `fn (*Host, Resident) Error!RuntimeArtifact` |
| `kosmos.Host.runtimeBinding` | fn | `fn (*Host, Resident, ?u64) struct { result: Error!Capsule.Binding, remaining: ?u64, work: u64 }` |
| `kosmos.Host.runtimeObservation` | fn | `fn (*Host, Resident, Allocator, ?u64) struct { result: Error!RuntimeObservation, remaining: ?u64, work: u64 }` |
| `kosmos.Host.publishCapsule` | fn | `fn (*Host, Resident, Allocator, Capsule.Kind, Capsule.Provenance, ?u64) struct { result: Error!CapsuleReceipt, remaining: ?u64, work: u64 }` |
| `kosmos.Host.realize` | fn | `fn (*Host, Resident, Capsule.Binding, RuntimeArtifact, Capsule.Provenance, Capsule.SwitchOwner, Compiler.ValidationPolicy, ?u64) struct { result: Error!Capsule.SwitchDecision, remaining: ?u64, work: u64 }` |
| `kosmos.Host.resolveRealization` | fn | `fn (*Host, Resident, Capsule.SwitchOwner) Error!Capsule.SwitchDecision` |
| `kosmos.Host.takeCheckpoint` | fn | `fn (*Host, Resident, Allocator, ?u64) struct { result: Error!RootedCheckpoint, remaining: ?u64, work: u64 }` |
| `kosmos.Host.transferCheckpoint` | fn | `fn (*Host, Resident, Checkpoint) Error!void` |
| `kosmos.Host.transferCapsule` | fn | `fn (*Host, Resident, CapsuleReceipt, Capsule.Kind) Error!void` |
| `kosmos.Host.close` | fn | `fn (*Host, Resident) Error!void` |
| `kosmos.Host.releaseResident` | fn | `fn (*Host, Resident) Error!void` |
| `kosmos.Host.discardResident` | fn | `fn (*Host, Resident) error{Busy, InvalidHandle}!void` |
| `kosmos.Host.startExperiment` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, []const u8, ProducingRoot) Error!Experiment` |
| `kosmos.Host.restoreExperiment` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, []const u8) Error!Experiment` |
| `kosmos.Host.beginExperiment` | fn | `fn (*Host, Experiment, ExperimentControl, u64, ?u64) struct { result: Error!void, remaining: ?u64, work: u64 }` |
| `kosmos.Host.pumpExperiment` | fn | `fn (*Host, Experiment, u64) struct { result: Error!ExperimentPump, remaining: ?u64, work: u64 }` |
| `kosmos.Host.experimentSegment` | fn | `fn (*Host, Experiment, Allocator) Error!ExperimentSegment` |
| `kosmos.Host.checkpointExperiment` | fn | `fn (*Host, Experiment, Allocator) Error![]u8` |
| `kosmos.Host.experimentStatus` | fn | `fn (*Host, Experiment) error{Busy, InvalidHandle}!ExperimentStatus` |
| `kosmos.Host.releaseExperiment` | fn | `fn (*Host, Experiment) error{Busy, InvalidHandle}!void` |
| `kosmos.Prepared` | handle | `(u64) { _ }` |
| `kosmos.Resident` | handle | `(u64) { _ }` |
| `kosmos.RuntimeArtifact` | handle | `(u64) { _ }` |
| `kosmos.Experiment` | handle | `(u64) { _ }` |
| `kosmos.Realization` | enum | `(u1) { core = 0, direct = 1 }` |
| `kosmos.default_realization` | value | `Realization = .direct` |
| `kosmos.Control` | union | `(invocation.ControlTag) { none: void, reply: []const u8, resume_yield: void, cancel: Reason }` |
| `kosmos.Reason` | union | `(invocation.ReasonTag) { text: []const u8, bytes: []const u8 }` |
| `kosmos.Publish` | struct | `{ quantum: ?u64 = null, checkpoint: CheckpointMode = .none, trace_buffer: ?[]u8 = null, base_transitions: ?u64 = null, evidence: Custody = .handed }` |
| `kosmos.Destination` | union | `(enum(u1)) { encoded: Allocator = 0, buffer: []u8 = 1 }` |
| `kosmos.ProducingRoot` | union | `(enum(u1)) { build: Digest = 0, authored: semantic.lineage_root.Approved = 1 }` |
| `kosmos.RootedCheckpoint` | struct | `{ state: []u8, producer: ProducingRoot }` |
| `kosmos.packaged_root` | value | `ProducingRoot = .{ .build = { 132, 89, 141, 53, 207, 22, 52, 105, 59, 252, 129, 14, 217, 119, 125, 136, 22, 65, 136, 192, 231, 223, 40, 108, 11, 47, 94, 252, 202, 201, 181, 47 } }` |
| `kosmos.CheckpointMode` | enum | `(u2) { none = 0, inline_state = 1, receipt = 2 }` |
| `kosmos.Publication` | struct | `{ producer: ProducingRoot, outcome: Published, checkpoint: ?Checkpoint, trace: ?Instrumentation.Output, guest_work: u64, evidence: ?Evidence }` |
| `kosmos.Evidence` | struct | `{ key: Diagnostics.Certification.Key, record: []u8 }` |
| `kosmos.Custody` | enum | `(u1) { handed = 0, held = 1 }` |
| `kosmos.Published` | union | `(enum(u1)) { encoded: []u8 = 0, buffer: usize = 1 }` |
| `kosmos.Checkpoint` | struct | `{ state: []u8, producer: ProducingRoot, pending_digest: ?Digest, ticket: Ticket }` |
| `kosmos.CapsuleReceipt` | struct | `{ capsule: []u8, ticket: Ticket }` |
| `kosmos.Ticket` | struct | `{ issuer: u64, generation: u64, outer_revision: ?u64, kind: ?Capsule.Kind }` |
| `kosmos.RuntimeObservation` | struct | `{ observation: []u8, guest_work: u64, binding: Capsule.Binding }` |
| `kosmos.Observation` | union | `(enum(u3)) { progressed: void = 0, yielded: void = 1, requested: struct { effect: u64, payload: []const u8 } = 2, completed: []const u8 = 3, failed: struct { value: []const u8, cleanup_failures: []const []const u8, cancellation: ?Reason } = 4, cancelled: struct { reason: Reason, cleanup_failures: []const []const u8 } = 5 }` |
| `kosmos.Pump` | union | `(enum(u3)) { suspended: void = 0, cut: Cut = 1, observation: void = 2, projection: void = 3, closed: void = 4 }` |
| `kosmos.Cut` | struct | `{ status: Status, guest_work: u64, trace: ?Instrumentation.Trace = null }` |
| `kosmos.Status` | enum | `(u8) { active = 0, yielded = 1, parked = 2, unwinding = 3, completed = 4, failed = 5, cancelled = 6 }` |
| `kosmos.Manifest` | struct | `{ image: Digest, source: Digest, guest: ?Digest, specialization: ?Digest, hooks: Instrumentation.Hooks, code_bytes: u64, evidence_bytes: u64, horos_package: []u8, zig: []u8, policy: []u8, requirements: Manifest.Requirements, lineage: ?Manifest.Lineage, text: []u8 }` |
| `kosmos.Manifest.Requirements` | struct | `{ base: []u8, admission: []u8, bridge: []u8 }` |
| `kosmos.Manifest.Lineage` | struct | `{ root: Digest, parent: Digest, generic_source: Digest, selected_source: Digest, checker: []u8, input: enum (u1) { program_and_initial = 0, initial = 1 } }` |
| `kosmos.Requirements` | struct | `{ base: []const u8, admission: []const u8, bridge: []const u8 }` |
| `kosmos.ExperimentControl` | union | `(enum(u2)) { none: void = 0, answer: []const u8 = 1, resume_yield: void = 2, cancel: Reason = 3 }` |
| `kosmos.ExperimentSegment` | struct | `{ producer: ProducingRoot, checkpoint: []u8, observation: []u8, guest_work: u64, stage: ExperimentStatus.Stage }` |
| `kosmos.ExperimentPump` | union | `(enum(u1)) { suspended: void = 0, complete: ExperimentSegment = 1 }` |
| `kosmos.ExperimentStatus` | struct | `{ phase: ExperimentStatus.Phase, stage: ExperimentStatus.Stage, guest_work: u64 }` |
| `kosmos.ExperimentStatus.Phase` | enum | `(u3) { initializing = 0, advancing = 1, observing = 2, projecting = 3, ready = 4 }` |
| `kosmos.ExperimentStatus.Stage` | enum | `(u1) { initialized = 0, advanced = 1 }` |
| `kosmos.Digest` | type | `[32]u8` |
| `kosmos.Error` | error set | `error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}` |
| `kosmos.Capsule` | namespace |  |
| `kosmos.Capsule.identity` | value | `*const [24:0]u8 = "kosmos.runtime-capsule/1"` |
| `kosmos.Capsule.rooted_identity` | value | `*const [24:0]u8 = "kosmos.runtime-capsule/2"` |
| `kosmos.Capsule.Kind` | enum | `(u1) { guest_cut = 0, outer_execution = 1 }` |
| `kosmos.Capsule.Reference` | struct | `{ digest: Digest, bytes: u64 }` |
| `kosmos.Capsule.Record` | struct | `{ contract: []const u8 = "kosmos.runtime-capsule/1", kind: Capsule.Kind, source: Digest, artifact: Capsule.Reference, realization: struct { image: Capsule.Reference, identity: Digest }, guest: struct { image: Capsule.Reference, identity: Digest }, checkpoint: Capsule.Reference, initial: Capsule.Reference, command: Capsule.Reference, requirements: Requirements, last_cut: ?Cut, guest_revision: u64, outer_revision: u64, operation: ?Capsule.Operation, disposition: Capsule.Disposition, dependencies: []const Capsule.Reference, provenance: Capsule.Provenance }` |
| `kosmos.Capsule.Disposition` | enum | `(u2) { initializing = 0, consumed = 1, completed = 2 }` |
| `kosmos.Capsule.Operation` | enum | `(u3) { initialize = 0, advance = 1, observe = 2, project = 3, finish = 4 }` |
| `kosmos.Capsule.Provenance` | struct | `{ execution: Digest, custody: Digest, publication: ?Capsule.Reference }` |
| `kosmos.Capsule.Binding` | struct | `{ artifact: Capsule.Reference, guest_revision: u64, outer_revision: u64, generation: u64 }` |
| `kosmos.Capsule.Verifier` | struct | `{ context: *anyopaque, claim: *const fn (*anyopaque, Capsule.Reference, Capsule.Record, Capsule.Reference) Capsule.ClaimError!void }` |
| `kosmos.Capsule.ClaimError` | error set | `error{UnauthorizedCapsule}` |
| `kosmos.Capsule.SwitchOwner` | struct | `{ context: *anyopaque, publish: *const fn (*anyopaque, Capsule.Binding, []const u8, []const u8) Capsule.SwitchDecision }` |
| `kosmos.Capsule.SwitchDecision` | enum | `(u2) { committed = 0, rejected = 1, uncertain = 2 }` |
| `kosmos.Capsule.Envelope` | struct | `{ record: Capsule.Record, checkpoint: []const u8, initial: []const u8, command: []const u8 }` |
| `kosmos.Capsule.Command` | union | `(enum(u2)) { advance: struct { control: ExperimentControl, quantum: u64 } = 0, observe: void = 1, project: void = 2, finish: void = 3 }` |
| `kosmos.Capsule.OuterView` | struct | `{ contract: []const u8 = "kosmos.outer-view/1", capsule: Capsule.Record, state: Views.DetailedView }` |
| `kosmos.Capsule.read` | fn | `fn (Allocator, []const u8) Error!Capsule.Envelope` |
| `kosmos.Capsule.producingRoot` | fn | `fn (Capsule.Record) Error!?Capsule.Reference` |
| `kosmos.Capsule.readCommand` | fn | `fn (Allocator, []const u8) Error!Capsule.Command` |
| `kosmos.Capsule.outerViewSchema` | fn | `fn (Allocator) Error![]u8` |
| `kosmos.Checks` | opaque |  |
| `kosmos.Checks.Capacities` | struct | `{ plans: u16 }` |
| `kosmos.Checks.create` | fn | `fn (Checks.Capacities) error{OutOfMemory}!*Checks` |
| `kosmos.Checks.retain` | fn | `fn (*Checks) error{Capacity}!*Checks` |
| `kosmos.Checks.release` | fn | `fn (*Checks) void` |
| `kosmos.Views` | namespace |  |
| `kosmos.Views.Disclosure` | struct | `{ nodes: ?[]const bool = null, values: Views.ValueAccess = .none, blobs: []const Views.BlobRange = &.{}, snapshot: bool = false }` |
| `kosmos.Views.ValueAccess` | union | `(enum(u2)) { none: void = 0, nodes: []const bool = 1, fields: []const Views.FieldSelection = 2 }` |
| `kosmos.Views.FieldSelection` | struct | `{ node: u64, field: []const u8 }` |
| `kosmos.Views.BlobRange` | struct | `{ blob: u64, offset: u64, length: u64 }` |
| `kosmos.Views.Binding` | struct | `{ guest: Digest, core: Digest, realization: Digest, checkpoint: Digest, execution: Digest, guest_revision: u64, realization_revision: u64, disclosure: Digest }` |
| `kosmos.Views.Node` | struct | `{ id: u64, tag: u64, block: ?u64, position: ?u64 }` |
| `kosmos.Views.Root` | struct | `{ node: u64, owned: bool, field: []const u8 }` |
| `kosmos.Views.Edge` | struct | `{ from: u64, to: u64, owned: bool, field: []const u8 }` |
| `kosmos.Views.TypedValue` | struct | `{ node: u64, field: []const u8, value: graph.Value }` |
| `kosmos.Views.Structure` | struct | `{ node: u64, schema: u64, tag: u64 }` |
| `kosmos.Views.Schema` | struct | `{ id: u64, definition: program.Schema, descriptor: ?[]const u8 }` |
| `kosmos.Views.BlobSlice` | struct | `{ blob: u64, schema: u64, offset: u64, total_bytes: u64, bytes: []const u8 }` |
| `kosmos.Views.Coverage` | enum | `(u2) { not_requested = 0, partial = 1, complete = 2 }` |
| `kosmos.Views.GuestView` | struct | `{ binding: Views.Binding, complete_graph: bool, nodes: []const Views.Node, roots: []const Views.Root, edges: []const Views.Edge }` |
| `kosmos.Views.DetailedView` | struct | `{ contract: []const u8 = "kosmos.guest-view/2", metadata: Views.GuestView, value_coverage: Views.Coverage, values: []const Views.TypedValue, structures: []const Views.Structure, schemas: []const Views.Schema, blobs: []const Views.BlobSlice, snapshot: ?Views.Snapshot = null }` |
| `kosmos.Views.Snapshot` | struct | `{ program_identity: Digest, status: Status, roots: graph.Roots, nodes: []const process_state.Node, blobs: []const graph.Blob = &.{} }` |
| `kosmos.Views.Scope` | struct | `{ checkpoint: Digest, execution: Digest, guest_revision: u64, realization_revision: u64, disclosure: Digest }` |
| `kosmos.Views.schema` | fn | `fn (Allocator) Error![]u8` |
| `kosmos.Views.detailedSchema` | fn | `fn (Allocator) Error![]u8` |
| `kosmos.Analysis` | namespace |  |
| `kosmos.Analysis.InterpretationInput` | struct | `{ arguments: []const u8, assumptions: []const []const u8, guest_quantum: u64 }` |
| `kosmos.Analysis.InterpretationOutput` | struct | `{ guest: Digest, assumptions: []const []const u8, applied: u64, guest_work: u64, stopping: Analysis.Stop, observation: Observation, state: Views.Snapshot, requests: []const Analysis.AssumedRequest }` |
| `kosmos.Analysis.Stop` | enum | `(u2) { terminal = 0, missing_assumption = 1, quantum = 2, yielded = 3 }` |
| `kosmos.Analysis.AssumedRequest` | struct | `{ guest_work: u64, request: struct { effect: u64, payload: []const u8 } }` |
| `kosmos.Analysis.interpretation` | fn | `fn (Allocator, []const u8, ?Views.Snapshot) Error!source.ast.Module` |
| `kosmos.Instrumentation` | namespace |  |
| `kosmos.Instrumentation.Hooks` | struct | `{ control: bool = false, storage: bool = false }` |
| `kosmos.Instrumentation.Hooks.enabled` | fn | `fn (Instrumentation.Hooks) bool` |
| `kosmos.Instrumentation.Trace` | struct | `{ control: ?Instrumentation.Control, storage: ?Instrumentation.Storage }` |
| `kosmos.Instrumentation.Control` | struct | `{ status: Status, effect: ?u64 }` |
| `kosmos.Instrumentation.Storage` | struct | `{ node_slots: u64, blob_slots: u64 }` |
| `kosmos.Instrumentation.Output` | struct | `{ source: Digest, realization: Digest, guest: Digest, guest_revision: u64, trace: Instrumentation.Trace }` |
| `kosmos.Compiler` | namespace |  |
| `kosmos.Compiler.checker_identity` | value | `*const [24:0]u8 = "kosmos.source-relation/1"` |
| `kosmos.Compiler.Policy` | struct | `{ work: u64 = 8000000, keys_per_function: usize = 128, depth: usize = 1024 }` |
| `kosmos.Compiler.ValidationPolicy` | struct | `{ work: u64 = 64000000, steps: u64 = 256, approved_roots: []const Digest = &.{} }` |
| `kosmos.Compiler.RootSource` | struct | `{ module: source.ast.Module, roles: []const Compiler.SourceRole, entries: Compiler.SourceEntries, helpers: [4]u64, hooks: semantic.authored_root.Hooks = .{ .control = null, .storage = null } }` |
| `kosmos.Compiler.Options` | struct | `{ hooks: Instrumentation.Hooks = .{ .control = false, .storage = false }, policy: Compiler.Policy = .{ .work = 8000000, .keys_per_function = 128, .depth = 1024 } }` |
| `kosmos.Compiler.horos_package` | value | `*const [56:0]u8 = "horos-9.0.0-flclaAocYACbKaGyQz0Nmq36XpoBbGXdrnAUegDZPnyg"` |
| `kosmos.Compiler.RecordProposal` | struct | `{ selected: source.ast.Module, steps: []const source.relation_record.Step, interfaces: ?Compiler.Interfaces = null }` |
| `kosmos.Compiler.SourceReferences` | struct | `{ source: Digest, users: []const []const []const source.relation_relocate.Reference }` |
| `kosmos.Compiler.Interfaces` | struct | `{ roles: []const Compiler.SourceRole, entries: Compiler.SourceEntries, helpers: [4]u64, layout: Compiler.Layout, input: enum (u1) { program_and_initial = 0, initial = 1 } }` |
| `kosmos.Compiler.Source` | union | `(enum(u1)) { lowering: Compiler.Lowering = 0, transport: Compiler.Transport = 1 }` |
| `kosmos.Compiler.ExportedSource` | struct | `{ approved_root: Digest, source: Compiler.Source }` |
| `kosmos.Compiler.Lowering` | struct | `{ realization: Digest, image: Digest, emitter: Digest, guest: ?Digest, requirements: Requirements, bridge: program.Effect, generic: Compiler.SourceModule, selected: Compiler.SourceModule, helpers: [4]Compiler.SourceHelper, generic_entries: Compiler.SourceEntries, selected_entries: Compiler.SourceEntries, generic_roles: []const Compiler.SourceRole, selected_roles: []const Compiler.SourceRole, generic_pure_entries: []const Compiler.PureEntry, parameters: []const source.activation_lower.RecoveryBinding, anchors: []const Compiler.Anchor, branch_returns: []const u64, template_entries: []const u64, evidence: Compiler.Evidence, construction: ?Compiler.Construction = null, lineage: ?Compiler.Lineage = null }` |
| `kosmos.Compiler.Transport` | struct | `{ realization: Digest, image: Digest, emitter: Digest, guest: ?Digest, requirements: Requirements, bridge: program.Effect, generic: Compiler.SourceModule, selected: Compiler.SourceModule, helpers: [4]Compiler.SourceHelper, generic_entries: Compiler.SourceEntries, selected_entries: Compiler.SourceEntries, generic_roles: [9]Compiler.SourceRole, selected_roles: []const Compiler.SourceRole, generic_pure_entries: [6]Compiler.PureEntry, parameters: []const source.activation_lower.RecoveryBinding, anchors: []const Compiler.Anchor, branch_returns: []const u64, template_entries: []const u64, evidence: struct { transport: []const u8, derivation: ?Compiler.Derivation } }` |
| `kosmos.Compiler.SourceModule` | struct | `{ module: source.ast.Module, digest: Digest }` |
| `kosmos.Compiler.SourceHelper` | struct | `{ role: enum (u2) { projector = 0, storage = 1, clone_context = 2, clone_rebase = 3 }, source: Compiler.SourceModule, image: Digest }` |
| `kosmos.Compiler.SourceEntries` | struct | `{ service: u64, branch_returns: []const u64, templates: []const u64 }` |
| `kosmos.Compiler.SourceRole` | struct | `{ function: u64, role: Compiler.Role, ordinals: []const u32 }` |
| `kosmos.Compiler.PureEntry` | struct | `{ role: enum (u3) { initialize = 0, step = 1, respond = 2, observe = 3, hydrate = 4, project = 5 }, function: u64, signature: source.ast.Function }` |
| `kosmos.Compiler.Evidence` | struct | `{ recovery: source.activation_lower.RecoveryEvidence, derivation: ?Compiler.Derivation }` |
| `kosmos.Compiler.Derivation` | struct | `{ residual: source.ast.Module, request: source.specialize.Request, functions: []const source.specialize.FunctionProof, values: []const source.specialize.ValueProof, terms: []const source.specialize.TermProof }` |
| `kosmos.Compiler.Construction` | struct | `{ root: []const u8, guest: []const u8, prefix: u64, steps: []const source.relation.Step, selected: ?source.ast.Module, interfaces: Compiler.Interfaces, recovery: source.activation_lower.RecoveryEvidence }` |
| `kosmos.Compiler.Lineage` | struct | `{ root: Digest, parent: Digest, generic_source: Digest, selected_source: Digest, checker: []const u8, input: enum (u1) { program_and_initial = 0, initial = 1 } }` |
| `kosmos.Compiler.Anchor` | struct | `{ function: u64, role: Compiler.Role, parameters: []const Compiler.Parameter }` |
| `kosmos.Compiler.Layout` | struct | `{ service_machine: u64 = 0, machine_program: u64 = 0, clone_machine: u64 = 0 }` |
| `kosmos.Compiler.Role` | enum | `(u3) { published_service = 0, committed_service = 1, committed_machine = 2, clone_context = 3, clone_rebase = 4 }` |
| `kosmos.Compiler.Parameter` | struct | `{ ordinal: u64, slot: u64, schema: u64 }` |
| `kosmos.Compiler.compile` | fn | `fn (Allocator, ?[]const u8, Compiler.Options) Error![]u8` |
| `kosmos.Compiler.sourceReferences` | fn | `fn (Allocator, source.ast.Module) Error!Compiler.SourceReferences` |
| `kosmos.Compiler.compileRoot` | fn | `fn (Allocator, Compiler.RootSource, Instrumentation.Hooks) Error![]u8` |
| `kosmos.Compiler.exportSource` | fn | `fn (Allocator, []const u8, Digest, Compiler.ValidationPolicy) Error!Compiler.ExportedSource` |
| `kosmos.Compiler.exportSourceWithChecks` | fn | `fn (Allocator, []const u8, Digest, Compiler.ValidationPolicy, *Checks) Error!Compiler.ExportedSource` |

## kosmos.Diagnostics: unstable

Observations and selections outside the semantic contract: registry census, statistics,
the last refusal reason, and the lockstep realization.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Diagnostics` | namespace |  |
| `kosmos.Diagnostics.Realization` | enum | `(u2) { core = 0, direct = 1, lockstep = 2 }` |
| `kosmos.Diagnostics.Statistics` | struct | `{ state_projections: u64 = 0, fresh_start_captures: u64 = 0, reused_start_captures: u64 = 0, start_capture_phases: interpreter_v2.runtime_types.CapturePhases = .{ .base = 0, .fallback = 0, .initial = 0, .parked = 0, .replied = 0, .stored = 0, .stored_replied = 0, .finished = 0, .yielded = 0 }, end_capture_phases: interpreter_v2.runtime_types.CapturePhases = .{ .base = 0, .fallback = 0, .initial = 0, .parked = 0, .replied = 0, .stored = 0, .stored_replied = 0, .finished = 0, .yielded = 0 }, pending_bindings: u64 = 0, expected_binding_checks: u64 = 0, reused_expected_bindings: u64 = 0, transitions: u64 = 0, base_transitions: u64 = 0, dispatches: u64 = 0, batched_scalar_operations: u64 = 0, tail_frame_reuses: u64 = 0, tail_frame_reuse_fallbacks: u64 = 0, stack_argument_calls: u64 = 0, heap_argument_calls: u64 = 0, early_blob_collections: u64 = 0, direct_clauses: u64 = 0, one_shot_captures: u64 = 0, multi_templates: u64 = 0, branch_activations: u64 = 0, storage: interpreter_v2.store.Statistics = .{ .added_nodes = 0, .copied_blob_bytes = 0, .traced_nodes = 0, .traced_edges = 0, .swept_slots = 0, .journal_nodes = 0, .journal_blobs = 0, .aggregate_field_copies = 0, .owned_blob_bytes = 0, .collection_index_checks = 0, .collection_range_checks = 0, .retirement_table_entries = 0, .blob_retirements = 0, .base_field_evaluations = 0, .base_move_slot_reads = 0, .field_projection_hits = 0, .field_projection_scans = 0, .element_projection_hits = 0 }, snapshot: graph_order.Statistics = .{ .nodes = 0, .edges = 0, .blobs = 0, .remapped_nodes = 0, .stored_payload_bytes = 0, .interning_hash_bytes = 0, .interning_comparisons = 0 } }` |
| `kosmos.Diagnostics.refusal` | fn | `fn () [:0]const u8` |
| `kosmos.Diagnostics.Census` | struct | `{ prepared: usize, resident: usize, runtime: usize, experiment: usize = 0, replay: usize = 0 }` |
| `kosmos.Diagnostics.census` | fn | `fn (*Host) error{Busy}!Diagnostics.Census` |
| `kosmos.Diagnostics.prepare` | fn | `fn (*Host, Allocator, []const u8, Diagnostics.Realization) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!Prepared` |
| `kosmos.Diagnostics.derive` | fn | `fn (*Host, Prepared, Diagnostics.Realization) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!Prepared` |
| `kosmos.Diagnostics.realization` | fn | `fn (*Host, Resident) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!Diagnostics.Realization` |
| `kosmos.Diagnostics.deriveBase` | fn | `fn (*Host, Prepared) Error!Prepared` |
| `kosmos.Diagnostics.selection` | fn | `fn (*Host, Prepared) error{Busy, InvalidHandle}!semantic.session.Selection` |
| `kosmos.Diagnostics.Certification` | namespace |  |
| `kosmos.Diagnostics.Certification.Key` | struct | `{ issuer: u64, sequence: u64 }` |
| `kosmos.Diagnostics.Certification.Pair` | struct | `{ artifact: Digest, compiler: Digest, code: Digest }` |
| `kosmos.Diagnostics.Certification.Verdict` | union | `(enum(u2)) { agreement: struct { key: Diagnostics.Certification.Key, pair: ?Diagnostics.Certification.Pair, steps: u64, compiled: u64 } = 0, mismatch: struct { key: Diagnostics.Certification.Key, pair: ?Diagnostics.Certification.Pair, step: u64, field: semantic.certification.Field } = 1, incomplete: struct { key: Diagnostics.Certification.Key, reason: semantic.certification.Reason } = 2 }` |
| `kosmos.Diagnostics.Certification.Replayed` | struct | `{ verdict: ?Diagnostics.Certification.Verdict, work: u64, measurement: ?Diagnostics.Certification.Measurement }` |
| `kosmos.Diagnostics.Certification.Advanced` | struct | `{ verdict: ?Diagnostics.Certification.Verdict, work: u64, slice_work: u64, binding: Diagnostics.Certification.Binding, end: ?Diagnostics.Certification.End, next: u64, measured: usize }` |
| `kosmos.Diagnostics.Certification.Measured` | struct | `{ step: u64, grant: ?u64, work: u64, result: Diagnostics.Certification.Result, kind: ?Diagnostics.Certification.Kind }` |
| `kosmos.Diagnostics.Certification.Measurement` | struct | `{ binding: Diagnostics.Certification.Binding, end: ?Diagnostics.Certification.End, next: u64, steps: []Diagnostics.Certification.Measured, count: usize }` |
| `kosmos.Diagnostics.Certification.Measurement.measured` | fn | `fn (*const Diagnostics.Certification.Measurement) []const Diagnostics.Certification.Measured` |
| `kosmos.Diagnostics.Certification.Measurement.release` | fn | `fn (*Diagnostics.Certification.Measurement, Allocator) void` |
| `kosmos.Diagnostics.Certification.Binding` | struct | `{ capture: Digest, key: Diagnostics.Certification.Key }` |
| `kosmos.Diagnostics.Certification.Position` | struct | `{ next: u64, steps: u64 }` |
| `kosmos.Diagnostics.Certification.Kind` | enum | `(u8) { progressed = 0, requested = 1, yielded = 2, completed = 3, failed = 4, cancelled = 5, needs_capacity = 6 }` |
| `kosmos.Diagnostics.Certification.Result` | union | `(enum(u3)) { refused: []const u8 = 0, physical: []const u8 = 1, published: Diagnostics.Certification.Published = 2, begun: void = 3, pumped: Diagnostics.Certification.Pumped = 4 }` |
| `kosmos.Diagnostics.Certification.Published` | struct | `{ outcome: Digest, checkpoint: ?Digest, trace: ?Digest, guest_work: u64 }` |
| `kosmos.Diagnostics.Certification.Pumped` | union | `(enum(u2)) { suspended: void = 0, closed: void = 1, event: Digest = 2 }` |
| `kosmos.Diagnostics.Certification.End` | union | `(enum(u1)) { checkpoint: Digest = 0, terminal: struct { schema: u64, result: Digest } = 1 }` |
| `kosmos.Diagnostics.Certification.outcomeKind` | fn | `fn ([]const u8) error{InvalidState}!Diagnostics.Certification.Kind` |
| `kosmos.Diagnostics.Certification.Replay` | handle | `(u64) { _ }` |
| `kosmos.Diagnostics.Certification.ReplayAuthority` | struct | `{ context: *anyopaque, verify: *const fn (*anyopaque, Digest) Capsule.ClaimError!void }` |
| `kosmos.Diagnostics.Certification.Executor` | enum | `(u8) { base = 0, compiled = 1, direct = 2, pending = 3, ahead = 4, generated = 5 }` |
| `kosmos.Diagnostics.Certification.Description` | struct | `{ executor: Diagnostics.Certification.Executor, artifact: Digest, pair: ?Diagnostics.Certification.Pair, fenced: bool, owner: bool }` |
| `kosmos.Diagnostics.Certification.attach` | fn | `fn (*Host, u64) Error!void` |
| `kosmos.Diagnostics.Certification.detach` | fn | `fn (*Host) Error!void` |
| `kosmos.Diagnostics.Certification.arm` | fn | `fn (*Host, Resident, Diagnostics.Certification.Key) Error!void` |
| `kosmos.Diagnostics.Certification.takeRecord` | fn | `fn (*Host, Resident, Allocator, Diagnostics.Certification.Key) Error!?[]u8` |
| `kosmos.Diagnostics.Certification.adopt` | fn | `fn (*Host, Resident, []const u8) Error!void` |
| `kosmos.Diagnostics.Certification.executing` | fn | `fn (*Host, Resident) Error!?Diagnostics.Certification.Pair` |
| `kosmos.Diagnostics.Certification.planned` | fn | `fn (*Host, Prepared) Error!?Diagnostics.Certification.Pair` |
| `kosmos.Diagnostics.Certification.createHost` | fn | `fn (Allocator, Host.Capacities, u16) error{OutOfMemory}!*Host` |
| `kosmos.Diagnostics.Certification.openReplay` | fn | `fn (*Host, Prepared, Allocator, []const u8) Error!Diagnostics.Certification.Replay` |
| `kosmos.Diagnostics.Certification.nextReplayWork` | fn | `fn (*Host, Diagnostics.Certification.Replay) Error!u64` |
| `kosmos.Diagnostics.Certification.replayPosition` | fn | `fn (*Host, Diagnostics.Certification.Replay) Error!Diagnostics.Certification.Position` |
| `kosmos.Diagnostics.Certification.advanceReplay` | fn | `fn (*Host, Diagnostics.Certification.Replay, u64, ?[]Diagnostics.Certification.Measured) Error!Diagnostics.Certification.Advanced` |
| `kosmos.Diagnostics.Certification.saveReplay` | fn | `fn (*Host, Diagnostics.Certification.Replay, Allocator) Error![]u8` |
| `kosmos.Diagnostics.Certification.restoreReplay` | fn | `fn (*Host, Prepared, Allocator, []const u8, []const u8, Diagnostics.Certification.ReplayAuthority) Error!Diagnostics.Certification.Replay` |
| `kosmos.Diagnostics.Certification.abandonReplay` | fn | `fn (*Host, Diagnostics.Certification.Replay) error{Busy, InvalidHandle}!void` |
| `kosmos.Diagnostics.Certification.replay` | fn | `fn (*Host, Prepared, Allocator, []const u8, u64, ?Allocator) Error!Diagnostics.Certification.Replayed` |
| `kosmos.Diagnostics.Certification.attached` | fn | `fn (*Host) bool` |
| `kosmos.Diagnostics.Certification.describePrepared` | fn | `fn (*Host, Prepared) Error!Diagnostics.Certification.Description` |
| `kosmos.Diagnostics.Certification.describeResident` | fn | `fn (*Host, Resident) Error!Diagnostics.Certification.Description` |
| `kosmos.Diagnostics.Certification.fence` | fn | `fn (*Host, Diagnostics.Certification.Verdict) Error!void` |
| `kosmos.Diagnostics.Certification.importFence` | fn | `fn (*Host, Diagnostics.Certification.Pair) Error!void` |
| `kosmos.Diagnostics.Certification.fenced` | fn | `fn (*Host, Diagnostics.Certification.Pair) Error!bool` |
| `kosmos.Diagnostics.CheckStatistics` | struct | `{ hits: u64, misses: u64, records: u64, contended: u64, exports: ?semantic.root_exports.Statistics, lineages: ?semantic.lineage_checks.Statistics, plans: semantic.plans.Statistics }` |
| `kosmos.Diagnostics.checkStatistics` | fn | `fn (*Checks) Diagnostics.CheckStatistics` |
| `kosmos.Diagnostics.Physical` | struct | `{ executor: enum (u2) { base = 0, compiled = 1, direct = 2 }, segments: u64 = 0, projections: u64 = 0, discarded_transitions: u64 = 0, conversion_bytes: u64 = 0, deopts: compiled.session.Deopts = .{ .fuel = 0, .depth = 0, .allocation = 0, .reopts = 0, .blocked = 0, .retired = 0 } }` |
| `kosmos.Diagnostics.physical` | fn | `fn (*Host, Resident) Error!Diagnostics.Physical` |
| `kosmos.Diagnostics.observeStatistics` | fn | `fn (*Host, Resident) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!void` |
| `kosmos.Diagnostics.observeGuestCensus` | fn | `fn (*Host, Resident) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!void` |
| `kosmos.Diagnostics.guestCensus` | fn | `fn (*Host, Resident, Allocator) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}![]u8` |
| `kosmos.Diagnostics.statistics` | fn | `fn (*Host, Resident) error{Busy, InvalidHandle}!Diagnostics.Statistics` |

## kosmos.Programs: unstable

Horos programs and program indexes that Kosmos ships as a library.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Programs` | namespace |  |
| `kosmos.Programs.RetentionResult` | struct | `{ binding: Views.Binding, conclusion: enum (u2) { reachable = 0, absent_complete = 1, unknown_partial = 2 }, root: ?Views.Root, path: []const Views.Edge }` |
| `kosmos.Programs.retentionQuery` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.divergenceQuery` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.exampleGuestAnalysis` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CapturedExitOnLiveChain, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidScope, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidState, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |

## kosmos_recovery

The checked module is `src/root.zig` built over the checked compiler, so it declares every
name above. These are the declarations whose types differ.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Compiler.Options` | struct | `{ hooks: Instrumentation.Hooks = .{ .control = false, .storage = false }, policy: Compiler.Policy = .{ .work = 8000000, .keys_per_function = 128, .depth = 1024 }, scalar_field_reuse: bool = false }` |

## Horos declarations in stable positions

Kosmos 10.0.x binds Horos 9.0.0 by package hash. Consumers import the package's
shared `horos` and `horos_data` modules. Kosmos 9.x moves the pin only when
these declarations reachable through stable types and signatures stay unchanged.

| Horos type | Kind | Fields |
|---|---|---|
| `invocation.Control` | union | `(invocation.ControlTag) { none: void, reply: []const u8, resume_yield: void, cancel: Reason }` |
| `invocation.Reason` | union | `(invocation.ReasonTag) { text: []const u8, bytes: []const u8 }` |
| `process_state.Status` | enum | `(u8) { active = 0, yielded = 1, parked = 2, unwinding = 3, completed = 4, failed = 5, cancelled = 6 }` |
| `invocation.ControlTag` | enum | `(u8) { none = 0, reply = 1, resume_yield = 2, cancel = 3 }` |
| `invocation.ReasonTag` | enum | `(u8) { text = 0, bytes = 1 }` |
| `process_state.State` | struct | `{ program_identity: Digest, status: Status, roots: graph.Roots, nodes: []const process_state.Node, blobs: []const graph.Blob = &.{} }` |
| `source.ast.Module` | struct | `{ entry: u64, failure: u64, schemas: []const program.Schema, constants: []const program.Literal, effects: []const program.Effect, handlers: []const program.Handler, region_count: u64, resources: []const program.Resource = &.{}, variables: []const u64, values: []const source.ast.Value, terms: []const source.ast.Term, functions: []const source.ast.Function }` |
| `graph.Value` | struct | `{ schema: u64, body: union (graph.ValueTag) { scalar: [8]u8, blob: graph.BlobRef, reference: graph.NodeRef, owned: graph.OwnedRef } }` |
| `program.Schema` | union | `(program.SchemaTag) { unit: void, boolean: void, i8: void, i16: void, i32: void, i64: void, u8: void, u16: void, u32: void, u64: void, bytes: void, text: void, product: []const u64, sum: []const u64, seq: u64, vector: struct { element: u64, maximum: u64 }, internal: program.Internal, array: struct { element: u64, length: u64 }, bounded_bytes: u64, bounded_text: u64, enumeration: []const u32 }` |
| `graph.Roots` | struct | `{ current: ?graph.NodeRef = null, evidence: ?graph.NodeRef = null, detached: []const graph.OwnedRef = &.{}, exit: ?graph.NodeRef = null, pending: ?graph.NodeRef = null }` |
| `program.Effect` | struct | `{ identity: []const u8, payload: u64, result: u64, use_site_effects: []const u64 = &.{}, bodies: []const u64 = &.{}, control_use: program.Use = .linear, external: bool = true }` |
| `source.ast.Function` | struct | `{ parameters: []const u64, result: u64, effects: []const u64 = &.{}, regions: []const u64 = &.{}, body: ?u64 = null }` |
| `source.activation_lower.RecoveryEvidence` | struct | `{ correspondence: coalescing_correspondence.Correspondence }` |
| `source.specialize.Request` | struct | `{ context: source.specialize.Context, function: u64, arguments: []const source.static_value.Knowledge, policy: source.specialize.Policy = .{ .work = 1000000, .keys_per_function = 32, .depth = 512 } }` |
| `source.relation_record.Step` | struct | `{ successor: source.ast.Module, rule: source.relation_record.Rule }` |
| `program.SchemaTag` | enum | `(u8) { unit = 0, boolean = 1, i8 = 2, i16 = 3, i32 = 4, i64 = 5, u8 = 6, u16 = 7, u32 = 8, u64 = 9, bytes = 10, text = 11, product = 12, sum = 13, seq = 14, vector = 15, internal = 16, array = 17, bounded_bytes = 18, bounded_text = 19, enumeration = 20 }` |
| `program.Internal` | union | `(program.InternalTag) { computation: program.ComputationType, capability: u64, cell: struct { element: u64, region: u64 }, region: u64, resumption: program.ResumptionType, suspension_package: u64, abstract_resource: u64, borrowed: struct { value: u64, region: u64 } }` |
| `process_state.Node` | struct | `{ record: graph.Node, activation: ?process_state.Activation = null }` |
| `graph.Blob` | struct | `{ schema: u64, bytes: []const u8 }` |
| `program.Use` | enum | `(u8) { reusable = 0, affine = 1, linear = 2, multi = 3 }` |
| `source.activation_lower.RecoveryBinding` | struct | `{ source_function: u64, variable: u64, source_schema: u64, function: u64, slot: u64, schema: u64 }` |
| `coalescing_correspondence.Correspondence` | struct | `{ maps: [10][]const u64, regions: []const coalescing_correspondence.Region, locals: []const coalescing_witness.Local }` |
| `source.specialize.Context` | struct | `{ core: Digest, guest: Digest, observation: Digest, base_profile: Digest, admission_profile: Digest, compiler_policy: Digest }` |
| `source.specialize.Policy` | struct | `{ work: u64 = 1000000, keys_per_function: usize = 32, depth: usize = 512 }` |
| `source.specialize.FunctionProof` | struct | `{ before: u64, after: u64, arguments: []const source.static_value.Knowledge, body: ?usize = null }` |
| `source.specialize.ValueProof` | struct | `{ before: u64, after: u64, folded: bool = false, children: []const usize = &.{} }` |
| `source.specialize.TermProof` | struct | `{ before: u64, after: u64, values: []const usize = &.{}, children: []const usize = &.{}, selected: ?usize = null, callee: ?usize = null }` |
| `source.relation.Step` | struct | `{ successor: source.ast.Module, rule: source.relation.Rule }` |
| `program.Literal` | struct | `{ schema: u64, bytes: []const u8 }` |
| `program.Handler` | struct | `{ mode: program.Mode, input: u64, answer: u64, return_function: u64, clauses: []const program.Clause, state: []const u64 = &.{}, effects: []const u64 = &.{} }` |
| `program.Resource` | struct | `{ representation: u64, introducers: []const u64, eliminators: []const u64 }` |
| `source.ast.Value` | struct | `{ schema: u64, expression: union (enum(u2)) { variable: u64 = 0, literal: u64 = 1, primitive: struct { opcode: program.Opcode, operands: []const u64, immediate: u64 = 0, failures: []const program.InstructionFailure = &.{} } = 2, lambda: u64 = 3 } }` |
| `source.ast.Term` | union | `(enum(u5)) { value: u64 = 0, bind: struct { variable: u64, value: u64, next: u64 } = 1, conditional: struct { condition: u64, when_true: u64, when_false: u64 } = 2, call: struct { function: u64, arguments: []const u64 } = 3, apply: struct { computation: u64, arguments: []const u64 } = 4, perform: source.ast.Operation = 5, handle: struct { handler: u64, body: u64, arguments: []const u64 = &.{}, state: []const u64 = &.{} } = 6, resume_value: struct { resumption: u64, argument: u64 } = 7, resume_with: struct { resumption: u64, argument: u64, handler: u64, state: []const u64 = &.{} } = 8, resume_computation: struct { resumption: u64, computation: u64 } = 9, protect: struct { body: u64, cleanup: u64, arguments: []const u64 = &.{}, resource: ?u64 = null, loan_region: ?u64 = null } = 10, with_region: struct { region: u64, body: u64, arguments: []const u64 = &.{} } = 11, dispose: u64 = 12, fail: u64 = 13, yield_then: u64 = 14, match_sum: struct { value: u64, cases: []const struct { variable: u64, body: u64 } } = 15, unpack_product: struct { value: u64, variables: []const u64, body: u64 } = 16 }` |
| `source.relation_record.Rule` | union | `(enum(u3)) { relocation: source.relation_relocate.Maps = 0, identity: void = 1, scalar: source.relation.Scalar = 2, inline_call: u64 = 3, product_layout: []const source.relation.Layout = 4, specialization: []const u8 = 5 }` |
| `graph.ValueTag` | enum | `(u8) { scalar = 0, blob = 1, reference = 2, owned = 3 }` |
| `graph.BlobRef` | struct | `{ id: u64 }` |
| `graph.NodeRef` | struct | `{ id: u64 }` |
| `graph.OwnedRef` | struct | `{ node: graph.NodeRef }` |
| `program.InternalTag` | enum | `(u8) { computation = 0, capability = 1, cell = 2, region = 3, resumption = 4, suspension_package = 5, abstract_resource = 6, borrowed = 7 }` |
| `program.ComputationType` | struct | `{ parameters: []const u64, result: u64, effects: []const u64 = &.{}, capture_bound: []const u64 = &.{}, use: program.Use = .reusable, regions: []const u64 = &.{} }` |
| `program.ResumptionType` | struct | `{ effect: u64, input: u64, answer: u64, effects: []const u64 = &.{}, capture_bound: []const u64 = &.{}, handled: []const u64, escaping: []const u64 = &.{}, mode: program.Mode, use: program.Use, owned_regions: []const u64 = &.{}, obligations: bool = false }` |
| `graph.Node` | union | `(graph.NodeTag) { control: graph.Control, continuation: graph.Continuation, handler: struct { definition: u64, state: []const graph.Value, evidence: ?graph.NodeRef, region: ?graph.NodeRef = null }, attachment: struct { handler: graph.NodeRef, outer: ?graph.NodeRef, return_to: ?graph.NodeRef, phase: enum (u8) { active = 0, suspended = 1 } = .active, region: ?graph.NodeRef = null }, environment: struct { values: []const graph.Value, tail: ?graph.NodeRef }, aggregate: struct { schema: u64, tag: u64, fields: []const graph.Value }, region: struct { descriptor: u64, outer: ?graph.NodeRef, obligations: []const graph.OwnedRef }, region_scope: struct { source_block: u64, region: graph.NodeRef, return_to: ?graph.NodeRef }, injection: struct { continuation: graph.NodeRef }, protection: struct { source_block: u64, obligation: graph.OwnedRef, return_to: ?graph.NodeRef, evidence: ?graph.NodeRef, region: ?graph.NodeRef, loan: ?graph.NodeRef = null }, cleanup_return: struct { obligation: graph.OwnedRef, parent: ?graph.NodeRef, exit: graph.NodeRef }, disposal_return: struct { schema: u64, parent: ?graph.NodeRef, values: []const graph.Value = &.{} }, unwind: struct { cursor: ?graph.NodeRef, values: []const graph.Value = &.{} }, cell: struct { schema: u64, region: graph.NodeRef, value: ?graph.Value }, one_shot: graph.Capture, multi_template: graph.Capture, branch: struct { template: graph.NodeRef, attachment: graph.NodeRef, regions: []const struct { source: graph.NodeRef, target: graph.NodeRef } }, package: struct { schema: u64, continuation: graph.Value }, computation: struct { constructor: u64, environment: graph.NodeRef }, resource: struct { schema: u64, value: graph.Value }, borrow: struct { schema: u64, resource: graph.NodeRef, region: graph.NodeRef }, obligation: struct { source_block: u64, cleanup: ?graph.Value, resource: ?graph.Value = null, status: union (graph.ObligationStatusTag) { pending: void, running: graph.NodeRef, completed: void, failed: graph.Value } }, pending: struct { effect: u64, payload: graph.Value, continuation: graph.NodeRef, source_block: u64 }, exit: graph.Exit }` |
| `source.static_value.Knowledge` | union | `(enum(u2)) { dynamic: void = 0, known: program.Literal = 1, product: struct { schema: u64, fields: []const source.static_value.Knowledge } = 2 }` |
| `source.relation.Rule` | union | `(enum(u3)) { relocation: source.relation_relocate.Maps = 0, identity: void = 1, scalar: source.relation.Scalar = 2, inline_call: u64 = 3, product_layout: []const source.relation.Layout = 4, specialization: source.relation.Specialization = 5 }` |
| `program.Mode` | enum | `(u8) { deep = 0, shallow = 1 }` |
| `source.ast.Operation` | struct | `{ effect: u64, capability: ?u64 = null, payload: u64, bodies: []const u64 = &.{}, use_site_capabilities: []const u64 = &.{} }` |
| `source.relation_relocate.Maps` | struct | `{ schemas: []const ?u64 = &.{}, constants: []const ?u64 = &.{}, effects: []const ?u64 = &.{}, handlers: []const ?u64 = &.{}, resources: []const ?u64 = &.{}, variables: []const ?u64 = &.{}, values: []const ?u64 = &.{}, terms: []const ?u64 = &.{}, functions: []const ?u64 = &.{}, regions: []const source.relation_relocate.Region = &.{}, region_count: u64 = 0, constructors: []const ?u64 = &.{} }` |
| `source.relation.Scalar` | struct | `{ value: u64, rule: enum (u2) { fold = 0, identity = 1, projection = 2 } }` |
| `graph.NodeTag` | enum | `(u8) { control = 0, continuation = 1, handler = 2, attachment = 3, environment = 4, aggregate = 5, region = 6, region_scope = 7, injection = 8, protection = 9, cleanup_return = 10, disposal_return = 11, unwind = 12, cell = 13, one_shot = 14, multi_template = 15, branch = 16, package = 17, computation = 18, resource = 19, borrow = 20, obligation = 21, pending = 22, exit = 23 }` |
| `graph.Control` | struct | `{ block: u64, parent: ?graph.NodeRef = null, evidence: ?graph.NodeRef = null, region: ?graph.NodeRef = null }` |
| `graph.Continuation` | struct | `{ source_block: u64, parent: ?graph.NodeRef = null, evidence: ?graph.NodeRef = null, region: ?graph.NodeRef = null }` |
| `graph.Capture` | struct | `{ schema: u64, capture: ?graph.NodeRef, delimiter: graph.NodeRef, evidence: ?graph.NodeRef, use_site_capabilities: []const graph.Value = &.{} }` |
| `graph.Exit` | struct | `{ reason: union (graph.ExitReasonTag) { normal: graph.Value, failure: graph.Value, cancellation: void, abandoned: void }, cleanup_failures: []const graph.Value = &.{}, cancellation: ?Reason = null, stop: ?graph.NodeRef = null, outer: ?graph.NodeRef = null, discarded: []const graph.Value = &.{} }` |
| `process_state.Activation` | struct | `{ position: u64, scope: u64, bindings: []const process_state.Binding, owners: []const process_state.Owner }` |
| `source.relation_relocate.Reference` | struct | `{ kind: source.relation_relocate.Kind, id: u64 }` |
| `coalescing_correspondence.Region` | struct | `{ original: u64, current: u64 }` |
| `coalescing_witness.Local` | struct | `{ slots: []const u64, custody: []const u64 }` |
| `source.relation.Specialization` | struct | `{ request: source.specialize.Request, entry: u64, functions: []const source.specialize.FunctionProof, values: []const source.specialize.ValueProof, terms: []const source.specialize.TermProof }` |
| `program.Clause` | struct | `{ effect: u64, function: u64, resumption: u64 }` |
| `source.relation.Layout` | struct | `{ schema: u64, coordinates: []const u64 }` |
| `source.relation_relocate.Kind` | enum | `(u4) { schema = 0, constant = 1, effect = 2, handler = 3, resource = 4, region = 5, variable = 6, value = 7, term = 8, function = 9 }` |
| `program.Opcode` | enum | `(u8) { constant = 0, move = 1, integer_add = 2, integer_sub = 3, integer_mul = 4, integer_div = 5, equal = 6, less = 7, boolean_not = 8, product = 9, field = 10, variant = 11, variant_tag = 12, variant_payload = 13, sequence = 14, sequence_length = 15, sequence_get = 16, sequence_append = 17, sequence_concat = 18, sequence_pop = 19, computation = 20, cell_new = 21, cell_get = 22, cell_set = 23, clone_resumption = 24, package = 25, unpack = 26, resource_pack = 27, resource_unpack = 28, integer_rem = 29, integer_bit_not = 30, integer_bit_and = 31, integer_bit_or = 32, integer_bit_xor = 33, integer_convert = 34, enum_tag = 35, blob_length = 36, blob_concat = 37, blob_slice = 38, blob_compare = 39, blob_byte = 40, text_scalar = 41, text_integer = 42, sequence_set = 43, sequence_take = 44, blob_from_byte = 45, sequence_pop_last = 46, select = 47, blob_span = 48 }` |
| `source.relation_relocate.Region` | struct | `{ old: u64, new: u64 }` |
| `graph.ObligationStatusTag` | enum | `(u8) { pending = 0, running = 1, completed = 2, failed = 3 }` |
| `graph.ExitReasonTag` | enum | `(u8) { normal = 0, failure = 1, cancellation = 2, abandoned = 3 }` |
| `process_state.Binding` | struct | `{ slot: u64, value: graph.Value }` |
| `process_state.Owner` | struct | `{ scope: u64, slot: u64 }` |
| `program.InstructionFailure` | struct | `{ kind: program.Fault, value: u64 }` |
| `program.Fault` | enum | `(u8) { arithmetic_overflow = 0, division_by_zero = 1, capacity_exceeded = 2, invalid_utf8 = 3, invalid_index = 4, invalid_variant = 5 }` |

## Handle positions

Every parameter of a Host operation (a function whose first parameter is `*Host`) whose
type is a handle or optional handle, as `operation:parameter` with the Host at 0. Each simulated misuse event
passes an invalid handle of every kind in every one of these positions
(`src/boundary/sites.zig`, `src/direct/simulation.zig`), and each call must be refused with
`InvalidHandle` without changing a live object.

| Handle | Positions | Sites |
|---|---|---|
| `Prepared` | 18 | `derive:1, releasePrepared:1, hooksEnabled:1, retainRuntime:1, inspect:1, inspectDetailed:1, inspectOuter:1, start:1, restore:1, restoreCapsule:1, Diagnostics.derive:1, Diagnostics.deriveBase:1, Diagnostics.selection:1, Diagnostics.Certification.planned:1, Diagnostics.Certification.openReplay:1, Diagnostics.Certification.restoreReplay:1, Diagnostics.Certification.replay:1, Diagnostics.Certification.describePrepared:1` |
| `Resident` | 28 | `publish:1, beginAdvance:1, pump:1, checkpoint:1, residentRealization:1, residentRuntime:1, runtimeBinding:1, runtimeObservation:1, publishCapsule:1, realize:1, resolveRealization:1, takeCheckpoint:1, transferCheckpoint:1, transferCapsule:1, close:1, releaseResident:1, discardResident:1, Diagnostics.realization:1, Diagnostics.physical:1, Diagnostics.observeStatistics:1, Diagnostics.observeGuestCensus:1, Diagnostics.guestCensus:1, Diagnostics.statistics:1, Diagnostics.Certification.arm:1, Diagnostics.Certification.takeRecord:1, Diagnostics.Certification.adopt:1, Diagnostics.Certification.executing:1, Diagnostics.Certification.describeResident:1` |
| `RuntimeArtifact` | 16 | `copyRuntime:1, releaseRuntime:1, artifactIdentity:1, approvedRootIdentity:1, encodeRuntime:1, runtimeManifest:1, runtimeImage:1, validateRuntime:1, validateRuntimeAgainst:1, validateRuntimeAgainst:2, deriveRecord:1, prepareWithRuntime:3, restoreCapsule:5, realize:3, startExperiment:1, restoreExperiment:1` |
| `Experiment` | 6 | `beginExperiment:1, pumpExperiment:1, experimentSegment:1, checkpointExperiment:1, experimentStatus:1, releaseExperiment:1` |
| `Diagnostics.Certification.Replay` | 5 | `Diagnostics.Certification.nextReplayWork:1, Diagnostics.Certification.replayPosition:1, Diagnostics.Certification.advanceReplay:1, Diagnostics.Certification.saveReplay:1, Diagnostics.Certification.abandonReplay:1` |

## Types reached without a public name

These Kosmos types are reached by the boundary walk of the declarations above and have no
public name. A host names them through the declaration that reaches them.

| Type | Kind | Fields |
|---|---|---|
| `boundary.host.Metered(boundary.registry.Handle(boundary.host.Running))` | struct | `{ result: Error!Resident, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(boundary.host.Publication)` | struct | `{ result: Error!Publication, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(void)` | struct | `{ result: Error!void, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(boundary.host.Pump)` | struct | `{ result: Error!Pump, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(boundary.host.RootedCheckpoint)` | struct | `{ result: Error!RootedCheckpoint, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(semantic.capsule.Binding)` | struct | `{ result: Error!Capsule.Binding, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(boundary.host.RuntimeObservation)` | struct | `{ result: Error!RuntimeObservation, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(boundary.host.CapsuleReceipt)` | struct | `{ result: Error!CapsuleReceipt, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(semantic.capsule.SwitchDecision)` | struct | `{ result: Error!Capsule.SwitchDecision, remaining: ?u64, work: u64 }` |
| `boundary.host.Metered(boundary.host.ExperimentPump)` | struct | `{ result: Error!ExperimentPump, remaining: ?u64, work: u64 }` |
| `semantic.lineage_root.Approved` | struct | `{ identity: Digest, bytes: u64, source: Digest }` |
| `semantic.authored_root.Hooks` | struct | `{ control: ?u64 = null, storage: ?u64 = null }` |
| `interpreter_v2.runtime_types.CapturePhases` | struct | `{ base: u64 = 0, fallback: u64 = 0, initial: u64 = 0, parked: u64 = 0, replied: u64 = 0, stored: u64 = 0, stored_replied: u64 = 0, finished: u64 = 0, yielded: u64 = 0 }` |
| `interpreter_v2.store.Statistics` | struct | `{ added_nodes: u64 = 0, copied_blob_bytes: u64 = 0, traced_nodes: u64 = 0, traced_edges: u64 = 0, swept_slots: u64 = 0, journal_nodes: u64 = 0, journal_blobs: u64 = 0, aggregate_field_copies: u64 = 0, owned_blob_bytes: u64 = 0, collection_index_checks: u64 = 0, collection_range_checks: u64 = 0, retirement_table_entries: u64 = 0, blob_retirements: u64 = 0, base_field_evaluations: u64 = 0, base_move_slot_reads: u64 = 0, field_projection_hits: u64 = 0, field_projection_scans: u64 = 0, element_projection_hits: u64 = 0 }` |
| `semantic.session.Selection` | union | `(enum(u2)) { base: void = 0, pending: void = 1, compiled: void = 2, refused: compiled.code.Refusal = 3 }` |
| `semantic.plans.Statistics` | struct | `{ hits: u64, misses: u64, builds: u64, evictions: u64 }` |
| `compiled.session.Deopts` | struct | `{ fuel: u64 = 0, depth: u64 = 0, allocation: u64 = 0, reopts: u64 = 0, blocked: u64 = 0, retired: u64 = 0 }` |
| `compiled.code.Refusal` | union | `(enum(u3)) { unsupported_target: void = 0, allocation: void = 1, reference_limit: void = 2, lowering: struct { image: compiled.role_contracts.Role, reason: error{Capacity, DuplicateDestination, InvalidBridge, InvalidBuffers, InvalidCallingConvention, InvalidEffect, InvalidFamily, InvalidFlags, InvalidLength, InvalidOwnership, InvalidProgram, InvalidReference, InvalidScalar, InvalidSchema, InvalidState, InvalidTag, InvalidTranslation, InvalidUtf8, InvalidValue, LimitExceeded, LiteralExtent, LivenessShape, NonCanonical, NotInteger, OutOfMemory, OverwrittenOwner, PreparationCapacity, RelationLimit, Truncated, TypeMismatch, UnavailableSlot, UnsupportedBaseDeclaration, UnsupportedBaseOperation, UnsupportedBaseSchema, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit}, block: ?u64 } = 3, validation: struct { image: compiled.role_contracts.Role, at: compiled.verify.Diagnostic } = 4, literal_extent: struct { image: compiled.role_contracts.Role, index: u64, extent: compiled.literals.Extent } = 5, capacity: struct { image: compiled.role_contracts.Role, required_bytes: u64 } = 6, guest_extent: struct { guest: Digest, extent: compiled.literals.Extent } = 7 }` |
| `semantic.root_exports.Statistics` | struct | `{ hits: u64, misses: u64, evictions: u64, refusals: u64, contended: u64, indexed_bytes: u64, retained_bytes: u64 }` |
| `semantic.lineage_checks.Statistics` | struct | `{ hits: u64, misses: u64, records: u64, evictions: u64, refusals: u64, resumes: u64, declines: u64, contended: u64, indexed_bytes: u64, retained_bytes: u64 }` |
| `semantic.certification.Field` | enum | `(u3) { result = 0, work = 1, outcome = 2, checkpoint = 3, trace = 4, guest_work = 5, event = 6, end = 7 }` |
| `semantic.certification.Reason` | enum | `(u3) { open = 0, start = 1, capture = 2, restore = 3, origin = 4 }` |
| `compiled.role_contracts.Role` | enum | `(u8) { main = 0, projector = 1, storage = 2, clone_context = 3, clone_rebase = 4 }` |
| `compiled.verify.Diagnostic` | struct | `{ function: u32 = 0, block: u32 = 0, position: u32 = 0, reason: compiled.verify.Reason = .image }` |
| `compiled.literals.Extent` | struct | `{ bytes: u64 = 0, limit: u64 = 16777216, requested: u64 = 0, kind: compiled.literals.Limit = .bytes }` |
| `compiled.verify.Reason` | enum | `(u5) { image = 0, bounds = 1, summary = 2, charge = 3, guard = 4, code = 5, source = 6, refund = 7, operand = 8, owned = 9, drop = 10, destination = 11, dead = 12, ownership = 13, terminator = 14, edge = 15, move = 16, dup = 17, spill = 18, effect = 19, released = 20, class = 21, immediate = 22, handler = 23 }` |
| `compiled.literals.Limit` | enum | `(u2) { bytes = 0, length = 1, address = 2 }` |
