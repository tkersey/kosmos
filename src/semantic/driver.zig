//! Host framing for the authored service. This module executes no guest
//! instruction, handler, resumption, clone, or cleanup algorithm.
const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const compiled_code = @import("../compiled/code.zig");
const compiled = @import("../compiled/session.zig");
pub const Binding = @import("../compiled/guest.zig").Binding;
const preparation = @import("../interpreter_v2/prepared.zig");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const service = @import("service.zig");
const projection = @import("projection.zig");
const results = @import("results.zig");
const lineage_root = @import("lineage_root.zig");
const Fuel = lineage_root.Fuel;
const protocol = data.invocation;

pub const Operation = enum { initialize, advance, observe, project, finish };
pub const Event = results.Owned(service.Event);
pub const Pump = union(enum) {
    suspended,
    event: Event,
    closed,

    pub fn deinit(self: *Pump) void {
        switch (self.*) {
            .event => |*event| event.deinit(),
            .suspended, .closed => {},
        }
    }
};

pub const ExpectedReply = @import("../interpreter_v2/runtime_types.zig").ExpectedReply;

pub const CompiledCode = compiled_code.Shared;
const LiteralLease = @import("../interpreter_v2/literal.zig").Lease;
pub const Preparation = struct {
    code: ?*CompiledCode = null,
    binding: ?*Binding = null,
    literals: ?LiteralLease = null,
    runner: ?compiled_code.Runner,
};
const Compiled = if (compiled_code.supported) compiled.Session else noreturn;
const CompiledTransaction = if (compiled_code.supported) compiled.Session.Transaction else noreturn;
const StorageStatistics = @FieldType(@FieldType(base.Session, "store"), "statistics");
const EntryCounter = @FieldType(base.Session, "entry_counter");
const ReturnCounter = @FieldType(base.Session, "return_counter");

