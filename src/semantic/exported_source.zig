const artifact = @import("artifact.zig");
const compiler = @import("compiler.zig");

pub const ExportedSource = struct { approved_root: artifact.Digest, source: Source };

pub const Source = union(enum) {
    lowering: compiler.SourceBundle,
    transport: Transport,
};

pub const Transport = struct {
    realization: artifact.Digest,
    image: artifact.Digest,
    emitter: artifact.Digest,
    guest: ?artifact.Digest,
    requirements: artifact.Requirements,
    bridge: @FieldType(compiler.SourceBundle, "bridge"),
    generic: compiler.SourceModule,
    selected: compiler.SourceModule,
    helpers: [4]compiler.SourceHelper,
    generic_entries: compiler.SourceEntries,
    selected_entries: compiler.SourceEntries,
    generic_roles: [9]compiler.SourceRole,
    selected_roles: []const compiler.SourceRole,
    generic_pure_entries: [6]compiler.PureEntry,
    parameters: @FieldType(compiler.SourceBundle, "parameters"),
    anchors: []const artifact.Anchor,
    branch_returns: []const u64,
    template_entries: []const u64,
    evidence: struct {
        transport: []const u8,
        derivation: ?compiler.Derivation,
    },
};
