const std = @import("std");
const kernel_abi = @import("src/kernel/abi.zig");
const default_realization = @import("src/interpreter_v2/runtime_types.zig").default_realization;
pub const packaged_direct_qualified = std.mem.eql(
    u8,
    @import("src/semantic_packaged.zig").artifact_sha256,
    &std.fmt.bytesToHex(@import("src/direct/qualification.zig").artifact_sha256, .lower),
);
const Profile = struct {
    zig: []const u8,
    target: []const u8,
    hostMode: []const u8,
    kernelMode: []const u8,
    wasmBackend: enum { llvm },
    wasmLinker: enum { lld },
    cpu: []const u8,
    features: []const []const u8,
    stackBytes: u64,
    maximumMemoryBytes: u64,
    defaults: struct { input: usize, working: usize, output: usize },
};

comptime {
    if (!std.mem.eql(u8, @import("builtin").zig_version_string, "0.17.1"))
        @compileError("Zig 0.17.1 is required");
}

pub fn build(b: *std.Build) void {
    const options = configureOptions(b);
    const dependencies = configureDependencies(b, options) orelse return;
    configureRecoveryPrefetch(b, options, dependencies);
    const storage_checks = configureStorageChecks(b, options, dependencies);
    const host_modules = configureHostModules(b, options, dependencies);
    const artifact_images = configureArtifactImages(b, options, host_modules);
    const runtime_modules = configureRuntimeModules(
        b,
        options,
        dependencies,
        host_modules,
        artifact_images,
    );
    const publication = configurePublication(
        b,
        options,
        dependencies,
        host_modules,
        runtime_modules,
    );
    const baseline = configureBaseline(b, options, host_modules);
    configureEconomy(b, options, host_modules, runtime_modules, baseline);
    const sessions = configureSessions(b, options, dependencies, host_modules, publication);
    const driver = configureDriver(b, host_modules, runtime_modules, baseline);
    configureSemantics(b, storage_checks, host_modules, baseline, sessions, driver);
    const direct_checks = configureDirect(b, options, dependencies, host_modules, publication);
    configurePublicTests(b, host_modules, publication, driver);
    configureRegistry(b, options.host, dependencies, publication, driver);
    const wasm_modules = configureWasmModules(
        b,
        options,
        dependencies,
        runtime_modules,
        options.kernel_realization,
    );
    const kernel = configureKernel(b, options, wasm_modules);
    configureRewriteBenchmark(b, options, dependencies, runtime_modules, publication, kernel);
    configureCompiled(b, options, dependencies, publication, runtime_modules, wasm_modules);
    const profile = configureRuntimeProfile(b, options, wasm_modules);
    const packages = configurePackages(b, kernel, profile, artifact_images.selected_artifact);
    const fixtures = configureFixtures(b, options, host_modules, publication);
    configureHostApi(b, host_modules, publication, driver);
    const plan = configurePlanProbe(b, options, dependencies, runtime_modules);
    const foreign_checks = configureForeignChecks(b, kernel, plan, packages, fixtures, publication);
    const identity = configureIdentityChecks(b, options.host, dependencies, wasm_modules, kernel);
    foreign_checks.current_check.step.dependOn(identity);
    const source_checks = configureSourceChecks(b, options, dependencies, kernel, fixtures);
    configureLockstep(b, .{
        .options = options,
        .dependencies = dependencies,
        .host_modules = host_modules,
        .runtime_modules = runtime_modules,
        .publication = publication,
        .source_checks = source_checks,
        .direct_checks = direct_checks,
    });
    const portable_checks = configurePortableChecks(b, kernel, fixtures);
    configureQualification(
        b,
        host_modules.target,
        dependencies,
        driver,
        foreign_checks,
        source_checks,
        portable_checks,
        configureActivation(b, wasm_modules),
    );
    if (options.compile_only) configureCompileOnly(b);
}

fn configureRewriteBenchmark(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    runtime: RuntimeModules,
    native: Publication,
    kernel: Kernel,
) void {
    const module = native.sources(b, "bench_rewrites.zig");
    module.link_libc = true;
    const exe = b.addExecutable(.{ .name = "rewrite-bench", .root_module = module });
    b.step("bench-rewrite-tools", "Install the native rewrite benchmark driver")
        .dependOn(&b.addInstallArtifact(exe, .{}).step);
    const run = b.addSystemCommand(&.{ "node", "--v8-pool-size=4" });
    run.addFileArg2(b.path("bench/rewrites.mjs"), .{ .make_absolute = true });
    run.addFileArg2(kernel.bin, .{ .make_absolute = true });
    run.addArg("--native");
    run.addFileArg2(exe.getEmittedBin(), .{ .make_absolute = true });
    run.addArg("--out");
    run.addDirectoryArg2(b.graph.path(.install_prefix, "rewrite-data"), .{ .make_absolute = true });
    run.addPassthruArgs();
    run.has_side_effects = true;
    b.step("bench-rewrites", "Measure matched native and WASM rewrites (JSONL)")
        .dependOn(&run.step);
    const probe = configureWasmModules(
        b,
        options,
        dependencies,
        runtime,
        options.kernel_realization,
    );
    probe.current_module.root_source_file = b.path("src/kernel_rewrite_probe.zig");
    probe.current_module.export_symbol_names = &(kernel_abi.export_names ++ .{
        "probe_buffer", "probe_refusal",
    });
    const diagnostic = configureKernel(b, options, probe);
    b.step("bench-rewrite-probe", "Install the diagnostic-only compiled-plan probe")
        .dependOn(&b.addInstallFile(diagnostic.bin, "runtime/rewrite-probe.wasm").step);
}

fn configureCompileOnly(b: *std.Build) void {
    for (b.top_level_steps.values()) |top_level| {
        var reached: std.array_hash_map.Auto(*std.Build.Step, void) = .empty;
        var compiles: std.ArrayList(*std.Build.Step) = .empty;
        reached.put(b.allocator, &top_level.step, {}) catch @panic("OOM");
        var index: usize = 0;
        while (index < reached.count()) : (index += 1) {
            const step = reached.keys()[index];
            if (step.tag == .compile) {
                compiles.append(b.allocator, step) catch @panic("OOM");
                continue;
            }
            for (step.dependencies.items) |dependency| {
                reached.put(b.allocator, dependency, {}) catch @panic("OOM");
            }
        }
        top_level.step.dependencies = compiles;
    }
}

const SessionGroup = enum { behavior, ownership, regressions };
const SourceGroup = enum { first, second, third };
const DirectGroup = enum { fixed, generated };
const CompiledGroup = enum { first, second, third, fourth, executors };
const FixtureProfile = enum { full, prepared_only };

const Options = struct {
    host: std.Build.ResolvedTarget,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    profile: Profile,
    use_packaged_runtime: bool,
    compile_only: bool,
    ahead_symbols: bool,
    session_group: ?SessionGroup,
    source_group: ?SourceGroup,
    direct_group: ?DirectGroup,
    compiled_group: ?CompiledGroup,
    fixture_profile: FixtureProfile,
    economy_workload: ?[]const u8,
    input_capacity: usize,
    working_capacity: usize,
    output_capacity: usize,
    maximum_memory: u64,
    package: @TypeOf(@import("build.zig.zon")),
    kernel_mode: std.lang.Optimize,
    kernel_realization: ?[]const u8,
    compiled_fuzz_strict: bool,
};

fn hostTarget(b: *std.Build) std.Build.ResolvedTarget {
    const arch_os_abi = b.option(
        []const u8,
        "host-target",
        "Explicit arch-os-abi for host tools and native tests (default: the build host)",
    );
    const cpu = b.option(
        []const u8,
        "host-cpu",
        "CPU model for -Dhost-target (default: baseline)",
    );
    if (arch_os_abi == null) {
        if (cpu == null) return b.graph.host;
        std.debug.print("-Dhost-cpu requires -Dhost-target\n", .{});
        return rejectHostTarget(b);
    }
    const query = std.Build.parseTargetQuery(.{
        .arch_os_abi = arch_os_abi.?,
        .cpu_features = cpu,
    }) catch |err| switch (err) {
        error.ParseFailed => return rejectHostTarget(b),
    };
    if (query.cpu_arch == null or query.os_tag == null or query.abi == null) {
        std.debug.print("-Dhost-target must name the architecture, OS and ABI\n", .{});
        return rejectHostTarget(b);
    }
    return b.resolveTargetQuery(query);
}

fn rejectHostTarget(b: *std.Build) std.Build.ResolvedTarget {
    b.invalid_user_input = true;
    return b.graph.host;
}

fn buildsForHost(host: std.Build.ResolvedTarget, target: std.Build.ResolvedTarget) bool {
    if (host.query.isNative()) return target.query.isNative();
    return target.query.eql(host.query);
}

fn configureOptions(b: *std.Build) Options {
    const host = hostTarget(b);
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const profile = std.json.parseFromSliceLeaky(
        Profile,
        b.allocator,
        @embedFile("build-profile.json"),
        .{},
    ) catch @panic("invalid runtime profile");
    // Declare options before a cold lazy dependency fetch can return.
    const use_packaged_runtime = b.option(
        bool,
        "packaged-runtime",
        "Use the source/compiler/content-bound evaluator artifact",
    ) orelse true;
    const compile_only = b.option(
        bool,
        "compile-only",
        "Compile what the requested steps run, without running or installing it",
    ) orelse false;
    const groups = configureGroups(b);
    const fixture_profile = b.option(
        FixtureProfile,
        "fixture-profile",
        "Select native fixture commands (default: full)",
    ) orelse .full;
    const compiled_fuzz_strict = compiledFuzzStrict(b);
    const economy_workload = b.option(
        []const u8,
        "economy-workload",
        "Select one semantic economy workload",
    );
    const kernel_realization: ?[]const u8 = b.option(
        []const u8,
        "kernel-realization",
        "Select the kernel and native peer realization: core, direct or lockstep",
    ) orelse if (packaged_direct_qualified) null else "core";
    const capacities = configureCapacities(b, profile);
    const package = @import("build.zig.zon");
    const kernel_mode = std.meta.stringToEnum(
        std.lang.Optimize,
        profile.kernelMode,
    ) orelse @panic("invalid kernel mode");

    return .{
        .host = host,
        .target = target,
        .optimize = optimize,
        .profile = profile,
        .use_packaged_runtime = use_packaged_runtime,
        .compile_only = compile_only,
        .ahead_symbols = aheadSymbols(b),
        .session_group = groups.session,
        .source_group = groups.source,
        .direct_group = groups.direct,
        .compiled_group = groups.compiled,
        .fixture_profile = fixture_profile,
        .economy_workload = economy_workload,
        .input_capacity = capacities.input_capacity,
        .working_capacity = capacities.working_capacity,
        .output_capacity = capacities.output_capacity,
        .maximum_memory = capacities.maximum_memory,
        .package = package,
        .kernel_mode = kernel_mode,
        .kernel_realization = kernel_realization,
        .compiled_fuzz_strict = compiled_fuzz_strict,
    };
}

const Groups = struct {
    session: ?SessionGroup,
    source: ?SourceGroup,
    direct: ?DirectGroup,
    compiled: ?CompiledGroup,
};

fn configureGroups(b: *std.Build) Groups {
    return .{
        .session = b.option(
            SessionGroup,
            "session-group",
            "Select independent session qualification cases (default: all)",
        ),
        .source = b.option(
            SourceGroup,
            "source-group",
            "Select one of three disjoint thirds of the source fixtures (default: all)",
        ),
        .direct = b.option(
            DirectGroup,
            "direct-group",
            "Select the fixed or the generated direct realization tests (default: both)",
        ),
        .compiled = b.option(
            CompiledGroup,
            "compiled-group",
            "Run one part of the compiled executor tests (default: the whole binary at once)",
        ),
    };
}

fn aheadSymbols(b: *std.Build) bool {
    return b.option(
        bool,
        "ahead-symbols",
        "Keep debug info in the ahead-of-time lanes' tests for stack traces (default: stripped)",
    ) orelse false;
}

fn compiledFuzzStrict(b: *std.Build) bool {
    return b.option(
        bool,
        "compiled-fuzz-strict",
        "Keep the capacity decision's witness checks in compiled-fuzz (default: true)",
    ) orelse true;
}

const Capacities = struct {
    input_capacity: usize,
    working_capacity: usize,
    output_capacity: usize,
    maximum_memory: u64,
};

fn configureCapacities(b: *std.Build, profile: Profile) Capacities {
    const input_capacity = b.option(
        usize,
        "input-capacity",
        "Initial current input budget",
    ) orelse profile.defaults.input;
    const working_capacity = b.option(
        usize,
        "working-capacity",
        "Initial current working allocation budget",
    ) orelse profile.defaults.working;
    const output_capacity = b.option(
        usize,
        "output-capacity",
        "Initial current output budget",
    ) orelse profile.defaults.output;
    const maximum_memory = b.option(
        u64,
        "maximum-memory",
        "Current wasm32 memory maximum in whole pages",
    ) orelse profile.maximumMemoryBytes;
    return .{
        .input_capacity = input_capacity,
        .working_capacity = working_capacity,
        .output_capacity = output_capacity,
        .maximum_memory = maximum_memory,
    };
}

const Dependencies = struct {
    source: std.Build.LazyPath,
    recovery_source: std.Build.LazyPath,
    data: *std.Build.Module,
    host_data: *std.Build.Module,
    public_kosmos: *std.Build.Module,
    recovery_kosmos: *std.Build.Module,
    selection: *std.Build.Step.Options,
    compiler: CompilerOptions,
    ahead_empty: *std.Build.Module,
};

fn configureRecoveryPrefetch(b: *std.Build, options: Options, deps: Dependencies) void {
    const prefetch = b.step("prefetch-recovery", "Install both pinned Horos sources for --system");
    installHoros(b, prefetch, deps.source, options.package.dependencies.horos.hash);
    if (comptime sharedHoros(options.package)) {
        deps.recovery_source.addStepDependencies(prefetch);
    } else installHoros(b, prefetch, deps.recovery_source, options.package.horos_recovery.hash);
}

fn installHoros(
    b: *std.Build,
    prefetch: *std.Build.Step,
    source: std.Build.LazyPath,
    hash: []const u8,
) void {
    const install = b.addInstallDirectory(.{
        .source_dir = source,
        .install_dir = .prefix,
        .install_subdir = hash,
    });
    prefetch.dependOn(&install.step);
}

fn sharedHoros(comptime package: anytype) bool {
    return std.mem.eql(u8, package.horos_recovery.hash, package.dependencies.horos.hash);
}

