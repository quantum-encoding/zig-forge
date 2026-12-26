//! What zfont reads from a font, for tools/judge.py: dump FONT PX CUT OUT
//!
//! Text lines: "font UPM GLYPHS ASC DESC GAP", "c CODEPOINT GLYPH" for each that has one, and for
//! each glyph "g GLYPH ADVANCE BEARING" with " error NAME" or its points: " x,y,on;..." with a "|"
//! after each contour. With PX over 0 also "b GLYPH LEFT TOP WIDTH HEIGHT HEX" of its bitmap.

const std = @import("std");
const zfont = @import("zfont");

pub fn main(init: std.process.Init) !u8 {
    const gpa = std.heap.smp_allocator;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 5) return 2;
    const cut = std.meta.stringToEnum(zfont.raster.Cut, args[3]) orelse return 2;
    const cwd = std.Io.Dir.cwd();
    const data = try cwd.readFileAlloc(init.io, args[1], gpa, .limited(1 << 28));
    defer gpa.free(data);
    const px = try std.fmt.parseFloat(f32, args[2]);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    if (zfont.Font.init(data)) |f| {
        try w.print("font {d} {d} {d} {d} {d}\n", .{ f.units_per_em, f.num_glyphs, f.ascender, f.descender, f.line_gap });
        for (0..0x110000) |c| {
            const g = f.glyphIndex(@intCast(c));
            if (g != 0) try w.print("c {d} {d}\n", .{ c, g });
        }
        var o = try zfont.Outline.init(gpa);
        defer o.deinit(gpa);
        for (0..f.num_glyphs) |i| {
            const g: u16 = @intCast(i);
            try w.print("g {d} {d} {d}", .{ g, f.advance(g), f.leftSideBearing(g) });
            if (f.outline(g, &o)) {
                try w.writeByte(' ');
                var k: usize = 0;
                for (o.pointSlice(), 0..) |p, n| {
                    try w.print("{d},{d},{d}", .{ p.x, p.y, @intFromBool(p.on) });
                    const last = k < o.nc and o.contourEnds()[k] == n;
                    k += @intFromBool(last);
                    try w.writeByte(if (last) '|' else ';');
                }
            } else |e| try w.print(" error {s}", .{@errorName(e)});
            try w.writeByte('\n');
            if (px <= 0 or o.np == 0) continue;
            var b = zfont.raster.rasterizeCut(gpa, &o, px / @as(f32, @floatFromInt(f.units_per_em)), 0, cut) catch |e| {
                try w.print("b {d} error {s}\n", .{ g, @errorName(e) });
                continue;
            };
            defer b.deinit(gpa);
            try w.print("b {d} {d} {d} {d} {d} {x}\n", .{ g, b.left, b.top, b.width, b.height, b.data });
        }
    } else |e| try w.print("error {s}\n", .{@errorName(e)});
    try cwd.writeFile(init.io, .{ .sub_path = args[4], .data = out.written() });
    return 0;
}
