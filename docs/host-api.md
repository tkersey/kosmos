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
| `kosmos.Host.deriveRecord` | fn | `fn (*Host, RuntimeArtifact, Allocator, []const u8, Compiler.RecordProposal) Error![]u8` |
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
| `kosmos.Compiler.Options` | struct | `{ hooks: Instrumentation.Hooks = .{ .control = false, .storage = false }, policy: Compiler.Policy = .{ .work = 8000000, .keys_per_function = 128, .depth = 1024 } }` |
| `kosmos.Compiler.horos_package` | value | `*const [56]u8 = "horos-8.1.0-flclaFUyWwCl9i01zOWnYBP9dkda_CL0XC7trjnM4E_O"` |
| `kosmos.Compiler.RecordProposal` | struct | `{ selected: source.ast.Module, steps: []const source.relation_record.Step, interfaces: ?Compiler.Interfaces = null }` |
| `kosmos.Compiler.SourceReferences` | struct | `{ source: Digest, users: []const []const []const source.relation_relocate.Reference }` |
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
| `kosmos.Compiler.sourceReferences` | fn | `fn (Allocator, source.ast.Module) Error!Compiler.SourceReferences` |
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
| `kosmos.Diagnostics.prepare` | fn | `fn (*Host, Allocator, []const u8, Diagnostics.Realization) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!Prepared` |
| `kosmos.Diagnostics.derive` | fn | `fn (*Host, Prepared, Diagnostics.Realization) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!Prepared` |
| `kosmos.Diagnostics.realization` | fn | `fn (*Host, Resident) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!Diagnostics.Realization` |
| `kosmos.Diagnostics.observeStatistics` | fn | `fn (*Host, Resident) error{Busy, Capacity, Failure, GuestCutUnavailable, InvalidDisclosure, InvalidHandle, InvalidInput, InvalidState, Limit, OutOfMemory, PublicationUncertain, RegistryFull, UnauthorizedCapsule, Unsupported}!void` |
| `kosmos.Diagnostics.statistics` | fn | `fn (*Host, Resident) error{Busy, InvalidHandle}!Diagnostics.Statistics` |

## kosmos.Programs: unstable

Horos programs and program indexes that Kosmos ships as a library.