fn configureDependencies(b: *std.Build, options: Options) ?Dependencies {
    const recovery_override = b.option(
        std.Build.LazyPath,
        "horos-recovery-source",
        "Override the pinned recovery compiler source",
    );
    const supplied_source = b.option(
        std.Build.LazyPath,
        "horos-source",
        "Override the pinned Horos source",
    ) orelse pinned: {
        const dependency = b.lazyDependency("horos", .{
            .target = options.target,
            .optimize = options.optimize,
            .@"data-only" = true,
        }) orelse return null;
        break :pinned dependency.path("");
    };
    if (supplied_source == .cwd_relative and
        !std.Io.Dir.path.isAbsolute(supplied_source.cwd_relative))
        @panic("Horos source path must be absolute");
    const source = authenticatedSource(b, supplied_source, options.package.dependencies.horos);
    const data = b.addModule("horos_data", .{
        .root_source_file = source.path(b, "src/data/root.zig"),
        .target = options.target,
        .optimize = options.optimize,
    });
    const host_data = if (buildsForHost(options.host, options.target)) data else b.createModule(.{
        .root_source_file = source.path(b, "src/data/root.zig"),
        .target = options.host,
        .optimize = options.optimize,
    });
    const reverse = reverseHostImport(b) catch |err|
        std.debug.panic("host import graph: {t}", .{err});
    const selection = compilerSelection(b, false, reverse);
    const public_kosmos = b.addModule("kosmos", .{
        .root_source_file = b.path("src/root.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{.{ .name = "horos_data", .module = data }},
    });
    public_kosmos.addOptions("kosmos_selection", selection);
    const recovery_kosmos = b.addModule("kosmos_recovery", .{
        .root_source_file = b.path("src/root.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{.{ .name = "horos_data", .module = data }},
    });
    recovery_kosmos.addOptions("kosmos_selection", compilerSelection(b, true, reverse));
    const ahead_empty = aheadRegistry(b, null, &.{}, false);
    recovery_kosmos.addImport("ahead_registry", ahead_empty);

    return .{
        .source = source,
        .recovery_source = if (recovery_override == null and comptime sharedHoros(options.package))
            source
        else
            recoverySource(b, options, recovery_override),
        .data = data,
        .host_data = host_data,
        .public_kosmos = public_kosmos,
        .recovery_kosmos = recovery_kosmos,
        .selection = selection,
        .compiler = compilerOptions(b, options),
        .ahead_empty = ahead_empty,
    };
}

fn compilerSelection(
    b: *std.Build,
    checked: bool,
    reverse: ?[]const u8,
) *std.Build.Step.Options {
    const selection = b.addOptions();
    selection.addOption(bool, "checked", checked);
    if (reverse) |path| selection.addOption([]const u8, "reverse_import", path);
    return selection;
}

fn recoverySource(
    b: *std.Build,
    options: Options,
    supplied: ?std.Build.LazyPath,
) std.Build.LazyPath {
    const package = options.package.horos_recovery;
    if (supplied) |source| {
        if (source == .cwd_relative and !std.Io.Dir.path.isAbsolute(source.cwd_relative))
            @panic("Horos recovery source path must be absolute");
        return authenticatedSource(b, source, package);
    }
    const original = std.Build.package_map.get(options.package.dependencies.horos.hash).?;
    if (original.available) {
        const store = std.fs.path.dirname(original.build_root) orelse ".";
        const path = b.pathJoin(&.{ store, package.hash });
        const installed = b.graph.cwdRelativePath(path);
        b.dependOnDirectoryMetadata(b.graph.cwdRelativePath(store));
        if (std.Io.Dir.cwd().access(b.graph.io, path, .{})) |_| {
            return authenticatedSource(b, installed, package);
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return authenticatedSource(b, installed, package),
        }
    }
    if (!b.graph.system_package_mode) return authenticatedSource(b, null, package);
    const missing = b.addFail("Missing recovery compiler package " ++ package.hash ++
        ". Install it beside the ordinary Horos package or supply -Dhoros-recovery-source.");
    const unavailable = b.addWriteFiles();
    unavailable.step.dependOn(&missing.step);
    return unavailable.getDirectory();
}

fn authenticatedSource(
    b: *std.Build,
    supplied_source: ?std.Build.LazyPath,
    comptime package: anytype,
) std.Build.LazyPath {
    // Fetch captures the selected package without executing its build code.
    // Every compiler/emitter consumes the authenticated cache snapshot, never
    // the caller's mutable source directory after verification.
    const admission = if (supplied_source) |source| supplied: {
        const fetch = b.addRunFile(.zig_exe);
        fetch.addArg("fetch");
        fetch.addDirectoryArg2(source, .{ .make_absolute = true });
        break :supplied fetch;
    } else pinned: {
        const fetch = b.addSystemCommand(&.{
            "sh",
            "-c",
            "if test -f \"p/$1.tar.gz\"; then " ++
                "ZIG_GLOBAL_CACHE_DIR=\"$4\" exec \"$2\" fetch \"$PWD/p/$1.tar.gz\"; " ++
                "else exec \"$2\" fetch \"$3\"; fi",
            "fetch-pinned",
            package.hash,
        });
        fetch.addFileArg2(.zig_exe, .{ .make_absolute = true });
        fetch.addArg(package.url);
        _ = fetch.addOutputDirectoryArg2("verified", .{ .make_absolute = true });
        break :pinned fetch;
    };
    admission.setCwd(b.graph.path(.global_cache, ""));
    declareEnvironment(b, admission, &fetch_environment);
    admission.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", ".");
    admission.expectStdOutEqual(package.hash ++ "\n");
    _ = admission.captureStdErr(.{});
    admission.has_side_effects = true;
    const snapshot = b.addSystemCommand(&.{ "tar", "-xzf" });
    // Hash only extraction inputs, not caller run IDs or unrelated credentials.
    // PATH still selects tar's decompressor; ambient archive options stay absent.
    declareEnvironment(b, snapshot, &.{"PATH"});
    snapshot.addFileArg2(b.graph.path(
        .global_cache,
        "p/" ++ package.hash ++ ".tar.gz",
    ), .{ .make_absolute = true });
    snapshot.addArgs(&.{ "--strip-components=1", "--no-same-owner", "-C" });
    const source = snapshot.addOutputDirectoryArg2("horos", .{});
    snapshot.step.dependOn(&admission.step);
    return source;
}

const fetch_environment = [_][]const u8{
    "PATH",        "http_proxy", "HTTP_PROXY", "https_proxy",
    "HTTPS_PROXY", "all_proxy",  "ALL_PROXY",  "ZIG_DEBUG_CMD",
};

fn declareEnvironment(b: *std.Build, run: *std.Build.Step.Run, names: []const []const u8) void {
    run.clearEnvironment();
    for (names) |name| {
        if (b.graph.environ_map.get(name)) |value| run.setEnvironmentVariable(name, value);
    }
}

const StorageChecks = struct {
    run_native_tests: *std.Build.Step.Run,
};

fn configureStorageChecks(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
) StorageChecks {
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/interpreter_v2/tests.zig"),
        .target = options.host,
        .optimize = options.optimize,
        .imports = &.{.{ .name = "horos_data", .module = dependencies.host_data }},
    }) });
    const run_native_tests = b.addRunArtifact(tests);
    b.step("build-storage-check", "Build the native storage test artifact")
        .dependOn(&tests.step);
    run_native_tests.has_side_effects = true;
    b.step("check-storage", "Check current private storage and allocation contracts")
        .dependOn(&run_native_tests.step);
    const activation_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/interpreter_v2/activation_slots_tests.zig"),
        .target = options.host,
        .optimize = options.optimize,
        .imports = &.{.{ .name = "horos_data", .module = dependencies.host_data }},
    }) });
    const run_activation_tests = b.addRunArtifact(activation_tests);
    run_activation_tests.has_side_effects = true;
    b.step("check-activation-storage", "Check stable activation storage and failure atomicity")
        .dependOn(&run_activation_tests.step);

    return .{ .run_native_tests = run_native_tests };
}

const HostModules = struct {
    target: std.Build.ResolvedTarget,
    host_mode: std.lang.Optimize,
    source_data: *std.Build.Module,
    horos: *std.Build.Module,
    recovery: *std.Build.Module,
    recovery_options: *std.Build.Step.Options,
    runtime_bindings: []const u8,
    compiler_options: *std.Build.Step.Options,
    diagnostic_fixture: *std.Build.Module,
    ahead: *std.Build.Module,

    fn bindRecovery(self: HostModules, module: *std.Build.Module) void {
        module.addImport("horos_recovery", self.recovery);
        module.addOptions("recovery_options", self.recovery_options);
    }

    fn bindCompiler(self: HostModules, module: *std.Build.Module) void {
        module.addOptions("compiler_options", self.compiler_options);
        module.addImport("ahead_registry", self.ahead);
    }
};

fn configureHostModules(b: *std.Build, options: Options, dependencies: Dependencies) HostModules {
    const host_mode = std.meta.stringToEnum(
        std.lang.Optimize,
        options.profile.hostMode,
    ) orelse @panic("invalid host mode");
    const source_data = if (host_mode == options.optimize)
        dependencies.host_data
    else
        b.createModule(.{
            .root_source_file = dependencies.source.path(b, "src/data/root.zig"),
            .target = options.host,
            .optimize = host_mode,
        });
    const native = buildsForHost(options.host, options.target) and host_mode == options.optimize;
    const horos = horosModule(b, dependencies.source, options.host, host_mode, source_data);
    const public_horos = if (native) horos else horosModule(
        b,
        dependencies.source,
        options.target,
        options.optimize,
        dependencies.data,
    );
    b.modules.putNoClobber(b.allocator, "horos", public_horos) catch @panic("OOM");
    dependencies.public_kosmos.addImport("horos", public_horos);
    dependencies.recovery_kosmos.addImport("horos", public_horos);
    const recovery_shares_horos = comptime std.mem.eql(
        u8,
        options.package.horos_recovery.hash,
        options.package.dependencies.horos.hash,
    );
    const recovery = if (recovery_shares_horos)
        horos
    else
        horosModule(b, dependencies.recovery_source, options.host, host_mode, null);
    const recovery_options = b.addOptions();
    recovery_options.addOption([]const u8, "horos_package", options.package.horos_recovery.hash);
    const sources = recoverySources(b);
    recovery_options.addOption([]const []const u8, "sources", sources);
    dependencies.recovery_kosmos.addOptions("recovery_options", recovery_options);
    dependencies.recovery_kosmos.addImport("horos_recovery", if (recovery_shares_horos)
        public_horos
    else if (native) recovery else horosModule(
        b,
        dependencies.recovery_source,
        options.target,
        options.optimize,
        null,
    ));
    for ([_]*std.Build.Module{ dependencies.public_kosmos, dependencies.recovery_kosmos }) |mod|
        mod.addOptions("compiler_options", dependencies.compiler.ordinary);
    const diagnostic_fixture = b.createModule(.{
        .root_source_file = b.path("src/diagnostic_replay_fixture.zig"),
        .target = options.host,
        .optimize = host_mode,
        .imports = &.{.{ .name = "horos", .module = horos }},
    });
    return .{
        .target = options.host,
        .host_mode = host_mode,
        .source_data = source_data,
        .horos = horos,
        .recovery = recovery,
        .recovery_options = recovery_options,
        .runtime_bindings = runtimeBindings(b, options, sources) catch |err|
            std.debug.panic("runtime bindings: {t}", .{err}),
        .compiler_options = dependencies.compiler.host,
        .ahead = dependencies.ahead_empty,
        .diagnostic_fixture = diagnostic_fixture,
    };
}

fn horosModule(
    b: *std.Build,
    source: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    shared_data: ?*std.Build.Module,
) *std.Build.Module {
    const data = shared_data orelse b.createModule(.{
        .root_source_file = source.path(b, "src/data/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    return b.createModule(.{
        .root_source_file = source.path(b, "src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "horos_data", .module = data }},
    });
}

const ArtifactImages = struct {
    semantic_artifact: std.Build.LazyPath,
    selected_artifact: std.Build.LazyPath,
};

fn configureArtifactImages(
    b: *std.Build,
    options: Options,
    host_modules: HostModules,
) ArtifactImages {
    const artifact_options = b.addOptions();
    artifact_options.addOption(
        []const u8,
        "horos_package",
        options.package.dependencies.horos.hash,
    );
    // Qualification rebuilds the evaluator from source and compares exact
    // packaged bytes. A downstream consumer checks the shipped source/compiler/
    // content bindings instead of recompiling that host generator. Runtime
    // artifact and guest admission are identical in both cases.
    const artifact_emitter = b.addExecutable(
        .{
            .name = "kosmos-semantic-artifact",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("src/semantic_artifact.zig"),
                    .target = options.host,
                    .optimize = host_modules.host_mode,
                    .imports = &.{ .{ .name = "horos_data", .module = host_modules.source_data }, .{
                        .name = "horos",
                        .module = host_modules.horos,
                    } },
                },
            ),
        },
    );
    artifact_emitter.root_module.addOptions("artifact_options", artifact_options);
    const emit_artifact = b.addRunArtifact(artifact_emitter);
    const semantic_artifact = emit_artifact.captureStdOut(.{});
    const selected_artifact = if (options.use_packaged_runtime) packaged: {
        const emitter = b.addExecutable(
            .{
                .name = "kosmos-packaged-artifact",
                .root_module = b.createModule(
                    .{
                        .root_source_file = b.path("src/semantic_packaged.zig"),
                        .target = options.host,
                        .optimize = host_modules.host_mode,
                    },
                ),
            },
        );
        emitter.root_module.addOptions("artifact_options", artifact_options);
        break :packaged b.addRunArtifact(emitter).captureStdOut(.{});
    } else semantic_artifact;

    return .{ .semantic_artifact = semantic_artifact, .selected_artifact = selected_artifact };
}

const RuntimeModules = struct {
    runtime_source: std.Build.LazyPath,
    kernel_source: std.Build.LazyPath,
    packaged_runtime: *std.Build.Module,
    rebuilt_directory: std.Build.LazyPath,
};

fn configureRuntimeModules(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    host_modules: HostModules,
    artifact_images: ArtifactImages,
) RuntimeModules {
    const runtime_files = b.addWriteFiles();
    _ = runtime_files.addCopyFile(artifact_images.selected_artifact, "semantic-core.kar");
    const runtime_source = runtime_files.add("runtime.zig", host_modules.runtime_bindings);
    const packaged_runtime = b.createModule(.{
        .root_source_file = runtime_source,
        .target = options.host,
        .optimize = host_modules.host_mode,
    });
    const rebuilt_directory = if (!options.use_packaged_runtime)
        runtime_files.getDirectory()
    else rebuilt: {
        const files = b.addWriteFiles();
        _ = files.addCopyFile(artifact_images.semantic_artifact, "semantic-core.kar");
        break :rebuilt files.getDirectory();
    };
    const public_runtime = if (buildsForHost(options.host, options.target))
        packaged_runtime
    else
        b.createModule(.{
            .root_source_file = runtime_source,
            .target = options.target,
            .optimize = options.optimize,
        });
    dependencies.public_kosmos.addImport("packaged_runtime", public_runtime);
    dependencies.recovery_kosmos.addImport("packaged_runtime", public_runtime);
    b.step("semantic-artifact", "Compile and admit the reproducible portable evaluator bundle")
        .dependOn(&b.addInstallFile(artifact_images.semantic_artifact, "semantic-core.kar").step);

    return .{
        .runtime_source = runtime_source,
        .kernel_source = kernelRuntimeSource(b, options, host_modules, artifact_images),
        .packaged_runtime = packaged_runtime,
        .rebuilt_directory = rebuilt_directory,
    };
}

fn kernelRuntimeSource(
    b: *std.Build,
    options: Options,
    host_modules: HostModules,
    artifact_images: ArtifactImages,
) std.Build.LazyPath {
    const deflate = b.addRunArtifact(b.addExecutable(.{
        .name = "packaged-deflate",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/packaged_deflate.zig"),
            .target = options.host,
            .optimize = host_modules.host_mode,
        }),
    }));
    deflate.addFileArg2(artifact_images.selected_artifact, .{});
    const files = b.addWriteFiles();
    _ = files.addCopyFile(artifact_images.selected_artifact, "semantic-core.kar");
    _ = files.addCopyFile(deflate.captureStdOut(.{}), "semantic-core.kar.deflate");
    return files.add("runtime.zig", b.fmt(
        "{s}pub const deflated = @embedFile(\"semantic-core.kar.deflate\");\n",
        .{host_modules.runtime_bindings},
    ));
}

const Publication = struct {
    host_kosmos: *std.Build.Module,
    host_mode: std.lang.Optimize,
    horos_data: *std.Build.Module,
    horos: *std.Build.Module,
    packaged_runtime: *std.Build.Module,
    selection: *std.Build.Step.Options,
    compiler: *std.Build.Step.Options,
    ahead: *std.Build.Module,

    fn sources(self: Publication, b: *std.Build, root: []const u8) *std.Build.Module {
        const module = b.createModule(.{
            .root_source_file = b.path(root),
            .target = self.host_kosmos.resolved_target.?,
            .optimize = self.host_mode,
            .imports = &.{
                .{ .name = "horos_data", .module = self.horos_data },
                .{ .name = "horos", .module = self.horos },
                .{ .name = "packaged_runtime", .module = self.packaged_runtime },
            },
        });
        module.addOptions("kosmos_selection", self.selection);
        module.addOptions("compiler_options", self.compiler);
        module.addImport("ahead_registry", self.ahead);
        return module;
    }
};

