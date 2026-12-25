//! What every format shares: pictures, limits, errors.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// `Damaged`: the data breaks its format or stops too early. `Unsupported`: a valid kind of file
/// that this library does not read. `TooLarge`: a limit of the caller's was reached.
pub const Error = error{ OutOfMemory, Damaged, TooLarge, Unsupported };

pub const Limits = struct {
    max_side: u32 = 65535,
    /// Pixels in one picture or canvas.
    max_pixels: u64 = 40_000_000,
    max_frames: u32 = 10_000,
    /// Canvas pixels over all the frames of an animation.
    max_animation_pixels: u64 = 4_000_000_000,
    /// Bytes held at any one time, the returned picture included.
    max_memory: usize = 1 << 30,
    /// Bytes of a colour profile, decompressed.
    max_profile: usize = 4 << 20,

    pub fn check(l: Limits, w: u64, h: u64) Error!void {
        if (w == 0 or h == 0) return error.Damaged;
        // The encoders and the arithmetic below them count in 31 bits.
        if (w > @min(l.max_side, 1 << 24) or h > @min(l.max_side, 1 << 24)) return error.TooLarge;
        if (w * h > @min(l.max_pixels, 1 << 40)) return error.TooLarge;
        if (w * h > std.math.maxInt(usize) / 8) return error.TooLarge;
    }
};

pub const Damage = enum {
    /// `error.Damaged`.
    refuse,
    /// Give what could be read, with `complete` false, once some of the picture was there.
    keep,
};

/// EXIF orientation: how the stored picture is to be turned for showing.
pub const Orientation = enum(u4) {
    normal = 1,
    mirror = 2,
    rotate180 = 3,
    flip = 4,
    /// Mirrored along the top-left to bottom-right diagonal.
    transpose = 5,
    rotate90 = 6,
    transverse = 7,
    rotate270 = 8,

    pub fn swapsSides(o: Orientation) bool {
        return @intFromEnum(o) >= 5;
    }

    /// Which stored pixel is shown at `x`, `y`, for a stored picture of `w` by `h`.
    fn source(o: Orientation, x: usize, y: usize, w: usize, h: usize) [2]usize {
        return switch (o) {
            .normal => .{ x, y },
            .mirror => .{ w - 1 - x, y },
            .rotate180 => .{ w - 1 - x, h - 1 - y },
            .flip => .{ x, h - 1 - y },
            .transpose => .{ y, x },
            .rotate90 => .{ y, h - 1 - x },
            .transverse => .{ w - 1 - y, h - 1 - x },
            .rotate270 => .{ w - 1 - y, x },
        };
    }

    /// This, and after it `b`.
    pub fn then(o: Orientation, b: Orientation) Orientation {
        // Two pixels of a square tell the eight apart.
        for (1..9) |i| {
            const c: Orientation = @enumFromInt(i);
            const same = for ([2][2]usize{ .{ 0, 0 }, .{ 1, 0 } }) |at| {
                const m = b.source(at[0], at[1], 3, 3);
                if (!std.meta.eql(o.source(m[0], m[1], 3, 3), c.source(at[0], at[1], 3, 3))) break false;
            } else true;
            if (same) return c;
        }
        unreachable;
    }
};

pub const Color = enum {
    /// No profile in the file, or one that is sRGB in all but name: the values are the file's own.
    untagged,
    /// Converted to sRGB from the file's profile.
    converted,
    /// The file has a profile that could not be used; the values are the file's own.
    ignored,
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// Red, green, blue, alpha: a byte each, alpha not multiplied in, no gap between rows.
    pixels: []u8,
    color: Color = .untagged,
    /// False when the file was damaged and only part of the picture could be read.
    complete: bool = true,

    pub fn init(gpa: Allocator, w: u32, h: u32) Error!Image {
        const p = try gpa.alloc(u8, @as(usize, w) * h * 4);
        @memset(p, 0);
        return .{ .width = w, .height = h, .pixels = p };
    }

    pub fn deinit(i: *Image, gpa: Allocator) void {
        gpa.free(i.pixels);
        i.* = undefined;
    }

    pub fn row(i: Image, y: usize) []u8 {
        const n = @as(usize, i.width) * 4;
        return i.pixels[y * n ..][0..n];
    }

    pub fn isOpaque(i: Image) bool {
        var k: usize = 3;
        while (k < i.pixels.len) : (k += 4) if (i.pixels[k] != 255) return false;
        return true;
    }

    /// 0xAARRGGBB with alpha multiplied in and rounded, `stride` pixels a row: what a compositor
    /// wants.
    pub fn toPremultipliedArgb(i: Image, out: []u32, stride: usize) void {
        std.debug.assert(stride >= i.width and out.len >= stride * (i.height - 1) + i.width);
        for (0..i.height) |y| {
            const from = i.row(y);
            for (out[y * stride ..][0..i.width], 0..) |*o, x| {
                const p = from[x * 4 ..][0..4];
                const a: u32 = p[3];
                o.* = a << 24 | div255(p[0] * a) << 16 | div255(p[1] * a) << 8 | div255(p[2] * a);
            }
        }
    }

    /// Keep only a rectangle: left, top, width, height.
    pub fn crop(i: *Image, gpa: Allocator, r: [4]u32) Error!void {
        std.debug.assert(r[2] > 0 and r[3] > 0 and r[0] + r[2] <= i.width and r[1] + r[3] <= i.height);
        const n = @as(usize, r[2]) * 4;
        const out = try gpa.alloc(u8, n * r[3]);
        for (0..r[3]) |y| @memcpy(out[y * n ..][0..n], i.row(r[1] + y)[@as(usize, r[0]) * 4 ..][0..n]);
        gpa.free(i.pixels);
        i.* = .{ .width = r[2], .height = r[3], .pixels = out, .color = i.color, .complete = i.complete };
    }

    /// Turn the picture, giving back the old pixels.
    pub fn turn(i: *Image, gpa: Allocator, o: Orientation) Error!void {
        if (o == .normal) return;
        const w: usize = i.width;
        const h: usize = i.height;
        const nw = if (o.swapsSides()) h else w;
        const nh = if (o.swapsSides()) w else h;
        const out = try gpa.alloc(u8, i.pixels.len);
        for (0..nh) |y| for (0..nw) |x| {
            const sx, const sy = o.source(x, y, w, h);
            out[(y * nw + x) * 4 ..][0..4].* = i.pixels[(sy * w + sx) * 4 ..][0..4].*;
        };
        gpa.free(i.pixels);
        i.pixels = out;
        i.width = @intCast(nw);
        i.height = @intCast(nh);
    }
};

