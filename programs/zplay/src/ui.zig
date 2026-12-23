//! What lies flat over the picture: rounded panels, shadows and text, as one list of quads. The
//! GPU draws the list in one call. Positions are frame pixels.

const std = @import("std");
const zfont = @import("zfont");

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn has(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and y >= r.y and x < r.x + r.w and y < r.y + r.h;
    }
    pub fn inset(r: Rect, d: f32) Rect {
        return .{ .x = r.x + d, .y = r.y + d, .w = @max(0, r.w - 2 * d), .h = @max(0, r.h - 2 * d) };
    }
};

/// 64 bytes, shared with the shaders.
pub const Quad = extern struct {
    /// Left, top, right, bottom.
    box: [4]f32,
    /// Where in the glyph atlas (`kind` 1) or on the sheet (`kind` 2), in its pixels.
    uv: [4]f32 = .{ 0, 0, 0, 0 },
    /// 0xAArrggbb at the top and at the bottom.
    top: u32,
    bottom: u32,
    /// Corner radius; width of a ring instead of a filled shape; blur of the edge.
    radius: f32 = 0,
    ring: f32 = 0,
    soft: f32 = 0,
    kind: u32 = 0,
    _: [2]u32 = .{ 0, 0 },
};

pub const Font = enum(u8) { display, text, bold };
pub const atlas_size = 1024;
pub const atlas_pages = 2;

pub const Align = enum { left, center, right };

pub const Fonts = struct {
    fonts: [3]zfont.Font,
    cache: zfont.GlyphCache,

    pub fn init(gpa: std.mem.Allocator, display: []const u8, text: []const u8, bold: []const u8) !Fonts {
        return .{ .fonts = .{ try .init(display), try .init(text), try .init(bold) }, .cache = try .init(gpa, atlas_size, atlas_pages) };
    }
    pub fn deinit(f: *Fonts) void {
        f.cache.deinit();
    }
    pub fn face(f: *const Fonts, k: Font, px: f32) zfont.text.Face {
        return .{ .font = &f.fonts[@intFromEnum(k)], .px = px };
    }
    pub fn width(f: *const Fonts, k: Font, px: f32, s: []const u8) f32 {
        return zfont.text.measure(f.face(k, px), s);
    }
};

/// Pictures of a program's own, such as icons and portraits, on one page.
pub const Sheet = struct {
    w: u32,
    h: u32,
    /// 0xAARRGGBB, not premultiplied.
    pixels: []u32,
    /// Count up after changing pixels, so that the GPU's copy follows.
    version: u32 = 1,

    pub fn init(gpa: std.mem.Allocator, w: u32, h: u32) !Sheet {
        const pixels = try gpa.alloc(u32, @as(usize, w) * h);
        @memset(pixels, 0);
        return .{ .w = w, .h = h, .pixels = pixels };
    }
    pub fn deinit(s: *Sheet, gpa: std.mem.Allocator) void {
        gpa.free(s.pixels);
    }
};

