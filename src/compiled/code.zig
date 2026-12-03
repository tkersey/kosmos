// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const LiteralLease = @import("../interpreter_v2/literal.zig").Lease;
const builtin = @import("builtin");
const data = @import("horos_data");
const artifact = @import("../semantic/artifact.zig");
const lower = @import("lower.zig");
const verify = @import("verify.zig");
const compiler = @import("identity.zig");
const repr = @import("repr.zig");

const contracts = @import("role_contracts.zig");
const checked_image = @import("checked_image.zig");
const seal = @import("seal.zig");
const literals = @import("literals.zig");
const ahead = @import("ahead.zig");
const natives = @import("natives.zig");
const Budget = @import("../interpreter_v2/allocation_budget.zig").Budget;
pub const Role = contracts.Role;
pub const Error = lower.Error || verify.Error ||
    error{ InvalidCallingConvention, PreparationCapacity };

pub const supported = !builtin.cpu.arch.isWasm() or builtin.cpu.arch == .wasm32;

pub const Shared = if (supported) Code else Absent;

pub const Pair = struct { artifact: [32]u8, compiler: [32]u8, code: [32]u8 };
pub const Runner = enum { ahead, compiled };

pub const Executor = union(enum) {
    direct,
    ahead: Pair,
    generated: Pair,
    compiled: Pair,
    base,

    pub fn pair(self: Executor) ?Pair {
        return switch (self) {
            .direct, .base => null,
            .ahead, .generated, .compiled => |selected| selected,
        };
    }

    pub fn runner(self: Executor) ?Runner {
        return switch (self) {
            .ahead => .ahead,
            .compiled => .compiled,
            .direct, .generated, .base => null,
        };
    }
};

pub const Permits = struct {
    certified: bool = true,
    fences: []const Pair = &.{},
    saturated: bool = false,

    pub fn fenced(self: Permits, artifact_id: [32]u8, compiler_id: [32]u8) bool {
        if (self.saturated or self.listed(artifact_id, compiler_id)) return true;
        const tier = compiler.digest();
        return std.mem.eql(u8, &compiler_id, &compiler.ahead(tier)) and
            self.listed(artifact_id, tier);
    }

    fn listed(self: Permits, artifact_id: [32]u8, compiler_id: [32]u8) bool {
        for (self.fences) |known| {
            if (std.mem.eql(u8, &known.artifact, &artifact_id) and
                std.mem.eql(u8, &known.compiler, &compiler_id)) return true;
        }
        return false;
    }
};

pub fn decide(code: ?*const Shared, permits: Permits) Executor {
    if (comptime !supported) return .base;
    if (!permits.certified) return .base;
    const bound = code orelse return .base;
    const compiled = bound.executor(.compiled);
    const identity = compiled.pair() orelse return .base;
    if (permits.fenced(identity.artifact, identity.compiler)) return .base;
    const ahead_executor = bound.executor(.ahead);
    if (ahead_executor != .ahead) return compiled;
    const fixed = ahead_executor.ahead;
    return if (permits.fenced(fixed.artifact, fixed.compiler)) compiled else ahead_executor;
}

pub const Refusal = union(enum) {
    unsupported_target,
    allocation,
    reference_limit,
    lowering: struct { image: Role, reason: Error, block: ?data.program.Id },
    validation: struct { image: Role, at: verify.Diagnostic },
    literal_extent: struct { image: Role, index: data.program.Id, extent: literals.Extent },
    capacity: struct { image: Role, required_bytes: u64 },
    guest_extent: struct { guest: [32]u8, extent: literals.Extent },
};

const Attempt = struct {
    image: Role = .main,
    block: ?data.program.Id = null,
    at: verify.Diagnostic = .{},
    required_bytes: u64 = 0,
    index: ?data.program.Id = null,
    extent: literals.Extent = .{},
};
pub const Test = if (builtin.is_test) struct {
    pub threadlocal var alter: ?*const fn (Role, *lower.Compiled) void = null;
    pub threadlocal var alter_projector: ?*const fn (*lower.Compiled) void = null;
    pub threadlocal var bind_ahead: bool = true;
} else void;

