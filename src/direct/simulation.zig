// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const core = @import("../semantic/session.zig");
const artifact = @import("../semantic/artifact.zig");
const trusted = @import("../semantic/trusted.zig");
const Handle = trusted.Artifact;
const contract = @import("../boundary/host.zig");
const Host = contract.Host;
const capsules = @import("../semantic/capsule.zig");
const residents = @import("../interpreter_v2/resident.zig");
const runtime_types = @import("../interpreter_v2/runtime_types.zig");
const workloads = @import("../semantic_workloads.zig");
const RuntimeCompiler = @import("../semantic/runtime_compiler.zig");
const RecoveryCompiler = @import("../semantic/recovery_compiler.zig");
const direct = @import("session.zig");
const qualification = @import("qualification.zig");
const certification = @import("certification.zig");
const fuzz = @import("fuzz.zig");
const Resident = residents.Resident;
const Statistics = runtime_types.Statistics;
const Realization = core.Realization;

const semantics = "docs/executable-semantics.md#direct-realization: ";
const kernel = "docs/kernel-abi.md#exports-and-buffers: ";
const tiger = "docs/tiger-style.md#work-allocation-and-control-flow: ";
const boundary = "docs/executable-semantics.md#ownership-boundary: ";

pub const Law = enum {
    agreement,
    admission,
    resource,
    release,
    fence,
    certification,
    fallback,
    statistics,
    element_index,
    cost,
    slot,
    ancestry,
    label,
    transaction,
    handle,

    pub fn source(law: Law) []const u8 {
        return switch (law) {
            .agreement => semantics ++ "requests, outcomes and rejection names follow the core",
            .admission => semantics ++ "only the pinned core starts, restores or resumes direct",
            .resource => semantics ++ "a resource failure is that failure and latches nothing",
            .release => tiger ++ "retained state has one owner that releases it once",
            .fence => semantics ++ "a fenced resident refuses every operation but abandonFenced",
            .certification => semantics ++ "certify replays the resident's own segment and fences",
            .fallback => semantics ++ "a fallback reports the last cut as a core resident does",
            .statistics => semantics ++ "lockstep counts every counter but storage as the core",
            .element_index => semantics ++ "ElementOffsets holds one list per live container",
            .cost => semantics ++ "checkpoints and control never re-derive schema facts",
            .slot => kernel ++ "close releases only a terminal resident, abandon only a fenced one",
            .ancestry => semantics ++ "ancestry is judged by the artifacts' executed identities",
            .label => semantics ++ "a public entry point reads an artifact through its core",
            .transaction => semantics ++ "an open transaction pins its execution's realization",
            .handle => boundary ++ "a handle naming no live object is refused and changes nothing",
        };
    }
};

pub const Violation = struct {
    law: Law,
    event: usize,
    detail: []const u8,
    reference: ?anyerror = null,
    subject: ?anyerror = null,
};

pub const Interpreter = enum(u8) { qualified, rewritten, forged };
pub const Root = enum(u8) { packaged, rewritten };
pub const Label = enum(u8) { packaged, rewritten, derived };
pub const Preparation = enum(u8) { image, guest, guest_runtime };
pub const Control = enum(u8) {
    none,
    resume_yield,
    cancel_text,
    cancel_bytes,
    reply,
    misbound,
    malformed,
};
pub const Publish = struct { control: Control, value: u64, quantum: ?u64 };
pub const Exhaust = struct { publish: Publish, offset: u32 };
pub const Restore = struct { realization: Realization, fraction: ?u16 };
pub const Forgery = enum(u8) { none, foreign_start, guest_work };
pub const Settle = enum(u8) { commit, rollback };
pub const Misuse = enum(u8) { stale, released, slot, serial, cross_type, foreign };
pub const Event = union(enum(u8)) {
    publish: Publish,
    exhaust: Exhaust,
    restore: Restore,
    observe,
    mark,
    certify: Forgery,
    capsule: Realization,
    fault,
    transact: Settle,
    misuse: Misuse,
};
pub const EventKind = std.meta.Tag(Event);

pub const Header = struct {
    seed: u64,
    interpreter: Interpreter,
    realization: Realization,
    cost_quantum: u64,
    root: Root,
    label: Label,
    preparation: Preparation,
};

pub const Trace = struct {
    header: Header,
    image: []const u8,
    wide: []const u8,
    arguments: []const u8,
    events: []const Event,
};

pub const Plan = union(enum) { seed: u64, trace: []const u8 };

pub const Report = struct {
    violation: ?Violation,
    trace: []u8,
    kinds: [kind_count]usize,
    unprojected: usize,
    preparation: Preparation,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        allocator.free(self.trace);
        self.* = undefined;
    }
};

pub const kind_count = @typeInfo(EventKind).@"enum".field_names.len;
const events_max = 48;
const cuts_max = 4096;
const containers_per_blob = 3;
const quanta = [_]?u64{ null, 0, 1, 1, 2, 3, 5, 17, 256 };
const cost_quanta = [_]u64{ 1, 3, 17, 64 };
const provenance: capsules.Provenance = .{
    .execution = @splat(31),
    .custody = @splat(32),
    .publication = null,
};

pub const Interpreters = struct {
    packaged: Handle,
    rewritten: Handle,
    derived: Handle,
    foreign: []u8,
    validations: [2]?bool = @splat(null),

    pub fn init(allocator: std.mem.Allocator) !Interpreters {
        const builtin = @import("packaged_runtime").bytes;
        var packaged = try Handle.init(allocator, builtin, artifact.digest(builtin));
        errdefer packaged.deinit();
        var rewritten = try rewrite(allocator);
        errdefer rewritten.deinit();
        var derived = try deriveFrom(allocator, &packaged);
        errdefer derived.deinit();
        return .{
            .packaged = packaged,
            .rewritten = rewritten,
            .derived = derived,
            .foreign = try foreignCut(allocator),
        };
    }

    pub fn deinit(self: *Interpreters, allocator: std.mem.Allocator) void {
        allocator.free(self.foreign);
        self.derived.deinit();
        self.rewritten.deinit();
        self.packaged.deinit();
        self.* = undefined;
    }

    fn root(self: *const Interpreters, selected: Root) *const Handle {
        return switch (selected) {
            .packaged => &self.packaged,
            .rewritten => &self.rewritten,
        };
    }

    fn label(self: *const Interpreters, selected: Label) *const Handle {
        return switch (selected) {
            .packaged => &self.packaged,
            .rewritten => &self.rewritten,
            .derived => &self.derived,
        };
    }

    fn validates(
        self: *Interpreters,
        allocator: std.mem.Allocator,
        candidate: *const Handle,
        selected_root: Root,
    ) bool {
        const cached = &self.validations[@backingInt(selected_root)];
        if (cached.*) |valid| return valid;
        const valid = if (RuntimeCompiler.validateAgainst(
            allocator,
            &self.derived,
            candidate,
        )) |_| true else |_| false;
        cached.* = valid;
        return valid;
    }

    fn runtime(self: *const Interpreters, interpreter: Interpreter) *const Handle {
        return if (interpreter == .qualified) &self.packaged else &self.rewritten;
    }
};

fn relabel(executed: *const Handle) Handle {
    return .{ .sealed = executed.sealed };
}

fn executesItsLabels(allocator: std.mem.Allocator, handle: *const Handle) !bool {
    const view = try trusted.view(handle);
    const encoded = try view.encode(allocator);
    defer allocator.free(encoded);
    const executed = (try view.executable().admitted()).identity();
    if (encoded.len != view.encodedLength() or
        !std.mem.eql(u8, &view.identity(), &artifact.digest(encoded)) or
        !std.mem.eql(u8, &view.bundle().manifest.image, &executed) or
        !std.mem.eql(u8, &view.program().identity(), &executed)) return false;
    for (view.helpers(), 0..) |helper, index| {
        const helper_executed = (try view.helperExecutable(index).admitted()).identity();
        if (!std.mem.eql(u8, &helper.identity(), &helper_executed)) return false;
    }
    return true;
}

fn rewrite(allocator: std.mem.Allocator) !Handle {
    const bytes = try @import("../semantic/compiler.zig").compile(allocator, .{
        .horos_package = "rewritten-interpreter",
        .hooks = .{ .control = true },
    });
    defer allocator.free(bytes);
    return Handle.init(allocator, bytes, artifact.digest(bytes));
}

fn deriveFrom(allocator: std.mem.Allocator, root: *const Handle) !Handle {
    var exported = try RuntimeCompiler.exportSource(allocator, root);
    defer exported.deinit();
    const image = try workloads.image(allocator, .multi_shot);
    defer allocator.free(image);
    const guest = try data.program_image.Admitted.decode(allocator, image);
    defer guest.deinit();
    const bytes = try RuntimeCompiler.derive(allocator, root, guest, .{
        .selected = exported.value.selected.module,
        .steps = &.{},
    }, .{ .horos_package = (try root.bundle()).manifest.compiler.horos_package });
    defer allocator.free(bytes);
    return Handle.init(allocator, bytes, artifact.digest(bytes));
}