pub fn div255(v: u32) u32 {
    return (v + 128 + ((v + 128) >> 8)) >> 8;
}

/// What a format's decoder is given.
pub const Context = struct {
    gpa: Allocator,
    limits: Limits,
    damage: Damage,

    /// In a damaged place: go on with what there is, or stop.
    pub fn damaged(c: Context) Error!void {
        if (c.damage == .refuse) return error.Damaged;
    }
};

/// What a format's decoder gives: samples as stored, and what is needed to show them.
pub const Raw = struct {
    image: Image,
    space: Space = .rgb,
    orientation: Orientation = .normal,
    /// The part to be shown, before turning.
    crop: ?[4]u32 = null,
    /// An ICC profile, owned.
    icc: ?[]u8 = null,
    /// Colour described by numbers and not by a profile.
    described: ?Described = null,

    pub const Space = enum {
        rgb,
        /// Red, green and blue are the same.
        gray,
        /// The four bytes are cyan, magenta, yellow and black, 255 for no ink.
        cmyk,
    };

    /// Primaries and gamma, as in PNG's cHRM and gAMA.
    pub const Described = struct {
        /// The exponent that encoded the samples (0.45455 for the usual 2.2).
        gamma: f64,
        /// White, red, green and blue, x then y.
        primaries: ?[4][2]f64,
    };

    pub fn deinit(r: *Raw, gpa: Allocator) void {
        r.image.deinit(gpa);
        if (r.icc) |p| gpa.free(p);
        r.* = undefined;
    }
};

pub const Format = enum { png, jpeg, gif, webp, avif };

pub const Info = struct {
    format: Format,
    /// As stored, before any turning.
    width: u32,
    height: u32,
    orientation: Orientation = .normal,
    /// Frames an animation says or shows that it has; 1 for a still picture.
    frames: u32 = 1,
    has_profile: bool = false,
};

/// One finished frame of an animation.
pub const Frame = struct {
    /// The whole canvas, as in `Image.pixels`. Valid until the next call.
    pixels: []const u8,
    delay_ms: u32,
};

/// An allocator that stops at a number of bytes, and says that it did. Memory taken through it
/// is freed through it or through the allocator behind it.
pub const Budget = struct {
    child: Allocator,
    left: usize,
    exceeded: bool = false,

    pub fn allocator(b: *Budget) Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    /// The right name for a failed allocation.
    pub fn explain(b: *const Budget, e: Error) Error {
        return if (e == error.OutOfMemory and b.exceeded) error.TooLarge else e;
    }

    fn take(b: *Budget, n: usize) bool {
        if (n > b.left) {
            b.exceeded = true;
            return false;
        }
        b.left -= n;
        return true;
    }

    fn alloc(p: *anyopaque, n: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(p));
        if (!b.take(n)) return null;
        return b.child.rawAlloc(n, a, ra) orelse {
            b.left += n;
            return null;
        };
    }

    fn resize(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const b: *Budget = @ptrCast(@alignCast(p));
        if (n > m.len and !b.take(n - m.len)) return false;
        const ok = b.child.rawResize(m, a, n, ra);
        if (ok and n < m.len) b.left += m.len - n;
        if (!ok and n > m.len) b.left += n - m.len;
        return ok;
    }

    fn remap(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const b: *Budget = @ptrCast(@alignCast(p));
        if (n > m.len and !b.take(n - m.len)) return null;
        const got = b.child.rawRemap(m, a, n, ra);
        if (got != null and n < m.len) b.left += m.len - n;
        if (got == null and n > m.len) b.left += n - m.len;
        return got;
    }

    fn free(p: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const b: *Budget = @ptrCast(@alignCast(p));
        b.child.rawFree(m, a, ra);
        b.left += m.len;
    }
};

/// A pixel over another, neither with its alpha multiplied in, as the APNG specification's
/// sample code does it.
pub fn over(dst: *[4]u8, src: [4]u8) void {
    if (src[3] == 0) return;
    if (src[3] == 255 or dst[3] == 0) {
        dst.* = src;
        return;
    }
    const u = @as(u32, src[3]) * 255;
    const v = (255 - @as(u32, src[3])) * dst[3];
    const all = u + v;
    for (dst[0..3], src[0..3]) |*d, s| d.* = @intCast((s * u + d.* * v) / all);
    dst[3] = @intCast(all / 255);
}
