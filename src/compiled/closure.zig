// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const kci = @import("kci.zig");
const p = data.program;
const ir = data.activation;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Fingerprint = [32]u8;
pub const domain = "kosmos.native-closure/1";
pub const functions_max = 64;
pub const blocks_max = 1024;
pub const Error = std.mem.Allocator.Error;

pub const Role = enum {
    local,
    locals,
    optional_local,
    schema,
    schemas,
    layout,
    scopes,
    absent,
    function,
    block,
    instructions,
    terminator,
    opcode,
    immediate,
    failures,
    fault,
    constant,
    edge,
    edges,
    assignments,
    source,
};

const Row = struct { type: type, name: []const u8, role: Role };

const Branch = @FieldType(ir.Terminator, "branch");
const Switch = @FieldType(ir.Terminator, "switch_variant");
const Unpack = @FieldType(ir.Terminator, "unpack_product");
const Call = @FieldType(ir.Terminator, "call");

const roles = [_]Row{
    .{ .type = ir.Function, .name = "entry", .role = .block },
    .{ .type = ir.Function, .name = "inputs", .role = .locals },
    .{ .type = ir.Function, .name = "layout", .role = .layout },
    .{ .type = ir.Function, .name = "custody", .role = .scopes },
    .{ .type = ir.Function, .name = "result", .role = .schema },
    .{ .type = ir.Function, .name = "effects", .role = .absent },
    .{ .type = ir.Function, .name = "regions", .role = .absent },
    .{ .type = ir.Layout, .name = "slots", .role = .schemas },
    .{ .type = ir.CustodyScope, .name = "parent", .role = .optional_local },
    .{ .type = ir.Block, .name = "function", .role = .function },
    .{ .type = ir.Block, .name = "custody", .role = .local },
    .{ .type = ir.Block, .name = "instructions", .role = .instructions },
    .{ .type = ir.Block, .name = "terminator", .role = .terminator },
    .{ .type = ir.Instruction, .name = "destination", .role = .local },
    .{ .type = ir.Instruction, .name = "opcode", .role = .opcode },
    .{ .type = ir.Instruction, .name = "operands", .role = .locals },
    .{ .type = ir.Instruction, .name = "immediate", .role = .immediate },
    .{ .type = ir.Instruction, .name = "failures", .role = .failures },
    .{ .type = p.InstructionFailure, .name = "kind", .role = .fault },
    .{ .type = p.InstructionFailure, .name = "value", .role = .constant },
    .{ .type = ir.Edge, .name = "block", .role = .block },
    .{ .type = ir.Edge, .name = "assignments", .role = .assignments },
    .{ .type = ir.Assignment, .name = "destination", .role = .local },
    .{ .type = ir.Assignment, .name = "source", .role = .source },
    .{ .type = Branch, .name = "condition", .role = .local },
    .{ .type = Branch, .name = "when_true", .role = .edge },
    .{ .type = Branch, .name = "when_false", .role = .edge },
    .{ .type = Switch, .name = "value", .role = .local },
    .{ .type = Switch, .name = "cases", .role = .edges },
    .{ .type = Unpack, .name = "value", .role = .local },
    .{ .type = Unpack, .name = "destinations", .role = .locals },
    .{ .type = Unpack, .name = "next", .role = .edge },
    .{ .type = Call, .name = "function", .role = .function },
    .{ .type = Call, .name = "arguments", .role = .locals },
    .{ .type = Call, .name = "next", .role = .edge },
};

pub fn role(comptime T: type, comptime name: []const u8) Role {
    @setEvalBranchQuota(100_000);
    inline for (roles) |row| {
        if (row.type == T and comptime std.mem.eql(u8, row.name, name)) return row.role;
    }
    @compileError("closure field without a role: " ++ @typeName(T) ++ "." ++ name);
}

pub const pure_terminators = [_]p.TerminatorTag{
    .return_value, .jump, .branch, .switch_variant, .unpack_product, .call, .fail,
};