fn foreignCut(allocator: std.mem.Allocator) ![]u8 {
    const image = try workloads.image(allocator, .scalar);
    defer allocator.free(image);
    const input = try workloads.arguments(allocator, .scalar, 0);
    defer allocator.free(input);
    var session = try core.Session.initImage(allocator, image, input);
    defer session.deinit();
    return session.checkpoint(allocator);
}

const Fence = enum { diverged, mismatched };

fn refusal(fence: Fence) anyerror {
    return switch (fence) {
        .diverged => error.RealizationDiverged,
        .mismatched => error.CertificationFenced,
    };
}

const Last = struct {
    kind: Kind = .started,
    request: ?[]u8 = null,

    const Kind = enum { started, progressed, yielded, requested, terminal };
};

const Segment = struct {
    arena: std.heap.ArenaAllocator,
    start: []const u8,
    steps: std.ArrayList(certification.Step) = .empty,
    work: u64 = 0,
};

const Custody = struct {
    capsule: capsules.Reference,
    consumed: bool = false,

    fn claim(
        context: *anyopaque,
        actual: capsules.Reference,
        _: capsules.Record,
        _: capsules.Reference,
    ) anyerror!void {
        const self: *Custody = @ptrCast(@alignCast(context));
        if (self.consumed or !std.meta.eql(self.capsule, actual)) return error.UnauthorizedCapsule;
        self.consumed = true;
    }

    fn verifier(self: *Custody) capsules.Verifier {
        return .{ .context = self, .claim = claim };
    }
};

const Origin = union(enum) { arguments: []const u8, state: []const u8 };

const Attempt = struct {
    result: anyerror!residents.Publication,
    exhausted: ?anyerror = null,
};

