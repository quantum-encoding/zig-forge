//! The list of a folder's files: name, size and date, with more than one selected at a time.

const std = @import("std");
const zui = @import("zui");
const zr = @import("zraster");
const names = @import("names.zig");
const Rect = zr.Rect;
const Ui = zui.Ui;
const sym = zui.event.sym;

pub const Kind = enum { folder, file, link, other };

pub const Entry = struct {
    name: []const u8,
    kind: Kind = .file,
    /// A link to a folder is entered like one.
    enters: bool = false,
    size: u64 = 0,
    /// "2026-12-25 10:04", or what else says when it was changed last.
    when: [16]u8 = @splat(' '),
    selected: bool = false,
};

pub const row_h = 24;
const size_w = 76;
const when_w = 118;
const double_click_ms = 400;

pub const Rows = struct {
    node: zui.Node = .{},
    entries: []Entry = &.{},
    /// Where the keys are; meaningless when there are no entries.
    cursor: usize = 0,
    /// Where a range that Shift extends began.
    anchor: usize = 0,
    top: usize = 0,
    clicked: struct { row: usize = 0, at: u64 = 0 } = .{},
    ctx: *anyopaque,
    cb: *const Callbacks,

    pub const Callbacks = struct {
        /// Enter, or a double click.
        open: *const fn (*anyopaque, usize) void,
        /// The other button, on this row or on none, at this place of the window.
        menu: *const fn (*anyopaque, row: ?usize, x: i32, y: i32) void,
        changed: *const fn (*anyopaque) void,
        /// Milliseconds, from anywhere.
        now: *const fn (*anyopaque) u64,
    };

    pub fn widget(self: *Rows) zui.Widget {
        return zui.widget.make(Rows, self);
    }
    pub fn focusable(_: *Rows) bool {
        return true;
    }
    pub fn measure(_: *Rows, _: *Ui) zui.widget.Size {
        return .{ .w = 320, .h = 10 * row_h };
    }
    pub fn layout(self: *Rows, _: *Ui, r: Rect) void {
        self.node.bounds = r;
        self.show(self.cursor);
    }

    /// Other entries. The one called `keep` is where the keys are then, or, if it is not there, the
    /// one in place `else_at`.
    pub fn set(self: *Rows, entries: []Entry, keep: ?[]const u8, else_at: usize) void {
        self.entries = entries;
        self.top = 0;
        self.clicked.at = 0;
        const at = if (keep) |k| for (entries, 0..) |e, i| {
            if (std.mem.eql(u8, e.name, k)) break i;
        } else else_at else else_at;
        self.only(@min(at, entries.len -| 1));
    }

    pub fn count(self: *const Rows) usize {
        var n: usize = 0;
        for (self.entries) |e| n += @intFromBool(e.selected);
        return n;
    }

    fn visible(self: *const Rows) usize {
        return @max(1, @as(usize, @intCast(@max(0, self.node.bounds.h - 2))) / row_h);
    }

    fn show(self: *Rows, i: usize) void {
        const n = self.visible();
        if (i < self.top) self.top = i else if (i >= self.top + n) self.top = i + 1 - n;
        self.top = @min(self.top, self.entries.len -| n);
        self.node.invalidate();
    }

    /// Select this one and no other.
    pub fn only(self: *Rows, i: usize) void {
        for (self.entries, 0..) |*e, j| e.selected = i == j;
        self.cursor = @min(i, self.entries.len -| 1);
        self.anchor = self.cursor;
        self.show(self.cursor);
        self.cb.changed(self.ctx);
    }

    fn none(self: *Rows) void {
        for (self.entries) |*e| e.selected = false;
        self.node.invalidate();
        self.cb.changed(self.ctx);
    }

    pub fn all(self: *Rows) void {
        for (self.entries) |*e| e.selected = true;
        self.node.invalidate();
        self.cb.changed(self.ctx);
    }

    fn range(self: *Rows, to: usize) void {
        const a = @min(self.anchor, to);
        const b = @max(self.anchor, to);
        for (self.entries, 0..) |*e, j| e.selected = j >= a and j <= b;
        self.cursor = to;
        self.show(to);
        self.cb.changed(self.ctx);
    }

    fn rowAt(self: *const Rows, y: f32) ?usize {
        const dy = y - @as(f32, @floatFromInt(self.node.bounds.y + 1));
        if (dy < 0) return null;
        const i = self.top + @as(usize, @intFromFloat(dy / row_h));
        return if (i < self.entries.len) i else null;
    }

    pub fn event(self: *Rows, _: *Ui, e: zui.Event) bool {
        switch (e) {
            .key => |k| {
                if (self.entries.len == 0) return false;
                const last = self.entries.len - 1;
                const to = switch (k.sym) {
                    sym.up => self.cursor -| 1,
                    sym.down => self.cursor + 1,
                    sym.page_up => self.cursor -| self.visible(),
                    sym.page_down => self.cursor + self.visible(),
                    sym.home => 0,
                    sym.end => last,
                    sym.@"return", sym.kp_enter => {
                        self.cb.open(self.ctx, self.cursor);
                        return true;
                    },
                    else => {
                        // To the next name that begins so.
                        if (k.text.len == 0 or k.text[0] <= ' ' or k.mods.ctrl or k.mods.alt or k.mods.super) return false;
                        for (1..self.entries.len + 1) |d| {
                            const i = (self.cursor + d) % self.entries.len;
                            if (!std.ascii.startsWithIgnoreCase(self.entries[i].name, k.text)) continue;
                            self.only(i);
                            break;
                        }
                        return true;
                    },
                };
                if (k.mods.shift) self.range(@min(to, last)) else self.only(@min(to, last));
            },
            .button => |b| {
                if (!b.pressed) return true;
                const at = self.rowAt(b.y);
                if (b.button == zui.event.button_right) {
                    if (at) |i| {
                        if (!self.entries[i].selected) self.only(i);
                    } else self.none();
                    self.cb.menu(self.ctx, at, @intFromFloat(b.x), @intFromFloat(b.y));
                    return true;
                }
                if (b.button != zui.event.button_left) return true;
                const i = at orelse {
                    self.none();
                    return true;
                };
                const now = self.cb.now(self.ctx);
                const twice = self.clicked.at != 0 and self.clicked.row == i and now -| self.clicked.at <= double_click_ms and !b.mods.ctrl and !b.mods.shift;
                self.clicked = .{ .row = i, .at = if (twice) 0 else now };
                if (twice) return self.opened(i);
                if (b.mods.shift) {
                    self.range(i);
                } else if (b.mods.ctrl) {
                    self.entries[i].selected = !self.entries[i].selected;
                    self.cursor = i;
                    self.anchor = i;
                    self.node.invalidate();
                    self.cb.changed(self.ctx);
                } else self.only(i);
            },
            .scroll => |s| {
                const step: i64 = @intFromFloat(std.math.clamp(@round(s.dy * 3), -1e6, 1e6));
                self.top = @intCast(std.math.clamp(@as(i64, @intCast(self.top)) + step, 0, @as(i64, @intCast(self.entries.len -| self.visible()))));
                self.node.invalidate();
            },
            else => return false,
        }
        return true;
    }

    fn opened(self: *Rows, i: usize) bool {
        self.cb.open(self.ctx, i);
        return true;
    }

    pub fn describe(self: *Rows, v: zui.describe.View) zui.describe.View {
        const b = self.node.bounds;
        const rows = v.add(.{ .role = .list, .at = b, .focused = self.node.focused }).within(b.inset(1));
        for (0..self.visible() + 1) |k| {
            const i = self.top + k;
            if (i >= self.entries.len) break;
            const e = &self.entries[i];
            const r = Rect.init(b.x + 1, b.y + 1 + @as(i32, @intCast(k * row_h)), b.w - 2, row_h);
            var safe_buf: [names.max_shown]u8 = undefined;
            var cut: [names.max_shown + 3]u8 = undefined;
            const name = names.safe(&safe_buf, e.name);
            const seen = fit(v.ui, name, @floatFromInt(@max(0, @as(i32, @intCast(r.right())) - 12 - when_w - size_w - (r.x + 34))), &cut);
            var size_buf: [16]u8 = undefined;
            var value: [64]u8 = undefined;
            const kind = switch (e.kind) {
                .file => size(&size_buf, e.size),
                .folder => "folder",
                .link => "link",
                .other => "device",
            };
            _ = rows.add(.{
                .role = .row,
                .at = r,
                .name = .{ .text = seen, .cut = seen.ptr != name.ptr },
                .value = .{ .text = std.fmt.bufPrint(&value, "{s}, {s}", .{ kind, &e.when }) catch kind },
                .chosen = e.selected,
                .focused = self.node.focused and i == self.cursor,
            });
        }
        return rows;
    }

    pub fn paint(self: *Rows, p: *zui.Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.card);
        const q = p.clipped(b.inset(1));
        for (0..self.visible() + 1) |k| {
            const i = self.top + k;
            if (i >= self.entries.len) break;
            const e = &self.entries[i];
            const r = Rect.init(b.x + 1, b.y + 1 + @as(i32, @intCast(k * row_h)), b.w - 2, row_h);
            if (e.selected) q.fill(r, zr.color.rgba(0x93b4f5, if (self.node.focused) 70 else 40));
            if (self.node.focused and i == self.cursor) q.border(r, 0, 1, zr.color.rgba(0x93b4f5, 140));
            icon(q, r.x + 10, r.y + 5, e.kind, t);
            const line = p.ui.baseline(.ui, t.font_size, r);
            const ink = if (e.selected) t.ink else t.ink2;
            const right: i32 = @intCast(r.right());
            const room = right - 12 - when_w - size_w - (r.x + 34);
            var safe_buf: [names.max_shown]u8 = undefined;
            var cut: [names.max_shown + 3]u8 = undefined;
            q.text(@floatFromInt(r.x + 34), line, fit(p.ui, names.safe(&safe_buf, e.name), @floatFromInt(@max(0, room)), &cut), .ui, t.font_size, if (e.kind == .folder) t.ink else ink);
            var size_buf: [16]u8 = undefined;
            const s = switch (e.kind) {
                .file => size(&size_buf, e.size),
                .folder => "",
                .link => "link",
                .other => "device",
            };
            q.text(@as(f32, @floatFromInt(right - 24 - when_w)) - p.ui.textWidth(.ui, t.font_size, s), line, s, .ui, t.font_size, t.ink2);
            q.text(@floatFromInt(right - 10 - when_w), line, &e.when, .ui, t.font_size, t.ink2);
        }
        p.border(b, radius, 1, if (self.node.focused) t.accent else t.rule);
    }
};

