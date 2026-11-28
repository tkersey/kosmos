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
const trusted = @import("../semantic/trusted.zig");
const packaged = @import("../semantic_packaged.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const exported = @import("../semantic/exported_source.zig");
const functions = @This();

const errors = @import("errors.zig");
const Allocator = std.mem.Allocator;
const Digest = trusted.Artifact.Digest;

pub const Capsule = struct {
    pub const identity = capsules.identity;
    pub const Kind = capsules.Kind;
    pub const Reference = capsules.Reference;
    pub const Record = capsules.Record;
    pub const Disposition = capsules.Disposition;
    pub const Operation = @import("../semantic/driver.zig").Operation;
    pub const Provenance = capsules.Provenance;
    pub const Binding = capsules.Binding;
    pub const Verifier = capsules.Verifier;
    pub const ClaimError = capsules.ClaimError;
    pub const SwitchOwner = capsules.SwitchOwner;
    pub const SwitchDecision = capsules.SwitchDecision;
    pub const Envelope = capsules.Envelope;
    pub const Command = service.Command;
    pub const OuterView = capsules.OuterView;

    pub fn read(arena: Allocator, bytes: []const u8) errors.Error!Envelope {
        return (try errors.stable(capsules.read(arena, bytes))).value;
    }
    pub fn readCommand(arena: Allocator, bytes: []const u8) errors.Error!Command {
        return (try errors.stable(capsules.readCommand(arena, bytes))).value;
    }
    pub fn outerViewSchema(output: Allocator) errors.Error![]u8 {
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
        return errors.stable(views.schemaBytes(output));
    }
    pub fn detailedSchema(output: Allocator) errors.Error![]u8 {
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
    pub const SourceReferences = legacy.SourceReferences;

    pub fn retentionQuery(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return view_queries.retention(&builder);
    }
    pub fn divergenceQuery(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return view_queries.divergence(&builder);
    }
    pub fn exampleGuestAnalysis(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return examples.example(&builder);
    }
    pub fn sourceReferences(arena: Allocator, module: source.ast.Module) !SourceReferences {
        return (try legacy.sourceReferences(arena, module)).value;
    }
};

pub const RecordProposal = legacy.RecordProposal;
pub const DeriveOptions = Public(legacy.DeriveOptions);
pub const Policy = Defaulted(source.specialize.Policy, (legacy.Options{
    .horos_package = packaged.horos_package,
}).policy);

pub fn Compiler(comptime backend: type) type {
    return struct {
        pub const checker_identity = legacy.checker_identity;
        pub const Policy = functions.Policy;
        pub const Options = Public(backend.Options);
        pub const RecordProposal = functions.RecordProposal;
        pub const DeriveOptions = functions.DeriveOptions;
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
            var program = if (guest) |image|
                try errors.stable(preparation.Prepared.init(output, image))
            else
                null;
            defer if (program) |*value| value.deinit();
            var selected = internal(backend.Options, options);
            selected.guest = if (program) |*value| try errors.stable(value.admitted()) else null;
            return errors.stable(backend.compile(output, selected));
        }
        pub fn exportSource(
            arena: Allocator,
            runtime: []const u8,
            identity: Digest,
        ) errors.Error!ExportedSource {
            var admitted = try errors.stable(trusted.Artifact.init(arena, runtime, identity));
            return .{
                .approved_root = try errors.stable(admitted.approvedRoot()),
                .source = try errors.stable(backend.source(arena, &admitted)),
            };
        }
    };
}

pub fn internal(comptime Internal: type, value: anytype) Internal {
    var result: Internal = .{ .horos_package = value.horos_package };
    inline for (comptime std.meta.fieldNames(@TypeOf(value))) |name| {
        const field = @field(value, name);
        @field(result, name) = if (@TypeOf(field) == Policy) horos(field) else field;
    }
    return result;
}

fn horos(policy: Policy) source.specialize.Policy {
    var result: source.specialize.Policy = .{};
    inline for (comptime std.meta.fieldNames(Policy)) |name| {
        @field(result, name) = @field(policy, name);
    }
    return result;
}

fn Public(comptime Internal: type) type {
    const info = @typeInfo(Internal).@"struct";
    const defaults: Internal = .{ .horos_package = packaged.horos_package };
    const Attributes = std.builtin.Type.Struct.FieldAttributes;
    var names: []const [:0]const u8 = &.{};
    var types: []const type = &.{};
    var attributes: []const Attributes = &.{};
    for (info.field_names, info.field_types) |name, Field| {
        if (std.mem.eql(u8, name, "guest")) continue;
        const Shown = if (Field == source.specialize.Policy) Policy else Field;
        const default: Shown = if (Shown == Policy) .{} else @field(defaults, name);
        names = names ++ .{name};
        types = types ++ .{Shown};
        attributes = attributes ++ [_]Attributes{.{ .default_value_ptr = @ptrCast(&default) }};
    }
    return @Struct(.auto, null, names, types, attributes);
}

fn Defaulted(comptime Internal: type, comptime defaults: Internal) type {
    const info = @typeInfo(Internal).@"struct";
    var attributes: [info.field_names.len]std.builtin.Type.Struct.FieldAttributes = undefined;
    for (&attributes, info.field_names, info.field_types) |*attribute, name, Field| {
        const default: Field = @field(defaults, name);
        attribute.* = .{ .default_value_ptr = @ptrCast(&default) };
    }
    return @Struct(.auto, null, info.field_names, info.field_types, &attributes);
}
