//! How fast the raw clock runs against one server: a least-squares line through the samples as
//! they were measured. Nothing derived from an earlier frequency estimate goes in, or its error
//! would feed back into the next one.

const std = @import("std");
const time = @import("time.zig");

/// Largest frequency error a local clock is assumed to have, seconds per second.
pub const max: f64 = 500e-6;

pub const Fit = struct { slope: f64, err: f64 };

pub const Track = struct {
    points: [capacity]Point = undefined,
    n: usize = 0,

    const capacity = 16;
    const min_points = 6;
    const min_span: f64 = 900;
    const min_spacing = 30 * time.ns_per_s;
    /// Only a slope known better than this is used, seconds per second.
    const max_error: f64 = 2e-6;

    const Point = struct { at: i64, value: i64 };

    pub fn add(f: *Track, at: i64, server_minus_raw: i64) void {
        if (f.n > 0 and at -| f.points[f.n - 1].at < min_spacing) return;
        if (f.n == capacity) {
            std.mem.copyForwards(Point, f.points[0 .. capacity - 1], f.points[1..]);
            f.n -= 1;
        }
        f.points[f.n] = .{ .at = at, .value = server_minus_raw };
        f.n += 1;
    }

    pub fn clear(f: *Track) void {
        f.n = 0;
    }

    /// The slope and its standard error, seconds per second; null while too little is known.
    pub fn fit(f: *const Track) ?Fit {
        if (f.n < min_points) return null;
        const first = f.points[0];
        const count: f64 = @floatFromInt(f.n);
        var mean_x: f64 = 0;
        var mean_y: f64 = 0;
        for (f.points[0..f.n]) |p| {
            mean_x += time.toSeconds(p.at -| first.at) / count;
            mean_y += time.toSeconds(p.value -| first.value) / count;
        }
        if (time.toSeconds(f.points[f.n - 1].at -| first.at) < min_span) return null;
        var xx: f64 = 0;
        var xy: f64 = 0;
        var yy: f64 = 0;
        for (f.points[0..f.n]) |p| {
            const x = time.toSeconds(p.at -| first.at) - mean_x;
            const y = time.toSeconds(p.value -| first.value) - mean_y;
            xx += x * x;
            xy += x * y;
            yy += y * y;
        }
        const b = xy / xx;
        const residual = @max(0, yy - b * xy) / (count - 2);
        const err = @sqrt(residual / xx);
        if (err > max_error or @abs(b) > max) return null;
        return .{ .slope = b, .err = @max(err, 1e-9) };
    }
};
