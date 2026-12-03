//! Public guest-session framing. Every guest transition runs in the portable
//! service; native work here is ownership, wire admission and observation data.
const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const service = @import("service.zig");
const projection = @import("projection.zig");
const driver = @import("driver.zig");
const realization = @import("realization.zig");
const repr = @import("../compiled/repr.zig");
const g = data.graph;
const GuestPrepared = @import("../interpreter_v2/prepared.zig").Prepared;
pub const Plans = @import("plans.zig").Plans;
const lineage_root = @import("lineage_root.zig");
pub const Root = lineage_root.Root;
pub const Fuel = lineage_root.Fuel;
pub const packaged_runtime = @import("packaged_runtime");
pub const packaged_bytes = packaged_runtime.bytes;
pub const ExpectedReply = driver.ExpectedReply;
pub const Pending = @import("../base/session.zig").Pending;
pub const Workspace = @import("../interpreter_v2/arena.zig").Arena;
pub const AllocationBudget = @import("../interpreter_v2/allocation_budget.zig").Budget;
pub const invocation = @import("../interpreter_v2/invocation.zig");
pub const resident_types = @import("../interpreter_v2/resident.zig");
pub const Resident = resident_types.Resident;
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
pub const Observation = runtime_types.Observation;
pub const Realization = runtime_types.Realization;

fn Errors(comptime function: anytype) type {
    return @typeInfo(@typeInfo(@TypeOf(function)).@"fn".return_type.?).error_union.error_set;
}
pub const Error = Errors(driver.Driver.start) || Errors(driver.Driver.pump) ||
    Errors(driver.Driver.reply) || Errors(driver.Driver.checkpoint) ||
    Errors(driver.Driver.begin) || Errors(realization.guestCut) ||
    Errors(artifact.Admitted.init) || error{
    InvalidState,
    BaseAllowanceExhausted,
};

const Binding = @import("../compiled/guest.zig").Binding;
const code_types = @import("../compiled/code.zig");
const literal_source = @import("../compiled/literals.zig");
const base_literal = @import("../interpreter_v2/literal.zig");

pub const Selection = union(enum) {
    base,
    pending,
    compiled,
    refused: code_types.Refusal,
};

pub const Plan = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    busy: std.atomic.Value(bool) = .init(false),
    published: std.atomic.Value(bool) = .init(false),
    based: std.atomic.Value(bool) = .init(false),
    isolated: bool = false,
    builds: ?*std.atomic.Value(usize) = null,
    core: ?*artifact.Core = null,
    code: ?*driver.CompiledCode = null,
    refusal: ?code_types.Refusal = null,
    base_entries: [5][]const base_literal.Literal = @splat(&.{}),

    pub fn create(a: std.mem.Allocator) !*Plan {
        const plan = try a.create(Plan);
        plan.* = .{ .allocator = a };
        return plan;
    }

    pub fn retain(self: *Plan) *Plan {
        const prior = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(prior > 0 and prior < std.math.maxInt(usize));
        return self;
    }

    pub fn release(self: *Plan) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        if (self.code) |code| code.release();
        if (self.core) |core| core.release();
        for (self.base_entries) |entries| self.allocator.free(entries);
        self.allocator.destroy(self);
    }

    fn select(self: *Plan, a: std.mem.Allocator, selected: trusted.View) !?*driver.CompiledCode {
        if (self.published.load(.acquire)) return self.code;
        if (self.busy.swap(true, .acquire)) return null;
        defer {
            if (self.settled()) self.published.store(true, .release);
            self.busy.store(false, .release);
        }
        if (!self.settled()) try self.build(if (self.isolated) self.allocator else a, selected);
        if (self.code == null and self.settled()) {
            if (self.core) |core| try self.prepareBase(core);
        }
        return self.code;
    }

    fn build(self: *Plan, a: std.mem.Allocator, selected: trusted.View) !void {
        if (self.builds) |count| _ = count.fetchAdd(1, .monotonic);
        const core = self.source(selected) catch |err| {
            self.refusal = switch (err) {
                error.OutOfMemory => .allocation,
                error.Overflow => .reference_limit,
                else => return err,
            };
            return;
        };
        const args = .{ a, core, &self.refusal };
        switch (try repr.decide(.selection, driver.CompiledCode.create, args)) {
            .done => |code| self.code = code,
            .refused => self.refusal = .allocation,
        }
    }

    fn source(self: *Plan, selected: trusted.View) !*artifact.Core {
        if (self.core) |core| {
            std.debug.assert(std.mem.eql(u8, &core.identity, &selected.identity()));
            return core;
        }
        const core = if (self.isolated) try self.admit(selected) else retained: {
            try selected.core.retain();
            break :retained selected.core;
        };
        self.core = core;
        return core;
    }

    fn admit(self: *Plan, selected: trusted.View) !*artifact.Core {
        const bytes = try selected.encode(self.allocator);
        defer self.allocator.free(bytes);
        var owned = try trusted.Artifact.init(self.allocator, bytes, selected.identity());
        errdefer owned.deinit();
        return (try trusted.view(&owned)).core;
    }

    fn settled(self: *const Plan) bool {
        if (self.code != null) return true;
        const reason = self.refusal orelse return false;
        return reason != .allocation;
    }

    fn prepareLiterals(self: *Plan, selected: trusted.View) !void {
        if (self.based.load(.acquire)) return;
        if (self.published.load(.acquire) and self.code != null) return;
        if (self.busy.swap(true, .acquire)) return;
        defer self.busy.store(false, .release);
        const core = self.source(selected) catch |err| switch (err) {
            error.Overflow => return,
            else => return err,
        };
        try self.prepareBase(core);
    }

    fn prepareBase(self: *Plan, core: *artifact.Core) !void {
        if (self.based.load(.acquire)) return;
        const selected: trusted.View = .{ .core = core };
        var count: usize = 0;
        errdefer for (self.base_entries[0..count]) |*entries| {
            self.allocator.free(entries.*);
            entries.* = &.{};
        };
        for (&self.base_entries, 0..) |*entries, i| {
            const admitted = if (i == 0) selected.program() else selected.helpers()[i - 1];
            entries.* = try literal_source.prepareBase(self.allocator, admitted);
            count += 1;
        }
        self.based.store(true, .release);
    }

    fn keepBase(context: *anyopaque) void {
        const self: *Plan = @ptrCast(@alignCast(context));
        _ = self.retain();
    }

    fn releaseBase(context: *anyopaque) void {
        const self: *Plan = @ptrCast(@alignCast(context));
        self.release();
    }

    pub fn baseLiterals(self: *Plan) ?base_literal.Lease {
        if (self.published.load(.acquire)) if (self.code) |code| return code.literalLease();
        if (!self.based.load(.acquire)) return null;
        return .{
            .artifact_id = self.core.?.identity,
            .roles = self.base_entries,
            .context = self,
            .retain_fn = keepBase,
            .release_fn = releaseBase,
        };
    }

    fn selection(self: *Plan) Selection {
        if (self.published.load(.acquire)) return self.currentSelection();
        if (self.busy.swap(true, .acquire)) return .pending;
        defer self.busy.store(false, .release);
        return self.currentSelection();
    }

    fn currentSelection(self: *Plan) Selection {
        if (self.code != null) return .compiled;
        return if (self.refusal) |reason| .{ .refused = reason } else .pending;
    }
};

