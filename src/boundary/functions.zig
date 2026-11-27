// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const source = @import("horos").source;
const capsules = @import("../semantic/capsule.zig");
const views = @import("../semantic/views.zig");
const view_queries = @import("../semantic/view_queries.zig");
const examples = @import("../semantic_examples.zig");
const service = @import("../semantic/service.zig");
const instrumentation = @import("../semantic/instrumentation.zig");
const compiler = @import("../semantic/runtime_compiler.zig");
const trusted = @import("../semantic/trusted.zig");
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
    pub fn example(arena: Allocator) !source.ast.Module {
        var builder = source.Builder.init(arena);
        return examples.example(&builder);
    }
};

pub const Instrumentation = struct {
    pub const Hooks = instrumentation.Hooks;
    pub const Trace = instrumentation.Trace;
    pub const Output = instrumentation.Output;
};

pub const Compiler = struct {
    pub const checker_identity = compiler.checker_identity;
    pub const Policy = @FieldType(compiler.Options, "policy");
    pub const Options = struct {
        horos_package: []const u8,
        hooks: Instrumentation.Hooks = .{},
        policy: Policy = (compiler.Options{ .horos_package = "" }).policy,
    };
    pub const RecordProposal = compiler.RecordProposal;
    pub const DeriveOptions = compiler.DeriveOptions;
    pub const SourceModule = compiler.SourceModule;
    pub const SourceHelper = compiler.SourceHelper;
    pub const Lineage = @import("../semantic/artifact.zig").Lineage;
    pub const Source = struct {
        realization: Digest,
        image: Digest,
        guest: ?Digest,
        generic: SourceModule,
        selected: SourceModule,
        helpers: [4]SourceHelper,
        lineage: ?Lineage,
    };
    pub const SourceReferences = compiler.SourceReferences;

    pub fn compile(output: Allocator, guest: ?[]const u8, options: Options) ![]u8 {
        var program = if (guest) |image| try preparation.Prepared.init(output, image) else null;
        defer if (program) |*value| value.deinit();
        return compiler.compile(output, .{
            .horos_package = options.horos_package,
            .guest = if (program) |*value| try value.admitted() else null,
            .hooks = options.hooks,
            .policy = options.policy,
        });
    }
    pub fn sourceReferences(arena: Allocator, module: source.ast.Module) !SourceReferences {
        return (try compiler.sourceReferences(arena, module)).value;
    }
    pub fn exportSource(arena: Allocator, runtime: []const u8, identity: Digest) !Source {
        var admitted = try trusted.Artifact.init(arena, runtime, identity);
        return sourceOf((try compiler.exportSource(arena, &admitted)).value);
    }
};

pub fn invoke(
    scratch: Allocator,
    output: Allocator,
    command: []const u8,
    realization: runtime_types.Realization,
) ![]u8 {
    return invocation.invokeBytesSelected(scratch, output, command, realization);
}

pub fn sourceOf(bundle: anytype) Compiler.Source {
    return .{
        .realization = bundle.realization,
        .image = bundle.image,
        .guest = bundle.guest,
        .generic = bundle.generic,
        .selected = bundle.selected,
        .helpers = bundle.helpers,
        .lineage = if (@hasField(@TypeOf(bundle), "lineage")) bundle.lineage else null,
    };
}
