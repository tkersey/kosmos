//! Read only framing for carried recovery programs. Native code locates checked
//! source parameters and runs the authored validators/reifier on the base.
const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const trusted = @import("trusted.zig");
const projection = @import("projection.zig");
const base = @import("../base/session.zig");
const driver = @import("driver.zig");
const compiled = @import("../compiled/session.zig");
const repr = @import("../compiled/repr.zig");
const Code = @import("../compiled/code.zig").Code;
const Values = @import("../interpreter_v2/values.zig").Values;
const encoding = @import("../interpreter_v2/value_encoding.zig");
const Binding = @import("../compiled/guest.zig").Binding;
const builtin = @import("builtin");
const lineage_root = @import("lineage_root.zig");
const Fuel = lineage_root.Fuel;
const g = data.graph;

pub const Guest = struct {
    admitted: *const data.program_image.Admitted,
    program: ?*Binding = null,

    fn lease(self: Guest, selected: trusted.View) ?*Binding {
        const owned = self.program orelse return null;
        return if (owned.matches(self.admitted.identity(), selected.identity())) owned else null;
    }
};

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var derivations: usize = 0;
    pub threadlocal var comparisons: usize = 0;
    pub threadlocal var projections: ?*std.crypto.hash.sha2.Sha256 = null;
} else void;

pub const Inspection = struct {
    committed: usize = 0,
    clone_contexts: usize = 0,
    clone_rebases: usize = 0,
};

pub fn inspect(
    a: std.mem.Allocator,
    outer: *driver.Outer,
    selected: trusted.View,
    guest: Guest,
) !Inspection {
    var fuel: Fuel = .unbounded;
    return inspectWithFuel(a, outer, selected, guest, &fuel);
}

pub fn inspectWithFuel(
    a: std.mem.Allocator,
    outer: *driver.Outer,
    selected: trusted.View,
    guest: Guest,
    fuel: *Fuel,
) !Inspection {
    try fuel.admit(try lineage_root.of(a, selected));
    if (outer.baseSession()) |session| return inspectBase(a, session, selected, guest, fuel);
    var view = try outer.baseView();
    defer view.deinit();
    return inspectBase(a, &view, selected, guest, fuel);
}

fn inspectBase(
    a: std.mem.Allocator,
    session: *base.Session,
    selected: trusted.View,
    guest: Guest,
    fuel: *Fuel,
) !Inspection {
    var result: Inspection = .{};
    var frames = session.frames.entries.iterator();
    while (frames.next()) |entry| {
        const frame = entry.value_ptr.*;
        const reader = try session.frames.slots.reader(frame.view);
        for (selected.bundle().recovery.anchors) |anchor| {
            if (anchor.function != frame.function) continue;
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const temporary = scratch.allocator();
            var values: Values = .{
                .allocator = temporary,
                .schemas = session.program.schemas,
                .store = &session.store,
                .aggregate_storage = .structured,
            };
            const parameters = try temporary.alloc(g.Value, anchor.parameters.len);
            var available = true;
            for (anchor.parameters, 0..) |parameter, i| {
                parameters[i] = reader.at(@intCast(parameter.slot)) catch {
                    available = false;
                    break;
                };
                if (parameters[i].schema != parameter.schema or
                    parameter.ordinal != i) return error.InvalidRecovery;
            }
            if (!available) continue; // map membership does not assert liveness
            try inspectAnchor(
                temporary,
                session,
                selected,
                guest,
                &values,
                anchor,
                parameters,
                &result,
                fuel,
            );
        }
    }
    return result;
}

/// Only the actual parked bridge continuation names a publishable current cut.
/// Other committed anchors certify private progress but are not guest results.
pub fn guestCut(
    a: std.mem.Allocator,
    outer: *driver.Outer,
    selected: trusted.View,
    guest: Guest,
) !data.state_image.Owned {
    var fuel: Fuel = .unbounded;
    return guestCutWithFuel(a, outer, selected, guest, &fuel);
}

pub fn guestCutWithFuel(
    a: std.mem.Allocator,
    outer: *driver.Outer,
    selected: trusted.View,
    guest: Guest,
    fuel: *Fuel,
) !data.state_image.Owned {
    try fuel.admit(try lineage_root.of(a, selected));
    if (outer.baseSession()) |session| return baseCutWithFuel(a, session, selected, guest, fuel);
    if (try served(a, outer, selected, guest, fuel)) |cut| return cut;
    return custodyCutWithFuel(a, outer, selected, guest, fuel);
}

