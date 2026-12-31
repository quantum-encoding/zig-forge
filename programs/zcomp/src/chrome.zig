//! What zcomp draws itself: the ground, and each window's border and title bar. Window
//! decorations are the compositor's, so a client cannot draw a false one around another's
//! window, and move and resize work the same for every client.

const std = @import("std");
const zr = @import("zraster");
const zfont = @import("zfont");
const bundled = @import("zfont_bundled");
const Rect = zr.Rect;

pub const Theme = @import("zui").Theme;

/// How a window's title bar is drawn.
pub const Look = struct {
    focused: bool = false,
    note: enum { none, unresponsive, holding } = .none,
    button: Button = .plain,
    minimise: Button = .plain,
    maximise: Button = .plain,
    /// It is maximised: the button gives it its size back.
    full: bool = false,

    pub const Button = enum { plain, hover, pressed, danger };
};

/// The buttons beside the close button.
pub const Tool = enum { minimise, maximise };

pub const Metrics = struct {
    /// Device pixels.
    title: i32,
    border: i32,
    /// How far outside the border a resize drag may start.
    grip: i32,
    /// How near a corner a drag moves both edges.
    corner: i32,
    pad: i32,
};

pub const Chrome = struct {
    allocator: std.mem.Allocator,
    theme: Theme,
    metrics: Metrics,
    font: zfont.Font,
    glyphs: zfont.GlyphCache,

    /// `bare`: no title bars and no borders (kiosk).
    pub fn init(allocator: std.mem.Allocator, theme: Theme, bare: bool) !Chrome {
        const s: i32 = if (bare) 0 else theme.scale;
        return .{
            .allocator = allocator,
            .theme = theme,
            .metrics = .{ .title = 28 * s, .border = s, .grip = 4 * s, .corner = 12 * s, .pad = 10 * s },
            .font = try zfont.Font.init(bundled.inter_regular),
            .glyphs = try zfont.GlyphCache.init(allocator, 512, 2),
        };
    }

    pub fn deinit(c: *Chrome) void {
        c.glyphs.deinit();
    }

    /// Everything drawn for a window whose content is `r`.
    pub fn outer(c: *const Chrome, r: Rect) Rect {
        const m = c.metrics;
        return Rect.fromEdges(@as(i64, r.x) - m.border, @as(i64, r.y) - m.title - m.border, r.right() + m.border, r.bottom() + m.border);
    }

    pub fn titleBar(c: *const Chrome, r: Rect) Rect {
        return Rect.init(r.x, r.y -| c.metrics.title, r.w, c.metrics.title);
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
        zr.Canvas.init(s).clipped(clip).fillSrc(s.bounds(), c.theme.ground);
    }

    pub fn frame(c: *Chrome, s: zr.Surface, clip: Rect, r: Rect, title: []const u8, look: Look) void {
        if (c.metrics.title == 0) return;
        const focused = look.focused;
        const cv = zr.Canvas.init(s).clipped(clip);
        const o = c.outer(r);
        const b = c.metrics.border;
        const t = c.theme;
        const line = if (focused) t.accent else zr.color.over(t.rule, t.card2);
        cv.fill(Rect.init(o.x, o.y, o.w, b), line);
        cv.fill(Rect.fromEdges(o.x, o.bottom() - b, o.right(), o.bottom()), line);
        cv.fill(Rect.init(o.x, o.y, b, o.h), line);
        cv.fill(Rect.fromEdges(o.right() - b, o.y, o.right(), o.bottom()), line);
        const bar = c.titleBar(r);
        cv.fill(bar, if (focused) t.card2 else t.card);
        const x = c.closeButton(r);
        const words = Rect.fromEdges(bar.x, bar.y, c.toolButton(r, .minimise).x, bar.bottom());
        const ink = if (focused) t.ink else t.ink2;
        switch (look.note) {
            .none => _ = c.text(cv, words, 0, title, ink),
            .unresponsive => _ = c.text(cv, words, c.text(cv, words, 0, title, ink), "  not responding", t.danger),
            .holding => _ = c.text(cv, words, 0, "Keep holding to end this program", t.danger),
        }
        c.cross(cv, x, look);
        c.sign(cv, c.toolButton(r, .minimise), .minimise, look);
        c.sign(cv, c.toolButton(r, .maximise), .maximise, look);
    }

    /// A line for minimising, a square for maximising, and two for the size it had.
    fn sign(c: *const Chrome, cv: zr.Canvas, r: Rect, tool: Tool, look: Look) void {
        if (r.w == 0) return;
        const t = c.theme;
        const state = if (tool == .minimise) look.minimise else look.maximise;
        switch (state) {
            .plain, .danger => {},
            .hover => cv.fill(r, zr.color.rgba(0xffffff, 26)),
            .pressed => cv.fill(r, zr.color.rgba(0xffffff, 52)),
        }
        const ink = if (look.focused or state != .plain) t.ink else t.ink2;
        const s: i32 = t.scale;
        const box = Rect.init(r.x + @divTrunc(r.w - 9 * s, 2), r.y + @divTrunc(r.h - 9 * s, 2), 9 * s, 9 * s);
        switch (tool) {
            .minimise => cv.fill(Rect.init(box.x, box.y + 4 * s, box.w, s), ink),
            .maximise => if (look.full) {
                square(cv, Rect.init(box.x, box.y + 2 * s, 7 * s, 7 * s), s, ink);
                cv.fill(Rect.init(box.x + 2 * s, box.y, 7 * s, s), ink);
                cv.fill(Rect.init(box.x + box.w - s, box.y, s, 7 * s), ink);
            } else square(cv, box, s, ink),
        }
    }

    fn square(cv: zr.Canvas, r: Rect, s: i32, ink: zr.Pixel) void {
        cv.fill(Rect.init(r.x, r.y, r.w, s), ink);
        cv.fill(Rect.init(r.x, r.y + r.h - s, r.w, s), ink);
        cv.fill(Rect.init(r.x, r.y + s, s, r.h - 2 * s), ink);
        cv.fill(Rect.init(r.x + r.w - s, r.y + s, s, r.h - 2 * s), ink);
    }

    /// Where a window that is dragged will be when it is let go.
    pub fn preview(c: *const Chrome, s: zr.Surface, clip: Rect, r: Rect) void {
        const cv = zr.Canvas.init(s).clipped(clip);
        cv.fill(r, zr.color.scale(c.theme.accent, 48));
        square(cv, r, 2 * @as(i32, c.theme.scale), c.theme.accent);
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
        cv.fill(box, t.card2);
        square(cv, box, k, zr.color.over(t.rule, t.card2));
        for (titles, 0..) |title, i| {
            const r = Rect.init(box.x + edge * k, box.y + (edge + line_h * @as(i32, @intCast(i))) * k, box.w - 2 * edge * k, line_h * k);
            if (i == at) {
                cv.fill(r, zr.color.scale(t.accent, 64));
                square(cv, r, k, t.accent);
            }
            _ = c.text(cv, r, 0, title, if (i == at) t.ink else t.ink2);
        }
    }

    /// The close button's ground and its cross, by coverage: how far each pixel's centre is
    /// from two diagonal strokes.
    fn cross(c: *const Chrome, cv: zr.Canvas, r: Rect, look: Look) void {
        const t = c.theme;
        if (r.intersect(cv.clip).isEmpty()) return;
        switch (look.button) {
            .plain => {},
            .hover => cv.fill(r, zr.color.rgba(0xffffff, 26)),
            .pressed => cv.fill(r, zr.color.rgba(0xffffff, 52)),
            .danger => cv.fill(r, t.danger),
        }
        const ink = switch (look.button) {
            .plain => if (look.focused) t.ink else t.ink2,
            .hover, .pressed => t.ink,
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
    fn text(c: *Chrome, cv: zr.Canvas, bar: Rect, x0: f32, words: []const u8, ink: zr.Pixel) f32 {
        const pad = c.metrics.pad;
        const face = zfont.Face{ .font = &c.font, .px = c.theme.font_size * @as(f32, @floatFromInt(c.theme.scale)) };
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
