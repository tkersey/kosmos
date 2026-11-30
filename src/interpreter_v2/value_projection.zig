//! Project reachable execution values to the existing canonical graph grammar.
//! Private value nodes and their backing storage never become wire authority.
const std = @import("std");
const data = @import("horos_data");
const g = data.graph;
const Store = @import("store.zig").Store;
const Error = @import("runtime_types.zig").Error;

const Projection = struct {
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    schemas: []const data.program.Schema,
    exportable: []const bool,
    store: *const Store,
    blobs: std.ArrayList(g.Blob) = .empty,
    encoded: std.AutoHashMapUnmanaged(u64, g.BlobRef) = .empty,
    reach: ?*Reach = null,

    fn value(self: *Projection, input: g.Value) Error!?g.Value {
        if (input.body != .reference or !self.exportable[@intCast(input.schema)]) return null;
        const id = input.body.reference.id;
        if (self.encoded.get(id)) |ref| return .{
            .schema = input.schema,
            .body = .{ .blob = ref },
        };
        const bytes = try @import("value_encoding.zig").encode(
            self.scratch,
            self.allocator,
            self.schemas,
            self.store,
            input,
        );
        const reference: g.BlobRef = .{ .id = self.blobs.items.len };
        try self.blobs.append(self.scratch, .{ .schema = input.schema, .bytes = bytes });
        try self.encoded.put(self.scratch, id, reference);
        return .{ .schema = input.schema, .body = .{ .blob = reference } };
    }
    fn node(self: *Projection, reach: *Reach, id: u64) Error!u64 {
        if (id >= self.store.nodes.items.len) return error.InvalidReference;
        const entry = try reach.nodes.getOrPut(self.scratch, id);
        if (!entry.found_existing) {
            entry.value_ptr.* = reach.order.items.len;
            reach.order.appendAssumeCapacity(id);
        }
        return entry.value_ptr.*;
    }

    fn blob(self: *Projection, reach: *Reach, id: u64) Error!u64 {
        if (id >= self.store.blobs.items.len) return error.InvalidReference;
        if (reach.blobs.get(id)) |ordinal| return ordinal;
        const ordinal = self.blobs.items.len;
        try reach.blobs.putNoClobber(self.scratch, id, ordinal);
        try self.blobs.append(self.scratch, self.store.blobs.items[@intCast(id)]);
        return ordinal;
    }

    fn live(
        self: *Projection,
        record: g.Node,
        frames: anytype,
        id: usize,
    ) !data.process_state.Node {
        const activation = try frames.project(id, self.allocator, self);
        return .{ .record = try self.convert(g.Node, record), .activation = activation };
    }

    pub fn convert(self: *Projection, comptime T: type, input: T) Error!T {
        if (T == g.Value) {
            if (try self.value(input)) |encoded| return encoded;
        }
        if (T == g.Value or T == g.NodeRef or T == g.BlobRef) {
            const reach = self.reach orelse return input;
            if (T == g.NodeRef) return .{ .id = try self.node(reach, input.id) };
            if (T == g.BlobRef) return .{ .id = try self.blob(reach, input.id) };
        }
        return switch (@typeInfo(T)) {
            .pointer => |info| blk: {
                if (info.child == u8) break :blk input;
                const result = try self.allocator.alloc(info.child, input.len);
                for (result, input) |*target, item|
                    target.* = try @call(.always_inline, convert, .{ self, info.child, item });
                break :blk result;
            },
            .@"struct" => |info| blk: {
                var result: T = undefined;
                inline for (info.field_names, info.field_types) |field_name, FieldType|
                    @field(result, field_name) = try @call(.always_inline, convert, .{
                        self,
                        FieldType,
                        @field(input, field_name),
                    });
                break :blk result;
            },
            .@"union" => switch (input) {
                inline else => |item, tag| @unionInit(
                    T,
                    @tagName(tag),
                    try @call(.always_inline, convert, .{ self, @TypeOf(item), item }),
                ),
            },
            .optional => |info| if (input) |item|
                try @call(.always_inline, convert, .{ self, info.child, item })
            else
                null,
            else => input,
        };
    }
};

const Reach = struct {
    order: std.ArrayList(u64) = .empty,
    nodes: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    blobs: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    fn deinit(self: *Reach, scratch: std.mem.Allocator) void {
        self.order.deinit(scratch);
        self.nodes.deinit(scratch);
        self.blobs.deinit(scratch);
    }
};

fn reserveIndex(map: anytype, scratch: std.mem.Allocator, count: usize) Error!void {
    const slots = std.math.floorPowerOfTwo(u64, @min(
        std.math.maxInt(u32),
        std.math.maxInt(usize) / (3 * @sizeOf(u64)),
    ));
    if (count <= slots * std.hash_map.default_max_load_percentage / 100)
        try map.ensureTotalCapacity(scratch, @intCast(count));
}

