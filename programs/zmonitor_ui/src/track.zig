//! The last two minutes of one number.

const std = @import("std");

/// One number for each second, oldest first. Not a number: not known.
pub const Track = struct {
    values: [size]f32 = @splat(unknown),
    /// Where the oldest is.
    first: usize = 0,

    pub const size = 121;
    pub const unknown = std.math.nan(f32);

    pub fn push(t: *Track, v: ?f32) void {
        t.values[t.first] = v orelse unknown;
        t.first = (t.first + 1) % size;
    }
    pub fn at(t: *const Track, i: usize) f32 {
        return t.values[(t.first + i) % size];
    }
    pub fn last(t: *const Track) ?f32 {
        const v = t.at(size - 1);
        return if (std.math.isNan(v)) null else v;
    }
    pub fn most(t: *const Track) f32 {
        var m: f32 = 0;
        for (t.values) |v| if (v > m) {
            m = v;
        };
        return m;
    }
    /// The slope at a sample: none at a peak, and flat enough next to one (Fritsch and Butland).
    fn slope(t: *const Track, i: usize) f32 {
        if (i == 0 or i + 1 >= size) return 0;
        const a = t.at(i) - t.at(i - 1);
        const b = t.at(i + 1) - t.at(i);
        return if (a * b > 0) 2 * a * b / (a + b) else 0;
    }
    /// The curve at `x` samples from the oldest; not a number where it is not known.
    pub fn between(t: *const Track, x: f32) f32 {
        if (!(x >= 0 and x <= size - 1)) return unknown;
        const i = @min(@as(usize, @intFromFloat(x)), size - 2);
        const u = x - @as(f32, @floatFromInt(i));
        const a = t.at(i);
        const b = t.at(i + 1);
        if (std.math.isNan(a) or std.math.isNan(b)) return unknown;
        const v = u * u * (3 - 2 * u);
        const w = 1 - u;
        return a * (1 - v) + b * v + t.slope(i) * u * w * w - t.slope(i + 1) * u * u * w;
    }
};
