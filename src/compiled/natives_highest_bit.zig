// Copyright (c) 2026 World contributors. MIT license.
const std = @import("std");
const natives = @import("natives.zig");
const repr = @import("repr.zig");
const Word = repr.Word;

fn integer(signature: natives.Signature, schema: u64) bool {
    return signature.schemas[@intCast(schema)] == .u64;
}

fn integers(signature: natives.Signature) ?natives.Parameters {
    for (signature.inputs) |input| if (!integer(signature, input)) return null;
    if (!integer(signature, signature.result)) return null;
    return @splat(0);
}

fn halvings(x: Word) u6 {
    return if (x <= 1) 0 else std.math.log2_int(Word, x);
}

pub const Entry = struct {
    pub const Event = enum { zero, start, halve };
    pub const arity = 1;
    pub const declines = false;

    pub fn shape(signature: natives.Signature) ?natives.Parameters {
        return integers(signature);
    }

    pub fn plan(context: *const natives.Context) ?natives.Plan {
        const x = context.inputs[0];
        var result: natives.Plan = .{};
        if (x == 0) {
            result.events[@backingInt(Event.zero)] = 1;
            return result;
        }
        const count = halvings(x);
        result.events[@backingInt(Event.start)] = 1;
        result.events[@backingInt(Event.halve)] = count;
        result.values[0] = @as(Word, 1) << count;
        return result;
    }

    pub fn commit(_: *natives.Context, plan_: natives.Plan) repr.Error!Word {
        return plan_.values[0];
    }
};

pub const Loop = struct {
    pub const Event = enum { halve, finish };
    pub const arity = 2;
    pub const declines = true;

    pub fn shape(signature: natives.Signature) ?natives.Parameters {
        return integers(signature);
    }

    pub fn plan(context: *const natives.Context) ?natives.Plan {
        const x = context.inputs[0];
        const bit = context.inputs[1];
        const count = halvings(x);
        const overflows = count != 0 and bit > @as(Word, std.math.maxInt(Word)) >> count;
        if (overflows and !natives.faulty(.faulting)) return null;
        var result: natives.Plan = .{};
        result.events[@backingInt(Event.halve)] = count;
        result.events[@backingInt(Event.finish)] = 1;
        result.values[0] = bit << count;
        return result;
    }

    pub fn commit(_: *natives.Context, plan_: natives.Plan) repr.Error!Word {
        return plan_.values[0];
    }
};
