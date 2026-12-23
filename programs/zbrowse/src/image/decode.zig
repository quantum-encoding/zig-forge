//! Picture formats by their first bytes. PNG, JPEG, WebP and GIF (of the last two the first frame) are decoded
//! to pixels; SVG is read and drawn later, at the size it is shown.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zraster = @import("zraster");
const image = @import("image.zig");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const gif = @import("gif.zig");
const vector = @import("vector.zig");
const webp = @import("webp.zig");

pub const Format = enum { png, jpeg, gif, webp, svg };

pub fn formatOf(d: []const u8) ?Format {
    if (std.mem.startsWith(u8, d, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, d, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, d, "GIF87a") or std.mem.startsWith(u8, d, "GIF89a")) return .gif;
    if (webp.is(d)) return .webp;
    if (vector.looksLike(d)) return .svg;
    return null;
}

pub fn decode(gpa: Allocator, d: []const u8) image.Error!image.Image {
    return switch (formatOf(d) orelse return error.Unsupported) {
        .png => png.decode(gpa, d),
        .jpeg => jpeg.decode(gpa, d),
        .gif => gif.decode(gpa, d),
        .webp => webp.decode(gpa, d),
        .svg => {
            const v = try vector.Vector.create(gpa, d);
            errdefer v.destroy(gpa);
            const s = zraster.Surface.init(gpa, 1, 1) catch return error.OutOfMemory;
            @memset(s.pixels, 0);
            return .{ .surface = s, .vector = v };
        },
    };
}

test {
    _ = png;
    _ = jpeg;
    _ = gif;
    _ = vector;
    _ = webp;
}
