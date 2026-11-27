//! Host framing for the authored service. This module executes no guest
//! instruction, handler, resumption, clone, or cleanup algorithm.
const std = @import("std");
const data = @import("horos_data");
const base = @import("../base/session.zig");
const preparation = @import("../interpreter_v2/prepared.zig");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const service = @import("service.zig");
const projection = @import("projection.zig");
const results = @import("results.zig");
const tenure = @import("../interpreter_v2/tenure.zig");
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

pub const Driver = struct {
    allocator: std.mem.Allocator,
    guest: preparation.Prepared,
    selected: trusted.Artifact,
    outer: base.Session,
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
    statistics: ?*@import("../interpreter_v2/runtime_types.zig").Statistics = null,
    tenure: tenure.Tenure,

    pub const Transaction = struct {
        issuer: *Driver,
        issuer_identity: tenure.Identity,
        outer: base.Session.Transaction,
        operation: ?Operation,
        command: []u8,
        last_cut: ?service.Cut,
        expected_reply: ?ExpectedReply,
        revision: u64,
        guest_revision: u64,
        closed: bool,
        tenure: tenure.Tenure,

        pub fn commit(self: *Transaction) void {
            const live = tenure.settled(self) orelse return;
            const owner = live.issuer;
            live.outer.commit();
            owner.allocator.free(live.command);
            owner.transaction_active = false;
            owner.releaseInitial();
            tenure.retire(live);
        }
        pub fn rollback(self: *Transaction) void {
            const live = tenure.settled(self) orelse return;
            const owner = live.issuer;
            live.outer.rollback();
            owner.allocator.free(owner.command);
            owner.command = live.command;
            owner.operation = live.operation;
            owner.last_cut = live.last_cut;
            owner.expected_reply = live.expected_reply;
            owner.revision = live.revision;
            owner.guest_revision = live.guest_revision;
            owner.closed = live.closed;
            owner.transaction_active = false;
            tenure.retire(live);
        }
    };

    /// The enclosing publication fence can include several private exchanges
    /// and output allocation. Journals retain only changed base storage.
    pub fn begin(self: *Driver) !Transaction {
        if (!self.tenure.advance()) return error.InvalidState;
        if (self.transaction_active) return error.InvalidState;
        const command = try self.allocator.dupe(u8, self.command);
        errdefer self.allocator.free(command);
        const outer = try self.outer.begin();
        self.transaction_active = true;
        return .{
            .issuer = self,
            .issuer_identity = self.tenure.identity(),
            .outer = outer,
            .operation = self.operation,
            .command = command,
            .last_cut = self.last_cut,
            .expected_reply = self.expected_reply,
            .revision = self.revision,
            .guest_revision = self.guest_revision,
            .closed = self.closed,
            .tenure = .issue(),
        };
    }

    pub fn start(
        a: std.mem.Allocator,
        guest: *const preparation.Prepared,
        selected: *const trusted.Artifact,
        initial: service.Initial,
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
        try admitInitial(a, admitted, initial);
        const program = if (artifact.hasProgramArgument(executed.bundle()))
            try projection.programBytes(
                a,
                admitted,
            )
        else
            null;
        defer if (program) |bytes| a.free(bytes);
        const input = try projection.encode(service.Initial, a, initial);
        errdefer a.free(input);
        const arguments = if (program) |bytes| try std.mem.concat(a, u8, &.{
            bytes,
            input,
        }) else try a.dupe(u8, input);
        defer a.free(arguments);
        return .{
            .allocator = a,
            .guest = lease,
            .selected = retained,
            .initial = input,
            .outer = try base.Session.start(a, executed.executable(), arguments, executed.bridge()),
            .tenure = .issue(),
        };
    }
    pub fn deinit(self: *Driver) void {
        if (!self.tenure.release()) return;
        self.allocator.free(self.command);
        self.allocator.free(self.initial);
        self.outer.deinit();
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
        if (!self.tenure.advance()) return error.InvalidState;
        if (self.closed or self.operation != null) return error.OperationInProgress;
        if (command == .advance and command.advance.control == .answer)
            try self.admitAnswer(command.advance.control.answer);
        const revision = try std.math.add(u64, self.revision, 1);
        const bytes = try projection.encode(service.Command, self.allocator, command);
        errdefer self.allocator.free(bytes);
        var transaction: ?base.Session.Transaction = if (self.transaction_active)
            null
        else
            try self.outer.begin();
        errdefer if (transaction) |*active| active.rollback();
        try self.outer.replyBridge((try runtime(self)).program().identity(), 0, bytes);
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

    /// The budget counts base transitions. It is never reported as guest work.
    pub fn pump(self: *Driver, budget: ?u64) !Pump {
        if (!self.tenure.advance()) return error.InvalidState;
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
        const result = try self.outer.run(budget);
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
                    self.outer.program.effects[0].identity,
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

    pub fn exchange(self: *Driver, command: service.Command) !Event {
        try self.submit(command);
        return switch (try self.pump(null)) {
            .event => |event| event,
            else => error.InvalidServiceEvent,
        };
    }

    /// Demanded reconstruction, never a complete shadow on each guest step.
    pub fn checkpoint(self: *Driver, a: std.mem.Allocator) ![]u8 {
        if (!self.tenure.advance()) return error.InvalidState;
        var canonical = try self.projectState();
        defer canonical.deinit();
        return data.state_image.emitWith(self.allocator, canonical.state, a);
    }

    fn projectState(self: *Driver) !data.state_image.Owned {
        if (self.operation != null) return error.GuestCutUnavailable;
        return @import("realization.zig").guestCut(
            self.allocator,
            &self.outer,
            try runtime(self),
            try self.guest.admitted(),
        );
    }

    pub fn pendingBinding(self: *Driver, a: std.mem.Allocator, materialize: bool) !base.Pending {
        if (!self.tenure.advance()) return error.InvalidState;
        if (self.statistics) |statistics| {
            statistics.state_projections +|= 1;
            statistics.pending_bindings +|= 1;
        }
        var projected = try self.projectState();
        defer projected.deinit();
        return self.pendingFromState(a, projected.state, materialize);
    }

    pub fn prepareProjectedReply(self: *Driver) !void {
        if (!self.tenure.advance()) return error.InvalidState;
        if (self.closed or self.operation != null or self.last_cut == null or
            self.last_cut.?.status != .parked) return error.InvalidState;
        const actual = try self.outer.observe();
        if (actual != .requested or actual.requested.effect != 0 or !std.mem.eql(
            u8,
            self.outer.program.effects[0].identity,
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
        return .{ .allocator = a, .state = state, .request = request, .tenure = .issue() };
    }

    fn currentExpected(self: *Driver) !ExpectedReply {
        if (self.closed or self.last_cut == null or
            self.last_cut.?.status != .parked) return error.InvalidState;
        if (self.expected_reply) |expected| return expected;
        var pending = try self.pendingBinding(self.allocator, false);
        defer pending.deinit();
        return ExpectedReply.fromRequest(pending.request);
    }

    fn admitAnswer(self: *Driver, bytes: []const u8) !void {
        const expected = try self.currentExpected();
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
        if (!self.tenure.advance()) return error.InvalidState;
        if (self.operation != null) return error.OperationInProgress;
        try self.replyExpected(bytes, try self.currentExpected(), quantum);
    }

    pub fn replyExpected(
        self: *Driver,
        bytes: []const u8,
        expected: ExpectedReply,
        quantum: u64,
    ) !void {
        if (!self.tenure.advance()) return error.InvalidState;
        if (self.operation != null) return error.OperationInProgress;
        var response = try protocol.decode(protocol.Result, self.allocator, bytes);
        defer response.deinit();
        if (self.statistics) |statistics| statistics.expected_binding_checks +|= 1;
        const actual = try self.currentExpected();
        if (!std.meta.eql(actual, expected)) return error.InvalidResult;
        if (!std.mem.eql(
            u8,
            &response.value.request_identity,
            &expected.identity,
        )) return error.InvalidResult;
        try self.submit(.{ .advance = .{
            .control = .{ .answer = response.value.value },
            .quantum = quantum,
        } });
    }
};

pub fn runtime(execution: *const Driver) trusted.Error!trusted.View {
    const live = tenure.held(execution) orelse return error.InvalidState;
    return trusted.view(&live.selected);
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