| Declaration | Kind | Type |
|---|---|---|
| `kosmos.Programs` | namespace |  |
| `kosmos.Programs.RetentionResult` | struct | `{ binding: Views.Binding, conclusion: enum { reachable, absent_complete, unknown_partial }, root: ?Views.Root, path: []const Views.Edge }` |
| `kosmos.Programs.retentionQuery` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.divergenceQuery` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |
| `kosmos.Programs.exampleGuestAnalysis` | fn | `fn (Allocator) error{CallPatternLimit, Capacity, CommonTailLimit, ConstructorContextLimit, ContextCompressionLimit, ContificationLimit, DuplicateDestination, EqualityWorkLimit, EvidenceWorkLimit, ExpressionWorkLimit, HandlerWorkLimit, InlineLimit, InvalidAffineCandidate, InvalidAffineInduction, InvalidAffineSpace, InvalidAggregateReduction, InvalidBranchReduction, InvalidBuffers, InvalidCallPattern, InvalidCaptureProjection, InvalidCaptureReduction, InvalidCaptureSummary, InvalidCaptureUnpack, InvalidCellReduction, InvalidCommonTail, InvalidConstructorContext, InvalidContextCompression, InvalidContification, InvalidCorrespondence, InvalidDeadArguments, InvalidDeadComputation, InvalidEffect, InvalidEqualityProof, InvalidEvidenceForwarding, InvalidExpressionReuse, InvalidFamily, InvalidFlags, InvalidHandlerElimination, InvalidInductionReduction, InvalidLeafInlining, InvalidLength, InvalidLoopMotion, InvalidLoopUnswitch, InvalidOptimizationProfile, InvalidOutlining, InvalidOwnership, InvalidPartialRedundancy, InvalidProgram, InvalidReaderFusion, InvalidRectangularLoop, InvalidRectangularTiling, InvalidReference, InvalidRestriction, InvalidSchema, InvalidScope, InvalidSequenceFusion, InvalidSlotPacking, InvalidSource, InvalidSpecialization, InvalidState, InvalidTag, InvalidTailClause, InvalidTailDuplication, InvalidThunkForwarding, InvalidUnfoldFusion, InvalidUtf8, InvalidValue, LoopWorkLimit, NonCanonical, OutOfMemory, OutliningLimit, OverwrittenOwner, PlacementWorkLimit, ReaderFusionLimit, RelationLimit, SemanticWorkLimit, SequenceFusionLimit, SlotPackingLimit, StaleFacts, TailClauseWorkLimit, TailDuplicationLimit, ThunkForwardingLimit, Truncated, TypeMismatch, UnavailableSlot, UnboundVariable, UndefinedFunction, UnfoldFusionLimit, UnrepresentableAffineObservation, UnsupportedFamily, UnsupportedInstruction, UnsupportedProfile, UnsupportedVersion, ValueWorkLimit, WorkLimit}!source.ast.Module` |

## kosmos_recovery

The checked module is `src/root.zig` built over the checked compiler, so it declares every
name above. These are the declarations whose types differ.

| Declaration | Kind | Type |
|---|---|---|

## Horos declarations in stable positions

Kosmos 9.4.x binds Horos 8.1.0 by package hash. Consumers import the package's
shared `horos` and `horos_data` modules. Kosmos 9.x can move the pin when
these declarations reachable through stable types and signatures stay unchanged.

| Horos type | Kind | Fields |
|---|---|---|
| `invocation.Control` | union | `{ none: void, reply: []const u8, resume_yield: void, cancel: Reason }` |
| `invocation.Reason` | union | `{ text: []const u8, bytes: []const u8 }` |
| `process_state.Status` | enum | `{ active, yielded, parked, unwinding, completed, failed, cancelled }` |
| `process_state.State` | struct | `{ program_identity: Digest, status: Status, roots: graph.Roots, nodes: []const process_state.Node, blobs: []const graph.Blob = &.{} }` |
| `source.ast.Module` | struct | `{ entry: u64, failure: u64, schemas: []const program.Schema, constants: []const program.Literal, effects: []const program.Effect, handlers: []const program.Handler, region_count: u64, resources: []const program.Resource = &.{}, variables: []const u64, values: []const source.ast.Value, terms: []const source.ast.Term, functions: []const source.ast.Function }` |
| `graph.Value` | struct | `{ schema: u64, body: union { scalar: [8]u8, blob: graph.BlobRef, reference: graph.NodeRef, owned: graph.OwnedRef } }` |
| `program.Schema` | union | `{ unit: void, boolean: void, i8: void, i16: void, i32: void, i64: void, u8: void, u16: void, u32: void, u64: void, bytes: void, text: void, product: []const u64, sum: []const u64, seq: u64, vector: struct { element: u64, maximum: u64 }, internal: program.Internal, array: struct { element: u64, length: u64 }, bounded_bytes: u64, bounded_text: u64, enumeration: []const u32 }` |
| `graph.Roots` | struct | `{ current: ?graph.NodeRef = null, evidence: ?graph.NodeRef = null, detached: []const graph.OwnedRef = &.{}, exit: ?graph.NodeRef = null, pending: ?graph.NodeRef = null }` |
| `program.Effect` | struct | `{ identity: []const u8, payload: u64, result: u64, use_site_effects: []const u64 = &.{}, bodies: []const u64 = &.{}, control_use: program.Use = .linear, external: bool = true }` |
| `source.ast.Function` | struct | `{ parameters: []const u64, result: u64, effects: []const u64 = &.{}, regions: []const u64 = &.{}, body: ?u64 = null }` |
| `source.activation_lower.RecoveryEvidence` | struct | `{ correspondence: coalescing_correspondence.Correspondence }` |
| `source.specialize.Request` | struct | `{ context: source.specialize.Context, function: u64, arguments: []const source.static_value.Knowledge, policy: source.specialize.Policy = .{ .work = 1000000, .keys_per_function = 32, .depth = 512 } }` |
| `source.relation_record.Step` | struct | `{ successor: source.ast.Module, rule: source.relation_record.Rule }` |
| `program.Internal` | union | `{ computation: program.ComputationType, capability: u64, cell: struct { element: u64, region: u64 }, region: u64, resumption: program.ResumptionType, suspension_package: u64, abstract_resource: u64, borrowed: struct { value: u64, region: u64 } }` |
| `process_state.Node` | struct | `{ record: graph.Node, activation: ?process_state.Activation = null }` |
| `graph.Blob` | struct | `{ schema: u64, bytes: []const u8 }` |
| `program.Use` | enum | `{ reusable, affine, linear, multi }` |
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
| `source.ast.Value` | struct | `{ schema: u64, expression: union { variable: u64, literal: u64, primitive: struct { opcode: program.Opcode, operands: []const u64, immediate: u64 = 0, failures: []const program.InstructionFailure = &.{} }, lambda: u64 } }` |
| `source.ast.Term` | union | `{ value: u64, bind: struct { variable: u64, value: u64, next: u64 }, conditional: struct { condition: u64, when_true: u64, when_false: u64 }, call: struct { function: u64, arguments: []const u64 }, apply: struct { computation: u64, arguments: []const u64 }, perform: source.ast.Operation, handle: struct { handler: u64, body: u64, arguments: []const u64 = &.{}, state: []const u64 = &.{} }, resume_value: struct { resumption: u64, argument: u64 }, resume_with: struct { resumption: u64, argument: u64, handler: u64, state: []const u64 = &.{} }, resume_computation: struct { resumption: u64, computation: u64 }, protect: struct { body: u64, cleanup: u64, arguments: []const u64 = &.{}, resource: ?u64 = null, loan_region: ?u64 = null }, with_region: struct { region: u64, body: u64, arguments: []const u64 = &.{} }, dispose: u64, fail: u64, yield_then: u64, match_sum: struct { value: u64, cases: []const struct { variable: u64, body: u64 } }, unpack_product: struct { value: u64, variables: []const u64, body: u64 } }` |
| `source.relation_record.Rule` | union | `{ relocation: source.relation_relocate.Maps, identity: void, scalar: source.relation.Scalar, inline_call: u64, product_layout: []const source.relation.Layout, specialization: []const u8 }` |
| `graph.BlobRef` | struct | `{ id: u64 }` |
| `graph.NodeRef` | struct | `{ id: u64 }` |
| `graph.OwnedRef` | struct | `{ node: graph.NodeRef }` |
| `program.ComputationType` | struct | `{ parameters: []const u64, result: u64, effects: []const u64 = &.{}, capture_bound: []const u64 = &.{}, use: program.Use = .reusable, regions: []const u64 = &.{} }` |
| `program.ResumptionType` | struct | `{ effect: u64, input: u64, answer: u64, effects: []const u64 = &.{}, capture_bound: []const u64 = &.{}, handled: []const u64, escaping: []const u64 = &.{}, mode: program.Mode, use: program.Use, owned_regions: []const u64 = &.{}, obligations: bool = false }` |
| `graph.Node` | union | `{ control: graph.Control, continuation: graph.Continuation, handler: struct { definition: u64, state: []const graph.Value, evidence: ?graph.NodeRef, region: ?graph.NodeRef = null }, attachment: struct { handler: graph.NodeRef, outer: ?graph.NodeRef, return_to: ?graph.NodeRef, phase: enum { active, suspended } = .active, region: ?graph.NodeRef = null }, environment: struct { values: []const graph.Value, tail: ?graph.NodeRef }, aggregate: struct { schema: u64, tag: u64, fields: []const graph.Value }, region: struct { descriptor: u64, outer: ?graph.NodeRef, obligations: []const graph.OwnedRef }, region_scope: struct { source_block: u64, region: graph.NodeRef, return_to: ?graph.NodeRef }, injection: struct { continuation: graph.NodeRef }, protection: struct { source_block: u64, obligation: graph.OwnedRef, return_to: ?graph.NodeRef, evidence: ?graph.NodeRef, region: ?graph.NodeRef, loan: ?graph.NodeRef = null }, cleanup_return: struct { obligation: graph.OwnedRef, parent: ?graph.NodeRef, exit: graph.NodeRef }, disposal_return: struct { schema: u64, parent: ?graph.NodeRef, values: []const graph.Value = &.{} }, unwind: struct { cursor: ?graph.NodeRef, values: []const graph.Value = &.{} }, cell: struct { schema: u64, region: graph.NodeRef, value: ?graph.Value }, one_shot: graph.Capture, multi_template: graph.Capture, branch: struct { template: graph.NodeRef, attachment: graph.NodeRef, regions: []const struct { source: graph.NodeRef, target: graph.NodeRef } }, package: struct { schema: u64, continuation: graph.Value }, computation: struct { constructor: u64, environment: graph.NodeRef }, resource: struct { schema: u64, value: graph.Value }, borrow: struct { schema: u64, resource: graph.NodeRef, region: graph.NodeRef }, obligation: struct { source_block: u64, cleanup: ?graph.Value, resource: ?graph.Value = null, status: union { pending: void, running: graph.NodeRef, completed: void, failed: graph.Value } }, pending: struct { effect: u64, payload: graph.Value, continuation: graph.NodeRef, source_block: u64 }, exit: graph.Exit }` |
| `source.static_value.Knowledge` | union | `{ dynamic: void, known: program.Literal, product: struct { schema: u64, fields: []const source.static_value.Knowledge } }` |
| `source.relation.Rule` | union | `{ relocation: source.relation_relocate.Maps, identity: void, scalar: source.relation.Scalar, inline_call: u64, product_layout: []const source.relation.Layout, specialization: source.relation.Specialization }` |
| `program.Mode` | enum | `{ deep, shallow }` |
| `source.ast.Operation` | struct | `{ effect: u64, capability: ?u64 = null, payload: u64, bodies: []const u64 = &.{}, use_site_capabilities: []const u64 = &.{} }` |
| `source.relation_relocate.Maps` | struct | `{ schemas: []const ?u64 = &.{}, constants: []const ?u64 = &.{}, effects: []const ?u64 = &.{}, handlers: []const ?u64 = &.{}, resources: []const ?u64 = &.{}, variables: []const ?u64 = &.{}, values: []const ?u64 = &.{}, terms: []const ?u64 = &.{}, functions: []const ?u64 = &.{}, regions: []const source.relation_relocate.Region = &.{}, region_count: u64 = 0, constructors: []const ?u64 = &.{} }` |
| `source.relation.Scalar` | struct | `{ value: u64, rule: enum { fold, identity, projection } }` |
| `graph.Control` | struct | `{ block: u64, parent: ?graph.NodeRef = null, evidence: ?graph.NodeRef = null, region: ?graph.NodeRef = null }` |
| `graph.Continuation` | struct | `{ source_block: u64, parent: ?graph.NodeRef = null, evidence: ?graph.NodeRef = null, region: ?graph.NodeRef = null }` |
| `graph.Capture` | struct | `{ schema: u64, capture: ?graph.NodeRef, delimiter: graph.NodeRef, evidence: ?graph.NodeRef, use_site_capabilities: []const graph.Value = &.{} }` |
| `graph.Exit` | struct | `{ reason: union { normal: graph.Value, failure: graph.Value, cancellation: void, abandoned: void }, cleanup_failures: []const graph.Value = &.{}, cancellation: ?Reason = null, stop: ?graph.NodeRef = null, outer: ?graph.NodeRef = null, discarded: []const graph.Value = &.{} }` |
| `process_state.Activation` | struct | `{ position: u64, scope: u64, bindings: []const process_state.Binding, owners: []const process_state.Owner }` |
| `source.relation_relocate.Reference` | struct | `{ kind: source.relation_relocate.Kind, id: u64 }` |
| `coalescing_correspondence.Region` | struct | `{ original: u64, current: u64 }` |
| `coalescing_witness.Local` | struct | `{ slots: []const u64, custody: []const u64 }` |
| `source.relation.Specialization` | struct | `{ request: source.specialize.Request, entry: u64, functions: []const source.specialize.FunctionProof, values: []const source.specialize.ValueProof, terms: []const source.specialize.TermProof }` |
| `program.Clause` | struct | `{ effect: u64, function: u64, resumption: u64 }` |
| `source.relation.Layout` | struct | `{ schema: u64, coordinates: []const u64 }` |
| `source.relation_relocate.Kind` | enum | `{ schema, constant, effect, handler, resource, region, variable, value, term, function }` |
| `program.Opcode` | enum | `{ constant, move, integer_add, integer_sub, integer_mul, integer_div, equal, less, boolean_not, product, field, variant, variant_tag, variant_payload, sequence, sequence_length, sequence_get, sequence_append, sequence_concat, sequence_pop, computation, cell_new, cell_get, cell_set, clone_resumption, package, unpack, resource_pack, resource_unpack, integer_rem, integer_bit_not, integer_bit_and, integer_bit_or, integer_bit_xor, integer_convert, enum_tag, blob_length, blob_concat, blob_slice, blob_compare, blob_byte, text_scalar, text_integer, sequence_set, sequence_take, blob_from_byte, sequence_pop_last, select }` |
| `source.relation_relocate.Region` | struct | `{ old: u64, new: u64 }` |
| `process_state.Binding` | struct | `{ slot: u64, value: graph.Value }` |
| `process_state.Owner` | struct | `{ scope: u64, slot: u64 }` |
| `program.InstructionFailure` | struct | `{ kind: program.Fault, value: u64 }` |
| `program.Fault` | enum | `{ arithmetic_overflow, division_by_zero, capacity_exceeded, invalid_utf8, invalid_index, invalid_variant }` |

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
