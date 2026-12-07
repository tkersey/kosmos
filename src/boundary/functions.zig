// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const source = @import("horos").source;
const capsules = @import("../semantic/capsule.zig");
const views = @import("../semantic/views.zig");
const view_queries = @import("../semantic/view_queries.zig");
const examples = @import("../semantic_examples.zig");
const analysis = @import("../semantic/analysis.zig");
const service = @import("../semantic/service.zig");
const instrumentation = @import("../semantic/instrumentation.zig");
const artifact = @import("../semantic/artifact.zig");
const construction = @import("../semantic/construction.zig");
const legacy = @import("../semantic/compiler.zig");
const recovery = @import("../semantic/recovery_compiler.zig");
const trusted = @import("../semantic/trusted.zig");
const packaged = @import("../semantic_packaged.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const exported = @import("../semantic/exported_source.zig");
const checks = @import("checks.zig");
const functions = @This();

const errors = @import("errors.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = trusted.Artifact.Digest;

pub const Capsule = struct {
    pub const identity = capsules.identity;
    pub const rooted_identity = capsules.rooted_identity;
    pub const Kind = capsules.Kind;
    pub const Reference = capsules.Reference;
    pub const Record = capsules.Record;
    pub const Disposition = capsules.Disposition;
    pub const Operation = @import("../semantic/driver.zig").Operation;
    pub const Provenance = capsules.Provenance;
    pub const Binding = capsules.Binding;
    pub const Verifier = capsules.Verifier;
    pub const ClaimError = error{UnauthorizedCapsule};

    comptime {
        const Claim = fn (*anyopaque, Reference, Record, Reference) ClaimError!void;
        if (@FieldType(Verifier, "claim") != *const Claim) @compileError("invalid verifier claim");
    }
    pub const SwitchOwner = capsules.SwitchOwner;
    pub const SwitchDecision = capsules.SwitchDecision;
    pub const Envelope = capsules.Envelope;
    pub const Command = service.Command;
    pub const OuterView = capsules.OuterView;

    pub fn read(arena: Allocator, bytes: []const u8) errors.Error!Envelope {
        errors.enter();
        defer errors.leave();
        return (try errors.stable(capsules.read(arena, bytes))).value;
    }
    pub fn producingRoot(record: Record) errors.Error!?Reference {
        errors.enter();
        defer errors.leave();
        return errors.stable(capsules.producingRoot(record));
    }
    pub fn readCommand(arena: Allocator, bytes: []const u8) errors.Error!Command {
        errors.enter();
        defer errors.leave();
        return (try errors.stable(capsules.readCommand(arena, bytes))).value;
    }
    pub fn outerViewSchema(output: Allocator) errors.Error![]u8 {
        errors.enter();
        defer errors.leave();
        return errors.stable(capsules.outerViewSchemaBytes(output));
    }
};

pub const Views = struct {
    pub const Disclosure = views.Disclosure;
    pub const ValueAccess = views.ValueAccess;
    pub const FieldSelection = views.FieldSelection;
    pub const BlobRange = views.BlobRange;
    pub const Binding = views.Binding;
    pub const Node = views.Node;
    pub const Root = views.Root;
    pub const Edge = views.Edge;
    pub const TypedValue = views.TypedValue;
    pub const Structure = views.Structure;
    pub const Schema = views.Schema;
    pub const BlobSlice = views.BlobSlice;
    pub const Coverage = views.Coverage;
    pub const GuestView = views.GuestView;
    pub const DetailedView = views.DetailedView;
    pub const Snapshot = @import("../semantic/projection.zig").State;
    pub const Scope = struct {
        checkpoint: Digest,
        execution: Digest,
        guest_revision: u64,
        realization_revision: u64,
        disclosure: Digest,
    };

    pub fn schema(output: Allocator) errors.Error![]u8 {
        errors.enter();
        defer errors.leave();
        return errors.stable(views.schemaBytes(output));
    }
    pub fn detailedSchema(output: Allocator) errors.Error![]u8 {
        errors.enter();
        defer errors.leave();
        return errors.stable(views.detailedSchemaBytes(output));
    }
};

pub const Analysis = struct {
    pub const InterpretationInput = analysis.InterpretationInput;
    pub const InterpretationOutput = analysis.InterpretationOutput;
    pub const Stop = analysis.Stop;
    pub const AssumedRequest = analysis.AssumedRequest;

    pub fn interpretation(
        arena: Allocator,
        guest: []const u8,
        snapshot: ?Views.Snapshot,
    ) errors.Error!source.ast.Module {
        errors.enter();
        defer errors.leave();
        var program = try errors.stable(preparation.Prepared.init(arena, guest));
        var builder = source.Builder.init(arena);
        const admitted = try errors.stable(program.admitted());
        return errors.stable(analysis.interpretation(&builder, admitted, snapshot));
    }
};

pub const Instrumentation = struct {
    pub const Hooks = instrumentation.Hooks;
    pub const Trace = instrumentation.Trace;
    pub const Control = instrumentation.Control;
    pub const Storage = instrumentation.Storage;
    pub const Output = instrumentation.Output;
};

pub const Programs = struct {
    pub const RetentionResult = view_queries.RetentionResult;

    pub fn retentionQuery(arena: Allocator) !source.ast.Module {
        errors.enter();
        defer errors.leave();
        var builder = source.Builder.init(arena);
        return view_queries.retention(&builder) catch |err| return errors.record(err);
    }
    pub fn divergenceQuery(arena: Allocator) !source.ast.Module {
        errors.enter();
        defer errors.leave();
        var builder = source.Builder.init(arena);
        return view_queries.divergence(&builder) catch |err| return errors.record(err);
    }
    pub fn exampleGuestAnalysis(arena: Allocator) !source.ast.Module {
        errors.enter();
        defer errors.leave();
        var builder = source.Builder.init(arena);
        return examples.example(&builder) catch |err| return errors.record(err);
    }
};

pub const RecordProposal = legacy.RecordProposal;
const defaults: legacy.Options = .{ .horos_package = packaged.horos_package };

pub const Policy = struct {
    work: u64 = defaults.policy.work,
    keys_per_function: usize = defaults.policy.keys_per_function,
    depth: usize = defaults.policy.depth,
};

pub const ValidationPolicy = struct {
    work: u64 = (legacy.ValidationPolicy{}).work,
    steps: u64 = (legacy.ValidationPolicy{}).steps,
    approved_roots: []const Digest = &.{},
};

pub fn validation(policy: ValidationPolicy) legacy.ValidationPolicy {
    return .{
        .work = policy.work,
        .steps = policy.steps,
        .approved_roots = policy.approved_roots,
        .horos_package = packaged.horos_package,
    };
}

pub fn shared(policy: ValidationPolicy, ledger: *Ledger) legacy.ValidationPolicy {
    var selected = validation(policy);
    selected.exports = ledger.shared();
    selected.lineages = ledger.retained();
    return selected;
}

pub const pinned: Digest = pinned: {
    var decoded: Digest = undefined;
    _ = std.fmt.hexToBytes(&decoded, packaged.artifact_sha256) catch |err|
        @compileError(@errorName(err));
    break :pinned decoded;
};

pub const Checks = checks.Checks;
pub const Ledger = checks.Ledger;

pub fn authorize(
    comptime backend: type,
    scratch: Allocator,
    runtime: *const trusted.Artifact,
    policy: ValidationPolicy,
    ledger: *Ledger,
) errors.Error!void {
    const identity = try errors.stable(runtime.identity());
    if (std.mem.eql(u8, &identity, &pinned)) return;
    return check(backend, scratch, runtime, policy, ledger);
}

pub fn check(
    comptime backend: type,
    scratch: Allocator,
    runtime: *const trusted.Artifact,
    policy: ValidationPolicy,
    ledger: *Ledger,
) errors.Error!void {
    const checked = shared(policy, ledger);
    const binding = authorization(backend, try errors.stable(runtime.identity()), checked);
    if (ledger.holds(binding)) return;
    try compilerCall(backend, "validateWithPolicy", .{ scratch, runtime, checked });
    ledger.record(binding);
}

pub fn checkAgainst(
    comptime backend: type,
    scratch: Allocator,
    candidate: *const trusted.Artifact,
    ancestor: *const trusted.Artifact,
    policy: ValidationPolicy,
    ledger: *Ledger,
) errors.Error!void {
    const checked = shared(policy, ledger);
    const arguments = .{ scratch, candidate, ancestor, checked };
    try compilerCall(backend, "validateAgainstWithPolicy", arguments);
    ledger.record(authorization(backend, try errors.stable(candidate.identity()), checked));
}

fn authorization(
    comptime backend: type,
    identity: Digest,
    policy: legacy.ValidationPolicy,
) Digest {
    var hash = Sha256.init(.{});
    field(&hash, @typeName(backend));
    hash.update(&identity);
    @import("../semantic/root_exports.zig").bindPolicy(&hash, policy);
    return hash.finalResult();
}

fn word(hash: *Sha256, value: u64) void {
    hash.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, value)));
}