const Simulator = struct {
    allocator: std.mem.Allocator,
    interpreters: *Interpreters,
    header: Header,
    image: []const u8,
    wide: []const u8,
    arguments: []const u8,
    recorded: ?[]const Event,
    random: std.Random,
    frontier: bool,
    cancel_at: ?u64 = null,
    driven: u64 = 0,
    subject_prepared: core.Prepared,
    oracle_prepared: core.Prepared,
    debug: std.heap.DebugAllocator(.{}),
    relocating: Relocating,
    failing: std.testing.FailingAllocator,
    subject: ?Resident = null,
    oracle: ?Resident = null,
    subject_statistics: Statistics = .{},
    oracle_statistics: Statistics = .{},
    fence: ?Fence = null,
    faulted: bool = false,
    stale: ?[]u8 = null,
    segment: ?Segment = null,
    last: Last = .{},
    events: std.ArrayList(Event) = .empty,
    kinds: [kind_count]usize = @splat(0),
    unprojected: usize = 0,
    violation: ?Violation = null,
    handles: ?Handles = null,

    fn init(self: *Simulator, allocator: std.mem.Allocator, input: Input) !void {
        var guest: ?core.Prepared.Guest = if (input.trace.header.preparation == .image)
            null
        else
            try core.Prepared.Guest.init(allocator, input.trace.image);
        defer if (guest) |*admitted| admitted.deinit();
        const shared = if (guest) |*admitted| admitted else null;
        var subject_prepared = try prepare(allocator, input.interpreters, input.trace, shared);
        errdefer subject_prepared.deinit();
        const runtime = input.interpreters.runtime(input.trace.header.interpreter);
        const image = input.trace.image;
        var oracle_prepared = try if (shared) |admitted|
            core.Prepared.initWithGuestAndRuntime(allocator, admitted, runtime)
        else
            core.Prepared.initWithRuntime(allocator, image, runtime);
        errdefer oracle_prepared.deinit();
        self.* = .{
            .allocator = allocator,
            .interpreters = input.interpreters,
            .header = input.trace.header,
            .image = input.trace.image,
            .wide = input.trace.wide,
            .arguments = input.trace.arguments,
            .recorded = input.recorded,
            .random = input.random,
            .frontier = input.frontier,
            .subject_prepared = subject_prepared,
            .oracle_prepared = oracle_prepared,
            .debug = .{ .backing_allocator = allocator },
            .relocating = undefined,
            .failing = undefined,
        };
        self.relocating = .{ .backing = self.debug.allocator() };
        self.failing = std.testing.FailingAllocator.init(self.relocating.allocator(), .{});
    }

    fn deinit(self: *Simulator) void {
        retire(&self.subject, self.allocator);
        retire(&self.oracle, self.allocator);
        self.dropSegment();
        if (self.stale) |bytes| self.allocator.free(bytes);
        if (self.last.request) |bytes| self.allocator.free(bytes);
        self.events.deinit(self.allocator);
        self.oracle_prepared.deinit();
        self.subject_prepared.deinit();
        if (self.handles) |*held| held.deinit();
        _ = self.debug.deinit();
        self.* = undefined;
    }

    fn violated(self: *Simulator, law: Law, detail: []const u8) error{LawViolated} {
        return self.violatedWith(law, detail, null, null);
    }

    fn violatedWith(
        self: *Simulator,
        law: Law,
        detail: []const u8,
        reference: ?anyerror,
        subject: ?anyerror,
    ) error{LawViolated} {
        if (self.violation == null) self.violation = .{
            .law = law,
            .event = self.events.items.len,
            .detail = detail,
            .reference = reference,
            .subject = subject,
        };
        return error.LawViolated;
    }

    fn detected(self: *Simulator, failure: anyerror) bool {
        if (failure != error.RealizationDiverged or !self.faulted) return false;
        self.fence = .diverged;
        self.dropSegment();
        return true;
    }

    fn qualified(self: *const Simulator) bool {
        return self.header.interpreter == .qualified;
    }

    fn simulate(self: *Simulator) !void {
        try self.exercise();
    }

    fn settle(self: *Simulator) !void {
        retire(&self.subject, self.allocator);
        retire(&self.oracle, self.allocator);
    }

    fn exercise(self: *Simulator) !void {
        try self.open();
        for (0..events_max) |index| {
            const event = self.next(index) orelse break;
            try self.events.append(self.allocator, event);
            self.kinds[@backingInt(std.meta.activeTag(event))] += 1;
            try self.apply(event);
        }
        try self.finish();
        try self.costLaw();
        try self.ancestryLaw();
    }

    fn next(self: *Simulator, index: usize) ?Event {
        if (self.recorded) |events| return if (index < events.len) events[index] else null;
        return self.choose();
    }

    fn apply(self: *Simulator, event: Event) !void {
        switch (event) {
            .publish => |selected| try self.publish(selected, null),
            .exhaust => |selected| try self.publish(selected.publish, selected.offset),
            .restore => |selected| try self.restore(selected),
            .observe => try self.observe(),
            .mark => try self.mark(),
            .certify => |forgery| try self.certify(forgery),
            .capsule => |selected| try self.capsule(selected),
            .fault => try self.fault(),
            .transact => |closing| try self.transact(closing),
            .misuse => |kind| try self.misuse(kind),
        }
    }

    fn open(self: *Simulator) !void {
        try self.labelLaw();
        if (self.subject_prepared.realization != constructed(self.header.preparation))
            return self.violated(.admission, "a constructor selected another realization");
        const oracle = self.debug.allocator();
        self.oracle = try Resident.start(oracle, &self.oracle_prepared, self.arguments);
        try self.oracle.?.setStatistics(&self.oracle_statistics);
        try self.enter(.{ .arguments = self.arguments }, self.header.realization, null);
    }

    fn construct(self: *Simulator, origin: Origin) !Resident {
        const allocator = self.failing.allocator();
        return switch (origin) {
            .arguments => |bytes| Resident.start(allocator, &self.subject_prepared, bytes),
            .state => |bytes| Resident.restore(allocator, &self.subject_prepared, bytes),
        };
    }

    fn enter(self: *Simulator, origin: Origin, selected: Realization, fraction: ?u16) !void {
        std.debug.assert(self.subject == null);
        self.subject_prepared.realization = selected;
        if (selected != .core and !self.qualified()) {
            const before = self.failing.alloc_index;
            var entered: ?Resident = self.construct(origin) catch |err| refused: {
                if (err != error.RealizationUnqualified)
                    return self.violated(.admission, "an unqualified entrance failed otherwise");
                break :refused null;
            };
            if (entered != null) {
                retire(&entered, self.allocator);
                return self.violated(.admission, "an unqualified interpreter entered direct");
            }
            if (self.failing.alloc_index != before)
                return self.violated(.admission, "a refused entrance allocated");
            self.subject_prepared.realization = .core;
        }
        if (fraction) |part| try self.exhaustEntrance(origin, part);
        self.subject = self.construct(origin) catch
            return self.violated(.agreement, "a qualified entrance was refused");
        const resident = &self.subject.?;
        if (try resident.realization() != self.subject_prepared.realization)
            return self.violated(.admission, "an entrance ran another realization");
        try resident.setStatistics(&self.subject_statistics);
        self.fence = null;
        self.faulted = false;
    }

    fn exhaustEntrance(self: *Simulator, origin: Origin, fraction: u16) !void {
        const before = self.failing.alloc_index;
        var counted: ?Resident = try self.construct(origin);
        const total = self.failing.alloc_index - before;
        retire(&counted, self.allocator);
        const offset = @as(u64, total) * fraction >> 16;
        self.failing.fail_index = self.failing.alloc_index + @as(usize, @intCast(offset));
        var exhausted: ?Resident = self.construct(origin) catch |err| failed: {
            self.failing.fail_index = std.math.maxInt(usize);
            if (err != error.OutOfMemory) return self.violatedWith(
                .resource,
                "an exhausted entrance failed otherwise",
                null,
                err,
            );
            break :failed null;
        };
        self.failing.fail_index = std.math.maxInt(usize);
        retire(&exhausted, self.allocator);
    }

    fn control(self: *Simulator, arena: std.mem.Allocator, event: Publish) !protocol.Control {
        return switch (event.control) {
            .none => .none,
            .resume_yield => .resume_yield,
            .cancel_text => .{ .cancel = .{ .text = "simulation" } },
            .cancel_bytes => .{ .cancel = .{ .bytes = &.{ 0, 255, 7 } } },
            .reply, .misbound, .malformed => .{ .reply = try self.reply(arena, event) },
        };
    }

    fn reply(self: *Simulator, arena: std.mem.Allocator, event: Publish) ![]u8 {
        var value: [8]u8 = undefined;
        std.mem.writeInt(u64, &value, event.value, .little);
        const request_bytes = self.last.request orelse
            return protocol.encodeOwned(protocol.Result, arena, .{
                .request_identity = @splat(0),
                .value = &value,
            });
        var request = try protocol.decode(protocol.Request, arena, request_bytes);
        defer request.deinit();
        const unit = std.mem.eql(u8, request.value.binding.semantic_identity, "fuzz/finalize");
        var identity = request.value.request_identity;
        if (event.control == .misbound) identity[0] ^= 1;
        const malformed = event.control == .malformed;
        const body: []const u8 = if (unit == malformed) &value else if (unit) &.{} else value[0..3];
        return protocol.encodeOwned(protocol.Result, arena, .{
            .request_identity = identity,
            .value = body,
        });
    }

    fn publish(self: *Simulator, event: Publish, offset: ?u32) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const selected = try self.control(scratch.allocator(), event);
        if (self.fence) |fence| return self.refusedByFence(
            self.subject.?.publish(.{ .encoded = self.allocator }, selected, .{}),
            fence,
        );
        try self.publishPair(selected, event.quantum, offset);
    }

    fn subjectPublish(
        self: *Simulator,
        selected: protocol.Control,
        options: residents.Publish,
        offset: ?u32,
    ) Attempt {
        const resident = &self.subject.?;
        const destination: residents.Destination = .{ .encoded = self.allocator };
        const first = offset orelse
            return .{ .result = resident.publish(destination, selected, options) };
        self.failing.fail_index = self.failing.alloc_index + first;
        const attempt = resident.publish(destination, selected, options);
        self.failing.fail_index = std.math.maxInt(usize);
        if (attempt) |_| return .{ .result = attempt } else |err| {
            if (err != error.OutOfMemory) return .{ .result = attempt, .exhausted = err };
        }
        return .{
            .result = resident.publish(destination, selected, options),
            .exhausted = error.OutOfMemory,
        };
    }

    fn publishPair(
        self: *Simulator,
        selected: protocol.Control,
        quantum: ?u64,
        offset: ?u32,
    ) !void {
        const options: residents.Publish = .{ .quantum = quantum };
        const lockstep = try self.subject.?.realization() == .lockstep;
        const subject_before = self.subject_statistics;
        const oracle_before = self.oracle_statistics;
        var expected = self.oracle.?.publish(.{ .encoded = self.allocator }, selected, options);
        defer if (expected) |*value| value.deinit() else |_| {};
        var attempt = self.subjectPublish(selected, options, offset);
        defer if (attempt.result) |*value| value.deinit() else |_| {};
        if (attempt.exhausted) |err| if (err != error.OutOfMemory and
            !(self.faulted and err == error.RealizationDiverged) and
            (if (expected) |_| true else |reference| reference != err))
            return self.violatedWith(
                .resource,
                "an exhausted publication failed otherwise",
                if (expected) |_| null else |reference| reference,
                err,
            );
        if (expected) |*published| try self.remember(published.outcome.encoded) else |_| {}
        if (!try self.agreed(expected, attempt.result)) return;
        const reference = if (expected) |*value| value else |_| return;
        const observed = if (attempt.result) |*value| value else |_| return;
        if (!std.mem.eql(u8, reference.outcome.encoded, observed.outcome.encoded) or
            reference.guest_work != observed.guest_work)
            return self.violated(.agreement, "a publication differed from the core");
        if (lockstep and attempt.exhausted == null and
            try self.subject.?.realization() == .lockstep)
            try self.countedAlike(subject_before, oracle_before);
        try self.indexed();
        try self.recordStep(selected, quantum, observed.guest_work);
        if (self.driven < (self.cancel_at orelse 0)) self.driven += reference.guest_work;
    }

    fn agreed(
        self: *Simulator,
        expected: anyerror!residents.Publication,
        observed: anyerror!residents.Publication,
    ) !bool {
        const expected_error: ?anyerror = if (expected) |_| null else |err| err;
        const observed_error: ?anyerror = if (observed) |_| null else |err| err;
        if (sameFailure(observed_error, error.RealizationDiverged)) {
            if (!self.detected(error.RealizationDiverged))
                return self.violated(.agreement, "lockstep diverged without a fault");
            return false;
        }
        if (expected_error == null and observed_error == null) return true;
        if (expected_error) |err| if (sameFailure(observed_error, err)) return false;
        return self.violatedWith(
            .agreement,
            "the subject and the core disagreed on a rejection",
            expected_error,
            observed_error,
        );
    }

    fn remember(self: *Simulator, outcome: []const u8) !void {
        var decoded = try protocol.decode(protocol.Outcome, self.allocator, outcome);
        defer decoded.deinit();
        if (self.last.request) |bytes| self.allocator.free(bytes);
        self.last = .{ .kind = switch (decoded.value) {
            .progressed, .needs_capacity => .progressed,
            .yielded => .yielded,
            .requested => .requested,
            .completed, .failed, .cancelled => .terminal,
        } };
        if (decoded.value == .requested)
            self.last.request = try self.allocator.dupe(u8, decoded.value.requested.request);
    }

    fn recordStep(
        self: *Simulator,
        selected: protocol.Control,
        quantum: ?u64,
        work: u64,
    ) !void {
        const segment = if (self.segment) |*held| held else return;
        const arena = segment.arena.allocator();
        const owned: protocol.Control = switch (selected) {
            .reply => |bytes| .{ .reply = try arena.dupe(u8, bytes) },
            .cancel => |reason| .{ .cancel = switch (reason) {
                .text => |text| .{ .text = try arena.dupe(u8, text) },
                .bytes => |bytes| .{ .bytes = try arena.dupe(u8, bytes) },
            } },
            else => selected,
        };
        try segment.steps.append(arena, .{ .control = owned, .quantum = quantum });
        segment.work += work;
    }

    fn countedAlike(self: *Simulator, subject_before: Statistics, oracle_before: Statistics) !void {
        inline for (@typeInfo(Statistics).@"struct".field_names) |name| {
            if (comptime @FieldType(Statistics, name) == u64) if (!sameDelta(
                @field(self.subject_statistics, name),
                @field(subject_before, name),
                @field(self.oracle_statistics, name),
                @field(oracle_before, name),
            )) return self.violated(.statistics, "lockstep counted " ++ name ++ " unlike the core");
        }
        const Snapshot = @FieldType(Statistics, "snapshot");
        inline for (@typeInfo(Snapshot).@"struct".field_names) |name| if (!sameDelta(
            @field(self.subject_statistics.snapshot, name),
            @field(subject_before.snapshot, name),
            @field(self.oracle_statistics.snapshot, name),
            @field(oracle_before.snapshot, name),
        )) return self.violated(.statistics, "lockstep counted snapshot " ++ name ++ " otherwise");
    }

    fn indexed(self: *Simulator) !void {
        if (self.fence != null) return;
        const resident = residents.simulation.execution(&self.subject.?);
        const session: *direct.Session = switch (resident.realized) {
            .core => return,
            .direct => |*selected| selected,
            .lockstep => |pair| &pair.candidate,
        };
        var blobs: usize = 0;
        for (session.store.blob_alive.items) |alive| blobs += @intFromBool(alive);
        if (session.offsets.positions.count() > blobs * containers_per_blob)
            return self.violated(.element_index, "the index outgrew the live containers");
    }

    fn refusedByFence(self: *Simulator, result: anytype, fence: Fence) !void {
        if (result) |value| {
            var owned = value;
            self.discard(&owned);
            return self.violated(.fence, "a fenced resident served an operation");
        } else |err| if (err != refusal(fence))
            return self.violated(.fence, "a fenced resident refused with another error");
    }

    fn discard(self: *Simulator, value: anytype) void {
        const T = @TypeOf(value.*);
        if (T == residents.Publication or T == residents.RuntimeObservation) {
            value.deinit();
        } else if (T == []u8) {
            self.allocator.free(value.*);
        } else if (T == residents.CapsuleReceipt) {
            value.deinit();
        }
    }

    fn cut(self: *Simulator) !?[]u8 {
        const expected = self.oracle.?.checkpoint(self.allocator);
        errdefer if (expected) |bytes| self.allocator.free(bytes) else |_| {};
        if (self.fence) |fence| {
            try self.refusedByFence(self.subject.?.checkpoint(self.allocator), fence);
            return expected catch null;
        }
        const observed = self.subject.?.checkpoint(self.allocator);
        defer if (observed) |bytes| self.allocator.free(bytes) else |_| {};
        const expected_error: ?anyerror = if (expected) |_| null else |err| err;
        const observed_error: ?anyerror = if (observed) |_| null else |err| err;
        if (observed_error) |err| if (self.detected(err)) return expected catch null;
        if (expected_error) |err| if (sameFailure(observed_error, err)) {
            if (runtime_types.resourceFailure(err) == null) self.unprojected += 1;
            return null;
        };
        if (expected_error != null or observed_error != null) return self.violatedWith(
            .agreement,
            "a checkpoint projection differed from the core",
            expected_error,
            observed_error,
        );
        const reference = if (expected) |bytes| bytes else |_| return null;
        const projected = if (observed) |bytes| bytes else |_| return null;
        if (!std.mem.eql(u8, reference, projected))
            return self.violated(.agreement, "a checkpoint differed from the core");
        return reference;
    }

    fn restore(self: *Simulator, event: Restore) !void {
        const saved = try self.cut() orelse return;
        defer self.allocator.free(saved);
        try self.releaseSubject();
        retire(&self.oracle, self.allocator);
        self.oracle = try Resident.restore(
            self.debug.allocator(),
            &self.oracle_prepared,
            saved,
        );
        try self.oracle.?.setStatistics(&self.oracle_statistics);
        try self.enter(.{ .state = saved }, event.realization, event.fraction);
        try self.keepStale(saved);
    }

    fn keepStale(self: *Simulator, saved: []const u8) !void {
        const owned = try self.allocator.dupe(u8, saved);
        if (self.stale) |bytes| self.allocator.free(bytes);
        self.stale = owned;
    }

    fn releaseSubject(self: *Simulator) !void {
        if (self.fence == null) return retire(&self.subject, self.allocator);
        if (self.subject.?.close()) |_| {
            self.subject = null;
            return self.violated(.slot, "close released a fenced resident");
        } else |_| {}
        self.subject.?.abandonFenced() catch {
            retire(&self.subject, self.allocator);
            return self.violated(.slot, "abandon refused a fenced resident");
        };
        self.subject = null;
    }

    fn observe(self: *Simulator) !void {
        if (self.fence) |fence| {
            try self.refusedByFence(self.subject.?.runtimeBinding(), fence);
            return self.refusedByFence(self.subject.?.runtimeObservation(self.allocator), fence);
        }
        const before = try self.subject.?.realization();
        var expected = try self.oracle.?.runtimeObservation(self.allocator);
        defer expected.deinit();
        const projectable = before != .direct or try self.oracleProjects();
        var observed = self.subject.?.runtimeObservation(self.allocator) catch |err| {
            if (err == error.UnprojectableCut and before == .direct) {
                if (!projectable) return;
                return self.violated(.fallback, "a direct resident refused a projectable cut");
            }
            if (self.detected(err)) return;
            return self.violated(.fallback, "a core-only operation failed where the core serves");
        };
        defer observed.deinit();
        if (!projectable)
            return self.violated(.fallback, "a direct resident served a cut no engine projects");
        const reference = expected.binding;
        const binding = observed.binding;
        if (!std.mem.eql(u8, expected.observation, observed.observation) or
            expected.guest_work != observed.guest_work or
            !std.meta.eql(reference.artifact, binding.artifact) or
            reference.guest_revision != binding.guest_revision or
            reference.generation != binding.generation)
            return self.violated(.fallback, "a fallback reported another cut than the core");
    }

    fn oracleProjects(self: *Simulator) !bool {
        const saved = self.oracle.?.checkpoint(self.allocator) catch |err| {
            if (runtime_types.resourceFailure(err)) |resource| return resource;
            return false;
        };
        self.allocator.free(saved);
        return true;
    }

    fn mark(self: *Simulator) !void {
        if (self.fence) |fence|
            return self.refusedByFence(self.subject.?.checkpoint(self.allocator), fence);
        const start = self.subject.?.checkpoint(self.allocator) catch |err| {
            if (runtime_types.resourceFailure(err)) |resource| return resource;
            _ = self.detected(err);
            return;
        };
        defer self.allocator.free(start);
        self.dropSegment();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const owned = try arena.allocator().dupe(u8, start);
        self.segment = .{ .arena = arena, .start = owned };
        try self.keepStale(start);
    }

    fn dropSegment(self: *Simulator) void {
        if (self.segment) |*segment| segment.arena.deinit();
        self.segment = null;
    }

    fn certify(self: *Simulator, forgery: Forgery) !void {
        const segment = if (self.segment) |*held| held else return;
        if (segment.steps.items.len == 0) return;
        if (self.fence) |fence| return self.refusedByFence(self.subject.?.certify(.{
            .start = segment.start,
            .steps = segment.steps.items,
            .end = segment.start,
        }), fence);
        const end = self.subject.?.checkpoint(self.allocator) catch |err| {
            if (runtime_types.resourceFailure(err)) |resource| return resource;
            _ = self.detected(err);
            return;
        };
        defer self.allocator.free(end);
        const work = if (forgery == .guest_work) segment.work + 1 else segment.work;
        const result = self.subject.?.certify(.{
            .start = if (forgery == .foreign_start) self.interpreters.foreign else segment.start,
            .steps = segment.steps.items,
            .end = end,
            .guest_work = work,
        });
        self.dropSegment();
        if (result) |_| {} else |err| if (self.detected(err)) return;
        return self.judge(result, forgery, work);
    }

    fn judge(
        self: *Simulator,
        result: anyerror!certification.Certificate,
        forgery: Forgery,
        work: u64,
    ) !void {
        if (!self.qualified()) {
            if (result) |_| {
                return self.violated(.admission, "an unqualified interpreter certified");
            } else |err| if (err != error.RealizationUnqualified)
                return self.violated(.certification, "an unqualified certify failed otherwise");
            return;
        }
        if (forgery == .none) {
            const certificate = result catch |err| return self.violatedWith(
                .certification,
                "a genuine segment did not certify",
                null,
                err,
            );
            if (certificate.guest_work != work)
                return self.violated(.certification, "a certificate reported other work");
            return;
        }
        if (result) |_| {
            return self.violated(.certification, "a forged segment certified");
        } else |err| if (err != error.CertificationMismatch)
            return self.violated(.certification, "a forged segment was refused without a mismatch");
        self.fence = .mismatched;
    }

    fn capsule(self: *Simulator, selected: Realization) !void {
        const allocator = self.debug.allocator();
        if (self.fence) |fence| return self.refusedByFence(
            self.subject.?.publishCapsule(allocator, .guest_cut, provenance),
            fence,
        );
        const oracle = &self.oracle.?;
        const expected = oracle.publishCapsule(allocator, .guest_cut, provenance) catch |err| {
            if (runtime_types.resourceFailure(err)) |resource| return resource;
            if (self.subject.?.publishCapsule(allocator, .guest_cut, provenance)) |published| {
                published.deinit();
                return self.violated(.agreement, "a capsule published where the core refused");
            } else |_| return;
        };
        defer expected.deinit();
        const subject = &self.subject.?;
        const observed = subject.publishCapsule(allocator, .guest_cut, provenance) catch |err| {
            if (self.detected(err)) return;
            const refused = "a capsule was refused where the core published";
            return self.violatedWith(.agreement, refused, null, err);
        };
        defer observed.deinit();
        try self.oracle.?.transferCapsule(expected, .guest_cut);
        self.oracle = null;
        try self.subject.?.transferCapsule(observed, .guest_cut);
        self.subject = null;
        var custody: Custody = .{ .capsule = capsules.reference(expected.bytes()) };
        self.oracle = try Resident.restoreCapsule(
            allocator,
            &self.oracle_prepared,
            expected.bytes(),
            custody.verifier(),
        );
        try self.oracle.?.setStatistics(&self.oracle_statistics);
        try self.resumeCapsule(observed.bytes(), selected);
    }

    fn resumeCapsule(self: *Simulator, bytes: []const u8, selected: Realization) !void {
        var custody: Custody = .{ .capsule = capsules.reference(bytes) };
        const allocator = self.failing.allocator();
        self.subject_prepared.realization = selected;
        if (selected != .core and !self.qualified()) {
            var entered: ?Resident = Resident.restoreCapsule(
                allocator,
                &self.subject_prepared,
                bytes,
                custody.verifier(),
            ) catch |err| refused: {
                if (err != error.RealizationUnqualified)
                    return self.violated(.admission, "an unqualified capsule failed otherwise");
                break :refused null;
            };
            if (entered != null) {
                retire(&entered, self.allocator);
                return self.violated(.admission, "an unqualified capsule resumed direct");
            }
            if (custody.consumed)
                return self.violated(.admission, "a refused capsule consumed its custody");
            self.subject_prepared.realization = .core;
        }
        self.subject = Resident.restoreCapsule(
            allocator,
            &self.subject_prepared,
            bytes,
            custody.verifier(),
        ) catch return self.violated(.agreement, "a qualified capsule entrance was refused");
        if (try self.subject.?.realization() != .core)
            return self.violated(.admission, "a capsule resumed off the core");
        try self.subject.?.setStatistics(&self.subject_statistics);
        self.fence = null;
        self.faulted = false;
    }

    fn misuse(self: *Simulator, kind: Misuse) !void {
        if (self.handles == null) self.handles = try Handles.init(self.allocator, self.image);
        const handles = &self.handles.?;
        try handles.arrange(self.allocator, self.image, self.arguments, kind);
        const before = try handles.states(self.allocator);
        defer for (before) |state| if (state) |bytes| self.allocator.free(bytes);
        if (handles.apply(self.allocator, self.arguments, kind)) |_| {
            return self.violated(.handle, "a handle that names no live object was accepted");
        } else |err| if (err != error.InvalidHandle) return self.violatedWith(
            .handle,
            "a handle that names no live object was refused otherwise",
            null,
            err,
        );
        if (!try handles.agrees(self.allocator, before))
            return self.violated(.handle, "a refused handle changed the live objects");
    }

    fn transact(self: *Simulator, closing: Settle) !void {
        if (self.fence != null) return;
        const subject = residents.simulation.execution(&self.subject.?);
        const oracle = residents.simulation.execution(&self.oracle.?);
        const before = try subject.realization();
        var opened = subject.begin() catch return;
        var reference = oracle.begin() catch |err| {
            opened.rollback();
            return self.violatedWith(.transaction, "the oracle refused a transaction", err, null);
        };
        if (subject.coreSession()) |_| {
            if (before != .core)
                return self.violated(.transaction, "a realization switched under a transaction");
        } else |err| if (before == .core or err != error.InvalidState) return self.violatedWith(
            .transaction,
            "a switch under a transaction failed otherwise",
            null,
            err,
        );
        if (try subject.realization() != before)
            return self.violated(.transaction, "an open transaction lost its realization");
        switch (closing) {
            .commit => {
                opened.commit();
                reference.commit();
            },
            .rollback => {
                opened.rollback();
                reference.rollback();
            },
        }
    }

    fn fault(self: *Simulator) !void {
        if (self.fence != null or self.faulted) return;
        const stale = self.stale orelse return;
        if (try self.subject.?.realization() != .lockstep) return;
        const pair = residents.simulation.execution(&self.subject.?).realized.lockstep;
        var replacement = direct.Session.restore(
            self.failing.allocator(),
            &self.subject_prepared,
            stale,
        ) catch |err| {
            if (runtime_types.resourceFailure(err)) |resource| return resource;
            return;
        };
        std.mem.swap(direct.Session, &pair.candidate, &replacement);
        replacement.deinit();
        self.faulted = true;
    }

    fn finish(self: *Simulator) !void {
        if (self.fence == null and self.last.kind != .terminal) {
            if (self.subject.?.abandonFenced()) |_| {
                self.subject = null;
                return self.violated(.slot, "abandon released an unfenced resident");
            } else |err| if (err != error.InvalidState)
                return self.violated(.slot, "abandon refused an unfenced resident otherwise");
            if (self.subject.?.close()) |_| {
                self.subject = null;
                return self.violated(.slot, "close released an unfinished resident");
            } else |err| if (err != error.UnfinishedSession)
                return self.violated(.slot, "close refused an unfinished resident otherwise");
            try self.drain();
        }
        if (self.fence != null) {
            try self.releaseSubject();
        } else {
            self.subject.?.close() catch
                return self.violated(.slot, "close refused a terminal resident");
            self.subject = null;
        }
        retire(&self.oracle, self.allocator);
        if (self.debug.detectLeaks() != 0)
            return self.violated(.release, "a released resident left allocations behind");
    }

    fn drain(self: *Simulator) !void {
        try self.publishPair(.{ .cancel = .{ .text = "finish" } }, null, null);
        for (0..cuts_max) |_| {
            if (self.fence != null or self.last.kind == .terminal) return;
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const next_control: Control = switch (self.last.kind) {
                .yielded => .resume_yield,
                .requested => .reply,
                else => .none,
            };
            const selected = try self.control(scratch.allocator(), .{
                .control = next_control,
                .value = 0,
                .quantum = null,
            });
            try self.publishPair(selected, null, null);
        }
        return error.UnboundedSimulation;
    }

    fn costLaw(self: *Simulator) !void {
        var narrow: CostRun = undefined;
        try narrow.init(self.allocator, self.image, self.arguments);
        defer narrow.deinit();
        var wide: CostRun = undefined;
        try wide.init(self.allocator, self.wide, self.arguments);
        defer wide.deinit();
        const quantum = self.header.cost_quantum;
        for (0..cuts_max) |_| {
            const expected = try narrow.advanced(quantum);
            const observed = try wide.advanced(quantum);
            if (expected.evaluation != observed.evaluation)
                return self.violated(.cost, "direct evaluation allocation grew with the catalog");
            if (expected.projection != observed.projection)
                return self.violated(.cost, "checkpoint projection allocation grew with catalog");
            if (expected.finished) return;
            try narrow.control();
            try wide.control();
        }
        return error.UnboundedSimulation;
    }

    fn ancestryLaw(self: *Simulator) !void {
        const header = self.header;
        const interpreters = self.interpreters;
        const root = interpreters.root(header.root);
        const candidate = relabel(root);
        const executed = try root.identity();
        var released = try root.clone();
        released.deinit();
        inline for (.{ RuntimeCompiler, RecoveryCompiler }) |Compiler| {
            const approved = try Compiler.approvedRootIdentity(&candidate);
            if (!std.mem.eql(u8, &approved, &executed))
                return self.violated(.ancestry, "the approved root followed a relabelled handle");
            const refused = Compiler.approvedRootIdentity(&released);
            if (refused) |_| {
                return self.violated(.ancestry, "a released artifact named an approved root");
            } else |err| if (err != error.InvalidState)
                return self.violated(.ancestry, "a released artifact was refused otherwise");
        }
        const parent = try interpreters.packaged.identity();
        const valid = interpreters.validates(self.allocator, &candidate, header.root);
        if (valid != std.mem.eql(u8, &executed, &parent))
            return self.violated(.ancestry, "a derivation validated against another root");
    }

    fn labelLaw(self: *Simulator) !void {
        const interpreters = self.interpreters;
        const handles = [_]*const Handle{
            &self.subject_prepared.runtime,
            &self.oracle_prepared.runtime,
            interpreters.root(self.header.root),
            interpreters.label(self.header.label),
        };
        for (handles) |handle| if (!try executesItsLabels(self.allocator, handle))
            return self.violated(.label, "an artifact's labels differ from the bytes it executes");
    }

    fn choose(self: *Simulator) ?Event {
        if (self.last.kind == .terminal) return null;
        const random = self.random;
        if (self.fence != null) return switch (random.uintLessThan(u8, 6)) {
            0, 1 => .{ .publish = self.nextPublish() },
            2 => .observe,
            else => .{ .restore = restoreEvent(random) },
        };
        return switch (random.uintLessThan(u8, 24)) {
            12, 13 => .{ .exhaust = .{
                .publish = self.nextPublish(),
                .offset = random.uintLessThan(u32, @as(u32, 1) << random.uintLessThan(u5, 12)),
            } },
            14, 15 => .{ .restore = restoreEvent(random) },
            16 => .observe,
            17, 18 => if (self.segment == null) .mark else .{ .certify = forgeryEvent(random) },
            19 => .{ .capsule = realizationEvent(random) },
            20, 21 => .fault,
            22 => .{ .transact = if (random.boolean()) .commit else .rollback },
            23 => .{ .misuse = misuseEvent(random) },
            else => .{ .publish = self.nextPublish() },
        };
    }

    fn nextPublish(self: *Simulator) Publish {
        const random = self.random;
        if (self.frontier) if (self.approach()) |event| return event;
        const quantum = quanta[random.uintLessThan(usize, quanta.len)];
        const selected: Control = switch (self.last.kind) {
            .started, .progressed, .terminal => if (random.uintLessThan(u8, 24) == 0)
                cancelEvent(random)
            else
                .none,
            .yielded => if (random.uintLessThan(u8, 8) == 0) cancelEvent(random) else .resume_yield,
            .requested => switch (random.uintLessThan(u8, 16)) {
                0 => .misbound,
                1 => .malformed,
                2, 3 => cancelEvent(random),
                else => .reply,
            },
        };
        return .{ .control = selected, .value = random.int(u64), .quantum = quantum };
    }

    fn approach(self: *Simulator) ?Publish {
        const random = self.random;
        const target = self.cancel_at orelse drawn: {
            self.cancel_at = random.uintLessThan(u64, frontier_transitions_max);
            break :drawn self.cancel_at.?;
        };
        if (self.driven > target) return null;
        const value = random.int(u64);
        if (self.driven == target) {
            self.driven += 1;
            return .{ .control = cancelEvent(random), .value = value, .quantum = 0 };
        }
        const remaining = target - self.driven;
        const step = 1 + random.uintLessThan(u64, @min(remaining, frontier_step_max));
        const selected: Control = switch (self.last.kind) {
            .yielded => .resume_yield,
            .requested => .reply,
            .started, .progressed, .terminal => .none,
        };
        return .{ .control = selected, .value = value, .quantum = step };
    }
};