/// Repeated sessions share both admitted guest metadata and the evaluator's
/// prepared code. Session allocation never recompiles or re-admits that code.
pub const Prepared = struct {
    pub const Guest = GuestPrepared;
    guest: GuestPrepared,
    runtime: trusted.Artifact,
    root: Root,
    realization: Realization = runtime_types.default_realization,
    plan: ?*Plan = null,
    binding: ?*Binding = null,
    force_base: bool = true,
    pending: bool = false,
    runner: ?code_types.Runner = null,
    pub fn init(a: std.mem.Allocator, image: []const u8) Error!Prepared {
        return initRealization(a, image, runtime_types.default_realization);
    }
    pub fn initRealization(
        a: std.mem.Allocator,
        image: []const u8,
        selected: Realization,
    ) Error!Prepared {
        var runtime = try builtin(a);
        defer runtime.deinit();
        var prepared = try initWithRuntime(a, image, &runtime);
        prepared.realization = selected;
        return prepared;
    }
    pub fn initWithRuntime(
        a: std.mem.Allocator,
        image: []const u8,
        selected: *const trusted.Artifact,
    ) Error!Prepared {
        var runtime = try selected.clone();
        errdefer runtime.deinit();
        var guest = try GuestPrepared.init(a, image);
        errdefer guest.deinit();
        return bind(a, guest, runtime, .core);
    }
    pub fn initWithGuest(a: std.mem.Allocator, selected_guest: *const Guest) Error!Prepared {
        var guest = try selected_guest.clone();
        errdefer guest.deinit();
        var runtime = try builtin(a);
        errdefer runtime.deinit();
        return bind(a, guest, runtime, runtime_types.default_realization);
    }
    pub fn initWithGuestAndRuntime(
        a: std.mem.Allocator,
        selected_guest: *const Guest,
        selected_runtime: *const trusted.Artifact,
    ) Error!Prepared {
        var runtime = try selected_runtime.clone();
        errdefer runtime.deinit();
        var guest = try selected_guest.clone();
        errdefer guest.deinit();
        return bind(a, guest, runtime, .core);
    }
    fn bind(
        a: std.mem.Allocator,
        guest: Guest,
        runtime: trusted.Artifact,
        selected: Realization,
    ) Error!Prepared {
        if (try runtime.guest()) |identity| if (!std.mem.eql(
            u8,
            &identity,
            &(try guest.admitted()).identity(),
        )) return error.GuestIdentityMismatch;
        const binding = try Binding.create(a, &guest, try trusted.view(&runtime));
        errdefer if (binding) |owned| owned.release();
        return .{
            .guest = guest,
            .runtime = runtime,
            .realization = selected,
            .root = try lineage_root.ofAdmitted(a, &runtime),
            .plan = try Plan.create(a),
            .binding = binding,
        };
    }
    pub fn clone(self: *const Prepared) Error!Prepared {
        var guest = try self.guest.clone();
        errdefer guest.deinit();
        var runtime = try self.runtime.clone();
        errdefer runtime.deinit();
        return .{
            .guest = guest,
            .runtime = runtime,
            .root = self.root,
            .realization = self.realization,
            .plan = if (self.plan) |plan| plan.retain() else null,
            .force_base = self.force_base,
            .pending = self.pending,
            .runner = self.runner,
            .binding = if (self.binding) |owned| owned.retain() else null,
        };
    }
    pub fn deinit(self: *Prepared) void {
        if (self.plan) |plan| plan.release();
        self.plan = null;
        if (self.binding) |owned| owned.release();
        self.binding = null;
        self.guest.deinit();
        self.runtime.deinit();
    }
    pub fn selectCompiled(self: *Prepared, a: std.mem.Allocator) !void {
        const plan = self.plan orelse return error.InvalidState;
        _ = try self.selectGuest(try plan.select(a, try trusted.view(&self.runtime)));
        self.force_base = false;
    }
    pub fn construct(self: *Prepared) Error!void {
        const plan = self.plan orelse return error.InvalidState;
        _ = try plan.select(plan.allocator, try trusted.view(&self.runtime));
    }
    pub fn prepareLiterals(self: *Prepared) !void {
        const plan = self.plan orelse return error.InvalidState;
        try plan.prepareLiterals(try trusted.view(&self.runtime));
    }
    pub fn selection(self: *const Prepared) Selection {
        if (self.force_base) return .base;
        const selected = if (self.plan) |plan| plan.selection() else return .base;
        if (selected != .compiled) return selected;
        const binding = self.binding orelse return selected;
        return switch (binding.state.load(.acquire)) {
            .ready => selected,
            .cold, .preparing => .pending,
            .allocation => .{ .refused = .allocation },
            .excess => .{ .refused = .{ .guest_extent = .{
                .guest = binding.guest_id,
                .extent = binding.extent,
            } } },
        };
    }
    pub fn code(self: *const Prepared) Error!?*driver.CompiledCode {
        if (self.force_base) return null;
        const plan = self.plan orelse return null;
        return self.selectGuest(try plan.select(plan.allocator, try trusted.view(&self.runtime)));
    }
    fn selectGuest(
        self: *const Prepared,
        candidate: ?*driver.CompiledCode,
    ) Error!?*driver.CompiledCode {
        const selected = candidate orelse return null;
        if (comptime !code_types.supported) return null;
        const binding = self.binding orelse return selected;
        return if (try binding.prepare(selected)) selected else null;
    }
    pub fn bound(self: *const Prepared) ?*driver.CompiledCode {
        if (self.force_base) return null;
        const plan = self.plan orelse return null;
        if (!plan.published.load(.acquire)) return null;
        return plan.code;
    }
    pub fn executor(self: *const Prepared) Error!driver.Preparation {
        const selected = try self.code();
        return .{
            .code = selected,
            .binding = self.binding,
            .literals = if (self.plan) |plan| plan.baseLiterals() else null,
            .runner = self.runner orelse code_types.decide(selected, .{}).runner(),
        };
    }
    pub fn baseReference(self: *const Prepared) Prepared {
        var borrowed = self.*;
        borrowed.force_base = true;
        return borrowed;
    }
    pub fn discard(self: *Prepared) void {
        self.deinit();
    }
    pub fn storageBytes(self: *const Prepared) Error!usize {
        return try self.guest.storageBytes() +
            try self.runtime.storageBytes();
    }
};

