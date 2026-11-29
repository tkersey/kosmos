const std = @import("std");
pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});
    const dependency = b.dependency("kosmos", .{
        .target = target,
        .optimize = optimize,
        .@"host-target" = b.option(
            []const u8,
            "host-target",
            "Explicit arch-os-abi for the dependency's host tools (default: the build host)",
        ),
        .@"host-cpu" = b.option(
            []const u8,
            "host-cpu",
            "CPU model for -Dhost-target (default: baseline)",
        ),
        .@"qualify-candidate" = b.option(
            bool,
            "qualify-candidate",
            "Run the consumer against the qualification candidate",
        ) orelse false,
    });
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "kosmos", .module = dependency.module("kosmos") },
        .{ .name = "horos", .module = dependency.module("horos") },
        .{ .name = "horos_data", .module = dependency.module("horos_data") },
    };
    const module = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    const selection = b.addOptions();
    selection.addOption(bool, "candidate_core", b.option(
        bool,
        "candidate-core",
        "Run the intermediate evaluator on core",
    ) orelse !@import("kosmos").packaged_direct_qualified);
    module.addOptions("selection", selection);
    const example = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = dependency.path("examples/host.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    b.getInstallStep().dependOn(&b.addRunArtifact(example).step);
    module.addAnonymousImport("image", .{ .root_source_file = b.option(
        std.Build.LazyPath,
        "image",
        "Existing independently emitted program",
    ) orelse @panic("provide -Dimage") });
    const executable = b.addExecutable(.{
        .name = "kosmos-native-consumer",
        .root_module = module,
    });
    const run = b.addRunArtifact(executable);
    run.has_side_effects = true;
    b.getInstallStep().dependOn(&run.step);
}
