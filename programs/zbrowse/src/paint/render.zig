//! Drawing a display list into pixels: positions scaled and snapped to whole device pixels,
//! text at quarter-pixel steps, pictures scaled, and colours turned dark for pages that have
//! no dark style of their own.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const list = @import("list.zig");
const text = @import("../text.zig");
const values = @import("../css/values.zig");
const props = @import("../css/props.zig");
const dom = @import("../html/dom.zig");
const image = @import("../image/image.zig");
const Color = values.Color;
const Rect = zr.Rect;

/// Where the renderer finds decoded pictures.
pub const Pictures = struct {
    ctx: *anyopaque,
    by_node: *const fn (ctx: *anyopaque, node: dom.NodeId) ?*const image.Image,
    by_url: *const fn (ctx: *anyopaque, url: []const u8) ?*const image.Image,
};

pub const View = struct {
    /// Device pixels per CSS pixel, zoom included.
    scale: f32 = 1,
    /// Top left of the view on the page, in CSS pixels.
    x: f32 = 0,
    y: f32 = 0,
    /// Where on the surface the page is drawn.
    area: Rect,
    /// Turn light pages dark.
    invert: bool = false,
    /// The window's own background, under a page without one.
    paper: Color = Color.white,
};

/// A stretch of a text item to paint behind: a search hit or the selection.
pub const Mark = struct {
    item: u32,
    start: u32,
    end: u32,
    color: Color,
};

pub const ScrollOffsets = std.AutoHashMapUnmanaged(dom.NodeId, [2]f32);

/// Shrunken copies of pictures, kept between frames.
pub const ScaledCache = struct {
    const Key = struct { src: usize, w: u32, h: u32 };
    map: std.AutoArrayHashMapUnmanaged(Key, zr.Surface) = .empty,
    pixels: u64 = 0,
    const max_pixels = 32_000_000;

    pub fn deinit(c: *ScaledCache, gpa: Allocator) void {
        c.clear(gpa);
        c.map.deinit(gpa);
    }

    pub fn clear(c: *ScaledCache, gpa: Allocator) void {
        for (c.map.values()) |*s| s.deinit(gpa);
        c.map.clearRetainingCapacity();
        c.pixels = 0;
    }

    fn get(c: *ScaledCache, gpa: Allocator, src: *const image.Image, w: u32, h: u32) ?zr.Surface {
        const key: Key = .{ .src = @intFromPtr(src), .w = w, .h = h };
        if (c.map.get(key)) |s| return s;
        const n = @as(u64, w) * h;
        if (c.pixels + n > max_pixels) c.clear(gpa);
        var s = image.shrink(gpa, src.surface, w, h) catch return null;
        c.map.put(gpa, key, s) catch {
            s.deinit(gpa);
            return null;
        };
        c.pixels += n;
        return s;
    }
};

pub const Renderer = struct {
    gpa: Allocator,
    fonts: *text.Fonts,
    pictures: ?Pictures = null,
    scaled: ScaledCache = .{},
    shadows: zr.shape.ShadowCache = .{},

    pub fn deinit(r: *Renderer) void {
        r.scaled.deinit(r.gpa);
        r.shadows.deinit(r.gpa);
    }

    pub fn draw(r: *Renderer, target: zr.Surface, l: *const list.List, v: View, offsets: *const ScrollOffsets, marks: []const Mark) void {
        var p: Painter = .{ .r = r, .canvas = zr.Canvas.init(target).clipped(v.area), .l = l, .v = v, .offsets = offsets };
        p.canvas.fillSrc(v.area, pixel(v.paper, 1));
        if (l.canvas.a != 0) p.canvas.fill(v.area, p.colorOf(l.canvas, .back, 1));
        if (l.canvas_image) |g| {
            const all: list.Rect = .{ .w = @max(l.width, @as(f32, @floatFromInt(v.area.w)) / v.scale), .h = @max(l.height, @as(f32, @floatFromInt(v.area.h)) / v.scale) };
            p.background(g, all, 1);
        }
        var next_mark: usize = 0;
        for (l.items, 0..) |*item, i| {
            while (next_mark < marks.len and marks[next_mark].item < i) next_mark += 1;
            const first = next_mark;
            while (next_mark < marks.len and marks[next_mark].item == i) next_mark += 1;
            p.item(item, marks[first..next_mark]);
        }
    }
};

const Role = enum { back, text, line };

fn pixel(c: Color, alpha: f32) zr.Pixel {
    const a: u8 = @intFromFloat(std.math.clamp(@as(f32, @floatFromInt(c.a)) * alpha + 0.5, 0, 255));
    return zr.color.premultiply(c.r, c.g, c.b, a);
}

