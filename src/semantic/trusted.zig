const std = @import("std");
const data = @import("horos_data");
const artifact = @import("artifact.zig");
const profile = @import("../base/profile.zig");

pub const Error = error{InvalidState};

pub const View = struct {
    core: *artifact.Core,

    pub fn of(admitted: *const artifact.Admitted) Error!View {
        return .{ .core = admitted.core orelse return error.InvalidState };
    }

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

    pub fn acquire(self: View) !*artifact.Core {
        try self.core.retain();
        return self.core;
    }

    pub fn retain(self: View) !Artifact {
        return .{ .core = try self.acquire() };
    }

    pub fn encode(self: View, a: std.mem.Allocator) ![]u8 {
        return artifact.encode(a, self.core.content.value);
    }
};

pub const Artifact = struct {
    core: ?*artifact.Core,

    pub const Digest = artifact.Digest;
    pub const Bundle = artifact.Bundle;
    pub const Lineage = artifact.Lineage;

    pub fn init(a: std.mem.Allocator, bytes: []const u8, expected: Digest) !Artifact {
        const admitted = try artifact.Admitted.init(a, bytes, expected);
        std.debug.assert(admitted.core != null);
        return .{ .core = admitted.core };
    }

    pub fn deinit(self: *Artifact) void {
        const core = self.core orelse return;
        self.core = null;
        core.release();
    }

    pub fn clone(self: *const Artifact) !Artifact {
        if (self.core == null) return error.InvalidState;
        return self.view().retain();
    }

    pub fn view(self: *const Artifact) View {
        return .{ .core = self.core.? };
    }

    pub fn borrow(self: *const Artifact) artifact.Admitted {
        return borrowed(self.core.?);
    }

    pub fn identity(self: *const Artifact) Digest {
        return self.view().identity();
    }

    pub fn encodedLength(self: *const Artifact) usize {
        return self.view().encodedLength();
    }

    pub fn bundle(self: *const Artifact) Bundle {
        return self.view().bundle();
    }

    pub fn guest(self: *const Artifact) ?Digest {
        return self.view().guest();
    }

    pub fn lineage(self: *const Artifact) ?Lineage {
        return self.view().lineage();
    }

    pub fn approvedRoot(self: *const Artifact) Digest {
        return self.view().approvedRoot();
    }

    pub fn program(self: *const Artifact) *const data.program_image.Admitted {
        return self.view().program();
    }

    pub fn bridge(self: *const Artifact) profile.Bridge {
        return self.view().bridge();
    }

    pub fn helpers(self: *const Artifact) [4]*const data.program_image.Admitted {
        return self.view().helpers();
    }

    pub fn encode(self: *const Artifact, a: std.mem.Allocator) ![]u8 {
        return self.view().encode(a);
    }

    pub fn storageBytes(self: *const Artifact) !usize {
        return self.core.?.storageBytes();
    }
};

fn borrowed(core: *artifact.Core) artifact.Admitted {
    return .{
        .core = core,
        .content = core.content,
        .program = core.program,
        .helpers = core.helpers,
        .identity = core.identity,
    };
}
