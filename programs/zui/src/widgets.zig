//! The widgets of GUI_SPEC §3.6: box, label, button, text field, list, scroll view, menu and
//! dialog. Each damages only its own bounds when it changes.

const std = @import("std");
const zr = @import("zraster");
const zfont = @import("zfont");
const Rect = zr.Rect;
const Pixel = zr.Pixel;
const color = zr.color;
const ev_mod = @import("event.zig");
const Event = ev_mod.Event;
const sym = ev_mod.sym;
const w_mod = @import("widget.zig");
const Widget = w_mod.Widget;
const Node = w_mod.Node;
const Size = w_mod.Size;
const Callback = w_mod.Callback;
const Tone = @import("theme.zig").Tone;
const Ui = @import("ui.zig").Ui;
const Painter = @import("painter.zig").Painter;
const FontKind = @import("painter.zig").FontKind;
const layout_mod = @import("layout.zig");
const Edit = @import("edit.zig").Edit;
const View = @import("describe.zig").View;

fn isActivate(e: Event) bool {
    return e == .key and (e.key.sym == sym.@"return" or e.key.sym == sym.kp_enter or e.key.sym == sym.space);
}

fn inside(n: *const Node, x: f32, y: f32) bool {
    return x >= @as(f32, @floatFromInt(n.bounds.x)) and y >= @as(f32, @floatFromInt(n.bounds.y)) and
        x < @as(f32, @floatFromInt(n.bounds.right())) and y < @as(f32, @floatFromInt(n.bounds.bottom()));
}

/// The label of a button at `b`.
fn centred(v: View, b: Rect, label: []const u8) @import("describe.zig").Text {
    const px = v.ui.theme.font_size;
    const w = v.ui.textWidth(.ui, px, label);
    return v.within(b).line(.ui, px, label, @as(f32, @floatFromInt(b.x)) + @round((@as(f32, @floatFromInt(b.w)) - w) / 2));
}

// ---- box ------------------------------------------------------------------------------

/// A row or column of children sized by `layout.distribute`, optionally on a card.
pub const Box = struct {
    node: Node = .{},
    dir: layout_mod.Direction = .vertical,
    kids: []const Widget = &.{},
    constraints: []const layout_mod.Constraint = &.{},
    spacing: u32 = 8,
    padding: u32 = 0,
    background: ?Tone = null,

    pub fn widget(self: *Box) Widget {
        return w_mod.make(Box, self);
    }

    pub fn children(self: *Box) []const Widget {
        return self.kids;
    }

    pub fn measure(self: *Box, ui: *Ui) Size {
        var along: u32 = 0;
        var across: u32 = 0;
        for (self.kids, 0..) |k, i| {
            const m = k.measure(ui);
            const a = if (self.dir == .horizontal) m.w else m.h;
            const c = if (self.dir == .horizontal) m.h else m.w;
            along += if (i < self.constraints.len) switch (self.constraints[i]) {
                .fixed => |f| f,
                else => a,
            } else a;
            across = @max(across, c);
        }
        if (self.kids.len > 1) along += self.spacing * @as(u32, @intCast(self.kids.len - 1));
        const pad = 2 * self.padding;
        return if (self.dir == .horizontal) .{ .w = along + pad, .h = across + pad } else .{ .w = across + pad, .h = along + pad };
    }

    pub fn layout(self: *Box, ui: *Ui, r: Rect) void {
        self.node.bounds = r;
        const inner = r.inset(@intCast(self.padding));
        const n = @min(self.kids.len, max_children);
        var cs: [max_children]layout_mod.Constraint = undefined;
        var sizes: [max_children]u32 = undefined;
        for (self.kids[0..n], 0..) |k, i| {
            // A child without a constraint gets its measured size.
            cs[i] = if (i < self.constraints.len) self.constraints[i] else blk: {
                const m = k.measure(ui);
                break :blk .{ .fixed = if (self.dir == .horizontal) m.w else m.h };
            };
        }
        const horizontal = self.dir == .horizontal;
        const along: u32 = @intCast(@max(0, if (horizontal) inner.w else inner.h));
        layout_mod.distribute(cs[0..n], along, self.spacing, sizes[0..n]);
        var pos: i64 = if (horizontal) inner.x else inner.y;
        for (self.kids[0..n], sizes[0..n]) |k, sz| {
            const p: i32 = @intCast(std.math.clamp(pos, std.math.minInt(i32), std.math.maxInt(i32)));
            k.layout(ui, if (horizontal) Rect.init(p, inner.y, @intCast(sz), @max(0, inner.h)) else Rect.init(inner.x, p, @max(0, inner.w), @intCast(sz)));
            pos += @as(i64, sz) + self.spacing;
        }
    }

    pub const max_children = 32;

    pub fn paint(self: *Box, p: *Painter) void {
        const bg = self.background orelse return;
        p.rounded(self.node.bounds, @floatFromInt(p.ui.theme.radius), p.ui.theme.tone(bg));
    }
};

// ---- label ----------------------------------------------------------------------------

pub const Label = struct {
    node: Node = .{},
    text: []const u8,
    size: ?f32 = null,
    font: FontKind = .ui,
    ink: Tone = .ink,

    pub fn widget(self: *Label) Widget {
        return w_mod.make(Label, self);
    }

    fn fontSize(self: *const Label, ui: *const Ui) f32 {
        return self.size orelse ui.theme.font_size;
    }

    pub fn measure(self: *Label, ui: *Ui) Size {
        const s = self.fontSize(ui);
        return .{ .w = @intFromFloat(@ceil(ui.textWidth(self.font, s, self.text))), .h = ui.lineHeight(self.font, s) };
    }

    pub fn paint(self: *Label, p: *Painter) void {
        const s = self.fontSize(p.ui);
        const b = self.node.bounds;
        p.text(@floatFromInt(b.x), p.ui.baseline(self.font, s, b), self.text, self.font, s, p.ui.theme.tone(self.ink));
    }

    pub fn describe(self: *Label, v: View) View {
        const b = self.node.bounds;
        return v.add(.{ .role = .text, .at = b, .name = v.line(self.font, self.fontSize(v.ui), self.text, @floatFromInt(b.x)) });
    }

    pub fn setText(self: *Label, t: []const u8) void {
        self.text = t;
        self.node.invalidate();
    }
};

// ---- button ---------------------------------------------------------------------------