/// Swap light for dark, keeping the hue: lightness in HSL is mirrored, into a range that
/// stops short of pure black and pure white.
pub fn darken(c: Color, role: Role) Color {
    const r = @as(f32, @floatFromInt(c.r)) / 255;
    const g = @as(f32, @floatFromInt(c.g)) / 255;
    const b = @as(f32, @floatFromInt(c.b)) / 255;
    const hi = @max(r, @max(g, b));
    const lo = @min(r, @min(g, b));
    const l = (hi + lo) / 2;
    // Mirror by perceived brightness, so that yellow counts as light and blue as dark.
    const seen = 0.35 * l + 0.65 * (0.299 * r + 0.587 * g + 0.114 * b);
    const want: f32 = switch (role) {
        .back => 0.11 + (1 - seen) * 0.8,
        .line => 0.2 + (1 - seen) * 0.7,
        .text => @max(0.62, 0.16 + (1 - seen) * 0.78),
    };
    const s = if (hi == lo) 0 else (hi - lo) / (1 - @abs(2 * l - 1) + 1e-6);
    const sat = @min(1, s) * @as(f32, if (role == .back) 0.75 else 0.9);
    const chroma = (1 - @abs(2 * want - 1)) * sat;
    const m = want - chroma / 2;
    const d = @max(hi - lo, 1e-6);
    // The same hue at the new lightness: each channel keeps its place between low and high.
    return .{ .r = unit(m + chroma * (r - lo) / d), .g = unit(m + chroma * (g - lo) / d), .b = unit(m + chroma * (b - lo) / d), .a = c.a };
}

fn unit(v: f32) u8 {
    return @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
}

