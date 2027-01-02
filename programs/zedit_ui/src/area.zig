//! The text area: a widget that shows a document and edits it. What does not show by itself is
//! spelled out, as in a file's name; the document is changed by what the user does and nothing else.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const core = @import("zedit").core;
const names = @import("zfiles_ui").names;
const lines = @import("lines.zig");
const Rect = zr.Rect;
const Row = lines.Row;
const Document = core.Document;
const Selection = core.Selection;
const sym = zui.event.sym;

/// Widths of a cell, in logical pixels: the sizes of text to choose from.
pub const sizes = [_]u8{ 6, 7, 8, 10, 12, 14, 18, 24 };
pub const usual_size = 2;
/// The bundled mono font is 0.6 em wide.
const em = 0.6;

const edge = 1;
const pad = 6;
const bar_w = 12;
const least_thumb = 24;
const max_rows = 400;
const wheel_rows = 3;
const double_click_ms = 400;
/// How often the view moves on while the pointer is held beyond its edge.
pub const drag_ms = 40;

/// A byte order mark: kept, and out of reach.
const mark = "\xef\xbb\xbf";

pub const Area = struct {
    node: zui.Node = .{},
    doc: *Document,
    gpa: std.mem.Allocator,
    ctx: *anyopaque,
    cb: *const Callbacks,
    /// Text of a larger size is refused.
    limit: u64,

    wrap: bool = true,
    numbers: bool = false,
    size: usize = usual_size,
    read_only: bool = false,
    /// The window has the keyboard.
    active: bool = true,
    indent: core.syntax.Indent = .{},

    sel: Selection = .{},
    /// The cell that moving up and down aims for.
    goal: ?u32 = null,
    /// Where the first row shown begins, and the first cell of each.
    top: u64 = 0,
    left: u32 = 0,
    origin: u64 = 0,
    /// Cells of the widest row shown, when lines are not wrapped.
    widest: u32 = 0,

    /// What is drawn of each row, and of the scroll bars, as sums: what differs is drawn again.
    drawn: [max_rows + 1]u64 = @splat(0),

    held: union(enum) {
        nothing,
        /// Selecting by characters, words or lines; what the press took stays selected.
        text: struct { by: enum { char, word, line }, from: Selection },
        /// How far from the thumb's beginning it was taken.
        bar: i32,
        bar_across: i32,
    } = .nothing,
    pointer: [2]f32 = .{ 0, 0 },
    clicked: struct { at: u64 = 0, ms: u64 = 0, times: u8 = 0 } = .{},
    wheel: f32 = 0,

    /// What was copied last, for whoever asks. `did_copy` and `want_paste` are for the program that
    /// uses this, which sets them back.
    copied: std.ArrayList(u8) = .empty,
    did_copy: bool = false,
    want_paste: bool = false,

    pub const Problem = enum { read_only, too_large, no_memory, not_text };

    pub const Callbacks = struct {
        /// The text, the selection or the view may be another.
        changed: *const fn (*anyopaque) void,
        /// Something was not done.
        refused: *const fn (*anyopaque, Problem) void,
        menu: *const fn (*anyopaque, x: i32, y: i32) void,
        /// Milliseconds, from anywhere.
        now: *const fn (*anyopaque) u64,
    };

    pub fn deinit(self: *Area) void {
        self.copied.deinit(self.gpa);
    }

    pub fn widget(self: *Area) zui.Widget {
        return zui.widget.make(Area, self);
    }

    pub fn focusable(_: *Area) bool {
        return true;
    }

    /// The document has another text now.
    pub fn reset(self: *Area) void {
        self.look();
        self.sel = .at(self.origin);
        self.goal = null;
        self.top = self.origin;
        self.left = 0;
        self.indent = core.syntax.detectIndent(&self.doc.text, .plain);
        self.refresh();
    }

    fn look(self: *Area) void {
        var b: [mark.len]u8 = undefined;
        self.origin = if (std.mem.eql(u8, b[0..self.doc.text.copy(0, &b)], mark)) mark.len else 0;
    }

    // ---- places ----------------------------------------------------------------------------

    pub fn cellW(self: *const Area) i32 {
        return sizes[self.size];
    }
    pub fn cellH(self: *const Area) i32 {
        return @divTrunc(self.cellW() * 9 + 2, 4);
    }
    fn fontSize(self: *const Area) f32 {
        return @as(f32, @floatFromInt(self.cellW())) / em;
    }

    /// Cells for the numbers of the lines, a blank with them.
    fn gutter(self: *const Area) i32 {
        if (!self.numbers) return 0;
        var n = self.doc.text.lineCount();
        var digits: i32 = 1;
        while (n >= 10) : (n /= 10) digits += 1;
        return @max(3, digits) + 1;
    }

    /// Where the text is, without numbers and bars.
    fn inner(self: *const Area) Rect {
        const b = self.node.bounds;
        const x = b.x + edge + pad + self.gutter() * self.cellW();
        const below: i32 = if (self.wrap) 0 else bar_w;
        return Rect.init(x, b.y + edge + 4, @max(self.cellW(), @as(i32, @intCast(b.right())) - edge - bar_w - x), @max(self.cellH(), b.h - 2 * edge - 8 - below));
    }

    fn colsShown(self: *const Area) u32 {
        // The cursor may stand behind the last one.
        return @intCast(@max(4, @divTrunc(self.inner().w - 2, self.cellW())));
    }
    pub fn rowsShown(self: *const Area) usize {
        return @intCast(std.math.clamp(@divTrunc(self.inner().h, self.cellH()), 1, max_rows));
    }

    pub fn rowsOf(self: *const Area) lines.Lines {
        return .{ .text = &self.doc.text, .cols = if (self.wrap) self.colsShown() else 0, .origin = self.origin };
    }

    fn rowRect(self: *const Area, i: usize) Rect {
        const r = self.inner();
        return Rect.init(self.node.bounds.x + edge, r.y + @as(i32, @intCast(i)) * self.cellH(), @as(i32, @intCast(r.right())) - self.node.bounds.x - edge, self.cellH());
    }

    /// The left edge of a cell.
    fn cellX(self: *const Area, col: u32) i32 {
        // Blanks past the edge are all at the edge.
        const c = if (self.wrap) @min(col, self.colsShown()) else col;
        return self.inner().x + std.math.lossyCast(i32, @as(i64, c) - self.left) *| self.cellW();
    }

    fn rowAt(self: *const Area, y: f32) Row {
        const l = self.rowsOf();
        var row = l.rowOf(self.top);
        var n: i32 = @intFromFloat(std.math.clamp(@floor((y - @as(f32, @floatFromInt(self.inner().y))) / @as(f32, @floatFromInt(self.cellH()))), -1, @as(f32, @floatFromInt(self.rowsShown()))));
        if (n < 0) return l.before(row) orelse row;
        while (n > 0) : (n -= 1) row = l.after(row) orelse break;
        return row;
    }

    fn offAt(self: *const Area, x: f32, y: f32) u64 {
        const col = (x - @as(f32, @floatFromInt(self.inner().x))) / @as(f32, @floatFromInt(self.cellW())) + @as(f32, @floatFromInt(self.left));
        return self.rowsOf().offAt(self.rowAt(y), col);
    }

    // ---- the view --------------------------------------------------------------------------

    /// As many rows as fit, the last one of the text not above the lower edge if there is one above.
    fn settle(self: *Area) void {
        const l = self.rowsOf();
        var row = l.rowOf(self.top);
        self.top = row.start;
        var n: usize = 1;
        while (n < self.rowsShown()) : (n += 1) row = l.after(row) orelse break;
        if (n == self.rowsShown()) return;
        self.top = self.back(row, self.rowsShown() - 1).start;
    }

    fn back(self: *const Area, row: Row, n: usize) Row {
        const l = self.rowsOf();
        var r = row;
        for (0..n) |_| r = l.before(r) orelse break;
        return r;
    }

    pub fn scroll(self: *Area, by: i64) void {
        const l = self.rowsOf();
        var row = l.rowOf(self.top);
        for (0..@min(@abs(by), 10 * max_rows)) |_| row = (if (by < 0) l.before(row) else l.after(row)) orelse break;
        self.top = row.start;
        self.settle();
    }

    /// Have the cursor in the view. From far away it comes to the middle.
    pub fn reveal(self: *Area) void {
        const l = self.rowsOf();
        const row = l.rowOf(self.sel.head);
        const n = self.rowsShown();
        var at = l.rowOf(self.top);
        self.top = at.start;
        if (row.start < at.start) {
            const near = self.back(at, n);
            self.top = if (row.start >= near.start) row.start else self.back(row, n / 2).start;
        } else {
            for (1..2 * n) |i| {
                if (at.start == row.start) {
                    if (i > n) self.top = self.back(row, n - 1).start;
                    break;
                }
                at = l.after(at) orelse break;
            } else self.top = self.back(row, n / 2).start;
        }
        self.settle();
        if (self.wrap) {
            self.left = 0;
            return;
        }
        const col = l.colOf(row, self.sel.head);
        const room = self.colsShown();
        if (col < self.left) self.left = col -| room / 4;
        if (col > self.left + room) self.left = col - room + room / 4;
    }

    /// How far down `off` is, in lines: within one by its bytes.
    fn depth(self: *const Area, off: u64) f64 {
        const t = &self.doc.text;
        const line = t.lineOf(off);
        const start = t.lineStart(line).?;
        const next = t.lineStart(line + 1) orelse t.len() + 1;
        return @as(f64, @floatFromInt(line)) + @as(f64, @floatFromInt(off - start)) / @as(f64, @floatFromInt(@max(1, next - start)));
    }

    const Thumb = struct {
        track: Rect,
        at: Rect,
        /// What one pixel of the track is worth, in lines or cells.
        each: f64,
    };

    fn thumb(self: *const Area) ?Thumb {
        const l = self.rowsOf();
        var row = l.rowOf(self.top);
        for (1..self.rowsShown()) |_| row = l.after(row) orelse break;
        if (self.top == self.origin and l.after(row) == null) return null;
        const b = self.node.bounds;
        const track = Rect.init(@as(i32, @intCast(b.right())) - edge - bar_w, b.y + edge, bar_w, b.h - 2 * edge - @as(i32, if (self.wrap) 0 else bar_w));
        const above = self.depth(self.top);
        const shown = self.depth(row.end) - above;
        const total: f64 = @floatFromInt(self.doc.text.lineCount());
        return slide(track, above, shown, if (l.after(row) == null) above else total - shown, false);
    }

    fn thumbAcross(self: *const Area) ?Thumb {
        if (self.wrap) return null;
        const room = self.colsShown();
        if (self.left == 0 and self.widest <= room) return null;
        const b = self.node.bounds;
        const track = Rect.init(b.x + edge, @as(i32, @intCast(b.bottom())) - edge - bar_w, b.w - 2 * edge - bar_w, bar_w);
        return slide(track, @floatFromInt(self.left), @floatFromInt(room), @floatFromInt(@max(self.left, self.widest -| room)), true);
    }

    /// A thumb for `shown` after `above`, where at most `most` can be above.
    fn slide(track: Rect, above: f64, shown: f64, most: f64, across: bool) ?Thumb {
        const len: f64 = @floatFromInt(if (across) track.w else track.h);
        if (len < 2 * least_thumb) return null;
        const size = std.math.clamp(@round(len * shown / (most + shown)), least_thumb, len);
        const from: i32 = @intFromFloat(@round((len - size) * std.math.clamp(above / @max(most, 1e-9), 0, 1)));
        const s: i32 = @intFromFloat(size);
        return .{
            .track = track,
            .at = if (across) Rect.init(track.x + from, track.y + 3, s, bar_w - 6) else Rect.init(track.x + 3, track.y + from, bar_w - 6, s),
            .each = most / @max(1, len - size),
        };
    }

    /// Have the line `to` deep at the top.
    fn scrollTo(self: *Area, to: f64) void {
        const t = &self.doc.text;
        const line = std.math.lossyCast(u64, std.math.clamp(to, 0, @as(f64, @floatFromInt(t.newlines()))));
        const start = t.lineStart(line).?;
        const next = t.lineStart(line + 1) orelse t.len() + 1;
        const part = std.math.clamp(to - @as(f64, @floatFromInt(line)), 0, 1);
        self.top = self.rowsOf().rowOf(start + std.math.lossyCast(u64, part * @as(f64, @floatFromInt(next - start - 1)))).start;
        self.settle();
    }

    /// Work out what is shown now, and have drawn again what is another than before.
    pub fn refresh(self: *Area) void {
        const l = self.rowsOf();
        var row: ?Row = l.rowOf(self.top);
        self.widest = 0;
        for (0..self.rowsShown()) |i| {
            var sum: u64 = 0;
            if (row) |r| {
                sum = self.sumOf(r);
                if (!self.wrap) self.widest = @max(self.widest, l.width(r));
                row = l.after(r);
            }
            if (sum != self.drawn[i]) if (self.node.ui) |ui| ui.damage(self.rowRect(i));
            self.drawn[i] = sum;
        }
        const bars = std.hash.Wyhash.hash(0, std.mem.asBytes(&[2]Rect{ if (self.thumb()) |x| x.at else .{}, if (self.thumbAcross()) |x| x.at else .{} }));
        if (bars != self.drawn[max_rows]) if (self.node.ui) |ui| {
            const b = self.node.bounds;
            ui.damage(Rect.init(@as(i32, @intCast(b.right())) - edge - bar_w, b.y, bar_w, b.h));
            if (!self.wrap) ui.damage(Rect.init(b.x, @as(i32, @intCast(b.bottom())) - edge - bar_w, b.w, bar_w));
        };
        self.drawn[max_rows] = bars;
    }

    fn sumOf(self: *const Area, row: Row) u64 {
        var h = std.hash.Wyhash.init(1);
        var r = self.doc.text.reader(row.start);
        while (r.off < row.end) {
            const s = r.slice();
            const n: usize = @intCast(@min(s.len, row.end - r.off));
            h.update(s[0..n]);
            r.off += n;
        }
        const picked = self.pickedIn(row);
        h.update(std.mem.asBytes(&[_]u64{
            row.end - row.start,
            if (self.numbers and row.first()) row.line + 1 else 0,
            @intCast(self.gutter()),
            self.left,
            picked[0] -| row.start,
            picked[1] -| row.start,
            @intFromBool(self.picksEnd(row)),
            if (self.hasCursor(row)) self.sel.head - row.start + 1 else 0,
            @intFromBool(self.active and self.node.focused),
        }));
        return h.final() | 1;
    }

    fn hasCursor(self: *const Area, row: Row) bool {
        const h = self.sel.head;
        return h >= row.start and (h < row.end or (row.last() and (if (row.next_line) |n| h < n else true)));
    }

    /// The selected part of a row; twice the same place for none.
    fn pickedIn(self: *const Area, row: Row) [2]u64 {
        const a = @max(self.sel.from(), row.start);
        const b = @min(self.sel.to(), row.end);
        return if (a < b) .{ a, b } else .{ row.start, row.start };
    }
    fn picksEnd(self: *const Area, row: Row) bool {
        return row.last() and row.next_line != null and self.sel.from() <= row.end and self.sel.to() > row.end;
    }

    // ---- moving ----------------------------------------------------------------------------

    /// After anything that the user did.
    fn done(self: *Area) void {
        self.refresh();
        self.cb.changed(self.ctx);
    }

    pub fn select(self: *Area, s: Selection) void {
        self.sel = .{ .anchor = @max(s.anchor, self.origin), .head = @max(s.head, self.origin) };
        self.goal = null;
        self.doc.closeGroup();
        self.reveal();
        self.done();
    }

    fn move(self: *Area, to: u64, extend: bool) void {
        self.select(.{ .anchor = if (extend) self.sel.anchor else @max(to, self.origin), .head = to });
    }

    fn sideways(self: *Area, comptime where: fn (*const Document, u64) u64, right: bool, extend: bool) void {
        if (!extend and !self.sel.isEmpty()) return self.move(if (right) self.sel.to() else self.sel.from(), false);
        self.move(where(self.doc, self.sel.head), extend);
    }

    fn moveRows(self: *Area, by: i64, extend: bool) void {
        const l = self.rowsOf();
        const from = l.rowOf(self.sel.head);
        const goal = self.goal orelse l.colOf(from, self.sel.head);
        var row = from;
        for (0..@abs(by)) |_| row = (if (by < 0) l.before(row) else l.after(row)) orelse break;
        if (row.start == from.start) return self.move(if (by < 0) row.start else row.end, extend);
        self.move(l.offAt(row, @floatFromInt(goal)), extend);
        self.goal = goal;
    }

    fn page(self: *Area, down: bool, extend: bool) void {
        const n: i64 = @intCast(@max(1, self.rowsShown() - 1));
        self.scroll(if (down) n else -n);
        self.moveRows(if (down) n else -n, extend);
    }

    /// The beginning of the row; from there that of the line.
    fn home(self: *Area, extend: bool) void {
        const row = self.rowsOf().rowOf(self.sel.head);
        self.move(if (self.sel.head == row.start) row.line_start else row.start, extend);
    }

    fn end(self: *Area, extend: bool) void {
        const l = self.rowsOf();
        const row = l.rowOf(self.sel.head);
        const to = l.inRow(row, row.end);
        self.move(if (self.sel.head == to) row.line_end else to, extend);
    }

    /// To the beginning of a line, counted from 1.
    pub fn goTo(self: *Area, line: u64) void {
        const t = &self.doc.text;
        const start = t.lineStart(@min(line -| 1, t.newlines())).?;
        self.move(start, false);
    }

    /// The line and the character in it, both from 1; no character in a line too long to count.
    pub fn place(self: *const Area) struct { line: u64, col: ?u64 } {
        const t = &self.doc.text;
        const line = t.lineOf(self.sel.head);
        var r = t.reader(@max(self.origin, t.lineStart(line).?));
        var n: u64 = 1;
        while (r.off < self.sel.head) : (n += 1) {
            if (n > lines.segment) return .{ .line = line + 1, .col = null };
            _ = r.nextCluster();
        }
        return .{ .line = line + 1, .col = n };
    }

    // ---- editing ---------------------------------------------------------------------------

    fn refuse(self: *Area, why: Problem) void {
        self.cb.refused(self.ctx, why);
    }

    fn replace(self: *Area, from: u64, to: u64, with: []const u8, kind: core.document.Kind) void {
        if (self.read_only) return self.refuse(.read_only);
        if (self.doc.len() - (to - from) + with.len > self.limit and with.len > to - from) return self.refuse(.too_large);
        const after: Selection = .at(from + with.len);
        const made = self.doc.replace(from, to - from, with, kind, self.sel, after) catch return self.refuse(.no_memory);
        if (!made) return;
        self.edited(after);
    }

    fn edited(self: *Area, sel: Selection) void {
        self.sel = .{ .anchor = @max(sel.anchor, self.origin), .head = @max(sel.head, self.origin) };
        self.goal = null;
        // The first row may be another now, or cut elsewhere.
        self.top = @min(self.top, self.doc.len());
        self.reveal();
        self.done();
    }

    /// The text was changed from outside, by steps that can be undone.
    pub fn moved(self: *Area) void {
        self.look();
        self.edited(.at(@min(self.sel.from(), self.doc.len())));
    }

    /// `s` in place of what is selected.
    pub fn insert(self: *Area, s: []const u8, kind: core.document.Kind) void {
        if (!self.sel.isEmpty()) self.doc.closeGroup();
        self.replace(self.sel.from(), self.sel.to(), s, kind);
    }

    fn erase(self: *Area, comptime where: fn (*const Document, u64) u64, kind: core.document.Kind) void {
        if (!self.sel.isEmpty()) {
            self.doc.closeGroup();
            return self.replace(self.sel.from(), self.sel.to(), "", .other);
        }
        const at = self.sel.head;
        const other = @max(where(self.doc, at), self.origin);
        self.replace(@min(at, other), @max(at, other), "", kind);
    }

    /// A new line that begins with the blanks of this one.
    fn enter(self: *Area) void {
        var b: [2 + 256]u8 = undefined;
        const nl = self.doc.newline.bytes();
        @memcpy(b[0..nl.len], nl);
        const from = self.sel.from();
        const start = @max(self.origin, self.doc.text.startOfLine(from));
        const got = self.doc.text.copy(start, b[nl.len..][0..@intCast(@min(from - start, 256))]);
        var n = nl.len;
        while (n < nl.len + got and (b[n] == ' ' or b[n] == '\t')) n += 1;
        self.doc.closeGroup();
        self.insert(b[0..n], .other);
        self.doc.closeGroup();
    }

    /// What one press of Tab puts in before cell `col`: as the rest of the file is indented.
    fn indentBy(self: *const Area, b: *[16]u8, col: u32) []const u8 {
        if (self.indent.tabs) return "\t";
        const n = self.indent.width - @as(usize, col % self.indent.width);
        @memset(b[0..n], ' ');
        return b[0..n];
    }

    fn tabKey(self: *Area, out: bool) void {
        const t = &self.doc.text;
        const first = t.lineOf(self.sel.from());
        var last = t.lineOf(self.sel.to());
        if (!out and first == last) {
            const l = self.rowsOf();
            var b: [16]u8 = undefined;
            return self.insert(self.indentBy(&b, l.colOf(l.rowOf(self.sel.from()), self.sel.from())), .typing);
        }
        // A line that is only reached is not meant.
        if (last > first and t.lineStart(last).? == self.sel.to()) last -= 1;
        self.shift(first, last, out);
    }

    /// Indent lines, or take one step of it from them: one step to undo.
    fn shift(self: *Area, first: u64, last: u64, out: bool) void {
        if (self.read_only) return self.refuse(.read_only);
        const d = self.doc;
        var b: [16]u8 = undefined;
        const unit = if (out) "" else self.indentBy(&b, 0);
        if (d.len() + unit.len * (last - first + 1) > self.limit) return self.refuse(.too_large);
        const before = self.sel;
        var sel = before;
        d.closeGroup();
        var begun = false;
        var line = last + 1;
        while (line > first) {
            line -= 1;
            const start = @max(self.origin, d.text.lineStart(line).?);
            const stop = d.text.contentEnd(line);
            if (!out and start == stop) continue;
            var del: u64 = 0;
            if (out) {
                var lead: [16]u8 = undefined;
                const s = lead[0..d.text.copy(start, lead[0..@intCast(@min(lead.len, stop - start))])];
                const most: usize = if (self.indent.tabs) lines.tab else self.indent.width;
                while (del < s.len and del < most and s[@intCast(del)] == ' ') del += 1;
                if (del == 0 and s.len > 0 and s[0] == '\t') del = 1;
                if (del == 0) continue;
            }
            for ([_]*u64{ &sel.anchor, &sel.head }) |p| {
                // Who has a line selected from its beginning keeps all of it.
                if (p.* > start) p.* = @max(start, p.* + unit.len -| del);
            }
            const made = if (begun) d.replaceMore(start, del, unit, sel) else if (d.replace(start, del, unit, .other, before, sel)) |_| {} else |e| e;
            made catch {
                if (begun) _ = d.undo() catch {};
                self.edited(before);
                return self.refuse(.no_memory);
            };
            begun = true;
        }
        d.closeGroup();
        if (begun) self.edited(sel);
    }

    pub fn undo(self: *Area, again: bool) void {
        if (self.read_only) return self.refuse(.read_only);
        const sel = (if (again) self.doc.redo() else self.doc.undo()) catch return self.refuse(.no_memory);
        self.look();
        if (sel) |s| self.edited(.{ .anchor = @min(s.anchor, self.doc.len()), .head = @min(s.head, self.doc.len()) });
    }

    pub fn all(self: *Area) void {
        // The view stays where it is.
        self.sel = .{ .anchor = self.origin, .head = self.doc.len() };
        self.goal = null;
        self.doc.closeGroup();
        self.done();
    }

    pub fn copy(self: *Area, cut: bool) void {
        if (self.sel.isEmpty()) return;
        if (cut and self.read_only) return self.refuse(.read_only);
        const n: usize = @intCast(self.sel.to() - self.sel.from());
        self.copied.resize(self.gpa, n) catch return self.refuse(.no_memory);
        _ = self.doc.text.copy(self.sel.from(), self.copied.items);
        self.did_copy = true;
        if (cut) self.erase(Document.left, .other);
    }

    /// Text from elsewhere gets this file's ends of lines.
    pub fn paste(self: *Area, text: []const u8) void {
        if (self.read_only) return self.refuse(.read_only);
        if (text.len == 0) return;
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfScalar(u8, text, 0) != null) return self.refuse(.not_text);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.gpa);
        out.ensureTotalCapacity(self.gpa, text.len + text.len / 16) catch return self.refuse(.no_memory);
        const nl = self.doc.newline.bytes();
        var i: usize = 0;
        while (i < text.len) {
            const stop = std.mem.indexOfAnyPos(u8, text, i, "\r\n") orelse text.len;
            out.appendSlice(self.gpa, text[i..stop]) catch return self.refuse(.no_memory);
            if (stop == text.len) break;
            out.appendSlice(self.gpa, nl) catch return self.refuse(.no_memory);
            i = stop + @as(usize, if (std.mem.startsWith(u8, text[stop..], "\r\n")) 2 else 1);
        }
        self.doc.closeGroup();
        self.insert(out.items, .other);
        self.doc.closeGroup();
    }

    /// Larger or smaller text; the first row stays the first.
    pub fn resizeText(self: *Area, size: usize) void {
        self.size = @min(size, sizes.len - 1);
        self.relaid();
    }

    /// The rows are cut another way.
    pub fn relaid(self: *Area) void {
        self.left = 0;
        self.goal = null;
        self.settle();
        self.refresh();
        self.node.invalidate();
    }

    // ---- what the user does ----------------------------------------------------------------

    pub fn event(self: *Area, _: *zui.Ui, e: zui.Event) bool {
        switch (e) {
            .key => |k| return self.key(k),
            .button => |b| self.button(.{ b.x, b.y }, b.button, b.pressed, b.mods.shift),
            .motion => |m| {
                self.pointer = .{ m.x, m.y };
                self.drag();
            },
            .scroll => |s| {
                self.wheel += s.dy * wheel_rows;
                const n: i64 = @intFromFloat(@trunc(std.math.clamp(self.wheel, -1000, 1000)));
                self.wheel -= @floatFromInt(n);
                if (n == 0) return true;
                self.scroll(n);
                self.done();
            },
            .leave => self.held = .nothing,
        }
        return true;
    }

    fn key(self: *Area, k: zui.event.Key) bool {
        const shift_ = k.mods.shift;
        const ctrl = k.mods.ctrl;
        if (k.mods.super or k.mods.alt) return false;
        // The keypad's without Num Lock are the same keys.
        const s = switch (k.sym) {
            0xff95...0xff9c => |x| ([_]u32{ sym.home, sym.left, sym.up, sym.right, sym.down, sym.page_up, sym.page_down, sym.end })[x - 0xff95],
            0xff9e => insert_key,
            0xff9f => sym.delete,
            else => |x| x,
        };
        switch (s) {
            sym.left => if (ctrl) self.move(self.doc.wordLeft(self.sel.head), shift_) else self.sideways(Document.left, false, shift_),
            sym.right => if (ctrl) self.move(self.doc.wordRight(self.sel.head), shift_) else self.sideways(Document.right, true, shift_),
            sym.up, sym.down => if (ctrl) {
                self.scroll(if (s == sym.up) -1 else 1);
                self.done();
            } else self.moveRows(if (s == sym.up) -1 else 1, shift_),
            sym.page_up, sym.page_down => self.page(s == sym.page_down, shift_),
            sym.home => if (ctrl) self.move(self.origin, shift_) else self.home(shift_),
            sym.end => if (ctrl) self.move(self.doc.len(), shift_) else self.end(shift_),
            sym.backspace => if (ctrl) self.erase(Document.wordLeft, .other) else self.erase(Document.left, .erasing),
            sym.delete => if (shift_) self.copy(true) else if (ctrl) self.erase(Document.wordRight, .other) else self.erase(Document.right, .erasing),
            insert_key => if (shift_) {
                self.want_paste = true;
            } else if (ctrl) self.copy(false) else return false,
            sym.@"return", sym.kp_enter => self.enter(),
            sym.tab, sym.iso_left_tab => if (ctrl) return false else self.tabKey(shift_ or s == sym.iso_left_tab),
            else => {
                if (ctrl) {
                    switch (if (s < 128) std.ascii.toLower(@intCast(s)) else 0) {
                        'a' => self.all(),
                        'c' => self.copy(false),
                        'x' => self.copy(true),
                        'v' => self.want_paste = true,
                        'z' => self.undo(shift_),
                        'y' => self.undo(true),
                        else => return false,
                    }
                    return true;
                }
                if (k.text.len == 0 or k.text[0] < 0x20 or k.text[0] == 0x7f) return false;
                self.insert(k.text, .typing);
            },
        }
        return true;
    }
    const insert_key = 0xff63;

    fn button(self: *Area, at: [2]f32, which: u16, pressed: bool, extend: bool) void {
        self.pointer = at;
        if (!pressed) {
            self.held = .nothing;
            return;
        }
        if (which == zui.event.button_right) {
            const off = self.offAt(at[0], at[1]);
            if (off < self.sel.from() or off > self.sel.to()) self.move(off, false);
            return self.cb.menu(self.ctx, @intFromFloat(at[0]), @intFromFloat(at[1]));
        }
        if (which != zui.event.button_left) return;
        const x: i32 = @intFromFloat(@floor(at[0]));
        const y: i32 = @intFromFloat(@floor(at[1]));
        if (self.thumb()) |t| if (t.track.contains(x, y)) {
            if (y >= t.at.y and y < t.at.bottom()) {
                self.held = .{ .bar = y - t.at.y };
                return;
            }
            const n: i64 = @intCast(self.rowsShown());
            self.scroll(if (y < t.at.y) -n else n);
            return self.done();
        };
        if (self.thumbAcross()) |t| if (t.track.contains(x, y)) {
            if (x >= t.at.x and x < t.at.right()) {
                self.held = .{ .bar_across = x - t.at.x };
                return;
            }
            const room = self.colsShown();
            self.left = if (x < t.at.x) self.left -| room else @min(self.left + room, self.widest -| room);
            return self.done();
        };
        const off = self.offAt(at[0], at[1]);
        const now = self.cb.now(self.ctx);
        const again = self.clicked.times > 0 and self.clicked.at == off and now -| self.clicked.ms <= double_click_ms and !extend;
        self.clicked = .{ .at = off, .ms = now, .times = if (again) self.clicked.times % 3 + 1 else 1 };
        const from: Selection = switch (self.clicked.times) {
            2 => self.doc.wordAround(off),
            3 => self.lineAround(off),
            else => .{ .anchor = if (extend) self.sel.anchor else off, .head = off },
        };
        self.held = .{ .text = .{ .by = switch (self.clicked.times) {
            2 => .word,
            3 => .line,
            else => .char,
        }, .from = from } };
        self.view(from);
    }

    fn lineAround(self: *const Area, off: u64) Selection {
        const t = &self.doc.text;
        const line = t.lineOf(off);
        return .{ .anchor = @max(self.origin, t.lineStart(line).?), .head = t.lineStart(line + 1) orelse t.len() };
    }

    /// Select, and leave the view as it is: the pointer is there.
    fn view(self: *Area, s: Selection) void {
        self.sel = .{ .anchor = @max(s.anchor, self.origin), .head = @max(s.head, self.origin) };
        self.goal = null;
        self.doc.closeGroup();
        self.done();
    }

    /// Whether the view is to move on by itself, for the pointer is held beyond its edge.
    pub fn pulls(self: *const Area) bool {
        if (self.held != .text) return false;
        const r = self.inner();
        return self.pointer[1] < @as(f32, @floatFromInt(r.y)) or self.pointer[1] >= @as(f32, @floatFromInt(r.bottom())) or
            (!self.wrap and (self.pointer[0] < @as(f32, @floatFromInt(r.x)) or self.pointer[0] >= @as(f32, @floatFromInt(r.right()))));
    }

    pub fn pull(self: *Area) void {
        const r = self.inner();
        const y = self.pointer[1];
        if (y < @as(f32, @floatFromInt(r.y))) self.scroll(-1) else if (y >= @as(f32, @floatFromInt(r.bottom()))) self.scroll(1);
        if (!self.wrap) {
            if (self.pointer[0] < @as(f32, @floatFromInt(r.x))) self.left -|= 2 else if (self.pointer[0] >= @as(f32, @floatFromInt(r.right())) and self.left + self.colsShown() < self.widest + 2) self.left += 2;
        }
        self.drag();
    }

    fn drag(self: *Area) void {
        switch (self.held) {
            .nothing => {},
            .text => |t| {
                const off = self.offAt(self.pointer[0], self.pointer[1]);
                const unit: Selection = switch (t.by) {
                    .char => .{ .anchor = off, .head = off },
                    .word => self.doc.wordAround(off),
                    .line => self.lineAround(off),
                };
                const s: Selection = if (t.by == .char)
                    .{ .anchor = t.from.anchor, .head = off }
                else if (unit.from() < t.from.from())
                    .{ .anchor = t.from.to(), .head = unit.from() }
                else
                    .{ .anchor = t.from.from(), .head = @max(unit.to(), t.from.to()) };
                if (s.head == self.sel.head and s.anchor == self.sel.anchor) return self.refresh();
                // A press that goes on to drag is not the first of a double click.
                self.clicked.times = 0;
                self.view(s);
            },
            .bar => |grip| if (self.thumb()) |t| {
                const to = @as(i32, @intFromFloat(@floor(self.pointer[1]))) - grip - t.track.y;
                self.scrollTo(@as(f64, @floatFromInt(@max(0, to))) * t.each);
                self.done();
            },
            .bar_across => |grip| if (self.thumbAcross()) |t| {
                const to = @as(i32, @intFromFloat(@floor(self.pointer[0]))) - grip - t.track.x;
                const most = self.widest -| self.colsShown();
                self.left = @min(@max(self.left, most), std.math.lossyCast(u32, @as(f64, @floatFromInt(@max(0, to))) * t.each));
                self.done();
            },
        }
    }

    /// Below the cursor, or the corner of the text while that is out of view.
    pub fn cursorAt(self: *const Area) [2]i32 {
        const l = self.rowsOf();
        const in = self.inner();
        var row = l.rowOf(self.top);
        for (0..self.rowsShown()) |i| {
            if (self.hasCursor(row)) return .{ self.cellX(l.colOf(row, @min(self.sel.head, row.end))), in.y + @as(i32, @intCast(i + 1)) * self.cellH() };
            row = l.after(row) orelse break;
        }
        return .{ in.x, in.y };
    }

    // ---- drawing ---------------------------------------------------------------------------

    pub fn layout(self: *Area, _: *zui.Ui, r: Rect) void {
        self.node.bounds = r;
        self.settle();
        self.refresh();
    }

    /// The rows as they can be read. Its value is the row that the cursor is in.
    pub fn describe(self: *Area, v: zui.describe.View) zui.describe.View {
        const l = self.rowsOf();
        var b: [zui.elements.max_value + 16]u8 = undefined;
        const at = l.rowOf(self.sel.head);
        const inside = v.add(.{ .role = .field, .at = self.node.bounds, .name = .{ .text = "Text" }, .value = if (self.sees(at)) self.rowText(&b, at) else .{}, .focused = self.node.focused });
        var row: ?Row = l.rowOf(self.top);
        for (0..self.rowsShown()) |i| {
            const r = row orelse break;
            const text = self.rowText(&b, r);
            if (text.text.len > 0) _ = inside.add(.{ .role = .line, .at = self.rowRect(i), .value = text });
            row = l.after(r);
        }
        return inside;
    }

    fn sees(self: *const Area, row: Row) bool {
        const l = self.rowsOf();
        var r = l.rowOf(self.top);
        for (0..self.rowsShown()) |_| {
            if (r.start == row.start) return true;
            r = l.after(r) orelse return false;
        }
        return false;
    }

    /// What is drawn of a row, as text.
    fn rowText(self: *const Area, b: *[zui.elements.max_value + 16]u8, row: Row) zui.describe.Text {
        var n: usize = 0;
        var cut = self.left > 0;
        var it = self.rowsOf().chars(row);
        while (it.next()) |c| {
            if (c.col < self.left) continue;
            if (n + 16 > b.len or (!self.wrap and c.col + c.cols > self.left + self.colsShown())) {
                cut = true;
                break;
            }
            if (c.unit.is('\t')) {
                @memset(b[n..][0..c.cols], ' ');
                n += c.cols;
            } else if (c.spelled()) {
                var s: [names.max_spelled]u8 = undefined;
                const t = c.spell(&s);
                @memcpy(b[n..][0..t.len], t);
                n += t.len;
            } else n += std.unicode.utf8Encode(c.unit.cp, b[n..]) catch 0;
        }
        return .{ .text = b[0..n], .cut = cut };
    }

    pub fn paint(self: *Area, p: *zui.Painter) void {
        const t = &p.ui.theme;
        const b = self.node.bounds;
        p.rounded(b, @floatFromInt(t.radius), t.card);
        const l = self.rowsOf();
        const in = self.inner();
        const q = p.clipped(Rect.fromEdges(b.x + edge, in.y, in.right(), in.bottom()));
        const text = q.clipped(Rect.fromEdges(in.x - 1, in.y, in.right(), in.bottom()));
        var row: ?Row = l.rowOf(self.top);
        for (0..self.rowsShown()) |i| {
            const r = row orelse break;
            row = l.after(r);
            const at = self.rowRect(i);
            if (!p.visible(at)) continue;
            if (self.numbers and r.first()) {
                var nb: [24]u8 = undefined;
                const s = std.fmt.bufPrint(&nb, "{d}", .{r.line + 1}) catch unreachable; // zig-lens-ignore: CATCH-UNREACHABLE twenty digits at most
                const x0 = b.x + edge + pad + (self.gutter() - 1 - @as(i32, @intCast(s.len))) * self.cellW();
                for (s, 0..) |d, k| self.glyph(&q, x0 + @as(i32, @intCast(k)) * self.cellW(), at, d, 1, t.ink2);
            }
            self.paintRow(&text, l, r, at, t);
        }
        for ([_]?Thumb{ self.thumb(), self.thumbAcross() }) |x| if (x) |bar| p.rounded(bar.at, 3, zr.color.scale(t.ink2, 110));
        p.border(b, @floatFromInt(t.radius), 1, if (self.node.focused) t.accent else t.edge);
    }

    fn paintRow(self: *const Area, p: *const zui.Painter, l: lines.Lines, r: Row, at: Rect, t: *const zui.Theme) void {
        const picked = self.pickedIn(r);
        const room = self.colsShown();
        // Grounds first: a glyph may reach into the next cell.
        if (picked[0] < picked[1] or self.picksEnd(r)) {
            const ends = self.picksEnd(r);
            const from = self.cellX(l.colOf(r, if (picked[0] < picked[1]) picked[0] else r.end));
            const to = self.cellX(l.colOf(r, if (picked[0] < picked[1]) picked[1] else r.end)) + if (ends) @divTrunc(self.cellW(), 2) else 0;
            p.fill(Rect.fromEdges(from, at.y, to, at.bottom()), t.terminal.selection);
        }
        var it = l.chars(r);
        while (it.next()) |c| {
            if (c.col + c.cols <= self.left and !(c.cols == 0 and c.col > self.left)) continue;
            if (c.col >= self.left + room + 1) break;
            const on = c.off >= picked[0] and c.off < picked[1];
            const ink = if (on) t.terminal.selection_ink else t.ink;
            const x = self.cellX(c.col);
            if (c.spelled()) {
                var s: [names.max_spelled]u8 = undefined;
                const words = c.spell(&s);
                if (!on) p.rounded(Rect.init(x, at.y + 1, self.cellW() * @as(i32, @intCast(c.cols)) - 1, at.h - 2), 3, t.card2);
                for (words, 0..) |w, k| self.glyph(p, x + @as(i32, @intCast(k)) * self.cellW(), at, w, 1, if (on) ink else t.ink2);
            } else if (c.cols == 0) {
                // The font has a mark to the left of where it is set.
                self.glyph(p, x, at, c.unit.cp, 1, ink);
            } else if (c.unit.cp > ' ') self.glyph(p, x, at, c.unit.cp, c.cols, ink);
        }
        if (self.hasCursor(r)) {
            const x = self.cellX(l.colOf(r, @min(self.sel.head, r.end)));
            if (self.active and self.node.focused) p.fill(Rect.init(x - 1, at.y, 2, at.h), t.accent) else p.fill(Rect.init(x, at.y, 1, at.h), t.ink2);
        }
    }

    fn glyph(self: *const Area, p: *const zui.Painter, x: i32, row: Rect, cp: u21, cols: u32, ink: zr.Pixel) void {
        const r = Rect.init(x, row.y, self.cellW() * @as(i32, @intCast(cols)), row.h);
        if (!p.visible(r.inset(-self.cellW()))) return;
        const size = self.fontSize();
        var kind: zui.painter.FontKind = .mono;
        var face = p.ui.face(kind, size);
        var index = face.font.glyphIndex(cp);
        if (index == 0) {
            const other = p.ui.face(.ui, size);
            const there = other.font.glyphIndex(cp);
            if (there != 0) {
                kind = .ui;
                face = other;
                index = there;
            }
        }
        const g = p.ui.glyphs.glyph(@intFromEnum(kind), face, index, 0) catch return;
        if (g.w == 0) return;
        const d = p.dev(r);
        const base = p.ui.baseline(.mono, size, row) * @as(i32, p.ui.scale);
        const ps = p.ui.glyphs.atlas.page_size;
        const m: zr.Mask = .{ .data = p.ui.glyphs.atlas.pageData(g.page)[@as(usize, g.y) * ps + g.x ..], .width = g.w, .height = g.h, .stride = ps };
        p.canvas.mask(d.x + g.left, base + g.top, m, ink);
    }
};
