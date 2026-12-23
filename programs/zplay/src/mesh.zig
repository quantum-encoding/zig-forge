//! Shapes made in code. A `Builder` collects solids, each with a colour and a gloss, and the
//! renderers take the result as one mesh. Faces wind counterclockwise seen from outside.

const std = @import("std");
const m = @import("math.zig");
const V = m.V;
const v3 = m.v3;
const all = m.all;
const Placement = m.Placement;

/// 28 bytes, read by the vertex shaders as it is.
pub const Vertex = extern struct {
    at: [3]f32,
    normal: [3]f32,
    /// 0xGGrrggbb: gloss above sRGB.
    color: u32,
};

pub const Paint = struct {
    color: u24,
    gloss: f32 = 0.15,

    fn pack(p: Paint) u32 {
        return @as(u32, @intFromFloat(std.math.clamp(p.gloss, 0, 1) * 255)) << 24 | p.color;
    }
};

pub fn paint(color: u24) Paint {
    return .{ .color = color };
}
pub fn glossy(color: u24, gloss: f32) Paint {
    return .{ .color = color, .gloss = gloss };
}

pub const Builder = struct {
    gpa: std.mem.Allocator,
    verts: std.ArrayList(Vertex) = .empty,
    tris: std.ArrayList([3]u32) = .empty,
    /// Applied to everything added.
    base: Placement = .{},

    pub fn deinit(b: *Builder) void {
        b.verts.deinit(b.gpa);
        b.tris.deinit(b.gpa);
    }
    pub fn clear(b: *Builder) void {
        b.verts.clearRetainingCapacity();
        b.tris.clearRetainingCapacity();
        b.base = .{};
    }

    /// Adds points of one solid through its placement, and turns faces round if it mirrors.
    const Pen = struct {
        b: *Builder,
        place: Placement,
        first: u32,
        color: u32,
        flip: bool,

        fn vert(p: Pen, at: V, n: V) !void {
            const q = p.place.point(at);
            var k = p.place.normal(n);
            if (p.flip) k = -k;
            try p.b.verts.append(p.b.gpa, .{ .at = .{ q[0], q[1], q[2] }, .normal = .{ k[0], k[1], k[2] }, .color = p.color });
        }
        fn tri(p: Pen, a: usize, c: usize, d: usize) !void {
            const t = [3]u32{ p.first + @as(u32, @intCast(a)), p.first + @as(u32, @intCast(c)), p.first + @as(u32, @intCast(d)) };
            try p.b.tris.append(p.b.gpa, if (p.flip) .{ t[0], t[2], t[1] } else t);
        }
        fn quad(p: Pen, a: usize, c: usize, d: usize, e: usize) !void {
            try p.tri(a, c, d);
            try p.tri(a, d, e);
        }
    };

    fn pen(b: *Builder, at: Placement, p: Paint) Pen {
        const place = b.base.mul(at);
        return .{ .b = b, .place = place, .first = @intCast(b.verts.items.len), .color = p.pack(), .flip = place.det() < 0 };
    }

    /// A ball of radius 1 before `at`, with `n` steps from pole to pole.
    pub fn ball(b: *Builder, p: Paint, at: Placement, n: usize) !void {
        const k = b.pen(at, p);
        const round = n * 2;
        for (0..n + 1) |i| {
            const a = std.math.pi * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
            for (0..round + 1) |j| {
                const c = std.math.tau * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(round));
                const d = v3(@sin(a) * @sin(c), @cos(a), @sin(a) * @cos(c));
                try k.vert(d, d);
            }
        }
        const w = round + 1;
        for (0..n) |i| for (0..round) |j| {
            const q = i * w + j;
            if (i > 0) try k.tri(q, q + w, q + 1);
            if (i + 1 < n) try k.tri(q + 1, q + w, q + w + 1);
        };
    }

    /// An ellipsoid by centre and radii.
    pub fn egg(b: *Builder, p: Paint, c: [3]f32, r: [3]f32, rot: [3]f32) !void {
        const big = @max(r[0], @max(r[1], r[2]));
        const n: usize = if (big < 0.04) 5 else if (big < 0.1) 8 else if (big < 0.35) 13 else 18;
        try b.ball(p, .of(v3(c[0], c[1], c[2]), rot, v3(r[0], r[1], r[2])), n);
    }

    /// A box with its edges rounded by `r`, in `n` steps; r = 0 leaves them sharp.
    pub fn box(b: *Builder, p: Paint, c: [3]f32, size: [3]f32, rot: [3]f32, r: f32, n: usize) !void {
        const k = b.pen(.of(v3(c[0], c[1], c[2]), rot, all(1)), p);
        const half = v3(size[0] / 2, size[1] / 2, size[2] / 2);
        const round = @min(r, @min(half[0], @min(half[1], half[2])));
        const in = half - all(round);
        const steps = if (round > 0) n else 0;
        const row = 2 * (steps + 1);
        // Each face is a grid: `steps` rows curve at either edge and one flat span lies between.
        for (0..6) |f| {
            const axis = f / 2;
            const sign: f32 = if (f % 2 == 0) 1 else -1;
            const u = (axis + 1) % 3;
            const w = (axis + 2) % 3;
            const start = b.verts.items.len - k.first;
            for (0..row) |i| for (0..row) |j| {
                var q: [4]f32 = .{ 0, 0, 0, 0 };
                q[axis] = sign;
                q[u] = edge(i, steps);
                q[w] = edge(j, steps);
                // Outside the flat part the direction swings round with the edge.
                var d: [4]f32 = .{ 0, 0, 0, 0 };
                d[axis] = sign;
                if (round > 0) {
                    d[u] = q[u];
                    d[w] = q[w];
                }
                const dn = m.normalize(@as(V, d));
                var o: [4]f32 = undefined;
                o[axis] = sign * @as([4]f32, in)[axis];
                o[u] = (if (i <= steps) @as(f32, -1) else 1) * @as([4]f32, in)[u];
                o[w] = (if (j <= steps) @as(f32, -1) else 1) * @as([4]f32, in)[w];
                o[3] = 0;
                try k.vert(@as(V, o) + dn * all(round) + if (round > 0) all(0) else v3(0, 0, 0), dn);
            };
            for (0..row - 1) |i| for (0..row - 1) |j| {
                const a = start + i * row + j;
                if (sign > 0) try k.quad(a, a + row, a + row + 1, a + 1) else try k.quad(a, a + 1, a + row + 1, a + row);
            };
        }
    }

    /// How far a face's direction leans at row i: the tangent of an angle from 45 degrees to 0
    /// across the first edge, and back across the second.
    fn edge(i: usize, steps: usize) f32 {
        if (steps == 0) return 0;
        const at = if (i <= steps) steps - i else i - steps - 1;
        const a = std.math.pi / 4.0 * @as(f32, @floatFromInt(at)) / @as(f32, @floatFromInt(steps));
        return if (i <= steps) -@tan(a) else @tan(a);
    }

    /// Turn a profile of (radius, height) points, from the bottom up, round the y axis. Corners
    /// sharper than about 40 degrees stay sharp.
    pub fn revolve(b: *Builder, p: Paint, at: Placement, profile: []const [2]f32, around: usize) !void {
        const k = b.pen(at, p);
        const w = around + 1;
        var rows: usize = 0;
        for (0..profile.len - 1) |i| {
            const a = profile[i];
            const c = profile[i + 1];
            const here = slope(a, c) orelse continue;
            // A side meets its neighbours at their mean direction, unless the corner is sharp.
            const low = if (i > 0) soften(here, slope(profile[i - 1], a)) else here;
            const high = if (i + 2 < profile.len) soften(here, slope(c, profile[i + 2])) else here;
            const start = rows * w;
            for ([2][2]f32{ a, c }, [2][2]f32{ low, high }) |q, n| for (0..w) |j| {
                const t = std.math.tau * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(around));
                try k.vert(v3(q[0] * @sin(t), q[1], q[0] * @cos(t)), v3(n[0] * @sin(t), n[1], n[0] * @cos(t)));
            };
            for (0..around) |j| {
                const q = start + j;
                if (a[0] > 0) try k.tri(q, q + 1, q + w + 1);
                if (c[0] > 0) try k.tri(q, q + w + 1, q + w);
            }
            rows += 2;
        }
    }
    fn slope(a: [2]f32, b: [2]f32) ?[2]f32 {
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const l = @sqrt(dx * dx + dy * dy);
        return if (l < 1e-6) null else .{ dy / l, -dx / l };
    }
    fn soften(a: [2]f32, other: ?[2]f32) [2]f32 {
        const o = other orelse return a;
        if (a[0] * o[0] + a[1] * o[1] < 0.76) return a;
        const s = [2]f32{ a[0] + o[0], a[1] + o[1] };
        const l = @sqrt(s[0] * s[0] + s[1] * s[1]);
        return .{ s[0] / l, s[1] / l };
    }

    /// A cylinder or cone standing on y = -h/2, its rims rounded a little.
    pub fn drum(b: *Builder, p: Paint, c: [3]f32, top: f32, bottom: f32, h: f32, rot: [3]f32, around: usize) !void {
        const r = @min(@min(h * 0.25, 0.02), @max(top, bottom) * 0.3);
        const y = h / 2;
        const rt = @min(r, top);
        const rb = @min(r, bottom);
        const outline = [_][2]f32{
            .{ 0, -y },                  .{ bottom - rb, -y },        .{ bottom - rb * 0.3, -y + rb * 0.3 }, .{ bottom, -y + rb },
            .{ top, y - rt },            .{ top - rt * 0.3, y - rt * 0.3 }, .{ top - rt, y },                      .{ 0, y },
        };
        try b.revolve(p, .of(v3(c[0], c[1], c[2]), rot, all(1)), &outline, around);
    }

    /// A ring in the xz plane.
    pub fn torus(b: *Builder, p: Paint, c: [3]f32, big: f32, small: f32, rot: [3]f32) !void {
        const n = 10;
        var outline: [n + 1][2]f32 = undefined;
        for (&outline, 0..) |*q, i| {
            const a = std.math.tau * @as(f32, @floatFromInt(i)) / n;
            q.* = .{ big + small * @sin(a), -small * @cos(a) };
        }
        try b.revolve(p, .of(v3(c[0], c[1], c[2]), rot, all(1)), &outline, 24);
    }

    /// A round tube through `points` on a smooth curve, from radius r0 to r1, closed at the ends.
    pub fn tube(b: *Builder, p: Paint, points: []const [3]f32, r0: f32, r1: f32, around: usize) !void {
        const k = b.pen(.{}, p);
        const per = 6;
        const n = (points.len - 1) * per + 1;
        const w = around + 1;
        var side = v3(1, 0, 0);
        for (0..n) |i| {
            const t = @as(f32, @floatFromInt(i)) / per;
            const at = curve(points, t);
            const ahead = m.normalize(curve(points, t + 0.02) - curve(points, t - 0.02));
            // Carry the last cross direction along, so the tube does not twist.
            side = m.normalize(side - ahead * all(m.dot(side, ahead)));
            const up = m.cross(ahead, side);
            const r = m.lerp(r0, r1, @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n - 1)));
            for (0..w) |j| {
                const a = std.math.tau * @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(around));
                const d = side * all(@cos(a)) + up * all(@sin(a));
                try k.vert(at + d * all(r), d);
            }
        }
        for (0..n - 1) |i| for (0..around) |j| {
            const q = i * w + j;
            try k.quad(q, q + 1, q + w + 1, q + w);
        };
        try b.egg(p, points[0], .{ r0, r0, r0 }, .{ 0, 0, 0 });
        try b.egg(p, points[points.len - 1], .{ r1, r1, r1 }, .{ 0, 0, 0 });
    }

    /// Catmull-Rom through the points; t counts them.
    fn curve(points: []const [3]f32, t: f32) V {
        const last: f32 = @floatFromInt(points.len - 1);
        const i = @floor(std.math.clamp(t, 0, last - 1e-3));
        const f = t - i;
        const at: i32 = @intFromFloat(i);
        const get = struct {
            fn g(q: []const [3]f32, k: i32) V {
                const n: i32 = @intCast(q.len);
                if (k < 0) return g(q, 0) * all(2) - g(q, 1);
                if (k >= n) return g(q, n - 1) * all(2) - g(q, n - 2);
                const c = q[@intCast(k)];
                return v3(c[0], c[1], c[2]);
            }
        }.g;
        const a = get(points, at - 1);
        const b = get(points, at);
        const c = get(points, at + 1);
        const d = get(points, at + 2);
        return (b * all(2) + (c - a) * all(f) + (a * all(2) - b * all(5) + c * all(4) - d) * all(f * f) + (b * all(3) - a - c * all(3) + d) * all(f * f * f)) * all(0.5);
    }

    /// One flat triangle, seen from the side it winds counterclockwise on.
    pub fn face(b: *Builder, p: Paint, a: [3]f32, c: [3]f32, d: [3]f32) !void {
        const k = b.pen(.{}, p);
        const q = [3]V{ v3(a[0], a[1], a[2]), v3(c[0], c[1], c[2]), v3(d[0], d[1], d[2]) };
        const n = m.normalize(m.cross(q[1] - q[0], q[2] - q[0]));
        for (q) |x| try k.vert(x, n);
        try k.tri(0, 1, 2);
    }
};