fn field(hash: *Sha256, bytes: []const u8) void {
    word(hash, bytes.len);
    hash.update(bytes);
}

const StableOptions = struct {
    hooks: Instrumentation.Hooks = defaults.hooks,
    policy: Policy = .{},
};

const RecoveryOptions = struct {
    hooks: Instrumentation.Hooks = defaults.hooks,
    policy: Policy = .{},
    scalar_field_reuse: bool = (recovery.Options{}).scalar_field_reuse,
};

pub fn isChecked(comptime backend: type) bool {
    return backend == recovery;
}

pub fn compilerCall(comptime backend: type, comptime op: []const u8, args: anytype) errors.Result(
    @typeInfo(@TypeOf(@field(backend, op))).@"fn".return_type.?,
) {
    const result = @call(.auto, @field(backend, op), args);
    const Set = @typeInfo(@TypeOf(result)).error_union.error_set;
    if (comptime isChecked(backend) and @typeInfo(Set).error_set.error_names == null)
        return result catch |err| return errors.checked(err);
    return errors.stable(result);
}

fn sourceOf(
    comptime backend: type,
    arena: Allocator,
    runtime: []const u8,
    identity: Digest,
    policy: legacy.ValidationPolicy,
) errors.Error!exported.ExportedSource {
    var admitted = try errors.stable(trusted.Artifact.init(arena, runtime, identity));
    defer admitted.deinit();
    return .{
        .approved_root = try errors.stable(admitted.approvedRoot()),
        .source = try compilerCall(backend, "source", .{ arena, &admitted, policy }),
    };
}

