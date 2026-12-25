//! Shaped text on a zraster canvas, with zfont's outlines and glyph cache.
//!
//! zfont reads and rasterizes glyphs, zraster blends them; this file only carries positions from
//! one to the other. Text is shaped in 26.6 fixed point at the pixel size and drawn with
//! quarter-pixel pens, as zfont's own layout does. TrueType outlines only: zfont refuses CFF.
const std = @import("std");
const shape = @import("zig_shape");
const zfont = @import("zfont");
const zr = @import("zraster");

/// A font as both libraries see it. Borrows the font's bytes, and must not move while a
/// `Font` made from it is in use.
pub const Face = struct {
    /// Names the font in the glyph cache.
    id: u16,
    layout: shape.Face,
    glyphs: zfont.Font,

    pub fn init(id: u16, bytes: []const u8) !Face {
        return .{ .id = id, .layout = try shape.Face.init(bytes, 0), .glyphs = try zfont.Font.init(bytes) };
    }

    /// The face at `px` pixels per em, positions in 1/64 pixel.
    pub fn at(f: *const Face, px: f32) shape.Font {
        var font: shape.Font = .init(&f.layout);
        font.x_scale = @intFromFloat(@round(std.math.clamp(px, 0, 16384) * 64));
        font.y_scale = font.x_scale;
        return font;
    }
};

/// Width of a shaped run in 1/64 pixel.
pub fn width(b: *shape.Buffer) i32 {
    var w: i32 = 0;
    for (b.positions()) |p| w +|= p.x_advance;
    return w;
}

/// Draw a shaped horizontal run with its left end at `x` (1/64 pixel) and its baseline at row
/// `y`. Returns the pen after it.
pub fn run(
    canvas: zr.Canvas,
    cache: *zfont.GlyphCache,
    face: *const Face,
    px: f32,
    b: *shape.Buffer,
    x: i32,
    y: i32,
    ink: zr.Pixel,
) !i32 {
    var pen = x;
    const at: zfont.Face = .{ .font = &face.glyphs, .px = px };
    for (b.text(), b.positions()) |g, p| {
        defer pen +|= p.x_advance;
        const gid = std.math.cast(u16, g.glyph) orelse continue;
        // To the nearest quarter pixel across, whole pixel down.
        const q = (pen +| p.x_offset +| 8) >> 4;
        const row = y -| ((p.y_offset +| 32) >> 6);
        const e = try cache.glyph(face.id, at, gid, @intCast(q & 3));
        if (e.w == 0 or e.h == 0) continue;
        const page = cache.atlas.pageData(e.page);
        const stride: u32 = cache.atlas.page_size;
        canvas.mask((q >> 2) +| e.left, row +| e.top, .{
            .data = page[@as(usize, e.y) * stride + e.x ..],
            .width = e.w,
            .height = e.h,
            .stride = stride,
        }, ink);
    }
    return pen;
}

/// Which face to use for a script, and in which language to shape it. Grapheme clusters the
/// face lacks a character of go to `fallback`, if that one has them.
pub const Choice = struct { face: *const Face, fallback: ?*const Face = null, language: []const u8 = "" };

const Piece = struct { item: shape.paragraph.Item, face: *const Face, language: []const u8 };

fn covers(f: *const Face, cluster: []const u32) bool {
    for (cluster) |cp| {
        // Joiners and their like need no glyph.
        if (f.layout.cmap.glyph(cp) == null and !shape.isDefaultIgnorable(cp)) return false;
    }
    return true;
}

/// Split items where the face changes.
fn pieces(gpa: std.mem.Allocator, items: []const shape.paragraph.Item, choose: *const fn (shape.Script) Choice, text: []const u32) ![]Piece {
    var list: std.ArrayList(Piece) = .empty;
    errdefer list.deinit(gpa);
    for (items) |i| {
        const c = choose(i.script);
        var clusters: shape.segment.Graphemes = .{ .text = text[i.start..i.end] };
        var from: usize = 0;
        while (clusters.next()) |to| : (from = to) {
            const cluster = clusters.text[from..to];
            const face = if (c.fallback != null and !covers(c.face, cluster) and covers(c.fallback.?, cluster)) c.fallback.? else c.face;
            if (from > 0 and list.items[list.items.len - 1].face == face) {
                list.items[list.items.len - 1].item.end = i.start + to;
                continue;
            }
            var item = i;
            item.start = i.start + from;
            item.end = i.start + to;
            try list.append(gpa, .{ .item = item, .face = face, .language = c.language });
        }
    }
    return list.toOwnedSlice(gpa);
}

/// Shape and draw one line of text in any mix of scripts and directions. `x` is where the line
/// starts: its left end, or its right end when the paragraph runs right to left. Returns the
/// line's width in 1/64 pixel.
///
/// This builds a plan per run and is meant for labels and samples; an application should keep
/// its plans.
pub fn line(
    gpa: std.mem.Allocator,
    canvas: zr.Canvas,
    cache: *zfont.GlyphCache,
    choose: *const fn (shape.Script) Choice,
    px: f32,
    text: []const u32,
    direction: shape.bidi.Direction,
    x: i32,
    y: i32,
    ink: zr.Pixel,
) !i32 {
    var items = try shape.paragraph.itemize(gpa, text, direction);
    defer items.deinit(gpa);
    const parts = try pieces(gpa, items.items, choose, text);
    defer gpa.free(parts);
    shape.bidi.reorder(Piece, parts, struct {
        fn level(p: Piece) u8 {
            return p.item.level;
        }
    }.level);
    const buffers = try gpa.alloc(shape.Buffer, parts.len);
    defer gpa.free(buffers);
    var made: usize = 0;
    defer for (buffers[0..made]) |*b| b.deinit();
    var total: i32 = 0;
    for (parts) |p| {
        const i = p.item;
        const font = p.face.at(px);
        var plan: shape.Plan = try .init(gpa, &p.face.layout, .{
            .script = i.script,
            .direction = if (i.rtl()) .rtl else .ltr,
            .language = p.language,
        }, &.{}, &.{});
        defer plan.deinit();
        const b = &buffers[made];
        b.* = .init(gpa);
        made += 1;
        for (text[i.start..i.end], i.start..) |cp, k| try b.add(cp, @intCast(k));
        b.setContext(text, i.start, i.end);
        shape.shape(&plan, &font, b) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.TooComplex => {}, // the glyphs so far are still worth drawing
        };
        total +|= width(b);
    }
    var pen = if (items.level & 1 == 1) x -| total else x;
    for (parts, buffers) |p, *b| pen = try run(canvas, cache, p.face, px, b, pen, y, ink);
    return total;
}
