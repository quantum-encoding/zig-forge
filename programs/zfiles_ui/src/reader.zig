//! A text file to look at: its first part, line by line. Nothing in it does anything.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const names = @import("names.zig");
const Rect = zr.Rect;
const sym = zui.event.sym;

const line_h = 18;
/// Longest part of a line that is shown.
const widest = 400;

pub const Reader = struct {
    node: zui.Node = .{},
    text: []const u8 = "",
    lines: usize = 1,
    /// First line shown, and where it begins.
    top: usize = 0,
    start: usize = 0,

    pub fn widget(self: *Reader) zui.Widget {
        return zui.widget.make(Reader, self);
    }
    pub fn focusable(_: *Reader) bool {
        return true;
    }
    pub fn set(self: *Reader, text: []const u8) void {
        self.text = text;
        self.lines = std.mem.count(u8, text, "\n") + @intFromBool(text.len == 0 or text[text.len - 1] != '\n');
        self.top = 0;
        self.start = 0;
        self.node.invalidate();
    }
    fn visible(self: *const Reader) usize {
        return @max(1, @as(usize, @intCast(@max(0, self.node.bounds.h - 12))) / line_h);
    }

    fn go(self: *Reader, to: i64) void {
        const n: usize = @intCast(std.math.clamp(to, 0, @as(i64, @intCast(self.lines -| self.visible()))));
        while (self.top < n) : (self.top += 1) self.start = (std.mem.indexOfScalarPos(u8, self.text, self.start, '\n') orelse break) + 1;
        while (self.top > n) : (self.top -= 1) self.start = if (std.mem.lastIndexOfScalar(u8, self.text[0..self.start -| 1], '\n')) |i| i + 1 else 0;
        self.node.invalidate();
    }

    pub fn event(self: *Reader, _: *zui.Ui, e: zui.Event) bool {
        const at: i64 = @intCast(self.top);
        const page: i64 = @intCast(self.visible());
        switch (e) {
            .key => |k| switch (k.sym) {
                sym.up => self.go(at - 1),
                sym.down => self.go(at + 1),
                sym.page_up => self.go(at - page),
                sym.page_down, sym.space => self.go(at + page),
                sym.home => self.go(0),
                sym.end => self.go(@intCast(self.lines)),
                else => return false,
            },
            .scroll => |s| self.go(at + @as(i64, @intFromFloat(std.math.clamp(@round(s.dy * 3), -1e6, 1e6)))),
            .button => {},
            else => return false,
        }
        return true;
    }

    pub fn describe(self: *Reader, v: zui.describe.View) zui.describe.View {
        const t = v.ui.theme;
        const b = self.node.bounds;
        const inner = v.add(.{ .role = .text, .at = b, .focused = self.node.focused }).within(b.inset(1));
        var at = self.start;
        for (0..self.visible() + 1) |i| {
            if (at >= self.text.len) break;
            const end = std.mem.indexOfScalarPos(u8, self.text, at, '\n') orelse self.text.len;
            const r = Rect.init(b.x + 10, b.y + 6 + @as(i32, @intCast(i * line_h)), b.w - 20, line_h);
            var out: [widest * 5]u8 = undefined;
            var line = inner.line(.mono, t.mono_size, shown(&out, self.text[at..@min(end, at + widest)]), @floatFromInt(r.x));
            line.cut = line.cut or end - at > widest;
            _ = inner.add(.{ .role = .line, .at = r, .value = line });
            at = end + 1;
        }
        return inner;
    }

    pub fn paint(self: *Reader, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        p.rounded(b, @floatFromInt(t.radius), t.card);
        const q = p.clipped(b.inset(1));
        var at = self.start;
        for (0..self.visible() + 1) |i| {
            if (at >= self.text.len) break;
            const end = std.mem.indexOfScalarPos(u8, self.text, at, '\n') orelse self.text.len;
            const r = Rect.init(b.x + 10, b.y + 6 + @as(i32, @intCast(i * line_h)), b.w - 20, line_h);
            var out: [widest * 5]u8 = undefined;
            q.text(@floatFromInt(r.x), p.ui.baseline(.mono, t.mono_size, r), shown(&out, self.text[at..@min(end, at + widest)]), .mono, t.mono_size, t.ink);
            at = end + 1;
        }
        p.border(b, @floatFromInt(t.radius), 1, if (self.node.focused) t.accent else t.edge);
    }
};

/// A line for the eye: tabs to every eighth column, and what does not show spelled out. A return
/// at its end is part of the line's end.
fn shown(out: *[widest * 5]u8, line: []const u8) []const u8 {
    const s = std.mem.trimEnd(u8, line, "\r");
    var n: usize = 0;
    var col: usize = 0;
    var parts = std.mem.splitScalar(u8, s, '\t');
    while (parts.next()) |part| {
        const got = names.safe(out[n..], part);
        n += got.len;
        col += std.unicode.utf8CountCodepoints(got) catch got.len;
        if (parts.peek() == null) break;
        const pad = 8 - col % 8;
        if (n + pad > out.len) break;
        @memset(out[n..][0..pad], ' ');
        n += pad;
        col += pad;
    }
    return out[0..n];
}

/// Whether these first bytes of a file are text.
pub fn isText(b: []const u8) bool {
    if (std.mem.indexOfScalar(u8, b, 0) != null) return false;
    // A character may be cut at the end.
    var end = b.len;
    while (end > 0 and b.len - end < 4) : (end -= 1) if (std.unicode.utf8ValidateSlice(b[0..end])) return true;
    return b.len == 0;
}