fn configurePublication(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    host_modules: HostModules,
    runtime_modules: RuntimeModules,
) Publication {
    const host_kosmos = if (buildsForHost(options.host, options.target) and
        host_modules.host_mode == options.optimize) dependencies.public_kosmos else b.createModule(
        .{
            .root_source_file = b.path("src/root.zig"),
            .target = options.host,
            .optimize = host_modules.host_mode,
            .imports = &.{.{
                .name = "horos_data",
                .module = host_modules.source_data,
            }},
        },
    );
    if (host_kosmos != dependencies.public_kosmos) {
        host_kosmos.addImport("packaged_runtime", runtime_modules.packaged_runtime);
        host_kosmos.addImport("horos", host_modules.horos);
        host_kosmos.addOptions("kosmos_selection", dependencies.selection);
        host_modules.bindCompiler(host_kosmos);
    }
    const publication: Publication = .{
        .host_kosmos = host_kosmos,
        .host_mode = host_modules.host_mode,
        .horos_data = host_modules.source_data,
        .horos = host_modules.horos,
        .packaged_runtime = runtime_modules.packaged_runtime,
        .selection = dependencies.selection,
        .compiler = dependencies.compiler.host,
        .ahead = dependencies.ahead_empty,
    };
    const publication_bench = b.addExecutable(.{
        .name = "publication-bench",
        .root_module = publication.sources(b, "bench_publication.zig"),
    });
    const run_publication_bench = b.addRunArtifact(publication_bench);
    run_publication_bench.addPassthruArgs();
    run_publication_bench.has_side_effects = true;
    b.step(
        "bench-publication",
        "Measure native preparation, publication, receipt custody and restore (JSONL)",
    )
        .dependOn(&b.addInstallFile(
        run_publication_bench.captureStdOut(.{}),
        "publication.jsonl",
    ).step);
    // Immutable historical comparison input. Only qualification and benchmark
    // roots depend on this fetch; production has no native guest evaluator.

    return publication;
}

const Baseline = struct {
    native_baseline: *std.Build.Module,
};

fn configureBaseline(b: *std.Build, options: Options, host_modules: HostModules) Baseline {
    const baseline_hash = "kosmos-8.0.0-vcJNB7_PDwCsxCmIN8VIVZsi9fW8qHX7Y5xesXeS6Kn5";
    const revision = "62279bce8e916e7fe613fe4575b3bc12e530596f";
    const baseline_fetch = b.addSystemCommand(&.{
        "sh",             "-ec",
        \\archive="p/$2.tar.gz"
        \\if ! test -f "$archive"; then
        \\    test "$("$1" fetch "$3")" = "$2"
        \\fi
        \\scratch=$(mktemp -d "$5/input.XXXXXXXX")
        \\trap 'rm -rf "$scratch"' EXIT
        \\env -i PATH="$PATH" tar -xzf "$archive" --strip-components=1 --no-same-owner -C "$scratch"
        \\source="$scratch"
        \\if test -f "$scratch/kosmos-$4/build.zig.zon"; then source="$scratch/kosmos-$4"; fi
        \\ZIG_GLOBAL_CACHE_DIR="$5" "$1" fetch "$source"
        ,
        "fetch-baseline",
    });
    baseline_fetch.setCwd(b.graph.path(.global_cache, ""));
    declareEnvironment(b, baseline_fetch, &fetch_environment);
    baseline_fetch.setEnvironmentVariable("ZIG_GLOBAL_CACHE_DIR", ".");
    baseline_fetch.addFileArg2(.zig_exe, .{ .make_absolute = true });
    baseline_fetch.addArgs(&.{
        baseline_hash, "https://github.com/tkersey/kosmos/archive/" ++ revision ++ ".tar.gz",
        revision,
    });
    const verified = baseline_fetch.addOutputDirectoryArg2("verified", .{ .make_absolute = true });
    baseline_fetch.expectStdOutEqual(baseline_hash ++ "\n");
    baseline_fetch.has_side_effects = true;
    const baseline_unpack = b.addSystemCommand(&.{ "tar", "-xzf" });
    declareEnvironment(b, baseline_unpack, &.{"PATH"});
    baseline_unpack.addFileArg2(verified.path(b, "p/" ++ baseline_hash ++ ".tar.gz"), .{});
    baseline_unpack.addArgs(&.{ "--strip-components=1", "--no-same-owner", "-C" });
    const baseline_source = baseline_unpack.addOutputDirectoryArg2("native-baseline", .{});
    const historical = authenticatedSource(b, null, options.package.horos_historical);
    const historical_data = b.createModule(.{
        .root_source_file = historical.path(b, "src/data/root.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
    });
    const native_baseline = b.createModule(.{ .root_source_file = baseline_source.path(
        b,
        "src/interpreter_v2/stable_session.zig",
    ), .target = host_modules.target, .optimize = host_modules.host_mode, .imports = &.{.{
        .name = "horos_data",
        .module = historical_data,
    }} });

    return .{ .native_baseline = native_baseline };
}

fn configureEconomy(
    b: *std.Build,
    options: Options,
    host_modules: HostModules,
    runtime_modules: RuntimeModules,
    baseline: Baseline,
) void {
    const economy_bench = b.addExecutable(
        .{
            .name = "semantic-economy",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("bench_semantics.zig"),
                    .target = options.host,
                    .optimize = host_modules.host_mode,
                    .imports = &.{ .{
                        .name = "native_baseline",
                        .module = baseline.native_baseline,
                    }, .{
                        .name = "horos_data",
                        .module = host_modules.source_data,
                    }, .{ .name = "horos", .module = host_modules.horos }, .{
                        .name = "packaged_runtime",
                        .module = runtime_modules.packaged_runtime,
                    } },
                },
            ),
        },
    );
    host_modules.bindCompiler(economy_bench.root_module);
    const run_economy_bench = b.addRunArtifact(economy_bench);
    if (std.mem.eql(u8, options.economy_workload orelse "", "recovery_scalar_chain_large")) {
        host_modules.bindRecovery(economy_bench.root_module);
    } else {
        economy_bench.root_module.addOptions("recovery_options", b.addOptions());
        if (options.economy_workload) |name| run_economy_bench.addArg(name);
    }
    run_economy_bench.addPassthruArgs();
    run_economy_bench.has_side_effects = true;
    b.step(
        "bench-semantics",
        "Measure matched native, bootstrap, generic and specialized realizations (JSONL)",
    )
        .dependOn(&run_economy_bench.step);
}

const Sessions = struct {
    stable_source: *std.Build.Step.Run,
};

fn configureSessions(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    host_modules: HostModules,
    publication: Publication,
) Sessions {
    const authoring_client = b.createModule(.{
        .root_source_file = dependencies.source.path(b, "examples/authoring_client.zig"),
        .target = options.host,
        .optimize = host_modules.host_mode,
        .imports = &.{.{ .name = "horos", .module = host_modules.horos }},
    });
    const borrow_returns = b.createModule(
        .{
            .root_source_file = dependencies.source.path(b, "test/v2/borrow_returns.zig"),
            .target = options.host,
            .optimize = host_modules.host_mode,
            .imports = &.{.{ .name = "horos", .module = host_modules.horos }},
        },
    );
    const sessions = publication.sources(b, "test_sessions.zig");
    sessions.addImport("borrow_return_fixtures", borrow_returns);
    sessions.addImport("authoring_client", authoring_client);
    const filters: []const []const u8 = if (options.session_group) |group| switch (group) {
        .behavior => &.{"stable_source_tests.test.behavior: "},
        .ownership => &.{"stable_source_tests.test.ownership: "},
        .regressions => &.{"source_regressions."},
    } else &.{};
    const stable_test = b.addTest(.{ .root_module = sessions, .filters = filters });
    const stable_source = b.addRunArtifact(stable_test);
    stable_source.has_side_effects = true;
    b.step(
        "check-sessions",
        "Check current public session behavior, ownership and failure atomicity",
    )
        .dependOn(&stable_source.step);
    b.step("build-session-check", "Build the retained session test executable")
        .dependOn(&b.addInstallArtifact(stable_test, .{
        .dest_dir = .{ .override = .{ .custom = "verification" } },
        .dest_sub_path = "sessions",
    }).step);

    return .{ .stable_source = stable_source };
}

const Driver = struct {
    native_checks: *std.Build.Step,
};

fn configureDriver(
    b: *std.Build,
    host_modules: HostModules,
    runtime_modules: RuntimeModules,
    baseline: Baseline,
) Driver {
    const native_checks = b.step(
        "check-native",
        "Check native storage, source semantics, sessions and restore without an interpreter",
    );
    const retained_files = b.addWriteFiles();
    _ = retained_files.addCopyFile(b.path("src/semantic-core.kar"), "semantic-core.kar");
    const retained_runtime = b.createModule(.{
        .root_source_file = retained_files.add("runtime.zig", host_modules.runtime_bindings),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
    });
    const driver_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test_semantic_driver.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
        .imports = &.{ .{ .name = "native_baseline", .module = baseline.native_baseline }, .{
            .name = "horos_data",
            .module = host_modules.source_data,
        }, .{ .name = "horos", .module = host_modules.horos }, .{
            .name = "packaged_runtime",
            .module = retained_runtime,
        } },
    }) });
    host_modules.bindCompiler(driver_tests.root_module);
    const run_driver_tests = b.addRunArtifact(driver_tests);
    driver_tests.root_module.addImport("diagnostic_fixture", host_modules.diagnostic_fixture);
    b.step("build-semantic-driver-executable", "Build the ordinary native driver test executable")
        .dependOn(&driver_tests.step);
    const installed_core_tests = b.addRunArtifact(driver_tests);
    installed_core_tests.setCwd(b.graph.path(.install_prefix, ""));
    installed_core_tests.has_side_effects = true;
    b.step("check-installed-semantic-driver", "Run the ordinary driver tests on the installed core")
        .dependOn(&installed_core_tests.step);
    const build_driver = b.step(
        "build-semantic-driver-check",
        "Build the native semantic driver test artifact and independently rebuilt core",
    );
    build_driver.dependOn(&driver_tests.step);
    runtime_modules.rebuilt_directory.addStepDependencies(build_driver);
    run_driver_tests.setCwd(runtime_modules.rebuilt_directory);
    run_driver_tests.has_side_effects = true;
    const check_driver = b.step(
        "check-semantic-driver",
        "Check packaged artifact admission and guest/outer bridge framing",
    );
    check_driver.dependOn(&run_driver_tests.step);
    configureRecoveryDriver(b, host_modules, baseline, runtime_modules, build_driver, check_driver);
    configureRootHeap(b, host_modules, retained_runtime, build_driver, check_driver);
    native_checks.dependOn(check_driver);
    configureDiagnosticExample(b, host_modules, retained_runtime);

    return .{ .native_checks = native_checks };
}

fn configureRootHeap(
    b: *std.Build,
    host: HostModules,
    retained_runtime: *std.Build.Module,
    build_driver: *std.Build.Step,
    check_driver: *std.Build.Step,
) void {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test_semantic_root_heap.zig"),
            .target = host.target,
            .optimize = host.host_mode,
            .imports = &.{
                .{ .name = "horos_data", .module = host.source_data },
                .{ .name = "horos", .module = host.horos },
                .{ .name = "packaged_runtime", .module = retained_runtime },
            },
        }),
        .filters = &.{"src.semantic_root_heap_tests."},
    });
    host.bindCompiler(tests.root_module);
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    build_driver.dependOn(&tests.step);
    check_driver.dependOn(&run.step);
    b.step(
        "check-semantic-root-heap",
        "Check that an authored packaged core collects a growing heap over a large quantum",
    ).dependOn(&run.step);
}

fn configureRecoveryDriver(
    b: *std.Build,
    host: HostModules,
    baseline: Baseline,
    runtime: RuntimeModules,
    build_driver: *std.Build.Step,
    check_driver: *std.Build.Step,
) void {
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test_semantic_recovery.zig"),
            .target = host.target,
            .optimize = host.host_mode,
            .imports = &.{
                .{ .name = "horos", .module = host.horos },
                .{ .name = "horos_data", .module = host.source_data },
                .{ .name = "native_baseline", .module = baseline.native_baseline },
                .{ .name = "packaged_runtime", .module = runtime.packaged_runtime },
            },
        }),
        .filters = &.{ "src.semantic_recovery_tests.", "src.semantic.recovery_" },
    });
    host.bindRecovery(tests.root_module);
    host.bindCompiler(tests.root_module);
    const ordinary = b.modules.get("kosmos").?;
    const public_module = b.createModule(.{
        .root_source_file = b.path("test/native_consumer/module_types.zig"),
        .target = ordinary.resolved_target,
        .optimize = ordinary.optimize,
        .imports = &.{
            .{ .name = "kosmos_recovery", .module = b.modules.get("kosmos_recovery").? },
        },
    });
    public_module.addAnonymousImport("ordinary", .{ .root_source_file = b.path(
        "src/semantic-core.kar",
    ) });
    public_module.addAnonymousImport("guest", .{ .root_source_file = b.path(
        "test/direct/release-9.3.0/loop.bpi3",
    ) });
    const native = buildsForHost(host.target, ordinary.resolved_target.?);
    const module_types = if (native)
        b.addTest(.{ .name = "kosmos-public-compiler", .root_module = public_module })
    else
        b.addObject(.{ .name = "kosmos-module-types", .root_module = public_module });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    const checked_build = b.step(
        "build-semantic-recovery-driver",
        "Build the checked recovery driver tests",
    );
    checked_build.dependOn(&tests.step);
    checked_build.dependOn(&module_types.step);
    const check = b.step("check-semantic-recovery-driver", "Run the checked recovery driver tests");
    check.dependOn(&run.step);
    if (native) {
        const consumer = b.addRunArtifact(module_types);
        consumer.has_side_effects = true;
        check.dependOn(&consumer.step);
    } else check.dependOn(&module_types.step);
    build_driver.dependOn(checked_build);
    check_driver.dependOn(check);
}

fn configureDiagnosticExample(
    b: *std.Build,
    host_modules: HostModules,
    retained_runtime: *std.Build.Module,
) void {
    const example = b.createModule(.{
        .root_source_file = b.path("src/diagnostic_replay_example.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
        .imports = &.{
            .{ .name = "horos", .module = host_modules.horos },
            .{ .name = "horos_data", .module = host_modules.source_data },
            .{ .name = "packaged_runtime", .module = retained_runtime },
            .{ .name = "diagnostic_fixture", .module = host_modules.diagnostic_fixture },
        },
    });
    host_modules.bindCompiler(example);
    const executable = b.addExecutable(.{
        .name = "diagnostic-replay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/diagnostic_replay.zig"),
            .target = host_modules.target,
            .optimize = host_modules.host_mode,
            .imports = &.{.{ .name = "diagnostic_example", .module = example }},
        }),
    });
    const run = b.addRunArtifact(executable);
    run.has_side_effects = true;
    b.step("diagnostic-replay", "Run offline request-checked diagnostics and publication retry")
        .dependOn(&run.step);
}

fn configureSemantics(
    b: *std.Build,
    storage_checks: StorageChecks,
    host_modules: HostModules,
    baseline: Baseline,
    sessions: Sessions,
    driver: Driver,
) void {
    const semantic_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test_semantic.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
        .imports = &.{ .{ .name = "native_baseline", .module = baseline.native_baseline }, .{
            .name = "horos_data",
            .module = host_modules.source_data,
        }, .{ .name = "horos", .module = host_modules.horos } },
    }) });
    const run_semantic_tests = b.addRunArtifact(semantic_tests);
    b.step("build-semantics-check", "Build the native semantic correspondence test artifact")
        .dependOn(&semantic_tests.step);
    run_semantic_tests.has_side_effects = true;
    b.step("check-semantics", "Check portable semantics against the immutable historical evaluator")
        .dependOn(&run_semantic_tests.step);
    driver.native_checks.dependOn(&run_semantic_tests.step);
    configureSpecialization(b, host_modules, baseline, driver);
    driver.native_checks.dependOn(&sessions.stable_source.step);
    driver.native_checks.dependOn(&storage_checks.run_native_tests.step);
}

