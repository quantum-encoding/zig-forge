//! Rendered glyphs on demand: look a glyph up in the atlas, rasterize it on a miss.

const std = @import("std");
const tt = @import("truetype.zig");
const raster = @import("raster.zig");
const atlas_mod = @import("atlas.zig");
const text = @import("text.zig");

pub const GlyphCache = struct {
    allocator: std.mem.Allocator,
    atlas: atlas_mod.Atlas,
    outline: tt.Outline,
    /// How curves are drawn. To be set before the first glyph: it is not in the key.
    cut: raster.Cut = .coarse,
    /// Glyphs rasterized: the miss count, for tests.
    rasterized: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, page_size: u16, max_pages: u16) !GlyphCache {
        return .{
            .allocator = allocator,
            .atlas = atlas_mod.Atlas.init(allocator, page_size, max_pages),
            .outline = try tt.Outline.init(allocator),
        };
    }

    pub fn deinit(self: *GlyphCache) void {
        self.atlas.deinit();
        self.outline.deinit(self.allocator);
        self.* = undefined;
    }

    /// Glyph `gid` of `face`, at quarter-pixel offset `subpx`. `font_id` names the font in the
    /// cache key. A glyph the font cannot outline is stored empty, so it is not retried.
    pub fn glyph(self: *GlyphCache, font_id: u16, face: text.Face, gid: u16, subpx: u2) !atlas_mod.Entry {
        // Without a size there is nothing to draw, and above 2^25 pixels a font unit is too large to.
        const size: u32 = if (face.px > 0) @intFromFloat(@min(face.px * 64, 1 << 31)) else 0;
        const key = atlas_mod.Key{ .font = font_id, .glyph = gid, .size = size, .subpx = subpx };
        if (self.atlas.get(key)) |e| return e;
        self.rasterized += 1;
        var b: raster.Bitmap = .{};
        defer b.deinit(self.allocator);
        if (face.font.outline(gid, &self.outline)) {
            b = raster.rasterizeCut(self.allocator, &self.outline, face.scale(), @as(f32, @floatFromInt(subpx)) / 4, self.cut) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.TooLarge, error.BadScale => .{},
            };
        } else |_| {}
        return self.atlas.put(key, b) catch |e| switch (e) {
            error.GlyphTooLarge => self.atlas.put(key, .{}),
            else => e,
        };
    }
};

const testing = std.testing;

test "a glyph is rasterized once per key, then served from the atlas" {
    const b = @import("bundled");
    const f = try tt.Font.init(b.inter_regular);
    var c = try GlyphCache.init(testing.allocator, 256, 2);
    defer c.deinit();
    const face = text.Face{ .font = &f, .px = 16 };
    const g = f.glyphIndex('g');
    const e = try c.glyph(0, face, g, 0);
    try testing.expect(e.w > 4 and e.h > 8);
    try testing.expect(e.top < 0); // the glyph rises above the baseline
    try testing.expectEqual(e, try c.glyph(0, face, g, 0));
    try testing.expectEqual(@as(u64, 1), c.rasterized);
    _ = try c.glyph(0, face, g, 2);
    _ = try c.glyph(0, .{ .font = &f, .px = 17 }, g, 0);
    _ = try c.glyph(1, face, g, 0);
    try testing.expectEqual(@as(u64, 4), c.rasterized);
    const space = try c.glyph(0, face, f.glyphIndex(' '), 0);
    try testing.expectEqual(@as(u16, 0), space.w);
}