pub const Button = struct {
    /// The primary button's focus ring sits 2 px outside it.
    node: Node = .{ .overflow = 3 },
    label: []const u8,
    primary: bool = false,
    on_click: ?Callback = null,
    /// Clicks so far.
    clicks: u32 = 0,
    /// Drawn pressed: held, with the pointer over it.
    pressed: bool = false,
    /// Held since a press on it.
    armed: bool = false,

    pub fn widget(self: *Button) Widget {
        return w_mod.make(Button, self);
    }

    pub fn focusable(_: *Button) bool {
        return true;
    }

    pub fn measure(self: *Button, ui: *Ui) Size {
        const pad = ui.theme.padding;
        return .{
            .w = @as(u32, @intFromFloat(@ceil(ui.textWidth(.ui, ui.theme.font_size, self.label)))) + 3 * pad,
            .h = ui.lineHeight(.ui, ui.theme.font_size) + pad + pad / 2,
        };
    }

    pub fn describe(self: *Button, v: View) View {
        const b = self.node.bounds;
        return v.add(.{ .role = .button, .at = b, .name = centred(v, b, self.label), .focused = self.node.focused });
    }

    fn click(self: *Button, ui: *Ui) void {
        self.clicks += 1;
        if (self.on_click) |cb| cb.call(ui, 0);
    }

    fn setPressed(self: *Button, v: bool) void {
        if (self.pressed == v) return;
        self.pressed = v;
        self.node.invalidate();
    }

    pub fn event(self: *Button, ui: *Ui, e: Event) bool {
        switch (e) {
            .button => |b| {
                if (b.button != ev_mod.button_left) return false;
                if (b.pressed) {
                    self.armed = true;
                    self.setPressed(true);
                    return true;
                }
                const was = self.armed;
                self.armed = false;
                self.setPressed(false);
                if (was and inside(&self.node, b.x, b.y)) self.click(ui);
                return true;
            },
            .motion => |m| {
                // While held, the button shows pressed only with the pointer over it.
                if (self.armed) self.setPressed(inside(&self.node, m.x, m.y));
                return true;
            },
            .leave => {
                self.armed = false;
                self.setPressed(false);
                return true;
            },
            .key => if (isActivate(e)) {
                self.click(ui);
                return true;
            },
            else => {},
        }
        return false;
    }

    pub fn paint(self: *Button, p: *Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        var bg = if (self.primary) t.accent else t.card2;
        if (self.pressed) bg = color.over(t.pressed, bg) else if (self.node.hovered) bg = color.over(t.hover, bg);
        p.rounded(b, radius, bg);
        p.border(b, radius, 1, if (self.node.focused) t.accent else t.edge);
        if (self.node.focused and self.primary) p.border(b.inset(-2), radius + 2, 1, t.tint(120));
        const w = p.ui.textWidth(.ui, t.font_size, self.label);
        const x = @as(f32, @floatFromInt(b.x)) + @round((@as(f32, @floatFromInt(b.w)) - w) / 2);
        p.text(x, p.ui.baseline(.ui, t.font_size, b), self.label, .ui, t.font_size, if (self.primary) t.ground else t.ink);
    }
};

// ---- text field -----------------------------------------------------------------------

pub const TextField = struct {
    node: Node = .{},
    edit: Edit = .{},
    placeholder: []const u8 = "",
    /// Show a bullet per character instead of the text.
    password: bool = false,
    /// It holds a password, a key or a token: `describe` gives neither the text nor its length. A field with `password`
    /// does not need it, but one that can show its password for a while does.
    secret: bool = false,
    /// A few words at its right end, such as that Caps Lock is on; the text ends before them.
    note: []const u8 = "",
    on_submit: ?Callback = null,
    submits: u32 = 0,
    /// Logical pixels the text is scrolled left to keep the cursor in view.
    scroll: f32 = 0,
    /// All of the text is selected: what is typed next takes its place.
    all: bool = false,

    pub fn widget(self: *TextField) Widget {
        return w_mod.make(TextField, self);
    }

    pub fn focusable(_: *TextField) bool {
        return true;
    }

    pub fn text(self: *const TextField) []const u8 {
        return self.edit.text();
    }

    pub fn setText(self: *TextField, s: []const u8) void {
        self.edit.set(s);
        self.all = false;
        self.node.invalidate();
    }

    pub fn setNote(self: *TextField, s: []const u8) void {
        if (std.mem.eql(u8, self.note, s)) return;
        self.note = s;
        self.node.invalidate();
    }

    /// Where the text is, inside the border and before the note.
    fn room(self: *const TextField, ui: *const Ui) Rect {
        const pad: i32 = ui.theme.padding;
        var r = self.node.bounds.inset(pad);
        if (self.note.len != 0) r.w = @max(1, r.w - pad - self.noteWidth(ui));
        return r;
    }
    fn noteWidth(self: *const TextField, ui: *const Ui) i32 {
        return @intFromFloat(@ceil(ui.textWidth(.ui, ui.theme.font_size, self.note)));
    }

    pub fn selectAll(self: *TextField, ui: *const Ui) void {
        _ = self.edit.end();
        self.all = self.edit.len > 0;
        self.changed(ui);
    }

    /// Put `s` in at the cursor, as if typed.
    pub fn insert(self: *TextField, ui: *const Ui, s: []const u8) void {
        if (self.all) _ = self.edit.clear();
        self.all = false;
        _ = self.edit.insert(s);
        self.changed(ui);
    }

    /// What is drawn: the text, or a bullet per code point. Writes into `buf`.
    pub fn shown(self: *const TextField, buf: []u8) []const u8 {
        if (!self.password) return self.edit.text();
        const bullet = "\u{2022}";
        const n = @min(std.unicode.utf8CountCodepoints(self.edit.text()) catch 0, buf.len / bullet.len);
        for (0..n) |i| @memcpy(buf[i * bullet.len ..][0..bullet.len], bullet);
        return buf[0 .. n * bullet.len];
    }

    /// Its name is the placeholder, also while a text is there instead: it is the program's word for the field, and that it
    /// is missing would tell that a secret is not empty.
    pub fn describe(self: *TextField, v: View) View {
        const inner = self.room(v.ui);
        const secret = self.password or self.secret;
        if (self.note.len != 0) _ = v.add(.{ .role = .text, .at = Rect.init(@intCast(inner.right() + v.ui.theme.padding), inner.y, self.noteWidth(v.ui), inner.h), .name = .{ .text = self.note } });
        return v.add(.{
            .role = .field,
            .at = self.node.bounds,
            .name = .{ .text = self.placeholder },
            .value = if (secret) .{} else v.within(inner).line(.ui, v.ui.theme.font_size, self.edit.text(), @as(f32, @floatFromInt(inner.x)) - self.scroll),
            .focused = self.node.focused,
            .secret = secret,
        });
    }

    pub fn measure(_: *TextField, ui: *Ui) Size {
        return .{ .w = 160, .h = ui.lineHeight(.ui, ui.theme.font_size) + ui.theme.padding + ui.theme.padding / 2 };
    }

    pub fn event(self: *TextField, ui: *Ui, e: Event) bool {
        switch (e) {
            .key => |k| {
                if (k.sym == sym.tab or k.sym == sym.iso_left_tab or k.sym == sym.escape) return false;
                const before = .{ self.edit.len, self.edit.cursor, self.all };
                if (k.mods.ctrl) {
                    switch (k.sym) {
                        'a' => _ = self.edit.home(),
                        'e' => _ = self.edit.end(),
                        'u' => _ = self.edit.clear(),
                        else => return false,
                    }
                } else switch (k.sym) {
                    sym.left => _ = self.edit.left(),
                    sym.right => _ = self.edit.right(),
                    sym.home => _ = self.edit.home(),
                    sym.end => _ = self.edit.end(),
                    sym.backspace => _ = if (self.all) self.edit.clear() else self.edit.backspace(),
                    sym.delete => _ = if (self.all) self.edit.clear() else self.edit.delete(),
                    sym.@"return", sym.kp_enter => {
                        self.submits += 1;
                        if (self.on_submit) |cb| cb.call(ui, 0);
                        return true;
                    },
                    else => {
                        if (k.text.len == 0 or k.mods.alt) return false;
                        self.insert(ui, k.text);
                    },
                }
                self.all = false;
                if (before[0] != self.edit.len or before[1] != self.edit.cursor or before[2]) self.changed(ui);
                return true;
            },
            .button => |b| {
                if (!b.pressed) return true;
                self.all = false;
                self.placeCursor(ui, b.x);
                self.changed(ui);
                return true;
            },
            else => return false,
        }
    }

    /// Keep the cursor in view and repaint.
    fn changed(self: *TextField, ui: *const Ui) void {
        const wide: f32 = @floatFromInt(@max(1, self.room(ui).w));
        const cx = self.cursorX(ui);
        if (cx - self.scroll > wide - 2) self.scroll = cx - wide + 2;
        if (cx < self.scroll) self.scroll = cx;
        self.scroll = @max(0, self.scroll);
        self.node.invalidate();
    }

    /// Put the cursor at the character boundary nearest logical x.
    fn placeCursor(self: *TextField, ui: *const Ui, x: f32) void {
        const target = x - @as(f32, @floatFromInt(self.node.bounds.x + @as(i32, ui.theme.padding))) + self.scroll;
        var buf: [Edit.capacity * 3]u8 = undefined;
        const s = self.shown(&buf);
        var it = std.unicode.Utf8View.initUnchecked(s).iterator();
        var end: usize = 0;
        var best: usize = 0;
        var best_d: f32 = @abs(target);
        var chars: usize = 0;
        // A path can be thousands of characters: each is measured once, behind the one before it.
        var width: f32 = 0;
        var before: []const u8 = "";
        while (it.nextCodepointSlice()) |cs| {
            const both = s[end - before.len .. end + cs.len];
            width += ui.textWidth(.ui, ui.theme.font_size, both) - ui.textWidth(.ui, ui.theme.font_size, before);
            before = cs;
            end += cs.len;
            chars += 1;
            const d = @abs(width - target);
            if (d < best_d) {
                best_d = d;
                best = chars;
            }
        }
        _ = self.edit.home();
        for (0..best) |_| _ = self.edit.right();
    }

    pub fn paint(self: *TextField, p: *Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.card);
        p.border(b, radius, 1, if (self.node.focused) t.accent else t.edge);
        const inner = self.room(p.ui);
        const base = p.ui.baseline(.ui, t.font_size, b);
        if (self.note.len != 0) p.text(@floatFromInt(inner.right() + t.padding), base, self.note, .ui, t.font_size, t.danger);
        var q = p.clipped(inner);
        var buf: [Edit.capacity * 3]u8 = undefined;
        const s = self.shown(&buf);
        const x0 = @as(f32, @floatFromInt(inner.x)) - self.scroll;
        if (self.all and self.node.focused) {
            q.fill(Rect.init(@intFromFloat(@floor(x0)), b.y + 5, @intFromFloat(@ceil(p.ui.textWidth(.ui, t.font_size, s))), b.h - 10), t.tint(90));
        }
        if (s.len == 0 and !self.node.focused) {
            q.text(x0, base, self.placeholder, .ui, t.font_size, t.ink2);
        } else {
            // The painter draws so many characters at a time and no more.
            const most = 200;
            var it = std.unicode.Utf8View.initUnchecked(s).iterator();
            var x = x0;
            while (it.i < s.len and x < @as(f32, @floatFromInt(inner.right()))) {
                const from = it.i;
                for (0..most) |_| _ = it.nextCodepointSlice() orelse break;
                const width = p.ui.textWidth(.ui, t.font_size, s[from..it.i]);
                if (x + width >= @as(f32, @floatFromInt(inner.x))) q.text(x, base, s[from..it.i], .ui, t.font_size, t.ink);
                x += width;
            }
        }
        if (self.node.focused) {
            const cx = x0 + self.cursorX(p.ui);
            q.fill(Rect.init(@intFromFloat(@round(cx)), b.y + 5, 1, b.h - 10), t.ink);
        }
    }

    /// The cursor's x from the start of the text, logical pixels.
    fn cursorX(self: *const TextField, ui: *const Ui) f32 {
        var buf: [Edit.capacity * 3]u8 = undefined;
        const s = self.shown(&buf);
        const chars = self.edit.cursorChars();
        var it = std.unicode.Utf8View.initUnchecked(s).iterator();
        var end: usize = 0;
        var k: usize = 0;
        while (k < chars) : (k += 1) end += (it.nextCodepointSlice() orelse break).len;
        return ui.textWidth(.ui, ui.theme.font_size, s[0..end]);
    }
};