fn configureOracle(
    b: *std.Build,
    host_modules: HostModules,
    publication: Publication,
    comparison: *std.Build.Step.Options,
) void {
    const tests = b.addTest(.{ .root_module = publication.sources(b, "test_oracle.zig") });
    host_modules.bindRecovery(tests.root_module);
    const run = b.addRunArtifact(tests);
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    b.step("check-oracle", "Check the core against the recorded oracle digests")
        .dependOn(&run.step);
    var candidate = publication;
    candidate.compiler = comparison;
    const recorder = b.addExecutable(.{
        .name = "oracle-record",
        .root_module = candidate.sources(b, "oracle_record.zig"),
    });
    host_modules.bindRecovery(recorder.root_module);
    const record = b.addRunArtifact(recorder);
    record.setCwd(b.path("."));
    record.has_side_effects = true;
    record.addArg("test/oracle/digests.txt");
    b.step("oracle-record", "Record the core oracle digests from the current sources")
        .dependOn(&record.step);
}

fn configureDirect(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    host_modules: HostModules,
    publication: Publication,
) *std.Build.Step {
    configureOracle(b, host_modules, publication, dependencies.compiler.comparison);
    const check = b.step("check-direct", "Check the direct realization against the semantic core");
    const roots = std.enums.EnumArray(DirectGroup, []const u8).init(.{
        .fixed = "test_direct.zig",
        .generated = "test_direct_generated.zig",
    });
    for (std.enums.values(DirectGroup)) |group| {
        if (options.direct_group) |selected| if (selected != group) continue;
        const tests = b.addTest(.{ .root_module = publication.sources(b, roots.get(group)) });
        host_modules.bindRecovery(tests.root_module);
        const run = b.addRunArtifact(tests);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        check.dependOn(&run.step);
    }
    if ((options.direct_group orelse .fixed) == .fixed)
        configureSealedControls(b, host_modules, publication, check);
    return check;
}

const SealedControl = struct { name: []const u8, root: []const u8, expected: []const u8 };
const sealed_controls = [_]SealedControl{
    .{
        .name = "receipt-identity",
        .root = "test/compile_fail/receipt_identity.zig",
        .expected = "Checkpoint.issuer -> receipt_identity.Identity (pointer)",
    },
    .{
        .name = "open-error",
        .root = "test/compile_fail/open_error.zig",
        .expected = "ordinary translation requires a finite error set",
    },
    .{
        .name = "unclassified-error",
        .root = "test/compile_fail/unclassified_error.zig",
        .expected = "unclassified internal error: UnclassifiedEngineError",
    },
};

fn configureSealedControls(
    b: *std.Build,
    host_modules: HostModules,
    publication: Publication,
    check: *std.Build.Step,
) void {
    const values = b.createModule(.{
        .root_source_file = b.path("src/boundary/values.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
    });
    const errors = b.createModule(.{
        .root_source_file = b.path("src/boundary/errors.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
    });
    for (sealed_controls) |control| {
        const object = b.addObject(.{
            .name = control.name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(control.root),
                .target = host_modules.target,
                .optimize = host_modules.host_mode,
                .imports = &.{
                    .{ .name = "kosmos", .module = publication.host_kosmos },
                    .{ .name = "values", .module = values },
                    .{ .name = "errors", .module = errors },
                },
            }),
        });
        object.expect_errors = .{ .contains = control.expected };
        check.dependOn(&object.step);
    }
}

fn configureCompiled(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    publication: Publication,
    runtime_modules: RuntimeModules,
    wasm_modules: WasmModules,
) void {
    configureCompiledBenchmark(b, options, dependencies, runtime_modules);
    configureAhead(b, options, dependencies, publication, runtime_modules);
    const tests = b.addTest(.{ .root_module = compiledTests(b, publication, .{}) });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    const sweeps = b.addTest(.{
        .root_module = compiledTests(b, publication, .{ .lineage_sweeps = true }),
        .filters = &lineage_sweeps,
    });
    const run_sweeps = b.addRunArtifact(sweeps);
    run_sweeps.has_side_effects = true;
    b.step(
        "check-lineage-sweeps",
        "Sweep private and shared lineage checks over scratch, work and step limits",
    ).dependOn(&run_sweeps.step);
    const exhaustive = b.addTest(.{
        .root_module = compiledTests(b, publication, .{ .exhaustive = true }),
        .filters = &.{"every record field and table extent in the W6 guest KCI"},
    });
    const run_exhaustive = b.addRunArtifact(exhaustive);
    run_exhaustive.has_side_effects = true;
    b.step(
        "check-compiled-exhaustive",
        "Mutate every record field and table extent of the W6 guest KCI",
    ).dependOn(&run_exhaustive.step);
    const check = b.step("check-compiled", "Check the compiled base executor against the base");
    const part = if (options.compiled_group) |group| compiledPart(b, group, tests) else &run.step;
    check.dependOn(part);
    const companions = (options.compiled_group orelse compiled_companions) == compiled_companions;
    const typings = b.addTest(.{ .root_module = publication.sources(b, "test_typings.zig") });
    typings.root_module.addAnonymousImport("horos_blob_fixtures", .{
        .root_source_file = dependencies.source.path(b, "test/v2/blob_fixtures.zig"),
        .imports = &.{.{ .name = "horos", .module = publication.horos }},
    });
    const run_typings = b.addRunArtifact(typings);
    run_typings.has_side_effects = true;
    const check_typings = b.step(
        "check-typings",
        "Run admitted one-instruction typings on base, compiled, direct and core lanes",
    );
    check_typings.dependOn(&run_typings.step);
    if (companions) check.dependOn(check_typings);
    if (companions) check.dependOn(
        meteredPublicationWasm(b, options, dependencies, wasm_modules, publication),
    );
    const triple = publication.sources(b, "test_compiled_lockstep.zig");
    const lockstep = b.addTest(.{ .root_module = triple });
    const run_lockstep = b.addRunArtifact(lockstep);
    run_lockstep.has_side_effects = true;
    b.step(
        "check-compiled-lockstep",
        "Check core, compiled and direct in three-way lockstep on the packaged core",
    ).dependOn(&run_lockstep.step);
    const natives = configureNatives(b, options, dependencies, publication, runtime_modules);
    if (companions) check.dependOn(natives);
}

fn configureNatives(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    publication: Publication,
    runtime_modules: RuntimeModules,
) *std.Build.Step {
    const module = b.createModule(.{
        .root_source_file = b.path("natives_generate.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "ahead_registry", .module = dependencies.ahead_empty },
            .{ .name = "horos_data", .module = dependencies.data },
            .{ .name = "horos", .module = b.modules.get("horos").? },
            .{ .name = "packaged_runtime", .module = b.createModule(.{
                .root_source_file = runtime_modules.runtime_source,
                .target = options.target,
                .optimize = options.optimize,
            }) },
        },
    });
    const generator = b.addExecutable(.{ .name = "natives-manifest", .root_module = module });
    generator.root_module.addOptions("compiler_options", dependencies.compiler.qualification);
    generator.root_module.addOptions("kosmos_selection", dependencies.selection);
    const write = b.addRunArtifact(generator);
    write.has_side_effects = true;
    write.setCwd(b.path("."));
    write.addArg("src/compiled/natives_manifest.zig");
    b.step("natives-manifest", "Regenerate the qualified natives manifest")
        .dependOn(&write.step);
    const tests = b.addTest(.{ .root_module = publication.sources(b, "test_natives.zig") });
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    const check = b.step("check-natives", "Check natives qualification, manifest and binding");
    check.dependOn(&run.step);
    return check;
}

const CompiledPart = struct { groups: []const CompiledGroup, prefix: []const u8 };

/// Each test of the compiled executor binary belongs to the entry with the longest prefix
/// of its name; an entry naming several groups deals its tests to them in turn. The
/// executors group is the mixed-executor sweep, which CI runs outside the runtime budget.
const compiled_parts = [_]CompiledPart{
    .{ .groups = &.{.first}, .prefix = "" },
    .{ .groups = &.{.executors}, .prefix = "src.compiled.executor_tests." },
    .{
        .groups = &.{ .first, .second, .third, .fourth },
        .prefix = "src.compiled.lineage_tests.",
    },
    .{ .groups = &.{.second}, .prefix = "src.compiled.w6_tests." },
    .{ .groups = &.{.second}, .prefix = "src.compiled.fuzz_tests." },
    .{ .groups = &.{.second}, .prefix = "src.compiled.session_tests." },
    .{ .groups = &.{.second}, .prefix = "src.compiled.lineage_lifetime_tests." },
    .{ .groups = &.{.third}, .prefix = "src.compiled.replay_outcome_tests." },
    .{ .groups = &.{.third}, .prefix = "src.compiled.certification_tests." },
    .{ .groups = &.{.third}, .prefix = "src.compiled.verify_tests." },
    .{ .groups = &.{.third}, .prefix = "src.compiled.capacity_tests." },
    .{ .groups = &.{.third}, .prefix = "src.compiled.guest_tests." },
    .{ .groups = &.{.fourth}, .prefix = "src.compiled.checks_tests." },
    .{ .groups = &.{.fourth}, .prefix = "src.compiled.plan_tests." },
    .{ .groups = &.{.fourth}, .prefix = "src.compiled.shared_plan_tests." },
};

/// The group that also runs check-compiled's typings, metered wasm and natives checks.
const compiled_companions: CompiledGroup = .first;

fn compiledPart(
    b: *std.Build,
    group: CompiledGroup,
    tests: *std.Build.Step.Compile,
) *std.Build.Step {
    const part = b.addSystemCommand(&.{"node"});
    part.addFileArg2(b.path("test/current/compiled_part.mjs"), .{});
    part.addFileArg2(tests.getEmittedBin(), .{ .make_absolute = true });
    part.addArg(@tagName(group));
    for (compiled_parts) |entry| {
        var groups: std.ArrayList(u8) = .empty;
        for (entry.groups, 0..) |dealt, index| {
            if (index != 0) groups.append(b.allocator, '+') catch @panic("OOM");
            groups.appendSlice(b.allocator, @tagName(dealt)) catch @panic("OOM");
        }
        part.addArg(b.fmt("{s}={s}", .{ groups.items, entry.prefix }));
    }
    // Inherited output keeps the tests' own stderr when one fails.
    part.has_side_effects = true;
    return &part.step;
}

const lineage_sweeps = [_][]const u8{
    "shared checks agree with fresh private checks at scratch limits",
    "private and shared checks agree at every lineage work unit boundary",
    "a cold shared check fails at the same caller allocation as a private check",
    "shared ancestry with an evicted root export agrees with private ancestry at scratch limits",
    "a lineage of 257 identity steps passes a ceiling of 257 steps",
};

const Coverage = struct {
    lineage_sweeps: bool = false,
    exhaustive: bool = false,
};

fn compiledTests(b: *std.Build, publication: Publication, coverage: Coverage) *std.Build.Module {
    const module = publication.sources(b, "test_compiled.zig");
    const sweeps = b.addOptions();
    sweeps.addOption(bool, "enabled", coverage.lineage_sweeps);
    module.addOptions("lineage_sweeps", sweeps);
    const mutation = b.addOptions();
    mutation.addOption(bool, "exhaustive", coverage.exhaustive);
    module.addOptions("compiled_coverage", mutation);
    return module;
}

fn meteredPublicationWasm(
    b: *std.Build,
    options: Options,
    deps: Dependencies,
    wasm: WasmModules,
    native: Publication,
) *std.Build.Step {
    const module = b.createModule(.{
        .root_source_file = b.path("test_compiled.zig"),
        .target = wasm.wasm_target,
        .optimize = options.kernel_mode,
    });
    module.addImport("horos_data", wasm.wasm_data);
    module.addImport("horos", horosModule(
        b,
        deps.source,
        wasm.wasm_target,
        options.kernel_mode,
        wasm.wasm_data,
    ));
    module.addImport("packaged_runtime", wasm.packaged_runtime);
    module.addOptions("compiler_options", deps.compiler.kernel);
    module.addImport("ahead_registry", deps.ahead_empty);
    module.addOptions("kosmos_selection", deps.selection);
    module.export_symbol_names = &.{ "metered_publication", "handoff_buffer", "receive_handoff" };
    const exe = b.addExecutable(.{ .name = "metered-publication", .root_module = module });
    exe.entry = .disabled;
    exe.use_llvm = true;
    exe.use_lld = true;
    exe.export_memory = true;
    exe.stack_size = options.profile.stackBytes;
    exe.max_memory = options.maximum_memory;
    const producer = b.addRunArtifact(b.addExecutable(.{
        .name = "metered-outer-producer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/current/metered_handoff.zig"),
            .target = options.host,
            .optimize = native.host_mode,
            .imports = &.{.{ .name = "probe", .module = native.sources(b, "test_compiled.zig") }},
        }),
    }));
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg2(b.path("test/current/metered_publication.mjs"), .{});
    run.addFileArg2(exe.getEmittedBin(), .{});
    run.addFileArg2(producer.captureStdOut(.{}), .{});
    run.has_side_effects = true;
    return &run.step;
}

fn configureCompiledBenchmark(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    runtime_modules: RuntimeModules,
) void {
    const horos = b.modules.get("horos").?;
    const exe = b.addExecutable(.{ .name = "compiled-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("bench_compiled.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = !options.target.result.cpu.arch.isWasm(),
        .imports = &.{
            .{ .name = "horos_data", .module = dependencies.data },
            .{ .name = "horos", .module = horos },
            .{ .name = "packaged_runtime", .module = b.createModule(.{
                .root_source_file = runtime_modules.runtime_source,
                .target = options.target,
                .optimize = options.optimize,
            }) },
        },
    }) });
    exe.root_module.addOptions("compiler_options", dependencies.compiler.ordinary);
    exe.root_module.addImport("ahead_registry", dependencies.ahead_empty);
    exe.root_module.addOptions("kosmos_selection", dependencies.selection);
    const install = b.addInstallArtifact(exe, .{});
    b.step("compiled-bench", "Install the compiled W6 replay and benchmark executable")
        .dependOn(&install.step);
    const fuzzer = b.addExecutable(.{ .name = "compiled-fuzz", .root_module = b.createModule(.{
        .root_source_file = b.path("fuzz_compiled.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .imports = &.{
            .{ .name = "horos_data", .module = dependencies.data },
            .{ .name = "horos", .module = horos },
        },
    }) });
    fuzzer.root_module.addOptions("compiler_options", if (options.compiled_fuzz_strict)
        dependencies.compiler.strict
    else
        dependencies.compiler.ordinary);
    fuzzer.root_module.addImport("ahead_registry", dependencies.ahead_empty);
    const install_fuzzer = b.addInstallArtifact(fuzzer, .{});
    b.step("compiled-fuzz", "Install the compiled differential fuzzer (seed range)")
        .dependOn(&install_fuzzer.step);
}

