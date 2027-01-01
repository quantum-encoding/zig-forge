//! A zui window: the widget tree, input routing, focus, pointer capture, overlays (menus and
//! dialogs) and damage-driven repaint. A widget that changes damages its own bounds; `paint`
//! repaints only the damaged region, in tree order then overlays, and returns it (in device
//! pixels) for the commit.

const std = @import("std");
const zr = @import("zraster");
const zfont = @import("zfont");
const bundled = @import("zfont_bundled");
const Rect = zr.Rect;
const Surface = zr.Surface;
const ev_mod = @import("event.zig");
const Event = ev_mod.Event;
const sym = ev_mod.sym;
const w_mod = @import("widget.zig");
const Widget = w_mod.Widget;
const Theme = @import("theme.zig").Theme;
const painter = @import("painter.zig");
const Painter = painter.Painter;
const FontKind = painter.FontKind;

pub const max_overlays = 4;
const max_depth = 32;

pub const Ui = struct {
    allocator: std.mem.Allocator,
    theme: Theme,
    scale: u16,
    fonts: [2]zfont.Font,
    glyphs: zfont.GlyphCache,
    shadows: zr.shape.ShadowCache = .{},
    root: Widget,
    overlays: [max_overlays]Widget = undefined,
    /// Focus before each overlay opened, restored when it closes.
    saved_focus: [max_overlays]?Widget = undefined,
    n_overlays: usize = 0,
    /// Under the widgets, in place of the theme's ground: 0 for a window that is seen through
    /// where nothing is painted.
    background: ?zr.Pixel = null,
    width: u32 = 0,
    height: u32 = 0,
    dirty: zr.Region = .{},
    focus: ?Widget = null,
    capture: ?Widget = null,
    hover: ?Widget = null,

    /// `self` must stay where it is: widgets point back at it.
    pub fn init(self: *Ui, allocator: std.mem.Allocator, theme: Theme, root: Widget) !void {
        self.* = .{
            .allocator = allocator,
            .theme = theme,
            .scale = theme.scale,
            .fonts = .{ try zfont.Font.init(bundled.inter_regular), try zfont.Font.init(bundled.jetbrains_mono_regular) },
            .glyphs = try zfont.GlyphCache.init(allocator, 512, 4),
            .root = root,
        };
        self.attach(root);
    }

    pub fn deinit(self: *Ui) void {
        self.glyphs.deinit();
        self.shadows.deinit(self.allocator);
    }

    fn attach(self: *Ui, w: Widget) void {
        w.node().ui = self;
        for (w.children()) |c| self.attach(c);
    }

    pub fn bounds(self: *const Ui) Rect {
        return Rect.init(0, 0, @intCast(self.width), @intCast(self.height));
    }

    /// Lay the tree out for a `width`×`height` (logical) window and damage all of it.
    pub fn resize(self: *Ui, width: u32, height: u32) void {
        self.width = width;
        self.height = height;
        self.relayout();
    }

    /// Lay everything out again and damage the whole window. A widget that came into the tree after `init` belongs to
    /// the window from here on: until then no change of its own is drawn.
    pub fn relayout(self: *Ui) void {
        self.attach(self.root);
        for (self.overlays[0..self.n_overlays]) |o| self.attach(o);
        self.root.layout(self, self.bounds());
        for (self.overlays[0..self.n_overlays]) |o| o.layout(self, o.node().bounds);
        self.damage(self.bounds());
    }

    /// Everything is drawn with `theme` from here on, at the scale there is.
    pub fn setTheme(self: *Ui, theme: Theme) void {
        self.theme = theme;
        self.theme.scale = self.scale;
        // Before the window has a size there is nothing to lay out, and some would take 0 for one.
        if (self.width > 0) self.relayout();
    }

    pub fn damage(self: *Ui, r: Rect) void {
        self.dirty.add(r.intersect(self.bounds()));
    }

    // ---- text metrics -----------------------------------------------------------------

    /// The font at `size` logical pixels per em, in device pixels.
    pub fn face(self: *const Ui, kind: FontKind, size: f32) zfont.Face {
        return .{ .font = &self.fonts[@intFromEnum(kind)], .px = size * @as(f32, @floatFromInt(self.scale)) };
    }

    /// The font at `size` pixels per em, unscaled: for measuring in logical pixels.
    pub fn logicalFace(self: *const Ui, kind: FontKind, size: f32) zfont.Face {
        return .{ .font = &self.fonts[@intFromEnum(kind)], .px = size };
    }

    /// Advance width of `s` in logical pixels.
    pub fn textWidth(self: *const Ui, kind: FontKind, size: f32, s: []const u8) f32 {
        return zfont.text.measure(self.logicalFace(kind, size), s);
    }

    /// Line height in whole logical pixels.
    pub fn lineHeight(self: *const Ui, kind: FontKind, size: f32) u32 {
        return @intFromFloat(@ceil(self.logicalFace(kind, size).lineHeight()));
    }

    /// The baseline that centres a line of text vertically in `r`, a whole logical pixel.
    pub fn baseline(self: *const Ui, kind: FontKind, size: f32, r: Rect) i32 {
        const f = self.logicalFace(kind, size);
        const lh = f.ascent() + f.descent();
        return r.y + @as(i32, @intFromFloat(@round((@as(f32, @floatFromInt(r.h)) - lh) / 2 + f.ascent())));
    }

    // ---- focus ------------------------------------------------------------------------

    pub fn setFocus(self: *Ui, w: ?Widget) void {
        if (self.focus) |old| {
            if (w) |n| if (old.eql(n)) return;
            old.node().focused = false;
            old.node().invalidate();
        }
        self.focus = w;
        if (w) |n| {
            n.node().focused = true;
            n.node().invalidate();
        }
    }

    /// The subtree input is confined to: the top overlay, or the whole tree.
    pub fn scope(self: *const Ui) Widget {
        return if (self.n_overlays > 0) self.overlays[self.n_overlays - 1] else self.root;
    }

    /// Move focus to the next (or previous) focusable widget in tree order, wrapping.
    pub fn focusNext(self: *Ui, backwards: bool) void {
        var list: [256]Widget = undefined;
        const n = collectFocusable(self.scope(), &list, 0);
        if (n == 0) return;
        var at: ?usize = null;
        if (self.focus) |f| for (list[0..n], 0..) |w, i| {
            if (w.eql(f)) at = i;
        };
        const next = if (at) |i|
            (if (backwards) (i + n - 1) % n else (i + 1) % n)
        else if (backwards) n - 1 else 0;
        self.setFocus(list[next]);
    }

    // ---- overlays ---------------------------------------------------------------------

    /// Show `w` above everything (its bounds already set); input goes to it alone.
    pub fn pushOverlay(self: *Ui, w: Widget) void {
        if (self.n_overlays == max_overlays or self.isOpen(w)) return;
        self.attach(w);
        w.layout(self, w.node().bounds);
        self.overlays[self.n_overlays] = w;
        self.saved_focus[self.n_overlays] = self.focus;
        self.n_overlays += 1;
        // Whoever holds the pointer is not told when it is let go.
        if (self.capture) |c| {
            self.capture = null;
            _ = c.event(self, .leave);
        }
        self.damage(w.node().ink());
        self.setFocus(null);
        self.focusNext(false);
    }

    pub fn popOverlay(self: *Ui, w: Widget) void {
        var i: usize = 0;
        while (i < self.n_overlays and !self.overlays[i].eql(w)) i += 1;
        if (i == self.n_overlays) return;
        const restore = self.saved_focus[i];
        while (i + 1 < self.n_overlays) : (i += 1) {
            self.overlays[i] = self.overlays[i + 1];
            self.saved_focus[i] = self.saved_focus[i + 1];
        }
        self.n_overlays -= 1;
        self.damage(w.node().ink());
        if (self.capture) |c| if (contains(w, c)) {
            self.capture = null;
        };
        if (self.hover) |h| if (contains(w, h)) {
            self.hover = null;
        };
        if (self.focus) |f| if (contains(w, f)) self.setFocus(restore);
    }

    pub fn top(self: *const Ui) ?Widget {
        return if (self.n_overlays > 0) self.overlays[self.n_overlays - 1] else null;
    }

    pub fn isOpen(self: *const Ui, w: Widget) bool {
        for (self.overlays[0..self.n_overlays]) |o| if (o.eql(w)) return true;
        return false;
    }

    // ---- input ------------------------------------------------------------------------

    /// The widgets under (`x`, `y`) inside the input scope, outermost first.
    pub fn hitPath(self: *const Ui, x: f32, y: f32, path: *[max_depth]Widget) usize {
        if (!(x >= 0 and y >= 0)) return 0;
        const px: i32 = @intFromFloat(@min(@floor(x), 1 << 30));
        const py: i32 = @intFromFloat(@min(@floor(y), 1 << 30));
        var w = self.scope();
        if (!w.node().bounds.contains(px, py)) return 0;
        var n: usize = 0;
        descend: while (n < max_depth) {
            path[n] = w;
            n += 1;
            // Later children are drawn later, so they are on top.
            const kids = w.children();
            var k = kids.len;
            while (k > 0) {
                k -= 1;
                if (kids[k].node().bounds.contains(px, py)) {
                    w = kids[k];
                    continue :descend;
                }
            }
            break;
        }
        return n;
    }

    fn setHover(self: *Ui, w: ?Widget) void {
        if (self.hover) |h| {
            if (w) |n| if (h.eql(n)) return;
            h.node().hovered = false;
            if (h.focusable()) h.node().invalidate();
        }
        self.hover = w;
        if (w) |n| {
            n.node().hovered = true;
            if (n.focusable()) n.node().invalidate();
        }
    }

    pub fn dispatch(self: *Ui, ev: Event) void {
        var path: [max_depth]Widget = undefined;
        switch (ev) {
            .key => |k| {
                if (self.focus) |f| if (f.event(self, ev)) return;
                if (k.sym == sym.tab or k.sym == sym.iso_left_tab) {
                    self.focusNext(k.mods.shift or k.sym == sym.iso_left_tab);
                }
            },
            .motion => |m| {
                if (self.capture) |c| {
                    _ = c.event(self, ev);
                    return;
                }
                const n = self.hitPath(m.x, m.y, &path);
                self.setHover(if (n > 0) path[n - 1] else null);
                if (n > 0) _ = path[n - 1].event(self, ev);
            },
            .button => |b| {
                if (!b.pressed) {
                    const target = self.capture orelse blk: {
                        const n = self.hitPath(b.x, b.y, &path);
                        break :blk if (n > 0) path[n - 1] else null;
                    };
                    self.capture = null;
                    if (target) |t| _ = t.event(self, ev);
                    return;
                }
                const n = self.hitPath(b.x, b.y, &path);
                if (n == 0) {
                    // Outside the top overlay: it decides (a menu closes, a dialog ignores it).
                    if (self.n_overlays > 0) _ = self.scope().event(self, ev);
                    return;
                }
                var k = n;
                while (k > 0) {
                    k -= 1;
                    if (path[k].focusable()) {
                        self.setFocus(path[k]);
                        break;
                    }
                }
                self.capture = path[n - 1];
                _ = path[n - 1].event(self, ev);
            },
            .scroll => |sc| {
                var n = self.hitPath(sc.x, sc.y, &path);
                while (n > 0) {
                    n -= 1;
                    if (path[n].event(self, ev)) return;
                }
            },
            .leave => self.setHover(null),
        }
    }

    // ---- painting ---------------------------------------------------------------------

    /// Repaint the damaged region into `s` (device pixels, `width * scale` by
    /// `height * scale`) and return it: what to present.
    pub fn paint(self: *Ui, s: Surface) zr.Region {
        var dev = self.dirty.scaled(self.scale);
        dev.clip(s.bounds());
        for (dev.slice()) |r| self.paintRect(s, r);
        self.dirty.clear();
        return dev;
    }

    /// Repaint everything, ignoring damage.
    pub fn paintAll(self: *Ui, s: Surface) void {
        self.paintRect(s, s.bounds());
    }

    fn paintRect(self: *Ui, s: Surface, r: Rect) void {
        var p = Painter{ .canvas = zr.Canvas.init(s).clipped(r), .ui = self };
        p.canvas.fillSrc(r, self.background orelse self.theme.ground);
        paintTree(self.root, &p);
        for (self.overlays[0..self.n_overlays]) |o| paintTree(o, &p);
    }
};

