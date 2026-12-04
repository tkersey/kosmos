// Copyright (c) 2026 World contributors. MIT license.
//! Error and observation vocabulary shared by the current execution machinery.
const data = @import("horos_data");

pub const Error = data.program_image.Error || data.state_admission.Error ||
    data.invocation.Error || data.scalar.Error || error{UnsupportedTransition};

pub const ResourceError = error{ OutOfMemory, Capacity };

pub fn resourceFailure(failure: anyerror) ?ResourceError {
    return switch (failure) {
        error.OutOfMemory => error.OutOfMemory,
        error.Capacity => error.Capacity,
        else => null,
    };
}

pub const Realization = enum { core, direct, lockstep };
pub const default_realization: Realization = .direct;

pub const ExpectedReply = struct {
    identity: [32]u8,
    effect: data.program.Id,
    pub fn fromRequest(request: data.invocation.Request) ExpectedReply {
        return .{ .identity = request.request_identity, .effect = request.binding.effect };
    }
};

pub const Observation = union(enum) {
    progressed,
    yielded,
    requested: struct { effect: data.program.Id, payload: data.graph.Value },
    completed: data.graph.Value,
    failed: data.graph.Value,
    cancelled: data.invocation.Reason,
};

pub const CapturePhase = enum {
    base,
    fallback,
    initial,
    parked,
    replied,
    stored,
    stored_replied,
    finished,
    yielded,
};

pub const CapturePhases = struct {
    base: u64 = 0,
    fallback: u64 = 0,
    initial: u64 = 0,
    parked: u64 = 0,
    replied: u64 = 0,
    stored: u64 = 0,
    stored_replied: u64 = 0,
    finished: u64 = 0,
    yielded: u64 = 0,

    pub fn count(self: *CapturePhases, phase: CapturePhase) void {
        switch (phase) {
            inline else => |tag| @field(self, @tagName(tag)) +|= 1,
        }
    }
};

/// Work counters are observations, never serialized state or execution limits.
pub const Statistics = struct {
    /// Counts include failed attempts and are never restored by rollback.
    state_projections: u64 = 0,
    fresh_start_captures: u64 = 0,
    reused_start_captures: u64 = 0,
    start_capture_phases: CapturePhases = .{},
    end_capture_phases: CapturePhases = .{},
    pending_bindings: u64 = 0,
    expected_binding_checks: u64 = 0,
    reused_expected_bindings: u64 = 0,
    transitions: u64 = 0,
    base_transitions: u64 = 0,
    dispatches: u64 = 0,
    batched_scalar_operations: u64 = 0,
    tail_frame_reuses: u64 = 0,
    tail_frame_reuse_fallbacks: u64 = 0,
    stack_argument_calls: u64 = 0,
    heap_argument_calls: u64 = 0,
    early_blob_collections: u64 = 0,
    direct_clauses: u64 = 0,
    one_shot_captures: u64 = 0,
    multi_templates: u64 = 0,
    branch_activations: u64 = 0,
    storage: @import("store.zig").Statistics = .{},
    snapshot: data.graph_order.Statistics = .{},
};
