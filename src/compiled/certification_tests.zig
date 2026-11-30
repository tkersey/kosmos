// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const data = @import("horos_data");
const protocol = data.invocation;
const boundary = @import("../boundary/host.zig");
const attempts = @import("../semantic/certification.zig");
const projection = @import("../semantic/projection.zig");
const w6 = @import("w6.zig");
const guest = @import("guest.zig");
const Host = w6.Public.Host;
const Diagnostics = w6.Public.Diagnostics;
const Certification = Diagnostics.Certification;
const a = std.testing.allocator;
const issuer = 7;

fn restore(host: *Host, prepared: boundary.Prepared) !boundary.Resident {
    return host.restore(prepared, a, w6.state, boundary.packaged_root, null).result;
}

const Driven = struct {
    control: protocol.Control = .none,
    reply: ?[]u8 = null,
    finished: bool = false,
    replied: usize = 0,
    requested: bool = false,

    fn deinit(self: *Driven) void {
        if (self.reply) |bytes| a.free(bytes);
        self.* = undefined;
    }

    fn next(self: *Driven, encoded: []const u8) !void {
        var decoded = try protocol.decode(protocol.Outcome, a, encoded);
        defer decoded.deinit();
        if (self.reply) |bytes| a.free(bytes);
        self.reply = null;
        self.requested = decoded.value == .requested;
        self.control = switch (decoded.value) {
            .progressed => .none,
            .yielded => .resume_yield,
            .requested => |pending| control: {
                if (self.replied >= w6.replies.len) return error.MissingReply;
                var request = try protocol.decode(protocol.Request, a, pending.request);
                defer request.deinit();
                const reply = try a.dupe(u8, w6.replies[self.replied]);
                @memcpy(reply[20..52], &request.value.request_identity);
                self.replied += 1;
                self.reply = reply;
                break :control .{ .reply = reply };
            },
            else => finished: {
                self.finished = true;
                break :finished .none;
            },
        };
    }
};

fn publishArmed(
    host: *Host,
    resident: boundary.Resident,
    driven: *Driven,
    key: Certification.Key,
) ![]u8 {
    try Certification.arm(host, resident, key);
    const published = try host.publish(resident, .{ .encoded = a }, driven.control, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    try driven.next(published.outcome.encoded);
    return (try Certification.evidence(host, resident, a, key)) orelse error.MissingEvidence;
}

fn verdictOf(host: *Host, prepared: boundary.Prepared, record: []const u8) !Certification.Verdict {
    const replayed = try Certification.replay(host, prepared, a, record, std.math.maxInt(u64));
    return replayed.verdict orelse error.Suspended;
}

fn mutated(record: []const u8, comptime change: fn (*attempts.Step) void) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    const steps = try a.dupe(attempts.Step, decoded.value.steps);
    defer a.free(steps);
    change(&steps[0]);
    var value = decoded.value;
    value.steps = steps;
    return projection.encode(attempts.Record, a, value);
}

fn flipOutcome(step: *attempts.Step) void {
    const outcome = &step.result.published.outcome;
    outcome[outcome.len - 1] ^= 1;
}

fn chargeOne(step: *attempts.Step) void {
    step.work += 1;
}

fn flipEnd(record: []const u8) ![]u8 {
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    var end = value.end.?;
    end[end.len - 1] ^= 1;
    value.end = end;
    return projection.encode(attempts.Record, a, value);
}

test "rewritten execution waits for an attached publication owner" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("owner test Host");
    const decodes = guest.Test.decodes;
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("owner test preparation");
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    const unowned = try restore(host, prepared);
    defer host.discardResident(unowned) catch @panic("unowned resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, unowned)).executor);
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    try std.testing.expectEqual(null, try Certification.planned(host, prepared));
    try std.testing.expectEqual(decodes, guest.Test.decodes);
    try std.testing.expectError(error.InvalidState, Certification.arm(host, unowned, .{
        .issuer = issuer,
        .sequence = 1,
    }));
    try Certification.attach(host, issuer);
    try std.testing.expectError(error.InvalidState, Certification.attach(host, issuer + 1));
    const owned = try restore(host, prepared);
    defer host.discardResident(owned) catch @panic("owned resident");
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, owned)).executor);
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .compiled);
    try std.testing.expect(guest.Test.decodes > decodes);
    try Certification.detach(host);
    const published = try host.publish(owned, .{ .encoded = a }, .none, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(published.outcome.encoded);
    const physical = try Diagnostics.physical(host, owned);
    try std.testing.expectEqual(.base, physical.executor);
    try std.testing.expectEqual(1, physical.deopts.retired);
}