/// A widget, then its children clipped to it.
fn paintTree(w: Widget, p: *Painter) void {
    if (!p.visible(w.node().ink())) return;
    w.paint(p);
    var inner = p.clipped(w.node().bounds);
    for (w.children()) |c| paintTree(c, &inner);
}

fn collectFocusable(w: Widget, out: []Widget, n0: usize) usize {
    var n = n0;
    if (w.focusable() and n < out.len) {
        out[n] = w;
        n += 1;
    }
    for (w.children()) |c| n = collectFocusable(c, out, n);
    return n;
}

/// `inner` is `outer` or inside it.
fn contains(outer: Widget, inner: Widget) bool {
    if (outer.eql(inner)) return true;
    for (outer.children()) |c| if (contains(c, inner)) return true;
    return false;
}

// ---- tests ------------------------------------------------------------------------------

const testing = std.testing;

/// A test widget: optionally focusable, records what reaches it, shows hover and focus.
const Probe = struct {
    node: w_mod.Node = .{},
    can_focus: bool = true,
    takes_scroll: bool = false,
    events: u32 = 0,
    last: ?Event = null,
    scrolled: f32 = 0,

    fn widget(self: *Probe) Widget {
        return w_mod.make(Probe, self);
    }
    pub fn focusable(self: *Probe) bool {
        return self.can_focus;
    }
    pub fn measure(_: *Probe, _: *Ui) w_mod.Size {
        return .{ .w = 40, .h = 20 };
    }
    pub fn event(self: *Probe, _: *Ui, e: Event) bool {
        self.events += 1;
        self.last = e;
        if (e == .scroll) {
            if (!self.takes_scroll) return false;
            self.scrolled += e.scroll.dy;
            self.node.invalidate();
            return true;
        }
        return e == .key and e.key.sym == 'x';
    }
    pub fn paint(self: *Probe, p: *Painter) void {
        const c: zr.Pixel = if (self.node.focused) zr.color.rgb(0x93b4f5) else if (self.node.hovered) zr.color.rgb(0x606060) else zr.color.rgb(0x303030);
        p.fill(self.node.bounds, c);
    }
};