fn configureSpecialization(
    b: *std.Build,
    host_modules: HostModules,
    baseline: Baseline,
    driver: Driver,
) void {
    const specialization_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test_semantic_specialization.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
        .imports = &.{ .{ .name = "native_baseline", .module = baseline.native_baseline }, .{
            .name = "horos_data",
            .module = host_modules.source_data,
        }, .{ .name = "horos", .module = host_modules.horos } },
    }) });
    const run_specialization_tests = b.addRunArtifact(specialization_tests);
    run_specialization_tests.has_side_effects = true;
    const ordinary = b.step("check-ordinary-specialization", "Check ordinary specialization");
    ordinary.dependOn(&run_specialization_tests.step);
    const recovery_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test_semantic_recovery_specialization.zig"),
            .target = host_modules.target,
            .optimize = host_modules.host_mode,
            .imports = &.{
                .{ .name = "horos_data", .module = host_modules.source_data },
                .{ .name = "horos", .module = host_modules.horos },
            },
        }),
        .filters = &.{ "src.semantic_recovery_", "src.semantic.recovery_" },
    });
    host_modules.bindRecovery(recovery_tests.root_module);
    host_modules.bindCompiler(recovery_tests.root_module);
    const run_recovery = b.addRunArtifact(recovery_tests);
    run_recovery.has_side_effects = true;
    const recovery = b.step("check-recovery-specialization", "Check recovery identity and export");
    recovery.dependOn(&run_recovery.step);
    const all = b.step(
        "check-semantic-specialization",
        "Check specialized transitions, scalar storage and retained reconstruction",
    );
    all.dependOn(ordinary);
    all.dependOn(recovery);
    driver.native_checks.dependOn(all);
}

fn configurePublicTests(
    b: *std.Build,
    host_modules: HostModules,
    publication: Publication,
    driver: Driver,
) void {
    const public_test = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test/v2/native_publication.zig"),
        .target = host_modules.target,
        .optimize = host_modules.host_mode,
        .imports = &.{ .{ .name = "kosmos", .module = publication.host_kosmos }, .{
            .name = "horos",
            .module = host_modules.horos,
        } },
    }) });
    const public_checks = b.addRunArtifact(public_test);
    public_checks.has_side_effects = true;
    const resident_test = b.addTest(.{ .root_module = publication.sources(b, "test_v2.zig") });
    const resident_checks = b.addRunArtifact(resident_test);
    resident_checks.has_side_effects = true;
    const check = b.step(
        "check-publication",
        "Check native public checkpoint recovery and receipt custody",
    );
    check.dependOn(&public_checks.step);
    check.dependOn(&resident_checks.step);
    driver.native_checks.dependOn(check);
}

fn configureRegistry(
    b: *std.Build,
    host: std.Build.ResolvedTarget,
    dependencies: Dependencies,
    publication: Publication,
    driver: Driver,
) void {
    const registry = b.step(
        "check-registry",
        "Check the host registry and the Host in every native mode",
    );
    for (std.enums.values(std.lang.Optimize)) |mode| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("src/boundary/registry.zig"),
            .target = host,
            .optimize = mode,
        }) });
        const run = b.addRunArtifact(tests);
        run.has_side_effects = true;
        registry.dependOn(&run.step);
        const data = b.createModule(.{
            .root_source_file = dependencies.source.path(b, "src/data/root.zig"),
            .target = host,
            .optimize = mode,
        });
        const horos = horosModule(b, dependencies.source, host, mode, data);
        const kosmos = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = host,
            .optimize = mode,
            .imports = &.{
                .{ .name = "horos_data", .module = data },
                .{ .name = "horos", .module = horos },
                .{ .name = "packaged_runtime", .module = publication.packaged_runtime },
            },
        });
        kosmos.addOptions("kosmos_selection", publication.selection);
        kosmos.addOptions("compiler_options", publication.compiler);
        kosmos.addImport("ahead_registry", publication.ahead);
        const host_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("test/v2/native_publication.zig"),
            .target = host,
            .optimize = mode,
            .imports = &.{
                .{ .name = "kosmos", .module = kosmos },
                .{ .name = "horos", .module = horos },
            },
        }) });
        const host_run = b.addRunArtifact(host_tests);
        host_run.has_side_effects = true;
        registry.dependOn(&host_run.step);
        const example_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("examples/host.zig"),
            .target = host,
            .optimize = mode,
            .imports = &.{
                .{ .name = "kosmos", .module = kosmos },
                .{ .name = "horos", .module = horos },
            },
        }) });
        const example_run = b.addRunArtifact(example_tests);
        example_run.has_side_effects = true;
        registry.dependOn(&example_run.step);
    }
    driver.native_checks.dependOn(registry);
}

const WasmModules = struct {
    wasm_target: std.Build.ResolvedTarget,
    wasm_data: *std.Build.Module,
    packaged_runtime: *std.Build.Module,
    current_module: *std.Build.Module,
};

fn configureWasmModules(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    runtime_modules: RuntimeModules,
    realization: ?[]const u8,
) WasmModules {
    const wasm_target = kernelTarget(b, options.profile);
    const wasm_data = b.createModule(.{
        .root_source_file = dependencies.source.path(b, "src/data/root.zig"),
        .target = wasm_target,
        .optimize = options.kernel_mode,
    });
    const wasm_runtime = b.createModule(.{
        .root_source_file = runtime_modules.kernel_source,
        .target = wasm_target,
        .optimize = options.kernel_mode,
    });
    const current_options = b.addOptions();
    current_options.addOption(usize, "input_capacity", options.input_capacity);
    current_options.addOption(usize, "working_capacity", options.working_capacity);
    current_options.addOption(usize, "output_capacity", options.output_capacity);
    if (realization) |name| current_options.addOption([]const u8, "realization", name);
    const current_module = b.createModule(.{
        .root_source_file = b.path("src/kernel.zig"),
        .target = wasm_target,
        .optimize = options.kernel_mode,
        .strip = true,
        .imports = &.{
            .{ .name = "horos_data", .module = wasm_data },
            .{ .name = "packaged_runtime", .module = wasm_runtime },
        },
    });
    current_module.export_symbol_names = &kernel_abi.export_names;
    const linked = realization orelse @tagName(default_realization);
    current_module.addOptions("compiler_options", if (std.mem.eql(u8, linked, "core"))
        dependencies.compiler.kernel_core
    else if (std.mem.eql(u8, linked, "direct"))
        dependencies.compiler.kernel_direct
    else
        dependencies.compiler.kernel);
    current_module.addImport("ahead_registry", dependencies.ahead_empty);
    current_module.addOptions("kernel_options", current_options);
    current_module.addOptions("kosmos_selection", dependencies.selection);

    return .{
        .wasm_target = wasm_target,
        .wasm_data = wasm_data,
        .packaged_runtime = wasm_runtime,
        .current_module = current_module,
    };
}

const Kernel = struct {
    bin: std.Build.LazyPath,
};

fn configureKernel(b: *std.Build, options: Options, wasm_modules: WasmModules) Kernel {
    const archive = b.addLibrary(.{
        .name = "kosmos-kernel",
        .root_module = wasm_modules.current_module,
        .use_llvm = options.profile.wasmBackend == .llvm,
        .use_lld = options.profile.wasmLinker == .lld,
    });
    archive.bundle_compiler_rt = true;

    const link = b.addRunFile(.zig_exe);
    link.addArgs(&.{
        "wasm-ld",
        "--error-limit=0",
        "--no-entry",
        "--export-memory",
        "--stack-first",
        "--build-id=none",
        "--gc-sections",
        "--strip-all",
        "--compress-relocations",
    });
    link.addArgs(&.{ "-z", b.fmt("stack-size={d}", .{options.profile.stackBytes}) });
    link.addArg(b.fmt("--max-memory={d}", .{options.maximum_memory}));
    for (wasm_modules.current_module.export_symbol_names) |name| {
        link.addArg(b.fmt("--export={s}", .{name}));
    }
    link.addArg("--whole-archive");
    link.addFileArg2(archive.getEmittedBin(), .{});
    link.addArg("-o");
    return .{ .bin = link.addOutputFileArg2("kosmos-kernel.wasm", .{}) };
}

fn configurePlanProbe(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    runtime: RuntimeModules,
) Kernel {
    const modules = configureWasmModules(
        b,
        options,
        dependencies,
        runtime,
        options.kernel_realization,
    );
    modules.current_module.root_source_file = b.path("src/kernel_plan_probe.zig");
    modules.current_module.export_symbol_names = &(kernel_abi.export_names ++ .{
        "probe_buffer", "probe_refusal", "probe_alter", "probe_altered",
    });
    const probe = b.addTest(.{
        .name = "kernel-plan-probe",
        .root_module = modules.current_module,
        .filters = &.{"the plan probe runs no tests"},
        .test_runner = .{ .path = b.path("src/kernel_plan_runner.zig"), .mode = .simple },
        .use_llvm = options.profile.wasmBackend == .llvm,
        .use_lld = options.profile.wasmLinker == .lld,
    });
    probe.entry = .disabled;
    probe.export_memory = true;
    probe.stack_size = options.profile.stackBytes;
    probe.max_memory = options.maximum_memory;
    return .{ .bin = probe.getEmittedBin() };
}

fn configureIdentityChecks(
    b: *std.Build,
    host: std.Build.ResolvedTarget,
    deps: Dependencies,
    modules: WasmModules,
    kernel: Kernel,
) *std.Build.Step {
    const check = b.step("check-compiler-identity", "Compare native and wasm compiler identities");
    inline for (.{ false, true }) |wasm| {
        const module = b.createModule(.{
            .root_source_file = b.path("src/compiler_identity_check.zig"),
            .target = if (wasm) modules.wasm_target else host,
            .optimize = .safe,
        });
        const compiler = if (wasm) deps.compiler.kernel else deps.compiler.host;
        module.addOptions("compiler_options", compiler);
        module.addImport("ahead_registry", deps.ahead_empty);
        module.addImport("horos_data", if (wasm) modules.wasm_data else deps.host_data);
        module.addAnonymousImport("width_fixture", .{
            .root_source_file = b.path("test/direct/release-9.3.0/loop.bpi3"),
        });
        const exe = b.addExecutable(.{ .name = "compiler-identity-check", .root_module = module });
        const run = if (wasm) run: {
            exe.entry = .disabled;
            module.export_symbol_names = &.{ "check_identity", "check_width" };
            exe.use_llvm = true;
            exe.use_lld = true;
            const node = b.addSystemCommand(&.{"node"});
            node.addFileArg2(b.path("test/current/compiler_identity.mjs"), .{});
            node.addFileArg2(exe.getEmittedBin(), .{});
            node.addFileArg2(kernel.bin, .{});
            for (deps.compiler.source_paths) |path| node.addFileArg2(b.path(path), .{});
            break :run node;
        } else b.addRunArtifact(exe);
        run.has_side_effects = true;
        check.dependOn(&run.step);
    }
    return check;
}

const RuntimeProfile = struct {
    build_profile: std.Build.LazyPath,
};

fn configureRuntimeProfile(
    b: *std.Build,
    options: Options,
    wasm_modules: WasmModules,
) RuntimeProfile {
    var features: std.ArrayList([]const u8) = .empty;
    for (wasm_modules.wasm_target.result.cpu.arch.allFeaturesList(), 0..) |feature, index| {
        if (wasm_modules.wasm_target.result.cpu.features.isEnabled(@intCast(index)))
            features.append(b.allocator, feature.name) catch @panic("out of memory");
    }
    if (features.items.len != options.profile.features.len) @panic(
        "resolved kernel features differ from the qualified profile",
    );
    for (features.items, options.profile.features) |actual, expected| {
        if (!std.mem.eql(u8, actual, expected)) @panic(
            "resolved kernel features differ from the qualified profile",
        );
    }
    const build_profile = b.addWriteFiles().add(
        "kernel-profile.json",
        std.json.Stringify.valueAlloc(
            b.allocator,
            .{
                .target = options.profile.target,
                .mode = options.kernel_mode,
                .backend = options.profile.wasmBackend,
                .linker = options.profile.wasmLinker,
                .cpu = wasm_modules.wasm_target.result.cpu.model.name,
                .features = features.items,
                .stackBytes = options.profile.stackBytes,
                .maximumMemoryBytes = options.maximum_memory,
            },
            .{},
        ) catch @panic("out of memory"),
    );

    return .{ .build_profile = build_profile };
}

const Packages = struct {
    runtime_package: *std.Build.Step,
};

fn configurePackages(
    b: *std.Build,
    kernel: Kernel,
    runtime_profile: RuntimeProfile,
    artifact: std.Build.LazyPath,
) Packages {
    const family = b.addSystemCommand(&.{"node"});
    family.addFileArg2(b.path("src/node/emit-packaged-family.mjs"), .{});
    family.addFileInput(b.path("src/embedding/wire.mjs"));
    family.addFileInput(b.path("src/embedding/errors.mjs"));
    family.addFileArg2(kernel.bin, .{});
    family.addFileArg2(artifact, .{});
    const packaged_family = family.captureStdOut(.{});
    const installed_profile = b.addInstallFileWithDir(
        runtime_profile.build_profile,
        .prefix,
        "kernel-profile.json",
    );
    b.step("build-kernel", "Build the generic ABI 7 kernel")
        .dependOn(&b.addInstallFileWithDir(
        kernel.bin,
        .prefix,
        "kosmos-kernel.wasm",
    ).step);
    const runtime_package = b.step(
        "build-runtime",
        "Build the standalone current JavaScript/kernel package",
    );
    runtime_package.dependOn(&installed_profile.step);
    // One explicit npm file list owns the optional package's shipped surface.
    // Repeated builds may retain old outputs, but those never enter a new package.
    const npm_package = std.json.parseFromSliceLeaky(
        struct { files: []const []const u8 },
        b.allocator,
        readSource(b, "package.json") catch |err| std.debug.panic("package.json: {t}", .{err}),
        .{ .ignore_unknown_fields = true },
    ) catch @panic("invalid package file list");
    for (npm_package.files) |path| {
        const file = if (std.mem.eql(u8, path, "kosmos-kernel.wasm"))
            kernel.bin
        else if (std.mem.eql(u8, path, "src/node/packaged-family.json"))
            packaged_family
        else
            b.path(path);
        runtime_package.dependOn(&b.addInstallFileWithDir(
            file,
            .prefix,
            b.fmt("runtime/{s}", .{path}),
        ).step);
    }

    return .{ .runtime_package = runtime_package };
}

fn rewriteTool(b: *std.Build, publication: Publication) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "rewrite-tool",
        .root_module = publication.sources(b, "src/rewrite_tool.zig"),
    });
}

fn rewriteChildren(b: *std.Build, tool: *std.Build.Step.Compile) std.Build.LazyPath {
    const derive = b.addRunArtifact(tool);
    derive.addArg("children");
    return derive.addOutputDirectoryArg("rewrites");
}

const Fixtures = struct {
    fixture: *std.Build.Step.Compile,
    current_fixtures: *std.Build.Step.InstallArtifact,
    rewrites: std.Build.LazyPath,
    eviction: std.Build.LazyPath,
    rewrite_tool: std.Build.LazyPath,
    typing_cases: std.Build.LazyPath,
};

fn configureFixtures(
    b: *std.Build,
    options: Options,
    host_modules: HostModules,
    publication: Publication,
) Fixtures {
    const fixture_options = b.addOptions();
    fixture_options.addOption(bool, "prepared_only", options.fixture_profile == .prepared_only);
    const fixture = b.addExecutable(.{
        .name = "current-fixtures",
        .root_module = publication.sources(b, "current_fixtures.zig"),
    });
    if (options.kernel_realization) |name|
        fixture_options.addOption([]const u8, "realization", name);
    fixture.root_module.addOptions("fixture_options", fixture_options);
    fixture.root_module.addImport("diagnostic_fixture", host_modules.diagnostic_fixture);
    const current_fixtures = b.addInstallArtifact(fixture, .{ .dest_dir = .{
        .override = .{ .custom = "current/bin" },
    } });
    const native_input_emitter = b.addExecutable(
        .{
            .name = "kosmos-consumer-input",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("test/native_consumer/emit.zig"),
                    .target = options.host,
                    .optimize = host_modules.host_mode,
                    .imports = &.{.{ .name = "horos", .module = host_modules.horos }},
                },
            ),
        },
    );
    const native_input = b.addRunArtifact(native_input_emitter);
    b.step(
        "emit-native-input",
        "Emit the shared native public-consumer input",
    ).dependOn(&b.addInstallFileWithDir(
        native_input.captureStdOut(.{}),
        .prefix,
        "native-consumer.bpi3",
    ).step);

    const tool = rewriteTool(b, publication);
    b.step("build-rewrite-tool", "Install the native rewrite fixture and replay tool")
        .dependOn(&b.addInstallArtifact(tool, .{}).step);
    const rewrites = rewriteChildren(b, tool);
    const evict = b.addRunArtifact(tool);
    evict.addArg("eviction");
    const eviction = evict.addOutputDirectoryArg("eviction");
    evict.addFileArg2(rewrites.path(b, "c1.kar"), .{ .make_absolute = true });
    return .{
        .fixture = fixture,
        .current_fixtures = current_fixtures,
        .rewrites = rewrites,
        .eviction = eviction,
        .rewrite_tool = tool.getEmittedBin(),
        .typing_cases = configureTypingCases(b, publication),
    };
}