// ---- list -----------------------------------------------------------------------------

pub const List = struct {
    node: Node = .{},
    items: []const []const u8,
    selected: ?usize = null,
    /// Index of the first row shown.
    top: usize = 0,
    on_activate: ?Callback = null,
    activations: u32 = 0,

    pub fn widget(self: *List) Widget {
        return w_mod.make(List, self);
    }

    pub fn focusable(_: *List) bool {
        return true;
    }

    pub fn rowHeight(ui: *const Ui) u32 {
        return ui.lineHeight(.ui, ui.theme.font_size) + 8;
    }

    fn visibleRows(self: *const List, ui: *const Ui) usize {
        return @max(1, @as(usize, @intCast(@max(0, self.node.bounds.h))) / rowHeight(ui));
    }

    pub fn measure(self: *List, ui: *Ui) Size {
        return .{ .w = 160, .h = @intCast(@min(self.items.len, 8) * rowHeight(ui)) };
    }

    pub fn describe(self: *List, v: View) View {
        const t = v.ui.theme;
        const b = self.node.bounds;
        const rh: i32 = @intCast(rowHeight(v.ui));
        const rows = v.add(.{ .role = .list, .at = b, .focused = self.node.focused }).within(b.inset(1));
        var i = self.top;
        var y = b.y + 1;
        while (i < self.items.len and y < b.bottom()) : (i += 1) {
            const at = Rect.init(b.x + 1, y, b.w - 2, rh);
            _ = rows.add(.{ .role = .row, .at = at, .name = rows.line(.ui, t.font_size, self.items[i], @floatFromInt(at.x + @as(i32, t.padding))), .chosen = self.selected == i });
            y += rh;
        }
        return rows;
    }

    /// Select `i` (clamped) and scroll it into view.
    pub fn select(self: *List, ui: *Ui, i: usize) void {
        if (self.items.len == 0) return;
        const j = @min(i, self.items.len - 1);
        const vis = self.visibleRows(ui);
        if (self.selected != j) {
            self.selected = j;
            self.node.invalidate();
        }
        const top = if (j < self.top) j else if (j >= self.top + vis) j + 1 - vis else self.top;
        if (top != self.top) {
            self.top = top;
            self.node.invalidate();
        }
    }

    fn maxTop(self: *const List, ui: *const Ui) usize {
        return self.items.len -| self.visibleRows(ui);
    }

    pub fn event(self: *List, ui: *Ui, e: Event) bool {
        const vis = self.visibleRows(ui);
        switch (e) {
            .key => |k| {
                const cur = self.selected;
                switch (k.sym) {
                    sym.down => self.select(ui, if (cur) |c| c + 1 else 0),
                    sym.up => self.select(ui, if (cur) |c| c -| 1 else 0),
                    sym.home => self.select(ui, 0),
                    sym.end => self.select(ui, self.items.len -| 1),
                    sym.page_down => self.select(ui, (cur orelse 0) + vis),
                    sym.page_up => self.select(ui, (cur orelse 0) -| vis),
                    sym.@"return", sym.kp_enter => {
                        const sel = cur orelse return true;
                        self.activations += 1;
                        if (self.on_activate) |cb| cb.call(ui, sel);
                    },
                    else => return false,
                }
                return true;
            },
            .button => |b| {
                if (!b.pressed) return true;
                const dy = b.y - @as(f32, @floatFromInt(self.node.bounds.y + 1));
                if (dy < 0) return true;
                const row = self.top + @as(usize, @intFromFloat(dy / @as(f32, @floatFromInt(rowHeight(ui)))));
                if (row < self.items.len) self.select(ui, row);
                return true;
            },
            .scroll => |sc| {
                const step: i64 = @intFromFloat(std.math.clamp(@round(sc.dy), -1e6, 1e6));
                const top: usize = @intCast(std.math.clamp(@as(i64, @intCast(self.top)) + step, 0, @as(i64, @intCast(self.maxTop(ui)))));
                if (top == self.top) return false;
                self.top = top;
                self.node.invalidate();
                return true;
            },
            else => return false,
        }
    }

    pub fn paint(self: *List, p: *Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.rounded(b, radius, t.card);
        const rh: i32 = @intCast(rowHeight(p.ui));
        var q = p.clipped(b.inset(1));
        var i = self.top;
        var y = b.y + 1;
        while (i < self.items.len and y < b.bottom()) : (i += 1) {
            const row = Rect.init(b.x + 1, y, b.w - 2, rh);
            if (self.selected == i) q.fill(row, t.tint(if (self.node.focused) 70 else 40));
            q.text(@floatFromInt(row.x + @as(i32, t.padding)), p.ui.baseline(.ui, t.font_size, row), self.items[i], .ui, t.font_size, if (self.selected == i) t.ink else t.ink2);
            y += rh;
        }
        p.border(b, radius, 1, if (self.node.focused) t.accent else t.edge);
    }
};

