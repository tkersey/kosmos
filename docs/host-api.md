# Kosmos host API

This reference is generated from the public declarations of `src/root.zig` by
`zig build generate-host-api`; `zig build check-host-api` fails when it differs from them.
Struct fields show their defaults.

The stable contract of Kosmos 9.4.0 is every declaration under `kosmos` except
`kosmos.Diagnostics` and `kosmos.Programs`. Those two namespaces are outside the stable
contract and may change in any 9.x release. The laws behind these declarations are in
[executable semantics](executable-semantics.md#host-algebra).
## Stable contract

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.package_version` | value | `*const [5]u8 = "9.4.0"` |
| `kosmos.Host` | opaque |  |
| `kosmos.Host.Capacities` | struct | `{ prepared: u16, resident: u16, runtime: u16, experiment: u16 = 0 }` |
| `kosmos.Host.create` | fn | `fn (Allocator, Host.Capacities) error{OutOfMemory}!*Host` |
| `kosmos.Host.destroy` | fn | `fn (*Host) error{Busy}!void` |
| `kosmos.Host.admitRuntime` | fn | `fn (*Host, Allocator, []const u8, Digest) Error!RuntimeArtifact` |
| `kosmos.Host.copyRuntime` | fn | `fn (*Host, RuntimeArtifact) Error!RuntimeArtifact` |
| `kosmos.Host.releaseRuntime` | fn | `fn (*Host, RuntimeArtifact) error{Busy, InvalidHandle}!void` |
| `kosmos.Host.artifactIdentity` | fn | `fn (*Host, RuntimeArtifact) Error!Digest` |
| `kosmos.Host.approvedRootIdentity` | fn | `fn (*Host, RuntimeArtifact) Error!Digest` |
| `kosmos.Host.encodeRuntime` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error![]u8` |
| `kosmos.Host.runtimeManifest` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error!Manifest` |
| `kosmos.Host.runtimeImage` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error![]u8` |
| `kosmos.Host.validateRuntime` | fn | `fn (*Host, RuntimeArtifact, Allocator) Error!void` |
| `kosmos.Host.validateRuntimeAgainst` | fn | `fn (*Host, RuntimeArtifact, RuntimeArtifact, Allocator) Error!void` |
| `kosmos.Host.deriveRecord` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, Compiler.RecordProposal, Compiler.DeriveOptions) Error![]u8` |
| `kosmos.Host.prepare` | fn | `fn (*Host, Allocator, []const u8, Realization) Error!Prepared` |
| `kosmos.Host.prepareWithRuntime` | fn | `fn (*Host, Allocator, []const u8, RuntimeArtifact) Error!Prepared` |
| `kosmos.Host.derive` | fn | `fn (*Host, Prepared, Realization) Error!Prepared` |
| `kosmos.Host.releasePrepared` | fn | `fn (*Host, Prepared) error{Busy, InvalidHandle}!void` |
| `kosmos.Host.hooksEnabled` | fn | `fn (*Host, Prepared) Error!bool` |
| `kosmos.Host.retainRuntime` | fn | `fn (*Host, Prepared) Error!RuntimeArtifact` |
| `kosmos.Host.inspect` | fn | `fn (*Host, Prepared, Allocator, []const u8, Views.Scope, ?[]const bool) Error![]u8` |
| `kosmos.Host.inspectDetailed` | fn | `fn (*Host, Prepared, Allocator, []const u8, Views.Scope, Views.Disclosure) Error![]u8` |
| `kosmos.Host.inspectOuter` | fn | `fn (*Host, Prepared, Allocator, []const u8, Views.Disclosure, Digest) Error![]u8` |
| `kosmos.Host.start` | fn | `fn (*Host, Prepared, Allocator, []const u8) Error!Resident` |
| `kosmos.Host.restore` | fn | `fn (*Host, Prepared, Allocator, []const u8) Error!Resident` |
| `kosmos.Host.restoreCapsule` | fn | `fn (*Host, Prepared, Allocator, []const u8, Capsule.Verifier) Error!Resident` |
| `kosmos.Host.publish` | fn | `fn (*Host, Resident, Destination, Control, Publish) Error!Publication` |
| `kosmos.Host.beginAdvance` | fn | `fn (*Host, Resident, Control, u64) Error!void` |
| `kosmos.Host.pump` | fn | `fn (*Host, Resident, u64) Error!Pump` |
| `kosmos.Host.checkpoint` | fn | `fn (*Host, Resident, Allocator) Error![]u8` |
| `kosmos.Host.residentRealization` | fn | `fn (*Host, Resident) Error!Realization` |
| `kosmos.Host.residentRuntime` | fn | `fn (*Host, Resident) Error!RuntimeArtifact` |
| `kosmos.Host.runtimeBinding` | fn | `fn (*Host, Resident) Error!Capsule.Binding` |
| `kosmos.Host.runtimeObservation` | fn | `fn (*Host, Resident, Allocator) Error!RuntimeObservation` |
| `kosmos.Host.publishCapsule` | fn | `fn (*Host, Resident, Allocator, Capsule.Kind, Capsule.Provenance) Error!CapsuleReceipt` |
| `kosmos.Host.realize` | fn | `fn (*Host, Resident, Capsule.Binding, RuntimeArtifact, Capsule.Provenance, Capsule.SwitchOwner) Error!Capsule.SwitchDecision` |
| `kosmos.Host.resolveRealization` | fn | `fn (*Host, Resident, Capsule.SwitchOwner) Error!Capsule.SwitchDecision` |
| `kosmos.Host.takeCheckpoint` | fn | `fn (*Host, Resident, Allocator) Error![]u8` |
| `kosmos.Host.transferCheckpoint` | fn | `fn (*Host, Resident, Checkpoint) Error!void` |
| `kosmos.Host.transferCapsule` | fn | `fn (*Host, Resident, CapsuleReceipt, Capsule.Kind) Error!void` |
| `kosmos.Host.close` | fn | `fn (*Host, Resident) Error!void` |
| `kosmos.Host.releaseResident` | fn | `fn (*Host, Resident) Error!void` |
| `kosmos.Host.discardResident` | fn | `fn (*Host, Resident) error{Busy, InvalidHandle}!void` |
| `kosmos.Host.startExperiment` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, []const u8) Error!Experiment` |
| `kosmos.Host.restoreExperiment` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, []const u8) Error!Experiment` |
| `kosmos.Host.beginExperiment` | fn | `fn (*Host, Experiment, ExperimentControl, u64) Error!void` |
| `kosmos.Host.pumpExperiment` | fn | `fn (*Host, Experiment, u64) Error!ExperimentPump` |
| `kosmos.Host.experimentSegment` | fn | `fn (*Host, Experiment, Allocator) Error!ExperimentSegment` |
| `kosmos.Host.checkpointExperiment` | fn | `fn (*Host, Experiment, Allocator) Error![]u8` |
| `kosmos.Host.experimentStatus` | fn | `fn (*Host, Experiment) error{Busy, InvalidHandle}!ExperimentStatus` |
| `kosmos.Host.releaseExperiment` | fn | `fn (*Host, Experiment) error{Busy, InvalidHandle}!void` |
| `kosmos.Prepared` | handle | `{ _ }` |
| `kosmos.Resident` | handle | `{ _ }` |
| `kosmos.RuntimeArtifact` | handle | `{ _ }` |
| `kosmos.Experiment` | handle | `{ _ }` |
| `kosmos.Realization` | enum | `{ core, direct }` |
| `kosmos.default_realization` | value | `Realization = .direct` |
| `kosmos.Control` | union | `{ none: void, reply: []const u8, resume_yield: void, cancel: Reason }` |
| `kosmos.Reason` | union | `{ text: []const u8, bytes: []const u8 }` |
| `kosmos.Publish` | struct | `{ quantum: ?u64 = null, checkpoint: CheckpointMode = .none, trace_buffer: ?[]u8 = null }` |
| `kosmos.Destination` | union | `{ encoded: Allocator, buffer: []u8 }` |
| `kosmos.CheckpointMode` | enum | `{ none, inline_state, receipt }` |
| `kosmos.Publication` | struct | `{ outcome: Published, checkpoint: ?Checkpoint, trace: ?Instrumentation.Output, guest_work: u64 }` |
| `kosmos.Published` | union | `{ encoded: []u8, buffer: usize }` |
| `kosmos.Checkpoint` | struct | `{ state: []u8, pending_digest: ?Digest, ticket: Ticket }` |
| `kosmos.CapsuleReceipt` | struct | `{ capsule: []u8, ticket: Ticket }` |
| `kosmos.Ticket` | struct | `{ issuer: u64, generation: u64, outer_revision: ?u64, kind: ?Capsule.Kind }` |
| `kosmos.RuntimeObservation` | struct | `{ observation: []u8, guest_work: u64, binding: Capsule.Binding }` |
| `kosmos.Observation` | union | `{ progressed: void, yielded: void, requested: struct { effect: u64, payload: []const u8 }, completed: []const u8, failed: struct { value: []const u8, cleanup_failures: []const []const u8, cancellation: ?Reason }, cancelled: struct { reason: Reason, cleanup_failures: []const []const u8 } }` |
| `kosmos.Pump` | union | `{ suspended: void, cut: Cut, observation: void, projection: void, closed: void }` |
| `kosmos.Cut` | struct | `{ status: Status, guest_work: u64, trace: ?Instrumentation.Trace = null }` |
| `kosmos.Status` | enum | `{ active, yielded, parked, unwinding, completed, failed, cancelled }` |
| `kosmos.Manifest` | struct | `{ image: Digest, source: Digest, guest: ?Digest, specialization: ?Digest, hooks: Instrumentation.Hooks, code_bytes: u64, evidence_bytes: u64, horos_package: []u8, zig: []u8, policy: []u8, requirements: Manifest.Requirements, lineage: ?Manifest.Lineage, text: []u8 }` |
| `kosmos.Manifest.Requirements` | struct | `{ base: []u8, admission: []u8, bridge: []u8 }` |
| `kosmos.Manifest.Lineage` | struct | `{ root: Digest, parent: Digest, generic_source: Digest, selected_source: Digest, checker: []u8, input: enum { program_and_initial, initial } }` |
| `kosmos.Requirements` | struct | `{ base: []const u8, admission: []const u8, bridge: []const u8 }` |
| `kosmos.ExperimentControl` | union | `{ none: void, answer: []const u8, resume_yield: void, cancel: Reason }` |
| `kosmos.ExperimentSegment` | struct | `{ checkpoint: []u8, observation: []u8, guest_work: u64, stage: ExperimentStatus.Stage }` |
| `kosmos.ExperimentPump` | union | `{ suspended: void, complete: ExperimentSegment }` |
| `kosmos.ExperimentStatus` | struct | `{ phase: ExperimentStatus.Phase, stage: ExperimentStatus.Stage, guest_work: u64 }` |
| `kosmos.ExperimentStatus.Phase` | enum | `{ initializing, advancing, observing, projecting, ready }` |
| `kosmos.ExperimentStatus.Stage` | enum | `{ initialized, advanced }` |
| `kosmos.Digest` | type | `[32]u8` |
| `kosmos.Error` | error set | `error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}` |
| `kosmos.Capsule` | namespace |  |
| `kosmos.Capsule.identity` | value | `*const [24]u8 = "kosmos.runtime-capsule/1"` |
| `kosmos.Capsule.Kind` | enum | `{ guest_cut, outer_execution }` |
| `kosmos.Capsule.Reference` | struct | `{ digest: Digest, bytes: u64 }` |
| `kosmos.Capsule.Record` | struct | `{ contract: []const u8 = "kosmos.runtime-capsule/1", kind: Capsule.Kind, source: Digest, artifact: Capsule.Reference, realization: struct { image: Capsule.Reference, identity: Digest }, guest: struct { image: Capsule.Reference, identity: Digest }, checkpoint: Capsule.Reference, initial: Capsule.Reference, command: Capsule.Reference, requirements: Requirements, last_cut: ?Cut, guest_revision: u64, outer_revision: u64, operation: ?Capsule.Operation, disposition: Capsule.Disposition, dependencies: []const Capsule.Reference, provenance: Capsule.Provenance }` |
| `kosmos.Capsule.Disposition` | enum | `{ initializing, consumed, completed }` |
| `kosmos.Capsule.Operation` | enum | `{ initialize, advance, observe, project, finish }` |
| `kosmos.Capsule.Provenance` | struct | `{ execution: Digest, custody: Digest, publication: ?Capsule.Reference }` |
| `kosmos.Capsule.Binding` | struct | `{ artifact: Capsule.Reference, guest_revision: u64, outer_revision: u64, generation: u64 }` |
| `kosmos.Capsule.Verifier` | struct | `{ context: *anyopaque, claim: *const fn (*anyopaque, Capsule.Reference, Capsule.Record, Capsule.Reference) Capsule.ClaimError!void }` |
| `kosmos.Capsule.ClaimError` | error set | `error{UnauthorizedCapsule}` |
| `kosmos.Capsule.SwitchOwner` | struct | `{ context: *anyopaque, publish: *const fn (*anyopaque, Capsule.Binding, []const u8, []const u8) Capsule.SwitchDecision }` |
| `kosmos.Capsule.SwitchDecision` | enum | `{ committed, rejected, uncertain }` |
| `kosmos.Capsule.Envelope` | struct | `{ record: Capsule.Record, checkpoint: []const u8, initial: []const u8, command: []const u8 }` |
| `kosmos.Capsule.Command` | union | `{ advance: struct { control: ExperimentControl, quantum: u64 }, observe: void, project: void, finish: void }` |
| `kosmos.Capsule.OuterView` | struct | `{ contract: []const u8 = "kosmos.outer-view/1", capsule: Capsule.Record, state: Views.DetailedView }` |
| `kosmos.Capsule.read` | fn | `fn (Allocator, []const u8) Error!Capsule.Envelope` |
| `kosmos.Capsule.readCommand` | fn | `fn (Allocator, []const u8) Error!Capsule.Command` |
| `kosmos.Capsule.outerViewSchema` | fn | `fn (Allocator) Error![]u8` |
| `kosmos.Views` | namespace |  |
| `kosmos.Views.Disclosure` | struct | `{ nodes: ?[]const bool = null, values: Views.ValueAccess = .none, blobs: []const Views.BlobRange = &.{}, snapshot: bool = false }` |
| `kosmos.Views.ValueAccess` | union | `{ none: void, nodes: []const bool, fields: []const Views.FieldSelection }` |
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
| `kosmos.Views.Coverage` | enum | `{ not_requested, partial, complete }` |
| `kosmos.Views.GuestView` | struct | `{ binding: Views.Binding, complete_graph: bool, nodes: []const Views.Node, roots: []const Views.Root, edges: []const Views.Edge }` |
| `kosmos.Views.DetailedView` | struct | `{ contract: []const u8 = "kosmos.guest-view/2", metadata: Views.GuestView, value_coverage: Views.Coverage, values: []const Views.TypedValue, structures: []const Views.Structure, schemas: []const Views.Schema, blobs: []const Views.BlobSlice, snapshot: ?Views.Snapshot = null }` |
| `kosmos.Views.Snapshot` | struct | `{ program_identity: Digest, status: Status, roots: graph.Roots, nodes: []const process_state.Node, blobs: []const graph.Blob = &.{} }` |
| `kosmos.Views.Scope` | struct | `{ checkpoint: Digest, execution: Digest, guest_revision: u64, realization_revision: u64, disclosure: Digest }` |
| `kosmos.Views.schema` | fn | `fn (Allocator) Error![]u8` |
| `kosmos.Views.detailedSchema` | fn | `fn (Allocator) Error![]u8` |
| `kosmos.Analysis` | namespace |  |
| `kosmos.Analysis.InterpretationInput` | struct | `{ arguments: []const u8, assumptions: []const []const u8, guest_quantum: u64 }` |
| `kosmos.Analysis.InterpretationOutput` | struct | `{ guest: Digest, assumptions: []const []const u8, applied: u64, guest_work: u64, stopping: Analysis.Stop, observation: Observation, state: Views.Snapshot, requests: []const Analysis.AssumedRequest }` |
| `kosmos.Analysis.Stop` | enum | `{ terminal, missing_assumption, quantum, yielded }` |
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
| `kosmos.Compiler.checker_identity` | value | `*const [24]u8 = "kosmos.source-relation/1"` |
| `kosmos.Compiler.Policy` | struct | `{ work: u64 = 8000000, keys_per_function: usize = 128, depth: usize = 1024 }` |
| `kosmos.Compiler.Options` | struct | `{ horos_package: []const u8 = "horos-8.1.0-flclaFUyWwCl9i01zOWnYBP9dkda_CL0XC7trjnM4E_O", hooks: Instrumentation.Hooks = .{ .control = false, .storage = false }, policy: Compiler.Policy = .{ .work = 8000000, .keys_per_function = 128, .depth = 1024 } }` |
| `kosmos.Compiler.RecordProposal` | struct | `{ selected: source.ast.Module, steps: []const source.relation_record.Step, interfaces: ?Compiler.Interfaces = null }` |
| `kosmos.Compiler.DeriveOptions` | struct | `{ horos_package: []const u8 = "horos-8.1.0-flclaFUyWwCl9i01zOWnYBP9dkda_CL0XC7trjnM4E_O" }` |
| `kosmos.Compiler.Interfaces` | struct | `{ roles: []const Compiler.SourceRole, entries: Compiler.SourceEntries, helpers: [4]u64, layout: Compiler.Layout, input: enum { program_and_initial, initial } }` |
| `kosmos.Compiler.Source` | union | `{ lowering: Compiler.Lowering, transport: Compiler.Transport }` |
| `kosmos.Compiler.ExportedSource` | struct | `{ approved_root: Digest, source: Compiler.Source }` |
| `kosmos.Compiler.Lowering` | struct | `{ realization: Digest, image: Digest, emitter: Digest, guest: ?Digest, requirements: Requirements, bridge: program.Effect, generic: Compiler.SourceModule, selected: Compiler.SourceModule, helpers: [4]Compiler.SourceHelper, generic_entries: Compiler.SourceEntries, selected_entries: Compiler.SourceEntries, generic_roles: [9]Compiler.SourceRole, selected_roles: []const Compiler.SourceRole, generic_pure_entries: [6]Compiler.PureEntry, parameters: []const source.activation_lower.RecoveryBinding, anchors: []const Compiler.Anchor, branch_returns: []const u64, template_entries: []const u64, evidence: Compiler.Evidence, construction: ?Compiler.Construction = null, lineage: ?Compiler.Lineage = null }` |
| `kosmos.Compiler.Transport` | struct | `{ realization: Digest, image: Digest, emitter: Digest, guest: ?Digest, requirements: Requirements, bridge: program.Effect, generic: Compiler.SourceModule, selected: Compiler.SourceModule, helpers: [4]Compiler.SourceHelper, generic_entries: Compiler.SourceEntries, selected_entries: Compiler.SourceEntries, generic_roles: [9]Compiler.SourceRole, selected_roles: []const Compiler.SourceRole, generic_pure_entries: [6]Compiler.PureEntry, parameters: []const source.activation_lower.RecoveryBinding, anchors: []const Compiler.Anchor, branch_returns: []const u64, template_entries: []const u64, evidence: struct { transport: []const u8, derivation: ?Compiler.Derivation } }` |
| `kosmos.Compiler.SourceModule` | struct | `{ module: source.ast.Module, digest: Digest }` |
| `kosmos.Compiler.SourceHelper` | struct | `{ role: enum { projector, storage, clone_context, clone_rebase }, source: Compiler.SourceModule, image: Digest }` |
| `kosmos.Compiler.SourceEntries` | struct | `{ service: u64, branch_returns: []const u64, templates: []const u64 }` |
| `kosmos.Compiler.SourceRole` | struct | `{ function: u64, role: Compiler.Role, ordinals: []const u32 }` |
| `kosmos.Compiler.PureEntry` | struct | `{ role: enum { initialize, step, respond, observe, hydrate, project }, function: u64, signature: source.ast.Function }` |
| `kosmos.Compiler.Evidence` | struct | `{ recovery: source.activation_lower.RecoveryEvidence, derivation: ?Compiler.Derivation }` |
| `kosmos.Compiler.Derivation` | struct | `{ residual: source.ast.Module, request: source.specialize.Request, functions: []const source.specialize.FunctionProof, values: []const source.specialize.ValueProof, terms: []const source.specialize.TermProof }` |
| `kosmos.Compiler.Construction` | struct | `{ root: []const u8, guest: []const u8, prefix: u64, steps: []const source.relation.Step, selected: ?source.ast.Module, interfaces: Compiler.Interfaces, recovery: source.activation_lower.RecoveryEvidence }` |
| `kosmos.Compiler.Lineage` | struct | `{ root: Digest, parent: Digest, generic_source: Digest, selected_source: Digest, checker: []const u8, input: enum { program_and_initial, initial } }` |
| `kosmos.Compiler.Anchor` | struct | `{ function: u64, role: Compiler.Role, parameters: []const Compiler.Parameter }` |
| `kosmos.Compiler.Layout` | struct | `{ service_machine: u64 = 0, machine_program: u64 = 0, clone_machine: u64 = 0 }` |
| `kosmos.Compiler.Role` | enum | `{ published_service, committed_service, committed_machine, clone_context, clone_rebase }` |
| `kosmos.Compiler.Parameter` | struct | `{ ordinal: u64, slot: u64, schema: u64 }` |
| `kosmos.Compiler.compile` | fn | `fn (Allocator, ?[]const u8, Compiler.Options) Error![]u8` |
| `kosmos.Compiler.exportSource` | fn | `fn (Allocator, []const u8, Digest) Error!Compiler.ExportedSource` |

## kosmos.Diagnostics: unstable

Observations and selections outside the semantic contract: registry census, statistics,
and the lockstep realization.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Diagnostics` | namespace |  |
| `kosmos.Diagnostics.Realization` | enum | `{ core, direct, lockstep }` |
| `kosmos.Diagnostics.Statistics` | struct | `{ state_projections: u64 = 0, pending_bindings: u64 = 0, expected_binding_checks: u64 = 0, reused_expected_bindings: u64 = 0, transitions: u64 = 0, base_transitions: u64 = 0, dispatches: u64 = 0, batched_scalar_operations: u64 = 0, tail_frame_reuses: u64 = 0, tail_frame_reuse_fallbacks: u64 = 0, stack_argument_calls: u64 = 0, heap_argument_calls: u64 = 0, early_blob_collections: u64 = 0, direct_clauses: u64 = 0, one_shot_captures: u64 = 0, multi_templates: u64 = 0, branch_activations: u64 = 0, storage: interpreter_v2.store.Statistics = .{ .added_nodes = 0, .copied_blob_bytes = 0, .traced_nodes = 0, .traced_edges = 0, .swept_slots = 0, .journal_nodes = 0, .journal_blobs = 0, .aggregate_field_copies = 0, .owned_blob_bytes = 0, .collection_index_checks = 0, .collection_range_checks = 0, .retirement_table_entries = 0, .blob_retirements = 0, .base_field_evaluations = 0, .base_move_slot_reads = 0, .field_projection_hits = 0, .field_projection_scans = 0, .element_projection_hits = 0 }, snapshot: graph_order.Statistics = .{ .nodes = 0, .edges = 0, .blobs = 0, .remapped_nodes = 0, .stored_payload_bytes = 0, .interning_hash_bytes = 0, .interning_comparisons = 0 } }` |
| `kosmos.Diagnostics.refusal` | fn | `fn () []const u8` |
| `kosmos.Diagnostics.Census` | struct | `{ prepared: usize, resident: usize, runtime: usize, experiment: usize = 0 }` |
| `kosmos.Diagnostics.census` | fn | `fn (*Host) error{Busy}!Diagnostics.Census` |
| `kosmos.Diagnostics.prepare` | fn | `fn (*Host, Allocator, []const u8, Diagnostics.Realization) Error!Prepared` |
| `kosmos.Diagnostics.derive` | fn | `fn (*Host, Prepared, Diagnostics.Realization) Error!Prepared` |
| `kosmos.Diagnostics.realization` | fn | `fn (*Host, Resident) Error!Diagnostics.Realization` |
| `kosmos.Diagnostics.observeStatistics` | fn | `fn (*Host, Resident) Error!void` |
| `kosmos.Diagnostics.statistics` | fn | `fn (*Host, Resident) error{Busy, InvalidHandle}!Diagnostics.Statistics` |

