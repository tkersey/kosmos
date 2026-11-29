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
};

const code_types = @import("../compiled/code.zig");

pub const Selection = union(enum) {
    base,
    pending,
    compiled,
    refused: code_types.Refusal,
};

const Plan = struct {
    allocator: std.mem.Allocator,
    references: std.atomic.Value(usize) = .init(1),
    busy: std.atomic.Value(bool) = .init(false),
    code: ?*driver.CompiledCode = null,
    refusal: ?code_types.Refusal = null,

    fn create(a: std.mem.Allocator) !*Plan {
        const plan = try a.create(Plan);
        plan.* = .{ .allocator = a };
        return plan;
    }

    fn retain(self: *Plan) *Plan {
        const prior = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(prior > 0 and prior < std.math.maxInt(usize));
        return self;
    }

    fn release(self: *Plan) void {
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        if (self.code) |code| code.release();
        self.allocator.destroy(self);
    }

    fn select(self: *Plan, a: std.mem.Allocator, selected: trusted.View) !?*driver.CompiledCode {
        if (self.busy.swap(true, .acquire)) return null;
        defer self.busy.store(false, .release);
        if (self.code) |code| return code;
        if (self.refusal) |refusal| if (refusal != .allocation) return null;
        const args = .{ a, selected.core, &self.refusal };
        switch (try repr.decide(.selection, driver.CompiledCode.create, args)) {
            .done => |code| self.code = code,
            .refused => self.refusal = .allocation,
        }
        return self.code;
    }

    fn selection(self: *Plan) Selection {
        if (self.busy.swap(true, .acquire)) return .pending;
        defer self.busy.store(false, .release);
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
    realization: Realization = runtime_types.default_realization,
    plan: ?*Plan = null,
    force_base: bool = true,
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
        return .{
            .guest = guest,
            .runtime = runtime,
            .realization = selected,
            .plan = try Plan.create(a),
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
            .realization = self.realization,
            .plan = if (self.plan) |plan| plan.retain() else null,
            .force_base = self.force_base,
        };
    }
    pub fn deinit(self: *Prepared) void {
        if (self.plan) |plan| plan.release();
        self.plan = null;
        self.guest.deinit();
        self.runtime.deinit();
    }
    pub fn selectCompiled(self: *Prepared, a: std.mem.Allocator) !void {
        const plan = self.plan orelse return error.InvalidState;
        _ = try plan.select(a, try trusted.view(&self.runtime));
        self.force_base = false;
    }
    pub fn selection(self: *const Prepared) Selection {
        if (self.force_base) return .base;
        return if (self.plan) |plan| plan.selection() else .base;
    }
    pub fn code(self: *const Prepared) Error!?*driver.CompiledCode {
        if (self.force_base) return null;
        const plan = self.plan orelse return null;
        return plan.select(plan.allocator, try trusted.view(&self.runtime));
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
    view: ?View = null,
    transitions: usize = 0,
    statistics: ?*@import("../interpreter_v2/runtime_types.zig").Statistics = null,

    pub const Transaction = struct {
        issuer: *Session,
        driver: driver.Driver.Transaction,
        view: ?View,
        transitions: usize,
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
        return startSelected(a, prepared, &prepared.runtime, .{ .arguments = arguments });
    }
    pub fn startSelected(
        a: std.mem.Allocator,
        prepared: *const Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
    ) Error!Session {
        var execution = try driver.Driver.startOuter(
            a,
            &prepared.guest,
            selected,
            initial,
            try prepared.code(),
        );
        {
            errdefer execution.deinit();
            var first = try execution.pump(null);
            if (first != .event) return error.InvalidServiceEvent;
            first.event.deinit();
        }
        return fromPreparedDriver(execution, prepared);
    }
    pub fn fromPreparedDriver(execution: driver.Driver, prepared: *const Prepared) Error!Session {
        var session = try fromDriver(execution);
        if (!prepared.force_base) {
            session.plan = if (prepared.plan) |plan| plan.retain() else null;
        }
        return session;
    }
    pub fn rehydrate(self: *Session, target: *const trusted.Artifact) !Session {
        const capsule = @import("capsule.zig");
        const source_plan = self.plan orelse
            return fromDriver(try capsule.rehydrate(self.allocator, &self.driver, target));
        const selected = try trusted.view(target);
        const current = try driver.runtime(&self.driver);
        const plan = if (selected.same(current))
            source_plan.retain()
        else
            try Plan.create(source_plan.allocator);
        errdefer plan.release();
        const compiled = try plan.select(plan.allocator, selected);
        const execution = try capsule.rehydrateWithCode(
            self.allocator,
            &self.driver,
            target,
            compiled,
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
        var retained = try prepared.clone();
        defer retained.deinit();
        var state = try data.state_image.decodeGraph(a, checkpoint_bytes);
        defer state.deinit();
        return startSelected(a, &retained, &retained.runtime, .{ .state = state.state });
    }
    pub fn deinit(self: *Session) void {
        self.clearView();
        self.driver.deinit();
        if (self.plan) |plan| plan.release();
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
    fn clearView(self: *Session) void {
        if (self.view) |*view| view.deinit();
        self.view = null;
    }
    pub fn isTerminal(self: *const Session) bool {
        const cut = self.driver.last_cut orelse return false;
        return cut.status == .completed or cut.status == .failed or cut.status == .cancelled;
    }
    pub fn observe(self: *Session) Error!Observation {
        if (self.driver.operation != null) return error.GuestCutUnavailable;
        const cut = self.driver.last_cut orelse return error.InvalidState;
        switch (cut.status) {
            .active, .unwinding => return .progressed,
            else => {},
        }
        if (self.view == null) {
            var event = try self.driver.exchange(.observe);
            errdefer event.deinit();
            self.view = try View.init(self.allocator, event, try self.driver.guest.admitted());
        }
        return self.view.?.observation;
    }
    pub fn terminalExit(self: *Session) Error!g.Exit {
        _ = try self.observe();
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
    fn control(self: *Session, command: service.Control, quantum: u64) Error!void {
        if (self.isTerminal()) return error.InvalidState;
        self.attachCounters();
        const before = self.driver.outer.transitions();
        defer if (self.statistics) |statistics| {
            statistics.base_transitions +|= self.driver.outer.transitions() -% before;
        };
        var event = try self.driver.exchange(.{ .advance = .{
            .control = command,
            .quantum = quantum,
        } });
        defer event.deinit();
        self.clearView();
        const work = event.value.cut.guest_work;
        self.transitions +%= @intCast(work);
        if (self.statistics) |statistics| statistics.transitions +|= work;
    }
    /// Select once, then use pump to make bounded outer progress.
    pub fn submitAdvance(
        self: *Session,
        command: data.invocation.Control,
        quantum: u64,
        expected: ?ExpectedReply,
    ) Error!void {
        if (self.isTerminal() and (command != .none or quantum != 0)) return error.InvalidState;
        if (self.driver.operation != null) return error.OperationInProgress;
        if (command == .reply) {
            if (expected) |binding| try self.driver.replyExpected(
                command.reply,
                binding,
                quantum,
            ) else try self.driver.reply(command.reply, quantum);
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
            try self.driver.submit(.{ .advance = .{
                .control = control_value,
                .quantum = quantum,
            } });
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
        self.attachCounters();
        const before = self.driver.outer.transitions();
        defer if (self.statistics) |statistics| {
            statistics.base_transitions +|= self.driver.outer.transitions() -% before;
        };
        const result = try self.driver.pump(quantum);
        if (result == .event and result.event.value == .cut) {
            self.clearView();
            self.transitions +%= @intCast(result.event.value.cut.guest_work);
            if (self.statistics) |statistics|
                statistics.transitions +|= result.event.value.cut.guest_work;
        }
        return result;
    }
    pub fn run(self: *Session, quantum: ?u64) Error!Observation {
        if (self.isTerminal()) return self.observe();
        if (quantum == 0) return self.observe();
        var observed: Observation = .progressed;
        while (observed == .progressed) {
            try self.control(.none, quantum orelse std.math.maxInt(u64));
            observed = try self.observe();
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
        if (reason == .text and !std.unicode.utf8ValidateSlice(
            reason.text,
        )) return error.InvalidUtf8;
        try self.control(.{ .cancel = reason }, 0);
    }
    pub fn resumeYield(self: *Session) Error!void {
        if (try self.observe() != .yielded) return error.InvalidState;
        try self.control(.resume_yield, 0);
    }
    pub fn answer(self: *Session, input: []const u8) Error!void {
        try self.driver.reply(input, 0);
        var outcome = try self.driver.pump(null);
        if (outcome != .event) return error.InvalidServiceEvent;
        outcome.event.deinit();
        self.clearView();
    }
    pub fn answerExpected(self: *Session, input: []const u8, expected: ExpectedReply) Error!void {
        try self.driver.replyExpected(input, expected, 0);
        var outcome = try self.driver.pump(null);
        defer outcome.deinit();
        if (outcome != .event or outcome.event.value != .cut) return error.InvalidServiceEvent;
        self.clearView();
    }
    pub fn pendingBinding(self: *Session, a: std.mem.Allocator, materialize: bool) Error!Pending {
        return self.driver.pendingBinding(a, materialize);
    }
    pub fn pendingRequest(self: *Session, a: std.mem.Allocator) Error!Pending {
        return self.pendingBinding(a, true);
    }
    pub fn checkpoint(self: *Session, a: std.mem.Allocator) Error![]u8 {
        return (try self.serializeCheckpoint(.{ .allocate = a }, null)).bytes.?;
    }
    pub fn serializeCheckpoint(
        self: *Session,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        if (self.driver.operation != null) return error.GuestCutUnavailable;
        if (self.statistics) |statistics| statistics.state_projections +|= 1;
        var state = try realization.guestCut(
            self.allocator,
            &self.driver.outer,
            try driver.runtime(&self.driver),
            try self.driver.guest.admitted(),
        );
        defer state.deinit();
        return data.state_image.serialize(self.allocator, state.state, destination, hasher);
    }
};

pub fn share(guest: *const GuestPrepared, runtime: *const trusted.Artifact) Error!Prepared {
    var shared = try guest.clone();
    errdefer shared.deinit();
    return .{ .guest = shared, .realization = .core, .runtime = try runtime.clone() };
}

pub fn builtin(a: std.mem.Allocator) Error!trusted.Artifact {
    const bytes = @import("packaged_runtime").bytes;
    return trusted.Artifact.init(a, bytes, artifact.digest(bytes));
}
