//! `zbrowse-shot`: draw a page from a file into a PNG, without a window or the network.

const std = @import("std");
const core = @import("zbrowse_core");
const zr = @import("zraster");
const png = @import("png");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: zbrowse-shot page.html out.png [width] [scale] [dark]\n", .{});
        std.process.exit(2);
    }
    const width: u32 = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 1000;
    const scale: f32 = if (args.len > 4) try std.fmt.parseFloat(f32, args[4]) else 1;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], gpa, .limited(32 << 20));
    defer gpa.free(bytes);
    const fonts = try core.text.Fonts.init(gpa);
    defer fonts.deinit();
    const p = try core.page.Page.init(gpa, fonts, "https://example.test/", bytes, null);
    defer p.deinit();
    try p.layout(.{ .width = @floatFromInt(width), .height = 800, .density = scale, .dark = args.len > 5 });
    const w: u32 = @intFromFloat(@as(f32, @floatFromInt(width)) * scale);
    const h: u32 = @intFromFloat(std.math.clamp(p.display.height * scale, 1, 12000));
    var s = try zr.Surface.init(gpa, w, h);
    defer s.deinit(gpa);
    var r: core.render.Renderer = .{ .gpa = gpa, .fonts = fonts, .pictures = p.pictures() };
    defer r.deinit();
    r.draw(s, &p.display, .{ .scale = scale, .area = s.bounds(), .invert = p.invert, .paper = if (p.options.dark) core.values.Color.hex(0x1c1b22) else core.values.Color.white }, &.empty, &.{});
    const rgb = try gpa.alloc(u8, @as(usize, w) * h * 3);
    defer gpa.free(rgb);
    for (s.pixels, 0..) |x, i| rgb[i * 3 ..][0..3].* = .{ zr.color.red(x), zr.color.green(x), zr.color.blue(x) };
    const out = try png.encodePng(gpa, rgb, w, h);
    defer gpa.free(out);
    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = out });
    std.debug.print("{s}: {d}x{d}, {d} nodes, {d} boxes, {d} items\n", .{ p.title, w, h, p.doc.nodes.items.len, p.tree.boxes.items.len, p.display.items.len });
}
