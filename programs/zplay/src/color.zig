//! Colours are written as sRGB, 0xrrggbb, and lit as linear light.

const V = @import("math.zig").V;

/// Linear light from sRGB. A polynomial close to the exact curve, so that the shaders, which
/// decode each vertex, and the software renderer agree to the last level.
pub inline fn decode(c: V) V {
    return c * (c * (c * @as(V, @splat(0.305306011)) + @as(V, @splat(0.682171111))) + @as(V, @splat(0.012522878)));
}

pub fn rgb(hex: u24) V {
    return decode(bytes(hex));
}

/// The three channels, 0 to 1, as written.
pub fn bytes(hex: u24) V {
    return V{ @floatFromInt(hex >> 16), @floatFromInt(hex >> 8 & 255), @floatFromInt(hex & 255), 0 } / @as(V, @splat(255));
}

/// Brighter or darker as written, by a part of full scale.
pub fn shade(hex: u24, by: f32) u24 {
    const c = @min(@max(bytes(hex) + @as(V, @splat(by)), @as(V, @splat(0))), @as(V, @splat(1))) * @as(V, @splat(255));
    return @as(u24, @intFromFloat(c[0])) << 16 | @as(u24, @intFromFloat(c[1])) << 8 | @as(u24, @intFromFloat(c[2]));
}

/// Part of the way from a to b, as written.
pub fn blend(a: u24, b: u24, t: f32) u24 {
    const c = (bytes(a) + (bytes(b) - bytes(a)) * @as(V, @splat(t))) * @as(V, @splat(255));
    return @as(u24, @intFromFloat(c[0])) << 16 | @as(u24, @intFromFloat(c[1])) << 8 | @as(u24, @intFromFloat(c[2]));
}
