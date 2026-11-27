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
const tenure = @import("tenure.zig");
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
    tenure: tenure.Tenure,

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
        issuer_identity: tenure.Identity,
        engine: union(Realization) {
            core: core.Session.Transaction,
            direct: direct.Session.Transaction,
            lockstep: lockstep.Lockstep.Transaction,
        },
        tenure: tenure.Tenure,

        pub fn commit(self: *Transaction) void {
            const live = tenure.settled(self) orelse return;
            if (!live.pinned()) return;
            switch (live.engine) {
                inline else => |*transaction| transaction.commit(),
            }
            tenure.retire(live);
        }
        pub fn rollback(self: *Transaction) void {
            const live = tenure.settled(self) orelse return;
            if (!live.pinned()) return;
            switch (live.engine) {
                inline else => |*transaction| transaction.rollback(),
            }
            tenure.retire(live);
        }

        fn pinned(self: *const Transaction) bool {
            const selected = self.issuer.engine() orelse return false;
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
            .tenure = .issue(),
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
        const restored = try capsules.restoreSelected(
            allocator,
            &prepared.guest,
            capsule.origin,
            &prepared.runtime,
            capsule.bytes,
            capsule.verifier,
        );
        return .{
            .allocator = allocator,
            .realized = .{ .core = try core.Session.fromDriver(restored) },
            .tenure = .issue(),
        };
    }

    const Engine = union(Realization) {
        core: *core.Session,
        direct: *direct.Session,
        lockstep: *lockstep.Lockstep,
    };

    fn engine(self: *Execution) ?Engine {
        const live = tenure.held(self) orelse return null;
        return switch (live.realized) {
            .core => |*session| .{ .core = session },
            .direct => |*session| .{ .direct = session },
            .lockstep => |pair| .{ .lockstep = pair },
        };
    }

    fn custody(self: *Execution) Error!*Execution {
        return tenure.held(self) orelse error.InvalidState;
    }

    pub fn diverged(self: *Execution) bool {
        return switch (self.engine() orelse return false) {
            .lockstep => |pair| pair.diverged(),
            .core, .direct => false,
        };
    }

    pub fn retainPrepared(self: *Execution) Error!core.Prepared {
        const live = try self.custody();
        return switch (live.realized) {
            .core => |*session| shared(session),
            .lockstep => |pair| shared(&(tenure.held(pair) orelse
                return error.InvalidState).reference),
            .direct => |*session| core.share(
                &(tenure.held(session) orelse return error.InvalidState).prepared,
                &(live.fallback orelse return error.RealizationUnsupported).runtime,
            ),
        };
    }

    fn shared(session: *core.Session) Error!core.Prepared {
        const live = tenure.held(session) orelse return error.InvalidState;
        return core.share(&live.driver.guest, &live.driver.selected);
    }

    pub fn realization(self: *Execution) Error!Realization {
        return std.meta.activeTag(self.engine() orelse return error.InvalidState);
    }

    pub fn currentCore(self: *Execution) ?*core.Session {
        return switch (self.engine() orelse return null) {
            .core => |session| tenure.held(session),
            else => null,
        };
    }

    pub fn coreSession(self: *Execution) Error!*core.Session {
        const selected = self.engine() orelse return error.InvalidState;
        if (selected != .core) try self.switchToCore(selected);
        return tenure.held(&self.realized.core) orelse error.InvalidState;
    }

    fn switchToCore(self: *Execution, selected: Engine) Error!void {
        if (transacting(selected)) return error.InvalidState;
        switch (selected) {
            .core => unreachable,
            .lockstep => |pair| {
                const live = tenure.held(pair) orelse return error.InvalidState;
                try live.usable();
                const reference = try live.intoReference();
                self.allocator.destroy(live);
                self.realized = .{ .core = reference };
            },
            .direct => |session| try self.fallBack(session),
        }
        _ = self.tenure.advance();
    }

    fn transacting(selected: Engine) bool {
        return switch (selected) {
            .core => |session| if (tenure.held(session)) |live|
                live.driver.transaction_active
            else
                false,
            .direct => |session| if (tenure.held(session)) |live|
                live.store.journal != null
            else
                false,
            .lockstep => |pair| if (pair.sessions()) |live|
                live.reference.driver.transaction_active or live.candidate.store.journal != null
            else
                false,
        };
    }

    fn fallBack(self: *Execution, session: *direct.Session) Error!void {
        const prepared = self.fallback orelse return error.RealizationUnsupported;
        const saved = session.checkpoint(self.allocator) catch |refused|
            return unprojectable(refused);
        defer self.allocator.free(saved);
        const live = tenure.held(session) orelse return error.InvalidState;
        var reference = try core.Session.restore(self.allocator, prepared, saved);
        reference.setStatistics(live.statistics);
        reference.transitions = live.transitions;
        reference.driver.guest_revision = live.cut.guest_revision;
        if (reference.driver.last_cut) |*cut| cut.guest_work = live.cut.guest_work;
        live.deinit();
        self.realized = .{ .core = reference };
    }

    fn unprojectable(refused: Error) Error {
        if (runtime_types.resourceFailure(refused)) |resource| return resource;
        return switch (refused) {
            error.InvalidState => error.InvalidState,
            else => error.UnprojectableCut,
        };
    }

    pub fn deinit(self: *Execution) void {
        const live = tenure.released(self) orelse return;
        switch (live.realized) {
            .core => |*session| session.deinit(),
            .direct => |*session| session.deinit(),
            .lockstep => |pair| if (tenure.held(pair)) |owned| {
                owned.deinit();
                live.allocator.destroy(owned);
            },
        }
        release(live.allocator, live.fallback);
        const retired = live.tenure;
        live.* = undefined;
        live.tenure = retired;
    }

    pub fn begin(self: *Execution) Error!Transaction {
        return .{
            .issuer = self,
            .issuer_identity = self.tenure.identity(),
            .engine = switch (self.engine() orelse return error.InvalidState) {
                inline else => |session, tag| @unionInit(
                    @FieldType(Transaction, "engine"),
                    @tagName(tag),
                    try session.begin(),
                ),
            },
            .tenure = .issue(),
        };
    }

    pub fn transitions(self: *Execution) usize {
        return switch (self.engine() orelse return 0) {
            .core => |session| (tenure.held(session) orelse return 0).transitions,
            .direct => |session| (tenure.held(session) orelse return 0).transitions,
            .lockstep => |pair| pair.transitions(),
        };
    }

    pub fn statistics(self: *Execution) ?*Statistics {
        return switch (self.engine() orelse return null) {
            .core => |session| (tenure.held(session) orelse return null).statistics,
            .direct => |session| (tenure.held(session) orelse return null).statistics,
            .lockstep => |pair| pair.statistics(),
        };
    }

    pub fn setStatistics(self: *Execution, value: ?*Statistics) void {
        switch (self.engine() orelse return) {
            inline else => |session| session.setStatistics(value),
        }
    }

    pub fn isTerminal(self: *Execution) bool {
        return switch (self.engine() orelse return false) {
            inline else => |session| session.isTerminal(),
        };
    }

    pub fn observe(self: *Execution) Error!Observation {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.observe(),
        };
    }

    pub fn run(self: *Execution, quantum: ?u64) Error!Observation {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.run(quantum),
        };
    }

    pub fn step(self: *Execution) Error!void {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.step(),
        };
    }

    pub fn resumeYield(self: *Execution) Error!void {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.resumeYield(),
        };
    }

    pub fn cancel(self: *Execution, reason: protocol.Reason) Error!void {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.cancel(reason),
        };
    }

    pub fn answer(self: *Execution, input: []const u8) Error!void {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.answer(input),
        };
    }

    pub fn answerExpected(self: *Execution, input: []const u8, expected: ExpectedReply) Error!void {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.answerExpected(input, expected),
        };
    }

    pub fn pendingBinding(
        self: *Execution,
        allocator: std.mem.Allocator,
        materialize: bool,
    ) Error!core.Pending {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.pendingBinding(allocator, materialize),
        };
    }

    pub fn pendingRequest(self: *Execution, allocator: std.mem.Allocator) Error!core.Pending {
        return self.pendingBinding(allocator, true);
    }

    pub fn checkpoint(self: *Execution, allocator: std.mem.Allocator) Error![]u8 {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.checkpoint(allocator),
        };
    }

    pub fn bytes(self: *Execution, value: *const g.Value) Error![]const u8 {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.bytes(value),
        };
    }

    pub fn terminalExit(self: *Execution) Error!g.Exit {
        return switch (self.engine() orelse return error.InvalidState) {
            inline else => |session| session.terminalExit(),
        };
    }
};