## kosmos.Programs: unstable

Horos programs and program indexes that Kosmos ships as a library.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Programs` | namespace |  |
| `kosmos.Programs.RetentionResult` | struct | `{ binding: Views.Binding, conclusion: enum { reachable, absent_complete, unknown_partial }, root: ?Views.Root, path: []const Views.Edge }` |
| `kosmos.Programs.SourceReferences` | struct | `{ source: Digest, users: []const []const []const source.relation_relocate.Reference }` |
| `kosmos.Programs.retentionQuery` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.divergenceQuery` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.exampleGuestAnalysis` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidScope, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidState, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.sourceReferences` | fn | `fn (Allocator, source.ast.Module) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRelation, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedRelation, UnsupportedVersion, ValueWorkLimit, WorkLimit}!Programs.SourceReferences` |

## kosmos_recovery

The checked module is `src/root.zig` built over the checked compiler, so it declares every
name above. These are the declarations whose types differ.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Compiler.Options` | struct | `{ horos_package: []const u8 = "horos-8.1.0-flclaFUyWwCl9i01zOWnYBP9dkda_CL0XC7trjnM4E_O", hooks: Instrumentation.Hooks = .{ .control = false, .storage = false }, policy: Compiler.Policy = .{ .work = 8000000, .keys_per_function = 128, .depth = 1024 }, scalar_field_reuse: bool = false }` |

## Handle positions

Every parameter of a Host operation (a function whose first parameter is `*Host`) whose
type is a handle, as `operation:parameter` with the Host at 0. Each simulated misuse event
passes an invalid handle of every kind in every one of these positions
(`src/boundary/sites.zig`, `src/direct/simulation.zig`), and each call must be refused with
`InvalidHandle` without changing a live object.

| Handle | Positions | Sites |
|---|---|---|
| `Prepared` | 11 | `derive:1, releasePrepared:1, hooksEnabled:1, retainRuntime:1, inspect:1, inspectDetailed:1, inspectOuter:1, start:1, restore:1, restoreCapsule:1, Diagnostics.derive:1` |
| `Resident` | 20 | `publish:1, beginAdvance:1, pump:1, checkpoint:1, residentRealization:1, residentRuntime:1, runtimeBinding:1, runtimeObservation:1, publishCapsule:1, realize:1, resolveRealization:1, takeCheckpoint:1, transferCheckpoint:1, transferCapsule:1, close:1, releaseResident:1, discardResident:1, Diagnostics.realization:1, Diagnostics.observeStatistics:1, Diagnostics.statistics:1` |
| `RuntimeArtifact` | 15 | `copyRuntime:1, releaseRuntime:1, artifactIdentity:1, approvedRootIdentity:1, encodeRuntime:1, runtimeManifest:1, runtimeImage:1, validateRuntime:1, validateRuntimeAgainst:1, validateRuntimeAgainst:2, deriveRecord:1, prepareWithRuntime:3, realize:3, startExperiment:1, restoreExperiment:1` |
| `Experiment` | 6 | `beginExperiment:1, pumpExperiment:1, experimentSegment:1, checkpointExperiment:1, experimentStatus:1, releaseExperiment:1` |

## Types reached without a public name

These Kosmos types are reached by the boundary walk of the declarations above and have no
public name. A host names them through the declaration that reaches them.

| Type | Kind | Fields |
|---|---|---|
| `interpreter_v2.store.Statistics` | struct | `{ added_nodes: u64 = 0, copied_blob_bytes: u64 = 0, traced_nodes: u64 = 0, traced_edges: u64 = 0, swept_slots: u64 = 0, journal_nodes: u64 = 0, journal_blobs: u64 = 0, aggregate_field_copies: u64 = 0, owned_blob_bytes: u64 = 0, collection_index_checks: u64 = 0, collection_range_checks: u64 = 0, retirement_table_entries: u64 = 0, blob_retirements: u64 = 0, base_field_evaluations: u64 = 0, base_move_slot_reads: u64 = 0, field_projection_hits: u64 = 0, field_projection_scans: u64 = 0, element_projection_hits: u64 = 0 }` |
