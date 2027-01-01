//! What zcomp draws itself: the ground, and each window's border and title bar. Window
//! decorations are the compositor's, so a client cannot draw a false one around another's
//! window, and move and resize work the same for every client.

const std = @import("std");
const zr = @import("zraster");
const zfont = @import("zfont");
const bundled = @import("zfont_bundled");
const Rect = zr.Rect;

const zui = @import("zui");
pub const Theme = zui.Theme;
const background = @import("background.zig");

/// How a window's title bar is drawn.
pub const Look = struct {
    focused: bool = false,
    note: enum { none, unresponsive, holding } = .none,
    button: Button = .plain,
    minimise: Button = .plain,
    maximise: Button = .plain,
    /// It is maximised: the button gives it its size back.
    full: bool = false,
    /// It is in a part of the screen: its corners are the part's.
    square: bool = false,
    /// Before the title.
    icon: ?zui.Icon = null,

    pub const Button = enum { plain, hover, pressed, danger };
};

/// The buttons beside the close button.
pub const Tool = enum { minimise, maximise };

pub const Metrics = struct {
    /// Device pixels.
    title: i32,
    /// Around the content: as wide as the widest line that is drawn there.
    border: i32,
    /// Of the corners, outside.
    radius: i32,
    /// How far outside the border a resize drag may start.
    grip: i32,
    /// How near a corner a drag moves both edges.
    corner: i32,
    pad: i32,

    fn of(theme: Theme, bare: bool) Metrics {
        const s: i32 = if (bare) 0 else theme.scale;
        const f = theme.frame;
        return .{ .title = f.height * s, .border = @max(f.width, f.width_front) * s, .radius = f.radius * s, .grip = 4 * s, .corner = 12 * s, .pad = 10 * s };
    }
};

