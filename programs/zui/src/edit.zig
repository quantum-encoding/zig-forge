//! A single-line UTF-8 edit buffer: the editing logic of zig_tui's `text_input` (insert,
//! backspace, delete, Left/Right, Home/End, Ctrl+A/E/U), moved from bytes to code points. The
//! cursor is a byte offset that always sits on a code point boundary; control characters and
//! ill-formed UTF-8 never enter the buffer. Text taken out is overwritten with zeros, so a
//! password field holds what it shows and nothing it held before.

const std = @import("std");

pub const Edit = struct {
    buf: [capacity]u8 = @splat(0),
    len: usize = 0,
    cursor: usize = 0,

    /// A path at its longest.
    pub const capacity = 4096;

    pub fn text(self: *const Edit) []const u8 {
        return self.buf[0..self.len];
    }

    /// Insert the well-formed, printable code points of `s` at the cursor, as many as fit.
    /// True when anything was inserted.
    pub fn insert(self: *Edit, s: []const u8) bool {
        var any = false;
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch {
                i += 1;
                continue;
            };
            if (i + n > s.len) break;
            const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
                i += 1;
                continue;
            };
            defer i += n;
            if (isControl(cp)) continue;
            if (self.len + n > capacity) break;
            std.mem.copyBackwards(u8, self.buf[self.cursor + n .. self.len + n], self.buf[self.cursor..self.len]);
            @memcpy(self.buf[self.cursor..][0..n], s[i .. i + n]);
            self.len += n;
            self.cursor += n;
            any = true;
        }
        return any;
    }

    /// Byte length of the code point that ends at `at`.
    fn before(self: *const Edit, at: usize) usize {
        var k = at - 1;
        while (k > 0 and self.buf[k] & 0xC0 == 0x80) k -= 1;
        return at - k;
    }

    /// Byte length of the code point that starts at `at`.
    fn after(self: *const Edit, at: usize) usize {
        return std.unicode.utf8ByteSequenceLength(self.buf[at]) catch 1;
    }

    fn remove(self: *Edit, at: usize, n: usize) void {
        std.mem.copyForwards(u8, self.buf[at .. self.len - n], self.buf[at + n .. self.len]);
        self.len -= n;
        std.crypto.secureZero(u8, self.buf[self.len..][0..n]);
    }

    pub fn backspace(self: *Edit) bool {
        if (self.cursor == 0) return false;
        const n = self.before(self.cursor);
        self.cursor -= n;
        self.remove(self.cursor, n);
        return true;
    }

    pub fn delete(self: *Edit) bool {
        if (self.cursor == self.len) return false;
        self.remove(self.cursor, self.after(self.cursor));
        return true;
    }

    pub fn left(self: *Edit) bool {
        if (self.cursor == 0) return false;
        self.cursor -= self.before(self.cursor);
        return true;
    }

    pub fn right(self: *Edit) bool {
        if (self.cursor == self.len) return false;
        self.cursor += self.after(self.cursor);
        return true;
    }

    pub fn home(self: *Edit) bool {
        const moved = self.cursor != 0;
        self.cursor = 0;
        return moved;
    }

    pub fn end(self: *Edit) bool {
        const moved = self.cursor != self.len;
        self.cursor = self.len;
        return moved;
    }

    pub fn clear(self: *Edit) bool {
        const changed = self.len != 0;
        std.crypto.secureZero(u8, &self.buf);
        self.len = 0;
        self.cursor = 0;
        return changed;
    }

    pub fn set(self: *Edit, s: []const u8) void {
        _ = self.clear();
        _ = self.insert(s);
    }

    /// Code points before the cursor.
    pub fn cursorChars(self: *const Edit) usize {
        return std.unicode.utf8CountCodepoints(self.buf[0..self.cursor]) catch self.cursor;
    }
};

/// Characters a key may not insert: C0 controls, DEL and C1 controls.
pub fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7F and cp < 0xA0);
}

const testing = std.testing;

test "text taken out leaves no copy in the buffer" {
    var e: Edit = .{};
    _ = e.insert("secret");
    _ = e.backspace();
    _ = e.home();
    _ = e.delete();
    try testing.expectEqualStrings("ecre", e.text());
    for (e.buf[e.len..]) |b| try testing.expectEqual(@as(u8, 0), b);
    _ = e.clear();
    for (e.buf) |b| try testing.expectEqual(@as(u8, 0), b);
}

test "insert and move by code points, never inside one" {
    var e: Edit = .{};
    try testing.expect(e.insert("naïve"));
    try testing.expectEqualStrings("naïve", e.text());
    try testing.expectEqual(@as(usize, 6), e.cursor);
    try testing.expect(e.left());
    try testing.expect(e.left());
    try testing.expect(e.left());
    try testing.expectEqual(@as(usize, 2), e.cursor); // before ï, which is two bytes
    try testing.expect(e.right());
    try testing.expectEqual(@as(usize, 4), e.cursor);
    try testing.expect(e.insert("€"));
    try testing.expectEqualStrings("naï€ve", e.text());
    try testing.expectEqual(@as(usize, 4), e.cursorChars());
    try testing.expect(e.home() and !e.home() and !e.left());
    try testing.expect(e.end() and !e.end() and !e.right());
}

test "backspace and delete remove whole code points" {
    var e: Edit = .{};
    e.set("a漢b");
    try testing.expect(e.left());
    try testing.expect(e.backspace());
    try testing.expectEqualStrings("ab", e.text());
    try testing.expectEqual(@as(usize, 1), e.cursor);
    try testing.expect(e.delete());
    try testing.expectEqualStrings("a", e.text());
    try testing.expect(!e.delete());
    try testing.expect(e.backspace() and !e.backspace());
    try testing.expectEqualStrings("", e.text());
}

test "controls and ill-formed UTF-8 never enter the buffer" {
    var e: Edit = .{};
    try testing.expect(!e.insert("\x1b[31m\x07"[0..1]));
    try testing.expect(e.insert("a\x00b\x7fc\xc2\x85d\xffe\xe2\x82"));
    try testing.expectEqualStrings("abcde", e.text());
}

test "a full buffer takes whole code points only" {
    var e: Edit = .{};
    var big: [Edit.capacity - 1]u8 = undefined;
    @memset(&big, 'x');
    try testing.expect(e.insert(&big));
    try testing.expect(!e.insert("é")); // two bytes, one left
    try testing.expect(e.insert("ab"));
    try testing.expectEqual(@as(usize, Edit.capacity), e.len);
    try testing.expectEqual(@as(u8, 'a'), e.text()[Edit.capacity - 1]);
}

test "property: random edits keep the buffer well-formed and the cursor on a boundary" {
    var prng = std.Random.DefaultPrng.init(0xed17);
    const r = prng.random();
    var e: Edit = .{};
    const pieces = [_][]const u8{ "a", "é", "漢", "\u{1F600}", "\xff", "\x08", " ", "z\xe2" };
    for (0..20000) |_| {
        switch (r.uintLessThan(u8, 8)) {
            0, 1 => _ = e.insert(pieces[r.uintLessThan(usize, pieces.len)]),
            2 => _ = e.backspace(),
            3 => _ = e.delete(),
            4 => _ = e.left(),
            5 => _ = e.right(),
            6 => _ = if (r.boolean()) e.home() else e.end(),
            else => if (r.uintLessThan(u8, 50) == 0) {
                _ = e.clear();
            },
        }
        try testing.expect(std.unicode.utf8ValidateSlice(e.text()));
        try testing.expect(e.cursor <= e.len);
        try testing.expect(std.unicode.utf8ValidateSlice(e.text()[0..e.cursor]));
    }
}
