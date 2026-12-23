//! What zcomp draws itself: the ground, and each window's border and title bar. Window
//! decorations are the compositor's, so a client cannot draw a false one around another's
//! window, and move and resize work the same for every client.

const std = @import("std");
const zr = @import("zraster");
const zfont = @import("zfont");
const bundled = @import("zfont_bundled");
const Rect = zr.Rect;

pub const Theme = @import("zui").Theme;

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

    pub fn init(allocator: std.mem.Allocator, theme: Theme) !Chrome {
        const s: i32 = theme.scale;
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

    pub fn ground(c: *const Chrome, s: zr.Surface, clip: Rect) void {
        zr.Canvas.init(s).clipped(clip).fillSrc(s.bounds(), c.theme.ground);
    }

    pub fn frame(c: *Chrome, s: zr.Surface, clip: Rect, r: Rect, title: []const u8, focused: bool) void {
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
        c.text(cv.clipped(bar), bar, title, if (focused) t.ink else t.ink2);
    }

    fn text(c: *Chrome, cv: zr.Canvas, bar: Rect, title: []const u8, ink: zr.Pixel) void {
        const pad = c.metrics.pad;
        const face = zfont.Face{ .font = &c.font, .px = c.theme.font_size * @as(f32, @floatFromInt(c.theme.scale)) };
        const area = cv.clipped(Rect.fromEdges(@as(i64, bar.x) + pad, bar.y, bar.right() - pad, bar.bottom()));
        if (area.clip.isEmpty()) return;
        // The baseline is a whole logical pixel at every scale.
        const s: f32 = @floatFromInt(c.theme.scale);
        const asc = face.ascent();
        const off = @round(((@as(f32, @floatFromInt(bar.h)) - asc - face.descent()) / 2 + asc) / s) * s;
        const base = bar.y + @as(i32, @intFromFloat(off));
        var out: [256]zfont.text.Positioned = undefined;
        const l = zfont.text.layout(face, title, 0, &out);
        const ps = c.glyphs.atlas.page_size;
        for (out[0..l.n]) |g| {
            const e = c.glyphs.glyph(0, face, g.glyph, g.subpx) catch continue;
            if (e.w == 0) continue;
            const data = c.glyphs.atlas.pageData(e.page);
            area.mask(bar.x + pad + g.x + e.left, base + e.top, .{ .data = data[@as(usize, e.y) * ps + e.x ..], .width = e.w, .height = e.h, .stride = ps }, ink);
        }
    }
};