test "a fenced pair prepares and restores on base without compiling" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("fenced Host");
    try Certification.attach(host, issuer);
    const packaged = @import("packaged_runtime").bytes;
    try Certification.importFence(host, .{
        .artifact = @import("../semantic/artifact.zig").digest(packaged),
        .compiler = @import("identity.zig").digest(),
        .code = @splat(0),
    });
    const decodes = guest.Test.decodes;
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("fenced preparation");
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("fenced resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, resident)).executor);
    try std.testing.expect(try Diagnostics.selection(host, prepared) == .pending);
    try std.testing.expectEqual(null, try Certification.planned(host, prepared));
    try std.testing.expectEqual(decodes, guest.Test.decodes);
}

test "every W6 publication on T agrees with its own base replay from the live start" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("agreement Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("agreement preparation");
    const pair = (try Certification.planned(host, prepared)).?;
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("agreement resident");
    var driven: Driven = .{};
    defer driven.deinit();
    var compiled: u64 = 0;
    var publications: u64 = 0;
    while (!driven.finished) : (publications += 1) {
        if (publications == w6.publications_max) return error.TooManyPublications;
        const record = try publishArmed(host, resident, &driven, .{
            .issuer = issuer,
            .sequence = publications + 1,
        });
        defer a.free(record);
        const verdict = try verdictOf(host, prepared, record);
        try std.testing.expect(verdict == .agreement);
        try std.testing.expect(std.meta.eql(pair, verdict.agreement.pair.?));
        compiled += verdict.agreement.compiled;
    }
    try std.testing.expectEqual(11, publications);
    try std.testing.expect(compiled != 0);
    try std.testing.expectEqual(3, driven.replied);
    try std.testing.expect(!try Certification.fenced(host, pair));
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, resident)).executor);
}

test "a matched-start difference fences the pair without intercepting a committed request" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 2, .runtime = 0 });
    defer host.destroy() catch @panic("fence Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("fence preparation");
    const pair = (try Certification.planned(host, prepared)).?;
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("fence resident");
    var driven: Driven = .{};
    defer driven.deinit();
    var sequence: u64 = 1;
    var record = try publishArmed(host, resident, &driven, .{ .issuer = issuer, .sequence = 1 });
    while (!driven.requested) {
        a.free(record);
        sequence += 1;
        record = try publishArmed(host, resident, &driven, .{
            .issuer = issuer,
            .sequence = sequence,
        });
    }
    defer a.free(record);
    const charged = try mutated(record, chargeOne);
    defer a.free(charged);
    const work = try verdictOf(host, prepared, charged);
    try std.testing.expectEqual(attempts.Field.work, work.mismatch.field);
    const ended = try flipEnd(record);
    defer a.free(ended);
    const final = try verdictOf(host, prepared, ended);
    try std.testing.expectEqual(attempts.Field.end, final.mismatch.field);
    try std.testing.expectEqual(1, final.mismatch.step);
    const altered = try mutated(record, flipOutcome);
    defer a.free(altered);
    const verdict = try verdictOf(host, prepared, altered);
    try std.testing.expectEqual(attempts.Field.outcome, verdict.mismatch.field);
    try std.testing.expectEqual(0, verdict.mismatch.step);
    try std.testing.expect(std.meta.eql(pair, verdict.mismatch.pair));
    try std.testing.expect(!try Certification.fenced(host, pair));
    var foreign = verdict;
    foreign.mismatch.key.issuer = issuer + 1;
    try std.testing.expectError(error.InvalidState, Certification.fence(host, foreign));
    try Certification.fence(host, verdict);
    try std.testing.expect(try Certification.fenced(host, pair));
    try std.testing.expectEqual(.compiled, (try Diagnostics.physical(host, resident)).executor);
    const answered = try host.publish(resident, .{ .encoded = a }, driven.control, .{
        .quantum = w6.quantum,
    }).result;
    defer a.free(answered.outcome.encoded);
    const physical = try Diagnostics.physical(host, resident);
    try std.testing.expectEqual(.base, physical.executor);
    try std.testing.expectEqual(1, physical.deopts.retired);
    const later = try restore(host, prepared);
    defer host.discardResident(later) catch @panic("fenced resident");
    try std.testing.expectEqual(.base, (try Diagnostics.physical(host, later)).executor);
}