const ForeignChecks = struct {
    current_package_check: *std.Build.Step.Run,
    current_check: *std.Build.Step.Run,
};

fn configureKernelSignatures(
    b: *std.Build,
    publication: Publication,
) *std.Build.Step {
    const generator = b.addExecutable(.{
        .name = "kernel-signatures",
        .root_module = publication.sources(b, "src/kernel_signatures.zig"),
    });
    const generated = b.addRunArtifact(generator).captureStdOut(.{});
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(generated, "src/embedding/abi.mjs");
    b.step(
        "generate-kernel-abi",
        "Regenerate the JavaScript kernel export table from the Host signatures",
    ).dependOn(&update.step);
    const current = b.addCheckFile(generated, .{
        .expected_exact = @embedFile("src/embedding/abi.mjs"),
    });
    return &current.step;
}

fn configureHostApi(
    b: *std.Build,
    host_modules: HostModules,
    publication: Publication,
    driver: Driver,
) void {
    const generator = b.addExecutable(.{
        .name = "host-api",
        .root_module = publication.sources(b, "src/host_api.zig"),
    });
    host_modules.bindRecovery(generator.root_module);
    const generated = b.addRunArtifact(generator).captureStdOut(.{});
    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(generated, "docs/host-api.md");
    b.step("generate-host-api", "Regenerate the host API reference from the public declarations")
        .dependOn(&update.step);
    const current = b.addCheckFile(generated, .{
        .expected_exact = @embedFile("docs/host-api.md"),
    });
    const check = b.step("check-host-api", "Check that the host API reference is current");
    check.dependOn(&current.step);
    driver.native_checks.dependOn(check);
}

fn configureTypingCases(b: *std.Build, publication: Publication) std.Build.LazyPath {
    const emitter = b.addExecutable(.{
        .name = "typing-cases",
        .root_module = publication.sources(b, "emit_typing_cases.zig"),
    });
    return b.addRunArtifact(emitter).captureStdOut(.{});
}

fn typingCaseCheck(
    b: *std.Build,
    kernel: std.Build.LazyPath,
    native: std.Build.LazyPath,
    cases: std.Build.LazyPath,
) *std.Build.Step {
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg2(b.path("test/current/typing_cases.mjs"), .{});
    run.addFileArg2(kernel, .{});
    run.addFileArg2(native, .{ .make_absolute = true });
    run.addFileArg2(cases, .{ .make_absolute = true });
    run.has_side_effects = true;
    run.expectStdOutMatch("crafted blob typings agree in wasm, native and the oracle");
    return &run.step;
}

fn configureForeignChecks(
    b: *std.Build,
    kernel: Kernel,
    plan: Kernel,
    packages: Packages,
    fixtures: Fixtures,
    publication: Publication,
) ForeignChecks {
    const signatures = configureKernelSignatures(b, publication);
    const current_package_check = b.addSystemCommand(&.{"node"});
    current_package_check.addFileArg2(b.path("test/current/package.mjs"), .{});
    current_package_check.addDirectoryArg2(
        b.graph.path(.install_prefix, "runtime"),
        .{ .make_absolute = true },
    );
    current_package_check.addFileArg2(fixtures.fixture.getEmittedBin(), .{ .make_absolute = true });
    current_package_check.addDirectoryArg2(fixtures.rewrites, .{ .make_absolute = true });
    current_package_check.step.dependOn(packages.runtime_package);
    current_package_check.step.dependOn(&fixtures.current_fixtures.step);
    current_package_check.has_side_effects = true;
    b.step("check-package", "Run the current API and CLI from an extracted package")
        .dependOn(&current_package_check.step);
    const current_check = b.addSystemCommand(&.{"node"});
    current_check.addFileArg2(b.path("test/current/kernel.mjs"), .{});
    current_check.addFileArg2(kernel.bin, .{});
    current_check.addFileArg2(fixtures.fixture.getEmittedBin(), .{ .make_absolute = true });
    current_check.addDirectoryArg2(fixtures.rewrites, .{ .make_absolute = true });
    current_check.addFileArg2(fixtures.rewrite_tool, .{ .make_absolute = true });
    current_check.step.dependOn(&fixtures.current_fixtures.step);
    current_check.has_side_effects = true;
    current_check.expectStdOutMatch("ABI 7 native/Node canonical agreement");
    current_check.step.dependOn(signatures);
    const plan_probe = b.addSystemCommand(&.{"node"});
    plan_probe.addFileArg2(b.path("test/current/plan_probe.mjs"), .{});
    plan_probe.addFileArg2(plan.bin, .{});
    plan_probe.addFileArg2(fixtures.fixture.getEmittedBin(), .{ .make_absolute = true });
    plan_probe.addDirectoryArg2(fixtures.rewrites, .{ .make_absolute = true });
    plan_probe.has_side_effects = true;
    plan_probe.expectStdOutMatch("five altered roles refused in wasm");
    const ancestry = b.addSystemCommand(&.{"node"});
    ancestry.addFileArg2(b.path("test/current/ancestry_model.mjs"), .{});
    ancestry.has_side_effects = true;
    ancestry.expectStdOutMatch("{\"ancestry\":\"agrees\"");
    const check_kernel = b.step("check-kernel", "Check ABI 7 and current native/Node transfer");
    check_kernel.dependOn(&current_check.step);
    check_kernel.dependOn(&plan_probe.step);
    check_kernel.dependOn(&ancestry.step);
    const native = fixtures.fixture.getEmittedBin();
    check_kernel.dependOn(typingCaseCheck(b, kernel.bin, native, fixtures.typing_cases));

    return .{ .current_package_check = current_package_check, .current_check = current_check };
}

const SourceChecks = struct {
    source_agreement: *std.Build.Step.Run,
    source_examples: *std.Build.Step.Run,
    typing_cases: std.Build.LazyPath,
};

fn configureSourceChecks(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    kernel: Kernel,
    fixtures: Fixtures,
) SourceChecks {
    const source_examples = b.addRunFile(.zig_exe);
    source_examples.addArg("build");
    source_examples.addDirectoryArg2(.zig_lib, .{ .prefix = "--zig-lib=", .make_absolute = true });
    source_examples.addArgs(&.{ "emit-examples", "--build-file" });
    source_examples.addFileArg2(dependencies.source.path(b, "build.zig"), .{});
    source_examples.addArgs(&.{ b.fmt("-Doptimize={s}", .{options.profile.hostMode}), "--prefix" });
    source_examples.addDirectoryArg2(
        b.graph.path(.install_prefix, "source"),
        .{ .make_absolute = true },
    );
    source_examples.addArg("--cache-dir");
    source_examples.addDirectoryArg2(
        std.Build.LazyPath.cache_root.path(b, "source-examples"),
        .{ .make_absolute = true },
    );
    const source_agreement = b.addSystemCommand(&.{"node"});
    source_agreement.addFileArg2(b.path("test/current/source_agreement.mjs"), .{});
    source_agreement.addFileArg2(kernel.bin, .{});
    source_agreement.addFileArg2(fixtures.fixture.getEmittedBin(), .{ .make_absolute = true });
    source_agreement.addDirectoryArg2(
        b.graph.path(.install_prefix, "source"),
        .{ .make_absolute = true },
    );
    source_agreement.addFileArg2(
        dependencies.source.path(b, "test/v2/source_oracle.mjs"),
        .{ .make_absolute = true },
    );
    if (options.source_group) |group|
        source_agreement.addArg(@tagName(group));
    source_agreement.step.dependOn(&source_examples.step);
    source_agreement.step.dependOn(&fixtures.current_fixtures.step);
    source_agreement.has_side_effects = true;
    b.step(
        "check-source",
        "Compare current native/WASM execution with independent source semantics",
    )
        .dependOn(&source_agreement.step);

    return .{
        .source_agreement = source_agreement,
        .source_examples = source_examples,
        .typing_cases = fixtures.typing_cases,
    };
}

const LockstepInputs = struct {
    options: Options,
    dependencies: Dependencies,
    host_modules: HostModules,
    runtime_modules: RuntimeModules,
    publication: Publication,
    source_checks: SourceChecks,
    direct_checks: *std.Build.Step,
};

fn configureLockstep(b: *std.Build, inputs: LockstepInputs) void {
    var dependencies = inputs.dependencies;
    dependencies.compiler.kernel = dependencies.compiler.kernel_comparison;
    const wasm_modules = configureWasmModules(
        b,
        inputs.options,
        dependencies,
        inputs.runtime_modules,
        "lockstep",
    );
    const kernel = configureKernel(b, inputs.options, wasm_modules);
    const fixture_options = b.addOptions();
    fixture_options.addOption(bool, "prepared_only", false);
    fixture_options.addOption([]const u8, "realization", "lockstep");
    var publication = inputs.publication;
    publication.compiler = dependencies.compiler.comparison;
    const fixture = b.addExecutable(.{
        .name = "lockstep-fixtures",
        .root_module = publication.sources(b, "current_fixtures.zig"),
    });
    fixture.root_module.addImport("diagnostic_fixture", inputs.host_modules.diagnostic_fixture);
    fixture.root_module.addOptions("fixture_options", fixture_options);
    const source = b.addSystemCommand(&.{"node"});
    source.addFileArg2(b.path("test/current/source_agreement.mjs"), .{});
    source.addFileArg2(kernel.bin, .{});
    source.addFileArg2(fixture.getEmittedBin(), .{ .make_absolute = true });
    source.addDirectoryArg2(b.graph.path(.install_prefix, "source"), .{ .make_absolute = true });
    source.addFileArg2(
        inputs.dependencies.source.path(b, "test/v2/source_oracle.mjs"),
        .{ .make_absolute = true },
    );
    if (inputs.options.source_group) |group| source.addArg(@tagName(group));
    source.step.dependOn(&inputs.source_checks.source_examples.step);
    source.has_side_effects = true;
    const agreement = b.addSystemCommand(&.{"node"});
    agreement.addFileArg2(b.path("test/current/kernel.mjs"), .{});
    agreement.addFileArg2(kernel.bin, .{});
    agreement.addFileArg2(fixture.getEmittedBin(), .{ .make_absolute = true });
    agreement.has_side_effects = true;
    agreement.expectStdOutMatch("ABI 7 native/Node canonical agreement");
    const portable = b.step(
        "check-lockstep-portable",
        "Run source and native/WASM agreement with every realization in lockstep",
    );
    portable.dependOn(&source.step);
    portable.dependOn(&agreement.step);
    if ((inputs.options.source_group orelse .first) == .first) portable.dependOn(
        typingCaseCheck(b, kernel.bin, fixture.getEmittedBin(), inputs.source_checks.typing_cases),
    );
    portable.dependOn(configureOneShotCheck(b, inputs));
    const all = b.step("check-lockstep", "Check the direct realization in lockstep everywhere");
    all.dependOn(portable);
    all.dependOn(inputs.direct_checks);
    configureDirectBenchmark(b, inputs);
}

fn configureOneShotCheck(b: *std.Build, inputs: LockstepInputs) *std.Build.Step {
    var dependencies = inputs.dependencies;
    dependencies.compiler.kernel = dependencies.compiler.kernel_comparison;
    const modules = configureWasmModules(
        b,
        inputs.options,
        dependencies,
        inputs.runtime_modules,
        "lockstep",
    );
    modules.current_module.root_source_file = b.path("src/kernel_qualification.zig");
    modules.current_module.export_symbol_names = &(kernel_abi.export_names ++ .{
        "probe_select", "probe_comparisons", "probe_realization",
    });
    const kernel = configureKernel(b, inputs.options, modules);
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg2(b.path("test/current/one_shot.mjs"), .{});
    run.addFileArg2(kernel.bin, .{});
    run.addFileArg2(b.path("test/direct/release-9.3.0/loop.bpi3"), .{});
    run.has_side_effects = true;
    const check = b.step("check-one-shot", "Exercise packaged selection and lockstep divergence");
    check.dependOn(&run.step);
    return check;
}

fn configureDirectBenchmark(b: *std.Build, inputs: LockstepInputs) void {
    const emitter_module = b.createModule(.{
        .root_source_file = b.path("bench_direct_inputs.zig"),
        .target = inputs.host_modules.target,
        .optimize = inputs.host_modules.host_mode,
        .imports = &.{
            .{ .name = "horos_data", .module = inputs.host_modules.source_data },
            .{ .name = "horos", .module = inputs.host_modules.horos },
        },
    });
    const emitter = b.addExecutable(.{
        .name = "direct-bench-inputs",
        .root_module = emitter_module,
    });
    const emit = b.addRunArtifact(emitter);
    const directory = emit.addOutputDirectoryArg("economy");
    const bench = b.addSystemCommand(&.{"node"});
    bench.addFileArg2(b.path("test/current/direct_bench.mjs"), .{});
    inline for (.{ "core", "direct" }) |realization| {
        const modules = configureWasmModules(
            b,
            inputs.options,
            inputs.dependencies,
            inputs.runtime_modules,
            realization,
        );
        const kernel = configureKernel(b, inputs.options, modules);
        bench.addFileArg2(kernel.bin, .{});
    }
    bench.addDirectoryArg2(directory, .{});
    bench.addPassthruArgs();
    bench.has_side_effects = true;
    b.step("bench-direct-wasm", "Measure economy workloads on core and direct WASM kernels (JSONL)")
        .dependOn(&bench.step);
}

const PortableChecks = struct {
    capacity: *std.Build.Step.Run,
    current_browser: *std.Build.Step.Run,
    current_codecs: *std.Build.Step.Run,
};

fn configurePortableChecks(b: *std.Build, kernel: Kernel, fixtures: Fixtures) PortableChecks {
    const capacity = b.addSystemCommand(&.{"node"});
    capacity.addFileArg2(b.path("test/current/capacity.mjs"), .{});
    capacity.addFileArg2(kernel.bin, .{});
    capacity.addFileArg2(fixtures.fixture.getEmittedBin(), .{ .make_absolute = true });
    capacity.addDirectoryArg2(fixtures.rewrites, .{ .make_absolute = true });
    capacity.addDirectoryArg2(fixtures.eviction, .{ .make_absolute = true });
    capacity.step.dependOn(&fixtures.current_fixtures.step);
    capacity.has_side_effects = true;
    b.step(
        "check-capacity",
        "Check all current arena limits, physical memory and unchanged retries",
    )
        .dependOn(&capacity.step);
    const current_browser = b.addSystemCommand(&.{"node"});
    current_browser.addFileArg2(b.path("test/current/browser.mjs"), .{});
    current_browser.addFileArg2(kernel.bin, .{});
    current_browser.addFileArg2(fixtures.fixture.getEmittedBin(), .{ .make_absolute = true });
    current_browser.addDirectoryArg2(fixtures.rewrites, .{ .make_absolute = true });
    current_browser.addFileArg2(fixtures.typing_cases, .{ .make_absolute = true });
    current_browser.step.dependOn(&fixtures.current_fixtures.step);
    current_browser.has_side_effects = true;
    current_browser.expectStdOutMatch("real browser Worker/native/fresh Worker transfer");
    b.step(
        "check-browser",
        "Check real browser Worker/native transfer on Chromium and Firefox",
    ).dependOn(&current_browser.step);
    const current_codecs = b.addSystemCommand(&.{ "node", "--test" });
    current_codecs.addFileArg2(b.path("test/current/codec.test.mjs"), .{});
    current_codecs.addFileArg2(b.path("test/current/byte_contracts.test.mjs"), .{});
    current_codecs.addFileArg2(b.path("test/current/wasm.test.mjs"), .{});
    current_codecs.addFileArg2(b.path("test/current/file_input.test.mjs"), .{});
    current_codecs.addFileArg2(b.path("test/current/runtime_bundle.test.mjs"), .{});
    current_codecs.has_side_effects = true;
    b.step(
        "check-codecs",
        "Check current browser-neutral byte ownership and value contracts",
    ).dependOn(&current_codecs.step);

    return .{
        .capacity = capacity,
        .current_browser = current_browser,
        .current_codecs = current_codecs,
    };
}