// ---- scroll view ----------------------------------------------------------------------

/// A viewport onto a taller child: scrolls with the wheel, draws a thumb when it can scroll.
pub const ScrollView = struct {
    node: Node = .{},
    child: Widget,
    offset: u32 = 0,
    content_h: u32 = 0,
    kid: [1]Widget = undefined,

    pub fn widget(self: *ScrollView) Widget {
        self.kid = .{self.child};
        return w_mod.make(ScrollView, self);
    }

    pub fn children(self: *ScrollView) []const Widget {
        return &self.kid;
    }

    pub fn maxOffset(self: *const ScrollView) u32 {
        const h: u32 = @intCast(@max(0, self.node.bounds.h));
        return self.content_h -| h;
    }

    /// Width kept clear on the right for the thumb.
    const gutter = 8;
    /// Logical pixels per unit of wheel motion.
    const step = 40;

    pub fn layout(self: *ScrollView, ui: *Ui, r: Rect) void {
        self.node.bounds = r;
        self.content_h = @max(self.child.measure(ui).h, @as(u32, @intCast(@max(0, r.h))));
        self.offset = @min(self.offset, self.maxOffset());
        self.child.layout(ui, Rect.init(r.x, @intCast(@as(i64, r.y) - self.offset), @max(0, r.w - gutter), @intCast(@min(self.content_h, std.math.maxInt(i32)))));
    }

    pub fn event(self: *ScrollView, ui: *Ui, e: Event) bool {
        if (e != .scroll) return false;
        const want = @as(f64, @floatFromInt(self.offset)) + @as(f64, e.scroll.dy) * step;
        const next: u32 = @intFromFloat(std.math.clamp(@round(want), 0, @as(f64, @floatFromInt(self.maxOffset()))));
        if (next == self.offset) return false;
        self.offset = next;
        self.layout(ui, self.node.bounds);
        self.node.invalidate();
        return true;
    }

    pub fn paint(self: *ScrollView, p: *Painter) void {
        const b = self.node.bounds;
        const max = self.maxOffset();
        if (max == 0 or b.h <= 0) return;
        const h: u64 = @intCast(b.h);
        const th: u64 = @max(16, h * h / self.content_h);
        const ty: u64 = (h -| th) * self.offset / max;
        p.rounded(Rect.init(@as(i32, @intCast(b.right() - 6)), @intCast(b.y + @as(i64, @intCast(ty))), 4, @intCast(th)), 2, color.scale(p.ui.theme.ink2, 110));
    }
};

// ---- menu -----------------------------------------------------------------------------

pub const MenuItem = struct { label: []const u8, enabled: bool = true };

/// A popup list of commands, shown as an overlay.
pub const Menu = struct {
    /// The shadow: 3 sigma (6) each side, 3 down.
    node: Node = .{ .overflow = 3 * 6 + 3 },
    items: []const MenuItem,
    highlight: ?usize = null,
    on_activate: ?Callback = null,
    activated: ?usize = null,
    pressed_row: ?usize = null,

    pub fn widget(self: *Menu) Widget {
        return w_mod.make(Menu, self);
    }

    pub fn focusable(_: *Menu) bool {
        return true;
    }

    fn rowHeight(ui: *const Ui) u32 {
        return ui.lineHeight(.ui, ui.theme.font_size) + 10;
    }

    pub fn describe(self: *Menu, v: View) View {
        const b = self.node.bounds;
        const rh: i32 = @intCast(rowHeight(v.ui));
        const rows = v.add(.{ .role = .menu, .at = b, .focused = self.node.focused });
        for (self.items, 0..) |it, i| {
            const at = Rect.init(b.x + 4, b.y + 4 + @as(i32, @intCast(i)) * rh, b.w - 8, rh);
            _ = rows.add(.{ .role = .menu_item, .at = at, .name = rows.within(at).line(.ui, v.ui.theme.font_size, it.label, @floatFromInt(at.x + @as(i32, v.ui.theme.padding))), .disabled = !it.enabled, .chosen = self.highlight == i });
        }
        return rows;
    }

    /// Show the menu with its lower left corner at (`x`, `bottom`), kept inside the window.
    pub fn openAbove(self: *Menu, ui: *Ui, x: i32, bottom: i32) void {
        self.open(ui, x, bottom - @as(i32, @intCast(self.height(ui))));
    }

    pub fn height(self: *const Menu, ui: *const Ui) u32 {
        return @intCast(self.items.len * rowHeight(ui) + 8);
    }

    /// Show the menu with its corner at (`x`, `y`), kept inside the window.
    pub fn open(self: *Menu, ui: *Ui, x: i32, y: i32) void {
        const t = ui.theme;
        var w: f32 = 120;
        for (self.items) |it| w = @max(w, ui.textWidth(.ui, t.font_size, it.label) + 2 * @as(f32, @floatFromInt(t.padding)) + 8);
        const wi: i32 = @intFromFloat(@ceil(w));
        const hi: i32 = @intCast(self.height(ui));
        const mx = @max(0, @as(i32, @intCast(ui.width)) - wi);
        const my = @max(0, @as(i32, @intCast(ui.height)) - hi);
        self.node.bounds = Rect.init(std.math.clamp(x, 0, mx), std.math.clamp(y, 0, my), wi, hi);
        self.highlight = self.nextEnabled(null, true);
        self.activated = null;
        self.pressed_row = null;
        ui.pushOverlay(self.widget());
    }

    /// The next enabled item after `from` (or the first), wrapping; null if none is enabled.
    fn nextEnabled(self: *const Menu, from: ?usize, forward: bool) ?usize {
        const n = self.items.len;
        if (n == 0) return null;
        var i: usize = from orelse (if (forward) n - 1 else 0);
        for (0..n) |_| {
            i = if (forward) (i + 1) % n else (i + n - 1) % n;
            if (self.items[i].enabled) return i;
        }
        return null;
    }

    fn rowAt(self: *const Menu, ui: *const Ui, y: f32) ?usize {
        const dy = y - @as(f32, @floatFromInt(self.node.bounds.y + 4));
        if (dy < 0) return null;
        const row: usize = @intFromFloat(dy / @as(f32, @floatFromInt(rowHeight(ui))));
        return if (row < self.items.len) row else null;
    }

    fn activate(self: *Menu, ui: *Ui, i: usize) void {
        if (!self.items[i].enabled) return;
        self.activated = i;
        self.close(ui);
        if (self.on_activate) |cb| cb.call(ui, i);
    }

    fn setHighlight(self: *Menu, h: ?usize) void {
        if (self.highlight == h) return;
        self.highlight = h;
        self.node.invalidate();
    }

    pub fn close(self: *Menu, ui: *Ui) void {
        ui.popOverlay(self.widget());
    }

    pub fn event(self: *Menu, ui: *Ui, e: Event) bool {
        switch (e) {
            .key => |k| switch (k.sym) {
                sym.down => self.setHighlight(self.nextEnabled(self.highlight, true)),
                sym.up => self.setHighlight(self.nextEnabled(self.highlight, false)),
                sym.@"return", sym.kp_enter, sym.space => if (self.highlight) |h| self.activate(ui, h),
                sym.escape => self.close(ui),
                else => {},
            },
            .motion => |m| if (inside(&self.node, m.x, m.y)) {
                if (self.rowAt(ui, m.y)) |r| if (self.items[r].enabled) self.setHighlight(r);
            },
            .button => |b| {
                if (!inside(&self.node, b.x, b.y)) {
                    if (b.pressed) self.close(ui);
                } else if (b.pressed) {
                    self.pressed_row = self.rowAt(ui, b.y);
                } else if (self.rowAt(ui, b.y)) |r| {
                    if (self.pressed_row == r) self.activate(ui, r);
                }
            },
            else => return false,
        }
        // A menu keeps the input while it is open.
        return true;
    }

    pub fn paint(self: *Menu, p: *Painter) void {
        const t = p.ui.theme;
        const b = self.node.bounds;
        const radius: f32 = @floatFromInt(t.radius);
        p.shadow(b, t.radius, 6, 3, color.rgba(0x000000, 150));
        p.rounded(b, radius, t.card2);
        const rh: i32 = @intCast(rowHeight(p.ui));
        for (self.items, 0..) |it, i| {
            const row = Rect.init(b.x + 4, b.y + 4 + @as(i32, @intCast(i)) * rh, b.w - 8, rh);
            if (self.highlight == i) p.rounded(row, radius - 2, t.tint(60));
            p.text(@floatFromInt(row.x + @as(i32, t.padding)), p.ui.baseline(.ui, t.font_size, row), it.label, .ui, t.font_size, if (it.enabled) t.ink else color.scale(t.ink2, 140));
        }
        p.border(b, radius, 1, t.edge);
    }
};

