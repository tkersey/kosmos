// Copyright (c) 2026 World contributors. MIT license.
const repr = @import("repr.zig");
const natives = @import("natives.zig");
const Word = repr.Word;

pub const Cursor = struct {
    word: Word,
    exclusive: bool,

    pub fn owned(word: Word) Cursor {
        return .{ .word = word, .exclusive = repr.unique(word) };
    }

    pub fn tag(self: Cursor) u32 {
        return repr.header(self.word).len;
    }

    pub fn read(self: Cursor, index: usize) Word {
        return repr.fields(self.word)[index];
    }

    pub fn child(self: Cursor, index: usize) Cursor {
        const word = self.read(index);
        return .{ .word = word, .exclusive = self.exclusive and repr.unique(word) };
    }

    pub fn writable(self: Cursor) ?Writable {
        if (!self.exclusive and !natives.faulty(.shared_write)) return null;
        return .{ .word = self.word };
    }
};

pub const Writable = struct {
    word: Word,

    pub fn set(self: Writable, index: usize, value: Word) void {
        repr.fields(self.word)[index] = value;
    }
};
