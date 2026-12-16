//! zfont: TrueType fonts for zigix's compositor and toolkit.
pub const truetype = @import("truetype.zig");
pub const static_check = @import("static_check");
pub const raster = @import("raster.zig");
pub const atlas = @import("atlas.zig");
pub const text = @import("text.zig");
pub const cache = @import("cache.zig");
/// Test support: assemble small fonts table by table.
pub const testfont = @import("testfont.zig");

pub const Font = truetype.Font;
pub const Outline = truetype.Outline;
pub const Bitmap = raster.Bitmap;
pub const Atlas = atlas.Atlas;
pub const Face = text.Face;
pub const GlyphCache = cache.GlyphCache;

test {
    _ = truetype;
    _ = raster;
    _ = atlas;
    _ = text;
    _ = cache;
}