/// A test container: children stacked vertically, 20 px each (the last takes the rest), 4 px apart.
const Stack = struct {
    node: w_mod.Node = .{},
    kids: []const Widget,

    fn widget(self: *Stack) Widget {
        return w_mod.make(Stack, self);
    }
    pub fn children(self: *Stack) []const Widget {
        return self.kids;
    }
    pub fn layout(self: *Stack, ui: *Ui, r: Rect) void {
        self.node.bounds = r;
        var y = r.y;
        for (self.kids, 0..) |k, i| {
            // The last child takes the rest of the height.
            const h: i32 = if (i + 1 == self.kids.len) @intCast(r.bottom() - y) else 20;
            k.layout(ui, Rect.init(r.x, y, r.w, h));
            y += 24;
        }
    }
};

const Fixture = struct {
    ui: Ui,
    a: Probe = .{},
    b: Probe = .{ .can_focus = false },
    c: Probe = .{},
    inner: Stack = undefined,
    root: Stack = undefined,
    kids_inner: [2]Widget = undefined,
    kids_root: [2]Widget = undefined,

    /// root: [a, inner: [b, c]]
    fn init(f: *Fixture) !void {
        f.* = .{ .ui = undefined };
        f.kids_inner = .{ f.b.widget(), f.c.widget() };
        f.inner = .{ .kids = &f.kids_inner };
        f.kids_root = .{ f.a.widget(), f.inner.widget() };
        f.root = .{ .kids = &f.kids_root };
        try f.ui.init(testing.allocator, try Theme.zinc(testing.allocator), f.root.widget());
        f.ui.resize(100, 100);
    }

    fn deinit(f: *Fixture) void {
        f.ui.deinit();
    }

    fn surface(f: *Fixture) !Surface {
        return Surface.init(testing.allocator, f.ui.width * f.ui.scale, f.ui.height * f.ui.scale);
    }
};