fn sameFailure(observed: ?anyerror, expected: anyerror) bool {
    const failure = observed orelse return false;
    return failure == expected;
}

fn sameDelta(after: u64, before: u64, oracle_after: u64, oracle_before: u64) bool {
    return after -% before == oracle_after -% oracle_before;
}

fn cancelEvent(random: std.Random) Control {
    return if (random.boolean()) .cancel_text else .cancel_bytes;
}

fn realizationEvent(random: std.Random) Realization {
    return switch (random.uintLessThan(u8, 5)) {
        0 => .core,
        1, 2 => .direct,
        else => .lockstep,
    };
}

fn restoreEvent(random: std.Random) Restore {
    return .{
        .realization = realizationEvent(random),
        .fraction = if (random.uintLessThan(u8, 3) == 0) random.int(u16) else null,
    };
}

fn preparationEvent(random: std.Random, interpreter: Interpreter) Preparation {
    return switch (random.uintLessThan(u8, 4)) {
        0 => if (interpreter == .qualified) .guest else .guest_runtime,
        1 => .guest_runtime,
        else => .image,
    };
}

fn forgeryEvent(random: std.Random) Forgery {
    return switch (random.uintLessThan(u8, 4)) {
        0 => .foreign_start,
        1 => .guest_work,
        else => .none,
    };
}

