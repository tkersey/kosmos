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
pub const Realization = runtime_types.Realization;
pub const Observation = runtime_types.Observation;
pub const ExpectedReply = runtime_types.ExpectedReply;
pub const Statistics = runtime_types.Statistics;
pub const Error = lockstep.Error || error{ RealizationUnsupported, UnprojectableCut };

comptime {
    std.debug.assert(@sizeOf(Execution) <= @sizeOf(core.Session) + 64);
}

pub const Execution = struct {
    pub const ExecutionError = Error;
    allocator: std.mem.Allocator,
    realized: Realized,
    fallback: ?*core.Prepared = null,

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
        if (prepared.realization != .core) try qualification.check(prepared);
        return prepared.realization;
    }

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        arguments: []const u8,
    ) Error!Execution {
        return adopt(allocator, prepared, switch (try admit(prepared)) {
            .core => .{ .core = try core.Session.start(allocator, prepared, arguments) },
            .direct => .{ .direct = try direct.Session.start(allocator, prepared, arguments) },
            .lockstep => .{ .lockstep = try paired(
                allocator,
                lockstep.Lockstep.start(allocator, prepared, arguments),
            ) },
        });
    }

    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        checkpoint_bytes: []const u8,
    ) Error!Execution {
        return adopt(allocator, prepared, switch (try admit(prepared)) {
            .core => .{ .core = try core.Session.restore(allocator, prepared, checkpoint_bytes) },
            .direct => .{ .direct = try direct.Session.restore(
                allocator,
                prepared,
                checkpoint_bytes,
            ) },
            .lockstep => .{ .lockstep = try paired(
                allocator,
                lockstep.Lockstep.restore(allocator, prepared, checkpoint_bytes),
            ) },
        });
    }

    fn adopt(
        allocator: std.mem.Allocator,
        prepared: *const core.Prepared,
        realized: Realized,
    ) Error!Execution {
        var result: Execution = .{
            .allocator = allocator,
            .realized = realized,
        };
        errdefer result.deinit();
        result.fallback = try fallbackFor(allocator, prepared);
        return result;
    }

    fn paired(
        allocator: std.mem.Allocator,
        result: lockstep.Error!lockstep.Lockstep,
    ) Error!*lockstep.Lockstep {
        var pair = try result;
        errdefer pair.deinit();
        const owned = try allocator.create(lockstep.Lockstep);
        owned.* = pair;
        return owned;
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
        _ = try admit(prepared);
        const restored = try capsules.restoreWithCode(
            allocator,
            &prepared.guest,
            capsule.origin,
            &prepared.runtime,
            capsule.bytes,
            capsule.verifier,
            try prepared.code(),
        );
        return .{
            .allocator = allocator,
            .realized = .{ .core = try core.Session.fromPreparedDriver(restored, prepared) },
        };
    }

    const Engine = union(Realization) {
        core: *core.Session,
        direct: *direct.Session,
        lockstep: *lockstep.Lockstep,
    };

    fn engine(self: *Execution) Engine {
        return switch (self.realized) {
            .core => |*session| .{ .core = session },
            .direct => |*session| .{ .direct = session },
            .lockstep => |pair| .{ .lockstep = pair },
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

    pub fn realization(self: *Execution) Realization {
        return std.meta.activeTag(self.engine());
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
        const selected = self.engine();
        if (selected != .core and transacting(selected)) return error.InvalidState;
        if (selected == .lockstep) try selected.lockstep.usable();
        return .{
            .owner = self,
            .projection = if (selected == .direct) try self.projectCore(selected.direct) else null,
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

    fn projectCore(self: *Execution, session: *direct.Session) Error!core.Session {
        const prepared = self.fallback orelse return error.RealizationUnsupported;
        const saved = session.checkpoint(self.allocator) catch |refused|
            return unprojectable(refused);
        defer self.allocator.free(saved);
        var reference = try core.Session.restore(self.allocator, prepared, saved);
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
        switch (self.realized) {
            .core => |*session| session.deinit(),
            .direct => |*session| session.deinit(),
            .lockstep => |pair| {
                pair.deinit();
                self.allocator.destroy(pair);
            },
        }
        release(self.allocator, self.fallback);
        self.* = undefined;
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

    pub fn transitions(self: *Execution) usize {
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
        return switch (self.engine()) {
            inline else => |session| session.observe(),
        };
    }

    pub fn run(self: *Execution, quantum: ?u64) Error!Observation {
        return switch (self.engine()) {
            inline else => |session| session.run(quantum),
        };
    }

    pub fn step(self: *Execution) Error!void {
        return switch (self.engine()) {
            inline else => |session| session.step(),
        };
    }

    pub fn resumeYield(self: *Execution) Error!void {
        return switch (self.engine()) {
            inline else => |session| session.resumeYield(),
        };
    }

    pub fn cancel(self: *Execution, reason: protocol.Reason) Error!void {
        return switch (self.engine()) {
            inline else => |session| session.cancel(reason),
        };
    }

    pub fn answer(self: *Execution, input: []const u8) Error!void {
        return switch (self.engine()) {
            inline else => |session| session.answer(input),
        };
    }

    pub fn answerExpected(self: *Execution, input: []const u8, expected: ExpectedReply) Error!void {
        return switch (self.engine()) {
            inline else => |session| session.answerExpected(input, expected),
        };
    }

    pub fn pendingBinding(
        self: *Execution,
        allocator: std.mem.Allocator,
        materialize: bool,
    ) Error!core.Pending {
        return switch (self.engine()) {
            inline else => |session| session.pendingBinding(allocator, materialize),
        };
    }

    pub fn pendingRequest(self: *Execution, allocator: std.mem.Allocator) Error!core.Pending {
        return self.pendingBinding(allocator, true);
    }

    pub fn checkpoint(self: *Execution, allocator: std.mem.Allocator) Error![]u8 {
        return switch (self.engine()) {
            inline else => |session| session.checkpoint(allocator),
        };
    }

    pub fn bytes(self: *Execution, value: *const g.Value) Error![]const u8 {
        return switch (self.engine()) {
            inline else => |session| session.bytes(value),
        };
    }

    pub fn terminalExit(self: *Execution) Error!g.Exit {
        return switch (self.engine()) {
            inline else => |session| session.terminalExit(),
        };
    }
};