pub const Absent = struct {
    image: [32]u8,

    pub const create = Code.create;

    pub fn qualifies(_: *const Absent, _: artifact.Digest) bool {
        return false;
    }

    pub fn boundTo(_: *const Absent, _: artifact.Digest) bool {
        return false;
    }

    pub fn literalLease(_: *Absent) ?LiteralLease {
        return null;
    }

    pub fn retain(_: *Absent) void {}

    pub fn release(_: *Absent) void {}
};

pub const Code = struct {
    main: *lower.Compiled,
    helpers: ?[4]*lower.Compiled = null,
    reports: [5]verify.Report = @splat(.{ .functions = 0, .blocks = 0, .ops = 0 }),
    plan_digest: [32]u8 = @splat(0),
    code_digest: [32]u8 = @splat(0),
    literal_bytes: usize = 0,
    retained_bytes: usize = 0,
    peak_bytes: usize = 0,
    image: [32]u8,
    artifact: ?artifact.Digest,
    admission: ?*artifact.Core = null,
    compiler: [32]u8,
    references: std.atomic.Value(usize) = .init(1),
    projected: std.atomic.Value(usize) = .init(std.math.maxInt(usize)),
    ahead: ?ahead.Pair = null,

    pub fn create(
        allocator: std.mem.Allocator,
        core: *artifact.Core,
        refusal: *?Refusal,
    ) error{OutOfMemory}!?*Shared {
        var attempt: Attempt = .{};
        const built: (Error || error{UnsupportedTarget})!*Shared = if (supported)
            build(allocator, core, &attempt)
        else
            error.UnsupportedTarget;
        const code = built catch |err| {
            refusal.* = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.LiteralExtent => .{ .literal_extent = .{
                    .image = attempt.image,
                    .index = attempt.index.?,
                    .extent = attempt.extent,
                } },
                error.PreparationCapacity => .{ .capacity = .{
                    .image = attempt.image,
                    .required_bytes = attempt.required_bytes,
                } },
                error.UnsupportedTarget => .unsupported_target,
                error.InvalidTranslation => .{ .validation = .{
                    .image = attempt.image,
                    .at = attempt.at,
                } },
                else => |reason| .{ .lowering = .{
                    .image = attempt.image,
                    .reason = reason,
                    .block = attempt.block,
                } },
            };
            return null;
        };
        if (supported) {
            core.retain() catch {
                code.release();
                refusal.* = .reference_limit;
                return null;
            };
            code.admission = core;
            code.ahead = code.bindAhead();
        }
        refusal.* = null;
        return code;
    }

    pub fn bindAhead(self: *const Code) ?ahead.Pair {
        if (builtin.is_test and !Test.bind_ahead) return null;
        const identity = self.artifact orelse return null;
        const projector = self.roleImage(.projector) orelse return null;
        return ahead.bind(identity, self.plan_digest, self.main, projector);
    }

    pub fn runners(self: *const Code, runner: Runner) ?ahead.Pair {
        return if (runner == .ahead) self.ahead else null;
    }

    pub fn executor(self: *const Code, runner: Runner) Executor {
        const artifact_id = self.artifact orelse return .base;
        const fixed = runner == .ahead and self.ahead != null;
        const selected: Pair = .{
            .artifact = artifact_id,
            .compiler = if (fixed) self.aheadCompiler() else self.compiler,
            .code = self.code_digest,
        };
        return if (fixed) .{ .ahead = selected } else .{ .compiled = selected };
    }

    pub fn aheadCompiler(self: *const Code) [32]u8 {
        return compiler.ahead(self.compiler);
    }

    pub fn createImage(
        allocator: std.mem.Allocator,
        main: *const data.program_image.Admitted,
    ) Error!*Code {
        var attempt: Attempt = .{};
        const owned = try Owned.create(allocator);
        errdefer allocator.destroy(owned);
        const a = owned.budget.allocator();
        try literals.preflightImage(a, main, &attempt.extent, &attempt.index);
        return owned.start(main, &attempt);
    }

    fn build(
        allocator: std.mem.Allocator,
        core: *const artifact.Core,
        attempt: *Attempt,
    ) Error!*Code {
        const owned = try Owned.create(allocator);
        errdefer allocator.destroy(owned);
        return assemble(owned, core, attempt) catch |err| {
            if (owned.budget.failed and err == error.OutOfMemory) {
                attempt.required_bytes = owned.budget.required;
                return error.PreparationCapacity;
            }
            return err;
        };
    }

    fn assemble(owned: *Owned, core: *const artifact.Core, attempt: *Attempt) Error!*Code {
        const temporary = owned.budget.allocator();
        for (std.enums.values(Role)) |role| {
            attempt.image = role;
            const admitted = contracts.image(core, role);
            const program = admitted.program();
            attempt.block = program.functions[@intCast(program.roots.entry)].entry;
            try contracts.check(temporary, core, role);
            try literals.preflightImage(temporary, admitted, &attempt.extent, &attempt.index);
        }
        attempt.image = .main;
        const self = try owned.start(core.program, attempt);
        errdefer self.main.deinit();
        var helpers: [4]*lower.Compiled = undefined;
        var count: usize = 0;
        errdefer for (helpers[0..count]) |helper| helper.deinit();
        var plans: [5][32]u8 = undefined;
        var codes: [5][32]u8 = undefined;
        for (std.enums.values(Role), 0..) |role, i| {
            const admitted = contracts.image(core, role);
            attempt.image = role;
            const compiled = if (i == 0) self.main else helper: {
                const next = try checked(temporary, admitted, attempt, &self.reports[i]);
                helpers[count] = next;
                count += 1;
                break :helper next;
            };
            const encoded = contracts.encoded(core.content.value, role);
            const sealed = seal.image(role, admitted.identity(), encoded, compiled);
            plans[i] = sealed.plan;
            codes[i] = sealed.code;
        }
        self.projected.store(@intCast(try contracts.machineSchema(core)), .monotonic);
        self.helpers = helpers;
        self.artifact = core.identity;
        self.plan_digest = seal.artifact(core.identity, plans);
        self.code_digest = if (natives.seam)
            seal.artifact(core.identity, codes)
        else
            self.plan_digest;
        self.literal_bytes = @intCast(attempt.extent.bytes);
        self.retained_bytes = owned.budget.live;
        self.peak_bytes = owned.budget.peak;
        return self;
    }

    fn checked(
        allocator: std.mem.Allocator,
        admitted: *const data.program_image.Admitted,
        attempt: *Attempt,
        report: *verify.Report,
    ) Error!*lower.Compiled {
        const source = try literals.Prepared.create(allocator, admitted);
        const compiled = try lower.compileAt(allocator, admitted, .{}, &attempt.block, source);
        errdefer compiled.deinit();
        if (builtin.is_test) {
            if (attempt.image == .projector) if (Test.alter_projector) |alter| alter(compiled);
            if (Test.alter) |alter| alter(attempt.image, compiled);
        }
        if (compiled.prepared_literals != source) {
            compiled.prepared_literals = source;
            attempt.at = .{ .reason = .source };
            return error.InvalidTranslation;
        }
        report.* = try checked_image.validate(allocator, admitted, compiled, &attempt.at);
        try compiled.bindNatives(allocator, &natives.manifest.rows);
        return compiled;
    }

    pub fn roleImage(self: *const Code, role: Role) ?*lower.Compiled {
        if (role == .main) return self.main;
        const helpers = self.helpers orelse return null;
        return helpers[@backingInt(role) - 1];
    }

    pub fn qualifies(self: *const Code, digest: artifact.Digest) bool {
        const identity = compiler.digest();
        return self.boundTo(digest) and std.mem.eql(u8, &self.compiler, &identity);
    }

    pub fn boundTo(self: *const Code, digest: artifact.Digest) bool {
        const bound = self.artifact orelse return false;
        return std.mem.eql(u8, &bound, &digest);
    }

    pub fn projects(self: *Code, a: std.mem.Allocator, schema: u64) !bool {
        if (schema >= self.main.program.schemas.len) return false;
        if (self.projected.load(.monotonic) == schema) return true;
        const helper = self.roleImage(.projector) orelse return false;
        const program = helper.program;
        const entry = program.functions[@intCast(program.roots.entry)];
        if (entry.inputs.len != 1) return false;
        const input = entry.layout.slots[@intCast(entry.inputs[0])];
        _ = try data.admission.schemaAt(self.main.program.schemas, schema);
        if (!try contracts.sameSchema(a, self.main.program.schemas, schema, program.schemas, input))
            return false;
        self.projected.store(@intCast(schema), .monotonic);
        return true;
    }

    pub fn sameSchema(
        a: std.mem.Allocator,
        left: []const data.program.Schema,
        left_root: u64,
        right: []const data.program.Schema,
        right_root: u64,
    ) !bool {
        const actual = try data.schema.encodeOwned(a, left, left_root);
        defer a.free(actual);
        const expected = try data.schema.encodeOwned(a, right, right_root);
        defer a.free(expected);
        return std.mem.eql(u8, actual, expected);
    }

    pub fn literalLease(self: *Code) ?LiteralLease {
        return .{
            .context = self,
            .artifact_id = self.artifact orelse return null,
            .roles = .{
                self.main.prepared_literals.entries,
                self.helpers.?[0].prepared_literals.entries,
                self.helpers.?[1].prepared_literals.entries,
                self.helpers.?[2].prepared_literals.entries,
                self.helpers.?[3].prepared_literals.entries,
            },
            .retain_fn = retainLiterals,
            .release_fn = releaseLiterals,
        };
    }

    fn retainLiterals(context: *anyopaque) void {
        const self: *Code = @ptrCast(@alignCast(context));
        self.retain();
    }

    fn releaseLiterals(context: *anyopaque) void {
        const self: *Code = @ptrCast(@alignCast(context));
        self.release();
    }

    pub fn retain(self: *Code) void {
        const prior = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(prior != 0 and prior != std.math.maxInt(usize));
    }

    pub fn release(self: *Code) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(prior != 0);
        if (prior != 1) return;
        const owned: *Owned = @fieldParentPtr("code", self);
        if (self.helpers) |helpers| for (helpers) |helper| helper.deinit();
        self.main.deinit();
        if (self.admission) |core| core.release();
        owned.metered.parent.destroy(owned);
    }
};

const Owned = struct {
    metered: repr.Metered,
    budget: Budget,
    code: Code,

    fn create(allocator: std.mem.Allocator) Error!*Owned {
        var first: repr.Metered = .{ .parent = allocator };
        const owned = try first.allocator().create(Owned);
        owned.metered = .{ .parent = allocator };
        owned.budget = .{
            .parent = owned.metered.allocator(),
            .limit = (literals.Extent{}).limit,
            .live = @sizeOf(Owned),
        };
        return owned;
    }

    fn start(
        self: *Owned,
        main: *const data.program_image.Admitted,
        attempt: *Attempt,
    ) Error!*Code {
        var report: verify.Report = undefined;
        self.code = .{
            .main = try Code.checked(self.budget.allocator(), main, attempt, &report),
            .image = main.identity(),
            .artifact = null,
            .compiler = compiler.digest(),
        };
        self.code.reports[0] = report;
        return &self.code;
    }
};