const Painter = struct {
    r: *Renderer,
    canvas: zr.Canvas,
    l: *const list.List,
    v: View,
    offsets: *const ScrollOffsets,
    /// The clip the last item used, resolved.
    clip_id: u32 = std.math.maxInt(u32),
    clip: Rect = .{},
    /// Page position of the screen's corner for items under that clip.
    ox: f32 = 0,
    oy: f32 = 0,
    shadow_work: u64 = 0,

    fn colorOf(p: *const Painter, c: Color, role: Role, alpha: f32) zr.Pixel {
        return pixel(if (p.v.invert) darken(c, role) else c, alpha);
    }

    fn useClip(p: *Painter, id: u32) void {
        if (p.clip_id == id) return;
        p.clip_id = id;
        const origin = clipOrigin(p.l, id, p.v, p.offsets);
        p.ox = origin[0];
        p.oy = origin[1];
        var r = p.v.area;
        var at = id;
        // Each clip rectangle sits in the content of the clip around it.
        while (at != 0) : (at = p.l.clips[at].parent) {
            const c = &p.l.clips[at];
            const o = clipOrigin(p.l, c.parent, p.v, p.offsets);
            const outer = if (c.fixed) p.v.area else p.deviceAt(c.rect, o[0], o[1]);
            r = r.intersect(outer);
        }
        p.clip = r;
    }

    fn deviceAt(p: *const Painter, r: list.Rect, ox: f32, oy: f32) Rect {
        const ax: f32 = @floatFromInt(p.v.area.x);
        const ay: f32 = @floatFromInt(p.v.area.y);
        const s = p.v.scale;
        return Rect.fromEdges(snap((r.x - ox) * s + ax), snap((r.y - oy) * s + ay), snap((r.x + r.w - ox) * s + ax), snap((r.y + r.h - oy) * s + ay));
    }

    fn snap(v: f32) i64 {
        return @intFromFloat(@floor(std.math.clamp(v, -1e8, 1e8) + 0.5));
    }

    fn device(p: *const Painter, r: list.Rect) Rect {
        return p.deviceAt(r, p.ox, p.oy);
    }

    fn item(p: *Painter, i: *const list.Item, marks: []const Mark) void {
        p.useClip(i.clip);
        const d = p.device(i.rect);
        // Glyphs may reach a little past their line.
        const slack: i32 = switch (i.kind) {
            .text => d.h,
            .shadow => |q| @intFromFloat(@min(q.blur, 400) * 2 * p.v.scale + 2),
            else => 1,
        };
        const near = Rect.fromEdges(@as(i64, d.x) - slack, @as(i64, d.y) - slack, d.right() + slack, d.bottom() + slack);
        if (near.intersect(p.clip).isEmpty()) return;
        const saved = p.canvas;
        defer p.canvas = saved;
        p.canvas = p.canvas.clipped(p.clip);
        switch (i.kind) {
            .shadow => |q| if (p.affords(d, q.blur)) {
                const c = pixel(q.color, i.alpha);
                const h = p.device(q.hole orelse return p.shadow(d, q.radius, q.blur, c));
                // Four strips around the box.
                const all = p.canvas;
                const far = 1 << 24;
                for ([4]Rect{
                    Rect.fromEdges(-far, -far, far, h.y),
                    Rect.fromEdges(-far, h.bottom(), far, far),
                    Rect.fromEdges(-far, h.y, h.x, h.bottom()),
                    Rect.fromEdges(h.right(), h.y, far, h.bottom()),
                }) |strip| {
                    p.canvas = all.clipped(strip);
                    p.shadow(d, q.radius, q.blur, c);
                }
            },
            .fill => |f| p.fill(d, f.radius, p.colorOf(f.color, .back, i.alpha)),
            .border => |b| p.border(d, b, i.alpha),
            .background => |g| p.background(g, i.rect, i.alpha),
            .text => |*t| p.glyphs(i.rect, t, i.alpha, marks),
            .image => |m| p.rounded(i.rect, m.node, m.fit, m.radius, i.alpha),
            .checkbox => |c| p.checkbox(d, c.round, c.checked),
            .hit => {},
        }
    }

    /// Blurring costs the shadow's area times its reach. A page of large soft shadows gets only
    /// the first of them, so that no page can hold up a frame for long.
    fn affords(p: *Painter, d: Rect, blur: f32) bool {
        const k = shrinkFor(p.sigmaOf(blur));
        const reach: u64 = @divFloor(p.sigmaOf(blur), k) + 1;
        const w: u64 = @intCast(@divFloor(std.math.clamp(d.w, 0, 6000), k));
        const h: u64 = @intCast(@divFloor(std.math.clamp(d.h, 0, 6000), k));
        const area = (w + 6 * reach) * (h + 6 * reach);
        // The second part is laying it on the page at full size.
        p.shadow_work += area * reach * 12 + area * k * k * 4;
        return p.shadow_work < 600_000_000;
    }

    /// CSS blurs by a Gaussian whose deviation is half the blur length.
    fn sigmaOf(p: *const Painter, blur: f32) u16 {
        return @intFromFloat(std.math.clamp(blur * p.v.scale / 2 + 0.5, 0, 200));
    }

    /// Wide blurs are worked out this many times smaller; nothing that soft shows it.
    fn shrinkFor(sigma: u16) u16 {
        return @max(1, sigma / 6);
    }

    fn shadow(p: *Painter, d: Rect, radius: f32, blur: f32, c: zr.Pixel) void {
        const sigma = p.sigmaOf(blur);
        const r = std.math.clamp(radius * p.v.scale, 0, 2000);
        if (d.w <= 0 or d.h <= 0) return;
        // The blurred mask is as large as the box, so an enormous box goes without.
        if (sigma == 0 or d.w > 6000 or d.h > 6000) {
            if (sigma == 0) p.canvas.roundedRect(zr.RectF.fromRect(d), r, c);
            return;
        }
        const k = shrinkFor(sigma);
        if (k == 1) return p.canvas.shadow(&p.r.shadows, p.r.gpa, d, @intFromFloat(r), sigma, 0, 0, c) catch {};
        const key: zr.shape.ShadowKey = .{
            .w = @intCast(@max(1, @divFloor(d.w + k / 2, k))),
            .h = @intCast(@max(1, @divFloor(d.h + k / 2, k))),
            .radius = @intFromFloat(r / @as(f32, @floatFromInt(k))),
            .sigma = @divFloor(sigma + k / 2, k),
        };
        const m = p.r.shadows.get(p.r.gpa, key) catch return;
        const pad: f32 = @floatFromInt(key.pad());
        const vis = p.canvas.clip.intersect(p.canvas.surface.bounds());
        const sx = @as(f32, @floatFromInt(key.w)) / @as(f32, @floatFromInt(d.w));
        const sy = @as(f32, @floatFromInt(key.h)) / @as(f32, @floatFromInt(d.h));
        const out_x: i32 = @intFromFloat(@ceil(pad / sx));
        const out_y: i32 = @intFromFloat(@ceil(pad / sy));
        const all = Rect.fromEdges(@as(i64, d.x) - out_x, @as(i64, d.y) - out_y, d.right() + out_x, d.bottom() + out_y).intersect(vis);
        if (all.isEmpty()) return;
        for (0..@intCast(all.h)) |j| {
            const y: i32 = all.y + @as(i32, @intCast(j));
            const fy = std.math.clamp((@as(f32, @floatFromInt(y - d.y)) + 0.5) * sy + pad - 0.5, 0, @as(f32, @floatFromInt(m.height - 1)));
            const y0: u32 = @intFromFloat(fy);
            const ty = fy - @as(f32, @floatFromInt(y0));
            const upper = m.row(y0);
            const lower = m.row(@min(y0 + 1, m.height - 1));
            const to = p.canvas.surface.row(@intCast(y));
            for (0..@intCast(all.w)) |i| {
                const x: i32 = all.x + @as(i32, @intCast(i));
                const fx = std.math.clamp((@as(f32, @floatFromInt(x - d.x)) + 0.5) * sx + pad - 0.5, 0, @as(f32, @floatFromInt(m.width - 1)));
                const x0: u32 = @intFromFloat(fx);
                const tx = fx - @as(f32, @floatFromInt(x0));
                const x1 = @min(x0 + 1, m.width - 1);
                const a = @as(f32, @floatFromInt(upper[x0])) * (1 - tx) + @as(f32, @floatFromInt(upper[x1])) * tx;
                const b = @as(f32, @floatFromInt(lower[x0])) * (1 - tx) + @as(f32, @floatFromInt(lower[x1])) * tx;
                const cover: u8 = @intFromFloat(a + (b - a) * ty + 0.5);
                if (cover == 0) continue;
                const at: usize = @intCast(x);
                to[at] = zr.color.over(zr.color.scale(c, cover), to[at]);
            }
        }
    }

    fn fill(p: *Painter, d: Rect, radius: [4]f32, c: zr.Pixel) void {
        const r = @max(@max(radius[0], radius[1]), @max(radius[2], radius[3])) * p.v.scale;
        if (r < 0.5) return p.canvas.fill(d, c);
        p.canvas.roundedRect(zr.RectF.fromRect(d), r, c);
        // Corners that stay square are filled back in where rounding cut them.
        if (radius[0] == radius[1] and radius[1] == radius[2] and radius[2] == radius[3]) return;
        if (zr.color.alpha(c) != 255) return;
        const n: i32 = @intFromFloat(@ceil(@min(r, @as(f32, @floatFromInt(@min(d.w, d.h))) / 2)));
        const right = d.x + d.w - n;
        const low = d.y + d.h - n;
        for ([4][2]i32{ .{ d.x, d.y }, .{ right, d.y }, .{ right, low }, .{ d.x, low } }, radius) |at, q| {
            if (q == 0) p.canvas.fill(Rect.init(at[0], at[1], n, n), c);
        }
    }

    fn border(p: *Painter, d: Rect, b: *const list.Border, alpha: f32) void {
        var w: [4]i32 = undefined;
        // A border never vanishes, however far the page is zoomed out.
        for (&w, b.widths) |*o, x| o.* = if (x <= 0) 0 else @max(1, @as(i32, @intFromFloat(@floor(@min(x, 10000) * p.v.scale + 0.01))));
        const same = w[0] == w[1] and w[1] == w[2] and w[2] == w[3] and
            b.colors[0].eql(b.colors[1]) and b.colors[1].eql(b.colors[2]) and b.colors[2].eql(b.colors[3]);
        const solid = b.styles[0] == .solid and b.styles[1] == .solid and b.styles[2] == .solid and b.styles[3] == .solid;
        const r = b.radius[0] * p.v.scale;
        if (same and solid and r >= 0.5) {
            p.canvas.border(zr.RectF.fromRect(d), r, @floatFromInt(w[0]), p.colorOf(b.colors[0], .line, alpha));
            return;
        }
        // Top and bottom run the full width; the sides fit between them.
        const mid_y = d.y + w[0];
        const mid_h = @max(0, d.h - w[0] - w[2]);
        const parts = [4]Rect{
            Rect.init(d.x, d.y, d.w, @min(w[0], d.h)),
            Rect.init(d.x + d.w - w[1], mid_y, w[1], mid_h),
            Rect.init(d.x, d.y + d.h - w[2], d.w, @min(w[2], d.h)),
            Rect.init(d.x, mid_y, w[3], mid_h),
        };
        for (parts, 0..) |q, i| if (w[i] > 0) p.edge(q, i, b.styles[i], b.colors[i], alpha);
    }

    fn edge(p: *Painter, q: Rect, side: usize, style: props.Kw, c: Color, alpha: f32) void {
        const across = side == 0 or side == 2;
        const thick = if (across) q.h else q.w;
        const px = p.colorOf(c, .line, alpha);
        switch (style) {
            .none, .hidden => {},
            .double => if (thick >= 3) {
                const t = @divTrunc(thick + 1, 3);
                if (across) {
                    p.canvas.fill(Rect.init(q.x, q.y, q.w, t), px);
                    p.canvas.fill(Rect.init(q.x, q.y + q.h - t, q.w, t), px);
                } else {
                    p.canvas.fill(Rect.init(q.x, q.y, t, q.h), px);
                    p.canvas.fill(Rect.init(q.x + q.w - t, q.y, t, q.h), px);
                }
            } else p.canvas.fill(q, px),
            .dashed, .dotted => {
                const on = if (style == .dotted) thick else thick * 3;
                const len = if (across) q.w else q.h;
                const vis = q.intersect(p.clip);
                const start = if (across) vis.x - q.x else vis.y - q.y;
                const stop = start + if (across) vis.w else vis.h;
                var at = @divTrunc(@max(0, start), on * 2) * on * 2;
                while (at < @min(len, stop)) : (at += on * 2) {
                    const n = @min(on, len - at);
                    p.canvas.fill(if (across) Rect.init(q.x + at, q.y, n, q.h) else Rect.init(q.x, q.y + at, q.w, n), px);
                }
            },
            .inset, .outset, .groove, .ridge => {
                const top_left = side == 0 or side == 3;
                const dark = (style == .inset or style == .groove) == top_left;
                const f: f32 = if (dark) 0.55 else 1;
                const shade: Color = .{ .r = mul(c.r, f), .g = mul(c.g, f), .b = mul(c.b, f), .a = c.a };
                p.canvas.fill(q, p.colorOf(shade, .line, alpha));
            },
            else => p.canvas.fill(q, px),
        }
    }

    fn mul(v: u8, f: f32) u8 {
        return @intFromFloat(@as(f32, @floatFromInt(v)) * f);
    }

    fn checkbox(p: *Painter, d: Rect, round: bool, checked: bool) void {
        const r: f32 = if (round) @as(f32, @floatFromInt(d.w)) / 2 else 2 * p.v.scale;
        p.canvas.roundedRect(zr.RectF.fromRect(d), r, p.colorOf(Color.white, .back, 1));
        p.canvas.border(zr.RectF.fromRect(d), r, @max(1, p.v.scale), p.colorOf(Color.hex(0x767676), .line, 1));
        if (checked) p.canvas.roundedRect(zr.RectF.fromRect(d.inset(@divTrunc(d.w, 4))), r / 2, p.colorOf(Color.hex(0x1a5fb4), .line, 1));
    }

    // ---- text ----------------------------------------------------------------------------------

    fn glyphs(p: *Painter, r: list.Rect, t: *const list.Text, alpha: f32, marks: []const Mark) void {
        const s = p.v.scale;
        const px = t.size * s;
        if (px < 1) return;
        const ax: f32 = @floatFromInt(p.v.area.x);
        const ay: f32 = @floatFromInt(p.v.area.y);
        const x0 = (r.x - p.ox) * s + ax;
        const base = snap((t.baseline - p.oy) * s + ay);
        const d = p.device(r);

        for (marks) |m| {
            const a = p.offsetIn(t, m.start);
            const b = p.offsetIn(t, m.end);
            const left = snap(x0 + a);
            p.canvas.fill(Rect.fromEdges(left, d.y, @max(left + 1, snap(x0 + b)), d.bottom()), pixel(m.color, 1));
        }

        const color = p.colorOf(t.color, .text, alpha);
        var it = text.Iterator.init(p.r.fonts, t.font, px, t.s, t.spacing * s);
        var extra: f32 = 0;
        while (it.next()) |g| {
            const x = x0 + g.x + extra;
            if (g.cp == ' ' or g.cp == 0xA0) {
                extra += t.space_extra * s;
                continue;
            }
            if (x > @as(f32, @floatFromInt(p.clip.right())) + px) break;
            if (x < @as(f32, @floatFromInt(p.clip.x)) - 3 * px) continue;
            const q: i64 = @intFromFloat(@floor(x * 4 + 0.5));
            p.glyph(g.g, px, @intCast(@divFloor(q, 4)), base, @intCast(@mod(q, 4)), color);
        }

        if (t.decoration != 0) {
            const m = p.r.fonts.metrics(t.font, px);
            const thick: i32 = @max(1, @as(i32, @intFromFloat(px / 16 + 0.5)));
            const c = p.colorOf(t.decoration_color, .text, alpha);
            const w = snap(x0 + it.x + extra) - d.x;
            const line = struct {
                fn f(q: *Painter, x: i32, y: i64, len: i64, h: i32, col: zr.Pixel) void {
                    q.canvas.fill(Rect.fromEdges(x, y, x + len, y + h), col);
                }
            }.f;
            if (t.decoration & props.decoration.underline != 0) line(p, d.x, base + @max(1, snap(px * 0.1)), w, thick, c);
            if (t.decoration & props.decoration.line_through != 0) line(p, d.x, base - snap(px * 0.28), w, thick, c);
            if (t.decoration & props.decoration.overline != 0) line(p, d.x, base - snap(m.ascent * 0.92), w, thick, c);
        }
    }

    /// Distance in device pixels from the start of `t` to byte `at`.
    fn offsetIn(p: *const Painter, t: *const list.Text, at: u32) f32 {
        return textOffset(p.r.fonts, t, at) * p.v.scale;
    }

    fn glyph(p: *Painter, g: text.Glyph, px: f32, x: i32, y: i64, sub: u2, color: zr.Pixel) void {
        const e = p.r.fonts.bitmap(g, px, sub) catch return;
        if (e.w == 0) return;
        const stride = p.r.fonts.pageStride();
        const data = p.r.fonts.page(e.page);
        const at = @as(usize, e.y) * stride + e.x;
        const mask: zr.Mask = .{ .data = data[at..], .width = e.w, .height = e.h, .stride = stride };
        p.canvas.mask(x + e.left, @intCast(y + e.top), mask, color);
    }

    // ---- pictures ------------------------------------------------------------------------------

    /// A picture with its corners cut round: drawn aside, cut, then laid on the page.
    fn rounded(p: *Painter, r: list.Rect, node: dom.NodeId, fit: props.Kw, radius: [4]f32, alpha: f32) void {
        const d = p.device(r);
        const most = @max(@max(radius[0], radius[1]), @max(radius[2], radius[3])) * p.v.scale;
        if (most < 0.5 or d.w <= 0 or d.h <= 0 or d.w > 8000 or d.h > 8000) return p.picture(r, node, fit, alpha);
        var side = zr.Surface.init(p.r.gpa, @intCast(d.w), @intCast(d.h)) catch return p.picture(r, node, fit, alpha);
        defer side.deinit(p.r.gpa);
        const page = .{ p.canvas, p.v.area, p.ox, p.oy };
        p.canvas = zr.Canvas.init(side);
        p.v.area = side.bounds();
        p.ox = r.x;
        p.oy = r.y;
        p.picture(r, node, fit, alpha);
        p.canvas, p.v.area, p.ox, p.oy = page;
        for (radius, 0..) |css_r, k| {
            const q = @min(css_r * p.v.scale, @as(f32, @floatFromInt(@min(d.w, d.h))) / 2);
            const n: usize = @intFromFloat(@ceil(q));
            for (0..n) |y| for (0..n) |x| {
                // Distance from the centre of the corner's circle.
                const fx = q - @as(f32, @floatFromInt(x)) - 0.5;
                const fy = q - @as(f32, @floatFromInt(y)) - 0.5;
                const cover = std.math.clamp(q - @sqrt(fx * fx + fy * fy) + 0.5, 0, 1);
                if (cover >= 1) continue;
                const px: u32 = @intCast(if (k == 0 or k == 3) x else side.width - 1 - x);
                const py: u32 = @intCast(if (k < 2) y else side.height - 1 - y);
                side.set(px, py, zr.color.scale(side.get(px, py), @intFromFloat(cover * 255)));
            };
        }
        p.canvas.blit(d.x, d.y, side, side.bounds());
    }

    fn picture(p: *Painter, r: list.Rect, node: dom.NodeId, fit: props.Kw, alpha: f32) void {
        const pics = p.r.pictures orelse return;
        const img = pics.by_node(pics.ctx, node) orelse return;
        const iw: f32 = @floatFromInt(img.width());
        const ih: f32 = @floatFromInt(img.height());
        var at = r;
        const k: f32 = switch (fit) {
            .contain => @min(r.w / iw, r.h / ih),
            .cover => @max(r.w / iw, r.h / ih),
            .none => 1,
            .scale_down => @min(1, @min(r.w / iw, r.h / ih)),
            else => 0,
        };
        if (k > 0) at = .{ .x = r.x + (r.w - iw * k) / 2, .y = r.y + (r.h - ih * k) / 2, .w = iw * k, .h = ih * k };
        const saved = p.canvas;
        defer p.canvas = saved;
        p.canvas = p.canvas.clipped(p.device(r));
        p.drawImage(img, p.device(at), alpha);
    }

    fn drawImage(p: *Painter, img: *const image.Image, d: Rect, alpha: f32) void {
        if (d.isEmpty() or d.intersect(p.canvas.clip).isEmpty()) return;
        var src = img.surface;
        const w: u32 = @intCast(d.w);
        const h: u32 = @intCast(d.h);
        if (w <= src.width and h <= src.height and (w < src.width or h < src.height)) {
            if (p.r.scaled.get(p.r.gpa, img, w, h)) |s| src = s;
        }
        if (alpha < 0.999) return p.faded(src, d, alpha);
        if (src.width == w and src.height == h) return p.canvas.blit(d.x, d.y, src, src.bounds());
        p.canvas.image(d, src, src.bounds(), .bilinear);
    }

    /// Composite at reduced opacity, sampling the nearest pixel.
    fn faded(p: *Painter, src: zr.Surface, d: Rect, alpha: f32) void {
        const r = d.intersect(p.canvas.clip).intersect(p.canvas.surface.bounds());
        if (r.isEmpty()) return;
        const a: u8 = @intFromFloat(std.math.clamp(alpha, 0, 1) * 255);
        for (0..@intCast(r.h)) |j| {
            const y: u32 = @intCast(r.y + @as(i32, @intCast(j)));
            const sy: u32 = @intCast(@divTrunc(@as(i64, @as(i32, @intCast(y)) - d.y) * src.height, d.h));
            const from = src.row(@min(sy, src.height - 1));
            const to = p.canvas.surface.row(y);
            for (0..@intCast(r.w)) |i| {
                const x: usize = @intCast(r.x + @as(i32, @intCast(i)));
                const sx: usize = @intCast(@divTrunc(@as(i64, @as(i32, @intCast(x)) - d.x) * src.width, d.w));
                to[x] = zr.color.over(zr.color.scale(from[@min(sx, src.width - 1)], a), to[x]);
            }
        }
    }

    fn background(p: *Painter, g: *const list.Background, r: list.Rect, alpha: f32) void {
        const saved = p.canvas;
        defer p.canvas = saved;
        const d = p.device(r);
        p.canvas = p.canvas.clipped(d);
        switch (g.image) {
            .none => {},
            .gradient => |x| p.gradient(x, d, g.current, alpha),
            .url => |u| {
                const pics = p.r.pictures orelse return;
                const img = pics.by_url(pics.ctx, u) orelse return;
                const iw: f32 = @floatFromInt(img.width());
                const ih: f32 = @floatFromInt(img.height());
                var w = iw;
                var h = ih;
                const k: ?f32 = switch (g.fit) {
                    .cover => @max(r.w / iw, r.h / ih),
                    .contain => @min(r.w / iw, r.h / ih),
                    else => null,
                };
                if (k) |v| {
                    w = iw * v;
                    h = ih * v;
                } else if (g.size.get(r.w)) |v| {
                    w = v;
                    h = ih * v / iw;
                }
                if (w < 0.5 or h < 0.5) return;
                const x0 = r.x + g.pos[0].px + g.pos[0].pct * (r.w - w);
                const y0 = r.y + g.pos[1].px + g.pos[1].pct * (r.h - h);
                const across = g.repeat == .repeat or g.repeat == .repeat_x;
                const down = g.repeat == .repeat or g.repeat == .repeat_y;
                // Only the tiles that show, and no more than a screenful of tiny ones.
                const vis = p.canvas.clip.intersect(p.canvas.surface.bounds());
                if (vis.isEmpty()) return;
                const s = p.v.scale;
                const vx = p.ox + (@as(f32, @floatFromInt(vis.x - p.v.area.x))) / s;
                const vy = p.oy + (@as(f32, @floatFromInt(vis.y - p.v.area.y))) / s;
                const vw = @as(f32, @floatFromInt(vis.w)) / s;
                const vh = @as(f32, @floatFromInt(vis.h)) / s;
                const first_x: f32 = if (across) @floor((vx - x0) / w) else 0;
                const first_y: f32 = if (down) @floor((vy - y0) / h) else 0;
                const nx: usize = if (across) @intFromFloat(@min(4000, @ceil(vw / w) + 1)) else 1;
                const ny: usize = if (down) @intFromFloat(@min(4000, @ceil(vh / h) + 1)) else 1;
                if (nx * ny > 40_000) return;
                for (0..ny) |j| for (0..nx) |i| {
                    const at: list.Rect = .{ .x = x0 + (first_x + @as(f32, @floatFromInt(i))) * w, .y = y0 + (first_y + @as(f32, @floatFromInt(j))) * h, .w = w, .h = h };
                    p.drawImage(img, p.device(at), alpha);
                };
            },
        }
    }

    fn gradient(p: *Painter, g: *const props.Gradient, d: Rect, current: Color, alpha: f32) void {
        const n = g.stops.len;
        var at: [32]f32 = undefined;
        var colors: [32][4]f32 = undefined;
        // Stops without a position spread evenly between their neighbours.
        for (g.stops, 0..) |s, i| {
            at[i] = s.at orelse if (i == 0) 0 else if (i + 1 == n) 1 else -1;
            const c = switch (s.color) {
                .rgba => |x| x,
                .current => current,
            };
            const px = p.colorOf(c, .back, alpha);
            colors[i] = .{ @floatFromInt(zr.color.alpha(px)), @floatFromInt(zr.color.red(px)), @floatFromInt(zr.color.green(px)), @floatFromInt(zr.color.blue(px)) };
        }
        var i: usize = 1;
        while (i < n) : (i += 1) {
            if (at[i] >= 0) {
                at[i] = @max(at[i], at[i - 1]);
                continue;
            }
            var j = i;
            while (at[j] < 0) j += 1;
            const step = (at[j] - at[i - 1]) / @as(f32, @floatFromInt(j - i + 1));
            at[i] = at[i - 1] + step;
        }
        const r = d.intersect(p.canvas.clip).intersect(p.canvas.surface.bounds());
        if (r.isEmpty()) return;
        const w: f32 = @floatFromInt(d.w);
        const h: f32 = @floatFromInt(d.h);
        const rad = g.angle * std.math.pi / 180;
        const dx = @sin(rad);
        const dy = -@cos(rad);
        const len = @max(1, @abs(w * dx) + @abs(h * dy));
        const reach = @max(1, @sqrt(w * w + h * h) / 2);
        for (0..@intCast(r.h)) |yy| {
            const y: u32 = @intCast(r.y + @as(i32, @intCast(yy)));
            const row = p.canvas.surface.row(y);
            const fy = @as(f32, @floatFromInt(@as(i32, @intCast(y)) - d.y)) + 0.5 - h / 2;
            var k: usize = 0;
            for (0..@intCast(r.w)) |xx| {
                const x: usize = @intCast(r.x + @as(i32, @intCast(xx)));
                const fx = @as(f32, @floatFromInt(@as(i32, @intCast(x)) - d.x)) + 0.5 - w / 2;
                const pos = if (g.radial) @sqrt(fx * fx + fy * fy) / reach else (fx * dx + fy * dy) / len + 0.5;
                while (k + 1 < n and pos > at[k + 1]) k += 1;
                while (k > 0 and pos < at[k]) k -= 1;
                var c = colors[k];
                if (k + 1 < n and pos > at[k]) {
                    const f = (pos - at[k]) / @max(1e-6, at[k + 1] - at[k]);
                    for (&c, colors[k + 1]) |*a, b| a.* += (b - a.*) * f;
                }
                const px = zr.color.pack(@intFromFloat(c[0] + 0.5), @intFromFloat(c[1] + 0.5), @intFromFloat(c[2] + 0.5), @intFromFloat(c[3] + 0.5));
                row[x] = zr.color.over(px, row[x]);
            }
        }
    }
};

