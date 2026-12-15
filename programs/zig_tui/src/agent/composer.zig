//! The prompt composer: a multi-line UTF-8 editor with history and paste.
//!
//! Text is bytes; the caret is a byte offset that always sits on a code point boundary.
//! Lines are separated by '\n'. Pasted text keeps its newlines (they never submit) and
//! loses every control character except newline and tab.

const std = @import("std");
const core = @import("../core/core.zig");
const width = core.width;

pub const Composer = struct {
    allocator: std.mem.Allocator,
    text: std.ArrayListUnmanaged(u8) = .empty,
    caret: usize = 0,
    /// Position in the history while browsing it; null when editing a fresh line.
    hist_pos: ?usize = null,
    /// The fresh line set aside while browsing history.
    draft: std.ArrayListUnmanaged(u8) = .empty,
    /// Column the caret wants when moving between lines.
    goal_col: ?usize = null,

    pub fn init(allocator: std.mem.Allocator) Composer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Composer) void {
        self.text.deinit(self.allocator);
        self.draft.deinit(self.allocator);
    }

    pub fn isEmpty(self: *const Composer) bool {
        return self.text.items.len == 0;
    }

    pub fn clear(self: *Composer) void {
        self.text.clearRetainingCapacity();
        self.caret = 0;
        self.hist_pos = null;
        self.goal_col = null;
    }

    pub fn set(self: *Composer, s: []const u8) !void {
        self.text.clearRetainingCapacity();
        try self.text.appendSlice(self.allocator, s);
        self.caret = self.text.items.len;
        self.goal_col = null;
    }

    /// Take the text out (the caller owns it) and leave the composer empty.
    pub fn take(self: *Composer) ![]u8 {
        const out = try self.allocator.dupe(u8, self.text.items);
        self.clear();
        return out;
    }

    pub fn insert(self: *Composer, s: []const u8) !void {
        try self.text.insertSlice(self.allocator, self.caret, s);
        self.caret += s.len;
        self.goal_col = null;
        self.hist_pos = null;
    }

    pub fn insertCodepoint(self: *Composer, cp: u21) !void {
        if (width.isControl(cp)) return;
        var b: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &b) catch return;
        try self.insert(b[0..n]);
    }

    /// Insert pasted text: CRLF and CR become LF, other controls (ESC included) are dropped,
    /// invalid UTF-8 bytes become U+FFFD.
    pub fn paste(self: *Composer, s: []const u8) !void {
        var clean: std.ArrayListUnmanaged(u8) = .empty;
        defer clean.deinit(self.allocator);
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == '\r') {
                try clean.append(self.allocator, '\n');
                i += if (i + 1 < s.len and s[i + 1] == '\n') 2 else 1;
                continue;
            }
            if (c == '\n' or c == '\t') {
                try clean.append(self.allocator, c);
                i += 1;
                continue;
            }
            if (c < 0x20 or c == 0x7F) {
                i += 1;
                continue;
            }
            const n = std.unicode.utf8ByteSequenceLength(c) catch {
                try clean.appendSlice(self.allocator, "\u{FFFD}");
                i += 1;
                continue;
            };
            if (i + n > s.len) {
                try clean.appendSlice(self.allocator, "\u{FFFD}");
                break;
            }
            const cp = std.unicode.utf8Decode(s[i .. i + n]) catch {
                try clean.appendSlice(self.allocator, "\u{FFFD}");
                i += 1;
                continue;
            };
            if (!width.isControl(cp)) try clean.appendSlice(self.allocator, s[i .. i + n]);
            i += n;
        }
        try self.insert(clean.items);
    }

    fn prevBoundary(self: *const Composer, at: usize) usize {
        var i = at;
        while (i > 0) {
            i -= 1;
            if (self.text.items[i] & 0xC0 != 0x80) return i;
        }
        return 0;
    }

    fn nextBoundary(self: *const Composer, at: usize) usize {
        var i = at;
        if (i >= self.text.items.len) return self.text.items.len;
        i += 1;
        while (i < self.text.items.len and self.text.items[i] & 0xC0 == 0x80) i += 1;
        return i;
    }

    pub fn backspace(self: *Composer) void {
        if (self.caret == 0) return;
        const start = self.prevBoundary(self.caret);
        self.text.replaceRangeAssumeCapacity(start, self.caret - start, &.{});
        self.caret = start;
        self.goal_col = null;
    }

    pub fn delete(self: *Composer) void {
        if (self.caret >= self.text.items.len) return;
        const stop = self.nextBoundary(self.caret);
        self.text.replaceRangeAssumeCapacity(self.caret, stop - self.caret, &.{});
        self.goal_col = null;
    }

    pub fn left(self: *Composer) void {
        self.caret = self.prevBoundary(self.caret);
        self.goal_col = null;
    }

    pub fn right(self: *Composer) void {
        self.caret = self.nextBoundary(self.caret);
        self.goal_col = null;
    }

    fn lineStart(self: *const Composer, at: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, self.text.items[0..at], '\n')) |i| i + 1 else 0;
    }

    fn lineEnd(self: *const Composer, at: usize) usize {
        return if (std.mem.indexOfScalarPos(u8, self.text.items, at, '\n')) |i| i else self.text.items.len;
    }

    pub fn home(self: *Composer) void {
        self.caret = self.lineStart(self.caret);
        self.goal_col = null;
    }

    pub fn end(self: *Composer) void {
        self.caret = self.lineEnd(self.caret);
        self.goal_col = null;
    }

    /// Delete the word before the caret (Ctrl+W).
    pub fn deleteWord(self: *Composer) void {
        var i = self.caret;
        while (i > 0 and (self.text.items[i - 1] == ' ' or self.text.items[i - 1] == '\t')) i -= 1;
        while (i > 0 and self.text.items[i - 1] != ' ' and self.text.items[i - 1] != '\t' and self.text.items[i - 1] != '\n') i -= 1;
        self.text.replaceRangeAssumeCapacity(i, self.caret - i, &.{});
        self.caret = i;
        self.goal_col = null;
    }

    /// Delete to the start of the line (Ctrl+U).
    pub fn killToStart(self: *Composer) void {
        const s = self.lineStart(self.caret);
        self.text.replaceRangeAssumeCapacity(s, self.caret - s, &.{});
        self.caret = s;
    }

    /// Delete to the end of the line (Ctrl+K).
    pub fn killToEnd(self: *Composer) void {
        const e = self.lineEnd(self.caret);
        self.text.replaceRangeAssumeCapacity(self.caret, e - self.caret, &.{});
    }

    fn colOf(self: *const Composer, at: usize) usize {
        return width.stringWidth(self.text.items[self.lineStart(at)..at]);
    }

    fn atCol(self: *const Composer, start: usize, col: usize) usize {
        var i = start;
        var c: usize = 0;
        const e = self.lineEnd(start);
        while (i < e) {
            const n = self.nextBoundary(i);
            const cp = std.unicode.utf8Decode(self.text.items[i..n]) catch 0xFFFD;
            const w = width.charWidth(cp);
            if (c + w > col) break;
            c += w;
            i = n;
        }
        return i;
    }

    pub fn onFirstLine(self: *const Composer) bool {
        return self.lineStart(self.caret) == 0;
    }

    pub fn onLastLine(self: *const Composer) bool {
        return self.lineEnd(self.caret) == self.text.items.len;
    }

    pub fn up(self: *Composer) void {
        const s = self.lineStart(self.caret);
        if (s == 0) return;
        const col = self.goal_col orelse self.colOf(self.caret);
        self.caret = self.atCol(self.lineStart(s - 1), col);
        self.goal_col = col;
    }

    pub fn down(self: *Composer) void {
        const e = self.lineEnd(self.caret);
        if (e >= self.text.items.len) return;
        const col = self.goal_col orelse self.colOf(self.caret);
        self.caret = self.atCol(e + 1, col);
        self.goal_col = col;
    }

    /// Step back through `history` (oldest first); the fresh text is kept as a draft.
    pub fn historyPrev(self: *Composer, history: []const []const u8) !void {
        if (history.len == 0) return;
        const pos = if (self.hist_pos) |p| (if (p == 0) return else p - 1) else blk: {
            self.draft.clearRetainingCapacity();
            try self.draft.appendSlice(self.allocator, self.text.items);
            break :blk history.len - 1;
        };
        try self.set(history[pos]);
        self.hist_pos = pos;
    }

    pub fn historyNext(self: *Composer, history: []const []const u8) !void {
        const p = self.hist_pos orelse return;
        if (p + 1 < history.len) {
            try self.set(history[p + 1]);
            self.hist_pos = p + 1;
        } else {
            try self.set(self.draft.items);
            self.hist_pos = null;
        }
    }

    pub const Layout = struct {
        /// Byte ranges of each visual row.
        rows: []const [2]usize,
        caret_row: usize,
        caret_col: usize,
    };

    /// Soft-wrap the text into rows of at most `cols` columns (a wide character never
    /// splits). Rows are allocated in `arena`.
    pub fn layout(self: *const Composer, arena: std.mem.Allocator, cols: usize) !Layout {
        var rows: std.ArrayListUnmanaged([2]usize) = .empty;
        var caret_row: usize = 0;
        var caret_col: usize = 0;
        const t = self.text.items;
        var row_start: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        const c = @max(cols, 2);
        while (true) {
            if (i == self.caret) {
                caret_row = rows.items.len;
                caret_col = col;
            }
            if (i >= t.len) break;
            if (t[i] == '\n') {
                try rows.append(arena, .{ row_start, i });
                i += 1;
                row_start = i;
                col = 0;
                continue;
            }
            const n = self.nextBoundary(i);
            const cp = std.unicode.utf8Decode(t[i..n]) catch 0xFFFD;
            const w: usize = if (cp == '\t') 1 else width.charWidth(cp);
            if (col + w > c - 1 and col > 0) {
                try rows.append(arena, .{ row_start, i });
                row_start = i;
                col = 0;
                if (i == self.caret) {
                    caret_row = rows.items.len;
                    caret_col = 0;
                }
            }
            col += w;
            i = n;
        }
        try rows.append(arena, .{ row_start, t.len });
        return .{ .rows = rows.items, .caret_row = caret_row, .caret_col = caret_col };
    }
};