fn icon(p: zui.Painter, x: i32, y: i32, kind: Kind, t: anytype) void {
    switch (kind) {
        .folder => {
            p.rounded(Rect.init(x, y + 1, 7, 5), 1.5, t.accent);
            p.rounded(Rect.init(x, y + 3, 15, 10), 1.5, t.accent);
        },
        .file => {
            p.border(Rect.init(x + 2, y, 11, 14), 1.5, 1, t.ink2);
            for (0..3) |i| p.fill(Rect.init(x + 5, y + 4 + 3 * @as(i32, @intCast(i)), 5, 1), t.ink2);
        },
        .link => {
            p.border(Rect.init(x + 2, y, 11, 14), 1.5, 1, t.ink2);
            p.fill(Rect.init(x + 5, y + 8, 5, 3), t.accent);
        },
        .other => p.border(Rect.init(x + 2, y + 3, 11, 8), 4, 1, t.ink2),
    }
}

/// "512", "4.0 kB", "1.2 GB": three figures at most, in thousands.
pub fn size(buf: *[16]u8, n: u64) []const u8 {
    if (n < 1000) return std.fmt.bufPrint(buf, "{d} B", .{n}) catch "";
    var v = n;
    var unit: usize = 0;
    while (v >= 1_000_000) : (unit += 1) v /= 1000;
    // In tenths of the next unit, rounded; at a thousand it is one of the unit after.
    var tenths = (v + 50) / 100;
    if (tenths >= 10_000) {
        tenths = 10;
        unit += 1;
    }
    const u = "kMGTPE"[unit];
    if (tenths < 100) return std.fmt.bufPrint(buf, "{d}.{d} {c}B", .{ tenths / 10, tenths % 10, u }) catch "";
    return std.fmt.bufPrint(buf, "{d} {c}B", .{ @min(999, (tenths + 5) / 10), u }) catch "";
}

/// `text`, or as much of its beginning as fits in `room` logical pixels with an ellipsis.
pub fn fit(ui: *const Ui, text: []const u8, room: f32, buf: *[names.max_shown + 3]u8) []const u8 {
    const px = ui.theme.font_size;
    if (ui.textWidth(.ui, px, text) <= room) return text;
    const dots = "\u{2026}";
    // The widest beginning that fits, by halves; the width grows with the length.
    var lo: usize = 0;
    var hi = text.len;
    while (lo < hi) {
        const mid = (lo + hi + 1) / 2;
        if (ui.textWidth(.ui, px, whole(text, mid)) + ui.textWidth(.ui, px, dots) <= room) lo = mid else hi = mid - 1;
    }
    const s = whole(text, lo);
    if (s.len == 0) return "";
    @memcpy(buf[0..s.len], s);
    @memcpy(buf[s.len..][0..dots.len], dots);
    return buf[0 .. s.len + dots.len];
}

fn whole(text: []const u8, n: usize) []const u8 {
    var i = n;
    while (i > 0 and i < text.len and text[i] & 0xc0 == 0x80) i -= 1;
    return text[0..i];
}