const tab = Event.keyPress(sym.tab);

test "Tab walks the focusable widgets in tree order and wraps; Shift+Tab goes back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ui.dispatch(tab);
    try testing.expect(f.a.node.focused);
    f.ui.dispatch(tab);
    try testing.expect(f.c.node.focused and !f.a.node.focused); // b is not focusable
    f.ui.dispatch(tab);
    try testing.expect(f.a.node.focused);
    f.ui.dispatch(.{ .key = .{ .sym = sym.tab, .mods = .{ .shift = true } } });
    try testing.expect(f.c.node.focused);
    f.ui.dispatch(Event.keyPress(sym.iso_left_tab));
    try testing.expect(f.a.node.focused);
}

test "Shift+Tab goes backwards through three focusable widgets" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.b.can_focus = true; // tree order a, b, c
    f.ui.setFocus(f.a.widget());
    f.ui.dispatch(.{ .key = .{ .sym = sym.tab, .mods = .{ .shift = true } } });
    try testing.expect(f.c.node.focused);
    f.ui.dispatch(Event.keyPress(sym.iso_left_tab));
    try testing.expect(f.b.node.focused);
    f.ui.dispatch(tab);
    try testing.expect(f.c.node.focused);
}

test "keys go to the focused widget first" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ui.setFocus(f.c.widget());
    f.ui.dispatch(Event.typed("x"));
    try testing.expectEqual(@as(u32, 1), f.c.events);
    try testing.expectEqual(@as(u32, 0), f.a.events);
}