const View = struct {
    event: driver.Event,
    arena: std.heap.ArenaAllocator,
    blobs: std.ArrayList([]const u8) = .empty,
    observation: Observation = undefined,
    exit: ?g.Exit = null,

    fn makeValue(self: *View, schema: data.program.Id, bytes: []const u8) Error!g.Value {
        const id = self.blobs.items.len;
        try self.blobs.append(self.arena.allocator(), bytes);
        return .{ .schema = schema, .body = .{ .blob = .{ .id = id } } };
    }
    fn init(
        a: std.mem.Allocator,
        event: driver.Event,
        admitted: *const data.program_image.Admitted,
    ) Error!View {
        var self: View = .{ .event = event, .arena = .init(a) };
        errdefer self.arena.deinit();
        if (event.value != .observation) return error.InvalidServiceEvent;
        const program = admitted.program();
        const failure = program.roots.failure;
        const result = program.functions[@intCast(program.roots.entry)].result;
        self.observation = switch (event.value.observation) {
            .progressed => .progressed,
            .yielded => .yielded,
            .requested => |request| request: {
                if (request.effect >= program.effects.len or
                    !program.effects[
                        @intCast(request.effect)
                    ].external) return error.InvalidServiceEvent;
                const schema = program.effects[@intCast(request.effect)].payload;
                try admitValue(a, admitted, schema, request.payload);
                break :request .{ .requested = .{
                    .effect = request.effect,
                    .payload = try self.makeValue(schema, request.payload),
                } };
            },
            .completed => |bytes| complete: {
                try admitValue(a, admitted, result, bytes);
                const value = try self.makeValue(result, bytes);
                self.exit = .{ .reason = .{ .normal = value } };
                break :complete .{ .completed = value };
            },
            .failed => |failed| failed: {
                try admitValue(a, admitted, failure, failed.value);
                const value = try self.makeValue(failure, failed.value);
                const failures = try self.arena.allocator().alloc(
                    g.Value,
                    failed.cleanup_failures.len,
                );
                for (failures, failed.cleanup_failures) |*out, bytes| {
                    try admitValue(a, admitted, failure, bytes);
                    out.* = try self.makeValue(failure, bytes);
                }
                self.exit = .{
                    .reason = .{ .failure = value },
                    .cleanup_failures = failures,
                    .cancellation = failed.cancellation,
                };
                break :failed .{ .failed = value };
            },
            .cancelled => |cancelled| cancelled: {
                const failures = try self.arena.allocator().alloc(
                    g.Value,
                    cancelled.cleanup_failures.len,
                );
                for (failures, cancelled.cleanup_failures) |*out, bytes| {
                    try admitValue(a, admitted, failure, bytes);
                    out.* = try self.makeValue(failure, bytes);
                }
                self.exit = .{
                    .reason = .cancellation,
                    .cleanup_failures = failures,
                    .cancellation = cancelled.reason,
                };
                break :cancelled .{ .cancelled = cancelled.reason };
            },
        };
        return self;
    }
    fn deinit(self: *View) void {
        self.event.deinit();
        self.arena.deinit();
        self.* = undefined;
    }
    fn admitValue(
        a: std.mem.Allocator,
        admitted: *const data.program_image.Admitted,
        schema: data.program.Id,
        bytes: []const u8,
    ) Error!void {
        try data.admission.value(
            a,
            admitted.program().schemas,
            admitted.schemaFacts(),
            .{ .schema = schema, .bytes = bytes },
        );
    }
};

