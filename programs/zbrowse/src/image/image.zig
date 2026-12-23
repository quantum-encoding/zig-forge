//! Decoded pictures.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const Vector = @import("vector.zig").Vector;

pub const limits = struct {
    /// Most pixels one picture may have, whatever its header claims: 40 megapixels.
    pub const max_pixels: u64 = 40_000_000;
    pub const max_side: u32 = 16384;
};

pub const Error = error{ OutOfMemory, BadImage, TooLarge, Unsupported };

/// Premultiplied pixels, ready to composite.
pub const Image = struct {
    /// The pixels; a single clear one for a drawing.
    surface: zr.Surface,
    /// An SVG drawing, which has no pixels until its size on screen is known.
    vector: ?*Vector = null,

    pub fn deinit(i: *Image, gpa: Allocator) void {
        i.surface.deinit(gpa);
        if (i.vector) |v| v.destroy(gpa);
    }

    /// Natural size in CSS pixels.
    pub fn size(i: *const Image) [2]f32 {
        if (i.vector) |v| return v.size;
        return .{ @floatFromInt(i.surface.width), @floatFromInt(i.surface.height) };
    }

    /// Whether nothing shows through it anywhere.
    pub fn isOpaque(i: *const Image) bool {
        if (i.vector != null) return false;
        for (0..i.surface.height) |y| for (i.surface.row(@intCast(y))) |p| if (p >> 24 != 255) return false;
        return true;
    }

    pub fn width(i: *const Image) u32 {
        return if (i.vector) |v| @intFromFloat(@ceil(v.size[0])) else i.surface.width;
    }
    pub fn height(i: *const Image) u32 {
        return if (i.vector) |v| @intFromFloat(@ceil(v.size[1])) else i.surface.height;
    }
};

/// Check a header's dimensions before anything is allocated for them.
pub fn checkSize(w: u32, h: u32) Error!void {
    if (w == 0 or h == 0) return error.BadImage;
    if (w > limits.max_side or h > limits.max_side) return error.TooLarge;
    if (@as(u64, w) * h > limits.max_pixels) return error.TooLarge;
}

/// Shrink by averaging every source pixel a target pixel covers. Bilinear sampling, which is
/// all the renderer has, skips pixels below half size and leaves text and lines ragged.
pub fn shrink(gpa: Allocator, src: zr.Surface, w: u32, h: u32) !zr.Surface {
    std.debug.assert(w > 0 and h > 0 and w <= src.width and h <= src.height);
    var out = try zr.Surface.init(gpa, w, h);
    errdefer out.deinit(gpa);
    // One pass across, into 16-bit rows summed down as they come.
    const sums = try gpa.alloc([4]f32, w);
    defer gpa.free(sums);
    const row = try gpa.alloc([4]f32, w);
    defer gpa.free(row);
    @memset(sums, @splat(0));
    const sx = @as(f32, @floatFromInt(src.width)) / @as(f32, @floatFromInt(w));
    const sy = @as(f32, @floatFromInt(src.height)) / @as(f32, @floatFromInt(h));
    var ty: u32 = 0;
    var edge = sy;
    var weight: f32 = 0;
    var y: u32 = 0;
    while (y < src.height and ty < h) : (y += 1) {
        shrinkRow(src.row(y), row, sx);
        const top: f32 = @floatFromInt(y);
        const last = y + 1 == src.height;
        if (top + 1 < edge and !last) {
            add(sums, row, 1);
            weight += 1;
            continue;
        }
        const part = if (last) 1 else edge - top;
        add(sums, row, part);
        weight += part;
        for (out.row(ty), sums) |*p, s| p.* = pack(s, weight);
        @memset(sums, @splat(0));
        weight = 1 - part;
        if (weight > 0) add(sums, row, weight);
        ty += 1;
        edge = @as(f32, @floatFromInt(ty + 1)) * sy;
    }
    return out;
}

fn add(sums: [][4]f32, row: []const [4]f32, k: f32) void {
    const v: @Vector(4, f32) = @splat(k);
    for (sums, row) |*s, r| s.* = @as(@Vector(4, f32), s.*) + @as(@Vector(4, f32), r) * v;
}

fn unpack(p: u32) @Vector(4, f32) {
    return .{ @floatFromInt(p >> 24), @floatFromInt((p >> 16) & 255), @floatFromInt((p >> 8) & 255), @floatFromInt(p & 255) };
}

fn pack(s: [4]f32, weight: f32) u32 {
    var out: u32 = 0;
    for (s) |c| out = out << 8 | @as(u32, @intFromFloat(std.math.clamp(c / weight + 0.5, 0, 255)));
    return out;
}

fn shrinkRow(src: []const u32, out: [][4]f32, sx: f32) void {
    const inv: @Vector(4, f32) = @splat(1 / sx);
    var x: usize = 0;
    var carry: @Vector(4, f32) = @splat(0);
    for (out, 0..) |*o, i| {
        const edge = @as(f32, @floatFromInt(i + 1)) * sx;
        var acc = carry;
        while (x < src.len and @as(f32, @floatFromInt(x + 1)) <= edge) : (x += 1) acc += unpack(src[x]);
        carry = @splat(0);
        const part = edge - @as(f32, @floatFromInt(x));
        if (x < src.len and part > 0) {
            const p = unpack(src[x]);
            acc += p * @as(@Vector(4, f32), @splat(part));
            carry = p * @as(@Vector(4, f32), @splat(1 - part));
            x += 1;
        }
        o.* = acc * inv;
    }
}

test "shrinking averages the pixels covered" {
    const a = std.testing.allocator;
    var s = try zr.Surface.init(a, 6, 4);
    defer s.deinit(a);
    for (0..4) |y| for (0..6) |x| s.set(@intCast(x), @intCast(y), if ((x + y) % 2 == 0) 0xffffffff else 0xff000000);
    var half = try shrink(a, s, 3, 2);
    defer half.deinit(a);
    for (half.pixels) |p| try std.testing.expectEqual(@as(u32, 0xff808080), p);
    // A flat picture stays flat at a size that does not divide it.
    @memset(s.pixels, 0xff336699);
    var odd = try shrink(a, s, 5, 3);
    defer odd.deinit(a);
    for (odd.pixels) |p| try std.testing.expectEqual(@as(u32, 0xff336699), p);
    var same = try shrink(a, s, 6, 4);
    defer same.deinit(a);
    try std.testing.expect(same.eql(s));
}