pub const Chrome = struct {
    allocator: std.mem.Allocator,
    theme: Theme,
    bare: bool,
    metrics: Metrics,
    font: zfont.Font,
    glyphs: zfont.GlyphCache,
    /// The background, drawn once for each size of the output. Null: it has one colour, or there was no memory.
    back: ?zr.Surface = null,

    /// `bare`: no title bars and no borders (kiosk).
    pub fn init(allocator: std.mem.Allocator, theme: Theme, bare: bool) !Chrome {
        return .{
            .allocator = allocator,
            .theme = theme,
            .bare = bare,
            .metrics = .of(theme, bare),
            .font = try zfont.Font.init(bundled.inter_regular),
            .glyphs = try zfont.GlyphCache.init(allocator, 512, 2),
        };
    }

    pub fn deinit(c: *Chrome) void {
        if (c.back) |*b| b.deinit(c.allocator);
        c.glyphs.deinit();
    }

    /// For an output of this size: again after another size or another theme.
    pub fn prepare(c: *Chrome, w: u32, h: u32) void {
        if (c.back) |*b| b.deinit(c.allocator);
        c.back = null;
        const light = c.behind();
        if (light.n < 2) return;
        const s = zr.Surface.init(c.allocator, w, h) catch return;
        background.draw(s, light);
        c.back = s;
    }

    fn behind(c: *const Chrome) Theme.Background {
        return if (c.bare) c.theme.login else c.theme.background;
    }

    pub fn setTheme(c: *Chrome, theme: Theme) void {
        c.theme = theme;
        c.metrics = .of(theme, c.bare);
    }

    /// Everything drawn for a window whose content is `r`.
    pub fn outer(c: *const Chrome, r: Rect) Rect {
        const m = c.metrics;
        return Rect.fromEdges(@as(i64, r.x) - m.border, @as(i64, r.y) - m.title - m.border, r.right() + m.border, r.bottom() + m.border);
    }

    pub fn titleBar(c: *const Chrome, r: Rect) Rect {
        return Rect.init(r.x, r.y -| c.metrics.title, r.w, c.metrics.title);
    }

    /// The radius of the lower corners of a window's content, which the line around it leaves of its own.
    pub fn contentRadius(c: *const Chrome, r: Rect, square: bool) i32 {
        return if (square) 0 else @max(0, c.radiusOf(r) - c.metrics.border);
    }

    /// A small window has smaller corners.
    fn radiusOf(c: *const Chrome, r: Rect) i32 {
        return @min(c.metrics.radius, @min(c.metrics.title, @divTrunc(@min(r.w, r.h), 2)));
    }

    /// The close button: the square at the title bar's right end.
    pub fn closeButton(c: *const Chrome, r: Rect) Rect {
        const bar = c.titleBar(r);
        return Rect.init(@intCast(@max(bar.x, bar.right() - bar.h)), bar.y, @min(bar.h, bar.w), bar.h);
    }

    /// To the left of the close button; empty in a title bar with no room for a title beside them.
    pub fn toolButton(c: *const Chrome, r: Rect, tool: Tool) Rect {
        const x = c.closeButton(r);
        if (c.titleBar(r).w < 5 * x.w) return Rect.init(x.x, x.y, 0, x.h);
        return x.translate(-x.w * @as(i32, if (tool == .maximise) 1 else 2), 0);
    }

    pub fn ground(c: *const Chrome, s: zr.Surface, clip: Rect) void {
        const b = c.behind();
        if (c.back) |from| if (from.width >= s.width and from.height >= s.height) {
            return zr.ops.blit(.simd, s, 0, 0, from, from.bounds(), clip, .src);
        };
        zr.Canvas.init(s).clipped(clip).fillSrc(s.bounds(), b.colors[b.n / 2]);
    }

    /// Everything around the content `r`, which is drawn after it: the ground of its round corners is here.
    pub fn frame(c: *Chrome, s: zr.Surface, clip: Rect, r: Rect, title: []const u8, look: Look) void {
        if (c.metrics.title == 0) return;
        const focused = look.focused;
        const cv = zr.Canvas.init(s).clipped(clip);
        const t = c.theme;
        const f = t.frame;
        const box = c.edges(r, look);
        const line = if (focused) f.edge_front else f.edge;
        const ground_ = if (focused) f.title_front else f.title;
        const o = box.outer;
        const in = box.inner;
        const k = box.radius;
        // Corners by coverage, and all that is straight by plain fills.
        const ends = [4]Rect{
            Rect.init(o.x, o.y, k, k),                                              Rect.init(@intCast(o.right() - k), o.y, k, k),
            Rect.init(o.x, @intCast(o.bottom() - k), k, k), Rect.init(@intCast(o.right() - k), @intCast(o.bottom() - k), k, k),
        };
        if (k > 0) for (ends, 0..) |e, i| {
            const q = cv.clipped(e);
            if (q.clip.isEmpty()) continue;
            q.roundedRect(.fromRect(o), @floatFromInt(k), line);
            if (i < 2) q.roundedRect(.fromRect(in), @floatFromInt(box.inner_radius), ground_);
        };
        cv.fill(Rect.fromEdges(o.x + k, o.y, o.right() - k, in.y), line);
        cv.fill(Rect.fromEdges(o.x + k, in.bottom(), o.right() - k, o.bottom()), line);
        cv.fill(Rect.fromEdges(o.x, o.y + k, in.x, o.bottom() - k), line);
        cv.fill(Rect.fromEdges(in.right(), o.y + k, o.right(), o.bottom() - k), line);
        const bar = c.titleBar(r);
        cv.fill(Rect.fromEdges(@max(in.x, o.x + k), in.y, @min(in.right(), o.right() - k), @max(in.y, o.y + k)), ground_);
        cv.fill(Rect.fromEdges(in.x, @max(in.y, o.y + k), in.right(), bar.bottom()), ground_);

        const x = c.closeButton(r);
        var words = Rect.fromEdges(bar.x, bar.y, c.toolButton(r, .minimise).x, bar.bottom());
        const ink = if (focused) f.ink_front else f.ink;
        if (look.icon) |icon| {
            const size = icon_size * @as(i32, t.scale);
            if (words.w > 2 * size + c.metrics.pad) {
                const at = Rect.init(words.x + c.metrics.pad, words.y + @divTrunc(words.h - size, 2), size, size);
                if (!at.intersect(clip).isEmpty()) zui.icons.small(cv.clipped(words), icon, @floatFromInt(at.x), @floatFromInt(at.y), @floatFromInt(size), ink, &t);
                words = Rect.fromEdges(@as(i64, words.x) + size + @divTrunc(c.metrics.pad * 9, 10), words.y, words.right(), words.bottom());
            }
        }
        switch (look.note) {
            .none => _ = c.text(cv, words, 0, title, ink, f.size),
            .unresponsive => _ = c.text(cv, words, c.text(cv, words, 0, title, ink, f.size), "  not responding", t.danger, f.size),
            .holding => _ = c.text(cv, words, 0, "Keep holding to end this program", t.danger, f.size),
        }
        switch (look.button) {
            .plain => {},
            // It is in the corner.
            .hover => c.corner(cv, x, box, f.hover),
            .pressed => c.corner(cv, x, box, f.pressed),
            .danger => c.corner(cv, x, box, t.danger),
        }
        c.cross(cv, x, look);
        c.sign(cv, c.toolButton(r, .minimise), .minimise, look);
        c.sign(cv, c.toolButton(r, .maximise), .maximise, look);
    }

    const icon_size = 18;

    const Box = struct { outer: Rect, inner: Rect, radius: i32, inner_radius: i32 };

    /// Where the line around `r` is: the thinner one lies against the content, and what is outside of it is
    /// the background's. In a part of the screen there is no background to see, and no round corner.
    fn edges(c: *const Chrome, r: Rect, look: Look) Box {
        const o = c.outer(r);
        const m = c.metrics;
        if (look.square) return .{ .outer = o, .inner = o.inset(m.border), .radius = 0, .inner_radius = 0 };
        const f = c.theme.frame;
        const wide = @as(i32, if (look.focused) f.width_front else f.width) * c.theme.scale;
        const spare = m.border - wide;
        const k = @max(0, c.radiusOf(r) - spare);
        return .{ .outer = o.inset(spare), .inner = o.inset(m.border), .radius = k, .inner_radius = @max(0, k - wide) };
    }

    fn corner(_: *const Chrome, cv: zr.Canvas, x: Rect, box: Box, ink: zr.Pixel) void {
        if (box.inner_radius == 0) return cv.fill(x, ink);
        cv.clipped(x).roundedRect(.fromRect(box.inner), @floatFromInt(box.inner_radius), ink);
    }

    /// A line for minimising, a square for maximising, and two for the size it had.
    fn sign(c: *const Chrome, cv: zr.Canvas, r: Rect, tool: Tool, look: Look) void {
        if (r.w == 0) return;
        const t = c.theme;
        const state = if (tool == .minimise) look.minimise else look.maximise;
        switch (state) {
            .plain, .danger => {},
            .hover => cv.fill(r, t.frame.hover),
            .pressed => cv.fill(r, t.frame.pressed),
        }
        const ink = if (look.focused or state != .plain) t.frame.ink_front else t.frame.ink;
        const s: i32 = t.scale;
        const box = Rect.init(r.x + @divTrunc(r.w - 9 * s, 2), r.y + @divTrunc(r.h - 9 * s, 2), 9 * s, 9 * s);
        switch (tool) {
            .minimise => cv.fill(Rect.init(box.x, box.y + 4 * s, box.w, s), ink),
            .maximise => if (look.full) {
                outline(cv, Rect.init(box.x, box.y + 2 * s, 7 * s, 7 * s), s, ink);
                cv.fill(Rect.init(box.x + 2 * s, box.y, 7 * s, s), ink);
                cv.fill(Rect.init(box.x + box.w - s, box.y, s, 7 * s), ink);
            } else outline(cv, box, s, ink),
        }
    }

    fn outline(cv: zr.Canvas, r: Rect, s: i32, ink: zr.Pixel) void {
        cv.fill(Rect.init(r.x, r.y, r.w, s), ink);
        cv.fill(Rect.init(r.x, r.y + r.h - s, r.w, s), ink);
        cv.fill(Rect.init(r.x, r.y + s, s, r.h - 2 * s), ink);
        cv.fill(Rect.init(r.x + r.w - s, r.y + s, s, r.h - 2 * s), ink);
    }

    /// Where a window that is dragged will be when it is let go.
    pub fn preview(c: *const Chrome, s: zr.Surface, clip: Rect, r: Rect) void {
        const cv = zr.Canvas.init(s).clipped(clip);
        cv.fill(r, zr.color.scale(c.theme.accent, 48));
        outline(cv, r, 2 * @as(i32, c.theme.scale), c.theme.accent);
    }

    const line_h = 30;
    const edge = 8;

    /// The list of windows for Alt+Tab, in the middle of `area`.
    pub fn switchBox(c: *const Chrome, area: Rect, n: usize) Rect {
        const s: i32 = c.theme.scale;
        const w = @min(420 * s, area.w);
        const h = @min((@as(i32, @intCast(n)) * line_h + 2 * edge) * s, area.h);
        return Rect.init(area.x + @divTrunc(area.w - w, 2), area.y + @divTrunc(area.h - h, 2), w, h);
    }

    pub fn switcher(c: *Chrome, s: zr.Surface, clip: Rect, box: Rect, titles: []const []const u8, at: usize) void {
        const t = c.theme;
        const k: i32 = t.scale;
        const cv = zr.Canvas.init(s).clipped(clip).clipped(box);
        const radius: f32 = @floatFromInt(t.frame.radius * t.scale);
        cv.roundedRect(.fromRect(box), radius, t.card2);
        cv.border(.fromRect(box), radius, @floatFromInt(k), zr.color.over(t.edge, t.card2));
        for (titles, 0..) |title, i| {
            const r = Rect.init(box.x + edge * k, box.y + (edge + line_h * @as(i32, @intCast(i))) * k, box.w - 2 * edge * k, line_h * k);
            if (i == at) {
                const inner = @max(0, radius - 2 * @as(f32, @floatFromInt(k)));
                cv.roundedRect(.fromRect(r), inner, t.tint(64));
                cv.border(.fromRect(r), inner, @floatFromInt(k), t.accent);
            }
            _ = c.text(cv, r, 0, title, if (i == at) t.ink else t.ink2, t.font_size);
        }
    }

    /// The close button's cross, by coverage: how far each pixel's centre is
    /// from two diagonal strokes.
    fn cross(c: *const Chrome, cv: zr.Canvas, r: Rect, look: Look) void {
        const t = c.theme;
        if (r.intersect(cv.clip).isEmpty()) return;
        const ink = switch (look.button) {
            .plain => if (look.focused) t.frame.ink_front else t.frame.ink,
            .hover, .pressed => t.frame.ink_front,
            .danger => t.ground,
        };
        const s: f32 = @floatFromInt(t.scale);
        const cx = @as(f32, @floatFromInt(r.x)) + @as(f32, @floatFromInt(r.w)) / 2;
        const cy = @as(f32, @floatFromInt(r.y)) + @as(f32, @floatFromInt(r.h)) / 2;
        const arm = 4.5 * s;
        const half = 0.65 * s;
        const box = Rect.init(@intFromFloat(cx - arm - 2 * s), @intFromFloat(cy - arm - 2 * s), @intFromFloat(2 * arm + 4 * s), @intFromFloat(2 * arm + 4 * s)).intersect(cv.clip).intersect(cv.surface.bounds());
        if (box.isEmpty()) return;
        var y = box.y;
        while (y < box.bottom()) : (y += 1) {
            const row = cv.surface.row(@intCast(y));
            var x = box.x;
            while (x < box.right()) : (x += 1) {
                const dx = @abs(@as(f32, @floatFromInt(x)) + 0.5 - cx);
                const dy = @abs(@as(f32, @floatFromInt(y)) + 0.5 - cy);
                // Symmetric, so one stroke from the centre to (arm, arm) stands for all four.
                const along = std.math.clamp((dx + dy) / 2, 0, arm);
                const d = @sqrt((dx - along) * (dx - along) + (dy - along) * (dy - along));
                const cov = std.math.clamp(half - d + 0.5, 0, 1);
                if (cov <= 0) continue;
                const px = &row[@intCast(x)];
                px.* = zr.color.over(zr.color.scale(ink, @intFromFloat(@round(cov * 255))), px.*);
            }
        }
    }

    /// `words` inside `bar` after its padding, from pen `x0`; the pen after the last.
    fn text(c: *Chrome, cv: zr.Canvas, bar: Rect, x0: f32, words: []const u8, ink: zr.Pixel, size: f32) f32 {
        const pad = c.metrics.pad;
        // Nothing of it is in the clip, and nobody asks where it ends.
        if (x0 == 0 and cv.clip.intersect(bar).isEmpty()) return 0;
        const face = zfont.Face{ .font = &c.font, .px = size * @as(f32, @floatFromInt(c.theme.scale)) };
        // The baseline is a whole logical pixel at every scale.
        const s: f32 = @floatFromInt(c.theme.scale);
        const asc = face.ascent();
        const off = @round(((@as(f32, @floatFromInt(bar.h)) - asc - face.descent()) / 2 + asc) / s) * s;
        const base = bar.y + @as(i32, @intFromFloat(off));
        var out: [256]zfont.text.Positioned = undefined;
        const l = zfont.text.layout(face, words, x0, &out);
        const area = cv.clipped(Rect.fromEdges(@as(i64, bar.x) + pad, bar.y, bar.right() - pad, bar.bottom()));
        if (area.clip.isEmpty()) return l.end;
        const ps = c.glyphs.atlas.page_size;
        for (out[0..l.n]) |g| {
            const e = c.glyphs.glyph(0, face, g.glyph, g.subpx) catch continue;
            if (e.w == 0) continue;
            const data = c.glyphs.atlas.pageData(e.page);
            area.mask(bar.x + pad + g.x + e.left, base + e.top, .{ .data = data[@as(usize, e.y) * ps + e.x ..], .width = e.w, .height = e.h, .stride = ps }, ink);
        }
        return l.end;
    }
};