fn retire(slot: *?Resident, allocator: std.mem.Allocator) void {
    const resident = if (slot.*) |*held| held else return;
    defer slot.* = null;
    if (resident.abandonFenced()) |_| return else |_| {}
    if (resident.takeCheckpoint(allocator)) |bytes| return allocator.free(bytes) else |_| {}
    if (resident.close()) |_| return else |_| {}
    if (drainResident(resident, allocator)) |_| return else |_| {}
    residents.simulation.discard(resident);
}

fn drainResident(resident: *Resident, allocator: std.mem.Allocator) !void {
    var selected: protocol.Control = .{ .cancel = .{ .text = "retire" } };
    var reply: ?[]u8 = null;
    defer if (reply) |bytes| allocator.free(bytes);
    for (0..cuts_max) |_| {
        const encoded = try resident.driveEncoded(allocator, selected, .{});
        defer allocator.free(encoded);
        var decoded = try protocol.decode(protocol.Outcome, allocator, encoded);
        defer decoded.deinit();
        if (reply) |bytes| allocator.free(bytes);
        reply = null;
        selected = switch (decoded.value) {
            .progressed, .needs_capacity => .none,
            .yielded => .resume_yield,
            .requested => |pending| .{ .reply = blk: {
                reply = try unitReply(allocator, pending.request);
                break :blk reply.?;
            } },
            else => return resident.close(),
        };
    }
    return error.UnboundedSimulation;
}

