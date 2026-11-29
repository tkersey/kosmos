// Copyright (c) 2026 World contributors. MIT license.
const data = @import("horos_data");
const g = data.graph;
const Session = @import("session.zig").Session;
const Error = @import("session.zig").Error;
const std = @import("std");
const Schema = data.program.Id;

pub fn frameParent(frame: g.Node) ?g.NodeRef {
    return switch (frame) {
        .control => |item| item.parent,
        .continuation => |item| item.parent,
        .attachment => |item| item.return_to,
        .region_scope => |item| item.return_to,
        .injection => |item| item.continuation,
        .protection => |item| item.return_to,
        .cleanup_return => |item| item.parent,
        .disposal_return => |item| item.parent,
        .unwind => |item| item.cursor,
        else => null,
    };
}

fn disposalDriver(session: *Session, delimiter: g.NodeRef, saved: g.Exit) Error!?g.NodeRef {
    var cursor = (try session.store.get(delimiter)).attachment.return_to;
    for (0..session.store.nodes.items.len) |_| {
        const ref = cursor orelse return null;
        const frame = try session.store.get(ref);
        if (frame == .cleanup_return) return null;
        if (frame == .disposal_return) {
            if (saved.reason == .normal and saved.reason.normal.body == .owned)
                return error.InvalidOwnership;
            return try session.store.add(.{ .exit = .{
                .reason = saved.reason,
                .cancellation = if (saved.reason == .cancellation) saved.cancellation else null,
                .stop = saved.stop,
            } });
        }
        cursor = frameParent(frame);
    }
    return error.InvalidState;
}

pub fn detach(session: *Session, capture: g.Capture) Error!void {
    var next = session.roots.exit orelse return;
    var tail: ?g.NodeRef = null;
    var cursor = capture.capture;
    for (0..session.store.nodes.items.len) |_| {
        const ref = cursor orelse return error.InvalidScope;
        if (ref.id == capture.delimiter.id) break;
        const frame = try session.store.get(ref);
        if (frame == .cleanup_return and frame.cleanup_return.exit.id == next.id) {
            tail = next;
            const saved = (try session.store.get(next)).exit;
            next = saved.outer orelse {
                session.roots.exit = try disposalDriver(session, capture.delimiter, saved);
                return;
            };
        }
        cursor = frameParent(frame);
    } else return error.InvalidScope;
    if (tail) |last| {
        var exit = (try session.store.get(last)).exit;
        exit.outer = null;
        try session.store.replace(last, .{ .exit = exit });
        session.roots.exit = next;
    }
}

const Segment = struct { head: g.NodeRef, tail: g.NodeRef, owner: g.NodeRef };

fn capturedSegment(session: *Session, token: g.Capture) Error!?Segment {
    const signature = session.program.schemas[@intCast(token.schema)].internal.resumption;
    if (!signature.obligations or signature.use == .multi) return null;
    var owners: std.ArrayList(g.NodeRef) = .empty;
    defer owners.deinit(session.allocator);
    var cursor = token.capture;
    for (0..session.store.nodes.items.len) |_| {
        const ref = cursor orelse return error.InvalidScope;
        if (ref.id == token.delimiter.id) break;
        const record = try session.store.get(ref);
        if (record == .cleanup_return) try owners.append(session.allocator, ref);
        cursor = frameParent(record);
    } else return error.InvalidScope;
    var segment: ?Segment = null;
    while (owners.pop()) |owner| {
        const frame = (try session.store.get(owner)).cleanup_return;
        const parent = frame.parent orelse return error.InvalidScope;
        if (try session.store.get(parent) == .disposal_return) continue;
        const exit = (try session.store.get(frame.exit)).exit;
        if (segment) |*closed| {
            if (exit.outer) |outer| if (outer.id == closed.head.id) {
                closed.head = frame.exit;
            };
        } else if (exit.outer == null) {
            segment = .{ .head = frame.exit, .tail = frame.exit, .owner = owner };
        }
    }
    return segment;
}

pub fn resumeExits(session: *Session, token: g.Capture) Error!void {
    const segment = try capturedSegment(session, token) orelse return;
    if (session.roots.exit) |ambient| {
        var tail = (try session.store.get(segment.tail)).exit;
        if (tail.cancellation != null or tail.cleanup_failures.len != 0)
            return markTail(session, token, segment, null);
        tail.outer = ambient;
        try session.store.replace(segment.tail, .{ .exit = tail });
    }
    session.roots.exit = segment.head;
}

pub fn markDisposal(session: *Session, token: g.Capture) Error!void {
    const segment = try capturedSegment(session, token) orelse return;
    try markTail(session, token, segment, token.schema);
}

const Boundary = union(enum) { resumed, dispose: Schema };