pub fn custodyCutWithFuel(
    a: std.mem.Allocator,
    outer: *driver.Outer,
    selected: trusted.View,
    guest: Guest,
    fuel: *Fuel,
) !data.state_image.Owned {
    if (outer.baseSession()) |session| return baseCutWithFuel(a, session, selected, guest, fuel);
    try fuel.admit(try lineage_root.of(a, selected));
    if (!outer.viewable()) return error.GuestCutUnavailable;
    var view = try outer.baseView();
    defer view.deinit();
    return baseCutWithFuel(a, &view, selected, guest, fuel);
}

fn served(
    a: std.mem.Allocator,
    outer: *driver.Outer,
    selected: trusted.View,
    guest: Guest,
    fuel: *Fuel,
) !?data.state_image.Owned {
    if (comptime !@import("../compiled/code.zig").supported) return null;
    const session = switch (outer.*) {
        .base => return null,
        .compiled => |*session| session,
    };
    var work: compiled.Session.ProjectionWork = .{ .grant = fuel.remaining };
    defer work.release(session);
    const args = .{ a, session, selected, guest, &work };
    const attempt = repr.decide(.cut, compiledCut, args) catch |err| {
        fuel.burn(work.transitions);
        return err;
    };
    if (attempt == .done) if (attempt.done) |cut| {
        fuel.burn(work.transitions);
        return cut;
    };
    session.discarded_transitions +|= work.transitions;
    if (attempt == .refused) try work.retry(session, attempt.refused);
    return null;
}

fn compiledCut(
    owner: std.mem.Allocator,
    session: *compiled.Session,
    selected: trusted.View,
    guest: Guest,
    work: *compiled.Session.ProjectionWork,
) !?data.state_image.Owned {
    var metered: repr.Metered = .{ .parent = owner };
    const a = metered.allocator();
    if (!session.code.boundTo(selected.identity())) return null;
    const parked = session.service() orelse return null;
    const recovery = selected.bundle().recovery;
    const anchor = for (recovery.anchors) |anchor| {
        if (anchor.function == parked.function and anchor.role == .published_service) break anchor;
    } else return null;
    if (anchor.parameters.len != 1) return null;
    const parameter = anchor.parameters[0];
    if (!parked.spills.contains(parameter.slot)) return null;
    const catalog = session.catalog();
    const service_layout = catalog.layouts[@intCast(parameter.schema)];
    if (service_layout.kind != .product or
        recovery.layout.service_machine >= service_layout.children.len) return null;
    const machine_schema = service_layout.children[@intCast(recovery.layout.service_machine)];
    const machine_layout = catalog.layouts[@intCast(machine_schema)];
    if (machine_layout.kind != .product or
        recovery.layout.machine_program >= machine_layout.children.len) return null;
    const saved = parked.registers.get(@intCast(parameter.slot));
    const machine = repr.fields(saved)[@intCast(recovery.layout.service_machine)];
    const program = repr.fields(machine)[@intCast(recovery.layout.machine_program)];
    if (program != session.guestProgramWord() orelse return null) return null;
    if (!try sameGuest(
        a,
        session,
        guest,
        machine_layout.children[@intCast(recovery.layout.machine_program)],
    )) return null;
    if (!try session.code.projects(a, machine_schema)) return null;
    var projected: std.ArrayList(u8) = .empty;
    defer projected.deinit(a);
    const native: repr.Native = .{ .word = machine, .schema = machine_schema, .owned = false };
    if (try session.project(a, native, &projected, work) != .projected) return null;
    var canonical = try admitProjection(a, guest.admitted, projected.items);
    session.cuts += 1;
    canonical.arena.child_allocator = owner;
    return canonical;
}

fn sameGuest(
    a: std.mem.Allocator,
    session: *const compiled.Session,
    guest: Guest,
    schema: data.program.Id,
) !bool {
    const identity = guest.admitted.identity();
    if (session.verified_guest) |verified| if (std.mem.eql(u8, &verified, &identity)) return true;
    const expected = try projection.bytesForSchema(
        a,
        guest.admitted,
        session.program.schemas,
        schema,
    );
    defer a.free(expected);
    return std.mem.eql(u8, expected, session.program_bytes);
}