test "a two-phase turn certifies as one attempt and an open turn yields no verdict" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("turn Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("turn preparation");
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("turn resident");
    const key: Certification.Key = .{ .issuer = issuer, .sequence = 1 };
    try Certification.arm(host, resident, key);
    try host.beginAdvance(resident, .none, w6.quantum, null).result;
    const open = (try Certification.evidence(host, resident, a, key)).?;
    defer a.free(open);
    const pending = try verdictOf(host, prepared, open);
    try std.testing.expectEqual(attempts.Reason.open, pending.incomplete.reason);
    try std.testing.expectError(error.InvalidState, Certification.fence(host, pending));
    try Certification.adopt(host, resident, open);
    var progress: boundary.Pump = .suspended;
    var pumps: usize = 0;
    while (progress == .suspended) : (pumps += 1) {
        if (pumps == w6.exchanges_max) return error.TooManyPumps;
        progress = try host.pump(resident, 1 << 32).result;
    }
    try std.testing.expect(progress == .cut);
    const finished = try host.publish(resident, .{ .encoded = a }, .none, .{
        .quantum = 0,
    }).result;
    defer a.free(finished.outcome.encoded);
    const record = (try Certification.evidence(host, resident, a, key)).?;
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    try std.testing.expect(!decoded.value.open and decoded.value.steps.len == pumps + 2);
    const verdict = try verdictOf(host, prepared, record);
    try std.testing.expect(verdict == .agreement);
    try std.testing.expect(verdict.agreement.compiled != 0);
    try std.testing.expectEqual(null, try Certification.evidence(host, resident, a, key));
}

test "an attempt without its live start or with a lost step never certifies" {
    const host = try Host.create(a, .{ .prepared = 1, .resident = 1, .runtime = 0 });
    defer host.destroy() catch @panic("incomplete Host");
    try Certification.attach(host, issuer);
    const prepared = try host.prepare(a, w6.image, .core);
    defer host.releasePrepared(prepared) catch @panic("incomplete preparation");
    const resident = try restore(host, prepared);
    defer host.discardResident(resident) catch @panic("incomplete resident");
    var driven: Driven = .{};
    defer driven.deinit();
    const record = try publishArmed(host, resident, &driven, .{ .issuer = issuer, .sequence = 1 });
    defer a.free(record);
    var decoded = try attempts.read(a, record);
    defer decoded.deinit();
    var value = decoded.value;
    value.start = null;
    const startless = try projection.encode(attempts.Record, a, value);
    defer a.free(startless);
    const missing = try verdictOf(host, prepared, startless);
    try std.testing.expectEqual(attempts.Reason.start, missing.incomplete.reason);
    value.start = decoded.value.start;
    value.lost = true;
    const lost = try projection.encode(attempts.Record, a, value);
    defer a.free(lost);
    const dropped = try verdictOf(host, prepared, lost);
    try std.testing.expectEqual(attempts.Reason.capture, dropped.incomplete.reason);
    value.lost = false;
    value.key.issuer = 0;
    const anonymous = try projection.encode(attempts.Record, a, value);
    defer a.free(anonymous);
    const refused = Certification.replay(host, prepared, a, anonymous, std.math.maxInt(u64));
    try std.testing.expectError(error.InvalidInput, refused);
    const partial = try Certification.replay(host, prepared, a, record, 0);
    try std.testing.expectEqual(null, partial.verdict);
    try std.testing.expectEqual(null, try Certification.evidence(host, resident, a, .{
        .issuer = issuer,
        .sequence = 2,
    }));
}
