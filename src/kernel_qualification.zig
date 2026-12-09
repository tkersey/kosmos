// Copyright (c) 2026 World contributors. MIT license.
const runtime = @import("semantic/session.zig");
const execution = @import("interpreter_v2/execution.zig");

comptime {
    _ = @import("kernel.zig");
}

pub var one_shot_probe: Probe = .{};

const Probe = struct {
    selected: runtime.Realization = .lockstep,
    perturb: bool = false,
    compared: u64 = 0,
    actual: u32 = 0,

    pub fn started(
        self: *Probe,
        session: *execution.Execution,
        prepared: *const runtime.Prepared,
    ) execution.Error!void {
        if (try prepared.code() != null) return error.InvalidState;
        self.actual = switch (session.realized) {
            .direct => 1,
            .core => |*core| if (core.driver.outer == .base) 2 else return error.InvalidState,
            .lockstep => |pair| blk: {
                if (pair.reference.driver.outer != .base) return error.InvalidState;
                self.compared = pair.compared_cuts;
                if (self.perturb) try pair.candidate.step();
                break :blk 3;
            },
        };
    }

    pub fn advanced(self: *Probe, session: *execution.Execution) void {
        if (session.realized == .lockstep) self.compared = session.realized.lockstep.compared_cuts;
    }
};

export fn probe_select(selected: u32, perturb: u32) void {
    one_shot_probe = .{
        .selected = switch (selected) {
            1 => .direct,
            2 => .core,
            else => .lockstep,
        },
        .perturb = perturb != 0,
    };
}

export fn probe_comparisons() u64 {
    return one_shot_probe.compared;
}

export fn probe_realization() u32 {
    return one_shot_probe.actual;
}
