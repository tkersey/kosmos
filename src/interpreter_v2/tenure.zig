// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");

pub const Misuse = enum { released, stale };

pub const Tenure = if (builtin.is_test) Tracked else Untracked;
pub const Identity = if (builtin.is_test) struct { ledger: u64, serial: usize } else struct {};

pub const Result = struct {
    tenure: Tenure,

    pub fn issue() Result {
        return .{ .tenure = .issue() };
    }

    pub inline fn current(self: Result) bool {
        return self.tenure.current();
    }

    pub inline fn advance(self: *Result) bool {
        return self.tenure.advance();
    }

    pub inline fn release(self: *Result) bool {
        return self.tenure.release();
    }
};

comptime {
    if (!builtin.is_test) std.debug.assert(
        @sizeOf(Tenure) == 0 and @sizeOf(Identity) == 0 and @sizeOf(Result) == 0,
    );
}

pub const Ledger = struct {
    epochs: []u64,
    identity: u64,
    issued: usize = 0,
    misuse: ?Misuse = null,
    exhausted: bool = false,

    const released = std.math.maxInt(u64);

    pub fn init(epochs: []u64) Ledger {
        ledgers += 1;
        return .{ .epochs = epochs, .identity = ledgers };
    }

    pub fn install(self: *Ledger) void {
        std.debug.assert(installed == null);
        installed = self;
    }

    pub fn uninstall(self: *Ledger) void {
        std.debug.assert(installed == self);
        installed = null;
    }

    fn refuse(self: *Ledger, misuse: Misuse) bool {
        if (self.misuse == null) self.misuse = misuse;
        return false;
    }
};

threadlocal var installed: ?*Ledger = null;
threadlocal var ledgers: u64 = 0;

const Tracked = struct {
    ledger: u64,
    serial: usize,
    epoch: u64,

    const untracked: Tracked = .{ .ledger = 0, .serial = 0, .epoch = 0 };

    pub fn issue() Tracked {
        const ledger = installed orelse return untracked;
        if (ledger.issued == ledger.epochs.len) {
            ledger.exhausted = true;
            return untracked;
        }
        const serial = ledger.issued;
        ledger.epochs[serial] = 0;
        ledger.issued += 1;
        return .{ .ledger = ledger.identity, .serial = serial, .epoch = 0 };
    }

    fn recorded(self: Tracked) ?*Ledger {
        const ledger = installed orelse return null;
        return if (std.meta.eql(self, untracked)) null else ledger;
    }

    pub fn current(self: Tracked) bool {
        const ledger = self.recorded() orelse return true;
        if (self.ledger != ledger.identity or self.serial >= ledger.issued)
            return ledger.refuse(.released);
        const epoch = ledger.epochs[self.serial];
        if (epoch == Ledger.released) return ledger.refuse(.released);
        if (epoch != self.epoch) return ledger.refuse(.stale);
        return true;
    }

    pub fn identity(self: Tracked) Identity {
        return .{ .ledger = self.ledger, .serial = self.serial };
    }

    pub fn bears(self: Tracked, issued: Identity) bool {
        const ledger = installed orelse return true;
        if (!std.meta.eql(self.identity(), issued)) return ledger.refuse(.released);
        return self.current();
    }

    pub fn advance(self: *Tracked) bool {
        if (!self.current()) return false;
        const ledger = self.recorded() orelse return true;
        self.epoch += 1;
        ledger.epochs[self.serial] = self.epoch;
        return true;
    }

    pub fn release(self: *Tracked) bool {
        if (!self.current()) return false;
        const ledger = self.recorded() orelse return true;
        ledger.epochs[self.serial] = Ledger.released;
        return true;
    }
};

pub fn held(owner: anytype) ?@TypeOf(owner) {
    return if (owner.tenure.current()) owner else null;
}

pub fn released(owner: anytype) ?@TypeOf(owner) {
    return if (owner.tenure.release()) owner else null;
}

pub fn settled(transaction: anytype) ?@TypeOf(transaction) {
    const live = held(transaction) orelse return null;
    if (!live.issuer.tenure.bears(live.issuer_identity)) return null;
    if (!live.tenure.release()) return null;
    return if (live.issuer.tenure.advance()) live else null;
}