pub const Outer = union(enum) {
    base: base.Session,
    compiled: Compiled,

    pub const Transaction = union(enum) {
        base: base.Session.Transaction,
        compiled: CompiledTransaction,

        pub fn commit(self: *Transaction) void {
            switch (self.*) {
                inline else => |*active| active.commit(),
            }
        }
        pub fn rollback(self: *Transaction) void {
            switch (self.*) {
                inline else => |*active| active.rollback(),
            }
        }
    };

    pub fn begin(self: *Outer) !Transaction {
        return switch (self.*) {
            .base => |*session| .{ .base = try session.begin() },
            .compiled => |*session| .{ .compiled = try session.begin() },
        };
    }
    pub fn run(self: *Outer, budget: ?u64) !base.Observation {
        return switch (self.*) {
            .base => |*session| session.run(budget),
            .compiled => |*session| if (budget) |steps|
                session.runBounded(steps)
            else
                session.run(null),
        };
    }
    pub fn observe(self: *Outer) !base.Observation {
        return switch (self.*) {
            inline else => |*session| session.observe(),
        };
    }
    pub fn bytes(self: *Outer, value: *const data.graph.Value) ![]const u8 {
        return switch (self.*) {
            inline else => |*session| session.bytes(value),
        };
    }
    pub fn replyBridge(self: *Outer, image: [32]u8, effect: u64, value: []const u8) !void {
        return switch (self.*) {
            inline else => |*session| session.replyBridge(image, effect, value),
        };
    }
    pub fn checkpoint(self: *Outer, a: std.mem.Allocator) ![]u8 {
        return switch (self.*) {
            inline else => |*session| session.checkpoint(a),
        };
    }
    const CheckpointEnd = struct { digest: [32]u8, bytes: ?[]u8 };

    pub fn checkpointEnd(self: *Outer, retain: ?std.mem.Allocator) !CheckpointEnd {
        const destination: data.state_image.Destination = if (retain) |a|
            .{ .allocate_if_granted = a }
        else
            .none;
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        const serialized = switch (self.*) {
            inline else => |*session| try session.serializeCheckpoint(destination, &hasher),
        };
        return .{ .digest = hasher.finalResult(), .bytes = serialized.bytes };
    }
    pub fn program(self: *const Outer) data.activation.Program {
        return switch (self.*) {
            inline else => |*session| session.program,
        };
    }
    pub fn transitions(self: *const Outer) u64 {
        return switch (self.*) {
            .base => |*session| session.transitions,
            .compiled => |*session| session.transitions,
        };
    }
    pub fn deinit(self: *Outer) void {
        switch (self.*) {
            inline else => |*session| session.deinit(),
        }
    }
    pub fn retire(self: *Outer) !void {
        switch (self.*) {
            .base => {},
            .compiled => |*session| try session.retire(),
        }
    }
    pub fn executing(self: *const Outer) compiled_code.Executor {
        return switch (self.*) {
            .base => .base,
            .compiled => |*session| session.executing(),
        };
    }
    pub fn select(self: *Outer, runner: compiled_code.Runner) void {
        switch (self.*) {
            .base => {},
            .compiled => |*session| session.select(runner),
        }
    }
    pub fn code(self: *const Outer) ?*const CompiledCode {
        return switch (self.*) {
            .base => null,
            .compiled => |*session| if (session.retired) null else session.code,
        };
    }
    pub fn baseSession(self: *Outer) ?*base.Session {
        return switch (self.*) {
            .base => |*session| session,
            .compiled => |*session| session.fallbackSession(),
        };
    }
    pub fn committedStore(self: *Outer) ?*@FieldType(base.Session, "store") {
        const session = self.baseSession() orelse return null;
        return &session.store;
    }
    pub fn endMutableBorrows(self: *Outer) void {
        if (self.baseSession()) |session| session.frames.endMutableBorrows();
    }
    pub fn diagnose(self: *Outer, comptime T: type, comptime project: anytype) !T {
        if (self.baseSession()) |session| return project(session);
        var view = try self.baseView();
        defer view.deinit();
        return project(&view);
    }
    pub fn baseView(self: *Outer) !base.Session {
        return switch (self.*) {
            .base => error.InvalidState,
            .compiled => |*session| session.baseView(),
        };
    }
    pub fn viewable(self: *const Outer) bool {
        return switch (self.*) {
            .base => false,
            .compiled => |*session| session.viewable(),
        };
    }
    pub fn setStorageStatistics(self: *Outer, statistics: StorageStatistics) void {
        switch (self.*) {
            .base => |*session| session.store.statistics = statistics,
            .compiled => |*session| {
                session.storage_statistics = statistics;
                session.attachCounters();
            },
        }
    }
    pub fn setCounters(self: *Outer, entry: EntryCounter, returned: ReturnCounter) void {
        switch (self.*) {
            inline else => |*session| {
                session.entry_counter = entry;
                session.return_counter = returned;
            },
        }
        if (compiled_code.supported and self.* == .compiled) self.compiled.attachCounters();
    }
};

