//! Compiled for targets without an operating system, to show that the page engine needs none:
//! bytes in, pixels out.

const std = @import("std");
const core = @import("zbrowse_core");
const zr = @import("zraster");

pub const panic = std.debug.no_panic;

var heap: [1 << 20]u8 = undefined;

export fn zbrowse_draw(html: [*]const u8, len: usize, pixels: [*]u32, width: u32, height: u32) bool {
    draw(html[0..len], pixels[0 .. @as(usize, width) * height], width, height) catch return false;
    return true;
}

fn draw(html: []const u8, pixels: []u32, width: u32, height: u32) !void {
    var fba = std.heap.FixedBufferAllocator.init(&heap);
    const gpa = fba.allocator();
    const fonts = try core.text.Fonts.init(gpa);
    const p = try core.page.Page.init(gpa, fonts, "https://page.test/", html, null);
    p.giveImage("https://page.test/x.png", core.decode.decode(gpa, html) catch null);
    try p.layout(.{ .width = @floatFromInt(width) });
    var r: core.render.Renderer = .{ .gpa = gpa, .fonts = fonts, .pictures = p.pictures() };
    const s = try zr.Surface.fromSlice(pixels, width, height, width);
    r.draw(s, &p.display, .{ .area = s.bounds() }, &.empty, &.{});
}
