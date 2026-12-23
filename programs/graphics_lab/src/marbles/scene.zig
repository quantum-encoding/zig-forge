//! The marbles: a sunflower spiral of spheres on a studio floor, its lights and its camera.
//! These structs are read by the Zig tracer and, byte for byte, by the Metal one.

const std = @import("std");

pub const Kind = struct {
    /// A coloured body under a clear coat.
    pub const glossy: u32 = 0;
    pub const metal: u32 = 1;
    pub const glass: u32 = 2;
    pub const glow: u32 = 3;
};

pub const Sphere = extern struct {
    center: [3]f32,
    radius: f32,
    color: [3]f32,
    rough: f32,
    kind: u32,
    _: [3]u32 = @splat(0),
};

pub const max_spheres = 96;
pub const max_groups = 32;
const group_size = 5;

/// A ball around neighbouring marbles: a ray that misses it misses them all.
pub const Group = extern struct {
    center: [3]f32,
    radius: f32,
    first: u32,
    count: u32,
    _: [2]u32 = @splat(0),
};

/// Everything about a frame except the spheres.
pub const View = extern struct {
    origin: [4]f32,
    right: [4]f32,
    up: [4]f32,
    forward: [4]f32,
    floor: [4]f32,
    /// The backdrop low and high.
    horizon: [4]f32,
    zenith: [4]f32,
    /// Direction the key light comes from, with two axes across its rectangle, and its colour.
    key_dir: [4]f32,
    key_u: [4]f32,
    key_v: [4]f32,
    key: [4]f32,
    rim_dir: [4]f32,
    rim: [4]f32,
    lens: f32,
    focus: f32,
    width: u32,
    height: u32,
    /// Samples already in the accumulated picture, and how many this pass adds.
    sample: u32,
    samples: u32,
    n_groups: u32,
    seed: u32,
};

/// Half extents of the key light's rectangle, one unit away along its direction.
pub const key_half = [2]f32{ 0.62, 0.38 };

const Palette = struct {
    colors: [5]u24,
    floor: u24,
    horizon: u24,
    zenith: u24,
    key: [3]f32,
    rim: [3]f32,
};

const palettes = [_]Palette{
    // Persimmon, cream, ink and sea glass on warm paper.
    .{ .colors = .{ 0xe4572e, 0xf3a712, 0x1b3a4b, 0xf4ead5, 0x2a9d8f }, .floor = 0xd9cbb8, .horizon = 0xe6dacb, .zenith = 0x9fb4c4, .key = .{ 15, 13.2, 11 }, .rim = .{ 1.6, 2.2, 3.4 } },
    // Dusk: plum and rose with a cold rim.
    .{ .colors = .{ 0xff5d73, 0x5f0f40, 0x7c77b9, 0xffd5c2, 0x1d3461 }, .floor = 0x3a3350, .horizon = 0x4a3f63, .zenith = 0x1c1f3d, .key = .{ 17, 11.5, 9.5 }, .rim = .{ 2.4, 3.6, 8.5 } },
    // Moss, brass and bone.
    .{ .colors = .{ 0x386641, 0xa7c957, 0xbc4749, 0xf2e8cf, 0xd4a017 }, .floor = 0xbfc3ae, .horizon = 0xcfd4c2, .zenith = 0x8fa3a0, .key = .{ 14, 13, 11 }, .rim = .{ 1.8, 2.4, 2.8 } },
    // Night blue and electric cyan.
    .{ .colors = .{ 0x00b4d8, 0x0a2463, 0xfb3640, 0xe2e2e2, 0x3e92cc }, .floor = 0x20283a, .horizon = 0x2b3650, .zenith = 0x0b1020, .key = .{ 13, 13.5, 15 }, .rim = .{ 9, 3.4, 1.6 } },
};

fn linear(hex: u24) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, 0..) |*o, i| {
        const c = @as(f32, @floatFromInt((hex >> @intCast(16 - 8 * i)) & 0xff)) / 255;
        o.* = if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }
    return out;
}

