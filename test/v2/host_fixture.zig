const std = @import("std");
const horos = @import("horos");
const data = horos.data;
const a = std.testing.allocator;
pub const argument = [_]u8{ 42, 0, 0, 0, 0, 0, 0, 0 };
const kosmos = @import("kosmos");
const Host = kosmos.Host;
pub const capacities: Host.Capacities = .{
    .prepared = 4,
    .resident = 4,
    .runtime = 2,
    .experiment = 2,
};

pub fn image(external: bool) ![]u8 {
    var b = horos.source.Builder.init(a);
    defer b.deinit();
    const integer = try b.scalar(u64);
    const unit = try b.scalar(void);
    const effect = try b.effect(.{
        .identity = "publication/test",
        .payload = unit,
        .result = unit,
    });
    const entry = try b.declare(&.{integer}, integer, if (external) &.{effect} else &.{}, &.{});
    const returned = try b.pure(try b.reference(b.parameter(entry, 0)));
    const body = if (external)
        try b.bind(try b.variable(unit), try b.term(.{ .perform = .{
            .effect = effect,
            .payload = try b.constant(void, {}),
        } }), returned)
    else
        try b.term(.{ .yield_then = returned });
    try b.define(entry, body);
    var compiled = try horos.program.compile(a, b.module(entry, unit));
    defer compiled.deinit();
    const bytes = try a.alloc(u8, try data.program_image.encodedLength(compiled.program));
    errdefer a.free(bytes);
    _ = try compiled.encode(a, bytes);
    return bytes;
}

pub fn release(host: *Host) void {
    host.destroy() catch |err| std.debug.panic("{s}", .{@errorName(err)});
}

pub const Fixture = struct {
    host: *Host,
    program: []u8,
    prepared: kosmos.Prepared,

    pub fn init(external: bool, realization: kosmos.Realization) !Fixture {
        const host = try Host.create(a, capacities);
        errdefer release(host);
        const program = try image(external);
        errdefer a.free(program);
        return .{
            .host = host,
            .program = program,
            .prepared = try host.prepare(a, program, realization),
        };
    }
    pub fn deinit(self: *Fixture) void {
        release(self.host);
        a.free(self.program);
    }
    pub fn start(self: *Fixture) !kosmos.Resident {
        return self.host.start(self.prepared, a, &argument, null).result;
    }
    pub fn restore(self: *Fixture, state: []const u8) !kosmos.Resident {
        return self.host.restore(self.prepared, a, state, kosmos.packaged_root, null).result;
    }
    pub fn publish(
        self: *Fixture,
        resident: kosmos.Resident,
        control: kosmos.Control,
        quantum: ?u64,
    ) !Published {
        return .read(try self.host.publish(resident, .{ .encoded = a }, control, .{
            .quantum = quantum,
            .checkpoint = .receipt,
        }).result);
    }
};

pub const Published = struct {
    publication: kosmos.Publication,
    outcome: data.invocation.Owned(data.invocation.Outcome),

    pub fn read(publication: kosmos.Publication) !Published {
        errdefer releasePublication(publication);
        const encoded = publication.outcome.encoded;
        const outcome = try data.invocation.decode(data.invocation.Outcome, a, encoded);
        return .{ .publication = publication, .outcome = outcome };
    }
    pub fn receipt(self: *const Published) kosmos.Checkpoint {
        return self.publication.checkpoint.?;
    }
    pub fn deinit(self: *Published) void {
        self.outcome.deinit();
        releasePublication(self.publication);
    }
};

pub fn releasePublication(publication: kosmos.Publication) void {
    a.free(publication.outcome.encoded);
    if (publication.checkpoint) |receipt| a.free(receipt.state);
}