comptime {
    @setEvalBranchQuota(100_000);
    for (std.meta.tags(p.TerminatorTag)) |tag| {
        const pure = for (pure_terminators) |item| {
            if (item == tag) break true;
        } else false;
        if (!pure) continue;
        const Payload = @FieldType(ir.Terminator, @tagName(tag));
        if (@typeInfo(Payload) != .@"struct") continue;
        for (@typeInfo(Payload).@"struct".field_names) |name| _ = role(Payload, name);
    }
    const types = .{
        ir.Function,    ir.Layout,            ir.CustodyScope, ir.Block,
        ir.Instruction, p.InstructionFailure, ir.Edge,         ir.Assignment,
    };
    for (0..types.len) |index| {
        const T = types[index];
        for (@typeInfo(T).@"struct".field_names) |name| _ = role(T, name);
    }
}

pub const Test = if (builtin.is_test) struct {
    pub threadlocal var skipped: ?Role = null;
} else struct {
    pub const skipped: ?Role = null;
};

pub const Closure = struct {
    functions: [functions_max]p.Id = undefined,
    function_count: u32 = 0,
    blocks: [blocks_max]p.Id = undefined,
    block_count: u32 = 0,
    starts: [functions_max + 1]u32 = undefined,

    pub fn members(self: *const Closure) []const p.Id {
        return self.functions[0..self.function_count];
    }

    pub fn order(self: *const Closure) []const p.Id {
        return self.blocks[0..self.block_count];
    }

    pub fn blocksOf(self: *const Closure, ordinal: usize) []const p.Id {
        std.debug.assert(ordinal < self.function_count);
        return self.blocks[self.starts[ordinal]..self.starts[ordinal + 1]];
    }
};

const unmarked = std.math.maxInt(u32);

