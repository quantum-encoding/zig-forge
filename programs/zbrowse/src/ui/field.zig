//! A one-line text field: the address bar and the find bar.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const max_len = 8192;

pub const Field = struct {
    text: std.ArrayList(u8) = .empty,
    /// Byte positions, always between characters.
    cursor: usize = 0,
    anchor: usize = 0,
    focused: bool = false,
    /// Pixels the text is scrolled left by.
    scroll: f32 = 0,

    pub fn deinit(f: *Field, gpa: Allocator) void {
        f.text.deinit(gpa);
    }

    pub fn set(f: *Field, gpa: Allocator, s: []const u8) !void {
        f.text.clearRetainingCapacity();
        try f.insertClean(gpa, 0, s);
        f.cursor = f.text.items.len;
        f.anchor = f.cursor;
        f.scroll = 0;
    }

    pub fn selected(f: *const Field) [2]usize {
        return .{ @min(f.cursor, f.anchor), @max(f.cursor, f.anchor) };
    }

    pub fn selectedText(f: *const Field) []const u8 {
        const s = f.selected();
        return f.text.items[s[0]..s[1]];
    }

    pub fn selectAll(f: *Field) void {
        f.anchor = 0;
        f.cursor = f.text.items.len;
    }

    /// Control characters, line breaks among them, never enter a field.
    fn insertClean(f: *Field, gpa: Allocator, at_in: usize, s: []const u8) !void {
        var at = at_in;
        var i: usize = 0;
        while (i < s.len) {
            const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
            const end = @min(i + n, s.len);
            defer i = end;
            if (!std.unicode.utf8ValidateSlice(s[i..end])) continue;
            if (n == 1 and (s[i] < 0x20 or s[i] == 0x7F)) continue;
            if (f.text.items.len + n > max_len) break;
            try f.text.insertSlice(gpa, at, s[i..end]);
            at += n;
        }
        f.cursor = at;
        f.anchor = at;
    }

    pub fn insert(f: *Field, gpa: Allocator, s: []const u8) !void {
        f.deleteSelection();
        try f.insertClean(gpa, f.cursor, s);
    }

    pub fn deleteSelection(f: *Field) void {
        const s = f.selected();
        f.text.replaceRangeAssumeCapacity(s[0], s[1] - s[0], "");
        f.cursor = s[0];
        f.anchor = s[0];
    }

    fn left(f: *const Field, from: usize) usize {
        var i = from;
        while (i > 0) {
            i -= 1;
            if (f.text.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    fn right(f: *const Field, from: usize) usize {
        var i = from;
        while (i < f.text.items.len) {
            i += 1;
            if (i == f.text.items.len or f.text.items[i] & 0xC0 != 0x80) break;
        }
        return i;
    }

    fn isWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c >= 0x80 or c == '_';
    }

    fn wordLeft(f: *const Field, from: usize) usize {
        var i = from;
        while (i > 0 and !isWord(f.text.items[i - 1])) i -= 1;
        while (i > 0 and isWord(f.text.items[i - 1])) i -= 1;
        return i;
    }

    fn wordRight(f: *const Field, from: usize) usize {
        var i = from;
        while (i < f.text.items.len and !isWord(f.text.items[i])) i += 1;
        while (i < f.text.items.len and isWord(f.text.items[i])) i += 1;
        return i;
    }

    pub const Move = enum { left, right, word_left, word_right, home, end };

    pub fn move(f: *Field, m: Move, extend: bool) void {
        const s = f.selected();
        const to = switch (m) {
            .left => if (!extend and s[0] != s[1]) s[0] else f.left(f.cursor),
            .right => if (!extend and s[0] != s[1]) s[1] else f.right(f.cursor),
            .word_left => f.wordLeft(f.cursor),
            .word_right => f.wordRight(f.cursor),
            .home => 0,
            .end => f.text.items.len,
        };
        f.cursor = to;
        if (!extend) f.anchor = to;
    }

    pub fn delete(f: *Field, m: Move) void {
        if (f.cursor == f.anchor) f.move(m, true);
        f.deleteSelection();
    }
};

test "editing keeps to character boundaries and drops control characters" {
    const a = std.testing.allocator;
    var f: Field = .{};
    defer f.deinit(a);
    try f.set(a, "héllo\n world\x00");
    try std.testing.expectEqualStrings("héllo world", f.text.items);
    f.move(.home, false);
    f.move(.right, false);
    f.move(.right, false);
    try std.testing.expectEqual(@as(usize, 3), f.cursor);
    f.delete(.left);
    try std.testing.expectEqualStrings("hllo world", f.text.items);
    f.move(.end, false);
    f.delete(.word_left);
    try std.testing.expectEqualStrings("hllo ", f.text.items);
    f.selectAll();
    try f.insert(a, "x");
    try std.testing.expectEqualStrings("x", f.text.items);
    try f.insert(a, "\xff\xfeok");
    try std.testing.expectEqualStrings("xok", f.text.items);
}