pub const Reachable = struct {
    state: data.process_state.State,
    scratch: std.mem.Allocator,
    nodes: std.ArrayList(data.process_state.Node) = .empty,
    blobs: std.ArrayList(g.Blob) = .empty,

    pub fn deinit(self: *Reachable) void {
        self.nodes.deinit(self.scratch);
        self.blobs.deinit(self.scratch);
        self.* = undefined;
    }
};

pub fn projectReachable(
    allocator: std.mem.Allocator,
    scratch: std.mem.Allocator,
    schemas: []const data.program.Schema,
    exportable: []const bool,
    store: *const Store,
    frames: anytype,
    header: data.process_state.State,
) !Reachable {
    var result: Reachable = .{ .state = header, .scratch = scratch };
    errdefer result.deinit();
    var reach: Reach = .{};
    defer reach.deinit(scratch);
    var projection: Projection = .{
        .allocator = allocator,
        .scratch = scratch,
        .schemas = schemas,
        .exportable = exportable,
        .store = store,
        .reach = &reach,
    };
    defer projection.encoded.deinit(scratch);
    errdefer projection.blobs.deinit(scratch);
    const roots = header.roots;
    const extra = @intFromBool(roots.pending != null or roots.exit != null);
    const nodes: usize = @as(usize, frames.entries.count()) + extra;
    try reach.order.ensureTotalCapacityPrecise(scratch, nodes);
    try reserveIndex(&reach.nodes, scratch, nodes);
    if (nodes <= std.math.maxInt(usize) / @sizeOf(data.process_state.Node))
        try result.nodes.ensureTotalCapacityPrecise(scratch, nodes);
    result.state.roots = try projection.convert(g.Roots, header.roots);
    var index: usize = 0;
    while (index < reach.order.items.len) : (index += 1) {
        const id: usize = @intCast(reach.order.items[index]);
        try result.nodes.append(scratch, if (store.alive.items[id])
            try projection.live(store.nodes.items[id], frames, id)
        else
            .{ .record = .{ .control = .{ .block = std.math.maxInt(u64) } } });
    }
    result.blobs = projection.blobs;
    result.state.nodes = result.nodes.items;
    result.state.blobs = result.blobs.items;
    return result;
}

/// All returned storage belongs to the supplied invocation-local arena. The
/// Store is read-only: repeated export cannot mutate cursor or custody state.
pub fn project(
    allocator: std.mem.Allocator,
    schemas: []const data.program.Schema,
    facts: data.admission.SchemaFacts,
    store: *const Store,
    state: anytype,
) Error!@TypeOf(state) {
    if (store.encoded_sequences.count() == 0) return state;
    return projectOrdinary(allocator, schemas, facts, store, state);
}

/// The restricted base retains ordinary aggregates structurally as well as
/// sequence cursors. Materialize those values only at an explicit wire boundary.
pub fn projectOrdinary(
    allocator: std.mem.Allocator,
    schemas: []const data.program.Schema,
    facts: data.admission.SchemaFacts,
    store: *const Store,
    state: anytype,
) Error!@TypeOf(state) {
    const State = @TypeOf(state);
    const Node = std.meta.Elem(@FieldType(State, "nodes"));
    std.debug.assert(facts.exportable.len == schemas.len);
    var projection: Projection = .{
        .allocator = allocator,
        .scratch = allocator,
        .schemas = schemas,
        .exportable = facts.exportable,
        .store = store,
    };
    try projection.blobs.appendSlice(allocator, state.blobs);
    const nodes = try allocator.alloc(Node, state.nodes.len);
    for (nodes) |*node| node.* = if (Node == g.Node)
        .{ .environment = .{ .values = &.{}, .tail = null } }
    else
        .{ .record = .{ .environment = .{ .values = &.{}, .tail = null } } };
    const visited = try allocator.alloc(bool, nodes.len);
    @memset(visited, false);
    var pending: std.ArrayList(data.graph_order.Reference) = .empty;
    try data.graph_order.references(g.Roots, state.roots, &pending, allocator);
    while (pending.pop()) |reference| if (reference == .node) {
        const id: usize = @intCast(reference.node);
        if (id >= nodes.len) return error.InvalidReference;
        if (visited[id]) continue;
        visited[id] = true;
        nodes[id] = if (Node == g.Node)
            try projection.convert(g.Node, state.nodes[id])
        else
            .{
                .record = try projection.convert(g.Node, state.nodes[id].record),
                .activation = try projection.convert(
                    @FieldType(Node, "activation"),
                    state.nodes[id].activation,
                ),
            };
        try data.graph_order.references(Node, nodes[id], &pending, allocator);
    };
    var result = state;
    result.nodes = nodes;
    result.blobs = projection.blobs.items;
    return result;
}