pub const Context = struct {
    allocator: std.mem.Allocator,
    program: ir.Program,
    generation: u32 = 0,
    function_stamp: []u32,
    function_ordinal: []u32,
    block_stamp: []u32,
    block_ordinal: []u32,
    schema_digests: []?Fingerprint,
    constant_digests: []?Fingerprint,
    stack: []p.Id,

    pub fn init(allocator: std.mem.Allocator, program: ir.Program) Error!Context {
        const functions = program.functions.len;
        const blocks = program.blocks.len;
        var self: Context = .{
            .allocator = allocator,
            .program = program,
            .function_stamp = try allocator.alloc(u32, functions),
            .function_ordinal = &.{},
            .block_stamp = &.{},
            .block_ordinal = &.{},
            .schema_digests = &.{},
            .constant_digests = &.{},
            .stack = &.{},
        };
        errdefer self.deinit();
        self.function_ordinal = try allocator.alloc(u32, functions);
        self.block_stamp = try allocator.alloc(u32, blocks);
        self.block_ordinal = try allocator.alloc(u32, blocks);
        self.schema_digests = try allocator.alloc(?Fingerprint, program.schemas.len);
        self.constant_digests = try allocator.alloc(?Fingerprint, program.constants.len);
        self.stack = try allocator.alloc(p.Id, blocks_max);
        @memset(self.function_stamp, unmarked);
        @memset(self.block_stamp, unmarked);
        @memset(self.schema_digests, null);
        @memset(self.constant_digests, null);
        return self;
    }

    pub fn deinit(self: *Context) void {
        const a = self.allocator;
        a.free(self.function_stamp);
        a.free(self.function_ordinal);
        a.free(self.block_stamp);
        a.free(self.block_ordinal);
        a.free(self.schema_digests);
        a.free(self.constant_digests);
        a.free(self.stack);
        self.* = undefined;
    }

    pub fn fingerprint(self: *Context, root: p.Id, closure: *Closure) Error!?Fingerprint {
        if (!self.walk(root, closure)) return null;
        var stream: Stream = .{};
        stream.frame(domain);
        stream.number(closure.function_count);
        for (closure.members(), 0..) |function, ordinal| {
            if (!try self.hashFunction(&stream, function)) return null;
            for (closure.blocksOf(ordinal)) |block| {
                if (!try self.hashBlock(&stream, self.program.blocks[@intCast(block)])) return null;
            }
        }
        return stream.hash.finalResult();
    }

    fn walk(self: *Context, root: p.Id, closure: *Closure) bool {
        if (root >= self.program.functions.len) return false;
        self.generation +%= 1;
        if (self.generation == unmarked) self.generation = 0;
        closure.* = .{};
        const admitted = self.admitFunction(root, closure);
        std.debug.assert(admitted);
        for (0..functions_max) |next| {
            if (next == closure.function_count) break;
            closure.starts[next] = closure.block_count;
            if (!self.walkFunction(@intCast(next), closure)) return false;
        }
        closure.starts[closure.function_count] = closure.block_count;
        return true;
    }

    fn admitFunction(self: *Context, function: p.Id, closure: *Closure) bool {
        const index: usize = @intCast(function);
        if (self.function_stamp[index] == self.generation) return true;
        if (closure.function_count == functions_max) return false;
        self.function_stamp[index] = self.generation;
        self.function_ordinal[index] = closure.function_count;
        closure.functions[closure.function_count] = function;
        closure.function_count += 1;
        return true;
    }

    fn walkFunction(self: *Context, ordinal: u32, closure: *Closure) bool {
        const id = closure.functions[ordinal];
        const function = self.program.functions[@intCast(id)];
        if (function.effects.len != 0 or function.regions.len != 0) return false;
        if (!self.push(function.entry, 0)) return false;
        var depth: usize = 1;
        const first = closure.block_count;
        for (0..blocks_max + 1) |_| {
            if (depth == 0) return true;
            depth -= 1;
            const block_id = self.stack[depth];
            const index: usize = @intCast(block_id);
            const block = self.program.blocks[index];
            if (block.function != id or closure.block_count == blocks_max) return false;
            self.block_ordinal[index] = closure.block_count - first;
            closure.blocks[closure.block_count] = block_id;
            closure.block_count += 1;
            if (!self.pureBlock(block, closure)) return false;
            var pair: [2]ir.Edge = undefined;
            const next = successors(block.terminator, &pair);
            var k = next.len;
            while (k != 0) {
                k -= 1;
                const target = next[k].block;
                if (target >= self.program.blocks.len) return false;
                if (self.block_stamp[@intCast(target)] == self.generation) continue;
                if (!self.push(target, depth)) return false;
                depth += 1;
            }
        }
        return false;
    }

    fn push(self: *Context, block: p.Id, depth: usize) bool {
        if (block >= self.program.blocks.len or depth == blocks_max) return false;
        self.block_stamp[@intCast(block)] = self.generation;
        self.stack[depth] = block;
        return true;
    }

    fn pureBlock(self: *Context, block: ir.Block, closure: *Closure) bool {
        for (block.instructions) |instruction| {
            if (kci.fromOpcode(instruction.opcode) == null) return false;
        }
        const tag = std.meta.activeTag(block.terminator);
        for (pure_terminators) |item| {
            if (item == tag) break;
        } else return false;
        if (block.terminator != .call) return true;
        const callee = block.terminator.call.function;
        if (callee >= self.program.functions.len) return false;
        return self.admitFunction(callee, closure);
    }

    fn schemaDigest(self: *Context, schema: p.Id) Error!?Fingerprint {
        if (schema >= self.program.schemas.len) return null;
        const index: usize = @intCast(schema);
        if (self.schema_digests[index]) |known| return known;
        const types = self.program.schemas;
        const encoded = data.schema.encodeOwned(self.allocator, types, schema) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        defer self.allocator.free(encoded);
        var stream: Stream = .{};
        stream.frame("schema");
        stream.frame(encoded);
        const digest = stream.hash.finalResult();
        self.schema_digests[index] = digest;
        return digest;
    }

    fn constantDigest(self: *Context, constant: p.Id) Error!?Fingerprint {
        if (constant >= self.program.constants.len) return null;
        const index: usize = @intCast(constant);
        if (self.constant_digests[index]) |known| return known;
        const literal = self.program.constants[index];
        const schema = try self.schemaDigest(literal.schema) orelse return null;
        var stream: Stream = .{};
        stream.frame("constant");
        stream.frame(&schema);
        stream.frame(literal.bytes);
        const digest = stream.hash.finalResult();
        self.constant_digests[index] = digest;
        return digest;
    }

    fn hashFunction(self: *Context, stream: *Stream, id: p.Id) Error!bool {
        const function = self.program.functions[@intCast(id)];
        inline for (@typeInfo(ir.Function).@"struct".field_names) |name| {
            const value = @field(function, name);
            const selected = comptime role(ir.Function, name);
            if (!skips(selected)) switch (selected) {
                .block => stream.number(self.block_ordinal[@intCast(value)]),
                .locals => stream.list(value),
                .layout => if (!try self.hashSchemas(stream, value.slots)) return false,
                .scopes => {
                    stream.number(value.len);
                    for (value) |scope| hashScope(stream, scope);
                },
                .schema => if (!try self.hashSchema(stream, value)) return false,
                .absent => stream.number(value.len),
                else => comptime unreachable,
            };
        }
        return true;
    }

    fn hashSchema(self: *Context, stream: *Stream, schema: p.Id) Error!bool {
        const digest = try self.schemaDigest(schema) orelse return false;
        stream.frame(&digest);
        return true;
    }

    fn hashSchemas(self: *Context, stream: *Stream, schemas: []const p.Id) Error!bool {
        if (skips(comptime role(ir.Layout, "slots"))) return true;
        stream.number(schemas.len);
        for (schemas) |schema| if (!try self.hashSchema(stream, schema)) return false;
        return true;
    }

    fn hashConstant(self: *Context, stream: *Stream, constant: p.Id) Error!bool {
        const digest = try self.constantDigest(constant) orelse return false;
        stream.frame(&digest);
        return true;
    }

    fn hashBlock(self: *Context, stream: *Stream, block: ir.Block) Error!bool {
        inline for (@typeInfo(ir.Block).@"struct".field_names) |name| {
            const value = @field(block, name);
            const selected = comptime role(ir.Block, name);
            if (!skips(selected)) switch (selected) {
                .function => stream.number(self.function_ordinal[@intCast(value)]),
                .local => stream.number(value),
                .instructions => {
                    stream.number(value.len);
                    for (value) |instruction| {
                        if (!try self.hashInstruction(stream, instruction)) return false;
                    }
                },
                .terminator => if (!try self.hashTerminator(stream, value)) return false,
                else => comptime unreachable,
            };
        }
        return true;
    }

    fn hashInstruction(self: *Context, stream: *Stream, instruction: ir.Instruction) Error!bool {
        inline for (@typeInfo(ir.Instruction).@"struct".field_names) |name| {
            const value = @field(instruction, name);
            const selected = comptime role(ir.Instruction, name);
            if (!skips(selected)) switch (selected) {
                .local => stream.number(value),
                .locals => stream.list(value),
                .opcode => stream.number(@backingInt(value)),
                .immediate => if (instruction.opcode == .constant) {
                    if (!try self.hashConstant(stream, value)) return false;
                } else stream.number(value),
                .failures => {
                    stream.number(value.len);
                    for (value) |failure| {
                        if (!try self.hashFailure(stream, failure)) return false;
                    }
                },
                else => comptime unreachable,
            };
        }
        return true;
    }

    fn hashFailure(self: *Context, stream: *Stream, failure: p.InstructionFailure) Error!bool {
        inline for (@typeInfo(p.InstructionFailure).@"struct".field_names) |name| {
            const value = @field(failure, name);
            const selected = comptime role(p.InstructionFailure, name);
            if (!skips(selected)) switch (selected) {
                .fault => stream.number(@backingInt(value)),
                .constant => if (!try self.hashConstant(stream, value)) return false,
                else => comptime unreachable,
            };
        }
        return true;
    }

    fn hashTerminator(self: *Context, stream: *Stream, terminator: ir.Terminator) Error!bool {
        stream.number(@backingInt(std.meta.activeTag(terminator)));
        switch (terminator) {
            .return_value, .fail => |slot| if (!skips(.local)) stream.number(slot),
            .jump => |next| self.hashEdge(stream, next),
            inline .branch, .switch_variant, .unpack_product, .call => |payload| {
                const Payload = @TypeOf(payload);
                inline for (@typeInfo(Payload).@"struct".field_names) |name| {
                    const value = @field(payload, name);
                    const selected = comptime role(Payload, name);
                    if (!skips(selected)) switch (selected) {
                        .local => stream.number(value),
                        .locals => stream.list(value),
                        .function => stream.number(self.function_ordinal[@intCast(value)]),
                        .edge => self.hashEdge(stream, value),
                        .edges => {
                            stream.number(value.len);
                            for (value) |item| self.hashEdge(stream, item);
                        },
                        else => comptime unreachable,
                    };
                }
            },
            else => return false,
        }
        return true;
    }

    fn hashEdge(self: *Context, stream: *Stream, edge: ir.Edge) void {
        inline for (@typeInfo(ir.Edge).@"struct".field_names) |name| {
            const value = @field(edge, name);
            const selected = comptime role(ir.Edge, name);
            if (!skips(selected)) switch (selected) {
                .block => stream.number(self.block_ordinal[@intCast(value)]),
                .assignments => {
                    stream.number(value.len);
                    for (value) |assignment| hashAssignment(stream, assignment);
                },
                else => comptime unreachable,
            };
        }
    }
};