pub fn Compiler(comptime backend: type) type {
    return struct {
        pub const checker_identity = legacy.checker_identity;
        pub const Policy = functions.Policy;
        pub const ValidationPolicy = functions.ValidationPolicy;
        pub const RootSource = legacy.RootSource;
        pub const Options = if (isChecked(backend)) RecoveryOptions else StableOptions;
        pub const horos_package = packaged.horos_package;
        pub const RecordProposal = functions.RecordProposal;
        pub const SourceReferences = legacy.SourceReferences;
        pub const Interfaces = construction.Interfaces;
        pub const Source = exported.Source;
        pub const ExportedSource = exported.ExportedSource;
        pub const Lowering = legacy.SourceBundle;
        pub const Transport = exported.Transport;
        pub const SourceModule = legacy.SourceModule;
        pub const SourceHelper = legacy.SourceHelper;
        pub const SourceEntries = legacy.SourceEntries;
        pub const SourceRole = legacy.SourceRole;
        pub const PureEntry = legacy.PureEntry;
        pub const Evidence = legacy.Evidence;
        pub const Derivation = legacy.Derivation;
        pub const Construction = construction.Evidence;
        pub const Lineage = artifact.Lineage;
        pub const Anchor = artifact.Anchor;
        pub const Layout = artifact.Layout;
        pub const Role = artifact.Role;
        pub const Parameter = artifact.Parameter;

        pub fn compile(output: Allocator, guest: ?[]const u8, options: Options) errors.Error![]u8 {
            errors.enter();
            defer errors.leave();
            var program = if (guest) |image|
                try errors.stable(preparation.Prepared.init(output, image))
            else
                null;
            defer if (program) |*value| value.deinit();
            var selected: backend.Options = .{
                .horos_package = horos_package,
                .hooks = options.hooks,
                .policy = .{
                    .work = options.policy.work,
                    .keys_per_function = options.policy.keys_per_function,
                    .depth = options.policy.depth,
                },
                .guest = if (program) |*value| try errors.stable(value.admitted()) else null,
            };
            if (comptime isChecked(backend))
                selected.scalar_field_reuse = options.scalar_field_reuse;
            return compilerCall(backend, "compile", .{ output, selected });
        }
        pub fn sourceReferences(
            arena: Allocator,
            module: source.ast.Module,
        ) errors.Error!SourceReferences {
            errors.enter();
            defer errors.leave();
            return (try errors.stable(legacy.sourceReferences(arena, module))).value;
        }
        pub fn compileRoot(
            output: Allocator,
            root: RootSource,
            hooks: Instrumentation.Hooks,
        ) errors.Error![]u8 {
            errors.enter();
            defer errors.leave();
            const options: legacy.RootOptions = .{ .horos_package = horos_package, .hooks = hooks };
            return compilerCall(backend, "compileRoot", .{ output, root, options });
        }
        pub fn exportSource(
            arena: Allocator,
            runtime: []const u8,
            identity: Digest,
            policy: functions.ValidationPolicy,
        ) errors.Error!ExportedSource {
            errors.enter();
            defer errors.leave();
            return sourceOf(backend, arena, runtime, identity, validation(policy));
        }
        pub fn exportSourceWithChecks(
            arena: Allocator,
            runtime: []const u8,
            identity: Digest,
            policy: functions.ValidationPolicy,
            shared_checks: *Checks,
        ) errors.Error!ExportedSource {
            errors.enter();
            defer errors.leave();
            const selected = shared(policy, checks.ledger(shared_checks));
            return sourceOf(backend, arena, runtime, identity, selected);
        }
    };
}
