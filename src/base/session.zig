//! Restricted BPI3 executor. Only ordinary data, direct calls, and the
//! explicitly bound environmental bridge are executable here. Guest control
//! is data consumed by the authored core, never dispatched to native modules.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const p = data.program;
const ir = data.activation;
const g = data.graph;
const heap = @import("../interpreter_v2/store.zig");
const bindings = @import("../interpreter_v2/activation_frames.zig");
const read = @import("../interpreter_v2/operands.zig").read;
const profile = @import("profile.zig");
const ops = @import("ops.zig");
const Values = @import("../interpreter_v2/values.zig").Values;
const ElementOffsets = @import("../interpreter_v2/element_offsets.zig").ElementOffsets;
const LiteralLease = @import("../interpreter_v2/literal.zig").Lease;
const projection = @import("../interpreter_v2/value_projection.zig");
const protocol = data.invocation;
pub const Prepared = @import("../interpreter_v2/prepared.zig").Prepared;
pub const Error = @import(
    "../interpreter_v2/runtime_types.zig",
).Error || bindings.Error || data.activation_ownership.Error || profile.Error;
pub const Test = if (builtin.is_test) struct {
    pub threadlocal var measured_lengths: u64 = 0;
} else void;
pub const Observation = union(enum) {
    progressed,
    yielded,
    requested: struct { effect: p.Id, payload: g.Value },
    completed: g.Value,
    failed: g.Value,
};
pub const Pending = struct {
    allocator: std.mem.Allocator,
    state: []u8,
    request: protocol.Request,
    pub fn deinit(self: *Pending) void {
        self.allocator.free(self.state);
        self.allocator.free(self.request.binding.semantic_identity);
        self.allocator.free(self.request.binding.payload_schema);
        self.allocator.free(self.request.binding.resume_schema);
        self.allocator.free(self.request.binding.payload);
        self.* = undefined;
    }
};
pub const Counter = struct { functions: []const p.Id, count: *u64 };
pub const Reply = struct { pending: p.Id, effect: p.Id, bytes: []const u8 };

pub fn admitReply(
    allocator: std.mem.Allocator,
    program: ir.Program,
    facts: data.admission.SchemaFacts,
    reply: Reply,
) Error!p.Literal {
    if (reply.pending != reply.effect) return error.InvalidBridge;
    const effect = program.effects[@intCast(reply.effect)];
    const literal: p.Literal = .{ .schema = effect.result, .bytes = reply.bytes };
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    try data.admission.value(scratch.allocator(), program.schemas, facts, literal);
    return literal;
}

