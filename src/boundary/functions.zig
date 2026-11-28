// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const source = @import("horos").source;
const capsules = @import("../semantic/capsule.zig");
const views = @import("../semantic/views.zig");
const view_queries = @import("../semantic/view_queries.zig");
const examples = @import("../semantic_examples.zig");
const analysis = @import("../semantic/analysis.zig");
const transformation = @import("../semantic/transformation.zig");
const service = @import("../semantic/service.zig");
const instrumentation = @import("../semantic/instrumentation.zig");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const packaged = @import("../semantic_packaged.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const invocation = @import("../interpreter_v2/invocation.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");

const Allocator = std.mem.Allocator;
const Digest = trusted.Artifact.Digest;

pub const Capsule = struct {
    pub const identity = capsules.identity;
    pub const Kind = capsules.Kind;
    pub const Reference = capsules.Reference;
    pub const Record = capsules.Record;
    pub const Provenance = capsules.Provenance;
    pub const Binding = capsules.Binding;
    pub const Verifier = capsules.Verifier;
    pub const SwitchOwner = capsules.SwitchOwner;
    pub const SwitchDecision = capsules.SwitchDecision;
    pub const Envelope = capsules.Envelope;
    pub const Command = service.Command;
    pub const OuterView = capsules.OuterView;

    pub fn reference(bytes: []const u8) Reference {
        return capsules.reference(bytes);
    }
    pub fn read(arena: Allocator, bytes: []const u8) !Envelope {
        return (try capsules.read(arena, bytes)).value;
    }
    pub fn readCommand(arena: Allocator, bytes: []const u8) !Command {
        return (try capsules.readCommand(arena, bytes)).value;
    }
    pub fn outerViewSchema(output: Allocator) ![]u8 {
        return capsules.outerViewSchemaBytes(output);
    }
};

pub const Views = struct {
    pub const Disclosure = views.Disclosure;
    pub const ValueAccess = views.ValueAccess;
    pub const FieldSelection = views.FieldSelection;
    pub const BlobRange = views.BlobRange;
    pub const Binding = views.Binding;
    pub const Node = views.Node;
    pub const Coverage = views.Coverage;
    pub const GuestView = views.GuestView;
    pub const DetailedView = views.DetailedView;
    pub const RetentionResult = view_queries.RetentionResult;
    pub const Scope = struct {
        checkpoint: Digest,
        execution: Digest,
        guest_revision: u64,
        realization_revision: u64,
        disclosure: Digest,
    };

    pub fn schema(output: Allocator) ![]u8 {
        return views.schemaBytes(output);
    }
    pub fn detailedSchema(output: Allocator) ![]u8 {
        return views.detailedSchemaBytes(output);
    }
    pub fn retentionQuery(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return view_queries.retention(&builder);
    }
    pub fn divergenceQuery(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return view_queries.divergence(&builder);
    }
};

pub const Analysis = struct {
    pub const InterpretationInput = analysis.InterpretationInput;
    pub const InterpretationOutput = analysis.InterpretationOutput;
    pub const State = @FieldType(InterpretationOutput, "state");

    pub fn example(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return examples.example(&builder);
    }
    pub fn interpretation(
        arena: Allocator,
        guest: []const u8,
        snapshot: ?State,
    ) !source.ast.Module {
        var program = try preparation.Prepared.init(arena, guest);
        var builder = source.Builder.init(arena);
        return analysis.interpretation(&builder, try program.admitted(), snapshot);
    }
};

pub const Transformation = struct {
    pub const ConsumerInput = transformation.ConsumerInput;

    pub fn consumer(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return transformation.consumer(&builder);
    }
    pub fn indexedLayout(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        const entry = try transformation.indexedLayout(&builder);
        return builder.module(entry, try builder.scalar(void));
    }
};

pub const Instrumentation = struct {
    pub const Hooks = instrumentation.Hooks;
    pub const Trace = instrumentation.Trace;
    pub const Output = instrumentation.Output;
};

pub fn Compiler(comptime backend: type, comptime exporter: anytype) type {
    const Returned = @typeInfo(@TypeOf(exporter)).@"fn".return_type.?;
    const Exported = @typeInfo(Returned).error_union.payload;
    return struct {
        pub const checker_identity = backend.checker_identity;
        pub const Policy = @FieldType(backend.Options, "policy");
        pub const Options = if (@hasField(backend.Options, "scalar_field_reuse")) struct {
            horos_package: []const u8 = packaged.horos_package,
            hooks: Instrumentation.Hooks = .{},
            policy: Policy = default_policy,
            scalar_field_reuse: bool = false,
        } else struct {
            horos_package: []const u8 = packaged.horos_package,
            hooks: Instrumentation.Hooks = .{},
            policy: Policy = default_policy,
        };
        pub const RecordProposal = backend.RecordProposal;
        pub const DeriveOptions = backend.DeriveOptions;
        pub const SourceModule = backend.SourceModule;
        pub const SourceHelper = backend.SourceHelper;
        pub const SourceReferences = backend.SourceReferences;
        pub const Lineage = artifact.Lineage;
        pub const Source = @FieldType(Exported, "value");

        const default_policy = (backend.Options{ .horos_package = "" }).policy;

        pub fn compile(output: Allocator, guest: ?[]const u8, options: Options) ![]u8 {
            var program = if (guest) |image| try preparation.Prepared.init(output, image) else null;
            defer if (program) |*value| value.deinit();
            var selected: backend.Options = .{
                .horos_package = options.horos_package,
                .guest = if (program) |*value| try value.admitted() else null,
            };
            inline for (comptime std.meta.fieldNames(Options)) |name| {
                @field(selected, name) = @field(options, name);
            }
            return backend.compile(output, selected);
        }
        pub fn validate(scratch: Allocator, runtime: []const u8, identity: Digest) !void {
            var admitted = try trusted.Artifact.init(scratch, runtime, identity);
            defer admitted.deinit();
            return backend.validate(scratch, &admitted);
        }
        pub fn sourceReferences(arena: Allocator, module: source.ast.Module) !SourceReferences {
            return (try backend.sourceReferences(arena, module)).value;
        }
        pub fn exportSource(arena: Allocator, runtime: []const u8, identity: Digest) !Source {
            var admitted = try trusted.Artifact.init(arena, runtime, identity);
            return (try exporter(arena, &admitted)).value;
        }
    };
}

pub fn invoke(
    scratch: Allocator,
    output: Allocator,
    command: []const u8,
    realization: runtime_types.Realization,
) ![]u8 {
    return invocation.invokeBytesSelected(scratch, output, command, realization);
}

pub fn requireSurface(comptime ordinary: type, comptime checked: type) void {
    comptime {
        @setEvalBranchQuota(100_000);
        sameNames(ordinary, checked);
        sameNames(ordinary.Host, checked.Host);
        sameNames(ordinary.Compiler, checked.Compiler);
        var fields: []const []const u8 = &.{"scalar_field_reuse"};
        for (std.meta.fieldNames(ordinary.Compiler.Options)) |name| fields = fields ++ .{name};
        if (!equalNames(fields, std.meta.fieldNames(checked.Compiler.Options)))
            @compileError("the checked Compiler options differ beyond scalar_field_reuse");
        for (@typeInfo(ordinary).@"struct".decl_names) |name| {
            if (std.mem.eql(u8, name, "Host") or std.mem.eql(u8, name, "Compiler")) continue;
            const Ordinary = @TypeOf(@field(ordinary, name));
            if (Ordinary != @TypeOf(@field(checked, name)) or
                (Ordinary == type and @field(ordinary, name) != @field(checked, name)))
                @compileError("the checked root declares " ++ name ++ " differently");
        }
    }
}

fn sameNames(comptime ordinary: type, comptime checked: type) void {
    const names = declNames(ordinary);
    if (!equalNames(names, declNames(checked)))
        @compileError("the checked surface differs from the ordinary surface in " ++
            @typeName(ordinary));
}

fn declNames(comptime T: type) []const []const u8 {
    return switch (@typeInfo(T)) {
        inline .@"struct", .@"opaque" => |info| info.decl_names,
        else => unreachable,
    };
}

fn equalNames(comptime left: []const []const u8, comptime right: []const []const u8) bool {
    if (left.len != right.len) return false;
    for (left) |name| {
        for (right) |other| {
            if (std.mem.eql(u8, name, other)) break;
        } else return false;
    }
    return true;
}