fn skips(selected: Role) bool {
    const skipped = Test.skipped orelse return false;
    return skipped == selected;
}

fn hashScope(stream: *Stream, scope: ir.CustodyScope) void {
    inline for (@typeInfo(ir.CustodyScope).@"struct".field_names) |name| {
        const value = @field(scope, name);
        const selected = comptime role(ir.CustodyScope, name);
        if (!skips(selected)) switch (selected) {
            .optional_local => if (value) |parent| {
                stream.number(1);
                stream.number(parent);
            } else stream.number(0),
            else => comptime unreachable,
        };
    }
}

fn hashAssignment(stream: *Stream, assignment: ir.Assignment) void {
    inline for (@typeInfo(ir.Assignment).@"struct".field_names) |name| {
        const value = @field(assignment, name);
        const selected = comptime role(ir.Assignment, name);
        if (!skips(selected)) switch (selected) {
            .local => stream.number(value),
            .source => switch (value) {
                .slot => |slot| {
                    stream.number(0);
                    stream.number(slot);
                },
                .returned => stream.number(1),
            },
            else => comptime unreachable,
        };
    }
}

pub fn successors(terminator: ir.Terminator, pair: *[2]ir.Edge) []const ir.Edge {
    switch (terminator) {
        .jump => |next| pair[0] = next,
        .branch => |branch| {
            pair.* = .{ branch.when_true, branch.when_false };
            return pair;
        },
        .switch_variant => |selected| return selected.cases,
        .unpack_product => |unpack| pair[0] = unpack.next,
        .call => |call| pair[0] = call.next,
        else => return &.{},
    }
    return pair[0..1];
}

const Stream = struct {
    hash: Sha256 = .init(.{}),

    fn number(self: *Stream, value: u64) void {
        var bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &bytes, value, .little);
        self.hash.update(&bytes);
    }

    fn frame(self: *Stream, bytes: []const u8) void {
        self.number(bytes.len);
        self.hash.update(bytes);
    }

    fn list(self: *Stream, values: []const p.Id) void {
        self.number(values.len);
        for (values) |value| self.number(value);
    }
};
