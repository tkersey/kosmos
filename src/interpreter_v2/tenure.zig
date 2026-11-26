// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const builtin = @import("builtin");

pub const Misuse = enum { released, stale };

pub const Tenure = if (builtin.is_test) Tracked else Untracked;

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

    fn holder(self: Tracked) ?*Ledger {
        const ledger = installed orelse return null;
        return if (self.ledger == ledger.identity) ledger else null;
    }

    pub fn current(self: Tracked) bool {
        const ledger = self.holder() orelse return true;
        if (self.serial >= ledger.issued) return ledger.refuse(.stale);
        const epoch = ledger.epochs[self.serial];
        if (epoch == Ledger.released) return ledger.refuse(.released);
        if (epoch != self.epoch) return ledger.refuse(.stale);
        return true;
    }

    pub fn advance(self: *Tracked) bool {
        if (!self.current()) return false;
        const ledger = self.holder() orelse return true;
        self.epoch += 1;
        ledger.epochs[self.serial] = self.epoch;
        return true;
    }

    pub fn release(self: *Tracked) bool {
        if (!self.current()) return false;
        const ledger = self.holder() orelse return true;
        ledger.epochs[self.serial] = Ledger.released;
        return true;
    }
};

const Untracked = struct {
    pub fn issue() Untracked {
        return .{};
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