// ---- dialog ---------------------------------------------------------------------------

/// A modal question: a scrim over the window, a card with a title, a message and buttons.
/// Tab and the arrow keys move between the buttons, Enter answers with the focused one and
/// Escape with the last.
pub const Dialog = struct {
    node: Node = .{},
    title: []const u8,
    message: []const u8,
    buttons: []const []const u8,
    /// Which button has the focus, and so Enter, when the dialog opens. Where the first one
    /// loses something, name another.
    default: usize = 0,
    focused_button: usize = 0,
    on_result: ?Callback = null,
    result: ?usize = null,
    card: Rect = .{},
    pressed: ?usize = null,

    pub fn widget(self: *Dialog) Widget {
        return w_mod.make(Dialog, self);
    }

    pub fn focusable(_: *Dialog) bool {
        return true;
    }

    pub fn open(self: *Dialog, ui: *Ui) void {
        const t = ui.theme;
        self.node.bounds = ui.bounds();
        const pad: i32 = @as(i32, t.padding) * 2;
        const w: i32 = @intCast(@min(@as(u32, 300), ui.width -| 40));
        var lines: [6]zfont.text.Line = undefined;
        const n = zfont.text.wrap(ui.logicalFace(.ui, t.font_size), self.message, @floatFromInt(@max(1, w - 2 * pad)), &lines);
        const bh: i32 = @intCast(ui.lineHeight(.ui, t.font_size) + t.padding + t.padding / 2);
        const h: i32 = 2 * pad + @as(i32, @intCast(ui.lineHeight(.ui, t.font_size + 3))) + 6 +
            @as(i32, @intCast(n * ui.lineHeight(.ui, t.font_size))) + 16 + bh;
        const W: i32 = @intCast(ui.width);
        const H: i32 = @intCast(ui.height);
        self.card = Rect.init(@divTrunc(W - w, 2), @divTrunc(H - h, 2), w, h);
        self.focused_button = @min(self.default, self.buttons.len -| 1);
        self.result = null;
        self.pressed = null;
        ui.pushOverlay(self.widget());
    }

    fn buttonRect(self: *const Dialog, ui: *const Ui, i: usize) Rect {
        const t = ui.theme;
        const bh: i32 = @intCast(ui.lineHeight(.ui, t.font_size) + t.padding + t.padding / 2);
        var x = self.card.right() - t.padding * 2;
        var k = self.buttons.len;
        while (k > 0) {
            k -= 1;
            const w: i32 = @as(i32, @intFromFloat(@ceil(ui.textWidth(.ui, t.font_size, self.buttons[k])))) + 3 * @as(i32, t.padding);
            x -= w;
            if (k == i) return Rect.init(@intCast(x), @intCast(self.card.bottom() - t.padding * 2 - bh), w, bh);
            x -= @as(i32, t.padding);
        }
        return .{};
    }

    pub fn describe(self: *Dialog, v: View) View {
        const t = v.ui.theme;
        const pad: i32 = @as(i32, t.padding) * 2;
        const title = v.line(.ui, t.font_size + 3, self.title, @floatFromInt(self.card.x + pad));
        const card = v.add(.{ .role = .dialog, .at = self.card, .name = title, .focused = self.node.focused });
        const top: i32 = self.card.y + pad + @as(i32, @intCast(v.ui.lineHeight(.ui, t.font_size + 3))) + 6;
        var lines: [6]zfont.text.Line = undefined;
        const width = self.card.w - 2 * pad;
        const n = zfont.text.wrap(v.ui.logicalFace(.ui, t.font_size), self.message, @floatFromInt(@max(1, width)), &lines);
        if (n != 0) {
            const shown = self.message[0..lines[n - 1].end];
            _ = card.add(.{
                .role = .text,
                .at = Rect.init(self.card.x + pad, top, width, @intCast(n * v.ui.lineHeight(.ui, t.font_size))),
                .name = .{ .text = shown, .cut = shown.len != self.message.len },
            });
        }
        for (self.buttons, 0..) |label, i| {
            const at = self.buttonRect(v.ui, i);
            _ = card.add(.{ .role = .button, .at = at, .name = centred(v, at, label), .focused = self.focused_button == i });
        }
        return card;
    }

    fn answer(self: *Dialog, ui: *Ui, i: usize) void {
        self.result = i;
        ui.popOverlay(self.widget());
        if (self.on_result) |cb| cb.call(ui, i);
    }

    fn moveFocus(self: *Dialog, forward: bool) void {
        const n = self.buttons.len;
        if (n == 0) return;
        self.focused_button = if (forward) (self.focused_button + 1) % n else (self.focused_button + n - 1) % n;
        self.node.invalidate();
    }

    pub fn event(self: *Dialog, ui: *Ui, e: Event) bool {
        switch (e) {
            .key => |k| switch (k.sym) {
                sym.tab => self.moveFocus(!k.mods.shift),
                sym.iso_left_tab, sym.left => self.moveFocus(false),
                sym.right => self.moveFocus(true),
                sym.@"return", sym.kp_enter, sym.space => if (self.buttons.len > 0) self.answer(ui, self.focused_button),
                sym.escape => if (self.buttons.len > 0) self.answer(ui, self.buttons.len - 1),
                else => {},
            },
            .button => |b| {
                var hit: ?usize = null;
                for (0..self.buttons.len) |i| {
                    const r = self.buttonRect(ui, i);
                    if (b.x >= @as(f32, @floatFromInt(r.x)) and b.y >= @as(f32, @floatFromInt(r.y)) and
                        b.x < @as(f32, @floatFromInt(r.right())) and b.y < @as(f32, @floatFromInt(r.bottom()))) hit = i;
                }
                if (b.pressed) {
                    self.pressed = hit;
                    if (hit) |h| self.focused_button = h;
                    self.node.invalidate();
                } else {
                    const was = self.pressed;
                    self.pressed = null;
                    self.node.invalidate();
                    if (was != null and was == hit) self.answer(ui, hit.?);
                }
            },
            else => {},
        }
        // Modal: everything stops here.
        return true;
    }

    pub fn paint(self: *Dialog, p: *Painter) void {
        const t = p.ui.theme;
        const radius: f32 = @floatFromInt(t.radius + 2);
        p.fill(self.node.bounds, color.rgba(0x000000, 110));
        p.shadow(self.card, t.radius + 2, 12, 6, color.rgba(0x000000, 170));
        p.rounded(self.card, radius, t.card);
        p.border(self.card, radius, 1, t.rule);
        const pad: i32 = @as(i32, t.padding) * 2;
        const title_size = t.font_size + 3;
        const lh: i32 = @intCast(p.ui.lineHeight(.ui, title_size));
        const title_box = Rect.init(self.card.x + pad, self.card.y + pad, self.card.w - 2 * pad, lh);
        p.text(@floatFromInt(title_box.x), p.ui.baseline(.ui, title_size, title_box), self.title, .ui, title_size, t.ink);
        var lines: [6]zfont.text.Line = undefined;
        const face = p.ui.logicalFace(.ui, t.font_size);
        const n = zfont.text.wrap(face, self.message, @floatFromInt(title_box.w), &lines);
        const mlh: i32 = @intCast(p.ui.lineHeight(.ui, t.font_size));
        for (lines[0..n], 0..) |ln, i| {
            const row = Rect.init(title_box.x, @intCast(title_box.bottom() + 6 + @as(i32, @intCast(i)) * mlh), title_box.w, mlh);
            p.text(@floatFromInt(row.x), p.ui.baseline(.ui, t.font_size, row), self.message[ln.start..ln.end], .ui, t.font_size, t.ink2);
        }
        for (self.buttons, 0..) |label, i| {
            const r = self.buttonRect(p.ui, i);
            // The filled button is the one Enter presses, wherever it stands.
            const primary = i == self.focused_button;
            var bg = if (primary) t.accent else t.card2;
            if (self.pressed == i) bg = color.over(t.pressed, bg);
            p.rounded(r, @floatFromInt(t.radius), bg);
            p.border(r, @floatFromInt(t.radius), 1, if (self.focused_button == i) t.ink else t.edge);
            const w = p.ui.textWidth(.ui, t.font_size, label);
            const x = @as(f32, @floatFromInt(r.x)) + @round((@as(f32, @floatFromInt(r.w)) - w) / 2);
            p.text(x, p.ui.baseline(.ui, t.font_size, r), label, .ui, t.font_size, if (primary) t.ground else t.ink);
        }
    }
};

