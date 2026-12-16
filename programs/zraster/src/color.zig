//! Pixels: premultiplied ARGB8888 stored as a little-endian `u32` (memory order B, G, R, A,
//! matching `B8G8R8A8_UNORM`). Blending is in sRGB (gamma-encoded) space.
//!
//! Every division by 255 rounds to nearest through `div255`, the exact form GUI_SPEC §3.4
//! fixes, so the scalar and `@Vector` paths agree bit for bit.

const std = @import("std");

/// Premultiplied ARGB8888: `a << 24 | r << 16 | g << 8 | b`, each colour channel ≤ alpha.
pub const Pixel = u32;

pub const transparent: Pixel = 0;

/// `round(x / 255)` for `x` in [0, 255 * 255], exactly.
pub inline fn div255(x: u32) u32 {
    return (x + 128 + ((x + 128) >> 8)) >> 8;
}

pub inline fn alpha(p: Pixel) u8 {
    return @truncate(p >> 24);
}
pub inline fn red(p: Pixel) u8 {
    return @truncate(p >> 16);
}
pub inline fn green(p: Pixel) u8 {
    return @truncate(p >> 8);
}
pub inline fn blue(p: Pixel) u8 {
    return @truncate(p);
}

pub inline fn pack(a: u8, r: u8, g: u8, b: u8) Pixel {
    return @as(u32, a) << 24 | @as(u32, r) << 16 | @as(u32, g) << 8 | b;
}

/// Premultiply a straight-alpha colour.
pub fn premultiply(r: u8, g: u8, b: u8, a: u8) Pixel {
    return pack(a, @intCast(div255(@as(u32, r) * a)), @intCast(div255(@as(u32, g) * a)), @intCast(div255(@as(u32, b) * a)));
}

/// An opaque colour from `0xRRGGBB`.
pub fn rgb(hex: u24) Pixel {
    return 0xff00_0000 | @as(u32, hex);
}

/// `0xRRGGBB` at straight alpha `a`, premultiplied.
pub fn rgba(hex: u24, a: u8) Pixel {
    return premultiply(@truncate(hex >> 16), @truncate(hex >> 8), @truncate(hex), a);
}

/// Every channel times `cov / 255`: a colour at partial coverage.
pub fn scale(p: Pixel, cov: u8) Pixel {
    const c: u32 = cov;
    return pack(
        @intCast(div255(alpha(p) * c)),
        @intCast(div255(red(p) * c)),
        @intCast(div255(green(p) * c)),
        @intCast(div255(blue(p) * c)),
    );
}

/// Source-over: `src + dst * (255 - src.a) / 255` per channel. Saturates at 255, so a client
/// buffer that breaks the premultiplied rule (a colour channel above alpha) cannot overflow.
pub fn over(src: Pixel, dst: Pixel) Pixel {
    const inv: u32 = 255 - @as(u32, alpha(src));
    var out: u32 = 0;
    inline for (.{ 24, 16, 8, 0 }) |shift| {
        const s = (src >> shift) & 0xff;
        const d = (dst >> shift) & 0xff;
        out |= @as(u32, @min(255, s + div255(d * inv))) << shift;
    }
    return out;
}

/// Straight-alpha RGB for display and PNG dumps; a fully transparent pixel is black.
pub fn unpremultiply(p: Pixel) [3]u8 {
    const a: u32 = alpha(p);
    if (a == 0) return .{ 0, 0, 0 };
    var out: [3]u8 = undefined;
    for ([3]u8{ red(p), green(p), blue(p) }, 0..) |c, i| {
        out[i] = @intCast(@min(255, (@as(u32, c) * 255 + a / 2) / a));
    }
    return out;
}

test "div255 is round(x / 255) over the whole product range" {
    var x: u32 = 0;
    while (x <= 255 * 255) : (x += 1) {
        // Round half up: x / 255 never lands on .5 for an integer x.
        const want = (2 * x + 255) / 510;
        try std.testing.expectEqual(want, div255(x));
    }
}

test "pack and channel accessors agree with B8G8R8A8 memory order" {
    const p = pack(0x80, 0x11, 0x22, 0x33);
    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u32, p));
    try std.testing.expectEqualSlices(u8, &.{ 0x33, 0x22, 0x11, 0x80 }, &bytes);
    try std.testing.expectEqual(@as(u8, 0x80), alpha(p));
    try std.testing.expectEqual(@as(u8, 0x11), red(p));
    try std.testing.expectEqual(@as(u8, 0x22), green(p));
    try std.testing.expectEqual(@as(u8, 0x33), blue(p));
}

test "premultiply and rgba scale colour by alpha with exact rounding" {
    try std.testing.expectEqual(pack(255, 0x93, 0xb4, 0xf5), rgb(0x93b4f5));
    // 0x93 * 128 / 255 = 73.79 -> 74; 0xb4 -> 90.35 -> 90; 0xf5 -> 122.98 -> 123
    try std.testing.expectEqual(pack(128, 74, 90, 123), rgba(0x93b4f5, 128));
    try std.testing.expectEqual(pack(0, 0, 0, 0), premultiply(255, 255, 255, 0));
    // The spec's rule colour, rgba(255,255,255,0.08): 0.08 * 255 = 20.4 -> 20.
    try std.testing.expectEqual(pack(20, 20, 20, 20), rgba(0xffffff, 20));
}

test "scale by coverage" {
    try std.testing.expectEqual(@as(Pixel, 0), scale(rgb(0xffffff), 0));
    try std.testing.expectEqual(rgb(0x123456), scale(rgb(0x123456), 255));
    try std.testing.expectEqual(pack(128, 128, 64, 0), scale(pack(255, 255, 128, 0), 128));
}

test "source-over: opaque replaces, transparent keeps, half blends" {
    const blue_px = rgb(0x0000ff);
    try std.testing.expectEqual(rgb(0xff0000), over(rgb(0xff0000), blue_px));
    try std.testing.expectEqual(blue_px, over(transparent, blue_px));
    // 50% red over opaque blue: r = 128, b = 255 * 127 / 255 = 127, a = 128 + 127 = 255.
    try std.testing.expectEqual(pack(255, 128, 0, 127), over(pack(128, 128, 0, 0), blue_px));
}

test "source-over saturates a source that breaks the premultiplied rule" {
    // alpha 0 with full colour channels: an invalid client pixel.
    const bad = pack(0, 255, 255, 255);
    try std.testing.expectEqual(pack(255, 255, 255, 255), over(bad, rgb(0xffffff)));
    try std.testing.expectEqual(pack(10, 255, 255, 255), over(bad, pack(10, 10, 10, 10)));
}

test "unpremultiply" {
    try std.testing.expectEqual([3]u8{ 0x93, 0xb4, 0xf5 }, unpremultiply(rgb(0x93b4f5)));
    try std.testing.expectEqual([3]u8{ 0, 0, 0 }, unpremultiply(transparent));
    try std.testing.expectEqual([3]u8{ 255, 255, 255 }, unpremultiply(pack(128, 128, 128, 128)));
}
