//! Picture formats by their first bytes. PNG, JPEG and GIF (its first frame) are decoded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");
const gif = @import("gif.zig");

pub const Format = enum { png, jpeg, gif };

pub fn formatOf(d: []const u8) ?Format {
    if (std.mem.startsWith(u8, d, "\x89PNG\r\n\x1a\n")) return .png;
    if (std.mem.startsWith(u8, d, "\xff\xd8\xff")) return .jpeg;
    if (std.mem.startsWith(u8, d, "GIF87a") or std.mem.startsWith(u8, d, "GIF89a")) return .gif;
    return null;
}

pub fn decode(gpa: Allocator, d: []const u8) image.Error!image.Image {
    return switch (formatOf(d) orelse return error.Unsupported) {
        .png => png.decode(gpa, d),
        .jpeg => jpeg.decode(gpa, d),
        .gif => gif.decode(gpa, d),
    };
}

test {
    _ = png;
    _ = jpeg;
    _ = gif;
}
