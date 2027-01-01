//! Drawing for widgets, in logical pixels. The painter scales to device pixels and clips to the
//! region being repainted. Whole logical pixels land on whole device pixels at any scale, and a
//! text baseline is always a whole device pixel, so rules and text stay crisp at scale 2.

const std = @import("std");
const zr = @import("zraster");
const zfont = @import("zfont");
const Rect = zr.Rect;
const Pixel = zr.Pixel;
const Ui = @import("ui.zig").Ui;
const icons = @import("icons.zig");

pub const FontKind = enum(u1) { ui, mono };

/// Of one text; the rest of it is not drawn.
pub const max_glyphs = 256;

pub const Painter = struct {
    canvas: zr.Canvas,
    ui: *Ui,

    pub fn dev(p: Painter, r: Rect) Rect {
        return r.scaled(p.ui.scale);
    }

    fn devF(p: Painter, r: Rect) zr.RectF {
        return zr.RectF.fromRect(p.dev(r));
    }

    /// The same painter, clipped further to `r` (logical).
    pub fn clipped(p: Painter, r: Rect) Painter {
        return .{ .canvas = p.canvas.clipped(p.dev(r)), .ui = p.ui };
    }

    /// Whether any of `r` (logical) is inside the clip.
    pub fn visible(p: Painter, r: Rect) bool {
        return !p.dev(r).intersect(p.canvas.clip).isEmpty();
    }

    pub fn fill(p: Painter, r: Rect, c: Pixel) void {
        p.canvas.fill(p.dev(r), c);
    }

    pub fn rounded(p: Painter, r: Rect, radius: f32, c: Pixel) void {
        p.canvas.roundedRect(p.devF(r), radius * @as(f32, @floatFromInt(p.ui.scale)), c);
    }

    pub fn border(p: Painter, r: Rect, radius: f32, width: f32, c: Pixel) void {
        const s: f32 = @floatFromInt(p.ui.scale);
        p.canvas.border(p.devF(r), radius * s, width * s, c);
    }

    /// A soft shadow under `r`, `dy` logical pixels down. Skipped if its mask cannot be made.
    pub fn shadow(p: Painter, r: Rect, radius: u16, sigma: u16, dy: i32, c: Pixel) void {
        const s = p.ui.scale;
        p.canvas.shadow(&p.ui.shadows, p.ui.allocator, p.dev(r), radius * s, sigma * s, 0, dy * s, c) catch {};
    }

    /// An icon on its tile, in the square of `size` at (`x`, `y`).
    pub fn icon(p: Painter, which: icons.Icon, x: i32, y: i32, size: i32) void {
        const r = p.devF(Rect.init(x, y, size, size));
        icons.tile(p.canvas, which, r.x, r.y, r.w, &p.ui.theme);
    }

    /// An icon in lines of one colour.
    pub fn smallIcon(p: Painter, which: icons.Icon, x: i32, y: i32, size: i32, ink: Pixel) void {
        const r = p.devF(Rect.init(x, y, size, size));
        icons.small(p.canvas, which, r.x, r.y, r.w, ink, &p.ui.theme);
    }

    /// `text` with its pen starting at logical `x` and its baseline at logical `baseline`.
    pub fn text(p: Painter, x: f32, baseline: i32, s: []const u8, kind: FontKind, size: f32, c: Pixel) void {
        const ui = p.ui;
        const face = ui.face(kind, size);
        var out: [max_glyphs]zfont.text.Positioned = undefined;
        const sc: f32 = @floatFromInt(ui.scale);
        const l = zfont.text.layout(face, s, x * sc, &out);
        const by = baseline * @as(i32, ui.scale);
        const ps = ui.glyphs.atlas.page_size;
        for (out[0..l.n]) |g| {
            const e = ui.glyphs.glyph(@intFromEnum(kind), face, g.glyph, g.subpx) catch continue;
            if (e.w == 0) continue;
            const data = ui.glyphs.atlas.pageData(e.page);
            const m = zr.Mask{ .data = data[@as(usize, e.y) * ps + e.x ..], .width = e.w, .height = e.h, .stride = ps };
            p.canvas.mask(g.x + e.left, by + e.top, m, c);
        }
    }
};
