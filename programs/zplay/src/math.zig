//! Vectors and placements. A vector is four floats with the last unused, so adding and scaling
//! are the language's own operators. y is up; a right-handed world.

const std = @import("std");

pub const V = @Vector(4, f32);

pub inline fn v3(x: f32, y: f32, z: f32) V {
    return .{ x, y, z, 0 };
}
pub inline fn all(x: f32) V {
    return @splat(x);
}
pub inline fn dot(a: V, b: V) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
pub inline fn cross(a: V, b: V) V {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0], 0 };
}
pub inline fn length(a: V) f32 {
    return @sqrt(dot(a, a));
}
pub inline fn normalize(a: V) V {
    return a / all(@max(length(a), 1e-12));
}
pub inline fn mix(a: V, b: V, t: f32) V {
    return a + (b - a) * all(t);
}
pub inline fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}
pub inline fn smooth(lo: f32, hi: f32, x: f32) f32 {
    const t = std.math.clamp((x - lo) / (hi - lo), 0, 1);
    return t * t * (3 - 2 * t);
}
/// The way round from a to b, in -pi..pi.
pub fn turn(a: f32, b: f32) f32 {
    const d = b - a;
    return d - std.math.tau * @round(d / std.math.tau);
}
/// How far a value closes on its goal in dt: the same path for any dt.
pub fn approach(rate: f32, dt: f32) f32 {
    return 1 - @exp(-rate * dt);
}

/// A rotation, scale and move: the columns are where x, y and z go, and the origin.
pub const Placement = struct {
    x: V = .{ 1, 0, 0, 0 },
    y: V = .{ 0, 1, 0, 0 },
    z: V = .{ 0, 0, 1, 0 },
    at: V = .{ 0, 0, 0, 0 },

    pub fn move(p: V) Placement {
        return .{ .at = p };
    }
    pub fn scale(s: V) Placement {
        return .{ .x = .{ s[0], 0, 0, 0 }, .y = .{ 0, s[1], 0, 0 }, .z = .{ 0, 0, s[2], 0 } };
    }
    /// Turns about z, then y, then x.
    pub fn turned(r: [3]f32) Placement {
        const sx = @sin(r[0]);
        const cx = @cos(r[0]);
        const sy = @sin(r[1]);
        const cy = @cos(r[1]);
        const sz = @sin(r[2]);
        const cz = @cos(r[2]);
        return .{
            .x = .{ cy * cz, cx * sz + sx * sy * cz, sx * sz - cx * sy * cz, 0 },
            .y = .{ -cy * sz, cx * cz - sx * sy * sz, sx * cz + cx * sy * sz, 0 },
            .z = .{ sy, -sx * cy, cx * cy, 0 },
        };
    }
    /// Scale, then turn, then move.
    pub fn of(p: V, r: [3]f32, s: V) Placement {
        var m = turned(r);
        m.x *= all(s[0]);
        m.y *= all(s[1]);
        m.z *= all(s[2]);
        m.at = p;
        return m;
    }
    /// z points from a toward b.
    pub fn facing(a: V, b: V) Placement {
        const f = normalize(b - a);
        const up = if (@abs(f[1]) > 0.99) v3(1, 0, 0) else v3(0, 1, 0);
        const r = normalize(cross(up, f));
        return .{ .x = r, .y = cross(f, r), .z = f, .at = a };
    }

    pub inline fn dir(m: Placement, p: V) V {
        return m.x * all(p[0]) + m.y * all(p[1]) + m.z * all(p[2]);
    }
    pub inline fn point(m: Placement, p: V) V {
        return m.dir(p) + m.at;
    }
    /// Apply `b`, then `a`.
    pub inline fn mul(a: Placement, b: Placement) Placement {
        return .{ .x = a.dir(b.x), .y = a.dir(b.y), .z = a.dir(b.z), .at = a.point(b.at) };
    }
    /// Where a surface normal points, right even when the scale is uneven.
    pub inline fn normal(m: Placement, n: V) V {
        return normalize(cross(m.y, m.z) * all(n[0]) + cross(m.z, m.x) * all(n[1]) + cross(m.x, m.y) * all(n[2]));
    }
    pub fn det(m: Placement) f32 {
        return dot(m.x, cross(m.y, m.z));
    }
};

test "placements compose, and normals stay square to an unevenly scaled surface" {
    const t = std.testing;
    const a = Placement.of(v3(1, 2, 3), .{ 0.3, -0.8, 1.1 }, v3(2, 0.5, 1));
    const b = Placement.of(v3(-1, 0, 2), .{ 1, 0.2, 0 }, v3(1, 3, 1));
    const p = v3(0.3, -0.7, 1.9);
    try t.expect(length(a.mul(b).point(p) - a.point(b.point(p))) < 1e-5);
    const along = v3(1, -1, 0);
    try t.expectApproxEqAbs(@as(f32, 0), dot(a.normal(v3(1, 1, 0)), a.dir(along)), 1e-5);
    try t.expectApproxEqAbs(@as(f32, 1), a.det(), 1e-5);
    try t.expect(length(Placement.facing(p, v3(4, 4, 4)).dir(v3(0, 0, 1)) - normalize(v3(4, 4, 4) - p)) < 1e-5);
    try t.expectApproxEqAbs(@as(f32, 0.2), turn(3.1, 3.1 + 0.2 - std.math.tau), 1e-5);
}
