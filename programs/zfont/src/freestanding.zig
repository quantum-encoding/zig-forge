//! Root for the freestanding compile check (`zig build freestanding`): every public operation
//! is called with runtime values from an exported function, so its code is generated for
//! x86_64-freestanding and aarch64-freestanding. The bundled fonts' compile-time check runs here
//! too.

const std = @import("std");
const zfont = @import("zfont");
const bundled = @import("bundled");

const Args = struct {
    alloc: std.mem.Allocator,
    data: []const u8,
    cp: u21,
    gid: u16,
    px: f32,
    off: f32,
    bytes: []const u8,
    lines: []zfont.text.Line,
    out: []zfont.text.Positioned,
};

export fn zfont_freestanding_check(ptr: *anyopaque) void {
    const a: *Args = @ptrCast(@alignCast(ptr));
    const data = if (a.data.len == 0) bundled.inter_regular else a.data;
    _ = zfont.static_check.require(bundled.jetbrains_mono_regular) catch {};
    const f = zfont.Font.init(data) catch return;
    _ = f.glyphIndex(a.cp);
    _ = f.advance(a.gid);
    _ = f.leftSideBearing(a.gid);
    _ = f.kerning(a.gid, a.gid);
    _ = f.glyphData(a.gid) catch {};
    var o = zfont.Outline.init(a.alloc) catch return;
    defer o.deinit(a.alloc);
    f.outline(a.gid, &o) catch {};
    _ = o.bounds();
    var b = zfont.raster.rasterize(a.alloc, &o, a.px, a.off) catch return;
    b.deinit(a.alloc);
    const face = zfont.Face{ .font = &f, .px = a.px };
    _ = zfont.text.layout(face, a.bytes, a.off, a.out);
    _ = zfont.text.measure(face, a.bytes);
    _ = zfont.text.wrap(face, a.bytes, a.px, a.lines);
    _ = zfont.text.cellWidth(a.cp);
    var it = zfont.text.Utf8.init(a.bytes);
    while (it.next()) |_| {}
    _ = face.ascent() + face.descent() + face.lineHeight();
    var cache = zfont.GlyphCache.init(a.alloc, 256, 2) catch return;
    defer cache.deinit();
    const e = cache.glyph(0, face, a.gid, @truncate(a.gid)) catch return;
    _ = cache.atlas.pageData(e.page);
}
