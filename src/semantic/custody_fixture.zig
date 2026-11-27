const std = @import("std");
const tenure = @import("../interpreter_v2/tenure.zig");
const preparation = @import("../interpreter_v2/prepared.zig");

pub const Holder = struct {
    bytes: []u8,
    journal: Journal,
    tenure: tenure.Tenure,

    pub fn begin(_: *Holder) Transaction {
        unreachable;
    }
    pub fn lease(_: *Holder) Lease {
        unreachable;
    }
    pub fn receipt(_: *Holder) *Receipt {
        unreachable;
    }
    pub fn sealed(_: *Holder) *Sealed {
        unreachable;
    }
    pub fn forged(_: *Holder) *Forged {
        unreachable;
    }
    pub fn closable(_: *Holder) *Closable {
        unreachable;
    }
    pub fn viewed(_: *Holder) *Viewed {
        unreachable;
    }
    pub fn released(_: *Holder) Released {
        unreachable;
    }
    pub fn result(_: *Holder) Result {
        unreachable;
    }
    pub fn composed(_: *Holder) Composed {
        unreachable;
    }
    pub fn plain(_: *Holder) Plain {
        unreachable;
    }
    pub fn releasing(_: *Holder) Releasing {
        unreachable;
    }
    pub fn parted(_: *Holder) Parted {
        unreachable;
    }
    pub fn configure(_: *Holder, _: Options, _: Lent) void {}
};

const Journal = struct { marks: []usize };

pub const Transaction = struct {
    mark: usize,

    pub fn commit(_: *Transaction, _: *Holder) void {}
};

pub const Lease = struct { core: *preparation.Core };

pub const Receipt = opaque {
    pub const Storage = struct { length: usize };

    pub fn deinit(_: *Receipt) void {}
};

pub const Sealed = opaque {
    pub const Storage = struct { bytes: []u8, tenure: tenure.Tenure };

    pub fn deinit(self: *Sealed) void {
        _ = tenure.released(tenure.unseal(Sealed, self) orelse return);
    }
};

pub const Forged = opaque {
    pub const Storage = struct { bytes: []u8, tenure: tenure.Tenure };
    const Actual = struct { bytes: []u8 };

    pub fn deinit(self: *Forged) void {
        const actual: *Actual = @ptrCast(@alignCast(self));
        actual.* = undefined;
    }
};

pub const Minted = opaque {
    pub const Storage = struct { bytes: []u8, tenure: tenure.Tenure };

    pub fn deinit(self: *Minted) void {
        _ = tenure.released(tenure.unseal(Minted, self) orelse return);
    }
};

pub fn mint(storage: *Minted.Storage) *Minted {
    const minted: *Minted = @ptrCast(storage);
    return minted;
}

pub const Addressed = opaque {
    pub const Storage = struct { bytes: []u8, tenure: tenure.Tenure };

    pub fn deinit(self: *Addressed) void {
        _ = tenure.released(tenure.unseal(Addressed, self) orelse return);
    }
};

pub fn address(location: usize) *Addressed {
    const addressed: *Addressed = @ptrFromInt(location);
    return addressed;
}

pub const Closable = opaque {
    pub fn close(_: *const Closable) void {}
};

pub const Viewed = opaque {
    pub fn view(_: *const Viewed) u8 {
        unreachable;
    }
};

pub const Released = struct {
    bytes: []u8,

    pub fn deinit(_: *Released) void {}
};

pub const Result = struct {
    bytes: []u8,
    receipt: ?*Sealed,

    pub fn deinit(_: *Result) void {}
};

pub const Composed = union(enum) {
    result: Result,
    none,

    pub fn deinit(_: *Composed) void {}
};

pub const Plain = union(enum) { result: Result, bytes: []u8 };

pub const Releasing = struct {
    bytes: []u8,

    pub fn deinit(_: *Releasing, _: *Holder) void {}
};

pub const Parted = struct {
    bytes: []u8,
    transaction: *Transaction,

    pub fn deinit(_: *Parted) void {}
};

pub const Options = struct { buffer: []u8, context: *anyopaque };

pub const Lent = struct { holder: *Holder };

pub const Pool = struct {
    head: ?*Block = null,

    pub const Block = struct { next: ?*Block };

    pub fn allocator(_: *Pool) std.mem.Allocator {
        unreachable;
    }
};
