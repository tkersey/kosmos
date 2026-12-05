// Copyright (c) 2026 World contributors. MIT license.
const lower = @import("lower.zig");

pub const Alteration = enum(u32) { constant = 1, source = 2 };

pub fn apply(alteration: Alteration, compiled: *lower.Compiled) bool {
    return switch (alteration) {
        .constant => exchangeConstant(compiled),
        .source => shiftSource(compiled),
    };
}

fn exchangeConstant(compiled: *lower.Compiled) bool {
    const literals = compiled.program.constants;
    for (@constCast(compiled.image.ops)) |*op| {
        if (op.code != .constant) continue;
        const literal = literals[@intCast(op.immediate)];
        for (literals, 0..) |other, i| {
            if (i == op.immediate or other.schema != literal.schema) continue;
            op.immediate = i;
            return true;
        }
    }
    return false;
}

fn shiftSource(compiled: *lower.Compiled) bool {
    compiled.program.roots.result +%= 1;
    return true;
}
