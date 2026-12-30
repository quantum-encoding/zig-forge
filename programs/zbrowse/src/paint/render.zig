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
const css = @import("../css/style.zig");
const dom = @import("../html/dom.zig");
const image = @import("../image/image.zig");
const effects = @import("../css/effects.zig");
const path = @import("path.zig");
const gradients = @import("gradient.zig");
const layer = @import("layer.zig");
const svg = @import("../svg.zig");
const Matrix = effects.Matrix;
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
    /// Pictures written into SVG as `data:`.
    embedded: svg.Embedded = .{},
    const max_pixels = 32_000_000;

    pub fn deinit(c: *ScaledCache, gpa: Allocator) void {
        c.clear(gpa);
        c.map.deinit(gpa);
        c.embedded.deinit(gpa);
    }

    pub fn clear(c: *ScaledCache, gpa: Allocator) void {
        for (c.map.values()) |*s| s.deinit(gpa);
        c.map.clearRetainingCapacity();
        c.embedded.clear(gpa);
        c.pixels = 0;
    }

    fn get(c: *ScaledCache, r: *Renderer, src: *const image.Image, w: u32, h: u32) ?zr.Surface {
        const gpa = r.gpa;
        const key: Key = .{ // The pixels stay put while the table that holds the pictures may move.
            .src = @intFromPtr(src.surface.pixels.ptr), .w = w, .h = h };
        if (c.map.get(key)) |s| return s;
        const n = @as(u64, w) * h;
        if (c.pixels + n > max_pixels) c.clear(gpa);
        var s = (if (src.vector) |v| v.draw(gpa, r.fonts, &r.raster, &c.embedded, w, h) else image.shrink(gpa, src.surface, w, h)) catch return null;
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
    raster: path.Raster = .{},
    /// Size of the surface being drawn.
    target: [2]u32 = .{ 0, 0 },
    outline: path.Path = .{},

    pub fn deinit(r: *Renderer) void {
        r.scaled.deinit(r.gpa);
        r.shadows.deinit(r.gpa);
        r.raster.deinit(r.gpa);
        r.outline.deinit(r.gpa);
    }

    pub fn draw(r: *Renderer, target: zr.Surface, l: *const list.List, v: View, offsets: *const ScrollOffsets, marks: []const Mark) void {
        var p: Painter = .{ .r = r, .canvas = zr.Canvas.init(target).clipped(v.area), .l = l, .v = v, .offsets = offsets, .space = .{
            .scale = v.scale,
            .corner = .{ @floatFromInt(v.area.x), @floatFromInt(v.area.y) },
            .origin = .{ v.x, v.y },
            .seen = v.area,
        } };
        r.target = .{ target.width, target.height };
        defer p.unwind();
        p.canvas.fillSrc(v.area, pixel(v.paper, 1));
        if (l.canvas.a != 0) p.canvas.fill(v.area, p.colorOf(l.canvas, .back, 1));
        if (l.canvas_images.len > 0) {
            p.useClip(0);
            const all: list.Rect = .{ .w = @max(l.width, @as(f32, @floatFromInt(v.area.w)) / v.scale), .h = @max(l.height, @as(f32, @floatFromInt(v.area.h)) / v.scale) };
            for (l.canvas_images) |g| {
                var fitted = g.*;
                fitted.origin = all;
                p.background(&fitted, all, 1);
            }
        }
        var next_mark: usize = 0;
        var i: usize = 0;
        while (i < l.items.len) : (i += 1) {
            const item = &l.items[i];
            switch (item.kind) {
                .push => |n| {
                    if (!p.push(n)) i = l.groups[n].end;
                    continue;
                },
                .pop => {
                    p.pop();
                    continue;
                },
                else => {},
            }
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

/// How places on the page become places on the surface being drawn on.
const Space = struct {
    /// Device pixels per CSS pixel.
    scale: f32,
    /// The device position of `origin`, which is a place on the page.
    corner: [2]f32,
    origin: [2]f32,
    /// The part of the surface that will be seen.
    seen: Rect,
    /// `origin` is for items under this clip.
    clip: u32 = 0,
    /// Set inside a transform, which holds `position: fixed` boxes too.
    holds_fixed: bool = false,
};

const Painter = struct {
    r: *Renderer,
    canvas: zr.Canvas,
    l: *const list.List,
    v: View,
    offsets: *const ScrollOffsets,
    space: Space,
    /// The clip the last item used, resolved.
    clip_id: u32 = std.math.maxInt(u32),
    clip: Rect = .{},
    /// Page position of the corner for items under that clip.
    ox: f32 = 0,
    oy: f32 = 0,
    shadow_work: u64 = 0,
    layer_work: u64 = 0,
    stack: [max_layers]Layer = undefined,
    depth: usize = 0,

    const max_layers = 32;
    /// What effects may cost in one drawing, in pixel steps of about a nanosecond each: enough
    /// for a dozen blurs of the whole surface. Groups past it are painted without effects.
    fn budget(p: *const Painter) u64 {
        const s = p.r.target;
        return @max(400_000_000, @as(u64, s[0]) * s[1] * 250);
    }

    /// Take the cost of `steps` for each pixel of `r` from the budget. False when it is spent.
    fn affordsLayer(p: *Painter, r: Rect, steps: u64) bool {
        if (r.isEmpty()) return true;
        p.layer_work += @as(u64, @intCast(r.w)) * @as(u64, @intCast(r.h)) * steps;
        return p.layer_work <= p.budget();
    }

    fn costOf(filters: []const effects.Filter) u64 {
        var n: u64 = 0;
        for (filters) |f| n += switch (f) {
            .blur => 20,
            .shadow => 26,
            .color => 8,
            .opacity => 2,
        };
        return n;
    }

    /// What to return to when a group ends.
    const Layer = struct {
        group: u32,
        canvas: zr.Canvas,
        space: Space,
        /// Null when the group is painted straight onto the surface below.
        surface: ?zr.Surface,
        /// Where the layer goes: its corner, or a matrix from its pixels to those below.
        at: [2]i32 = .{ 0, 0 },
        through: ?Matrix = null,
        /// The clip it is laid under.
        under: Rect = .{},
    };

    fn unwind(p: *Painter) void {
        while (p.depth > 0) p.pop();
    }

    fn colorOf(p: *const Painter, c: Color, role: Role, alpha: f32) zr.Pixel {
        return pixel(if (p.v.invert) darken(c, role) else c, alpha);
    }

    fn useClip(p: *Painter, id: u32) void {
        if (p.clip_id == id) return;
        p.clip_id = id;
        const q = p.resolve(id);
        p.ox = q.origin[0];
        p.oy = q.origin[1];
        p.clip = q.rect;
    }

    const Resolved = struct { origin: [2]f32, rect: Rect };

    fn resolve(p: *const Painter, id: u32) Resolved {
        if (id == p.space.clip or id == 0) return .{ .origin = p.space.origin, .rect = p.space.seen };
        const c = &p.l.clips[id];
        var q = p.resolve(c.parent);
        if (c.fixed) {
            // `origin` moves with the page; what is fixed must not.
            if (!p.space.holds_fixed) for (0..2) |i| {
                const scrolled = chainShift(p.l, p.space.clip, p.v, p.offsets);
                q.origin[i] = p.space.origin[i] - scrolled[i];
            };
            return q;
        }
        if (c.sticky == null) q.rect = q.rect.intersect(p.deviceAt(c.rect, q.origin[0], q.origin[1]));
        const s = ownShift(p.l, id, p.v, p.offsets);
        q.origin[0] += s[0];
        q.origin[1] += s[1];
        return q;
    }

    fn deviceAt(p: *const Painter, r: list.Rect, ox: f32, oy: f32) Rect {
        const s = p.space.scale;
        const x = p.space.corner[0];
        const y = p.space.corner[1];
        return Rect.fromEdges(snap((r.x - ox) * s + x), snap((r.y - oy) * s + y), snap((r.x + r.w - ox) * s + x), snap((r.y + r.h - oy) * s + y));
    }

    fn snap(v: f32) i64 {
        return @intFromFloat(@floor(std.math.clamp(v, -1e8, 1e8) + 0.5));
    }

    fn device(p: *const Painter, r: list.Rect) Rect {
        return p.deviceAt(r, p.ox, p.oy);
    }

    // ---- groups --------------------------------------------------------------------------------

    /// Start a group. False when none of it can show.
    fn push(p: *Painter, n: u32) bool {
        const g = &p.l.groups[n];
        p.useClip(g.clip);
        if (p.depth == max_layers) return false;
        const saved: Layer = .{ .group = n, .canvas = p.canvas, .space = p.space, .surface = null, .under = p.clip };
        const under = p.clip;
        const from: [2]f32 = .{ p.ox, p.oy };
        var space = p.space;
        space.origin = from;
        space.clip = g.clip;
        var bends: ?Matrix = null;
        if (g.matrix) |m| {
            space.holds_fixed = true;
            if (effects.invert(m) == null) return false;
            if (m[1] == 0 and m[2] == 0 and m[0] == m[3] and m[0] > 0) {
                // Scaled and moved: drawn at the final size, so that it stays sharp.
                space.scale *= m[0];
                space.origin = .{ (from[0] - m[4]) / m[0], (from[1] - m[5]) / m[0] };
            } else bends = m;
        }
        const flat = bends == null;
        const effect = g.blend != .normal or g.cut or g.round or g.shape != null or g.opacity < 1 or g.filters.len > 0 or g.meet != .over;
        if (g.backdrop.len > 0 and flat) p.behind(g, space, under);
        if (flat and !effect) return p.enter(saved, space);

        // How far the filters carry paint, in device pixels.
        var spread: i32 = 0;
        for (g.filters) |f| spread += switch (f) {
            .blur => |q| layer.reach(q * space.scale),
            .shadow => |q| layer.reach(q.blur * space.scale) + @as(i32, @intFromFloat(@min(4000, @max(@abs(q.x), @abs(q.y)) * space.scale))),
            else => 0,
        };
        spread = @min(spread, 2000);
        if (bends) |m| {
            const size = @sqrt(@abs(m[0] * m[3] - m[1] * m[2]));
            space.scale *= std.math.clamp(size, 0.05, 8);
            const most = @max(g.bounds.w, g.bounds.h);
            if (most * space.scale > 4096) space.scale = 4096 / most;
            space.origin = .{ g.bounds.x, g.bounds.y };
            space.corner = .{ @floatFromInt(spread + 1), @floatFromInt(spread + 1) };
        }
        const keep = p.space;
        p.space = space;
        const all = p.deviceAt(g.bounds, space.origin[0], space.origin[1]);
        p.space = keep;
        var box = Rect.fromEdges(@as(i64, all.x) - spread - 1, @as(i64, all.y) - spread - 1, all.right() + spread + 1, all.bottom() + spread + 1);
        if (flat) box = box.intersect(Rect.fromEdges(@as(i64, under.x) - spread, @as(i64, under.y) - spread, under.right() + spread, under.bottom() + spread));
        if (box.isEmpty()) return g.meet != .over and p.wipe(g.meet, under);
        var steps: u64 = 5 + costOf(g.filters);
        if (g.round or g.shape != null) steps += 4;
        const affordable = p.affordsLayer(box, steps) and (flat or p.affordsLayer(under, 10));
        // Without its layer a cut-out would show whole, so such groups are left out instead.
        const needed = g.cut or g.meet != .over or g.shape != null or !flat;
        if (!affordable) return if (needed) false else p.enter(saved, space);
        const surface = zr.Surface.init(p.r.gpa, @intCast(box.w), @intCast(box.h)) catch return if (needed) false else p.enter(saved, space);
        @memset(surface.pixels, 0);
        var out = saved;
        out.surface = surface;
        out.at = .{ box.x, box.y };
        space.corner[0] -= @floatFromInt(box.x);
        space.corner[1] -= @floatFromInt(box.y);
        space.seen = surface.bounds();
        if (bends) |m| {
            // Layer pixel, to page, through the transform, to pixel below.
            const k = 1 / space.scale;
            const to_page: Matrix = .{ k, 0, 0, k, space.origin[0] - space.corner[0] * k, space.origin[1] - space.corner[1] * k };
            const s = p.space.scale;
            const down: Matrix = .{ s, 0, 0, s, p.space.corner[0] - from[0] * s, p.space.corner[1] - from[1] * s };
            out.through = effects.multiply(down, effects.multiply(m, to_page));
        }
        _ = p.enter(out, space);
        p.canvas = zr.Canvas.init(surface);
        return true;
    }

    fn enter(p: *Painter, saved: Layer, space: Space) bool {
        p.stack[p.depth] = saved;
        p.depth += 1;
        p.space = space;
        if (saved.surface == null) p.space.seen = saved.under;
        p.clip_id = std.math.maxInt(u32);
        return true;
    }

    /// An empty `keep` group leaves nothing of what is below it.
    fn wipe(p: *Painter, meet: list.Group.Meet, under: Rect) bool {
        if (meet == .keep) p.canvas.fillSrc(under, 0);
        return false;
    }

    fn pop(p: *Painter) void {
        p.depth -= 1;
        const top = p.stack[p.depth];
        defer {
            p.canvas = top.canvas;
            p.space = top.space;
            p.clip_id = std.math.maxInt(u32);
        }
        var s = top.surface orelse return;
        defer s.deinit(p.r.gpa);
        const g = &p.l.groups[top.group];
        p.ox = p.space.origin[0];
        p.oy = p.space.origin[1];
        for (g.filters) |f| p.filter(&s, f, g.current);
        if (g.round) if (p.outlineOf(g.box, g.radius)) |c| layer.cut(s, c.rect, c.mask) else layer.cut(s, .{}, null);
        if (g.shape) |x| if (p.shapeOf(x, g.box)) |c| layer.cut(s, c.rect, c.mask) else layer.cut(s, .{}, null);
        layer.fade(s, g.opacity);
        const meet: layer.Meet = switch (g.meet) {
            .over => .over,
            .keep => .keep,
            .drop => .drop,
        };
        const clip = top.under.intersect(top.canvas.clip);
        if (top.through) |m| layer.layThrough(top.canvas.surface, clip, m, s, meet) else if (g.blend != .normal) layer.layBlended(top.canvas.surface, clip, top.at[0], top.at[1], s, g.blend) else layer.lay(top.canvas.surface, clip, top.at[0], top.at[1], s, meet);
    }

    fn filter(p: *Painter, s: *zr.Surface, f: effects.Filter, current: Color) void {
        const k = p.space.scale;
        switch (f) {
            .blur => |q| layer.blur(p.r.gpa, s.*, q * k) catch {},
            .color => |m| layer.recolor(s.*, m),
            .opacity => |o| layer.fade(s.*, o),
            .shadow => |q| {
                var under = zr.Surface.init(p.r.gpa, s.width, s.height) catch return;
                const c = pixel(switch (q.color) {
                    .rgba => |x| x,
                    .current => current,
                }, 1);
                @memset(under.pixels, 0);
                const dx = snap(q.x * k);
                const dy = snap(q.y * k);
                for (0..s.height) |y| {
                    const from = @as(i64, @intCast(y)) - dy;
                    if (from < 0 or from >= s.height) continue;
                    const row = s.row(@intCast(from));
                    for (under.row(@intCast(y))[0..s.width], 0..) |*o, x| {
                        const at = @as(i64, @intCast(x)) - dx;
                        if (at >= 0 and at < s.width) o.* = zr.color.scale(c, zr.color.alpha(row[@intCast(at)]));
                    }
                }
                layer.blur(p.r.gpa, under, q.blur * k) catch {};
                layer.lay(under, under.bounds(), 0, 0, s.*, .over);
                s.deinit(p.r.gpa);
                s.* = under;
            },
        }
    }

    /// Filter what is already painted behind a group's box.
    fn behind(p: *Painter, g: *const list.Group, space: Space, under: Rect) void {
        const saved = .{ p.space, p.ox, p.oy };
        defer p.space, p.ox, p.oy = saved;
        p.space = space;
        p.ox = space.origin[0];
        p.oy = space.origin[1];
        const box = p.device(g.box).intersect(under).intersect(p.canvas.clip);
        if (box.isEmpty()) return;
        var spread: i32 = 0;
        for (g.backdrop) |f| if (f == .blur) {
            spread += layer.reach(f.blur * space.scale);
        };
        spread = @min(spread, 1000);
        const from = Rect.fromEdges(@as(i64, box.x) - spread, @as(i64, box.y) - spread, box.right() + spread, box.bottom() + spread).intersect(p.canvas.surface.bounds());
        if (!p.affordsLayer(from, 6 + costOf(g.backdrop))) return;
        var s = zr.Surface.init(p.r.gpa, @intCast(from.w), @intCast(from.h)) catch return;
        defer s.deinit(p.r.gpa);
        for (0..s.height) |y| @memcpy(s.row(@intCast(y))[0..s.width], p.canvas.surface.row(@intCast(from.y + @as(i32, @intCast(y))))[@intCast(from.x)..][0..s.width]);
        for (g.backdrop) |f| switch (f) {
            .shadow => {},
            // Past the edge of what is painted, the last pixels carry on.
            .blur => |q| layer.blurWithin(p.r.gpa, s, q * space.scale) catch {},
            else => p.filter(&s, f, g.current),
        };
        const c = p.outlineOf(g.box, g.radius) orelse return;
        const all = c.rect.intersect(box);
        if (all.isEmpty()) return;
        for (0..@intCast(all.h)) |j| {
            const y = all.y + @as(i32, @intCast(j));
            const to = p.canvas.surface.row(@intCast(y))[@intCast(all.x)..][0..@intCast(all.w)];
            const back = s.row(@intCast(y - from.y))[@intCast(all.x - from.x)..][0..@intCast(all.w)];
            const cover = c.mask.row(@intCast(y - c.rect.y))[@intCast(all.x - c.rect.x)..][0..@intCast(all.w)];
            for (to, back, cover) |*t, b, k| {
                t.* = if (k == 255) b else zr.color.scale(b, k) + zr.color.scale(t.*, 255 - k);
            }
        }
    }

    /// A box with rounded corners as coverage, on the surface being drawn on.
    fn outlineOf(p: *Painter, box: list.Rect, radius: list.Radii) ?path.Raster.Covered {
        const d = p.device(box);
        const k = p.space.scale;
        const o = &p.r.outline;
        o.clear();
        var q = radius;
        for (&q) |*c| for (c) |*x| {
            x.* *= k;
        };
        o.rounded(p.r.gpa, @floatFromInt(d.x), @floatFromInt(d.y), @floatFromInt(d.w), @floatFromInt(d.h), q) catch return null;
        return p.r.raster.fill(p.r.gpa, o, .non_zero, p.canvas.surface.bounds()) catch null;
    }

    fn shapeOf(p: *Painter, shape: effects.Shape, box: list.Rect) ?path.Raster.Covered {
        const k = p.space.scale;
        const x = (box.x - p.ox) * k + p.space.corner[0];
        const y = (box.y - p.oy) * k + p.space.corner[1];
        const o = &p.r.outline;
        o.clear();
        const gpa = p.r.gpa;
        var rule: path.Rule = .non_zero;
        switch (shape) {
            .inset => |s| {
                const top = s.sides[0].resolve(box.h);
                const left = s.sides[3].resolve(box.w);
                const w = box.w - left - s.sides[1].resolve(box.w);
                const h = box.h - top - s.sides[2].resolve(box.h);
                if (w <= 0 or h <= 0) return null;
                const q = @min(@max(0, s.radius.resolve(@min(box.w, box.h))), @min(w, h) / 2) * k;
                o.rounded(gpa, x + left * k, y + top * k, w * k, h * k, @splat(.{ q, q })) catch return null;
            },
            .ellipse => |s| {
                const cx = s.pos[0].resolve(box.w);
                const cy = s.pos[1].resolve(box.h);
                // A percentage radius of a circle is of the box's diagonal over root two.
                const mean = @sqrt((box.w * box.w + box.h * box.h) / 2);
                const near = @min(@min(@abs(cx), @abs(box.w - cx)), @min(@abs(cy), @abs(box.h - cy)));
                const rx = if (s.rx) |q| q.resolve(if (std.meta.eql(s.rx, s.ry)) mean else box.w) else near;
                const ry = if (s.ry) |q| q.resolve(if (std.meta.eql(s.rx, s.ry)) mean else box.h) else near;
                o.ellipse(gpa, x + cx * k, y + cy * k, rx * k, ry * k) catch return null;
            },
            .polygon => |s| {
                if (s.even_odd) rule = .even_odd;
                for (s.points, 0..) |q, i| {
                    const at: path.Point = .{ x + q[0].resolve(box.w) * k, y + q[1].resolve(box.h) * k };
                    (if (i == 0) o.moveTo(gpa, at) else o.lineTo(gpa, at)) catch return null;
                }
                o.close(gpa) catch return null;
            },
        }
        return p.r.raster.fill(gpa, o, rule, p.canvas.surface.bounds()) catch null;
    }

    // ---- items ---------------------------------------------------------------------------------

    fn item(p: *Painter, i: *const list.Item, marks: []const Mark) void {
        p.useClip(i.clip);
        const d = p.device(i.rect);
        // Glyphs may reach a little past their line.
        const slack: i32 = switch (i.kind) {
            .text, .stencil => d.h,
            .shadow => |q| @intFromFloat(@min(q.blur, 400) * 2 * p.space.scale + 2),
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
                const hole = q.hole orelse return p.shadow(d, q.radius, q.blur, c);
                const h = p.device(hole.rect);
                if (even(hole.radius)) |x| if (x * p.space.scale < 0.5) {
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
                    return;
                };
                const more = q.blur * 2 + 2;
                const a = p.aside(.{ .x = i.rect.x - more, .y = i.rect.y - more, .w = i.rect.w + 2 * more, .h = i.rect.h + 2 * more }) orelse return;
                const at = p.device(i.rect);
                p.shadow(at, q.radius, q.blur, c);
                if (p.outlineOf(hole.rect, hole.radius)) |o| layer.cutOut(a.surface, o.rect, o.mask);
                p.settle(a);
            },
            .fill => |f| p.fill(d, f.radius, p.colorOf(f.color, .back, i.alpha)),
            .border => |b| p.border(d, b, i.alpha),
            .background => |g| p.background(g, i.rect, i.alpha),
            .text => |*t| p.glyphs(i.rect, t, i.alpha, marks),
            .image => |m| p.rounded(i.rect, m.node, m.fit, m.pos, m.radius, i.alpha),
            .control => |c| p.control(d, c, i.alpha),
            .svg => |x| p.svgPicture(i, x.node, x.style),
            .stencil => |*t| p.glyphs(i.rect, t, i.alpha, &.{}),
            .ring => |q| p.ring(d, q.hole, q.radius, pixel(q.color, i.alpha)),
            .hit, .push, .pop => {},
        }
    }

    fn ring(p: *Painter, d: Rect, hole: list.Rect, radius: list.Radii, c: zr.Pixel) void {
        const h = p.device(hole);
        const o = &p.r.outline;
        o.clear();
        const gpa = p.r.gpa;
        o.rounded(gpa, @floatFromInt(d.x), @floatFromInt(d.y), @floatFromInt(d.w), @floatFromInt(d.h), @splat(.{ 0, 0 })) catch return;
        if (h.w > 0 and h.h > 0) o.rounded(gpa, @floatFromInt(h.x), @floatFromInt(h.y), @floatFromInt(h.w), @floatFromInt(h.h), p.scaledRadii(radius)) catch return;
        p.paintOutline(.even_odd, c);
    }

    fn paintOutline(p: *Painter, rule: path.Rule, c: zr.Pixel) void {
        const b = p.r.outline.bounds() orelse return;
        const reach = Rect.fromEdges(snap(b[0]), snap(b[1]), snap(b[2]) + 1, snap(b[3]) + 1);
        if (!p.affordsLayer(reach.intersect(p.canvas.clip).intersect(p.canvas.surface.bounds()), 3)) return;
        const m = (p.r.raster.fill(p.r.gpa, &p.r.outline, rule, p.canvas.clip.intersect(p.canvas.surface.bounds())) catch return) orelse return;
        p.canvas.mask(m.rect.x, m.rect.y, m.mask, c);
    }

    fn scaledRadii(p: *const Painter, r: list.Radii) list.Radii {
        var out = r;
        for (&out) |*c| for (c) |*x| {
            x.* *= p.space.scale;
        };
        return out;
    }

    /// The one radius all corners share, if they do.
    fn even(r: list.Radii) ?f32 {
        const x = r[0][0];
        for (r) |c| for (c) |v| if (@abs(v - x) > 0.01) return null;
        return x;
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
        return @intFromFloat(std.math.clamp(blur * p.space.scale / 2 + 0.5, 0, 200));
    }

    /// Wide blurs are worked out this many times smaller; nothing that soft shows it.
    fn shrinkFor(sigma: u16) u16 {
        return @max(1, sigma / 6);
    }

    fn shadow(p: *Painter, d: Rect, radius: f32, blur: f32, c: zr.Pixel) void {
        const sigma = p.sigmaOf(blur);
        const r = std.math.clamp(radius * p.space.scale, 0, 2000);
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

    fn fill(p: *Painter, d: Rect, radius: list.Radii, c: zr.Pixel) void {
        if (even(radius)) |x| {
            const r = x * p.space.scale;
            if (r < 0.5) return p.canvas.fill(d, c);
            return p.canvas.roundedRect(zr.RectF.fromRect(d), r, c);
        }
        const o = &p.r.outline;
        o.clear();
        o.rounded(p.r.gpa, @floatFromInt(d.x), @floatFromInt(d.y), @floatFromInt(d.w), @floatFromInt(d.h), p.scaledRadii(radius)) catch return;
        p.paintOutline(.non_zero, c);
    }

    fn border(p: *Painter, d: Rect, b: *const list.Border, alpha: f32) void {
        var w: [4]i32 = undefined;
        // A border never vanishes, however far the page is zoomed out.
        for (&w, b.widths) |*o, x| o.* = if (x <= 0) 0 else @max(1, @as(i32, @intFromFloat(@floor(@min(x, 10000) * p.space.scale + 0.01))));
        const same = w[0] == w[1] and w[1] == w[2] and w[2] == w[3] and
            b.colors[0].eql(b.colors[1]) and b.colors[1].eql(b.colors[2]) and b.colors[2].eql(b.colors[3]);
        const solid = b.styles[0] == .solid and b.styles[1] == .solid and b.styles[2] == .solid and b.styles[3] == .solid;
        const share = even(b.radius);
        if (same and solid) if (share) |x| if (x * p.space.scale >= 0.5) {
            p.canvas.border(zr.RectF.fromRect(d), x * p.space.scale, @floatFromInt(w[0]), p.colorOf(b.colors[0], .line, alpha));
            return;
        };
        if (share == null or share.? * p.space.scale >= 0.5) {
            // Uneven corners or sides, when what shows is of one kind: outer curve less inner.
            var first: ?usize = null;
            const alike = for (0..4) |i| {
                if (w[i] == 0) continue;
                if (b.styles[i] != .solid) break false;
                if (first) |f| {
                    if (!b.colors[f].eql(b.colors[i])) break false;
                } else first = i;
            } else true;
            if (alike) if (first) |f| {
                const o = &p.r.outline;
                o.clear();
                const q = p.scaledRadii(b.radius);
                const x: f32 = @floatFromInt(d.x);
                const y: f32 = @floatFromInt(d.y);
                const dw: f32 = @floatFromInt(d.w);
                const dh: f32 = @floatFromInt(d.h);
                o.rounded(p.r.gpa, x, y, dw, dh, q) catch return;
                var in: list.Radii = undefined;
                const near = [4][2]usize{ .{ 3, 0 }, .{ 1, 0 }, .{ 1, 2 }, .{ 3, 2 } };
                var e: [4]f32 = undefined;
                for (&e, w) |*a, n| a.* = @floatFromInt(n);
                for (&in, q, near) |*a, c, n| a.* = .{ @max(0, c[0] - e[n[0]]), @max(0, c[1] - e[n[1]]) };
                if (dw > e[1] + e[3] and dh > e[0] + e[2]) o.rounded(p.r.gpa, x + e[3], y + e[0], dw - e[1] - e[3], dh - e[0] - e[2], in) catch return;
                return p.paintOutline(.even_odd, p.colorOf(b.colors[f], .line, alpha));
            };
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
        if (thick <= 0) return;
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

    /// Checkboxes, radio buttons and the arrow of a drop-down list, in whatever size they have.
    fn control(p: *Painter, d: Rect, c: list.Control, alpha: f32) void {
        const gpa = p.r.gpa;
        const side: f32 = @floatFromInt(if (c.kind == .arrow) d.w else @min(d.w, d.h));
        const x = @as(f32, @floatFromInt(d.x)) + (@as(f32, @floatFromInt(d.w)) - side) / 2;
        const y = @as(f32, @floatFromInt(d.y)) + (@as(f32, @floatFromInt(d.h)) - side) / 2;
        if (side < 1) return;
        const o = &p.r.outline;
        var line: path.Path = .{};
        defer line.deinit(gpa);
        if (c.kind == .arrow) {
            line.moveTo(gpa, .{ x + side * 0.41, y + side * 0.44 }) catch return;
            line.lineTo(gpa, .{ x + side * 0.61, y + side * 0.6 }) catch return;
            line.lineTo(gpa, .{ x + side * 0.81, y + side * 0.44 }) catch return;
            o.clear();
            line.stroke(gpa, .{ .width = side * 0.07 }, o) catch return;
            return p.paintOutline(.non_zero, p.colorOf(c.ink, .text, alpha));
        }
        const round = c.kind == .radio;
        const at: zr.RectF = .{ .x = x, .y = y, .w = side, .h = side };
        const r = if (round) side / 2 else 2 * p.space.scale;
        const thin = @max(1, p.space.scale);
        const paper = if (c.dark) Color.hex(0x3b3b3b) else Color.white;
        const rim = if (c.disabled) (if (c.dark) Color.hex(0x5c5c5c) else Color.hex(0xc8c8c8)) else if (c.dark) Color.hex(0x858585) else Color.hex(0x767676);
        const accent = if (c.disabled) rim else c.accent orelse if (c.dark) Color.hex(0x99c8ff) else Color.hex(0x0075ff);
        // Painted as it is in a page turned dark too: the fill and its mark stay apart.
        const strong = if (c.disabled) p.colorOf(accent, .line, alpha) else pixel(accent, alpha);
        const pale = accent.luminance() > 0.5;
        if (c.state == .off or round) {
            p.canvas.roundedRect(at, r, p.colorOf(paper, .back, alpha));
            p.canvas.border(at, r, thin, if (c.state == .off) p.colorOf(rim, .line, alpha) else strong);
            if (c.state == .off) return;
            const in = side * 0.23;
            // A pale dot on white shows by its rim.
            if (pale and !c.disabled and !c.dark and !p.v.invert) {
                p.canvas.roundedRect(at, r, strong);
                p.canvas.roundedRect(.{ .x = x + in - thin, .y = y + in - thin, .w = side - 2 * (in - thin), .h = side - 2 * (in - thin) }, side / 2 - in + thin, pixel(Color.black, alpha));
            }
            p.canvas.roundedRect(.{ .x = x + in, .y = y + in, .w = side - 2 * in, .h = side - 2 * in }, side / 2 - in, strong);
            return;
        }
        p.canvas.roundedRect(at, r, strong);
        if (c.state == .on) {
            line.moveTo(gpa, .{ x + side * 0.22, y + side * 0.52 }) catch return;
            line.lineTo(gpa, .{ x + side * 0.42, y + side * 0.72 }) catch return;
            line.lineTo(gpa, .{ x + side * 0.78, y + side * 0.28 }) catch return;
        } else {
            line.moveTo(gpa, .{ x + side * 0.22, y + side * 0.5 }) catch return;
            line.lineTo(gpa, .{ x + side * 0.78, y + side * 0.5 }) catch return;
        }
        o.clear();
        line.stroke(gpa, .{ .width = side * 0.15 }, o) catch return;
        p.paintOutline(.non_zero, if (c.disabled) p.colorOf(paper, .back, alpha) else pixel(if (pale) Color.black else Color.white, alpha));
    }

    // ---- text ----------------------------------------------------------------------------------

    fn glyphs(p: *Painter, r: list.Rect, t: *const list.Text, alpha: f32, marks: []const Mark) void {
        const s = p.space.scale;
        const px = t.size * s;
        if (px < 1) return;
        const ax = p.space.corner[0];
        const ay = p.space.corner[1];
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
            const thick: i32 = @max(1, @as(i32, @intFromFloat(std.math.clamp(if (t.decoration_thick) |v| v * s else px / 16, 0, 1000) + 0.5)));
            const c = p.colorOf(t.decoration_color, .text, alpha);
            const w = snap(x0 + it.x + extra) - d.x;
            const under = if (t.underline_offset) |v| snap(v * s) else @max(1, snap(px * 0.1));
            if (t.decoration & props.decoration.underline != 0) p.textLine(d.x, base + under, w, thick, t.decoration_style, c);
            if (t.decoration & props.decoration.line_through != 0) p.textLine(d.x, base - snap(px * 0.28), w, thick, t.decoration_style, c);
            if (t.decoration & props.decoration.overline != 0) p.textLine(d.x, base - snap(m.ascent * 0.92), w, thick, t.decoration_style, c);
        }
    }

    /// A line under, over or through text.
    fn textLine(p: *Painter, x: i32, y: i64, len: i64, thick: i32, style: props.Kw, c: zr.Pixel) void {
        const whole = Rect.fromEdges(x, y, x + len, y + thick);
        switch (style) {
            .double => {
                p.canvas.fill(whole, c);
                p.canvas.fill(Rect.fromEdges(x, y + 2 * thick, x + len, y + 3 * thick), c);
            },
            .dotted, .dashed => {
                const on: i64 = if (style == .dotted) thick else thick * 3;
                const step = on + if (style == .dotted) thick else thick * 2;
                // Counted from the start of the line, but only what shows is drawn.
                const from: i64 = @divFloor(@max(0, @as(i64, p.clip.x) - x), step) * step;
                const to = @min(len, p.clip.right() - x);
                var at = from;
                while (at < to) : (at += step) p.canvas.fill(Rect.fromEdges(x + at, y, x + @min(at + on, len), y + thick), c);
            },
            .wavy => {
                const t: f32 = @floatFromInt(thick);
                const half = t * 3;
                const mid = @as(f32, @floatFromInt(y)) + t;
                const from = @divFloor(@as(f32, @floatFromInt(@max(0, @as(i64, p.clip.x) - x))), 2 * half) * 2 * half;
                const to: f32 = @floatFromInt(@min(len, p.clip.right() - x));
                const gpa = p.r.gpa;
                var wave: path.Path = .{};
                defer wave.deinit(gpa);
                var at = from;
                const left: f32 = @floatFromInt(x);
                wave.moveTo(gpa, .{ left + at, mid }) catch return;
                var up = true;
                while (at < to) : (at += half) {
                    const peak = mid + if (up) -half * 0.6 else half * 0.6;
                    wave.quadTo(gpa, .{ left + at + half / 2, peak }, .{ left + at + half, mid }) catch return;
                    up = !up;
                }
                p.r.outline.clear();
                wave.stroke(gpa, .{ .width = t }, &p.r.outline) catch return;
                const saved = p.canvas;
                defer p.canvas = saved;
                p.canvas = p.canvas.clipped(Rect.fromEdges(x, y - thick * 4, x + len, y + thick * 6));
                p.paintOutline(.non_zero, c);
            },
            else => p.canvas.fill(whole, c),
        }
    }

    /// Distance in device pixels from the start of `t` to byte `at`.
    fn offsetIn(p: *const Painter, t: *const list.Text, at: u32) f32 {
        return textOffset(p.r.fonts, t, at) * p.space.scale;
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
    fn rounded(p: *Painter, r: list.Rect, node: dom.NodeId, fit: props.Kw, pos: [2]values.Length, radius: list.Radii, alpha: f32) void {
        const most = for (radius) |c| {
            if (c[0] * p.space.scale >= 0.5 and c[1] * p.space.scale >= 0.5) break true;
        } else false;
        if (!most) return p.picture(r, node, fit, pos, alpha);
        const a = p.aside(r) orelse return p.picture(r, node, fit, pos, alpha);
        p.picture(r, node, fit, pos, alpha);
        p.finish(a, r, radius);
    }

    const Aside = struct { surface: zr.Surface, canvas: zr.Canvas, corner: [2]f32, at: Rect };

    /// Draw onto a surface of its own, as large as the part of `r` that shows.
    fn aside(p: *Painter, r: list.Rect) ?Aside {
        const d = p.device(r).intersect(p.canvas.clip).intersect(p.canvas.surface.bounds());
        if (d.isEmpty() or !p.affordsLayer(d, 8)) return null;
        const s = zr.Surface.init(p.r.gpa, @intCast(d.w), @intCast(d.h)) catch return null;
        @memset(s.pixels, 0);
        const out: Aside = .{ .surface = s, .canvas = p.canvas, .corner = p.space.corner, .at = d };
        p.canvas = zr.Canvas.init(s);
        p.space.corner[0] -= @floatFromInt(d.x);
        p.space.corner[1] -= @floatFromInt(d.y);
        return out;
    }

    fn finish(p: *Painter, a: Aside, r: list.Rect, radius: list.Radii) void {
        if (p.outlineOf(r, radius)) |c| layer.cut(a.surface, c.rect, c.mask) else layer.cut(a.surface, .{}, null);
        p.settle(a);
    }

    fn settle(p: *Painter, a: Aside) void {
        var s = a.surface;
        defer s.deinit(p.r.gpa);
        p.canvas = a.canvas;
        p.space.corner = a.corner;
        layer.lay(p.canvas.surface, p.canvas.clip, a.at.x, a.at.y, s, .over);
    }

    fn picture(p: *Painter, r: list.Rect, node: dom.NodeId, fit: props.Kw, pos: [2]values.Length, alpha: f32) void {
        const pics = p.r.pictures orelse return;
        const img = pics.by_node(pics.ctx, node) orelse return;
        const natural = img.size();
        const iw = @max(1e-3, natural[0]);
        const ih = @max(1e-3, natural[1]);
        var at = r;
        const k: f32 = switch (fit) {
            .contain => @min(r.w / iw, r.h / ih),
            .cover => @max(r.w / iw, r.h / ih),
            .none => 1,
            .scale_down => @min(1, @min(r.w / iw, r.h / ih)),
            else => 0,
        };
        if (k > 0) at = .{ .x = r.x + pos[0].resolve(r.w - iw * k), .y = r.y + pos[1].resolve(r.h - ih * k), .w = iw * k, .h = ih * k };
        const saved = p.canvas;
        defer p.canvas = saved;
        p.canvas = p.canvas.clipped(p.device(r));
        p.drawImage(img, p.device(at), alpha);
    }

    fn svgPicture(p: *Painter, i: *const list.Item, node: dom.NodeId, style: *const css.Style) void {
        const doc = p.l.doc orelse return;
        const styles = p.l.styles orelse return;
        const k = p.space.scale;
        const x = (i.rect.x - p.ox) * k + p.space.corner[0];
        const y = (i.rect.y - p.oy) * k + p.space.corner[1];
        var clip = p.canvas.clip;
        if (style.overflow_x != .visible) clip = clip.intersect(p.device(i.rect));
        const src: svg.Source = .{ .doc = doc, .styles = styles };
        const size = [2]f32{ i.rect.w, i.rect.h };
        if (!p.v.invert) return svg.draw(p.r.gpa, src, p.r.fonts, &p.r.raster, &p.r.scaled.embedded, node, style, p.canvas.surface, clip, .{ k, 0, 0, k, x, y }, size);
        // Turned dark like the page around it.
        const a = p.aside(i.rect) orelse return;
        svg.draw(p.r.gpa, src, p.r.fonts, &p.r.raster, &p.r.scaled.embedded, node, style, a.surface, a.surface.bounds(), .{ k, 0, 0, k, x - @as(f32, @floatFromInt(a.at.x)), y - @as(f32, @floatFromInt(a.at.y)) }, size);
        darkenLayer(a.surface);
        p.settle(a);
    }

    fn darkenLayer(s: zr.Surface) void {
        var last: zr.Pixel = 0;
        var out: zr.Pixel = 0;
        for (s.pixels) |*q| {
            if (q.* == 0) continue;
            if (q.* != last) {
                last = q.*;
                const c = zr.color.unpremultiply(last);
                out = pixel(darken(.{ .r = c[0], .g = c[1], .b = c[2], .a = zr.color.alpha(last) }, .line), 1);
            }
            q.* = out;
        }
    }

    fn drawImage(p: *Painter, img: *const image.Image, d: Rect, alpha: f32) void {
        if (d.isEmpty() or d.intersect(p.canvas.clip).isEmpty()) return;
        var src = img.surface;
        const w: u32 = @intCast(d.w);
        const h: u32 = @intCast(d.h);
        if (img.vector != null) {
            // Past any screen's size a drawing is stretched rather than drawn in full.
            const k = @min(1, 4096 / @as(f32, @floatFromInt(@max(w, h))));
            const dw: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(w)) * k)));
            const dh: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(h)) * k)));
            src = p.r.scaled.get(p.r, img, dw, dh) orelse return;
        } else if (w <= src.width and h <= src.height and (w < src.width or h < src.height)) {
            if (p.r.scaled.get(p.r, img, w, h)) |s| src = s;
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
        for (g.radius) |c| if (c[0] * p.space.scale >= 0.5 and c[1] * p.space.scale >= 0.5) {
            const a = p.aside(r) orelse return;
            p.tiles(g, r, alpha);
            return p.finish(a, r, g.radius);
        };
        p.tiles(g, r, alpha);
    }

    fn tiles(p: *Painter, g: *const list.Background, r: list.Rect, alpha: f32) void {
        const saved = p.canvas;
        defer p.canvas = saved;
        p.canvas = p.canvas.clipped(p.device(r));
        const vis = p.canvas.clip.intersect(p.canvas.surface.bounds());
        if (vis.isEmpty()) return;
        const l = &g.layer;
        const o = g.origin;
        var w = o.w;
        var h = o.h;
        const img: ?*const image.Image = switch (l.image) {
            .none => return,
            .gradient => null,
            .url => |u| blk: {
                const pics = p.r.pictures orelse return;
                break :blk pics.by_url(pics.ctx, u) orelse return;
            },
        };
        const given_w = l.size[0].get(o.w);
        const given_h = l.size[1].get(o.h);
        if (img) |x| {
            const iw = @max(1, x.size()[0]);
            const ih = @max(1, x.size()[1]);
            switch (l.fit) {
                .cover, .contain => {
                    const k = if (l.fit == .cover) @max(o.w / iw, o.h / ih) else @min(o.w / iw, o.h / ih);
                    w = iw * k;
                    h = ih * k;
                },
                else => {
                    w = given_w orelse if (given_h) |q| q * iw / ih else iw;
                    h = given_h orelse if (given_w) |q| q * ih / iw else ih;
                },
            }
        } else {
            w = given_w orelse o.w;
            h = given_h orelse o.h;
        }
        if (w < 0.1 or h < 0.1) return;
        const x0 = o.x + l.pos[0].px + l.pos[0].pct * (o.w - w);
        const y0 = o.y + l.pos[1].px + l.pos[1].pct * (o.h - h);
        const across = l.repeat != .no_repeat and l.repeat != .repeat_y;
        const down = l.repeat != .no_repeat and l.repeat != .repeat_x;
        // Only the tiles that show, and no more than a screenful of tiny ones.
        const s = p.space.scale;
        const vx = p.ox + (@as(f32, @floatFromInt(vis.x)) - p.space.corner[0]) / s;
        const vy = p.oy + (@as(f32, @floatFromInt(vis.y)) - p.space.corner[1]) / s;
        const vw = @as(f32, @floatFromInt(vis.w)) / s;
        const vh = @as(f32, @floatFromInt(vis.h)) / s;
        const first_x: f32 = if (across) @floor((vx - x0) / w) else 0;
        const first_y: f32 = if (down) @floor((vy - y0) / h) else 0;
        const nx: usize = if (across) @intFromFloat(@min(4000, @ceil(vw / w) + 1)) else 1;
        const ny: usize = if (down) @intFromFloat(@min(4000, @ceil(vh / h) + 1)) else 1;
        if (nx * ny > 40_000) return;
        // A repeated gradient is worked out once.
        var tile: ?zr.Surface = null;
        defer if (tile) |*t| t.deinit(p.r.gpa);
        if (l.image == .gradient and nx * ny > 1) {
            const d = p.deviceAt(.{ .x = 0, .y = 0, .w = w, .h = h }, 0, 0);
            if (d.w > 0 and d.h > 0 and d.w <= 4096 and d.h <= 4096) {
                tile = zr.Surface.init(p.r.gpa, @intCast(d.w), @intCast(d.h)) catch return;
                @memset(tile.?.pixels, 0);
                p.gradient(zr.Canvas.init(tile.?), l.image.gradient, tile.?.bounds(), .{ w, h }, g.current, alpha);
            }
        }
        for (0..ny) |j| for (0..nx) |i| {
            const at: list.Rect = .{ .x = x0 + (first_x + @as(f32, @floatFromInt(i))) * w, .y = y0 + (first_y + @as(f32, @floatFromInt(j))) * h, .w = w, .h = h };
            const d = p.device(at);
            if (img) |x| p.drawImage(x, d, alpha) else if (tile) |t| p.canvas.blit(d.x, d.y, t, t.bounds()) else p.gradient(p.canvas, l.image.gradient, d, .{ w, h }, g.current, alpha);
        };
    }

    const Tint = struct { p: *const Painter, current: Color, alpha: f32 };

    fn tinted(t: Tint, v: values.ColorValue) Color {
        var c = switch (v) {
            .rgba => |x| x,
            .current => t.current,
        };
        if (t.p.v.invert) c = darken(c, .back);
        c.a = @intFromFloat(@as(f32, @floatFromInt(c.a)) * std.math.clamp(t.alpha, 0, 1) + 0.5);
        return c;
    }

    /// Fill `d` with a gradient made for a box of `size` CSS pixels.
    fn gradient(p: *Painter, canvas: zr.Canvas, g: *const effects.Gradient, d: Rect, size: [2]f32, current: Color, alpha: f32) void {
        const r = d.intersect(canvas.clip).intersect(canvas.surface.bounds());
        if (r.isEmpty() or d.w <= 0 or d.h <= 0) return;
        var f: gradients.Fitted = undefined;
        f.init(g, size[0], size[1], Tint{ .p = p, .current = current, .alpha = alpha }, tinted);
        const kx = size[0] / @as(f32, @floatFromInt(d.w));
        const ky = size[1] / @as(f32, @floatFromInt(d.h));
        var hint: usize = 0;
        for (0..@intCast(r.h)) |j| {
            const y = r.y + @as(i32, @intCast(j));
            const row = canvas.surface.row(@intCast(y))[@intCast(r.x)..][0..@intCast(r.w)];
            const fy = (@as(f32, @floatFromInt(y - d.y)) + 0.5) * ky;
            for (row, 0..) |*o, i| {
                const x = r.x + @as(i32, @intCast(i));
                const fx = (@as(f32, @floatFromInt(x - d.x)) + 0.5) * kx;
                o.* = zr.color.over(f.ramp.look(f.along(fx, fy), &hint), o.*);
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

/// How far the content under clip `id` alone is scrolled or, for a sticky box, held back.
fn ownShift(l: *const list.List, id: u32, v: View, offsets: *const ScrollOffsets) [2]f32 {
    const c = &l.clips[id];
    // Scripts also scroll what only hides its overflow, so any box that clips may have an offset.
    if (c.node != dom.none) return offsets.get(c.node) orelse .{ 0, 0 };
    const s = c.sticky orelse return .{ 0, 0 };
    var top = v.y;
    var bottom = v.y + @as(f32, @floatFromInt(v.area.h)) / v.scale;
    var at = c.parent;
    while (at != 0) : (at = l.clips[at].parent) {
        const o = &l.clips[at];
        if (o.fixed) return .{ 0, 0 };
        if (o.node == dom.none or o.scroller == dom.none and !offsets.contains(o.node)) continue;
        const by = offsets.get(o.node) orelse [2]f32{ 0, 0 };
        top = o.rect.y + by[1];
        bottom = top + o.rect.h;
        break;
    }
    return .{ 0, -s.shift(top, bottom) };
}

/// The same for all the clips around `id` and the page.
fn chainShift(l: *const list.List, id: u32, v: View, offsets: *const ScrollOffsets) [2]f32 {
    var o: [2]f32 = .{ 0, 0 };
    var at = id;
    while (at != 0) : (at = l.clips[at].parent) {
        if (l.clips[at].fixed) return o;
        const s = ownShift(l, at, v, offsets);
        o[0] += s[0];
        o[1] += s[1];
    }
    return .{ o[0] + v.x, o[1] + v.y };
}

/// From places on the page, as an item under `clip` in `group` has them, to CSS pixels from
/// the view's corner.
pub fn toView(l: *const list.List, clip: u32, group: u32, v: View, offsets: *const ScrollOffsets) Matrix {
    // The nearest transform around; groups without one leave places alone.
    var g = group;
    while (g != 0 and l.groups[g].matrix == null) g = l.groups[g].parent;
    if (g == 0) {
        const o = chainShift(l, clip, v, offsets);
        return .{ 1, 0, 0, 1, -o[0], -o[1] };
    }
    var o: [2]f32 = .{ 0, 0 };
    var at = clip;
    while (at != 0 and at != l.groups[g].clip) : (at = l.clips[at].parent) {
        const s = ownShift(l, at, v, offsets);
        o[0] += s[0];
        o[1] += s[1];
    }
    const outer = toView(l, l.groups[g].clip, l.groups[g].parent, v, offsets);
    return effects.multiply(outer, effects.multiply(l.groups[g].matrix.?, .{ 1, 0, 0, 1, -o[0], -o[1] }));
}

/// Where a point of the view falls on the page for an item, or null when the item's clip
/// hides it there.
pub fn fromView(l: *const list.List, i: *const list.Item, v: View, offsets: *const ScrollOffsets, x: f32, y: f32) ?[2]f32 {
    const m = effects.invert(toView(l, i.clip, i.group, v, offsets)) orelse return null;
    if (i.clip != 0) {
        const c = &l.clips[i.clip];
        const q = effects.invert(toView(l, c.parent, i.group, v, offsets)) orelse return null;
        const at = effects.point(q, x, y);
        if (!c.fixed and !c.rect.contains(at[0], at[1])) return null;
    }
    return effects.point(m, x, y);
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
