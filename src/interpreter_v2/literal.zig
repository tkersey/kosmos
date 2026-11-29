// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const Store = @import("store.zig").Store;
const Error = @import("runtime_types.zig").Error;

pub const Literal = struct {
    source: *const data.program.Literal,
    word: u64,

    pub fn base(
        self: Literal,
        store: *Store,
        schemas: []const data.program.Schema,
    ) Error!data.graph.Value {
        const schema = self.source.schema;
        if (data.scalar.width(schemas[@intCast(schema)]) != null) {
            var bits: [8]u8 = undefined;
            std.mem.writeInt(u64, &bits, self.word, .little);
            return .{ .schema = schema, .body = .{ .scalar = bits } };
        }
        return store.literal(schemas, self.source.*);
    }
};

pub const Lease = struct {
    roles: [5][]const Literal,
    context: *anyopaque,
    artifact_id: [32]u8,
    retain_fn: *const fn (*anyopaque) void,
    release_fn: *const fn (*anyopaque) void,

    pub fn retain(self: Lease) Lease {
        self.retain_fn(self.context);
        return self;
    }

    pub fn release(self: Lease) void {
        self.release_fn(self.context);
    }

    pub fn matches(self: Lease, artifact_id: [32]u8) bool {
        return std.mem.eql(u8, &self.artifact_id, &artifact_id);
    }
};