test "a press focuses and captures; motion and release go to the captor until released" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ui.dispatch(.{ .button = .{ .x = 5, .y = 50, .pressed = true } }); // c: y 48..68
    try testing.expect(f.c.node.focused);
    f.ui.dispatch(.{ .motion = .{ .x = 5, .y = 5 } }); // over a, but c holds the pointer
    try testing.expectEqual(@as(u32, 0), f.a.events);
    try testing.expectEqual(@as(u32, 2), f.c.events);
    f.ui.dispatch(.{ .button = .{ .x = 5, .y = 5, .pressed = false } });
    try testing.expectEqual(@as(u32, 3), f.c.events);
    f.ui.dispatch(.{ .motion = .{ .x = 5, .y = 5 } }); // released: a gets it now
    try testing.expectEqual(@as(u32, 1), f.a.events);
}

test "scroll bubbles from the widget under the pointer to the first that takes it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.c.takes_scroll = true;
    f.ui.dispatch(.{ .scroll = .{ .x = 5, .y = 50, .dy = 2 } });
    try testing.expectEqual(@as(f32, 2), f.c.scrolled);
    f.ui.dispatch(.{ .scroll = .{ .x = 5, .y = 5, .dy = 2 } }); // over a, which does not take it
    try testing.expectEqual(@as(f32, 2), f.c.scrolled);
}

test "damage: an idle frame repaints nothing; a focus change repaints the two widgets" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try f.surface();
    defer s.deinit(testing.allocator);
    const first = f.ui.paint(s);
    try testing.expect(first.contains(99, 99));
    try testing.expect(f.ui.paint(s).isEmpty());
    f.ui.dispatch(tab);
    f.ui.dispatch(tab);
    const r = f.ui.paint(s);
    try testing.expect(r.contains(0, 0) and r.contains(99, 19)); // a, unfocused
    try testing.expect(r.contains(0, 48) and r.contains(99, 99)); // c, focused
    try testing.expect(!r.contains(0, 30) and !r.contains(0, 21)); // b, and the gap above it
}

test "hover damages interactive widgets only" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try f.surface();
    defer s.deinit(testing.allocator);
    _ = f.ui.paint(s);
    f.ui.dispatch(.{ .motion = .{ .x = 5, .y = 30 } }); // b, not focusable
    try testing.expect(f.ui.paint(s).isEmpty());
    f.ui.dispatch(.{ .motion = .{ .x = 5, .y = 5 } }); // a
    try testing.expect(f.a.node.hovered);
    const r = f.ui.paint(s);
    try testing.expect(r.contains(5, 5) and !r.contains(5, 50));
    f.ui.dispatch(.leave);
    try testing.expect(!f.a.node.hovered);
}

test "a modal overlay takes all input and focus; closing it restores focus" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ui.setFocus(f.a.widget());
    var modal: Probe = .{};
    modal.node.bounds = Rect.init(20, 20, 60, 30);
    f.ui.pushOverlay(modal.widget());
    try testing.expect(modal.node.focused and !f.a.node.focused);
    f.ui.dispatch(tab);
    try testing.expect(modal.node.focused); // the only focusable widget in scope
    f.ui.dispatch(.{ .button = .{ .x = 5, .y = 5, .pressed = true } }); // outside: offered to the overlay
    try testing.expectEqual(@as(u32, 0), f.a.events);
    try testing.expect(modal.events >= 1);
    f.ui.dispatch(.{ .button = .{ .x = 5, .y = 5, .pressed = false } });
    f.ui.popOverlay(modal.widget());
    try testing.expect(f.a.node.focused and !modal.node.focused);
}

test "another theme: all of the window is drawn with it, at the same scale" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.ui.scale = 2;
    f.ui.theme.scale = 2;
    f.ui.resize(100, 100);
    var s = try f.surface();
    defer s.deinit(testing.allocator);
    _ = f.ui.paint(s);
    const light = try Theme.of(testing.allocator, @import("theme.zig").named("light").?);
    f.ui.setTheme(light);
    try testing.expect(f.ui.paint(s).bounds().eql(s.bounds()));
    try testing.expectEqual(light.ground, s.get(0, 42));
    try testing.expectEqual(@as(u16, 2), f.ui.theme.scale);
}

test "incremental repaint equals a full repaint" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var s = try f.surface();
    defer s.deinit(testing.allocator);
    var full = try f.surface();
    defer full.deinit(testing.allocator);
    _ = f.ui.paint(s);
    for ([_]Event{ tab, .{ .motion = .{ .x = 5, .y = 5 } }, tab, .leave, tab }) |e| {
        f.ui.dispatch(e);
        _ = f.ui.paint(s);
        f.ui.paintAll(full);
        try testing.expect(s.eql(full));
    }
}