pub const Session = struct {
    pub const ExecutionError = Error;
    allocator: std.mem.Allocator,
    program: data.activation.Program,
    program_identity: [32]u8,
    driver: driver.Driver,
    plan: ?*Plan = null,
    pending: ?*Plan = null,
    view: ?View = null,
    transitions: u64 = 0,
    statistics: ?*@import("../interpreter_v2/runtime_types.zig").Statistics = null,

    pub const Transaction = struct {
        issuer: *Session,
        driver: driver.Driver.Transaction,
        view: ?View,
        transitions: u64,
        pub fn commit(self: *Transaction) void {
            self.driver.commit();
            if (self.view) |*view| view.deinit();
            self.* = undefined;
        }
        pub fn rollback(self: *Transaction) void {
            const session = self.issuer;
            self.driver.rollback();
            session.clearView();
            session.view = self.view;
            session.transitions = self.transitions;
            self.* = undefined;
        }
    };
    pub fn begin(self: *Session) Error!Transaction {
        const transaction = try self.driver.begin();
        const view = self.view;
        self.view = null;
        return .{
            .issuer = self,
            .driver = transaction,
            .view = view,
            .transitions = self.transitions,
        };
    }

    pub fn beginFueled(self: *Session, fuel: *const Fuel) Error!?Transaction {
        try fuel.admit(self.driver.root);
        if (!fuel.bounded() or self.driver.transaction_active) return null;
        return try self.begin();
    }

    pub fn initImage(a: std.mem.Allocator, image: []const u8, arguments: []const u8) Error!Session {
        var prepared = try Prepared.init(a, image);
        defer prepared.deinit();
        return start(a, &prepared, arguments);
    }
    pub fn start(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        arguments: []const u8,
    ) Error!Session {
        var fuel: Fuel = .unbounded;
        return startWithFuel(a, prepared, arguments, &fuel);
    }
    pub fn startWithFuel(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        arguments: []const u8,
        fuel: *Fuel,
    ) Error!Session {
        const initial: service.Initial = .{ .arguments = arguments };
        return startSelectedWithFuel(a, prepared, &prepared.runtime, initial, null, fuel);
    }
    pub fn startSelected(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
    ) Error!Session {
        var fuel: Fuel = .unbounded;
        const origin: ?Root = if (initial == .state) lineage_root.packaged() else null;
        return startSelectedWithFuel(a, prepared, selected, initial, origin, &fuel);
    }
    pub fn startSelectedWithFuel(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
        origin: ?Root,
        fuel: *Fuel,
    ) Error!Session {
        var execution = try driver.Driver.startBound(
            a,
            &prepared.guest,
            selected,
            initial,
            origin,
            try prepared.executor(),
        );
        {
            errdefer execution.deinit();
            var first = try execution.runOperation(fuel);
            if (first != .event) return error.InvalidServiceEvent;
            first.event.deinit();
        }
        return fromPreparedDriver(execution, prepared);
    }
    pub fn fromPreparedDriver(execution: driver.Driver, prepared: *const Prepared) Error!Session {
        var session = try fromDriver(execution);
        const plan = prepared.plan orelse return session;
        if (!prepared.force_base) {
            session.plan = plan.retain();
        } else if (prepared.pending) session.pending = plan.retain();
        return session;
    }
    pub fn adopt(self: *Session, permits: code_types.Permits) !?Session {
        const plan = self.pending orelse return null;
        if (!plan.published.load(.acquire)) return null;
        const code = plan.code orelse return self.abandon();
        const executor = code_types.decide(code, permits);
        if (executor.runner() == null) return self.abandon();
        const outer = &self.driver;
        if (outer.operation != null or outer.closed or outer.transaction_active) return null;
        var fuel: Fuel = .unbounded;
        const capsule = @import("capsule.zig");
        const target = &outer.selected;
        const rehydrated = capsule.rehydrateWithCodeAndFuel(
            self.allocator,
            outer,
            target,
            code,
            executor,
            &fuel,
        ) catch |err| switch (err) {
            error.OutOfMemory => return null,
            else => return err,
        };
        var adopted = try fromDriver(rehydrated);
        adopted.plan = plan;
        self.pending = null;
        adopted.view = self.view;
        self.view = null;
        adopted.transitions = self.transitions;
        adopted.setStatistics(self.statistics);
        return adopted;
    }
    fn abandon(self: *Session) ?Session {
        const plan = self.pending orelse return null;
        self.pending = null;
        plan.release();
        return null;
    }
    pub fn rehydrate(self: *Session, target: *const trusted.Artifact) !Session {
        var fuel: Fuel = .unbounded;
        return self.rehydrateWithFuel(target, .{}, null, &fuel);
    }
    pub fn rehydrateWithFuel(
        self: *Session,
        target: *const trusted.Artifact,
        permits: code_types.Permits,
        plans: ?*Plans,
        fuel: *Fuel,
    ) !Session {
        const capsule = @import("capsule.zig");
        const source_plan = self.plan orelse
            return fromDriver(try capsule.rehydrateWithCodeAndFuel(
                self.allocator,
                &self.driver,
                target,
                null,
                .base,
                fuel,
            ));
        const selected = try trusted.view(target);
        const current = try driver.runtime(&self.driver);
        const plan = if (selected.same(current))
            source_plan.retain()
        else if (plans) |table|
            try table.adopt(selected)
        else
            try Plan.create(source_plan.allocator);
        errdefer plan.release();
        const compiled = try plan.select(plan.allocator, selected);
        const execution = try capsule.rehydrateWithCodeAndFuel(
            self.allocator,
            &self.driver,
            target,
            compiled,
            code_types.decide(compiled, permits),
            fuel,
        );
        var session = try fromDriver(execution);
        session.plan = plan;
        return session;
    }
    pub fn fromDriver(execution: driver.Driver) Error!Session {
        var owned = execution;
        const admitted = owned.guest.admitted() catch |refused| {
            owned.deinit();
            return refused;
        };
        return .{
            .allocator = execution.allocator,
            .program = admitted.program(),
            .program_identity = admitted.identity(),
            .driver = execution,
        };
    }
    pub fn restoreImage(
        a: std.mem.Allocator,
        image: []const u8,
        checkpoint_bytes: []const u8,
    ) Error!Session {
        var prepared = try Prepared.init(a, image);
        defer prepared.deinit();
        return restore(a, &prepared, checkpoint_bytes);
    }
    pub fn restore(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Session {
        var fuel: Fuel = .unbounded;
        return restoreWithFuel(a, prepared, checkpoint_bytes, lineage_root.packaged(), &fuel);
    }
    pub fn restoreWithFuel(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        checkpoint_bytes: []const u8,
        root: Root,
        fuel: *Fuel,
    ) Error!Session {
        if (!lineage_root.same(root, prepared.root)) return error.RootMismatch;
        var retained = try prepared.clone();
        defer retained.deinit();
        var state = try data.state_image.decodeGraph(a, checkpoint_bytes);
        defer state.deinit();
        return startSelectedWithFuel(
            a,
            &retained,
            &retained.runtime,
            .{ .state = state.state },
            root,
            fuel,
        );
    }
    pub fn deinit(self: *Session) void {
        self.clearView();
        self.driver.deinit();
        if (self.plan) |plan| plan.release();
        if (self.pending) |plan| plan.release();
        self.* = undefined;
    }
    pub fn setStatistics(self: *Session, statistics: ?*@import(
        "../interpreter_v2/runtime_types.zig",
    ).Statistics) void {
        self.statistics = statistics;
        self.driver.statistics = statistics;
        self.attachCounters();
        self.driver.outer.setStorageStatistics(if (statistics) |value| &value.storage else null);
    }
    fn attachCounters(self: *Session) void {
        const selected = driver.runtime(&self.driver) catch null;
        const bundle = if (selected) |view| view.bundle() else null;
        const statistics = if (bundle != null) self.statistics else null;
        self.driver.outer.setCounters(if (statistics) |counted| .{
            .functions = bundle.?.template_entries,
            .count = &counted.multi_templates,
        } else null, if (statistics) |counted| .{
            .functions = bundle.?.branch_returns,
            .count = &counted.branch_activations,
        } else null);
    }
    pub fn restoreView(self: *Session, encoded: []const u8) Error!void {
        if (self.view != null) return error.InvalidState;
        var event = try @import("results.zig").decode(service.Event, self.allocator, encoded);
        errdefer event.deinit();
        self.view = try View.init(self.allocator, event, try self.driver.guest.admitted());
    }
    fn clearView(self: *Session) void {
        if (self.view) |*view| view.deinit();
        self.view = null;
    }
    pub fn isTerminal(self: *const Session) bool {
        const cut = self.driver.last_cut orelse return false;
        return cut.status == .completed or cut.status == .failed or cut.status == .cancelled;
    }
    pub fn observe(self: *Session) Error!Observation {
        var fuel: Fuel = .unbounded;
        return self.observeWithFuel(&fuel);
    }
    pub fn observeWithFuel(self: *Session, fuel: *Fuel) Error!Observation {
        try fuel.admit(self.driver.root);
        if (self.driver.operation != null) return error.GuestCutUnavailable;
        const cut = self.driver.last_cut orelse return error.InvalidState;
        switch (cut.status) {
            .active, .unwinding => return .progressed,
            else => {},
        }
        if (self.view == null) {
            var event = try self.driver.exchangeWithFuel(.observe, fuel);
            errdefer event.deinit();
            self.view = try View.init(self.allocator, event, try self.driver.guest.admitted());
        }
        return self.view.?.observation;
    }
    pub fn terminalExit(self: *Session) Error!g.Exit {
        var fuel: Fuel = .unbounded;
        return self.terminalExitWithFuel(&fuel);
    }
    pub fn terminalExitWithFuel(self: *Session, fuel: *Fuel) Error!g.Exit {
        _ = try self.observeWithFuel(fuel);
        return if (self.view) |view| view.exit orelse error.InvalidState else error.InvalidState;
    }
    pub fn bytes(self: *Session, value: *const g.Value) Error![]const u8 {
        if (value.schema >= self.program.schemas.len) return error.InvalidValue;
        return switch (value.body) {
            .scalar => |*scalar| scalar[0 .. data.scalar.width(
                self.program.schemas[@intCast(value.schema)],
            ) orelse return error.InvalidValue],
            .blob => |blob| blk: {
                const view = self.view orelse return error.InvalidValue;
                if (blob.id >= view.blobs.items.len) return error.InvalidValue;
                break :blk view.blobs.items[@intCast(blob.id)];
            },
            else => error.InvalidValue,
        };
    }
    fn control(self: *Session, command: service.Control, quantum: u64, fuel: *Fuel) Error!void {
        if (self.isTerminal()) return error.InvalidState;
        self.attachCounters();
        const before = self.driver.outer.transitions();
        defer if (self.statistics) |statistics| {
            statistics.base_transitions +|= self.driver.outer.transitions() -% before;
        };
        var event = try self.driver.exchangeWithFuel(.{ .advance = .{
            .control = command,
            .quantum = quantum,
        } }, fuel);
        defer event.deinit();
        self.clearView();
        const work = event.value.cut.guest_work;
        self.transitions +%= work;
        if (self.statistics) |statistics| statistics.transitions +|= work;
    }
    /// Select once, then use pump to make bounded outer progress.
    pub fn submitAdvance(
        self: *Session,
        command: data.invocation.Control,
        quantum: u64,
        expected: ?ExpectedReply,
    ) Error!void {
        var fuel: Fuel = .unbounded;
        return self.submitAdvanceWithFuel(command, quantum, expected, &fuel);
    }
    pub fn submitAdvanceWithFuel(
        self: *Session,
        command: data.invocation.Control,
        quantum: u64,
        expected: ?ExpectedReply,
        fuel: *Fuel,
    ) Error!void {
        if (self.isTerminal() and (command != .none or quantum != 0)) return error.InvalidState;
        if (self.driver.operation != null) return error.OperationInProgress;
        try fuel.admit(self.driver.root);
        if (command == .reply) {
            if (expected) |binding| try self.driver.replyExpectedWithFuel(
                command.reply,
                binding,
                quantum,
                fuel,
            ) else try self.driver.replyWithFuel(command.reply, quantum, fuel);
        } else {
            const control_value: service.Control = switch (command) {
                .none => .none,
                .resume_yield => .resume_yield,
                .cancel => |reason| .{ .cancel = reason },
                .reply => unreachable,
            };
            if (command == .resume_yield and
                self.driver.last_cut.?.status != .yielded) return error.InvalidState;
            if (command == .cancel and command.cancel == .text and
                !std.unicode.utf8ValidateSlice(command.cancel.text)) return error.InvalidUtf8;
            try self.driver.submitWithFuel(.{ .advance = .{
                .control = control_value,
                .quantum = quantum,
            } }, fuel);
        }
    }
    pub const Pump = driver.Pump;
    /// Last established cut only. Reading never advances, collects or records
    /// additional guest events. Disabled source hooks return null.
    pub fn trace(self: *const Session) ?service.instrumentation.Output {
        const cut = self.driver.last_cut orelse return null;
        const selected = driver.runtime(&self.driver) catch return null;
        return .{
            .source = selected.bundle().manifest.source,
            .realization = selected.identity(),
            .guest = (self.driver.guest.admitted() catch return null).identity(),
            .guest_revision = self.driver.guest_revision,
            .trace = cut.trace orelse return null,
        };
    }
    /// Continue any admitted operation, including one restored before its first
    /// cut. The caller owns observation/projection output until Pump.deinit.
    pub fn pump(self: *Session, quantum: u64) Error!Pump {
        var fuel = Fuel.init(quantum);
        return self.pumpWithFuel(&fuel);
    }
    pub fn pumpWithFuel(self: *Session, fuel: *Fuel) Error!Pump {
        self.attachCounters();
        const before = self.driver.outer.transitions();
        defer if (self.statistics) |statistics| {
            statistics.base_transitions +|= self.driver.outer.transitions() -% before;
        };
        const result = try self.driver.pumpWithFuel(fuel);
        if (result == .event and result.event.value == .cut) {
            self.clearView();
            self.transitions +%= result.event.value.cut.guest_work;
            if (self.statistics) |statistics|
                statistics.transitions +|= result.event.value.cut.guest_work;
        }
        return result;
    }
    pub fn run(self: *Session, quantum: ?u64) Error!Observation {
        var fuel: Fuel = .unbounded;
        return self.runWithFuel(quantum, &fuel);
    }
    pub fn runWithFuel(self: *Session, quantum: ?u64, fuel: *Fuel) Error!Observation {
        var transaction = try self.beginFueled(fuel);
        errdefer if (transaction) |*active| active.rollback();
        const observed = try self.advance(quantum, fuel);
        if (transaction) |*active| active.commit();
        return observed;
    }
    fn advance(self: *Session, quantum: ?u64, fuel: *Fuel) Error!Observation {
        if (self.isTerminal()) return self.observeWithFuel(fuel);
        if (quantum == 0) return self.observeWithFuel(fuel);
        var observed: Observation = .progressed;
        while (observed == .progressed) {
            try self.control(.none, quantum orelse std.math.maxInt(u64), fuel);
            observed = try self.observeWithFuel(fuel);
            if (quantum != null) return observed;
        }
        return observed;
    }
    pub fn step(self: *Session) Error!void {
        const observation = try self.observe();
        if (observation != .progressed) return error.InvalidState;
        _ = try self.run(1);
    }
    pub fn cancel(self: *Session, reason: data.invocation.Reason) Error!void {
        var fuel: Fuel = .unbounded;
        return self.cancelWithFuel(reason, &fuel);
    }
    pub fn cancelWithFuel(self: *Session, reason: data.invocation.Reason, fuel: *Fuel) Error!void {
        if (reason == .text and !std.unicode.utf8ValidateSlice(
            reason.text,
        )) return error.InvalidUtf8;
        var transaction = try self.beginFueled(fuel);
        errdefer if (transaction) |*active| active.rollback();
        try self.control(.{ .cancel = reason }, 0, fuel);
        if (transaction) |*active| active.commit();
    }
    pub fn resumeYield(self: *Session) Error!void {
        var fuel: Fuel = .unbounded;
        return self.resumeYieldWithFuel(&fuel);
    }
    pub fn resumeYieldWithFuel(self: *Session, fuel: *Fuel) Error!void {
        var transaction = try self.beginFueled(fuel);
        errdefer if (transaction) |*active| active.rollback();
        if (try self.observeWithFuel(fuel) != .yielded) return error.InvalidState;
        try self.control(.resume_yield, 0, fuel);
        if (transaction) |*active| active.commit();
    }
    pub fn answer(self: *Session, input: []const u8) Error!void {
        var fuel: Fuel = .unbounded;
        return self.answerWithFuel(input, &fuel);
    }
    pub fn answerWithFuel(self: *Session, input: []const u8, fuel: *Fuel) Error!void {
        var transaction = try self.beginFueled(fuel);
        errdefer if (transaction) |*active| active.rollback();
        try self.driver.replyWithFuel(input, 0, fuel);
        var outcome = try self.driver.runOperation(fuel);
        if (outcome != .event) return error.InvalidServiceEvent;
        outcome.event.deinit();
        self.clearView();
        if (transaction) |*active| active.commit();
    }
    pub fn answerExpected(self: *Session, input: []const u8, expected: ExpectedReply) Error!void {
        var fuel: Fuel = .unbounded;
        return self.answerExpectedWithFuel(input, expected, &fuel);
    }
    pub fn answerExpectedWithFuel(
        self: *Session,
        input: []const u8,
        expected: ExpectedReply,
        fuel: *Fuel,
    ) Error!void {
        var transaction = try self.beginFueled(fuel);
        errdefer if (transaction) |*active| active.rollback();
        try self.driver.replyExpectedWithFuel(input, expected, 0, fuel);
        var outcome = try self.driver.runOperation(fuel);
        defer outcome.deinit();
        if (outcome != .event or outcome.event.value != .cut) return error.InvalidServiceEvent;
        self.clearView();
        if (transaction) |*active| active.commit();
    }
    pub fn pendingBinding(self: *Session, a: std.mem.Allocator, materialize: bool) Error!Pending {
        var fuel: Fuel = .unbounded;
        return self.pendingBindingWithFuel(a, materialize, &fuel);
    }
    pub fn pendingBindingWithFuel(
        self: *Session,
        a: std.mem.Allocator,
        materialize: bool,
        fuel: *Fuel,
    ) Error!Pending {
        return self.driver.pendingBindingWithFuel(a, materialize, fuel);
    }
    pub fn pendingRequest(self: *Session, a: std.mem.Allocator) Error!Pending {
        return self.pendingBinding(a, true);
    }
    pub fn checkpoint(self: *Session, a: std.mem.Allocator) Error![]u8 {
        var fuel: Fuel = .unbounded;
        return self.checkpointWithFuel(a, &fuel);
    }
    pub fn checkpointWithFuel(self: *Session, a: std.mem.Allocator, fuel: *Fuel) Error![]u8 {
        return (try self.serializeCheckpointWithFuel(.{ .allocate = a }, null, fuel)).bytes.?;
    }
    pub fn serializeCheckpoint(
        self: *Session,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        var fuel: Fuel = .unbounded;
        return self.serializeCheckpointWithFuel(destination, hasher, &fuel);
    }
    pub fn serializeCheckpointWithFuel(
        self: *Session,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
        fuel: *Fuel,
    ) Error!data.state_image.Serialization {
        if (self.driver.operation != null) return error.GuestCutUnavailable;
        if (self.statistics) |statistics| statistics.state_projections +|= 1;
        var state = try realization.guestCutWithFuel(
            self.allocator,
            &self.driver.outer,
            try driver.runtime(&self.driver),
            try self.driver.realized(),
            fuel,
        );
        defer state.deinit();
        return data.state_image.serialize(self.allocator, state.state, destination, hasher);
    }
};

pub fn share(guest: *const GuestPrepared, runtime: *const trusted.Artifact) Error!Prepared {
    var shared = try guest.clone();
    errdefer shared.deinit();
    const selected = try trusted.view(runtime);
    return .{
        .guest = shared,
        .realization = .core,
        .root = try lineage_root.of(selected.core.allocator, selected),
        .runtime = try runtime.clone(),
    };
}

pub fn builtin(a: std.mem.Allocator) Error!trusted.Artifact {
    if (!@hasDecl(packaged_runtime, "deflated"))
        return trusted.Artifact.init(a, packaged_bytes, artifact.digest(packaged_bytes));
    const bytes = try a.alloc(u8, packaged_bytes.len);
    defer a.free(bytes);
    try inflate(packaged_runtime.deflated, bytes);
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}

fn inflate(deflated: []const u8, bytes: []u8) error{ArtifactIdentityMismatch}!void {
    var input: std.Io.Reader = .fixed(deflated);
    var output: std.Io.Writer = .fixed(bytes);
    var stream: std.compress.flate.Decompress = .init(&input, .raw, &.{});
    const length = stream.reader.streamRemaining(&output) catch
        return error.ArtifactIdentityMismatch;
    if (length != bytes.len or input.seek != input.end) return error.ArtifactIdentityMismatch;
}