pub const Scene = struct {
    spheres: [max_spheres]Sphere = undefined,
    n: usize = 0,
    groups: [max_groups]Group = undefined,
    n_groups: usize = 0,
    palette: usize = 0,

    /// Arrange marbles for `seed`: sizes, materials and colours vary, the spiral does not.
    pub fn arrange(s: *Scene, seed: u32) void {
        var prng = std.Random.DefaultPrng.init(seed);
        const r = prng.random();
        s.palette = (seed -% 1) % palettes.len;
        const p = &palettes[s.palette];
        s.n = 0;
        const golden = std.math.pi * (3.0 - @sqrt(5.0));
        for (0..84) |i| {
            const k: f32 = @floatFromInt(i);
            const reach = 0.53 * @sqrt(k + 0.35);
            const a = k * golden;
            const c = [2]f32{ reach * @cos(a), reach * @sin(a) };
            // As large as the neighbours allow, or a little less.
            var room: f32 = 0.6;
            for (s.spheres[0..s.n]) |q| {
                const dx = c[0] - q.center[0];
                const dz = c[1] - q.center[2];
                // Spheres resting on a floor touch when the distance is 2 sqrt(r1 r2).
                room = @min(room, (dx * dx + dz * dz) / (4 * q.radius));
            }
            const radius = @max(0.1, @min(room, 0.24 + 0.36 * r.float(f32)) * 0.985);
            if (radius > room) continue;
            const chance = r.float(f32);
            const color = linear(p.colors[r.uintLessThan(usize, p.colors.len)]);
            var ball = Sphere{ .center = .{ c[0], radius, c[1] }, .radius = radius, .color = color, .rough = 0, .kind = Kind.glossy };
            if (chance < 0.2) {
                ball.kind = Kind.glass;
                for (&ball.color) |*v| v.* = 0.72 + 0.28 * v.*;
            } else if (chance < 0.42) {
                ball.kind = Kind.metal;
                ball.color = switch (r.uintLessThan(u32, 3)) {
                    0 => .{ 1.0, 0.78, 0.38 },
                    1 => .{ 0.95, 0.93, 0.9 },
                    else => .{ 0.96, 0.62, 0.48 },
                };
                ball.rough = if (r.boolean()) 0.02 else 0.18;
            } else if (chance < 0.47) {
                ball.kind = Kind.glow;
                for (&ball.color) |*v| v.* = 0.15 + v.* * 3.2;
            } else {
                ball.rough = if (r.float(f32) < 0.7) 0.0 else 0.35;
            }
            s.spheres[s.n] = ball;
            s.n += 1;
        }
        s.n_groups = 0;
        s.group(0, s.n);
    }

    /// Halve the marbles across their wider side until few are left in each part.
    fn group(s: *Scene, first: usize, end: usize) void {
        const part = s.spheres[first..end];
        var lo: [3]f32 = @splat(std.math.inf(f32));
        var hi: [3]f32 = @splat(-std.math.inf(f32));
        for (part) |b| for (0..3) |i| {
            lo[i] = @min(lo[i], b.center[i] - b.radius);
            hi[i] = @max(hi[i], b.center[i] + b.radius);
        };
        if (part.len > group_size) {
            const axis: usize = if (hi[0] - lo[0] > hi[2] - lo[2]) 0 else 2;
            std.mem.sort(Sphere, part, axis, struct {
                fn less(a: usize, x: Sphere, y: Sphere) bool {
                    return x.center[a] < y.center[a];
                }
            }.less);
            const mid = first + part.len / 2;
            s.group(first, mid);
            s.group(mid, end);
            return;
        }
        const c = scale(add(lo, hi), 0.5);
        var r: f32 = 0;
        for (part) |b| {
            const d = sub(b.center, c);
            r = @max(r, @sqrt(dot(d, d)) + b.radius);
        }
        s.groups[s.n_groups] = .{ .center = c, .radius = r * 1.0001, .first = @intCast(first), .count = @intCast(part.len) };
        s.n_groups += 1;
    }

    pub fn light(s: *const Scene, v: *View) void {
        const p = &palettes[s.palette];
        v.floor = vec4(linear(p.floor));
        v.horizon = vec4(linear(p.horizon));
        v.zenith = vec4(linear(p.zenith));
        v.key = vec4(p.key);
        v.rim = vec4(p.rim);
        const k = normalize(.{ -0.55, 0.78, 0.32 });
        const ku = normalize(cross(.{ 0, 1, 0 }, k));
        v.key_dir = vec4(k);
        v.key_u = vec4(ku);
        v.key_v = vec4(cross(k, ku));
        v.rim_dir = vec4(normalize(.{ 0.75, 0.32, -0.58 }));
        v.n_groups = @intCast(s.n_groups);
    }

    /// The nearest marble along a ray, for clicks.
    pub fn pick(s: *const Scene, o: [3]f32, d: [3]f32) ?usize {
        var best: f32 = std.math.inf(f32);
        var at: ?usize = null;
        for (s.spheres[0..s.n], 0..) |b, i| {
            const oc = sub(o, b.center);
            const h = dot(oc, d);
            const disc = h * h - dot(oc, oc) + b.radius * b.radius;
            if (disc < 0) continue;
            const t = -h - @sqrt(disc);
            if (t > 0 and t < best) {
                best = t;
                at = i;
            }
        }
        return at;
    }
};