pub fn retire(owner: anytype) void {
    const retired = owner.tenure;
    owner.* = undefined;
    owner.tenure = retired;
}

const Untracked = struct {
    pub fn issue() Untracked {
        return .{};
    }

    pub inline fn identity(_: Untracked) Identity {
        return .{};
    }

    pub inline fn bears(_: Untracked, _: Identity) bool {
        return true;
    }

    pub inline fn current(_: Untracked) bool {
        return true;
    }

    pub inline fn advance(_: *Untracked) bool {
        return true;
    }

    pub inline fn release(_: *Untracked) bool {
        return true;
    }
};

test "a ledger refuses a released or stale session copy before it is touched" {
    var epochs: [4]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install();
    defer ledger.uninstall();
    var live = Tracked.issue();
    const stale = live;
    try std.testing.expect(live.advance());
    var copy = stale;
    try std.testing.expect(!copy.release());
    try std.testing.expectEqual(Misuse.stale, ledger.misuse.?);
    ledger.misuse = null;
    var moved = live;
    try std.testing.expect(moved.release());
    try std.testing.expect(!live.advance());
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    var other = Tracked.issue();
    try std.testing.expect(other.advance());
    try std.testing.expect(other.release());
    _ = Tracked.issue();
    _ = Tracked.issue();
    try std.testing.expect(!ledger.exhausted);
    try std.testing.expectEqual(Tracked.untracked, Tracked.issue());
    try std.testing.expect(ledger.exhausted);
}

test "an installed ledger refuses every tenure it does not record as live" {
    var epochs: [2]u64 = undefined;
    var earlier_epochs: [1]u64 = undefined;
    var earlier: Ledger = .init(&earlier_epochs);
    earlier.install();
    const foreign = Tracked.issue();
    earlier.uninstall();
    var ledger: Ledger = .init(&epochs);
    const before = Tracked.issue();
    ledger.install();
    defer ledger.uninstall();
    const Owner = struct { tenure: Tracked };
    const poisoned: Tracked = .{
        .ledger = 0xaaaa_aaaa_aaaa_aaaa,
        .serial = 0xaaaa_aaaa_aaaa_aaaa,
        .epoch = 0xaaaa_aaaa_aaaa_aaaa,
    };
    const unissued: Tracked = .{ .ledger = ledger.identity, .serial = 1, .epoch = 0 };
    for ([_]Tracked{ foreign, poisoned, unissued }) |refused| {
        ledger.misuse = null;
        var owner: Owner = .{ .tenure = refused };
        try std.testing.expectEqual(null, held(&owner));
        try std.testing.expectEqual(null, released(&owner));
        try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    }
    ledger.misuse = null;
    var predating: Owner = .{ .tenure = before };
    try std.testing.expectEqual(&predating, held(&predating).?);
    var live: Owner = .{ .tenure = Tracked.issue() };
    try std.testing.expectEqual(0, live.tenure.serial);
    try std.testing.expect(predating.tenure.advance());
    try std.testing.expect(predating.tenure.release());
    try std.testing.expectEqual(&live, held(&live).?);
    try std.testing.expectEqual(null, ledger.misuse);
    var copy = live;
    try std.testing.expectEqual(&copy, released(&copy).?);
    try std.testing.expectEqual(null, held(&live));
    try std.testing.expectEqual(null, released(&live));
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
}

test "a ledger refuses an issuer that no longer bears the identity a settle recorded" {
    var epochs: [2]u64 = undefined;
    var ledger: Ledger = .init(&epochs);
    ledger.install();
    defer ledger.uninstall();
    var first = Tracked.issue();
    const recorded = first.identity();
    try std.testing.expect(first.bears(recorded));
    try std.testing.expect(first.release());
    const second = Tracked.issue();
    try std.testing.expect(!second.bears(recorded));
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    ledger.misuse = null;
    try std.testing.expect(!first.bears(recorded));
    try std.testing.expectEqual(Misuse.released, ledger.misuse.?);
    ledger.misuse = null;
    try std.testing.expect(second.bears(second.identity()));
    try std.testing.expectEqual(null, ledger.misuse);
}