pub const Session = struct {
    pub const ExecutionError = Error;
    allocator: std.mem.Allocator,
    program: ir.Program,
    program_identity: [32]u8,
    literals: ?LiteralLease = null,
    literal_role: usize = 0,
    prepared: Prepared,
    flow: data.program_image.Analysis,
    uses: data.traits.Facts,
    value_facts: data.admission.SchemaFacts,
    store: heap.Store,
    offsets: ElementOffsets,
    frames: bindings.Frames,
    roots: g.Roots = .{},
    status: g.Status = .active,
    terminal: ?g.NodeRef = null,
    poisoned: bool = false,
    transitions: u64 = 0,
    collection_remaining: usize = 256,
    // Scratch contains no continuation state. Keep a small reusable block;
    // larger temporary operations still use the ordinary fallible allocator.
    step_scratch: std.heap.ArenaAllocator.State = .init,
    edge_values: std.ArrayList(g.Value) = .empty,
    statistics: ?*@import("../interpreter_v2/runtime_types.zig").Statistics = null,
    /// Optional observation of ordinary function entries and completed returns. This has no
    /// effect on control, values or grants and is never serialized.
    entry_counter: ?Counter = null,
    return_counter: ?Counter = null,

    pub const Transaction = struct {
        issuer: *Session,
        roots: g.Roots,
        status: g.Status,
        terminal: ?g.NodeRef,
        poisoned: bool,
        transitions: u64,
        collection_remaining: usize,

        pub fn commit(self: *Transaction) void {
            const session = self.issuer;
            session.store.commit();
            session.frames.commit();
            self.* = undefined;
        }
        pub fn rollback(self: *Transaction) void {
            const session = self.issuer;
            session.offsets.clear();
            session.frames.rollback(session.store.nodes.items.len);
            session.store.rollback();
            session.roots = self.roots;
            session.status = self.status;
            session.terminal = self.terminal;
            session.poisoned = self.poisoned;
            session.transitions = self.transitions;
            session.collection_remaining = self.collection_remaining;
            self.* = undefined;
        }
    };

    pub fn begin(self: *Session) Error!Transaction {
        if (self.poisoned or self.transacting()) return error.InvalidState;
        try self.store.begin();
        errdefer self.store.rollback();
        try self.frames.begin(self.store.nodes.items.len);
        return .{
            .issuer = self,
            .roots = self.roots,
            .status = self.status,
            .terminal = self.terminal,
            .poisoned = self.poisoned,
            .transitions = self.transitions,
            .collection_remaining = self.collection_remaining,
        };
    }

    pub fn transacting(self: *const Session) bool {
        return self.store.journal != null;
    }

    pub fn parked(self: *const Session) bool {
        return !self.poisoned and self.terminal == null and self.status == .parked;
    }

    pub fn request(self: *const Session) Error!@FieldType(g.Node, "pending") {
        const node = try self.store.get(self.roots.pending orelse return error.InvalidState);
        return if (node == .pending) node.pending else error.InvalidState;
    }

    pub fn observe(self: *Session) Error!Observation {
        if (self.poisoned) return error.InvalidState;
        if (self.terminal != null) return switch ((try self.terminalExit()).reason) {
            .normal => |value| .{ .completed = value },
            .failure => |value| .{ .failed = value },
            else => error.InvalidState,
        };
        return switch (self.status) {
            .active => .progressed,
            .yielded => .yielded,
            .parked => blk: {
                const pending = try self.request();
                break :blk .{ .requested = .{
                    .effect = pending.effect,
                    .payload = pending.payload,
                } };
            },
            .unwinding => error.InvalidState,
        };
    }

    pub fn run(self: *Session, quantum: ?u64) Error!Observation {
        var steps: u64 = 0;
        while (self.terminal == null and
            self.status == .active and (quantum == null or steps < quantum.?)) : (steps +|= 1)
            try self.step();
        return self.observe();
    }

    pub fn step(self: *Session) Error!void {
        if (self.poisoned or self.terminal != null or
            self.status != .active) return error.InvalidState;
        errdefer self.poisoned = true;
        const current = self.roots.current orelse return error.InvalidState;
        const control = (try self.store.get(current)).control;
        const code = self.program.blocks[@intCast(control.block)];
        var frame = try self.frames.getForUpdate(current.id);
        if (frame.position < code.instructions.len) {
            try self.executeInstruction(current, control, code, &frame);
        } else {
            try self.executeControl(current, control, code, &frame);
            if (code.terminator == .return_value) if (self.return_counter) |counter| {
                if (std.mem.indexOfScalar(
                    p.Id,
                    counter.functions,
                    code.function,
                ) != null) counter.count.* +|= 1;
            };
        }
        if (self.roots.current == null or self.roots.current.?.id != current.id)
            if (try self.store.get(current) == .control) try self.frames.remove(current.id);
        self.transitions +%= 1;
        if (self.statistics) |statistics| {
            statistics.transitions +|= 1;
            statistics.dispatches +|= 1;
        }
        self.collection_remaining -|= 1;
        if (self.terminal != null or self.status != .active or self.collection_remaining == 0) {
            try self.store.collectWith(self.roots, &self.frames);
            self.offsets.prune(self.store.blob_alive.items);
            // Amortize a complete graph/cache scan over its physical extent.
            // Quiescent boundaries still reclaim immediately. This private
            // cadence changes neither logical work nor checkpoint contents.
            self.collection_remaining = @max(
                256,
                self.store.nodes.items.len +| self.store.blobs.items.len +|
                    self.store.data_projections.count(),
            );
        }
    }

    fn executeInstruction(
        self: *Session,
        current: g.NodeRef,
        control: g.Control,
        code: ir.Block,
        frame: *bindings.Frame,
    ) Error!void {
        const op = code.instructions[frame.position];
        const layout = self.program.functions[@intCast(code.function)].layout.slots;
        const reader = try self.frames.slots.reader(frame.view);
        var temporary = self.step_scratch.promote(self.allocator);
        defer {
            _ = temporary.reset(.{ .retain_with_limit = 64 * 1024 });
            self.step_scratch = temporary.state;
        }
        var values = self.representation(temporary.allocator());
        const outcome = try ops.execute(&values, op, layout[@intCast(op.destination)], reader);
        if (self.store.statistics) |stats| switch (op.opcode) {
            .field => stats.base_field_evaluations +|= 1,
            .move => stats.base_move_slot_reads +|= 1,
            else => {},
        };
        switch (outcome) {
            .fault => |fault| try self.finishTerminal(.{ .reason = .{
                .failure = try values.constant(ops.failure(op, fault) orelse
                    return error.InvalidProgram),
            } }),
            .value => |value| {
                frame.position += 1;
                try self.frames.apply(
                    frame,
                    self.flow.facts.live[@intCast(control.block)][frame.position],
                    @as([]const p.Id, &.{op.destination}),
                    &.{value},
                );
                try self.frames.update(current.id, frame.*);
            },
        }
    }

    fn representation(self: *Session, allocator: std.mem.Allocator) Values {
        return .{
            .allocator = allocator,
            .schemas = self.program.schemas,
            .constants = self.program.constants,
            .prepared_literals = if (self.literals) |cache|
                cache.roles[self.literal_role]
            else
                null,
            .store = &self.store,
            .facts = self.value_facts,
            .traits = self.uses,
            .aggregate_storage = .structured,
            .offsets = &self.offsets,
        };
    }

    fn executeControl(
        self: *Session,
        current: g.NodeRef,
        saved: g.Control,
        code: ir.Block,
        frame: *bindings.Frame,
    ) Error!void {
        const reader = try self.frames.slots.reader(frame.view);
        var temporary = self.step_scratch.promote(self.allocator);
        defer {
            _ = temporary.reset(.{ .retain_with_limit = 64 * 1024 });
            self.step_scratch = temporary.state;
        }
        var values = self.representation(temporary.allocator());
        var control: Control = .{
            .session = self,
            .current = current,
            .saved = saved,
            .frame = frame,
            .scratch = temporary.allocator(),
        };
        try ops.transfer(&control, &values, self.program, code.terminator, reader);
    }

    const Control = struct {
        session: *Session,
        current: g.NodeRef,
        saved: g.Control,
        frame: *bindings.Frame,
        scratch: std.mem.Allocator,

        pub fn caller(self: *const Control) ?g.NodeRef {
            return self.saved.parent;
        }

        pub fn resumeCaller(self: *Control, parent: g.NodeRef, value: g.Value) Error!void {
            return self.session.resumeContinuation(parent, value);
        }

        pub fn complete(self: *Control, value: g.Value) Error!void {
            return self.session.finishTerminal(.{ .reason = .{ .normal = value } });
        }

        pub fn fail(self: *Control, value: g.Value) Error!void {
            return self.session.finishTerminal(.{ .reason = .{ .failure = value } });
        }

        pub fn jump(self: *Control, edge: ir.Edge, returned: ?g.Value) Error!void {
            return self.session.jump(self.current, self.saved, self.frame, edge, returned);
        }

        pub fn yielded(self: *Control) void {
            self.session.status = .yielded;
        }

        pub fn call(
            self: *Control,
            operation: @FieldType(ir.Terminator, "call"),
            slots: anytype,
            tail: bool,
        ) Error!void {
            const session = self.session;
            const arguments = try session.collectArguments(
                self.scratch,
                slots,
                operation.arguments,
            );
            return session.executeCall(
                self.current,
                self.saved,
                self.frame,
                operation,
                arguments,
                tail,
            );
        }

        pub fn perform(self: *Control, operation: ir.Perform, payload: g.Value) Error!void {
            return self.session.perform(self.current, self.saved, self.frame.*, operation, payload);
        }

        pub fn slotSchema(self: *const Control, slot: p.Id) p.Id {
            const program = self.session.program;
            const block = program.blocks[@intCast(self.saved.block)];
            return program.functions[@intCast(block.function)].layout.slots[@intCast(slot)];
        }

        pub fn consume(self: *Control, slot: p.Id, schema: p.Id) Error!void {
            if (!self.session.uses.copy[@intCast(schema)])
                try self.session.frames.clear(self.frame, slot);
        }

        pub fn scope(self: *Control, block: p.Id) Error!void {
            const custody = self.session.program.blocks[@intCast(block)].custody;
            return self.session.frames.scope(self.frame, custody);
        }

        pub fn bind(self: *Control, slot: p.Id, value: g.Value) Error!void {
            return self.session.frames.write(self.frame, slot, value);
        }
    };

    fn perform(
        self: *Session,
        current: g.NodeRef,
        saved: g.Control,
        frame: bindings.Frame,
        operation: ir.Perform,
        payload: g.Value,
    ) Error!void {
        const captured = try self.captureContinuation(
            current,
            saved,
            frame,
            operation.next,
        );
        self.roots.pending = try self.store.add(.{ .pending = .{
            .effect = operation.effect,
            .payload = payload,
            .continuation = captured,
            .source_block = saved.block,
        } });
        self.roots.current = null;
        self.status = .parked;
    }

    fn executeCall(
        self: *Session,
        current: g.NodeRef,
        saved: g.Control,
        frame: *bindings.Frame,
        call: @FieldType(ir.Terminator, "call"),
        arguments: []const g.Value,
        tail: bool,
    ) Error!void {
        if (tail and self.frames.canRestart(frame.*, call.function)) {
            const entry = self.program.functions[@intCast(call.function)].entry;
            try self.frames.restart(
                frame,
                call.function,
                self.flow.facts.live[@intCast(entry)][0],
                arguments,
            );
            var changed = saved;
            changed.block = entry;
            try self.store.replace(current, .{ .control = changed });
            try self.frames.update(current.id, frame.*);
            return;
        }
        const parent = if (tail) saved.parent else try self.captureContinuation(
            current,
            saved,
            frame.*,
            call.next,
        );
        try self.enter(call.function, arguments, parent, null, null);
    }

    pub fn initImage(
        allocator: std.mem.Allocator,
        image: []const u8,
        arguments: []const u8,
        bridge: profile.Bridge,
    ) Error!Session {
        var prepared = try Prepared.init(allocator, image);
        defer prepared.deinit();
        return start(allocator, &prepared, arguments, bridge);
    }

    pub fn start(
        allocator: std.mem.Allocator,
        prepared: *const Prepared,
        arguments: []const u8,
        bridge: profile.Bridge,
    ) Error!Session {
        var result = try empty(allocator, prepared, bridge);
        errdefer result.deinit();
        try result.initialize(arguments);
        return result;
    }

    fn empty(
        allocator: std.mem.Allocator,
        prepared: *const Prepared,
        bridge: profile.Bridge,
    ) Error!Session {
        var lease = try prepared.clone();
        errdefer lease.deinit();
        const core = try @import("../interpreter_v2/prepared.zig").live(&lease);
        _ = try profile.check(core.admitted(), bridge);
        var flow = try core.admitted().analysis(allocator);
        errdefer flow.deinit();
        const program = core.admitted().program();
        const frames = try bindings.Frames.init(
            allocator,
            flow.facts.pool,
            try @import("../interpreter_v2/prepared.zig").frameLayouts(&lease),
        );
        return .{
            .allocator = allocator,
            .prepared = lease,
            .program = program,
            .program_identity = core.admitted().identity(),
            .flow = flow,
            .uses = core.admitted().traits(),
            .value_facts = core.admitted().schemaFacts(),
            .frames = frames,
            .store = .{ .allocator = allocator },
            .offsets = .{ .allocator = allocator },
        };
    }

    pub fn restoreImage(
        allocator: std.mem.Allocator,
        image: []const u8,
        checkpoint_bytes: []const u8,
        bridge: profile.Bridge,
    ) Error!Session {
        var prepared = try Prepared.init(allocator, image);
        defer prepared.deinit();
        return restore(allocator, &prepared, checkpoint_bytes, bridge);
    }

    pub fn restore(
        allocator: std.mem.Allocator,
        prepared: *const Prepared,
        checkpoint_bytes: []const u8,
        bridge: profile.Bridge,
    ) Error!Session {
        var result = try empty(allocator, prepared, bridge);
        errdefer result.deinit();
        var incoming = try data.state_image.decodeGraph(allocator, checkpoint_bytes);
        var transferred = false;
        defer if (!transferred) incoming.deinit();
        const state = incoming.state;
        try data.state_admission.validateAdmitted(allocator, try result.prepared.admitted(), state);
        if (state.status == .unwinding or
            state.status == .cancelled or state.roots.evidence != null) return error.InvalidState;
        for (state.nodes) |node| switch (node.record) {
            .control, .continuation, .aggregate, .pending => {},
            .exit => |value| switch (value.reason) {
                .normal, .failure => {},
                else => return error.InvalidState,
            },
            else => return error.InvalidState,
        };
        try result.store.importOwned(&incoming);
        transferred = true;
        for (state.nodes, 0..) |node, id| if (node.activation) |activation| {
            const block = switch (node.record) {
                .control => |control| control.block,
                .continuation => |saved| saved.source_block,
                else => unreachable, // Admitted shape.
            };
            try result.frames.restore(
                id,
                result.program.blocks[@intCast(block)].function,
                activation,
            );
        };
        result.roots = state.roots;
        if (@backingInt(state.status) < 4) {
            result.status = @fromBackingInt(@intCast(@backingInt(state.status)));
        } else {
            result.terminal = state.roots.exit;
        }
        return result;
    }

    pub fn bindLiterals(self: *Session, owner: ?LiteralLease, role: usize) void {
        const next = if (owner) |cache| cache.retain() else null;
        if (self.literals) |old| old.release();
        self.literals = next;
        self.literal_role = role;
    }

    pub fn deinit(self: *Session) void {
        if (self.literals) |owner| owner.release();
        var temporary = self.step_scratch.promote(self.allocator);
        temporary.deinit();
        self.edge_values.deinit(self.allocator);
        self.offsets.deinit();
        self.frames.deinit();
        self.store.deinit();
        self.flow.deinit();
        self.prepared.deinit();
        self.* = undefined;
    }

    pub fn checkpoint(self: *Session, allocator: std.mem.Allocator) Error![]u8 {
        return self.checkpointOn(self.allocator, allocator);
    }

    pub fn checkpointOn(
        self: *Session,
        working: std.mem.Allocator,
        allocator: std.mem.Allocator,
    ) Error![]u8 {
        return (try self.serializeOn(working, .{ .allocate = allocator }, null)).bytes.?;
    }

    pub fn checkpointDigest(self: *Session) Error![32]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        _ = try self.serializeOn(self.allocator, .none, &hasher);
        return hasher.finalResult();
    }

    pub fn serializeCheckpoint(
        self: *Session,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        return self.serializeOn(self.allocator, destination, hasher);
    }

    fn serializeOn(
        self: *Session,
        working: std.mem.Allocator,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        if (self.poisoned) return error.InvalidState;
        if (self.statistics) |statistics| statistics.state_projections +|= 1;
        return self.serializeReached(working, destination, hasher);
    }

    pub fn stateLength(self: *Session) Error!u64 {
        if (self.poisoned) return error.InvalidState;
        if (builtin.is_test) Test.measured_lengths += 1;
        return (try self.serializeReached(self.allocator, .none, null)).length;
    }

    fn serializeReached(
        self: *Session,
        working: std.mem.Allocator,
        destination: data.state_image.Destination,
        hasher: ?*std.crypto.hash.sha2.Sha256,
    ) Error!data.state_image.Serialization {
        var scratch = std.heap.ArenaAllocator.init(working);
        defer scratch.deinit();
        var reached = try self.reachable(scratch.allocator(), working);
        defer reached.deinit();
        return data.state_image.serialize(working, reached.state, destination, hasher);
    }

    pub fn reachable(
        self: *Session,
        arena: std.mem.Allocator,
        transient: std.mem.Allocator,
    ) Error!projection.Reachable {
        var status: data.process_state.Status = @fromBackingInt(@intCast(@backingInt(self.status)));
        if (self.terminal != null) {
            status = switch ((try self.terminalExit()).reason) {
                .normal => .completed,
                .failure => .failed,
                else => return error.InvalidState,
            };
        }
        return projection.projectReachable(
            arena,
            transient,
            self.program.schemas,
            self.value_facts.exportable,
            &self.store,
            &self.frames,
            .{
                .program_identity = self.program_identity,
                .status = status,
                .roots = self.roots,
                .nodes = &.{},
            },
        );
    }

    pub fn terminalExit(self: *const Session) Error!g.Exit {
        const node = try self.store.get(self.terminal orelse return error.InvalidState);
        return switch (node) {
            .exit => |exit| exit,
            else => error.InvalidState,
        };
    }

    fn finishTerminal(self: *Session, reason: g.Exit) Error!void {
        const exit = try self.store.add(.{ .exit = reason });
        self.roots = .{ .exit = exit };
        self.terminal = exit;
    }

    fn initialize(self: *Session, input: []const u8) Error!void {
        var temporary = std.heap.ArenaAllocator.init(self.allocator);
        defer temporary.deinit();
        const scratch = temporary.allocator();
        const values = try self.store.importArguments(try self.prepared.admitted(), input, scratch);
        try self.enter(self.program.roots.entry, values, null, null, null);
        try self.store.compactImported();
    }

    pub fn bytes(self: *Session, value: *const g.Value) Error![]const u8 {
        return self.representation(self.allocator).bytes(value);
    }

    pub fn resumeYield(self: *Session) Error!void {
        if (self.poisoned or self.status != .yielded) return error.InvalidState;
        self.status = .active;
    }

    pub fn pendingRequest(self: *Session, allocator: std.mem.Allocator) Error!Pending {
        return self.pendingBinding(allocator, true);
    }

    pub fn pendingBinding(
        self: *Session,
        allocator: std.mem.Allocator,
        materialize: bool,
    ) Error!Pending {
        if (!self.parked()) return error.InvalidState;
        if (self.statistics) |statistics| statistics.pending_bindings +|= 1;
        const operation = try self.request();
        const effect = self.program.effects[@intCast(operation.effect)];
        var hasher = protocol.stateDigestHasher();
        const serialized = try self.serializeCheckpoint(
            if (materialize) .{ .allocate = allocator } else .none,
            &hasher,
        );
        const state: []u8 = serialized.bytes orelse &.{};
        errdefer allocator.free(state);
        const contract = try self.prepared.contract(operation.effect);
        const payload_schema = try allocator.dupe(u8, contract.payload);
        errdefer allocator.free(payload_schema);
        const resume_schema = try allocator.dupe(u8, contract.resume_value);
        errdefer allocator.free(resume_schema);
        const name = try allocator.dupe(u8, effect.identity);
        errdefer allocator.free(name);
        const payload = try allocator.dupe(u8, try self.bytes(&operation.payload));
        errdefer allocator.free(payload);
        return .{ .allocator = allocator, .state = state, .request = try protocol.request(.{
            .program_identity = self.program_identity,
            .pending_state_digest = hasher.finalResult(),
            .effect = operation.effect,
            .semantic_identity = name,
            .payload_schema = payload_schema,
            .resume_schema = resume_schema,
            .payload = payload,
        }) };
    }

    pub fn answer(self: *Session, input: []const u8) Error!void {
        var expected = try self.pendingBinding(self.allocator, false);
        defer expected.deinit();
        var response = try data.invocation.decode(data.invocation.Result, self.allocator, input);
        defer response.deinit();
        if (self.statistics) |statistics| statistics.expected_binding_checks +|= 1;
        const identity = response.value.request_identity;
        if (!std.mem.eql(u8, &expected.request.request_identity, &identity))
            return error.InvalidResult;
        const effect = (try self.request()).effect;
        return self.replyBridge(self.program_identity, effect, response.value.value);
    }

    /// Closed, in-process framing under exclusive base ownership. The caller
    /// binds the selected image and exact environmental effect. This consumes
    /// the current private request; it is not a guest ERS3 or a transfer token.
    /// Portable/remote replies continue through answer() and its state digest.
    pub fn replyBridge(
        self: *Session,
        image: [32]u8,
        effect_id: p.Id,
        bytes_value: []const u8,
    ) Error!void {
        if (!std.mem.eql(u8, &image, &self.program_identity)) return error.InvalidBridge;
        if (!self.parked()) return error.InvalidState;
        const pending = try self.request();
        const literal = try admitReply(self.allocator, self.program, self.value_facts, .{
            .pending = pending.effect,
            .effect = effect_id,
            .bytes = bytes_value,
        });
        errdefer self.poisoned = true;
        const value = try self.store.literal(self.program.schemas, literal);
        try self.resumeContinuation(pending.continuation, value);
        self.roots.pending = null;
        self.status = .active;
    }

    fn collectArguments(
        _: *Session,
        allocator: std.mem.Allocator,
        reader: anytype,
        operands: []const p.Id,
    ) Error![]g.Value {
        const values = try allocator.alloc(g.Value, operands.len);
        for (values, operands) |*value, slot| value.* = try read(reader, slot);
        return values;
    }

    fn enter(
        self: *Session,
        function: p.Id,
        args: []const g.Value,
        parent: ?g.NodeRef,
        evidence: ?g.NodeRef,
        region: ?g.NodeRef,
    ) Error!void {
        const target = self.program.functions[@intCast(function)];
        if (target.inputs.len != args.len) return error.InvalidState;
        const record: g.Node = .{ .control = .{
            .block = target.entry,
            .parent = parent,
            .evidence = evidence,
            .region = region,
        } };
        // A retained caller has already become a continuation. An active
        // control has one custodian and can receive the completed new frame.
        const reuse = if (self.roots.current) |current|
            if (try self.store.get(current) == .control) current else null
        else
            null;
        const control = reuse orelse try self.store.add(record);
        var frame = try self.frames.create(function);
        errdefer self.frames.releaseFrame(frame);
        try self.frames.apply(
            &frame,
            self.flow.facts.live[@intCast(target.entry)][0],
            target.inputs,
            args,
        );
        if (reuse != null) {
            const previous = try self.frames.get(control.id);
            try self.store.replace(control, record);
            try self.frames.update(control.id, frame);
            self.frames.releaseFrame(previous);
        } else try self.frames.put(control.id, frame);
        self.roots.current = control;
        self.roots.evidence = evidence;
        if (self.entry_counter) |counter| {
            if (std.mem.indexOfScalar(
                p.Id,
                counter.functions,
                function,
            ) != null) counter.count.* +|= 1;
        }
    }

    fn captureContinuation(
        self: *Session,
        current: g.NodeRef,
        control: g.Control,
        original: bindings.Frame,
        edge: ir.Edge,
    ) Error!g.NodeRef {
        var frame = original;
        const facts = self.flow.facts;
        try self.frames.prune(&frame, try ops.retained(facts.pool, facts.live, edge));
        try self.store.replace(current, .{ .continuation = .{
            .source_block = control.block,
            .parent = control.parent,
            .evidence = control.evidence,
            .region = control.region,
        } });
        try self.frames.update(current.id, frame);
        return current;
    }

    fn assignEdge(
        self: *Session,
        frame: *bindings.Frame,
        next: ir.Edge,
        returned: ?g.Value,
    ) Error!void {
        try self.edge_values.resize(self.allocator, next.assignments.len);
        const values = self.edge_values.items;
        const live = self.flow.facts.live[@intCast(next.block)][0];
        for (values, next.assignments) |*value, assignment| {
            if (!self.flow.facts.pool.contains(live, assignment.destination)) continue;
            value.* = switch (assignment.source) {
                .slot => |slot| try self.frames.slots.get(frame.view, @intCast(slot)),
                .returned => returned orelse return error.InvalidState,
            };
        }
        const block = self.program.blocks[@intCast(next.block)];
        const layout = self.program.functions[@intCast(block.function)].layout.slots;
        for (next.assignments) |assignment| if (assignment.source == .slot) {
            const slot = assignment.source.slot;
            if (!self.uses.copy[
                @intCast(
                    layout[
                        @intCast(
                            slot,
                        )
                    ],
                )
            ]) try self.frames.clear(frame, slot);
        };
        try self.frames.scope(frame, block.custody);
        try self.frames.apply(frame, live, next.assignments, values);
        frame.position = 0;
    }

    fn jump(
        self: *Session,
        current: g.NodeRef,
        control: g.Control,
        frame: *bindings.Frame,
        next: ir.Edge,
        returned: ?g.Value,
    ) Error!void {
        try self.assignEdge(frame, next, returned);
        var changed = control;
        changed.block = next.block;
        try self.store.replace(current, .{ .control = changed });
        try self.frames.update(current.id, frame.*);
    }

    pub fn resumeContinuation(self: *Session, reference: g.NodeRef, value: g.Value) Error!void {
        const saved = (try self.store.get(reference)).continuation;
        const next = ops.continuation(
            self.program.blocks[@intCast(saved.source_block)].terminator,
        ).?;
        // Consume the existing continuation, keeping its frame custody.
        // Multi-shot activation reaches this path only after cloning its capture.
        const current = reference;
        try self.store.replace(current, .{ .control = .{
            .block = next.block,
            .parent = saved.parent,
            .evidence = saved.evidence,
            .region = saved.region,
        } });
        var frame = try self.frames.getForUpdate(reference.id);
        try self.assignEdge(&frame, next, value);
        try self.frames.update(current.id, frame);
        self.roots.current = current;
        self.roots.evidence = saved.evidence;
    }
};