pub fn baseCut(
    a: std.mem.Allocator,
    session: *base.Session,
    selected: trusted.View,
    guest: Guest,
) !data.state_image.Owned {
    var fuel: Fuel = .unbounded;
    return baseCutWithFuel(a, session, selected, guest, &fuel);
}

pub fn baseCutWithFuel(
    a: std.mem.Allocator,
    session: *base.Session,
    selected: trusted.View,
    guest: Guest,
    fuel: *Fuel,
) !data.state_image.Owned {
    try fuel.admit(try lineage_root.of(a, selected));
    if (!session.parked()) return error.GuestCutUnavailable;
    const pending = try session.request();
    const frame = try session.frames.get(pending.continuation.id);
    const reader = try session.frames.slots.reader(frame.view);
    for (selected.bundle().recovery.anchors) |anchor| {
        if (anchor.function != frame.function or anchor.role != .published_service) continue;
        if (anchor.parameters.len != 1) return error.InvalidRecovery;
        const parameter = anchor.parameters[0];
        const saved = try reader.at(@intCast(parameter.slot));
        if (saved.schema != parameter.schema) return error.InvalidRecovery;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var values: Values = .{
            .allocator = scratch.allocator(),
            .schemas = session.program.schemas,
            .store = &session.store,
            .aggregate_storage = .structured,
        };
        const machine = try privateField(
            &values,
            saved,
            selected.bundle().recovery.layout.service_machine,
        );
        return reify(a, session, selected, guest, &values, machine, fuel);
    }
    return error.MissingRecoveryAnchor;
}

fn reify(
    a: std.mem.Allocator,
    session: *base.Session,
    selected: trusted.View,
    guest: Guest,
    values: *Values,
    machine: g.Value,
    fuel: *Fuel,
) !data.state_image.Owned {
    try bindGuest(a, values, machine, guest, selected);
    const input = try arguments(a, session.program.schemas, values, &.{machine}, .{
        .selected = selected,
        .index = 0,
        .lease = guest.lease(selected),
    });
    var helper = started: {
        defer a.free(input);
        break :started try base.Session.start(a, selected.helperExecutable(0), input, .{});
    };
    defer helper.deinit();
    if (session.literals) |cache| {
        if (cache.matches(selected.identity())) helper.bindLiterals(cache, 1);
    }
    const outcome = try lineage_root.run(&helper, fuel);
    if (outcome != .completed) return error.InvalidRecovery;
    return admitProjection(a, guest.admitted, try helper.bytes(&outcome.completed));
}

fn admitProjection(
    a: std.mem.Allocator,
    guest: *const data.program_image.Admitted,
    bytes: []const u8,
) !data.state_image.Owned {
    if (builtin.is_test) if (Test.projections) |hash| {
        hash.update(std.mem.asBytes(&@as(u64, bytes.len)));
        hash.update(bytes);
    };
    var decoded = try projection.decode(data.process_state.State, a, bytes);
    defer decoded.deinit();
    var canonical = try data.state_image.canonicalize(a, decoded.value);
    errdefer canonical.deinit();
    try data.state_admission.validateAdmitted(a, guest, canonical.state);
    return canonical;
}

fn bindGuest(
    a: std.mem.Allocator,
    values: *Values,
    machine: g.Value,
    guest: Guest,
    selected: trusted.View,
) !void {
    const layout = selected.bundle().recovery.layout;
    const program = try privateField(values, machine, layout.machine_program);
    const lease = guest.lease(selected);
    const bound = if (lease) |owned| owned.schema == program.schema else false;
    const expected = if (bound) (try lease.?.literal()).bytes else derived: {
        if (builtin.is_test) Test.derivations += 1;
        break :derived try projection.bytesForSchema(
            a,
            guest.admitted,
            values.schemas,
            program.schema,
        );
    };
    defer if (!bound) a.free(expected);
    if (!std.mem.eql(u8, expected, try values.bytes(&program)))
        return error.GuestIdentityMismatch;
}