/// Distance in CSS pixels from the start of a text run to byte `at` of it.
pub fn textOffset(fonts: *const text.Fonts, t: *const list.Text, at: u32) f32 {
    var it = text.Iterator.init(fonts, t.font, t.size, t.s, t.spacing);
    var extra: f32 = 0;
    while (it.next()) |g| {
        if (g.at >= at) return g.x + extra;
        if (g.cp == ' ' or g.cp == 0xA0) extra += t.space_extra;
    }
    return it.x + extra;
}

/// The byte of a text run nearest to `x` CSS pixels from its start.
pub fn textIndex(fonts: *const text.Fonts, t: *const list.Text, x: f32) u32 {
    var it = text.Iterator.init(fonts, t.font, t.size, t.s, t.spacing);
    var extra: f32 = 0;
    while (true) {
        const before = it.x;
        const g = it.next() orelse return @intCast(t.s.len);
        var after = it.x;
        if (g.cp == ' ' or g.cp == 0xA0) after += t.space_extra;
        if (x < (before + after) / 2 + extra) return @intCast(g.at);
        extra += after - it.x;
    }
}

/// The page position shown at the view's corner for content under clip `id`, with the
/// scrolling of every box around it.
pub fn clipOrigin(l: *const list.List, id: u32, v: View, offsets: *const ScrollOffsets) [2]f32 {
    var o: [2]f32 = .{ v.x, v.y };
    var at = id;
    var inner: [2]f32 = .{ 0, 0 };
    while (at != 0) : (at = l.clips[at].parent) {
        const c = &l.clips[at];
        if (c.fixed) {
            o = .{ 0, 0 };
            break;
        }
        if (c.scroller != dom.none) if (offsets.get(c.scroller)) |s| {
            inner[0] += s[0];
            inner[1] += s[1];
        };
    }
    return .{ o[0] + inner[0], o[1] + inner[1] };
}

test "dark colours keep their hue and swap light for dark" {
    const t = std.testing;
    const paper = darken(Color.white, .back);
    try t.expect(paper.luminance() < 0.03);
    try t.expect(darken(Color.black, .text).luminance() > 0.6);
    const link = darken(Color.hex(0x0000ee), .text);
    try t.expect(link.b > link.r and link.luminance() > 0.15);
    // Text stays readable on every background that was light.
    try t.expect(darken(Color.hex(0x888888), .text).luminance() > 0.25);
}