// ---- tests ----------------------------------------------------------------------------

const testing = std.testing;
const Theme = @import("theme.zig").Theme;

fn testUi(ui: *Ui, root: Widget, w: u32, h: u32) !void {
    try ui.init(testing.allocator, try Theme.zinc(testing.allocator), root);
    ui.resize(w, h);
}

fn press(ui: *Ui, x: f32, y: f32) void {
    ui.dispatch(.{ .button = .{ .x = x, .y = y, .pressed = true } });
}
fn release(ui: *Ui, x: f32, y: f32) void {
    ui.dispatch(.{ .button = .{ .x = x, .y = y, .pressed = false } });
}

test "box lays its children out with layout.distribute, inside its padding" {
    var a = Label{ .text = "a" };
    var b = Label{ .text = "b" };
    const kids = [_]Widget{ a.widget(), b.widget() };
    var box = Box{ .dir = .horizontal, .kids = &kids, .constraints = &.{ .{ .fixed = 30 }, .{ .flex = 1 } }, .spacing = 4, .padding = 6 };
    var ui: Ui = undefined;
    try testUi(&ui, box.widget(), 200, 50);
    defer ui.deinit();
    try testing.expect(a.node.bounds.eql(Rect.init(6, 6, 30, 38)));
    try testing.expect(b.node.bounds.eql(Rect.init(40, 6, 154, 38)));
    const m = box.measure(&ui);
    try testing.expectEqual(@as(u32, 6 + 30 + 4 + b.measure(&ui).w + 6), m.w);
}

test "button: a click is a press and a release inside; Enter and Space click when focused" {
    var btn = Button{ .label = "Save" };
    var ui: Ui = undefined;
    try testUi(&ui, btn.widget(), 100, 40);
    defer ui.deinit();
    press(&ui, 10, 10);
    try testing.expect(btn.pressed and btn.node.focused);
    release(&ui, 10, 10);
    try testing.expectEqual(@as(u32, 1), btn.clicks);
    press(&ui, 10, 10);
    ui.dispatch(.{ .motion = .{ .x = 500, .y = 10 } });
    try testing.expect(!btn.pressed); // dragged off: shows unpressed
    release(&ui, 500, 10);
    try testing.expectEqual(@as(u32, 1), btn.clicks);
    ui.dispatch(Event.keyPress(sym.@"return"));
    ui.dispatch(Event.keyPress(sym.space));
    try testing.expectEqual(@as(u32, 3), btn.clicks);
}

test "text field: typing, editing keys, Ctrl+A/E/U, Enter submits, controls refused" {
    var tf = TextField{};
    var ui: Ui = undefined;
    try testUi(&ui, tf.widget(), 200, 40);
    defer ui.deinit();
    ui.setFocus(tf.widget());
    ui.dispatch(Event.typed("hé"));
    ui.dispatch(Event.typed("y"));
    try testing.expectEqualStrings("héy", tf.text());
    ui.dispatch(Event.keyPress(sym.left));
    ui.dispatch(Event.keyPress(sym.backspace));
    try testing.expectEqualStrings("hy", tf.text());
    ui.dispatch(.{ .key = .{ .sym = 'a', .mods = .{ .ctrl = true }, .text = "a" } });
    try testing.expectEqual(@as(usize, 0), tf.edit.cursor);
    ui.dispatch(Event.keyPress(sym.delete));
    try testing.expectEqualStrings("y", tf.text());
    ui.dispatch(.{ .key = .{ .sym = 'e', .mods = .{ .ctrl = true }, .text = "e" } });
    try testing.expectEqual(@as(usize, 1), tf.edit.cursor);
    ui.dispatch(.{ .key = .{ .sym = 0, .text = "\x1b" } });
    try testing.expectEqualStrings("y", tf.text());
    ui.dispatch(Event.keyPress(sym.@"return"));
    try testing.expectEqual(@as(u32, 1), tf.submits);
    ui.dispatch(.{ .key = .{ .sym = 'u', .mods = .{ .ctrl = true }, .text = "u" } });
    try testing.expectEqualStrings("", tf.text());
}

test "text field: Tab and Shift+Tab move focus on instead of being typed" {
    var a = TextField{};
    var b = TextField{};
    const kids = [_]Widget{ a.widget(), b.widget() };
    var box = Box{ .kids = &kids, .constraints = &.{ .{ .fixed = 30 }, .{ .fixed = 30 } } };
    var ui: Ui = undefined;
    try testUi(&ui, box.widget(), 200, 100);
    defer ui.deinit();
    ui.setFocus(a.widget());
    ui.dispatch(.{ .key = .{ .sym = sym.tab, .text = "\t" } });
    try testing.expect(b.node.focused);
    ui.dispatch(.{ .key = .{ .sym = sym.iso_left_tab, .mods = .{ .shift = true } } });
    try testing.expect(a.node.focused);
    try testing.expectEqualStrings("", a.text());
}

