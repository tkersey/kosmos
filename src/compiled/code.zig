// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");
const data = @import("horos_data");
const artifact = @import("../semantic/artifact.zig");
const lower = @import("lower.zig");
const verify = @import("verify.zig");
const compiler = @import("identity.zig");
const repr = @import("repr.zig");

pub const Error = lower.Error || verify.Error;

pub const supported = !builtin.cpu.arch.isWasm();

pub const Shared = if (supported) Code else Absent;

const Image = enum { main, projector };
pub const Refusal = union(enum) {
    unsupported_target,
    allocation,
    reference_limit,
    lowering: struct { image: Image, reason: lower.Error, block: ?data.program.Id },
    validation: struct { image: Image, at: verify.Diagnostic },
};

const Attempt = struct {
    image: Image = .main,
    block: ?data.program.Id = null,
    at: verify.Diagnostic = .{},
};
pub const Test = if (builtin.is_test) struct {
    pub threadlocal var alter_projector: ?*const fn (*lower.Compiled) void = null;
} else void;

pub const Absent = struct {
    image: [32]u8,

    pub const create = Code.create;

    pub fn qualifies(_: *const Absent, _: artifact.Digest) bool {
        return false;
    }

    pub fn boundTo(_: *const Absent, _: artifact.Digest) bool {
        return false;
    }

    pub fn retain(_: *Absent) void {}

    pub fn release(_: *Absent) void {}
};

pub const Code = struct {
    main: *lower.Compiled,
    projector: ?*lower.Compiled,
    image: [32]u8,
    artifact: ?artifact.Digest,
    admission: ?*artifact.Core = null,
    compiler: [32]u8,
    references: std.atomic.Value(usize) = .init(1),
    projected: std.atomic.Value(u64) = .init(std.math.maxInt(u64)),

    pub fn create(
        allocator: std.mem.Allocator,
        core: *artifact.Core,
        refusal: *?Refusal,
    ) error{OutOfMemory}!?*Shared {
        var attempt: Attempt = .{};
        const built: (Error || error{UnsupportedTarget})!*Shared = if (supported)
            build(allocator, core.program, core.helpers[0], core.identity, &attempt)
        else
            error.UnsupportedTarget;
        const code = built catch |err| {
            refusal.* = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnsupportedTarget => .unsupported_target,
                error.InvalidTranslation => .{ .validation = .{
                    .image = attempt.image,
                    .at = attempt.at,
                } },
                else => |reason| .{ .lowering = .{
                    .image = attempt.image,
                    .reason = reason,
                    .block = attempt.block,
                } },
            };
            return null;
        };
        if (supported) {
            core.retain() catch {
                code.release();
                refusal.* = .reference_limit;
                return null;
            };
            code.admission = core;
        }
        refusal.* = null;
        return code;
    }

    pub fn createImage(
        allocator: std.mem.Allocator,
        main: *const data.program_image.Admitted,
    ) Error!*Code {
        var attempt: Attempt = .{};
        return build(allocator, main, null, null, &attempt);
    }

    fn build(
        allocator: std.mem.Allocator,
        main: *const data.program_image.Admitted,
        projector: ?*const data.program_image.Admitted,
        bound: ?artifact.Digest,
        attempt: *Attempt,
    ) Error!*Code {
        var first: repr.Metered = .{ .parent = allocator };
        const owned = try first.allocator().create(Owned);
        errdefer allocator.destroy(owned);
        owned.metered = .{ .parent = allocator };
        const metered = owned.metered.allocator();
        owned.code = .{
            .main = try checked(metered, main, attempt),
            .projector = null,
            .image = main.identity(),
            .artifact = bound,
            .compiler = compiler.digest(),
        };
        const self = &owned.code;
        errdefer self.main.deinit();
        if (projector) |helper| {
            attempt.image = .projector;
            self.projector = try checked(metered, helper, attempt);
        }
        return self;
    }

    fn checked(
        allocator: std.mem.Allocator,
        admitted: *const data.program_image.Admitted,
        attempt: *Attempt,
    ) Error!*lower.Compiled {
        const compiled = try lower.compileAt(allocator, admitted, .{}, &attempt.block);
        errdefer compiled.deinit();
        if (builtin.is_test and attempt.image == .projector)
            if (Test.alter_projector) |alter| alter(compiled);
        _ = try verify.validate(allocator, .of(compiled), &attempt.at);
        return compiled;
    }

    pub fn qualifies(self: *const Code, digest: artifact.Digest) bool {
        const identity = compiler.digest();
        return self.boundTo(digest) and std.mem.eql(u8, &self.compiler, &identity);
    }

    pub fn boundTo(self: *const Code, digest: artifact.Digest) bool {
        const bound = self.artifact orelse return false;
        return std.mem.eql(u8, &bound, &digest);
    }

    pub fn projects(self: *Code, a: std.mem.Allocator, schema: u64) !bool {
        if (self.projected.load(.monotonic) == schema) return true;
        const helper = self.projector orelse return false;
        const program = helper.program;
        const entry = program.functions[@intCast(program.roots.entry)];
        if (entry.inputs.len != 1) return false;
        const input = entry.layout.slots[@intCast(entry.inputs[0])];
        if (!try sameSchema(a, self.main.program.schemas, schema, program.schemas, input))
            return false;
        self.projected.store(schema, .monotonic);
        return true;
    }

    pub fn sameSchema(
        a: std.mem.Allocator,
        left: []const data.program.Schema,
        left_root: u64,
        right: []const data.program.Schema,
        right_root: u64,
    ) !bool {
        const actual = try data.schema.encodeOwned(a, left, left_root);
        defer a.free(actual);
        const expected = try data.schema.encodeOwned(a, right, right_root);
        defer a.free(expected);
        return std.mem.eql(u8, actual, expected);
    }

    pub fn retain(self: *Code) void {
        const prior = self.references.fetchAdd(1, .monotonic);
        std.debug.assert(prior != 0 and prior != std.math.maxInt(usize));
    }

    pub fn release(self: *Code) void {
        const prior = self.references.fetchSub(1, .acq_rel);
        std.debug.assert(prior != 0);
        if (prior != 1) return;
        const owned: *Owned = @fieldParentPtr("code", self);
        if (self.projector) |helper| helper.deinit();
        self.main.deinit();
        if (self.admission) |core| core.release();
        owned.metered.parent.destroy(owned);
    }
};

const Owned = struct { metered: repr.Metered, code: Code };
