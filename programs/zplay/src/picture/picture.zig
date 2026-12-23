//! The two picture formats a glTF file may hold. The build puts zbrowse's decoders beside this.

const std = @import("std");
const image = @import("image.zig");
const png = @import("png.zig");
const jpeg = @import("jpeg.zig");

pub fn decode(gpa: std.mem.Allocator, d: []const u8) image.Error!image.Image {
    if (std.mem.startsWith(u8, d, "\x89PNG\r\n\x1a\n")) return png.decode(gpa, d);
    if (std.mem.startsWith(u8, d, "\xff\xd8\xff")) return jpeg.decode(gpa, d);
    return error.Unsupported;
}