const Activation = struct {
    activation_wasm_run: *std.Build.Step.Run,
};

fn configureActivation(b: *std.Build, wasm_modules: WasmModules) Activation {
    const activation_wasm_store = b.createModule(.{
        .root_source_file = b.path("src/interpreter_v2/activation_slots.zig"),
        .target = wasm_modules.wasm_target,
        .optimize = .safe,
        .imports = &.{.{ .name = "horos_data", .module = wasm_modules.wasm_data }},
    });
    const activation_wasm = b.addExecutable(
        .{
            .name = "activation-storage-test",
            .root_module = b.createModule(
                .{
                    .root_source_file = b.path("test/v2/activation_storage_wasm.zig"),
                    .target = wasm_modules.wasm_target,
                    .optimize = .safe,
                    .imports = &.{.{ .name = "activation_slots", .module = activation_wasm_store }},
                },
            ),
        },
    );
    activation_wasm.entry = .disabled;
    activation_wasm.rdynamic = true;
    activation_wasm.export_memory = true;
    activation_wasm.stack_size = 65536;
    activation_wasm.max_memory = 4 << 20;
    const activation_wasm_run = b.addSystemCommand(&.{"node"});
    activation_wasm_run.has_side_effects = true;
    activation_wasm_run.addFileArg2(b.path("test/v2/activation_storage_wasm.mjs"), .{});
    activation_wasm_run.addFileArg2(activation_wasm.getEmittedBin(), .{});
    b.step("check-activation-storage-wasm", "Check storage on import-free unshared wasm32")
        .dependOn(&activation_wasm_run.step);

    return .{ .activation_wasm_run = activation_wasm_run };
}

fn configureQualification(
    b: *std.Build,
    host: std.Build.ResolvedTarget,
    dependencies: Dependencies,
    driver: Driver,
    foreign_checks: ForeignChecks,
    source_checks: SourceChecks,
    portable_checks: PortableChecks,
    activation: Activation,
) void {
    const check = b.step("check", "Check current native, host, portable and package contracts");
    const zig17 = b.step(
        "check-zig17",
        "Check pointer-borrow diagnostics and qualified storage ownership",
    );
    const borrow_probe = b.addExecutable(.{
        .name = "kosmos-borrow-diagnostics",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/interpreter_v2/borrow_diagnostics.zig"),
            .target = host,
            // Keep the named assertion frame in intentional-panic diagnostics.
            .optimize = .debug,
            .imports = &.{.{ .name = "horos_data", .module = dependencies.host_data }},
        }),
    });
    const borrow_check = b.addRunArtifact(borrow_probe);
    b.step("build-zig17-check", "Build the pointer-borrow diagnostic artifact")
        .dependOn(&borrow_probe.step);
    borrow_check.has_side_effects = true;
    borrow_check.addArg("check");
    borrow_check.addArtifactArg2(borrow_probe, .{ .make_absolute = true });
    zig17.dependOn(&borrow_check.step);
    check.dependOn(zig17);
    check.dependOn(driver.native_checks);
    check.dependOn(&activation.activation_wasm_run.step);
    check.dependOn(&foreign_checks.current_check.step);
    check.dependOn(&source_checks.source_agreement.step);
    check.dependOn(&portable_checks.capacity.step);
    check.dependOn(&portable_checks.current_browser.step);
    check.dependOn(&portable_checks.current_codecs.step);
    check.dependOn(&foreign_checks.current_package_check.step);
}

const recovery_roots = [_][]const u8{"src/semantic/recovery_compiler.zig"};
const recovery_directory = "src/semantic";
const runtime_aggregator = "src/runtime_sources.zig";
const core_closure_list = "src/semantic/source_identity.zig";
const closure_imports_max = 4096;
const closure_source_bytes_max = 1 << 22;

const Ast = std.zig.Ast;
const Names = std.StringHashMapUnmanaged([]const u8);

const Walk = struct {
    arena: std.mem.Allocator,
    members: Names,
    queue: std.ArrayList([]const u8) = .empty,

    fn append(self: *Walk, path: []const u8) !void {
        try self.queue.append(self.arena, path);
    }

    fn appendMember(self: *Walk, name: []const u8) !void {
        try self.append(self.members.get(name) orelse return error.UnknownAggregatorMember);
    }

    fn appendEveryMember(self: *Walk) !void {
        var paths = self.members.valueIterator();
        while (paths.next()) |path| try self.append(path.*);
    }
};

fn runtimeBindings(b: *std.Build, options: Options, sources: []const []const u8) ![]const u8 {
    const provenance = @import("src/semantic/recovery_identity.zig");
    const inputs = try b.allocator.alloc(provenance.Source, sources.len);
    for (sources, inputs) |name, *input| {
        const path = try resolveImport(b.allocator, recovery_directory, name);
        input.* = .{ .path = name, .bytes = try readSource(b, path) };
    }
    const core = @import("src/semantic/source_identity.zig").digest();
    const ordinary = @import("src/semantic_packaged.zig").horos_package;
    const checked = options.package.horos_recovery.hash;
    const recovery = provenance.digest(core, ordinary, checked, inputs);
    return b.fmt(
        \\pub const bytes = @embedFile("semantic-core.kar");
        \\pub const ordinary_source: [32]u8 = "{f}".*;
        \\pub const recovery_source: [32]u8 = "{f}".*;
        \\pub const ordinary_package = "{f}";
        \\pub const recovery_package = "{f}";
        \\
    , .{
        std.zig.fmtString(&core),    std.zig.fmtString(&recovery),
        std.zig.fmtString(ordinary), std.zig.fmtString(checked),
    });
}

fn recoverySources(b: *std.Build) []const []const u8 {
    return recoveryClosure(b) catch |err|
        std.debug.panic("recovery source closure: {t}", .{err});
}

fn recoveryClosure(b: *std.Build) ![]const []const u8 {
    const arena = b.allocator;
    const covered = try closureLiterals(b, core_closure_list);
    var walk: Walk = .{
        .arena = arena,
        .members = try aggregatorMembers(b, runtime_aggregator),
    };
    try walk.queue.appendSlice(arena, &recovery_roots);
    var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
    var result: std.ArrayList([]const u8) = .empty;
    for (0..closure_imports_max) |position| {
        if (position == walk.queue.items.len) {
            std.mem.sortUnstable([]const u8, result.items, {}, earlierPath);
            return result.items;
        }
        const path = walk.queue.items[position];
        if ((try seen.getOrPut(arena, path)).found_existing) continue;
        if (!std.mem.eql(u8, path, runtime_aggregator))
            try appendImports(&walk, path, try readSource(b, path));
        if (covered.contains(path)) continue;
        try result.append(arena, try relativeTo(arena, recovery_directory, path));
    }
    return error.SourceLimit;
}

fn readSource(b: *std.Build, path: []const u8) ![:0]const u8 {
    b.dependOnFileContents(b.path(path));
    const limit: std.Io.Limit = .limited(closure_source_bytes_max);
    const source = try b.root.join(b.allocator, path);
    const handle = source.root_dir.handle;
    return handle.readFileAllocOptions(b.graph.io, source.sub_path, b.allocator, limit, .of(u8), 0);
}

fn importLiteral(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    var buffer: [2]Ast.Node.Index = undefined;
    const arguments = tree.builtinCallParams(&buffer, node) orelse return null;
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return null;
    if (arguments.len != 1 or tree.nodeTag(arguments[0]) != .string_literal) return null;
    return tree.tokenSlice(tree.nodeMainToken(arguments[0]));
}

fn importedPath(tree: *const Ast, node: Ast.Node.Index) ?[]const u8 {
    const literal = importLiteral(tree, node) orelse return null;
    const name = literal[1 .. literal.len - 1];
    return if (std.mem.endsWith(u8, name, ".zig")) name else null;
}

fn reverseHostImport(b: *std.Build) !?[]const u8 {
    const arena = b.allocator;
    var paths: std.StringArrayHashMapUnmanaged(void) = .empty;
    for ([_][]const u8{
        "src/boundary/host.zig",             "src/boundary/functions.zig",
        "src/semantic/runtime_compiler.zig", "src/semantic/recovery_compiler.zig",
    }) |root| try paths.put(arena, root, {});
    for (0..closure_imports_max) |position| {
        if (position == paths.count()) return null;
        const path = paths.keys()[position];
        const tree = try parsedSource(b, path);
        const parent = std.fs.path.dirnamePosix(path) orelse ".";
        for (0..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
            const literal = importLiteral(&tree, node) orelse continue;
            const name = try std.zig.string_literal.parseAlloc(arena, literal);
            if (std.mem.endsWith(u8, name, ".zig")) {
                const next = try resolveImport(arena, parent, name);
                if (!std.mem.eql(u8, next, "src/root.zig") and
                    !std.mem.eql(u8, next, "src/boundary/surface.zig"))
                {
                    try paths.put(arena, next, {});
                    continue;
                }
            } else if (!std.mem.eql(u8, name, "root") and !std.mem.eql(u8, name, "kosmos") and
                !std.mem.eql(u8, name, "kosmos_recovery")) continue;
            return try std.fmt.allocPrint(arena, "{s} imports {s}", .{ path, name });
        }
    }
    return error.SourceLimit;
}

fn parsedSource(b: *std.Build, path: []const u8) !Ast {
    const tree = try Ast.parse(b.allocator, try readSource(b, path), .{});
    if (tree.errors.len != 0) return error.UnparsedSource;
    return tree;
}

fn closureLiterals(b: *std.Build, path: []const u8) !Names {
    const arena = b.allocator;
    const tree = try parsedSource(b, path);
    const parent = std.fs.path.dirnamePosix(path) orelse ".";
    var result: Names = .empty;
    for (0..tree.tokens.len) |token| {
        if (tree.tokenTag(@intCast(token)) != .string_literal) continue;
        const literal = tree.tokenSlice(@intCast(token));
        const name = literal[1 .. literal.len - 1];
        if (!std.mem.endsWith(u8, name, ".zig")) continue;
        const resolved = try resolveImport(arena, parent, name);
        try result.put(arena, resolved, resolved);
    }
    return result;
}

fn aggregatorMembers(b: *std.Build, path: []const u8) !Names {
    const arena = b.allocator;
    const tree = try parsedSource(b, path);
    const parent = std.fs.path.dirnamePosix(path) orelse ".";
    var result: Names = .empty;
    for (0..tree.nodes.len) |index| {
        const declaration = tree.fullVarDecl(@fromBackingInt(@intCast(index))) orelse continue;
        const initial = declaration.ast.init_node.unwrap() orelse continue;
        const name = importedPath(&tree, initial) orelse continue;
        const member = tree.tokenSlice(declaration.ast.mut_token + 1);
        try result.put(arena, member, try resolveImport(arena, parent, name));
    }
    return result;
}

fn appendImports(walk: *Walk, path: []const u8, text: [:0]const u8) !void {
    const tree = try Ast.parse(walk.arena, text, .{});
    if (tree.errors.len != 0) return error.UnparsedSource;
    const parent = std.fs.path.dirnamePosix(path) orelse ".";
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const name = importedPath(&tree, node) orelse continue;
        const resolved = try resolveImport(walk.arena, parent, name);
        try walk.append(resolved);
        if (std.mem.eql(u8, resolved, runtime_aggregator)) try appendMembers(walk, &tree, node);
    }
}

fn appendMembers(walk: *Walk, tree: *const Ast, import: Ast.Node.Index) !void {
    var alias: ?[]const u8 = null;
    for (0..tree.nodes.len) |index| {
        const declaration = tree.fullVarDecl(@fromBackingInt(@intCast(index))) orelse continue;
        if (declaration.ast.init_node.unwrap() != import) continue;
        alias = tree.tokenSlice(declaration.ast.mut_token + 1);
    }
    var uses: usize = 0;
    var accesses: usize = 0;
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        switch (tree.nodeTag(node)) {
            .identifier => {
                if (aliased(tree, node, alias)) uses += 1;
            },
            .field_access => {
                const access = tree.nodeData(node).node_and_token;
                if (access[0] != import and !aliased(tree, access[0], alias)) continue;
                accesses += 1;
                try walk.appendMember(tree.tokenSlice(access[1]));
            },
            else => {},
        }
    }
    const opaque_use = if (alias == null) accesses == 0 else uses != accesses;
    if (opaque_use) try walk.appendEveryMember();
}

