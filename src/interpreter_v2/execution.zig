// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const g = data.graph;
const protocol = data.invocation;
const runtime_types = @import("runtime_types.zig");
const core = @import("../semantic/session.zig");
const direct = @import("../direct/session.zig");
const lockstep = @import("../direct/lockstep.zig");
const qualification = @import("../direct/qualification.zig");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const capsules = @import("../semantic/capsule.zig");
const lineage_root = @import("../semantic/lineage_root.zig");
const Fuel = lineage_root.Fuel;
pub const Realization = runtime_types.Realization;
const linked = std.meta.stringToEnum(Realization, @import("compiler_options").linked).?;
pub const Observation = runtime_types.Observation;
pub const ExpectedReply = runtime_types.ExpectedReply;
pub const Statistics = runtime_types.Statistics;
pub const Error = lockstep.Error || error{ RealizationUnsupported, UnprojectableCut };
const restored_revision: u64 = 1;

comptime {
    std.debug.assert(@sizeOf(Execution) <= @sizeOf(core.Session) + 64);
}

pub const Execution = struct {
    pub const ExecutionError = Error;
    allocator: std.mem.Allocator,
    realized: Realized,
    fallback: ?*core.Prepared = null,
    revision_floor: u64 = 0,

    pub const Capsule = struct {
        origin: *const trusted.Artifact,
        bytes: []const u8,
        verifier: capsules.Verifier,
    };

    pub const Realized = union(Realization) {
        core: core.Session,
        direct: direct.Session,
        lockstep: *lockstep.Lockstep,
    };

    pub const Transaction = struct {
        issuer: *Execution,
        engine: union(Realization) {
            core: core.Session.Transaction,
            direct: direct.Session.Transaction,
            lockstep: lockstep.Lockstep.Transaction,
        },

        pub fn commit(self: *Transaction) void {
            if (!self.pinned()) return;
            switch (self.engine) {
                inline else => |*transaction| transaction.commit(),
            }
            self.* = undefined;
        }
        pub fn rollback(self: *Transaction) void {
            if (!self.pinned()) return;
            switch (self.engine) {
                inline else => |*transaction| transaction.rollback(),
            }
            self.* = undefined;
        }

        fn pinned(self: *const Transaction) bool {
            const selected = self.issuer.engine();
            return switch (self.engine) {
                inline else => |*transaction, tag| selected == tag and
                    @field(selected, @tagName(tag)) == transaction.issuer,
            };
        }
    };

    pub fn admit(prepared: *const core.Prepared) Error!Realization {
        if (!links(prepared.realization)) return error.RealizationUnqualified;
        if (prepared.realization != .core) try qualification.check(prepared);
        return prepared.realization;
    }

    fn links(selected: Realization) bool {
        return switch (linked) {
            .core => selected == .core,
            .direct => selected != .lockstep,
            .lockstep => true,
        };
    }

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
    ) Error!Execution {
        var fuel: Fuel = .unbounded;
        return startWithFuel(allocator, prepared, arguments, &fuel);
    }

    pub fn startWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
        fuel: *Fuel,
    ) Error!Execution {
        return open(allocator, prepared, arguments, {}, fuel);
    }

    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Execution {
        var fuel: Fuel = .unbounded;
        const root = lineage_root.packaged();
        return restoreWithFuel(allocator, prepared, checkpoint_bytes, root, 0, &fuel);
    }

    pub fn restoreWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        checkpoint_bytes: []const u8,
        root: core.Root,
        revision_floor: u64,
        fuel: *Fuel,
    ) Error!Execution {
        var execution = try open(allocator, prepared, checkpoint_bytes, root, fuel);
        execution.floorRevision(revision_floor);
        return execution;
    }

    fn floorRevision(self: *Execution, revision_floor: u64) void {
        std.debug.assert(self.revision_floor == 0);
        switch (self.engine()) {
            .core => |session| session.driver.floorRevision(revision_floor),
            .lockstep => |pair| pair.reference.driver.floorRevision(revision_floor),
            .direct => {},
        }
        self.revision_floor = revision_floor;
    }

    fn open(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        input: []const u8,
        root: anytype,
        fuel: *Fuel,
    ) Error!Execution {
        const selected = try admit(prepared);
        if (@TypeOf(root) != void and !lineage_root.same(root, prepared.root))
            return error.RootMismatch;
        std.debug.assert(prepared.root != .authored or selected == .core);
        switch (selected) {
            .core => return .{
                .allocator = allocator,
                .realized = .{ .core = if (@TypeOf(root) != void)
                    try core.Session.restoreWithFuel(allocator, prepared, input, root, fuel)
                else
                    try core.Session.startWithFuel(allocator, prepared, input, fuel) },
            },
            .direct => {
                if (comptime !links(.direct)) unreachable;
                var session = if (@TypeOf(root) != void)
                    try direct.Session.restore(allocator, prepared, input)
                else
                    try direct.Session.start(allocator, prepared, input);
                errdefer session.deinit();
                return .{
                    .allocator = allocator,
                    .realized = .{ .direct = session },
                    .fallback = try fallbackFor(allocator, prepared),
                };
            },
            .lockstep => {
                if (comptime !links(.lockstep)) unreachable;
                const pair = try allocator.create(lockstep.Lockstep);
                errdefer allocator.destroy(pair);
                try pair.initialize(allocator, prepared, input, root, fuel);
                return .{ .allocator = allocator, .realized = .{ .lockstep = pair } };
            },
        }
    }

    fn fallbackFor(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
    ) Error!?*core.Prepared {
        if (prepared.realization != .direct) return null;
        const owned = try allocator.create(core.Prepared);
        errdefer allocator.destroy(owned);
        owned.* = try prepared.clone();
        return owned;
    }

    fn release(allocator: std.mem.Allocator, fallback: ?*core.Prepared) void {
        const prepared = fallback orelse return;
        prepared.deinit();
        allocator.destroy(prepared);
    }

    pub fn resumeCapsule(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        capsule: Capsule,
    ) !Execution {
        var fuel: Fuel = .unbounded;
        return resumeCapsuleWithFuel(allocator, prepared, capsule, &fuel);
    }

    pub fn resumeCapsuleWithFuel(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        capsule: Capsule,
        fuel: *Fuel,
    ) !Execution {
        _ = try admit(prepared);
        const restored = try capsules.restoreWithPreparationAndFuel(
            allocator,
            &prepared.guest,
            capsule.origin,
            &prepared.runtime,
            capsule.bytes,
            capsule.verifier,
            try prepared.executor(),
            fuel,
        );
        return .{
            .allocator = allocator,
            .realized = .{ .core = try core.Session.fromPreparedDriver(restored, prepared) },
        };
    }

    pub fn resumeOuter(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        parts: capsules.Outer,
        origin: u64,
    ) !Execution {
        const selected = try trusted.view(&prepared.runtime);
        const root = try lineage_root.of(allocator, selected);
        const plan = try prepared.executor();
        const guest = &prepared.guest;
        const restored = try capsules.restoreOuter(allocator, guest, selected, parts, root, plan);
        var session = try core.Session.fromPreparedDriver(restored, prepared);
        session.transitions = origin;
        return .{ .allocator = allocator, .realized = .{ .core = session } };
    }

    const Engine = union(Realization) {
        core: *core.Session,
        direct: *direct.Session,
        lockstep: *lockstep.Lockstep,
    };

    fn engine(self: *Execution) Engine {
        return switch (self.realized) {
            .core => |*session| .{ .core = session },
            .direct => |*session| if (comptime links(.direct))
                .{ .direct = session }
            else
                unreachable,
            .lockstep => |pair| if (comptime links(.lockstep))
                .{ .lockstep = pair }
            else
                unreachable,
        };
    }

    pub fn diverged(self: *Execution) bool {
        return switch (self.engine()) {
            .lockstep => |pair| pair.diverged(),
            .core, .direct => false,
        };
    }

    pub fn retainPrepared(self: *Execution) Error!core.Prepared {
        const guest = switch (self.realized) {
            .core => |*session| &session.driver.guest,
            .lockstep => |pair| &pair.reference.driver.guest,
            .direct => |*session| &session.prepared,
        };
        return core.share(guest, try self.runtime());
    }

    pub fn runtime(self: *Execution) error{RealizationUnsupported}!*const trusted.Artifact {
        return switch (self.realized) {
            .core => |*session| &session.driver.selected,
            .lockstep => |pair| &pair.reference.driver.selected,
            .direct => &(self.fallback orelse return error.RealizationUnsupported).runtime,
        };
    }

    pub fn producingRoot(self: *Execution) error{InvalidState}!core.Root {
        return switch (self.engine()) {
            .core => |session| session.driver.root,
            .lockstep => |pair| pair.reference.driver.root,
            .direct => (self.fallback orelse return error.InvalidState).root,
        };
    }

    pub fn realization(self: *Execution) Realization {
        return std.meta.activeTag(self.engine());
    }

    pub fn revision(self: *Execution) u64 {
        return switch (self.engine()) {
            .core => |session| session.driver.revision,
            .lockstep => |pair| pair.reference.driver.revision,
            .direct => @max(restored_revision, self.revision_floor),
        };
    }

    pub fn currentCore(self: *Execution) ?*core.Session {
        return switch (self.engine()) {
            .core => |session| session,
            else => null,
        };
    }

    pub const CoreAccess = struct {
        owner: *Execution,
        projection: ?core.Session,

        pub fn session(self: *CoreAccess) *core.Session {
            return switch (self.owner.engine()) {
                .core => |current| current,
                .lockstep => |pair| &pair.reference,
                .direct => &self.projection.?,
            };
        }

        pub fn cancel(self: *CoreAccess) void {
            if (self.projection) |*projected| projected.deinit();
            self.* = undefined;
        }

        pub fn commit(self: *CoreAccess) void {
            const owner = self.owner;
            switch (owner.engine()) {
                .core => {},
                .lockstep => |pair| {
                    owner.realized = .{ .core = pair.intoReference() };
                    owner.allocator.destroy(pair);
                },
                .direct => |direct_session| {
                    direct_session.deinit();
                    owner.realized = .{ .core = self.projection.? };
                },
            }
            self.* = undefined;
        }
    };

    pub fn stageCore(self: *Execution) Error!CoreAccess {
        var fuel: Fuel = .unbounded;
        return self.stageCoreWithFuel(&fuel);
    }

    pub fn stageCoreWithFuel(self: *Execution, fuel: *Fuel) Error!CoreAccess {
        return self.stageCoreFor(.access, fuel);
    }

    const CoreOperation = enum { access, pump };

    pub fn stageCoreFor(self: *Execution, operation: CoreOperation, fuel: *Fuel) Error!CoreAccess {
        const selected = self.engine();
        if (selected != .core and transacting(selected)) return error.InvalidState;
        if (selected == .lockstep) try selected.lockstep.usable();
        return .{
            .owner = self,
            .projection = if (selected == .direct)
                try self.projectCore(selected.direct, operation, fuel)
            else
                null,
        };
    }

    pub fn coreSession(self: *Execution) Error!*core.Session {
        var access = try self.stageCore();
        access.commit();
        return &self.realized.core;
    }

    fn transacting(selected: Engine) bool {
        return switch (selected) {
            .core => |session| session.driver.transaction_active,
            .direct => |session| session.store.journal != null,
            .lockstep => |pair| pair.reference.driver.transaction_active or
                pair.candidate.store.journal != null,
        };
    }

    fn projectCore(
        self: *Execution,
        session: *direct.Session,
        operation: CoreOperation,
        fuel: *Fuel,
    ) Error!core.Session {
        const prepared = self.fallback orelse return error.RealizationUnsupported;
        try qualification.check(prepared);
        const saved = session.checkpoint(self.allocator) catch |refused|
            return unprojectable(refused);
        defer self.allocator.free(saved);
        if (operation == .pump) return error.NoOperation;
        var reference = try core.Session.restoreWithFuel(
            self.allocator,
            prepared,
            saved,
            prepared.root,
            fuel,
        );
        std.debug.assert(reference.driver.revision == restored_revision);
        reference.driver.floorRevision(self.revision_floor);
        reference.setStatistics(session.statistics);
        reference.transitions = session.transitions;
        reference.driver.guest_revision = session.cut.guest_revision;
        if (reference.driver.last_cut) |*cut| cut.guest_work = session.cut.guest_work;
        return reference;
    }

    fn unprojectable(refused: Error) Error {
        if (runtime_types.resourceFailure(refused)) |resource| return resource;
        return switch (refused) {
            error.InvalidState => error.InvalidState,
            else => error.UnprojectableCut,
        };
    }

    pub fn deinit(self: *Execution) void {
        switch (self.engine()) {
            inline .core, .direct => |session| session.deinit(),
            .lockstep => |pair| {
                pair.deinit();
                self.allocator.destroy(pair);
            },
        }
        release(self.allocator, self.fallback);
        self.* = undefined;
    }

    pub fn beginFueled(self: *Execution, fuel: *const Fuel) Error!?Transaction {
        try fuel.admit(try self.producingRoot());
        if (!fuel.bounded() or transacting(self.engine())) return null;
        return try self.begin();
    }

    pub fn begin(self: *Execution) Error!Transaction {
        return .{
            .issuer = self,
            .engine = switch (self.engine()) {
                inline else => |session, tag| @unionInit(
                    @FieldType(Transaction, "engine"),
                    @tagName(tag),
                    try session.begin(),
                ),
            },
        };
    }

    pub fn transitions(self: *Execution) u64 {
        return switch (self.engine()) {
            .core => |session| session.transitions,
            .direct => |session| session.transitions,
            .lockstep => |pair| pair.transitions(),
        };
    }

    pub fn statistics(self: *Execution) ?*Statistics {
        return switch (self.engine()) {
            .core => |session| session.statistics,
            .direct => |session| session.statistics,
            .lockstep => |pair| pair.statistics(),
        };
    }

    pub fn observeCensus(self: *Execution) Error!void {
        switch (self.engine()) {
            .direct => |session| try session.observeCensus(),
            .lockstep => |pair| try pair.candidate.observeCensus(),
            .core => return error.InvalidState,
        }
    }

    pub fn encodeCensus(self: *Execution, allocator: std.mem.Allocator) Error![]u8 {
        return switch (self.engine()) {
            .direct => |session| session.encodeCensus(allocator),
            .lockstep => |pair| pair.candidate.encodeCensus(allocator),
            .core => error.InvalidState,
        };
    }

    pub fn setStatistics(self: *Execution, value: ?*Statistics) void {
        switch (self.engine()) {
            inline else => |session| session.setStatistics(value),
        }
    }

    pub fn isTerminal(self: *Execution) bool {
        return switch (self.engine()) {
            inline else => |session| session.isTerminal(),
        };
    }

    pub fn observe(self: *Execution) Error!Observation {
        var fuel: Fuel = .unbounded;
        return self.observeWithFuel(&fuel);
    }

    pub fn observeWithFuel(
        self: *Execution,
        fuel: *Fuel,
    ) Error!Observation {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.observeWithFuel(fuel),
            .direct => |session| session.observe(),
        };
    }

    pub fn run(self: *Execution, quantum: ?u64) Error!Observation {
        var fuel: Fuel = .unbounded;
        return self.runWithFuel(quantum, &fuel);
    }

    pub fn runWithFuel(
        self: *Execution,
        quantum: ?u64,
        fuel: *Fuel,
    ) Error!Observation {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.runWithFuel(quantum, fuel),
            .direct => |session| session.run(quantum),
        };
    }

    pub fn step(self: *Execution) Error!void {
        return switch (self.engine()) {
            inline else => |session| session.step(),
        };
    }

    pub fn resumeYield(self: *Execution) Error!void {
        var fuel: Fuel = .unbounded;
        return self.resumeYieldWithFuel(&fuel);
    }

    pub fn resumeYieldWithFuel(
        self: *Execution,
        fuel: *Fuel,
    ) Error!void {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.resumeYieldWithFuel(fuel),
            .direct => |session| session.resumeYield(),
        };
    }

    pub fn cancel(self: *Execution, reason: protocol.Reason) Error!void {
        var fuel: Fuel = .unbounded;
        return self.cancelWithFuel(reason, &fuel);
    }

    pub fn cancelWithFuel(
        self: *Execution,
        reason: protocol.Reason,
        fuel: *Fuel,
    ) Error!void {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.cancelWithFuel(reason, fuel),
            .direct => |session| session.cancel(reason),
        };
    }

    pub fn answer(self: *Execution, input: []const u8) Error!void {
        var fuel: Fuel = .unbounded;
        return self.answerWithFuel(input, &fuel);
    }

    pub fn answerWithFuel(
        self: *Execution,
        input: []const u8,
        fuel: *Fuel,
    ) Error!void {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.answerWithFuel(input, fuel),
            .direct => |session| session.answer(input),
        };
    }

    pub fn answerExpected(self: *Execution, input: []const u8, expected: ExpectedReply) Error!void {
        var fuel: Fuel = .unbounded;
        return self.answerExpectedWithFuel(input, expected, &fuel);
    }

    pub fn answerExpectedWithFuel(
        self: *Execution,
        input: []const u8,
        expected: ExpectedReply,
        fuel: *Fuel,
    ) Error!void {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.answerExpectedWithFuel(
                input,
                expected,
                fuel,
            ),
            .direct => |session| session.answerExpected(input, expected),
        };
    }

    pub fn pendingBinding(
        self: *Execution,
        allocator: std.mem.Allocator,
        materialize: bool,
    ) Error!core.Pending {
        var fuel: Fuel = .unbounded;
        return self.pendingBindingWithFuel(allocator, materialize, &fuel);
    }

    pub fn pendingBindingWithFuel(
        self: *Execution,
        allocator: std.mem.Allocator,
        materialize: bool,
        fuel: *Fuel,
    ) Error!core.Pending {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.pendingBindingWithFuel(
                allocator,
                materialize,
                fuel,
            ),
            .direct => |session| session.pendingBinding(allocator, materialize),
        };
    }

    pub fn pendingRequest(self: *Execution, allocator: std.mem.Allocator) Error!core.Pending {
        return self.pendingBinding(allocator, true);
    }

    pub fn checkpoint(self: *Execution, allocator: std.mem.Allocator) Error![]u8 {
        var fuel: Fuel = .unbounded;
        return self.checkpointWithFuel(allocator, &fuel);
    }

    pub fn checkpointWithFuel(
        self: *Execution,
        allocator: std.mem.Allocator,
        fuel: *Fuel,
    ) Error![]u8 {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.checkpointWithFuel(allocator, fuel),
            .direct => |session| session.checkpoint(allocator),
        };
    }

    pub fn bytes(self: *Execution, value: *const g.Value) Error![]const u8 {
        return switch (self.engine()) {
            inline else => |session| session.bytes(value),
        };
    }

    pub fn terminalExit(self: *Execution) Error!g.Exit {
        var fuel: Fuel = .unbounded;
        return self.terminalExitWithFuel(&fuel);
    }

    pub fn terminalExitWithFuel(self: *Execution, fuel: *Fuel) Error!g.Exit {
        return switch (self.engine()) {
            inline .core, .lockstep => |session| session.terminalExitWithFuel(fuel),
            .direct => |session| session.terminalExit(),
        };
    }
};