fn hasClause(session: *Session, handler: g.NodeRef, schema: Schema) Error!bool {
    const record = (try session.store.get(handler)).handler;
    for (session.program.handlers[@intCast(record.definition)].clauses) |clause|
        if (clause.resumption == schema) return true;
    return false;
}

fn callBoundary(session: *Session, frame: g.Node, handler: ?g.NodeRef) Error!?Boundary {
    if (frame != .continuation) return null;
    const block = session.program.blocks[@intCast(frame.continuation.source_block)];
    const slot = switch (block.terminator) {
        .dispose => |term| term.owned,
        inline .resume_value, .resume_with, .resume_computation => |term| term.resumption,
        else => return null,
    };
    const layout = session.program.functions[@intCast(block.function)].layout;
    const schema = layout.slots[@intCast(slot)];
    const sig = session.program.schemas[@intCast(schema)].internal.resumption;
    if (sig.use == .multi or !sig.obligations) return null;
    if (handler) |h| {
        if (block.terminator == .resume_with) {
            const definition = (try session.store.get(h)).handler.definition;
            if (definition != block.terminator.resume_with.handler) return null;
        } else if (!try hasClause(session, h, schema)) return null;
    } else if (block.terminator == .dispose or block.terminator == .resume_with or
        sig.mode != .shallow) return null;
    return if (block.terminator == .dispose) .{ .dispose = schema } else .resumed;
}

fn boundaryAt(session: *Session, frame: g.Node) Error!?Boundary {
    if (frame != .attachment or frame.attachment.phase != .active)
        return callBoundary(session, frame, null);
    const attachment = frame.attachment;
    const after = try session.store.get(attachment.return_to orelse return null);
    if (after != .disposal_return) return callBoundary(session, after, attachment.handler);
    const schema = after.disposal_return.schema;
    const sig = session.program.schemas[@intCast(schema)].internal.resumption;
    if (sig.use == .multi or !sig.obligations) return null;
    if (!try hasClause(session, attachment.handler, schema)) return null;
    return .{ .dispose = schema };
}

fn markTail(
    session: *Session,
    token: g.Capture,
    segment: Segment,
    fallback: ?Schema,
) Error!void {
    if ((try session.store.get(segment.tail)).exit.stop != null) return;
    var frame = (try session.store.get(segment.owner)).cleanup_return;
    var cursor = frame.parent;
    const schema: Schema = for (0..session.store.nodes.items.len) |_| {
        const ref = cursor orelse return error.InvalidScope;
        if (ref.id == token.delimiter.id) break fallback orelse return;
        const record = try session.store.get(ref);
        if (try boundaryAt(session, record)) |boundary| switch (boundary) {
            .resumed => return,
            .dispose => |disposed_schema| break disposed_schema,
        };
        cursor = frameParent(record);
    } else return error.InvalidScope;
    frame.parent = try session.store.add(.{ .disposal_return = .{
        .schema = schema,
        .parent = frame.parent,
        .values = &.{},
    } });
    try session.store.replace(segment.owner, .{ .cleanup_return = frame });
}

pub fn activate(session: *Session, token: g.Capture, after: g.NodeRef) Error!void {
    const record = try session.store.get(token.delimiter);
    if (record != .attachment) return error.InvalidState;
    var attachment = record.attachment;
    attachment.return_to = after;
    attachment.phase = .active;
    try session.store.replace(token.delimiter, .{ .attachment = attachment });
}

pub fn prepare(session: *Session, token: g.Capture, after: g.NodeRef) Error!?g.NodeRef {
    const signature = session.program.schemas[@intCast(token.schema)].internal.resumption;
    if (signature.mode == .deep) {
        try activate(session, token, after);
        return token.evidence;
    }
    const original = try session.store.get(token.delimiter);
    if (original != .attachment) return error.InvalidState;
    const outer = original.attachment.outer;
    try session.frames.copyFrame(after.id, token.delimiter.id);
    try session.store.replace(token.delimiter, try session.store.get(after));
    for (session.store.nodes.items, session.store.alive.items, 0..) |stored, alive, id| {
        if (!alive) continue;
        var record = stored;
        const evidence: ?*?g.NodeRef = switch (record) {
            .control => |*value| &value.evidence,
            .continuation => |*value| &value.evidence,
            .handler => |*value| &value.evidence,
            .attachment => |*value| &value.outer,
            .protection => |*value| &value.evidence,
            .one_shot, .multi_template => |*value| &value.evidence,
            else => null,
        };
        if (evidence) |link| if (link.*) |reference| {
            if (reference.id == token.delimiter.id) {
                link.* = outer;
                try session.store.replace(.{ .id = @intCast(id) }, record);
            }
        };
    }
    return if (token.evidence != null and token.evidence.?.id == token.delimiter.id)
        outer
    else
        token.evidence;
}