/// A camera on a sphere around a point.
pub const Orbit = struct {
    yaw: f32 = 0.55,
    pitch: f32 = 0.42,
    distance: f32 = 10,
    target: [3]f32 = .{ 0, 0.15, 0 },
    lens: f32 = 0.13,
    focus: f32 = 7.6,

    pub fn look(o: Orbit, v: *View) void {
        const cp = @cos(o.pitch);
        const f = [3]f32{ -@sin(o.yaw) * cp, -@sin(o.pitch), -@cos(o.yaw) * cp };
        const r = normalize(cross(f, .{ 0, 1, 0 }));
        const up = cross(r, f);
        const zoom = 0.36;
        const aspect = @as(f32, @floatFromInt(v.width)) / @as(f32, @floatFromInt(v.height));
        v.origin = vec4(add(o.target, scale(f, -o.distance)));
        v.forward = vec4(f);
        v.right = vec4(scale(r, zoom * @max(aspect, 1)));
        v.up = vec4(scale(up, zoom * @max(aspect, 1) / aspect));
        v.lens = o.lens;
        v.focus = o.focus;
    }
};

pub fn vec4(a: [3]f32) [4]f32 {
    return .{ a[0], a[1], a[2], 0 };
}
pub fn add(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}
pub fn sub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}
pub fn scale(a: [3]f32, s: f32) [3]f32 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}
pub fn dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}
pub fn cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}
pub fn normalize(a: [3]f32) [3]f32 {
    return scale(a, 1 / @sqrt(dot(a, a)));
}

test "marbles rest on the floor and none overlap, for many seeds" {
    for (1..60) |seed| {
        var s = Scene{};
        s.arrange(@intCast(seed));
        try std.testing.expect(s.n > 40 and s.n <= max_spheres);
        for (s.spheres[0..s.n], 0..) |a, i| {
            try std.testing.expectEqual(a.radius, a.center[1]);
            var held: usize = 0;
            for (s.groups[0..s.n_groups]) |g| if (i >= g.first and i < g.first + g.count) {
                const d = sub(a.center, g.center);
                try std.testing.expect(@sqrt(dot(d, d)) + a.radius <= g.radius);
                held += 1;
            };
            try std.testing.expectEqual(@as(usize, 1), held);
            for (s.spheres[0..i]) |b| {
                const d = sub(a.center, b.center);
                try std.testing.expect(@sqrt(dot(d, d)) >= a.radius + b.radius - 1e-4);
            }
        }
    }
}
