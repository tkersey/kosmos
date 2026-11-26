// Copyright (c) 2026 World contributors. MIT license.
pub fn close(slot: anytype) !void {
    const resident = &slot.*.?;
    resident.abandonFenced() catch |refused| switch (refused) {
        error.InvalidState => try resident.close(),
        else => return refused,
    };
    slot.* = null;
}
