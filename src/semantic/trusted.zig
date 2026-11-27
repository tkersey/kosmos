const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const profile = @import("../base/profile.zig");
const tenure = @import("../interpreter_v2/tenure.zig");

pub const Error = error{InvalidState};

const Sealed = opaque {};

fn seal(core: *artifact.Core) *Sealed {
    return @ptrCast(core);
}

fn unseal(sealed: *Sealed) *artifact.Core {
    return @ptrCast(@alignCast(sealed));
}

pub fn view(handle: *const Artifact) Error!View {
    const live = tenure.held(handle) orelse return error.InvalidState;
    return .{ .core = unseal(live.sealed orelse return error.InvalidState) };
}

pub fn adopt(core: *artifact.Core) Artifact {
    return .{ .sealed = seal(core), .tenure = .issue() };
}

pub const Retained = struct { sealed: ?*Sealed, tenure: tenure.Tenure };

pub fn keep(admitted: ?artifact.Admitted) Retained {
    const kept_core = if (admitted) |owned| seal(owned.core.?) else null;
    return .{ .sealed = kept_core, .tenure = .issue() };
}

pub fn kept(retained: *const Retained) Error!View {
    const live = tenure.held(retained) orelse return error.InvalidState;
    return .{ .core = unseal(live.sealed orelse return error.InvalidState) };
}

pub fn release(retained: *Retained) void {
    const live = tenure.released(retained) orelse return;
    const sealed = live.sealed orelse return;
    live.sealed = null;
    unseal(sealed).release();
}

pub const View = struct {
    core: *artifact.Core,

    pub fn identity(self: View) artifact.Digest {
        return self.core.identity;
    }

    pub fn encodedLength(self: View) usize {
        return self.core.encoded_length;
    }

    pub fn bundle(self: View) artifact.Bundle {
        return self.core.content.value;
    }

    pub fn guest(self: View) ?artifact.Digest {
        return self.core.content.value.guest;
    }

    pub fn lineage(self: View) ?artifact.Lineage {
        return self.core.content.value.lineage;
    }

    pub fn approvedRoot(self: View) artifact.Digest {
        const ancestry = self.lineage() orelse return self.identity();
        return ancestry.root;
    }

    pub fn program(self: View) *const data.program_image.Admitted {
        return self.core.program;
    }

    pub fn bridge(self: View) profile.Bridge {
        return .{ .effects = self.core.program.program().effects };
    }

    pub fn helpers(self: View) [4]*const data.program_image.Admitted {
        return self.core.helpers;
    }

    pub fn executable(self: View) *const @import("../interpreter_v2/prepared.zig").Prepared {
        return &self.core.executable;
    }

    pub fn helperExecutable(
        self: View,
        index: usize,
    ) *const @import("../interpreter_v2/prepared.zig").Prepared {
        return &self.core.helper_executables[index];
    }

    pub fn same(self: View, other: View) bool {
        return self.core == other.core;
    }

    pub fn retain(self: View) !Artifact {
        try self.core.retain();
        return adopt(self.core);
    }

    pub fn borrow(self: View) artifact.Admitted {
        return .{
            .core = self.core,
            .content = self.core.content,
            .program = self.core.program,
            .helpers = self.core.helpers,
            .identity = self.core.identity,
        };
    }

    pub fn encode(self: View, a: std.mem.Allocator) ![]u8 {
        return artifact.encode(a, self.core.content.value);
    }

    pub fn storageBytes(self: View) !usize {
        return self.core.storageBytes();
    }
};

pub const Artifact = struct {
    sealed: ?*Sealed,
    tenure: tenure.Tenure,

    pub const Digest = artifact.Digest;
    pub const Bundle = artifact.Bundle;
    pub const Lineage = artifact.Lineage;

    pub fn init(a: std.mem.Allocator, bytes: []const u8, expected: Digest) !Artifact {
        const admitted = try artifact.Admitted.init(a, bytes, expected);
        return adopt(admitted.core.?);
    }

    pub fn deinit(self: *Artifact) void {
        const live = tenure.released(self) orelse return;
        const sealed = live.sealed orelse return;
        live.sealed = null;
        unseal(sealed).release();
    }

    pub fn discard(self: *Artifact) void {
        self.deinit();
    }

    pub fn clone(self: *const Artifact) !Artifact {
        return (try view(self)).retain();
    }

    pub fn identity(self: *const Artifact) Error!Digest {
        return (try view(self)).identity();
    }

    pub fn encodedLength(self: *const Artifact) Error!usize {
        return (try view(self)).encodedLength();
    }

    pub fn bundle(self: *const Artifact) Error!Bundle {
        return (try view(self)).bundle();
    }

    pub fn guest(self: *const Artifact) Error!?Digest {
        return (try view(self)).guest();
    }

    pub fn lineage(self: *const Artifact) Error!?Lineage {
        return (try view(self)).lineage();
    }

    pub fn approvedRoot(self: *const Artifact) Error!Digest {
        return (try view(self)).approvedRoot();
    }

    pub fn program(self: *const Artifact) Error!*const data.program_image.Admitted {
        return (try view(self)).program();
    }

    pub fn bridge(self: *const Artifact) Error!profile.Bridge {
        return (try view(self)).bridge();
    }

    pub fn helpers(self: *const Artifact) Error![4]*const data.program_image.Admitted {
        return (try view(self)).helpers();
    }

    pub fn encode(self: *const Artifact, a: std.mem.Allocator) ![]u8 {
        return (try view(self)).encode(a);
    }

    pub fn storageBytes(self: *const Artifact) !usize {
        return (try view(self)).storageBytes();
    }
};