/// Volume by the divergence theorem: positive when faces wind outward, and right only if closed.
fn volume(b: *const Builder) f32 {
    var sum: f32 = 0;
    for (b.tris.items) |t| {
        var p: [3]V = undefined;
        for (t, &p) |i, *q| {
            const a = b.verts.items[i].at;
            q.* = v3(a[0], a[1], a[2]);
        }
        sum += m.dot(p[0], m.cross(p[1], p[2])) / 6;
    }
    return sum;
}

test "solids are closed, wind outward, and their normals agree with their faces" {
    const t = std.testing;
    var b = Builder{ .gpa = t.allocator };
    defer b.deinit();
    const Case = struct { volume: f32, slack: f32 };
    const none = [3]f32{ 0, 0, 0 };
    inline for (0..7) |i| {
        b.clear();
        const want: Case = switch (i) {
            0 => ball: {
                try b.egg(paint(0), .{ 1, 2, 3 }, .{ 0.5, 0.3, 0.4 }, .{ 0.4, 1, 0 });
                break :ball .{ .volume = 4.0 / 3.0 * std.math.pi * 0.06, .slack = 0.02 };
            },
            1 => sharp: {
                try b.box(paint(0), .{ 0, 1, 0 }, .{ 1, 2, 3 }, .{ 0, 0.5, 0 }, 0, 3);
                break :sharp .{ .volume = 6, .slack = 0.001 };
            },
            2 => rounded: {
                // A box, less what the rounding takes from its twelve edges and eight corners.
                try b.box(paint(0), none, .{ 1, 1, 1 }, none, 0.2, 6);
                const r = 0.2;
                const s = 0.6;
                break :rounded .{ .volume = s * s * s + 6 * s * s * r + 3 * std.math.pi * r * r * s + 4.0 / 3.0 * std.math.pi * r * r * r, .slack = 0.02 };
            },
            3 => drum: {
                try b.drum(paint(0), none, 0.5, 0.5, 2, .{ 1, 0, 0 }, 32);
                break :drum .{ .volume = std.math.pi * 0.5, .slack = 0.02 };
            },
            4 => cone: {
                try b.drum(paint(0), none, 0, 0.6, 1, none, 32);
                break :cone .{ .volume = std.math.pi * 0.12, .slack = 0.05 };
            },
            5 => torus: {
                try b.torus(paint(0), none, 1, 0.2, none);
                break :torus .{ .volume = 2 * std.math.pi * std.math.pi * 0.04, .slack = 0.08 };
            },
            else => mirrored: {
                b.base = .scale(v3(-1, 1, 1));
                try b.box(paint(0), .{ 3, 0, 0 }, .{ 1, 1, 1 }, none, 0.1, 2);
                break :mirrored .{ .volume = 0.98, .slack = 0.03 };
            },
        };
        try t.expectApproxEqRel(want.volume, volume(&b), want.slack);
        for (b.tris.items) |tri| {
            var p: [3]V = undefined;
            var n = all(0);
            for (tri, &p) |k, *q| {
                const x = b.verts.items[k];
                q.* = v3(x.at[0], x.at[1], x.at[2]);
                n += v3(x.normal[0], x.normal[1], x.normal[2]);
            }
            const face = m.cross(p[1] - p[0], p[2] - p[0]);
            if (m.length(face) > 1e-9) try t.expect(m.dot(face, n) > 0);
        }
    }
}
