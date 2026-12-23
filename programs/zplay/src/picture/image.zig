//! What zbrowse's PNG and JPEG decoders ask of the file they share, without the browser's other
//! kinds of picture. The names are theirs.

const std = @import("std");
const zr = @import("zraster");

pub const Error = error{ OutOfMemory, BadImage, TooLarge, Unsupported };

/// Premultiplied pixels.
pub const Image = struct {
    surface: zr.Surface,

    pub fn deinit(i: *Image, gpa: std.mem.Allocator) void {
        i.surface.deinit(gpa);
    }
};

/// Check a header's dimensions before anything is allocated for them.
pub fn checkSize(w: u32, h: u32) Error!void {
    if (w == 0 or h == 0) return error.BadImage;
    if (w > 16384 or h > 16384 or @as(u64, w) * h > 40_000_000) return error.TooLarge;
}