fn privateField(values: *Values, value: g.Value, index: u64) !g.Value {
    if (value.schema >= values.schemas.len) return error.InvalidRecovery;
    const schema = values.schemas[@intCast(value.schema)];
    if (schema != .product or index >= schema.product.len) return error.InvalidRecovery;
    const fields = try values.split(value);
    if (fields.fields.len != schema.product.len) return error.InvalidRecovery;
    return fields.fields[@intCast(index)];
}

const Helper = struct {
    selected: trusted.View,
    index: usize,
    lease: ?*Binding,

    fn accepts(
        self: Helper,
        a: std.mem.Allocator,
        schemas: []const data.program.Schema,
        schema: data.program.Id,
        position: usize,
    ) !bool {
        const program = self.selected.helpers()[self.index].program();
        const entry = program.functions[@intCast(program.roots.entry)];
        const input = entry.layout.slots[@intCast(entry.inputs[position])];
        if (self.lease) |owned| if (owned.inputs.holds(self.index, position, schema)) return true;
        if (builtin.is_test) Test.comparisons += 1;
        const scratch = if (self.lease) |owned| owned.allocator else a;
        if (!try Code.sameSchema(scratch, schemas, schema, program.schemas, input)) return false;
        if (self.lease) |owned| owned.inputs.record(self.index, position, schema);
        return true;
    }
};

fn arguments(
    a: std.mem.Allocator,
    schemas: []const data.program.Schema,
    values: *Values,
    parameters: []const g.Value,
    helper: Helper,
) ![]u8 {
    const program = helper.selected.helpers()[helper.index].program();
    const entry = program.functions[@intCast(program.roots.entry)];
    if (entry.inputs.len != parameters.len) return error.InvalidRecovery;
    var bytes: []u8 = &.{};
    errdefer a.free(bytes);
    for (parameters, 0..) |parameter, position| {
        if (!try helper.accepts(a, schemas, parameter.schema, position))
            return error.InvalidRecovery;
        const part = try encoding.encode(a, a, schemas, values.store, parameter);
        if (position == 0) {
            bytes = part;
            continue;
        }
        defer a.free(part);
        const joined = try std.mem.concat(a, u8, &.{ bytes, part });
        a.free(bytes);
        bytes = joined;
    }
    return bytes;
}

fn inspectAnchor(
    temporary: std.mem.Allocator,
    session: *base.Session,
    selected: trusted.View,
    guest: Guest,
    values: *Values,
    anchor: artifact.Anchor,
    parameters: []const g.Value,
    result: *Inspection,
    fuel: *Fuel,
) !void {
    switch (anchor.role) {
        .published_service, .committed_service, .committed_machine => {
            const machine = if (anchor.role == .committed_machine)
                parameters[0]
            else
                try privateField(
                    values,
                    parameters[0],
                    selected.bundle().recovery.layout.service_machine,
                );
            var recovered = try reify(temporary, session, selected, guest, values, machine, fuel);
            recovered.deinit();
            result.committed += 1;
        },
        .clone_context, .clone_rebase => {
            const helper_index: usize = if (anchor.role == .clone_context) 2 else 3;
            const layout = selected.bundle().recovery.layout;
            const machine = if (anchor.role == .clone_context)
                try privateField(values, parameters[0], layout.clone_machine)
            else
                parameters[0];
            try bindGuest(temporary, values, machine, guest, selected);
            const bytes = try arguments(temporary, session.program.schemas, values, parameters, .{
                .selected = selected,
                .index = helper_index,
                .lease = guest.lease(selected),
            });
            var validator = try base.Session.start(
                temporary,
                selected.helperExecutable(helper_index),
                bytes,
                .{},
            );
            defer validator.deinit();
            if (session.literals) |cache| {
                if (cache.matches(selected.identity()))
                    validator.bindLiterals(cache, helper_index + 1);
            }
            const outcome = try lineage_root.run(&validator, fuel);
            if (outcome != .completed) return error.InvalidRecovery;
            var valid = try projection.decode(
                bool,
                temporary,
                try validator.bytes(&outcome.completed),
            );
            defer valid.deinit();
            if (!valid.value) return error.InvalidRecovery;
            if (helper_index == 2) result.clone_contexts += 1 else result.clone_rebases += 1;
        },
    }
}