fn unitReply(allocator: std.mem.Allocator, request_bytes: []const u8) ![]u8 {
    var request = try protocol.decode(protocol.Request, allocator, request_bytes);
    defer request.deinit();
    const unit = std.mem.eql(u8, request.value.binding.semantic_identity, "fuzz/finalize");
    const zero: [8]u8 = @splat(0);
    return protocol.encodeOwned(protocol.Result, allocator, .{
        .request_identity = request.value.request_identity,
        .value = if (unit) &.{} else &zero,
    });
}

pub const Relocating = struct {
    backing: std.mem.Allocator,

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = free,
    };

    pub fn allocator(self: *Relocating) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret: usize) ?[*]u8 {
        const self: *Relocating = @ptrCast(@alignCast(context));
        return self.backing.rawAlloc(len, alignment, ret);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret: usize) void {
        const self: *Relocating = @ptrCast(@alignCast(context));
        self.backing.rawFree(memory, alignment, ret);
    }
};

const CostRun = struct {
    prepared: core.Prepared,
    relocating: Relocating,
    counting: std.testing.FailingAllocator,
    session: direct.Session,
    allocator: std.mem.Allocator,

    fn init(
        self: *CostRun,
        allocator: std.mem.Allocator,
        image: []const u8,
        arguments: []const u8,
    ) !void {
        self.allocator = allocator;
        self.prepared = try core.Prepared.initRealization(allocator, image, .core);
        errdefer self.prepared.deinit();
        self.relocating = .{ .backing = allocator };
        self.counting = std.testing.FailingAllocator.init(self.relocating.allocator(), .{});
        const counted = self.counting.allocator();
        self.session = try direct.Session.start(counted, &self.prepared, arguments);
    }

    fn deinit(self: *CostRun) void {
        self.session.deinit();
        self.prepared.deinit();
        self.* = undefined;
    }

    fn advanced(self: *CostRun, quantum: u64) !Cost {
        const before = self.counting.allocated_bytes;
        const observed = try self.session.run(quantum);
        return .{
            .evaluation = self.counting.allocated_bytes - before,
            .projection = try self.projection(),
            .finished = switch (observed) {
                .completed, .failed, .cancelled => true,
                .progressed, .yielded, .requested => false,
            },
        };
    }

    fn projection(self: *CostRun) !usize {
        const session = &self.session;
        if (session.store.encoded_sequences.count() == 0) return 0;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const store = &session.store;
        const nodes = try arena.alloc(data.process_state.Node, store.nodes.items.len);
        for (store.nodes.items, store.alive.items, nodes, 0..) |node, alive, *out, id| {
            out.* = if (alive) .{
                .record = node,
                .activation = try session.frames.project(id, arena),
            } else .{ .record = .{ .control = .{ .block = std.math.maxInt(u64) } } };
        }
        var relocating: Relocating = .{ .backing = arena };
        var counting = std.testing.FailingAllocator.init(relocating.allocator(), .{});
        _ = try value_projection.project(
            counting.allocator(),
            session.program.schemas,
            session.value_facts,
            store,
            data.process_state.State{
                .program_identity = session.program_identity,
                .status = .active,
                .roots = session.roots,
                .nodes = nodes,
                .blobs = store.blobs.items,
            },
        );
        return counting.allocated_bytes;
    }

    fn control(self: *CostRun) !void {
        switch (try self.session.observe()) {
            .progressed, .completed, .failed, .cancelled => {},
            .yielded => try self.session.resumeYield(),
            .requested => {
                var pending = try self.session.pendingRequest(self.allocator);
                defer pending.deinit();
                const answer = try unitReplyFor(self.allocator, pending.request);
                defer self.allocator.free(answer);
                try self.session.answer(answer);
            },
        }
    }
};

const value_projection = @import("../interpreter_v2/value_projection.zig");
const Cost = struct { evaluation: usize, projection: usize, finished: bool };

fn unitReplyFor(allocator: std.mem.Allocator, request: protocol.Request) ![]u8 {
    const unit = std.mem.eql(u8, request.binding.semantic_identity, "fuzz/finalize");
    const zero: [8]u8 = @splat(0);
    return protocol.encodeOwned(protocol.Result, allocator, .{
        .request_identity = request.request_identity,
        .value = if (unit) &.{} else &zero,
    });
}

fn prepare(
    allocator: std.mem.Allocator,
    interpreters: *Interpreters,
    trace: Trace,
    guest: ?*const core.Prepared.Guest,
) !core.Prepared {
    const header = trace.header;
    std.debug.assert(header.preparation != .guest or header.interpreter == .qualified);
    const runtime = interpreters.runtime(header.interpreter);
    if (header.interpreter != .forged) return select(allocator, trace, guest, runtime);
    const relabelled = relabel(runtime);
    return select(allocator, trace, guest, &relabelled);
}

fn select(
    allocator: std.mem.Allocator,
    trace: Trace,
    guest: ?*const core.Prepared.Guest,
    runtime: *const Handle,
) !core.Prepared {
    return switch (trace.header.preparation) {
        .image => core.Prepared.initWithRuntime(allocator, trace.image, runtime),
        .guest => core.Prepared.initWithGuest(allocator, guest.?),
        .guest_runtime => core.Prepared.initWithGuestAndRuntime(allocator, guest.?, runtime),
    };
}

fn constructed(preparation: Preparation) Realization {
    return if (preparation == .guest) runtime_types.default_realization else .core;
}

const Input = struct {
    interpreters: *Interpreters,
    trace: Trace,
    recorded: ?[]const Event,
    random: std.Random,
    frontier: bool,
};

pub fn run(allocator: std.mem.Allocator, interpreters: *Interpreters, plan: Plan) !Report {
    var programs: Programs = .{};
    defer programs.deinit(allocator);
    var decoded: std.ArrayList(Event) = .empty;
    defer decoded.deinit(allocator);
    const trace: Trace = switch (plan) {
        .seed => |seed| try programs.generate(allocator, seed),
        .trace => |bytes| try decode(allocator, bytes, &decoded),
    };
    var prng = std.Random.DefaultPrng.init(trace.header.seed ^ 0x5eed_5eed_d15c_0de5);
    var simulator: Simulator = undefined;
    try simulator.init(allocator, .{
        .interpreters = interpreters,
        .trace = trace,
        .recorded = if (plan == .trace) trace.events else null,
        .random = prng.random(),
        .frontier = programs.frontier,
    });
    defer simulator.deinit();
    simulator.simulate() catch |err| if (err != error.LawViolated) return err;
    simulator.settle() catch |err| if (err != error.LawViolated) return err;
    var executed = trace;
    executed.events = simulator.events.items;
    return .{
        .violation = simulator.violation,
        .trace = try encode(allocator, executed),
        .kinds = simulator.kinds,
        .unprojected = simulator.unprojected,
        .preparation = trace.header.preparation,
    };
}