test "text field: with all of it selected, what comes next takes its place, and a key that moves lets go" {
    var tf = TextField{};
    var ui: Ui = undefined;
    try testUi(&ui, tf.widget(), 200, 40);
    defer ui.deinit();
    ui.setFocus(tf.widget());
    const Row = struct { u32, []const u8, []const u8 };
    for ([_]Row{ .{ 'x', "x", "x" }, .{ sym.backspace, "", "" }, .{ sym.delete, "", "" }, .{ sym.end, "", "old" }, .{ sym.left, "", "old" }, .{ 0xffe1, "", "old" } }) |row| {
        tf.setText("old");
        tf.selectAll(&ui);
        ui.dispatch(.{ .key = .{ .sym = row[0], .text = row[1] } });
        try testing.expectEqualStrings(row[2], tf.text());
        // Shift alone changes nothing yet.
        try testing.expectEqual(row[0] == 0xffe1, tf.all);
    }
    tf.insert(&ui, "a b\n");
    try testing.expectEqualStrings("a b", tf.text());
    tf.selectAll(&ui);
    press(&ui, 190, 20);
    ui.dispatch(Event.typed("c"));
    try testing.expectEqualStrings("a bc", tf.text());
    tf.setText("");
    tf.selectAll(&ui);
    try testing.expect(!tf.all);
}

test "text field: a click puts the cursor between the two characters it is nearest to" {
    var tf = TextField{};
    var ui: Ui = undefined;
    try testUi(&ui, tf.widget(), 400, 40);
    defer ui.deinit();
    const text = "AVATAR /To\u{e9}\u{f8}W.";
    const from: f32 = @floatFromInt(tf.node.bounds.x + @as(i32, ui.theme.padding));
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (true) {
        const end = it.i;
        tf.setText(text);
        press(&ui, from + ui.textWidth(.ui, ui.theme.font_size, text[0..end]) + 0.5, 20);
        try testing.expectEqual(end, tf.edit.cursor);
        if (it.nextCodepointSlice() == null) break;
    }
    // Far to the right of a text that fills the field.
    const most: [Edit.capacity]u8 = @splat('x');
    tf.setText(&most);
    tf.selectAll(&ui);
    press(&ui, 398, 20);
    try testing.expectEqual(Edit.capacity, tf.edit.cursor);
}

test "text field: a click finds its place in a text whose letters are kerned" {
    var tf = TextField{};
    var ui: Ui = undefined;
    try testUi(&ui, tf.widget(), 400, 40);
    defer ui.deinit();
    // The bundled fonts have no kerning.
    const box = [_][2]i16{ .{ 0, 0 }, .{ 0, 700 }, .{ 700, 700 }, .{ 700, 0 } };
    const kerned = try zfont.testfont.mini(testing.allocator, .{
        .glyphs = &.{ .empty, .{ .simple = &.{&box} }, .{ .simple = &.{&box} } },
        .advances = &.{ 0, 800, 800 },
        .map = &.{ .{ 'A', 1 }, .{ 'V', 2 } },
        .kern = &.{ .{ 1, 2, -300 }, .{ 2, 1, -300 } },
    });
    defer testing.allocator.free(kerned);
    ui.fonts[0] = try zfont.Font.init(kerned);
    const text = "AVAVAVAVAV";
    try testing.expect(ui.textWidth(.ui, 13, text) < 10 * ui.textWidth(.ui, 13, "A") - 30);
    const from: f32 = @floatFromInt(tf.node.bounds.x + @as(i32, ui.theme.padding));
    for (0..text.len + 1) |end| {
        tf.setText(text);
        press(&ui, from + ui.textWidth(.ui, ui.theme.font_size, text[0..end]) + 0.5, 20);
        try testing.expectEqual(end, tf.edit.cursor);
    }
}

test "text field: the end of a text longer than the painter draws at once is seen" {
    var tf = TextField{};
    var ui: Ui = undefined;
    try testUi(&ui, tf.widget(), 200, 40);
    defer ui.deinit();
    const most: [Edit.capacity]u8 = @splat('x');
    var s = try zr.Surface.init(testing.allocator, 200, 40);
    defer s.deinit(testing.allocator);
    for ([_]usize{ 199, 201, 700, Edit.capacity }) |n| {
        tf.setText(most[0..n]);
        tf.selectAll(&ui);
        ui.paintAll(s);
        // A letter stands in every 20 pixels between the paddings.
        var x: u32 = 20;
        while (x + 20 <= 180) : (x += 20) {
            var dark: usize = 0;
            for (x..x + 20) |px| for (10..30) |py| {
                if (s.get(@intCast(px), @intCast(py)) != s.get(@intCast(x), 8)) dark += 1;
            };
            try testing.expect(dark > 10);
        }
    }
}

test "text field: a password shows bullets, never the text" {
    var tf = TextField{ .password = true };
    tf.setText("hunter2");
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("•••••••", tf.shown(&buf));
}

test "list: arrows, Home/End, PageUp/PageDown move the selection and keep it in view" {
    const items = [_][]const u8{ "a", "b", "c", "d", "e", "f", "g", "h", "i", "j" };
    var list = List{ .items = &items };
    var ui: Ui = undefined;
    try testUi(&ui, list.widget(), 120, 100);
    defer ui.deinit();
    ui.resize(120, 3 * List.rowHeight(&ui) + 2); // three rows visible
    ui.setFocus(list.widget());
    ui.dispatch(Event.keyPress(sym.down));
    try testing.expectEqual(@as(?usize, 0), list.selected);
    ui.dispatch(Event.keyPress(sym.end));
    try testing.expectEqual(@as(?usize, 9), list.selected);
    try testing.expectEqual(@as(usize, 7), list.top);
    ui.dispatch(Event.keyPress(sym.page_up));
    try testing.expectEqual(@as(?usize, 6), list.selected);
    ui.dispatch(Event.keyPress(sym.home));
    try testing.expectEqual(@as(?usize, 0), list.selected);
    try testing.expectEqual(@as(usize, 0), list.top);
    ui.dispatch(Event.keyPress(sym.up));
    try testing.expectEqual(@as(?usize, 0), list.selected);
    ui.dispatch(Event.keyPress(sym.@"return"));
    try testing.expectEqual(@as(u32, 1), list.activations);
    // A click selects the row under the pointer.
    const rh: f32 = @floatFromInt(List.rowHeight(&ui));
    press(&ui, 10, 1 + rh * 2 + 3);
    release(&ui, 10, 1 + rh * 2 + 3);
    try testing.expectEqual(@as(?usize, 2), list.selected);
    // The wheel scrolls the rows, clamped.
    ui.dispatch(.{ .scroll = .{ .x = 10, .y = 10, .dy = 2 } });
    try testing.expectEqual(@as(usize, 2), list.top);
    ui.dispatch(.{ .scroll = .{ .x = 10, .y = 10, .dy = 100 } });
    try testing.expectEqual(@as(usize, 7), list.top);
}

test "scroll view: the wheel moves the child, clamped to the content" {
    var labels: [12]Label = undefined;
    var kids: [12]Widget = undefined;
    for (&labels, &kids) |*l, *k| {
        l.* = .{ .text = "row" };
        k.* = l.widget();
    }
    var col = Box{ .kids = &kids };
    var sv = ScrollView{ .child = col.widget() };
    var ui: Ui = undefined;
    try testUi(&ui, sv.widget(), 120, 60);
    defer ui.deinit();
    const content = sv.content_h;
    try testing.expect(content > 60);
    ui.dispatch(.{ .scroll = .{ .x = 10, .y = 10, .dy = 1 } });
    try testing.expect(sv.offset > 0);
    try testing.expectEqual(-@as(i32, @intCast(sv.offset)), col.node.bounds.y);
    ui.dispatch(.{ .scroll = .{ .x = 10, .y = 10, .dy = 1000 } });
    try testing.expectEqual(sv.maxOffset(), sv.offset);
    ui.dispatch(.{ .scroll = .{ .x = 10, .y = 10, .dy = -1000 } });
    try testing.expectEqual(@as(u32, 0), sv.offset);
}

