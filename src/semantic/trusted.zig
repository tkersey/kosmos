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

    pub fn canonical(self: View) !artifact.Admitted {
        const core = try self.acquire();
        return .{
            .core = core,
            .content = core.content,
            .program = core.program,
            .helpers = core.helpers,
            .identity = core.identity,
        };
    }

    pub fn encode(self: View, a: std.mem.Allocator) ![]u8 {
        return artifact.encode(a, self.core.content.value);
    }
};

pub fn canonical(selected: *const artifact.Admitted) !artifact.Admitted {
    return (try View.of(selected)).canonical();
}