const residents_max = 2;

const Handles = struct {
    host: *Host,
    foreign: *Host,
    prepared: Host.Prepared,
    alien: Host.Prepared,
    live: [residents_max]Host.Resident = undefined,
    count: usize = 0,
    retired: ?Host.Resident = null,
    released: ?Host.Prepared = null,
    applied: usize = 0,

    const capacities: Host.Capacities = .{
        .prepared = 2,
        .resident = residents_max + 1,
        .runtime = 1,
    };

    fn init(allocator: std.mem.Allocator, image: []const u8) !Handles {
        const host = try Host.create(allocator, capacities);
        errdefer destroy(host);
        const foreign = try Host.create(allocator, capacities);
        errdefer destroy(foreign);
        return .{
            .host = host,
            .foreign = foreign,
            .prepared = try host.prepare(allocator, image, .core),
            .alien = try foreign.prepare(allocator, image, .core),
        };
    }

    fn deinit(self: *Handles) void {
        destroy(self.foreign);
        destroy(self.host);
        self.* = undefined;
    }

    fn destroy(host: *Host) void {
        host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
    }

    fn start(self: *Handles, allocator: std.mem.Allocator, arguments: []const u8) !void {
        std.debug.assert(self.count < residents_max);
        self.live[self.count] = try self.host.start(self.prepared, allocator, arguments);
        self.count += 1;
    }

    fn retire(self: *Handles, allocator: std.mem.Allocator) !void {
        std.debug.assert(self.count > 0);
        self.count -= 1;
        const resident = self.live[self.count];
        allocator.free(try self.host.takeCheckpoint(resident, allocator));
        self.retired = resident;
    }

    fn release(self: *Handles, allocator: std.mem.Allocator, image: []const u8) !void {
        const prepared = try self.host.prepare(allocator, image, .core);
        try self.host.releasePrepared(prepared);
        self.released = prepared;
    }

    fn arrange(
        self: *Handles,
        allocator: std.mem.Allocator,
        image: []const u8,
        arguments: []const u8,
        kind: Misuse,
    ) !void {
        switch (kind) {
            .stale => {
                if (self.count == residents_max) try self.retire(allocator);
                try self.start(allocator, arguments);
                try self.retire(allocator);
                try self.start(allocator, arguments);
            },
            .released => try self.release(allocator, image),
            .slot, .serial, .cross_type => if (self.count == 0)
                try self.start(allocator, arguments),
            .foreign => {},
        }
    }

    fn apply(
        self: *Handles,
        allocator: std.mem.Allocator,
        arguments: []const u8,
        kind: Misuse,
    ) !void {
        const prepared = switch (kind) {
            .released => self.released.?,
            .foreign => self.alien,
            else => null,
        };
        defer self.applied += 1;
        const host = self.host;
        if (prepared) |target| return usePrepared(host, self.applied, allocator, arguments, target);
        const live = @backingInt(self.live[0]);
        const target: Host.Resident = switch (kind) {
            .stale => self.retired.?,
            .slot => @fromBackingInt(live ^ 1),
            .serial => @fromBackingInt(live +% (1 << 16)),
            .cross_type => @fromBackingInt(@backingInt(self.prepared)),
            .released, .foreign => unreachable,
        };
        return useResident(self.host, self.applied, allocator, target);
    }

    fn states(self: *Handles, allocator: std.mem.Allocator) ![residents_max]?[]u8 {
        var result: [residents_max]?[]u8 = @splat(null);
        errdefer for (result) |state| if (state) |bytes| allocator.free(bytes);
        for (self.live[0..self.count], result[0..self.count]) |resident, *state|
            state.* = try self.host.checkpoint(resident, allocator);
        return result;
    }

    fn agrees(self: *Handles, allocator: std.mem.Allocator, before: [residents_max]?[]u8) !bool {
        const census = try self.host.census();
        if (census.prepared != 1 or census.resident != self.count or census.runtime != 0)
            return false;
        const foreign = try self.foreign.census();
        if (!std.meta.eql(foreign, .{ .prepared = 1, .resident = 0, .runtime = 0 }))
            return false;
        var after = try self.states(allocator);
        defer for (after) |state| if (state) |bytes| allocator.free(bytes);
        for (before[0..self.count], after[0..self.count]) |expected, observed| {
            if (!std.mem.eql(u8, expected.?, observed.?)) return false;
        }
        if (self.retired) |stale| {
            const result = self.host.checkpoint(stale, allocator);
            if (result) |bytes| allocator.free(bytes) else |_| {}
            if (!refusesHandle(result)) return false;
        }
        if (self.released) |stale| return refusesHandle(self.host.preparedRealization(stale));
        return true;
    }
};

fn refusesHandle(result: anytype) bool {
    return if (result) |_| false else |err| err == error.InvalidHandle;
}

fn misuseEvent(random: std.Random) Misuse {
    return random.enumValue(Misuse);
}

const disposal_owned = @embedFile("../../test/direct/cleanup-disposal-owned.bpi3");
const frontier_odds = 8;
const frontier_transitions_max = 64;
const frontier_step_max = 8;

const Programs = struct {
    narrow: ?fuzz.Program = null,
    wide: ?fuzz.Program = null,
    frontier: bool = false,

    fn generate(self: *Programs, allocator: std.mem.Allocator, seed: u64) !Trace {
        var prng = std.Random.DefaultPrng.init(seed ^ 0x0c0f_fee0_0dd5_eed5);
        const random = prng.random();
        self.frontier = random.uintLessThan(u8, frontier_odds) == 0;
        if (!self.frontier) {
            self.narrow = try fuzz.generatePadded(allocator, seed, fuzz.padding_narrow);
            self.wide = try fuzz.generatePadded(allocator, seed, fuzz.padding_wide);
        }
        const interpreter: Interpreter = switch (random.uintLessThan(u8, 8)) {
            0 => .rewritten,
            1 => .forged,
            else => .qualified,
        };
        return .{
            .header = .{
                .seed = seed,
                .interpreter = interpreter,
                .realization = realizationEvent(random),
                .cost_quantum = cost_quanta[random.uintLessThan(usize, cost_quanta.len)],
                .root = if (random.boolean()) .packaged else .rewritten,
                .label = switch (random.uintLessThan(u8, 3)) {
                    0 => .packaged,
                    1 => .rewritten,
                    else => .derived,
                },
                .preparation = preparationEvent(random, interpreter),
            },
            .image = if (self.narrow) |program| program.image else disposal_owned,
            .wide = if (self.wide) |program| program.image else disposal_owned,
            .arguments = if (self.narrow) |program| program.arguments else &.{},
            .events = &.{},
        };
    }

    fn deinit(self: *Programs, allocator: std.mem.Allocator) void {
        if (self.narrow) |*program| program.deinit(allocator);
        if (self.wide) |*program| program.deinit(allocator);
        self.* = undefined;
    }
};

pub const pinned_traces = [_][]const u8{
    @embedFile("../../test/direct/simulation/capsule-admission.ksim"),
    @embedFile("../../test/direct/simulation/carried-label-wrapper.ksim"),
    @embedFile("../../test/direct/simulation/catalog-cost-and-ancestry.ksim"),
    @embedFile("../../test/direct/simulation/certification-start-refusal.ksim"),
    @embedFile("../../test/direct/simulation/core-label-forgery.ksim"),
    @embedFile("../../test/direct/simulation/direct-switch-under-transaction.ksim"),
    @embedFile("../../test/direct/simulation/diverged-core-session.ksim"),
    @embedFile("../../test/direct/simulation/divergence-latch.ksim"),
    @embedFile("../../test/direct/simulation/element-offsets.ksim"),
    @embedFile("../../test/direct/simulation/fallback-counters.ksim"),
    @embedFile("../../test/direct/simulation/forged-identity-label.ksim"),
    @embedFile("../../test/direct/simulation/guest-bound-experiment.ksim"),
    @embedFile("../../test/direct/simulation/handle-misuse.ksim"),
    @embedFile("../../test/direct/simulation/kernel-slot-close.ksim"),
    @embedFile("../../test/direct/simulation/lockstep-statistics.ksim"),
    @embedFile("../../test/direct/simulation/lockstep-switch-under-transaction.ksim"),
    @embedFile("../../test/direct/simulation/one-sided-resource.ksim"),
    @embedFile("../../test/direct/simulation/projection-schema-facts.ksim"),
    @embedFile("../../test/direct/simulation/shared-projection-refusal.ksim"),
    @embedFile("../../test/direct/simulation/unprojectable-cut-propagation.ksim"),
    @embedFile("../../test/direct/simulation/unqualified-interpreter.ksim"),
};
pub const defect_seeds = [_]u64{
    1000001, 1000047, 1000051, 1000434, 1000983, 5000047, 5003798, 7000000,
};

const magic = "KSIM";
const trace_version: u8 = 2;
const image_trace_version: u8 = 1;