fn aliased(tree: *const Ast, node: Ast.Node.Index, alias: ?[]const u8) bool {
    const name = alias orelse return false;
    if (tree.nodeTag(node) != .identifier) return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

const compiler_roots = [_][]const u8{ "src/compiled/code.zig", "src/compiled/session.zig" };
const compiler_directory = "src/compiled";
const compiler_embedder = "src/compiled/identity.zig";
const runtime_importer = "src/semantic/session.zig";
const closure_modules = [_][]const u8{
    "std",
    "builtin",
    "horos",
    "horos_data",
    "compiler_options",
    "ahead_registry",
};

const CompilerOptions = struct {
    ordinary: *std.Build.Step.Options,
    strict: *std.Build.Step.Options,
    comparison: *std.Build.Step.Options,
    kernel_comparison: *std.Build.Step.Options,
    kernel_core: *std.Build.Step.Options,
    kernel_direct: *std.Build.Step.Options,
    host: *std.Build.Step.Options,
    kernel: *std.Build.Step.Options,
    qualification: *std.Build.Step.Options,
    source_paths: []const []const u8,
};

fn kernelTarget(b: *std.Build, profile: Profile) std.Build.ResolvedTarget {
    return b.resolveTargetQuery(std.Target.Query.parse(.{
        .arch_os_abi = profile.target,
        .cpu_features = profile.cpu,
    }) catch @panic("invalid kernel target"));
}

const CompilerHash = std.crypto.hash.sha2.Sha256;

fn hashFrame(hash: *CompilerHash, bytes: []const u8) void {
    var length: [8]u8 = undefined;
    std.mem.writeInt(u64, &length, bytes.len, .little);
    hash.update(&length);
    hash.update(bytes);
}

fn compilerPrefix(closure: Closure, horos: []const u8) !CompilerHash {
    const b = closure.b;
    var hash = CompilerHash.init(.{});
    hashFrame(&hash, "kosmos.base-compiler/2");
    hashFrame(&hash, &@import("src/semantic/source_identity.zig").digest());
    hashFrame(&hash, horos);
    for (closure.sources.items) |path| {
        hashFrame(&hash, path);
        const source = try resolveImport(b.allocator, compiler_directory, path);
        hashFrame(&hash, try readSource(b, source));
    }
    hashFrame(&hash, "T");
    return hash;
}

fn compilerOptions(b: *std.Build, options: Options) CompilerOptions {
    var closure: Closure = .{ .b = b };
    closure.derive() catch |err| std.debug.panic("compiler source closure: {t}", .{err});
    const horos = options.package.dependencies.horos.hash;
    const prefix = compilerPrefix(closure, horos) catch |err|
        std.debug.panic("compiler source identity: {t}", .{err});
    var result: CompilerOptions = undefined;
    result.source_paths = closure.embeddedPaths() catch |err|
        std.debug.panic("compiler identity inputs: {t}", .{err});
    inline for (.{
        .{ &result.ordinary, options.target, false, "lockstep" },
        .{ &result.strict, options.target, true, "lockstep" },
        .{ &result.comparison, options.host, false, "lockstep" },
        .{ &result.kernel_comparison, kernelTarget(b, options.profile), false, "lockstep" },
        .{ &result.kernel_core, kernelTarget(b, options.profile), false, "core" },
        .{ &result.kernel_direct, kernelTarget(b, options.profile), false, "direct" },
        .{ &result.host, options.host, false, "lockstep" },
        .{ &result.kernel, kernelTarget(b, options.profile), false, "lockstep" },
        .{ &result.qualification, options.target, false, "lockstep" },
    }) |selected| {
        const target = selected[1].result;
        const name = b.fmt("{t}-{t}-{t}", .{ target.cpu.arch, target.os.tag, target.abi });
        const qualification = selected[0] == &result.qualification;
        var hash = prefix;
        hashFrame(&hash, name);
        if (qualification) hashFrame(&hash, "qualification");
        const item = b.addOptions();
        item.addOption([32]u8, "digest", hash.finalResult());
        item.addOption([]const u8, "target", name);
        item.addOption([]const []const u8, "sources", closure.sources.items);
        item.addOption([]const []const u8, "compiled_path", closure.compiled_path.items);
        item.addOption([]const u8, "horos_package", horos);
        item.addOption(bool, "strict_decisions", selected[2]);
        const compare = selected[0] == &result.comparison or
            selected[0] == &result.kernel_comparison;
        item.addOption(bool, "compare_candidate", compare);
        item.addOption([]const u8, "linked", selected[3]);
        item.addOption(bool, "qualification", qualification);
        selected[0].* = item;
    }
    return result;
}

const Source = struct {
    imports: []const []const u8,
    embeds: []const []const u8,
    unfollowed: ?[]const u8,
};

const Closure = struct {
    b: *std.Build,
    parsed: std.StringHashMapUnmanaged(Source) = .empty,
    sources: std.ArrayList([]const u8) = .empty,
    compiled_path: std.ArrayList([]const u8) = .empty,

    fn embeddedPaths(self: *Closure) ![]const []const u8 {
        const arena = self.b.allocator;
        var paths: std.ArrayList([]const u8) = .empty;
        try paths.appendSlice(arena, (try self.of(core_closure_list)).embeds);
        for (self.sources.items) |path|
            try paths.append(arena, try resolveImport(arena, compiler_directory, path));
        return paths.items;
    }

    fn derive(self: *Closure) !void {
        const arena = self.b.allocator;
        const covered = (try self.of(core_closure_list)).embeds;
        for (try self.walk(&compiler_roots)) |path| {
            try self.compiled_path.append(arena, path);
            for (covered) |item| {
                if (std.mem.eql(u8, item, path)) break;
            } else try self.sources.append(arena, try relativeTo(arena, compiler_directory, path));
        }
        const prefix = compiler_directory ++ "/";
        for (try self.walk(&.{ runtime_aggregator, "src/root.zig", "src/kernel.zig" })) |path| {
            if (std.mem.startsWith(u8, path, prefix)) continue;
            for ((try self.of(path)).imports) |imported| {
                if (!std.mem.startsWith(u8, imported, prefix)) continue;
                try self.compiled_path.append(arena, path);
                break;
            }
        }
        for (self.compiled_path.items) |*path| {
            if ((try self.of(path.*)).unfollowed) |form|
                std.process.fatal("{s}: the compiled path does not follow {s}", .{ path.*, form });
            path.* = try relativeTo(arena, compiler_directory, path.*);
        }
        std.mem.sortUnstable([]const u8, self.compiled_path.items, {}, earlierPath);
    }

    fn walk(self: *Closure, roots: []const []const u8) ![]const []const u8 {
        const arena = self.b.allocator;
        var queue: std.ArrayList([]const u8) = .empty;
        try queue.appendSlice(arena, roots);
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (0..closure_imports_max) |position| {
            if (position == queue.items.len) {
                const result = try arena.dupe([]const u8, seen.keys());
                std.mem.sortUnstable([]const u8, result, {}, earlierPath);
                return result;
            }
            const path = queue.items[position];
            if ((try seen.getOrPut(arena, path)).found_existing) continue;
            try queue.appendSlice(arena, (try self.of(path)).imports);
        }
        return error.SourceLimit;
    }

    fn of(self: *Closure, path: []const u8) !Source {
        const entry = try self.parsed.getOrPut(self.b.allocator, path);
        if (!entry.found_existing) entry.value_ptr.* = try compilerSource(self.b, path);
        return entry.value_ptr.*;
    }
};

fn compilerSource(b: *std.Build, path: []const u8) !Source {
    const arena = b.allocator;
    const tree = try parsedSource(b, path);
    const parent = std.fs.path.dirnamePosix(path) orelse ".";
    var imports: std.ArrayList([]const u8) = .empty;
    var embeds: std.ArrayList([]const u8) = .empty;
    var unfollowed: ?[]const u8 = null;
    for (0..tree.nodes.len) |index| {
        var buffer: [2]Ast.Node.Index = undefined;
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index));
        const arguments = tree.builtinCallParams(&buffer, node) orelse continue;
        const call = tree.tokenSlice(tree.nodeMainToken(node));
        const embed = std.mem.eql(u8, call, "@embedFile");
        if (!embed and !std.mem.eql(u8, call, "@import")) continue;
        if (arguments.len != 1 or tree.nodeTag(arguments[0]) != .string_literal) {
            if (!embed or !std.mem.eql(u8, path, compiler_embedder)) unfollowed = call;
            continue;
        }
        const quoted = tree.tokenSlice(tree.nodeMainToken(arguments[0]));
        const name = quoted[1 .. quoted.len - 1];
        if (embed) {
            if (!std.mem.eql(u8, path, core_closure_list)) unfollowed = quoted;
            try embeds.append(arena, try resolveImport(arena, parent, name));
        } else if (std.mem.endsWith(u8, name, ".zig")) {
            try imports.append(arena, try resolveImport(arena, parent, name));
        } else if (std.mem.eql(u8, name, "packaged_runtime")) {
            if (!std.mem.eql(u8, path, runtime_importer)) unfollowed = quoted;
        } else for (closure_modules) |module| {
            if (std.mem.eql(u8, module, name)) break;
        } else unfollowed = quoted;
    }
    return .{ .imports = imports.items, .embeds = embeds.items, .unfollowed = unfollowed };
}

fn resolveImport(arena: std.mem.Allocator, parent: []const u8, name: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var components = std.mem.tokenizeScalar(u8, parent, '/');
    while (components.next()) |part| try parts.append(arena, part);
    var relative = std.mem.tokenizeScalar(u8, name, '/');
    while (relative.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (!std.mem.eql(u8, part, "..")) {
            try parts.append(arena, part);
        } else if (parts.pop() == null) return error.SourceOutsideRoot;
    }
    return std.mem.join(arena, "/", parts.items);
}

fn relativeTo(
    arena: std.mem.Allocator,
    comptime base: []const u8,
    path: []const u8,
) ![]const u8 {
    const prefix = base ++ "/";
    if (std.mem.startsWith(u8, path, prefix)) return path[prefix.len..];
    if (!std.mem.startsWith(u8, path, "src/")) return error.SourceOutsideRoot;
    return std.mem.concat(arena, u8, &.{ "../", path["src/".len..] });
}

fn earlierPath(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

const AheadRoot = struct { path: std.Build.LazyPath, name: []const u8 };

fn aheadRegistry(
    b: *std.Build,
    generator: ?*std.Build.Step.Compile,
    roots: []const AheadRoot,
    trap: bool,
) *std.Build.Module {
    var text: std.ArrayList(u8) = .empty;
    text.print(b.allocator, "pub const trap = {};\npub const trace = {};\n", .{ trap, trap }) catch
        @panic("OOM");
    text.print(b.allocator, "pub fn load(comptime Entry: type) [{d}]Entry {{\n", .{roots.len}) catch
        @panic("OOM");
    text.appendSlice(b.allocator, "    return .{") catch @panic("OOM");
    for (0..roots.len) |index|
        text.print(b.allocator, " @import(\"ahead_{d}\"),", .{index}) catch @panic("OOM");
    text.appendSlice(b.allocator, " };\n}\n") catch @panic("OOM");
    const files = b.addWriteFiles();
    const module = b.createModule(.{
        .root_source_file = files.add("ahead_registry.zig", text.items),
    });
    for (roots, 0..) |root, index| {
        const run = b.addRunArtifact(generator.?);
        run.addFileArg(root.path);
        run.addArg(root.name);
        const tables = run.addOutputFileArg(b.fmt("ahead_{d}.zon", .{index}));
        module.addAnonymousImport(b.fmt("ahead_{d}", .{index}), .{ .root_source_file = tables });
    }
    return module;
}

fn aheadRoots(b: *std.Build, directory: []const u8) []const AheadRoot {
    if (!std.Io.Dir.path.isAbsolute(directory)) @panic("ahead directory must be absolute");
    const io = b.graph.io;
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch |err|
        std.debug.panic("ahead directory: {t}", .{err});
    defer dir.close(io);
    var roots: std.ArrayList(AheadRoot) = .empty;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.debug.panic("ahead directory: {t}", .{err})) |entry| {
        const name = aheadName(entry.name) orelse
            std.debug.panic("ahead directory entry is not <sha256>.kar: {s}", .{entry.name});
        const path = b.pathJoin(&.{ directory, entry.name });
        roots.append(b.allocator, .{
            .path = .{ .cwd_relative = path },
            .name = b.dupe(name),
        }) catch @panic("OOM");
    }
    std.mem.sortUnstable(AheadRoot, roots.items, {}, earlierRoot);
    return roots.items;
}

fn earlierRoot(_: void, left: AheadRoot, right: AheadRoot) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

fn aheadName(file: []const u8) ?[]const u8 {
    const suffix = ".kar";
    if (file.len != 64 + suffix.len or !std.mem.endsWith(u8, file, suffix)) return null;
    const name = file[0..64];
    for (name) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return name;
}

fn configureAhead(
    b: *std.Build,
    options: Options,
    dependencies: Dependencies,
    publication: Publication,
    runtime_modules: RuntimeModules,
) void {
    const generator = b.addExecutable(.{
        .name = "ahead-generate",
        .root_module = publication.sources(b, "ahead_generate.zig"),
    });
    const directory = b.option(
        []const u8,
        "ahead",
        "Absolute directory of <sha256>.kar roots compiled ahead of time into the product",
    );
    const roots: ?[]const AheadRoot = if (directory) |path| aheadRoots(b, path) else null;
    dependencies.public_kosmos.addImport("ahead_registry", if (roots) |listed|
        aheadRegistry(b, generator, listed, false)
    else
        dependencies.ahead_empty);
    const packaged: []const AheadRoot = &.{.{
        .path = runtime_modules.runtime_source.dirname().path(b, "semantic-core.kar"),
        .name = "-",
    }};
    const benched = std.mem.concat(b.allocator, AheadRoot, &.{ packaged, roots orelse &.{} }) catch
        @panic("OOM");
    const bench = b.addExecutable(.{ .name = "ahead-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("bench_ahead.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = !options.target.result.cpu.arch.isWasm(),
        .imports = &.{
            .{ .name = "horos_data", .module = dependencies.data },
            .{ .name = "horos", .module = b.modules.get("horos").? },
            .{ .name = "packaged_runtime", .module = b.createModule(.{
                .root_source_file = runtime_modules.runtime_source,
                .target = options.target,
                .optimize = options.optimize,
            }) },
            .{ .name = "ahead_registry", .module = aheadRegistry(b, generator, benched, false) },
        },
    }) });
    bench.root_module.addOptions("compiler_options", dependencies.compiler.ordinary);
    bench.root_module.addOptions("kosmos_selection", dependencies.selection);
    b.step("ahead-bench", "Install the ahead-of-time benchmark for the packaged and -Dahead roots")
        .dependOn(&b.addInstallArtifact(bench, .{}).step);
    configureAheadChecks(b, generator, publication, packaged, roots, options.ahead_symbols);
}

fn configureAheadChecks(
    b: *std.Build,
    generator: *std.Build.Step.Compile,
    publication: Publication,
    packaged: []const AheadRoot,
    listed: ?[]const AheadRoot,
    symbols: bool,
) void {
    const root = publication.sources(b, "test_ahead.zig");
    root.addImport("ahead_registry", aheadRegistry(b, generator, packaged, true));
    const corpus_module = publication.sources(b, "test_ahead_corpus.zig");
    corpus_module.addImport("ahead_registry", aheadRegistry(b, null, &.{}, false));
    const corpus = b.addRunArtifact(generator);
    corpus.addArgs(&.{ "corpus:0", "64" });
    const corpus_tables = corpus.addOutputFileArg("ahead_corpus.zon");
    corpus_module.addAnonymousImport("ahead_corpus", .{ .root_source_file = corpus_tables });
    const approval = publication.sources(b, "test_ahead_approval.zig");
    const unapproved: []const AheadRoot = &.{.{
        .path = b.path("test/direct/release-9.3.0/semantic-core.kar"),
        .name = "-",
    }};
    approval.addImport("ahead_registry", aheadRegistry(b, generator, unapproved, false));
    const all = b.step("check-ahead", "Check every ahead-of-time lane");
    const Lane = struct { name: []const u8, description: []const u8, module: *std.Build.Module };
    const lanes = [_]Lane{
        .{
            .name = "check-ahead-root",
            .description = "Check the packaged root's ahead-of-time form against T in lockstep",
            .module = root,
        },
        .{
            .name = "check-ahead-corpus",
            .description = "Check the compiled fuzz corpus in both forms against base and T",
            .module = corpus_module,
        },
        .{
            .name = "check-ahead-approval",
            .description = "Check an unapproved and an approved compiled-in root",
            .module = approval,
        },
        .{
            .name = "check-ahead-proof",
            .description = "Run each compiled-in entry's own program ahead of time against T",
            .module = aheadProof(b, generator, publication, listed),
        },
    };
    for (lanes) |lane| {
        lane.module.strip = if (symbols) null else true;
        const tests = b.addRunArtifact(b.addTest(.{ .root_module = lane.module }));
        tests.has_side_effects = true;
        b.step(lane.name, lane.description).dependOn(&tests.step);
        all.dependOn(&tests.step);
    }
}

fn aheadProof(
    b: *std.Build,
    generator: *std.Build.Step.Compile,
    publication: Publication,
    listed: ?[]const AheadRoot,
) *std.Build.Module {
    const rewrites = rewriteChildren(b, rewriteTool(b, publication));
    const child = rewrites.path(b, "resource.kar");
    const fixture: []const AheadRoot = &.{.{ .path = child, .name = "-" }};
    const roots = listed orelse fixture;
    const module = publication.sources(b, "test_ahead_proof.zig");
    module.addImport("ahead_registry", aheadRegistry(b, generator, roots, true));
    module.addImport("ahead_files", aheadFiles(b, roots));
    module.addAnonymousImport("ahead_child", .{ .root_source_file = child });
    module.addAnonymousImport("ahead_grandchild", .{
        .root_source_file = rewrites.path(b, "c2.kar"),
    });
    return module;
}

fn aheadFiles(b: *std.Build, roots: []const AheadRoot) *std.Build.Module {
    var text: std.ArrayList(u8) = .empty;
    text.appendSlice(b.allocator, "pub const entries = [_][]const u8{") catch @panic("OOM");
    for (0..roots.len) |index|
        text.print(b.allocator, " @embedFile(\"entry_{d}\"),", .{index}) catch @panic("OOM");
    text.appendSlice(b.allocator, " };\n") catch @panic("OOM");
    const files = b.addWriteFiles();
    const module = b.createModule(.{
        .root_source_file = files.add("ahead_files.zig", text.items),
    });
    for (roots, 0..) |root, index| {
        module.addAnonymousImport(b.fmt("entry_{d}", .{index}), .{ .root_source_file = root.path });
    }
    return module;
}