test "scroll view: at its limit the wheel repaints nothing and passes the event on" {
    var labels: [12]Label = undefined;
    var kids: [12]Widget = undefined;
    for (&labels, &kids) |*l, *k| {
        l.* = .{ .text = "row" };
        k.* = l.widget();
    }
    var col = Box{ .kids = &kids };
    var sv = ScrollView{ .child = col.widget() };
    var ui: Ui = undefined;
    try testUi(&ui, sv.widget(), 120, 60);
    defer ui.deinit();
    var s = try zr.Surface.init(testing.allocator, 120, 60);
    defer s.deinit(testing.allocator);
    ui.dispatch(.{ .scroll = .{ .x = 10, .y = 10, .dy = 1000 } });
    _ = ui.paint(s);
    const end: Event = .{ .scroll = .{ .x = 10, .y = 10, .dy = 1 } };
    try testing.expect(!sv.event(&ui, end));
    ui.dispatch(end);
    try testing.expect(ui.paint(s).isEmpty());
    try testing.expectEqual(sv.maxOffset(), sv.offset);
}

test "menu: arrows skip disabled items, Enter activates, Escape and outside clicks close" {
    var btn = Button{ .label = "x" };
    var ui: Ui = undefined;
    try testUi(&ui, btn.widget(), 300, 200);
    defer ui.deinit();
    ui.setFocus(btn.widget());
    var menu = Menu{ .items = &.{ .{ .label = "Open" }, .{ .label = "Close", .enabled = false }, .{ .label = "Quit" } } };
    menu.open(&ui, 20, 20);
    try testing.expect(ui.isOpen(menu.widget()) and menu.node.focused);
    try testing.expectEqual(@as(?usize, 0), menu.highlight);
    ui.dispatch(Event.keyPress(sym.down));
    try testing.expectEqual(@as(?usize, 2), menu.highlight);
    ui.dispatch(Event.keyPress(sym.down));
    try testing.expectEqual(@as(?usize, 0), menu.highlight); // wraps
    ui.dispatch(Event.keyPress(sym.@"return"));
    try testing.expectEqual(@as(?usize, 0), menu.activated);
    try testing.expect(!ui.isOpen(menu.widget()) and btn.node.focused);
    menu.open(&ui, 20, 20);
    ui.dispatch(Event.keyPress(sym.escape));
    try testing.expect(!ui.isOpen(menu.widget()));
    menu.open(&ui, 20, 20);
    press(&ui, 290, 190);
    try testing.expect(!ui.isOpen(menu.widget()));
    try testing.expectEqual(@as(u32, 0), btn.clicks);
    // The menu stays inside the window.
    menu.open(&ui, 290, 190);
    try testing.expect(ui.bounds().containsRect(menu.node.bounds));
}

test "a menu's shadow is inside its damage: opening and closing repaint all of it" {
    var btn = Button{ .label = "x" };
    var ui: Ui = undefined;
    try testUi(&ui, btn.widget(), 300, 200);
    defer ui.deinit();
    var inc = try zr.Surface.init(testing.allocator, 300, 200);
    defer inc.deinit(testing.allocator);
    var full = try zr.Surface.init(testing.allocator, 300, 200);
    defer full.deinit(testing.allocator);
    _ = ui.paint(inc);
    var menu = Menu{ .items = &.{ .{ .label = "Open" }, .{ .label = "Quit" } } };
    menu.open(&ui, 100, 60);
    _ = ui.paint(inc);
    ui.paintAll(full);
    try testing.expect(inc.eql(full));
    menu.close(&ui);
    _ = ui.paint(inc);
    ui.paintAll(full);
    try testing.expect(inc.eql(full));
}

test "dialog: modal; Tab moves between buttons; Enter answers; Escape answers with the last" {
    var btn = Button{ .label = "x" };
    var ui: Ui = undefined;
    try testUi(&ui, btn.widget(), 320, 220);
    defer ui.deinit();
    var dlg = Dialog{ .title = "Delete?", .message = "The file goes to the trash.", .buttons = &.{ "Delete", "Cancel" } };
    dlg.open(&ui);
    try testing.expect(dlg.node.focused);
    press(&ui, 5, 5); // on the scrim: ignored, still open
    release(&ui, 5, 5);
    try testing.expect(ui.isOpen(dlg.widget()) and btn.clicks == 0);
    ui.dispatch(Event.keyPress(sym.tab));
    try testing.expectEqual(@as(usize, 1), dlg.focused_button);
    ui.dispatch(Event.keyPress(sym.tab));
    try testing.expectEqual(@as(usize, 0), dlg.focused_button);
    ui.dispatch(Event.keyPress(sym.@"return"));
    try testing.expectEqual(@as(?usize, 0), dlg.result);
    try testing.expect(!ui.isOpen(dlg.widget()));
    dlg.open(&ui);
    ui.dispatch(Event.keyPress(sym.escape));
    try testing.expectEqual(@as(?usize, 1), dlg.result);
    dlg.open(&ui);
    const r = dlg.buttonRect(&ui, 1);
    press(&ui, @floatFromInt(r.x + 2), @floatFromInt(r.y + 2));
    release(&ui, @floatFromInt(r.x + 2), @floatFromInt(r.y + 2));
    try testing.expectEqual(@as(?usize, 1), dlg.result);
}

test "dialog: the filled button is the one Enter presses, from the one it opens with on" {
    var btn = Button{ .label = "x" };
    var ui: Ui = undefined;
    try testUi(&ui, btn.widget(), 320, 220);
    defer ui.deinit();
    var s = try zr.Surface.init(testing.allocator, 320, 220);
    defer s.deinit(testing.allocator);
    var dlg = Dialog{ .title = "Delete?", .message = "It cannot be undone.", .buttons = &.{ "Delete", "Cancel" }, .default = 1 };
    dlg.open(&ui);
    // Cancel, then Delete, then Cancel again.
    for ([_]usize{ 1, 0, 1 }) |want| {
        _ = ui.paint(s);
        for (0..2) |i| {
            const r = dlg.buttonRect(&ui, i);
            const fill = s.get(@intCast(r.x + 4), @intCast(r.y + 4));
            try testing.expectEqual(i == want, fill == ui.theme.accent);
        }
        ui.dispatch(Event.keyPress(sym.tab));
    }
    ui.dispatch(Event.keyPress(sym.tab));
    ui.dispatch(Event.keyPress(sym.@"return"));
    try testing.expectEqual(@as(?usize, 1), dlg.result);
    // It opens where it did before, not where it was left; and never past the last button.
    dlg.open(&ui);
    try testing.expectEqual(@as(usize, 1), dlg.focused_button);
    ui.dispatch(Event.keyPress(sym.escape));
    dlg.default = 7;
    dlg.open(&ui);
    try testing.expectEqual(@as(usize, 1), dlg.focused_button);
}

test "a changed widget damages its own bounds and nothing else" {
    var a = Button{ .label = "A" };
    var tf = TextField{};
    const kids = [_]Widget{ a.widget(), tf.widget() };
    var box = Box{ .kids = &kids, .constraints = &.{ .{ .fixed = 30 }, .{ .fixed = 30 } }, .padding = 4 };
    var ui: Ui = undefined;
    try testUi(&ui, box.widget(), 200, 100);
    defer ui.deinit();
    var s = try zr.Surface.init(testing.allocator, 200, 100);
    defer s.deinit(testing.allocator);
    _ = ui.paint(s);
    ui.setFocus(tf.widget());
    _ = ui.paint(s);
    ui.dispatch(Event.typed("q"));
    const r = ui.paint(s);
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expect(r.rects[0].eql(tf.node.bounds));
}