fn put(out: *std.ArrayList(u8), allocator: std.mem.Allocator, comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(allocator, &bytes);
}

fn putOptional(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    comptime T: type,
    value: ?T,
) !void {
    try out.append(allocator, @intFromBool(value != null));
    if (value) |present| try put(out, allocator, T, present);
}

fn putBytes(out: *std.ArrayList(u8), allocator: std.mem.Allocator, bytes: []const u8) !void {
    try put(out, allocator, u32, std.math.cast(u32, bytes.len) orelse return error.InvalidTrace);
    try out.appendSlice(allocator, bytes);
}

pub fn encode(allocator: std.mem.Allocator, trace: Trace) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const header = trace.header;
    try out.appendSlice(allocator, magic);
    try out.append(allocator, trace_version);
    try put(&out, allocator, u64, header.seed);
    try out.appendSlice(allocator, &.{
        @backingInt(header.interpreter),
        @backingInt(header.realization),
        @backingInt(header.root),
        @backingInt(header.label),
        @backingInt(header.preparation),
    });
    try put(&out, allocator, u64, header.cost_quantum);
    for ([_][]const u8{ trace.image, trace.wide, trace.arguments }) |bytes|
        try putBytes(&out, allocator, bytes);
    try put(&out, allocator, u32, std.math.cast(u32, trace.events.len) orelse
        return error.InvalidTrace);
    for (trace.events) |event| try encodeEvent(&out, allocator, event);
    return out.toOwnedSlice(allocator);
}

fn encodePublish(out: *std.ArrayList(u8), allocator: std.mem.Allocator, event: Publish) !void {
    try out.append(allocator, @backingInt(event.control));
    try put(out, allocator, u64, event.value);
    try putOptional(out, allocator, u64, event.quantum);
}

fn encodeEvent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, event: Event) !void {
    try out.append(allocator, @backingInt(std.meta.activeTag(event)));
    switch (event) {
        .publish => |selected| try encodePublish(out, allocator, selected),
        .exhaust => |selected| {
            try encodePublish(out, allocator, selected.publish);
            try put(out, allocator, u32, selected.offset);
        },
        .restore => |selected| {
            try out.append(allocator, @backingInt(selected.realization));
            try putOptional(out, allocator, u16, selected.fraction);
        },
        .observe, .mark, .fault => {},
        .certify => |forgery| try out.append(allocator, @backingInt(forgery)),
        .capsule => |selected| try out.append(allocator, @backingInt(selected)),
        .transact => |closing| try out.append(allocator, @backingInt(closing)),
        .misuse => |kind| try out.append(allocator, @backingInt(kind)),
    }
}

const Reader = struct {
    bytes: []const u8,
    position: usize = 0,

    fn take(self: *Reader, count: usize) error{InvalidTrace}![]const u8 {
        if (count > self.bytes.len - self.position) return error.InvalidTrace;
        defer self.position += count;
        return self.bytes[self.position..][0..count];
    }

    fn int(self: *Reader, comptime T: type) error{InvalidTrace}!T {
        return std.mem.readInt(T, (try self.take(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }

    fn tag(self: *Reader, comptime E: type) error{InvalidTrace}!E {
        return std.enums.fromInt(E, try self.int(u8)) orelse error.InvalidTrace;
    }

    fn optional(self: *Reader, comptime T: type) error{InvalidTrace}!?T {
        return switch (try self.int(u8)) {
            0 => null,
            1 => try self.int(T),
            else => error.InvalidTrace,
        };
    }

    fn slice(self: *Reader) error{InvalidTrace}![]const u8 {
        return self.take(try self.int(u32));
    }

    fn publish(self: *Reader) error{InvalidTrace}!Publish {
        return .{
            .control = try self.tag(Control),
            .value = try self.int(u64),
            .quantum = try self.optional(u64),
        };
    }

    fn event(self: *Reader) error{InvalidTrace}!Event {
        return switch (try self.tag(EventKind)) {
            .publish => .{ .publish = try self.publish() },
            .exhaust => .{ .exhaust = .{
                .publish = try self.publish(),
                .offset = try self.int(u32),
            } },
            .restore => .{ .restore = .{
                .realization = try self.tag(Realization),
                .fraction = try self.optional(u16),
            } },
            .observe => .observe,
            .mark => .mark,
            .certify => .{ .certify = try self.tag(Forgery) },
            .capsule => .{ .capsule = try self.tag(Realization) },
            .fault => .fault,
            .transact => .{ .transact = try self.tag(Settle) },
            .misuse => .{ .misuse = try self.tag(Misuse) },
        };
    }
};

pub fn decode(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    events: *std.ArrayList(Event),
) !Trace {
    var reader: Reader = .{ .bytes = bytes };
    if (!std.mem.eql(u8, try reader.take(magic.len), magic)) return error.InvalidTrace;
    const version = try reader.int(u8);
    if (version != trace_version and version != image_trace_version) return error.InvalidTrace;
    const header: Header = .{
        .seed = try reader.int(u64),
        .interpreter = try reader.tag(Interpreter),
        .realization = try reader.tag(Realization),
        .root = try reader.tag(Root),
        .label = try reader.tag(Label),
        .preparation = if (version == trace_version) try reader.tag(Preparation) else .image,
        .cost_quantum = try reader.int(u64),
    };
    if (header.preparation == .guest and header.interpreter != .qualified)
        return error.InvalidTrace;
    const image = try reader.slice();
    const wide = try reader.slice();
    const arguments = try reader.slice();
    const count = try reader.int(u32);
    try events.ensureTotalCapacity(allocator, count);
    for (0..count) |_| events.appendAssumeCapacity(try reader.event());
    if (reader.position != bytes.len) return error.InvalidTrace;
    return .{
        .header = header,
        .image = image,
        .wide = wide,
        .arguments = arguments,
        .events = events.items,
    };
}

const unused_scope: contract.Views.Scope = .{
    .checkpoint = @splat(0),
    .execution = @splat(0),
    .guest_revision = 0,
    .realization_revision = 0,
    .disclosure = @splat(0),
};

fn usePrepared(
    host: *Host,
    applied: usize,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    target: Host.Prepared,
) !void {
    switch (applied % 12) {
        0 => _ = try host.start(target, allocator, bytes),
        1 => _ = try host.restore(target, allocator, bytes),
        2 => try host.releasePrepared(target),
        3 => _ = try host.derive(target, .core),
        4 => _ = try host.preparedRealization(target),
        5 => _ = try host.hooksEnabled(target),
        6 => _ = try host.runtimeIdentity(target),
        7 => _ = try host.retainRuntime(target),
        8 => _ = try host.prepareGuest(target, allocator, bytes),
        9 => allocator.free(try host.inspect(target, allocator, bytes, unused_scope, null)),
        10 => allocator.free(try host.inspectDetailed(target, allocator, bytes, unused_scope, .{})),
        11 => allocator.free(try host.inspectOuter(target, allocator, bytes, .{}, @splat(0))),
        else => unreachable,
    }
}

const Unused = struct {
    fn publish(
        _: *anyopaque,
        _: contract.Capsule.Binding,
        _: []const u8,
        _: []const u8,
    ) contract.Capsule.SwitchDecision {
        @panic("a refused handle ran its switch owner");
    }
};

fn useResident(
    host: *Host,
    applied: usize,
    allocator: std.mem.Allocator,
    target: Host.Resident,
) !void {
    var context: u8 = 0;
    const owner: contract.Capsule.SwitchOwner = .{
        .context = &context,
        .publish = Unused.publish,
    };
    const ticket: contract.Ticket = .{
        .issuer = 0,
        .generation = 0,
        .outer_revision = null,
        .kind = null,
    };
    const receipt: contract.Checkpoint = .{
        .state = &.{},
        .pending_digest = null,
        .ticket = ticket,
    };
    const binding: contract.Capsule.Binding = .{
        .artifact = .{ .digest = @splat(0), .bytes = 0 },
        .guest_revision = 0,
        .outer_revision = 0,
        .generation = 0,
    };
    switch (applied % 19) {
        0 => allocator.free(try host.takeCheckpoint(target, allocator)),
        1 => allocator.free(try host.checkpoint(target, allocator)),
        2 => try host.close(target),
        3 => try host.abandon(target),
        4 => allocator.free(try host.drive(target, allocator, .none, .{})),
        5 => _ = try host.publish(target, .{ .encoded = allocator }, .none, .{}),
        6 => try host.beginAdvance(target, .none, 0),
        7 => _ = try host.pump(target, 0),
        8 => _ = try host.residentRealization(target),
        9 => _ = try host.runtimeBinding(target),
        10 => allocator.free(try host.runtimeBytes(target, allocator)),
        11 => _ = try host.runtimeObservation(target, allocator),
        12 => _ = try host.publishCapsule(target, allocator, .guest_cut, provenance),
        13 => try host.observeStatistics(target),
        14 => _ = try host.statistics(target),
        15 => try host.transferCheckpoint(target, receipt),
        16 => try host.transferCapsule(target, .{ .capsule = &.{}, .ticket = ticket }, .guest_cut),
        17 => _ = try host.resolveRealization(target, owner),
        18 => _ = try host.realize(target, binding, @fromBackingInt(0), provenance, owner),
        else => unreachable,
    }
}