test "editing moves on code point boundaries" {
    var c = Composer.init(std.testing.allocator);
    defer c.deinit();
    try c.insert("a\u{4E2D}b");
    c.left();
    c.left();
    c.backspace();
    try std.testing.expectEqualStrings("\u{4E2D}b", c.text.items);
    c.end();
    try c.insert("\nsecond");
    c.up();
    try std.testing.expect(c.onFirstLine());
    try std.testing.expectEqual(@as(usize, 4), c.caret);
}

test "paste keeps newlines and drops controls" {
    var c = Composer.init(std.testing.allocator);
    defer c.deinit();
    try c.paste("one\r\ntwo\x1b[31m\x07\rthree\xff");
    try std.testing.expectEqualStrings("one\ntwo[31m\nthree\u{FFFD}", c.text.items);
}

test "history browsing restores the draft" {
    var c = Composer.init(std.testing.allocator);
    defer c.deinit();
    const hist = [_][]const u8{ "first", "second" };
    try c.insert("draft");
    try c.historyPrev(&hist);
    try std.testing.expectEqualStrings("second", c.text.items);
    try c.historyPrev(&hist);
    try std.testing.expectEqualStrings("first", c.text.items);
    try c.historyNext(&hist);
    try c.historyNext(&hist);
    try std.testing.expectEqualStrings("draft", c.text.items);
}

test "layout soft-wraps without splitting a wide character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var c = Composer.init(std.testing.allocator);
    defer c.deinit();
    try c.insert("abc\u{4E2D}d");
    const l = try c.layout(arena.allocator(), 5);
    try std.testing.expectEqual(@as(usize, 2), l.rows.len);
    try std.testing.expectEqualStrings("abc", c.text.items[l.rows[0][0]..l.rows[0][1]]);
    try std.testing.expectEqual(@as(usize, 1), l.caret_row);
}