pub const Ui = struct {
    fonts: *Fonts,
    sheet: ?*const Sheet = null,
    quads: []Quad,
    n: usize = 0,
    dropped: usize = 0,
    /// Multiplies every colour's strength; for fading a group.
    alpha: f32 = 1,

    pub fn init(gpa: std.mem.Allocator, fonts: *Fonts, max: usize) !Ui {
        return .{ .fonts = fonts, .quads = try gpa.alloc(Quad, max) };
    }
    pub fn deinit(u: *Ui, gpa: std.mem.Allocator) void {
        gpa.free(u.quads);
    }
    pub fn begin(u: *Ui) void {
        u.n = 0;
        u.dropped = 0;
        u.alpha = 1;
    }

    fn put(u: *Ui, q: Quad) void {
        if (u.n == u.quads.len) {
            u.dropped += 1;
            return;
        }
        u.quads[u.n] = q;
        u.quads[u.n].top = u.fade(q.top);
        u.quads[u.n].bottom = u.fade(q.bottom);
        u.n += 1;
    }
    fn fade(u: *const Ui, c: u32) u32 {
        const a: f32 = @floatFromInt(c >> 24);
        return @as(u32, @intFromFloat(a * std.math.clamp(u.alpha, 0, 1))) << 24 | (c & 0xffffff);
    }

    pub fn panel(u: *Ui, r: Rect, radius: f32, color: u32) void {
        u.gradient(r, radius, color, color);
    }
    pub fn gradient(u: *Ui, r: Rect, radius: f32, top: u32, bottom: u32) void {
        u.put(.{ .box = .{ r.x, r.y, r.x + r.w, r.y + r.h }, .top = top, .bottom = bottom, .radius = @min(radius, @min(r.w, r.h) / 2) });
    }
    pub fn ring(u: *Ui, r: Rect, radius: f32, width: f32, color: u32) void {
        u.put(.{ .box = .{ r.x, r.y, r.x + r.w, r.y + r.h }, .top = color, .bottom = color, .radius = @min(radius, @min(r.w, r.h) / 2), .ring = width });
    }
    /// A blurred shape: a shadow under a panel, or a glow round a light.
    pub fn blur(u: *Ui, r: Rect, radius: f32, soft: f32, color: u32) void {
        u.put(.{ .box = .{ r.x - soft, r.y - soft, r.x + r.w + soft, r.y + r.h + soft }, .top = color, .bottom = color, .radius = radius, .soft = soft });
    }
    pub fn dot(u: *Ui, x: f32, y: f32, r: f32, color: u32) void {
        u.panel(.{ .x = x - r, .y = y - r, .w = 2 * r, .h = 2 * r }, r, color);
    }

    /// Part of the sheet, smoothly scaled, with round corners. Its colours are multiplied by `tint`.
    /// Under half size it loses detail, so keep pictures near the size they are shown at.
    pub fn picture(u: *Ui, r: Rect, from: Rect, radius: f32, tint: u32) void {
        u.put(.{ .box = .{ r.x, r.y, r.x + r.w, r.y + r.h }, .uv = .{ from.x, from.y, from.x + from.w, from.y + from.h }, .top = tint, .bottom = tint, .radius = @min(radius, @min(r.w, r.h) / 2), .kind = 2 });
    }

    /// Text with its baseline at y. Returns its width.
    pub fn text(u: *Ui, k: Font, px: f32, x: f32, y: f32, how: Align, color: u32, s: []const u8) f32 {
        const face = u.fonts.face(k, px);
        const w = zfont.text.measure(face, s);
        const start = switch (how) {
            .left => x,
            .center => x - w / 2,
            .right => x - w,
        };
        var out: [256]zfont.text.Positioned = undefined;
        const l = zfont.text.layout(face, s, start, &out);
        const by: i32 = @intFromFloat(@round(y));
        for (out[0..l.n]) |g| {
            const e = u.fonts.cache.glyph(@intFromEnum(k), face, g.glyph, g.subpx) catch continue;
            if (e.w == 0) continue;
            const gx: f32 = @floatFromInt(g.x + e.left);
            const gy: f32 = @floatFromInt(by + e.top);
            const ux: f32 = @floatFromInt(e.x);
            const uy: f32 = @floatFromInt(@as(u32, e.y) + @as(u32, e.page) * atlas_size);
            const gw: f32 = @floatFromInt(e.w);
            const gh: f32 = @floatFromInt(e.h);
            u.put(.{ .box = .{ gx, gy, gx + gw, gy + gh }, .uv = .{ ux, uy, ux + gw, uy + gh }, .top = color, .bottom = color, .kind = 1 });
        }
        return w;
    }

    /// Text broken at spaces to `width`. `y` is the first baseline; returns the height used.
    /// With no colour strength it only measures.
    pub fn wrapped(u: *Ui, k: Font, px: f32, x: f32, y: f32, width: f32, leading: f32, color: u32, s: []const u8) f32 {
        var lines: [24]zfont.text.Line = undefined;
        const n = zfont.text.wrap(u.fonts.face(k, px), s, width, &lines);
        if (color >> 24 != 0) for (lines[0..n], 0..) |l, i| {
            _ = u.text(k, px, x, y + leading * @as(f32, @floatFromInt(i)), .left, color, s[l.start..l.end]);
        };
        return leading * @as(f32, @floatFromInt(n));
    }
};