pub const Driver = struct {
    allocator: std.mem.Allocator,
    guest: preparation.Prepared,
    selected: trusted.Artifact,
    outer: Outer,
    root: lineage_root.Root,
    binding: ?*Binding = null,
    operation: ?Operation = .initialize,
    /// Retained until the next command, so an outer publication can name the
    /// exact operation whose control has already been consumed once.
    command: []u8 = &.{},
    /// Needed only while initialization can still be resumed or rolled back.
    initial: []u8,
    last_cut: ?service.Cut = null,
    expected_reply: ?ExpectedReply = null,
    revision: u64 = 0,
    guest_revision: u64 = 0,
    closed: bool = false,
    transaction_active: bool = false,
    writes: u64 = 0,
    statistics: ?*@import("../interpreter_v2/runtime_types.zig").Statistics = null,

    pub const Transaction = struct {
        issuer: *Driver,
        outer: Outer.Transaction,
        operation: ?Operation,
        command: []u8,
        last_cut: ?service.Cut,
        expected_reply: ?ExpectedReply,
        revision: u64,
        guest_revision: u64,
        closed: bool,

        pub fn commit(self: *Transaction) void {
            const owner = self.issuer;
            self.outer.commit();
            owner.allocator.free(self.command);
            owner.transaction_active = false;
            owner.releaseInitial();
            self.* = undefined;
        }
        pub fn rollback(self: *Transaction) void {
            const owner = self.issuer;
            self.outer.rollback();
            owner.allocator.free(owner.command);
            owner.command = self.command;
            owner.operation = self.operation;
            owner.last_cut = self.last_cut;
            owner.expected_reply = self.expected_reply;
            owner.revision = self.revision;
            owner.guest_revision = self.guest_revision;
            owner.closed = self.closed;
            owner.transaction_active = false;
            self.* = undefined;
        }
    };

    /// The enclosing publication fence can include several private exchanges
    /// and output allocation. Journals retain only changed base storage.
    pub fn begin(self: *Driver) !Transaction {
        if (self.transaction_active) return error.InvalidState;
        const command = try self.allocator.dupe(u8, self.command);
        errdefer self.allocator.free(command);
        const outer = try self.outer.begin();
        self.transaction_active = true;
        return .{
            .issuer = self,
            .outer = outer,
            .operation = self.operation,
            .command = command,
            .last_cut = self.last_cut,
            .expected_reply = self.expected_reply,
            .revision = self.revision,
            .guest_revision = self.guest_revision,
            .closed = self.closed,
        };
    }

    pub fn start(
        a: std.mem.Allocator,
        guest: *const preparation.Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
    ) !Driver {
        return startOuter(a, guest, selected, initial, null);
    }

    pub fn startOuter(
        a: std.mem.Allocator,
        guest: *const preparation.Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
        code: ?*CompiledCode,
    ) !Driver {
        const origin: ?lineage_root.Root = if (initial == .state) lineage_root.packaged() else null;
        return startOuterRooted(a, guest, selected, initial, origin, code);
    }
    pub fn startOuterRooted(
        a: std.mem.Allocator,
        guest: *const preparation.Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
        origin: ?lineage_root.Root,
        code: ?*CompiledCode,
    ) !Driver {
        return startBound(a, guest, selected, initial, origin, .{
            .code = code,
            .literals = if (code) |owner| owner.literalLease() else null,
            .runner = compiled_code.decide(code, .{}).runner(),
        });
    }
    pub fn startBound(
        a: std.mem.Allocator,
        guest: *const preparation.Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
        origin: ?lineage_root.Root,
        plan: Preparation,
    ) !Driver {
        var lease = try guest.clone();
        errdefer lease.deinit();
        const admitted = try lease.admitted();
        var retained = try selected.clone();
        errdefer retained.deinit();
        const executed = try trusted.view(&retained);
        if (executed.guest()) |identity| if (!std.mem.eql(
            u8,
            &identity,
            &admitted.identity(),
        )) return error.GuestIdentityMismatch;
        const root = try lineage_root.of(a, executed);
        if (initial == .state and !lineage_root.same(origin orelse return error.RootMismatch, root))
            return error.RootMismatch;
        try admitInitial(a, admitted, initial);
        const input = try projection.encode(service.Initial, a, initial);
        errdefer a.free(input);
        const program = try bind(a, &lease, executed, plan.binding);
        errdefer if (program) |owned| owned.release();
        var outer = try startExecutor(a, executed, input, plan, program);
        attachBaseLiterals(&outer, executed, plan.literals);
        return .{
            .allocator = a,
            .guest = lease,
            .selected = retained,
            .initial = input,
            .root = root,
            .binding = program,
            .outer = outer,
        };
    }

    pub fn bind(
        a: std.mem.Allocator,
        guest: *const preparation.Prepared,
        runtime_: trusted.View,
        binding: ?*Binding,
    ) !?*Binding {
        if (binding) |owned| {
            const guest_id = (try guest.admitted()).identity();
            if (owned.matches(guest_id, runtime_.identity())) return owned.retain();
        }
        return Binding.create(a, guest, runtime_);
    }

    fn qualified(selected: trusted.View, code: ?*CompiledCode) ?*CompiledCode {
        const candidate = code orelse return null;
        return if (candidate.qualifies(selected.identity())) candidate else null;
    }

    pub fn attachBaseLiterals(
        outer: *Outer,
        selected: trusted.View,
        literals: ?LiteralLease,
    ) void {
        if (outer.* != .base) return;
        const source = literals orelse return;
        if (source.matches(selected.identity())) outer.base.bindLiterals(source, 0);
    }

    pub fn literalLease(self: *const Driver) ?LiteralLease {
        return switch (self.outer) {
            .base => |*active| active.literals,
            .compiled => |*active| if (compiled_code.supported)
                active.code.literalLease()
            else
                null,
        };
    }

    fn startExecutor(
        a: std.mem.Allocator,
        selected: trusted.View,
        input: []const u8,
        plan: Preparation,
        program: ?*Binding,
    ) !Outer {
        if (compiled_code.supported) if (plan.runner) |runner| if (qualified(
            selected,
            plan.code,
        )) |candidate| {
            if (program) |owned| {
                if (try owned.prepare(candidate)) return .{
                    .compiled = try compiled.Session.startBound(
                        a,
                        candidate,
                        selected.executable(),
                        input,
                        selected.bridge(),
                        owned,
                        runner,
                    ),
                };
            } else return .{ .compiled = try compiled.Session.start(
                a,
                candidate,
                selected.executable(),
                input,
                selected.bridge(),
                false,
                .{},
                runner,
            ) };
        };
        const arguments = if (program) |owned|
            try std.mem.concat(a, u8, &.{ (try owned.literal()).bytes, input })
        else
            input;
        defer if (program != null) a.free(arguments);
        return .{ .base = try base.Session.start(
            a,
            selected.executable(),
            arguments,
            selected.bridge(),
        ) };
    }

    pub fn prepareContinuation(
        self: *Driver,
        selected: trusted.View,
        code: ?*CompiledCode,
        selected_runner: ?compiled_code.Runner,
    ) !void {
        std.debug.assert(self.outer == .base);
        const runner = selected_runner orelse return;
        if (compiled_code.supported) if (qualified(selected, code)) |candidate| {
            if (self.binding) |owned| if (!try owned.prepare(candidate)) return;
            var active = compiled.Session.fromBase(
                candidate,
                selected.executable(),
                self.outer.base,
                selected.bridge(),
                artifact.hasProgramArgument(selected.bundle()),
                runner,
            );
            if (self.binding) |owned| active.useBinding(owned);
            self.outer = .{ .compiled = active };
        };
    }

    pub fn deinit(self: *Driver) void {
        self.allocator.free(self.command);
        self.allocator.free(self.initial);
        self.outer.deinit();
        if (self.binding) |owned| owned.release();
        self.guest.deinit();
        self.selected.deinit();
        self.* = undefined;
    }

    fn releaseInitial(self: *Driver) void {
        if (self.operation == .initialize or self.transaction_active) return;
        self.allocator.free(self.initial);
        self.initial = &.{};
    }

    /// Submit exactly once. Pumping after suspension never re-applies this
    /// command. A failed submission leaves the previous event retryable.
    pub fn submit(self: *Driver, command: service.Command) !void {
        var fuel: Fuel = .unbounded;
        return self.submitWithFuel(command, &fuel);
    }

    pub fn submitWithFuel(self: *Driver, command: service.Command, fuel: *Fuel) !void {
        try fuel.admit(self.root);
        if (self.closed or self.operation != null) return error.OperationInProgress;
        if (command == .advance and command.advance.control == .answer)
            try self.admitAnswer(command.advance.control.answer, fuel);
        const revision = try std.math.add(u64, self.revision, 1);
        const bytes = try projection.encode(service.Command, self.allocator, command);
        errdefer self.allocator.free(bytes);
        var transaction: ?Outer.Transaction = if (self.transaction_active)
            null
        else
            try self.outer.begin();
        errdefer if (transaction) |*active| active.rollback();
        try self.written().replyBridge((try runtime(self)).program().identity(), 0, bytes);
        if (transaction) |*active| active.commit();
        self.allocator.free(self.command);
        self.command = bytes;
        self.operation = switch (command) {
            .advance => .advance,
            .observe => .observe,
            .project => .project,
            .finish => .finish,
        };
        if (command == .advance) self.expected_reply = null;
        self.revision = revision;
    }

    pub fn floorRevision(self: *Driver, revision_floor: u64) void {
        std.debug.assert(!self.transaction_active);
        std.debug.assert(self.operation == null);
        self.revision = @max(self.revision, revision_floor);
        std.debug.assert(self.revision >= revision_floor);
    }

    pub fn callFuel(self: *Driver) !Fuel {
        if (self.root != .authored) return .unbounded;
        const session = self.outer.baseSession() orelse return error.InvalidState;
        return Fuel.deferred(session, &self.writes);
    }

    fn written(self: *Driver) *Outer {
        self.writes +%= 1;
        return &self.outer;
    }

    /// The budget counts base transitions. It is never reported as guest work.
    pub fn pump(self: *Driver, budget: ?u64) !Pump {
        var fuel: Fuel = .{ .remaining = budget };
        return self.pumpWithFuel(&fuel);
    }

    pub fn pumpWithFuel(self: *Driver, fuel: *Fuel) !Pump {
        try fuel.admit(self.root);
        if (self.closed) return .closed;
        const operation = self.operation orelse return error.NoOperation;
        const revision = try std.math.add(u64, self.revision, 1);
        var guest_revision = self.guest_revision;
        if (operation == .advance) {
            var command = try projection.decode(service.Command, self.allocator, self.command);
            defer command.deinit();
            if (command.value.advance.quantum != 0 or command.value.advance.control != .none)
                guest_revision = try std.math.add(u64, guest_revision, 1);
        }
        const outer = self.written();
        const result = for (0..2) |_| {
            const before = outer.transitions();
            const observed = observed: {
                defer fuel.burn(outer.transitions() -% before);
                break :observed try outer.run(fuel.remaining);
            };
            if (observed != .progressed or !try fuel.extend()) break observed;
        } else unreachable;
        self.revision = revision;
        switch (result) {
            .progressed => return .suspended,
            .completed => {
                if (operation != .finish) return error.RuntimeFailure;
                self.operation = null;
                self.closed = true;
                return .closed;
            },
            .failed, .yielded => return error.RuntimeFailure,
            .requested => |request| {
                if (request.effect != 0 or !std.mem.eql(
                    u8,
                    self.outer.program().effects[0].identity,
                    service.identity,
                )) return error.InvalidBridge;
                var event = try results.decode(
                    service.Event,
                    self.allocator,
                    try self.outer.bytes(&request.payload),
                );
                errdefer event.deinit();
                switch (operation) {
                    .initialize, .advance => {
                        try self.acceptCut(event.value, operation, guest_revision);
                    },
                    .observe => if (event.value != .observation) return error.InvalidServiceEvent,
                    .project => if (event.value != .projection) return error.InvalidServiceEvent,
                    .finish => return error.InvalidServiceEvent,
                }
                self.operation = null;
                self.releaseInitial();
                return .{ .event = event };
            },
        }
    }

    fn acceptCut(self: *Driver, event: service.Event, operation: Operation, revision: u64) !void {
        if (event != .cut) return error.InvalidServiceEvent;
        const hooks = (try runtime(self)).bundle().hooks;
        if (hooks.enabled() != (event.cut.trace != null))
            return error.InvalidServiceEvent;
        if (event.cut.trace) |trace| {
            if (hooks.control != (trace.control != null) or
                hooks.storage != (trace.storage != null))
                return error.InvalidServiceEvent;
        }
        if (operation == .initialize and
            event.cut.guest_work != 0) return error.InvalidServiceEvent;
        if (operation == .advance) {
            var command = try projection.decode(
                service.Command,
                self.allocator,
                self.command,
            );
            defer command.deinit();
            if (event.cut.guest_work > command.value.advance.quantum)
                return error.InvalidServiceEvent;
            if (event.cut.guest_work != 0 or
                command.value.advance.control != .none)
                self.guest_revision = revision;
        }
        self.last_cut = event.cut;
    }

    pub fn runOperation(self: *Driver, fuel: *Fuel) !Pump {
        const result = try self.pumpWithFuel(fuel);
        if (result == .suspended) return error.BaseAllowanceExhausted;
        return result;
    }

    pub fn exchange(self: *Driver, command: service.Command) !Event {
        var fuel: Fuel = .unbounded;
        return self.exchangeWithFuel(command, &fuel);
    }

    pub fn exchangeWithFuel(
        self: *Driver,
        command: service.Command,
        fuel: *Fuel,
    ) !Event {
        try fuel.admit(self.root);
        var transaction: ?Transaction = if (fuel.bounded() and !self.transaction_active)
            try self.begin()
        else
            null;
        errdefer if (transaction) |*active| active.rollback();
        try self.submitWithFuel(command, fuel);
        const event = switch (try self.runOperation(fuel)) {
            .event => |event| event,
            else => return error.InvalidServiceEvent,
        };
        if (transaction) |*active| active.commit();
        return event;
    }

    pub fn checkpoint(self: *Driver, a: std.mem.Allocator) ![]u8 {
        var fuel: Fuel = .unbounded;
        return self.checkpointWithFuel(a, &fuel);
    }

    pub fn checkpointWithFuel(self: *Driver, a: std.mem.Allocator, fuel: *Fuel) ![]u8 {
        var canonical = try self.projectState(fuel);
        defer canonical.deinit();
        return data.state_image.emitWith(self.allocator, canonical.state, a);
    }

    pub fn realized(self: *Driver) !@import("realization.zig").Guest {
        return .{ .admitted = try self.guest.admitted(), .program = self.binding };
    }

    fn projectState(self: *Driver, fuel: *Fuel) !data.state_image.Owned {
        if (self.operation != null) return error.GuestCutUnavailable;
        return @import("realization.zig").guestCutWithFuel(
            self.allocator,
            &self.outer,
            try runtime(self),
            try self.realized(),
            fuel,
        );
    }

    pub fn pendingBinding(self: *Driver, a: std.mem.Allocator, materialize: bool) !base.Pending {
        var fuel: Fuel = .unbounded;
        return self.pendingBindingWithFuel(a, materialize, &fuel);
    }

    pub fn pendingBindingWithFuel(
        self: *Driver,
        a: std.mem.Allocator,
        materialize: bool,
        fuel: *Fuel,
    ) !base.Pending {
        if (self.statistics) |statistics| {
            statistics.state_projections +|= 1;
            statistics.pending_bindings +|= 1;
        }
        var projected = try self.projectState(fuel);
        defer projected.deinit();
        return self.pendingFromState(a, projected.state, materialize);
    }

    pub fn prepareProjectedReply(self: *Driver) !void {
        if (self.closed or self.operation != null or self.last_cut == null or
            self.last_cut.?.status != .parked) return error.InvalidState;
        const actual = try self.outer.observe();
        if (actual != .requested or actual.requested.effect != 0 or !std.mem.eql(
            u8,
            self.outer.program().effects[0].identity,
            service.identity,
        ))
            return error.InvalidServiceEvent;
        var event = try projection.decode(
            service.Event,
            self.allocator,
            try self.outer.bytes(&actual.requested.payload),
        );
        defer event.deinit();
        if (event.value != .projection) return error.InvalidServiceEvent;
        var canonical = try data.state_image.canonicalize(self.allocator, event.value.projection);
        defer canonical.deinit();
        try data.state_admission.validateAdmitted(
            self.allocator,
            try self.guest.admitted(),
            canonical.state,
        );
        var pending = try self.pendingFromState(self.allocator, canonical.state, false);
        defer pending.deinit();
    }

    fn pendingFromState(
        self: *Driver,
        a: std.mem.Allocator,
        actual: data.process_state.State,
        materialize: bool,
    ) !base.Pending {
        if (actual.status != .parked) return error.InvalidState;
        const reference = actual.roots.pending orelse return error.InvalidState;
        const pending = actual.nodes[@intCast(reference.id)].record.pending;
        const program = (try self.guest.admitted()).program();
        const effect = program.effects[@intCast(pending.effect)];
        // Program-relative admission has checked this external value. Native
        // code only publishes its existing canonical scalar/blob encoding.
        const payload_bytes: []const u8 = switch (pending.payload.body) {
            .scalar => |*bytes| bytes[0..data.scalar.width(
                program.schemas[@intCast(effect.payload)],
            ).?],
            .blob => |blob| actual.blobs[@intCast(blob.id)].bytes,
            else => return error.InvalidServiceEvent,
        };
        var hasher = protocol.stateDigestHasher();
        const serialized = try data.state_image.serialize(
            self.allocator,
            actual,
            if (materialize) .{ .allocate = a } else .none,
            &hasher,
        );
        const state: []u8 = serialized.bytes orelse &.{};
        errdefer a.free(state);
        const contract = try self.guest.contract(pending.effect);
        const name = try a.dupe(u8, effect.identity);
        errdefer a.free(name);
        const payload_schema = try a.dupe(u8, contract.payload);
        errdefer a.free(payload_schema);
        const resume_schema = try a.dupe(u8, contract.resume_value);
        errdefer a.free(resume_schema);
        const payload = try a.dupe(u8, payload_bytes);
        errdefer a.free(payload);
        const request = try protocol.request(.{
            .program_identity = (try self.guest.admitted()).identity(),
            .pending_state_digest = hasher.finalResult(),
            .effect = pending.effect,
            .semantic_identity = name,
            .payload_schema = payload_schema,
            .resume_schema = resume_schema,
            .payload = payload,
        });
        self.expected_reply = ExpectedReply.fromRequest(request);
        return .{ .allocator = a, .state = state, .request = request };
    }

    fn currentExpected(self: *Driver, fuel: *Fuel) !ExpectedReply {
        if (self.closed or self.last_cut == null or
            self.last_cut.?.status != .parked) return error.InvalidState;
        if (self.expected_reply) |expected| return expected;
        var pending = try self.pendingBindingWithFuel(self.allocator, false, fuel);
        defer pending.deinit();
        return ExpectedReply.fromRequest(pending.request);
    }

    fn admitAnswer(self: *Driver, bytes: []const u8, fuel: *Fuel) !void {
        const expected = try self.currentExpected(fuel);
        const admitted = try self.guest.admitted();
        const program = admitted.program();
        if (expected.effect >= program.effects.len) return error.InvalidResult;
        const effect = program.effects[@intCast(expected.effect)];
        try data.admission.value(self.allocator, program.schemas, admitted.schemaFacts(), .{
            .schema = effect.result,
            .bytes = bytes,
        });
    }

    /// ERS3 is checked against the real guest request and result schema before
    /// the value enters the private source service. The bridge has no grant.
    pub fn reply(self: *Driver, bytes: []const u8, quantum: u64) !void {
        var fuel: Fuel = .unbounded;
        return self.replyWithFuel(bytes, quantum, &fuel);
    }

    pub fn replyWithFuel(self: *Driver, bytes: []const u8, quantum: u64, fuel: *Fuel) !void {
        if (self.operation != null) return error.OperationInProgress;
        try self.replyExpectedWithFuel(bytes, try self.currentExpected(fuel), quantum, fuel);
    }

    pub fn replyExpected(
        self: *Driver,
        bytes: []const u8,
        expected: ExpectedReply,
        quantum: u64,
    ) !void {
        var fuel: Fuel = .unbounded;
        return self.replyExpectedWithFuel(bytes, expected, quantum, &fuel);
    }

    pub fn replyExpectedWithFuel(
        self: *Driver,
        bytes: []const u8,
        expected: ExpectedReply,
        quantum: u64,
        fuel: *Fuel,
    ) !void {
        if (self.operation != null) return error.OperationInProgress;
        var response = try protocol.decode(protocol.Result, self.allocator, bytes);
        defer response.deinit();
        if (self.statistics) |statistics| statistics.expected_binding_checks +|= 1;
        const actual = try self.currentExpected(fuel);
        if (!std.meta.eql(actual, expected)) return error.InvalidResult;
        if (!std.mem.eql(
            u8,
            &response.value.request_identity,
            &expected.identity,
        )) return error.InvalidResult;
        try self.submitWithFuel(.{ .advance = .{
            .control = .{ .answer = response.value.value },
            .quantum = quantum,
        } }, fuel);
    }
};

pub fn runtime(execution: *const Driver) trusted.Error!trusted.View {
    return trusted.view(&execution.selected);
}

pub fn admitInitial(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    initial: service.Initial,
) !void {
    switch (initial) {
        .arguments => |arguments| try admitArguments(a, admitted, arguments),
        .state => |state| try data.state_admission.validateAdmitted(a, admitted, state),
    }
}

fn admitArguments(
    a: std.mem.Allocator,
    admitted: *const data.program_image.Admitted,
    bytes: []const u8,
) !void {
    const program = admitted.program();
    const entry = program.functions[@intCast(program.roots.entry)];
    var reader: data.wire.Reader = .{ .input = bytes };
    for (entry.inputs) |slot| _ = try data.admission.readValue(
        a,
        program.schemas,
        admitted.schemaFacts(),
        entry.layout.slots[@intCast(slot)],
        &reader,
    );
    try reader.finish();
}
