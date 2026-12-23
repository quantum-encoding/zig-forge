//! The island's light: the sky for an hour of the day, and the colour of one point under it.

const std = @import("std");
const raster = @import("zplay_cpu").raster;
const wd = @import("world.zig");
const V = raster.V;
const dot = raster.dot;
const splat = wd.splat;
const mixv = wd.mixv;
const smooth = wd.smooth;
const normalize = wd.normalize;
const hexv = wd.hexv;
const Lanes = @import("zplay_cpu").simd.Lanes;

pub const Shadow = raster.Raster(1);

pub const Sky = struct {
    /// Toward the sun, or at night the moon, which casts the shadows then.
    sun: V,
    sun_color: V,
    zenith: V,
    horizon: V,
    /// Light from the sky on what faces up, and from the ground on what faces down.
    ambient: V,
    bounce: V,
    glow: V,
    /// 0 by day, 1 at night.
    night: f32,
    haze: f32,

    const Key = struct { height: f32, sun: V, zenith: V, horizon: V, ambient: V, glow: V };

    /// Skies by the sine of the sun's height.
    const keys = [_]Key{
        .{ .height = -0.35, .sun = V{ 0.10, 0.15, 0.27, 0 }, .zenith = hexv(0x0a1230), .horizon = hexv(0x24355f), .ambient = V{ 0.045, 0.065, 0.13, 0 }, .glow = splat(0) },
        .{ .height = -0.08, .sun = V{ 0.05, 0.06, 0.1, 0 }, .zenith = hexv(0x1c2750), .horizon = hexv(0x9a6480), .ambient = V{ 0.13, 0.13, 0.23, 0 }, .glow = V{ 0.5, 0.18, 0.08, 0 } },
        .{ .height = 0.06, .sun = V{ 2.3, 0.85, 0.32, 0 }, .zenith = hexv(0x3f5c92), .horizon = hexv(0xffa566), .ambient = V{ 0.27, 0.27, 0.4, 0 }, .glow = V{ 1.3, 0.5, 0.15, 0 } },
        .{ .height = 0.28, .sun = V{ 3.7, 2.45, 1.4, 0 }, .zenith = hexv(0x3f78bd), .horizon = hexv(0xf3d6b0), .ambient = V{ 0.27, 0.33, 0.47, 0 }, .glow = V{ 0.8, 0.45, 0.2, 0 } },
        .{ .height = 0.75, .sun = V{ 3.3, 3.0, 2.5, 0 }, .zenith = hexv(0x2f77c9), .horizon = hexv(0xbfdcec), .ambient = V{ 0.32, 0.42, 0.56, 0 }, .glow = V{ 0.3, 0.27, 0.2, 0 } },
    };

    /// `hour` runs 0 to 24.
    pub fn at(hour: f32) Sky {
        const a = (hour - 6) / 24 * std.math.tau;
        const dir = normalize(V{ @cos(a), @sin(a) * 0.86, -0.42 - 0.2 * @sin(a), 0 });
        const h = dir[1];
        var i: usize = 0;
        while (i + 2 < keys.len and h > keys[i + 1].height) i += 1;
        const p = &keys[i];
        const q = &keys[i + 1];
        const t = std.math.clamp((h - p.height) / (q.height - p.height), 0, 1);
        const night = 1 - smooth(-0.16, 0.02, h);
        // The lamp of the sky moves from sun to moon while neither gives much light.
        const moon = normalize(V{ -0.45, 0.72, 0.5, 0 });
        const dim = splat(smooth(0, 0.07, @abs(h + 0.07)));
        return .{
            .sun = if (h < -0.07) moon else normalize(V{ dir[0], @max(dir[1], 0.05), dir[2], 0 }),
            .sun_color = mixv(p.sun, q.sun, t) * dim,
            .zenith = mixv(p.zenith, q.zenith, t),
            .horizon = mixv(p.horizon, q.horizon, t),
            .ambient = mixv(p.ambient, q.ambient, t),
            .bounce = mixv(p.ambient, q.ambient, t) * V{ 0.62, 0.55, 0.42, 0 },
            .glow = mixv(p.glow, q.glow, t),
            .night = night,
            .haze = 0.0045,
        };
    }
};

pub const Stage = struct {
    sky: Sky,
    world: *const wd.World,
    shadow: *const Shadow,
    /// The sun's lens, and the eye's.
    lens: raster.Lens,
    view: raster.Lens,
    time: f32,
};

/// Something to shade: triangle `id` at `depth` in pixel (x, y).
pub const Fragment = struct { id: u32, depth: f32, x: f32, y: f32, pixel: u32, weight: f32 };

/// The shading, for n fragments at once. Any mix of surfaces may share the lanes: each kind that
/// is present is worked out for all of them and kept where it belongs.
pub fn Shader(comptime n: comptime_int) type {
    return struct {
        const L = Lanes(n);
        const F = L.F;
        const B = L.B;
        const V3 = L.V3;
        const f = L.f;
        const sel = L.sel;
        const both = L.both;

        fn v3(v: V) V3 {
            return .splat(.{ v[0], v[1], v[2] });
        }

        pub fn shade(s: *const Stage, frags: *const [n]Fragment) [3][n]f32 {
            @setFloatMode(.optimized);
            var fx: [n]f32 = undefined;
            var fy: [n]f32 = undefined;
            var depth: [n]f32 = undefined;
            var nx: [6][n]f32 = undefined;
            var kind: [n]u32 = undefined;
            const faces = s.world.mesh.faces.items;
            for (frags, 0..) |q, k| {
                fx[k] = q.x;
                fy[k] = q.y;
                if (q.id == raster.none) {
                    kind[k] = sky_kind;
                    depth[k] = 1;
                    for (&nx) |*v| v[k] = 0;
                    continue;
                }
                const face = &faces[q.id];
                depth[k] = q.depth;
                kind[k] = @intFromEnum(face.surface);
                for (0..3) |i| {
                    nx[i][k] = @as([4]f32, face.normal)[i];
                    nx[i + 3][k] = @as([4]f32, face.color)[i];
                }
            }
            const l = &s.view;
            const inv = f(1 / l.focal);
            const d = v3(l.forward).mad(v3(l.right), (@as(F, fx) - f(l.cx)) * inv).mad(v3(l.up), (f(l.cy) - @as(F, fy)) * inv);
            const len = @sqrt(d.dot(d));
            const dir = d.scale(f(1) / len);
            const z = f(1) / @as(F, depth);
            const dist = z * len;
            const p = v3(l.origin).mad(d, z);
            const normal = V3{ .x = nx[0], .y = nx[1], .z = nx[2] };
            const base = V3{ .x = nx[3], .y = nx[4], .z = nx[5] };
            const kinds: L.U = kind;
            const sky = &s.sky;

            const is_sky = kinds == L.u(sky_kind);
            var out = V3.splat(.{ 0, 0, 0 });
            if (L.any(is_sky)) out = skyColor(sky, dir, true);
            const is_water = is(kinds, .water);
            if (L.any(is_water)) out = V3.select(is_water, water(s, p, dir, dist), out);
            const is_solid = is(kinds, .solid);
            if (L.any(is_solid)) out = V3.select(is_solid, solid(s, p, normal, base), out);
            const is_cloud = is(kinds, .cloud);
            if (L.any(is_cloud)) {
                const lit = L.clamp(normal.dot(v3(sky.sun)) * f(0.6) + f(0.4), 0, 1);
                const c = v3(sky.horizon).scale(f(0.12)).mad(v3(sky.sun_color), lit * f(0.36)).mad(v3(sky.ambient), f(0.95) + f(0.4) * normal.y);
                out = V3.select(is_cloud, c.mul(base), out);
            }
            const is_window = is(kinds, .window);
            const is_lamp = is(kinds, .lamp);
            if (L.any(L.either(is_window, is_lamp))) {
                const pane = V3.splat(.{ 0.05, 0.08, 0.11 }).mad(v3(sky.horizon), f(0.25));
                out = V3.select(is_window, V3.mix3(pane, base.scale(f(3.2)), f(sky.night)), out);
                out = V3.select(is_lamp, base.scale(f(1 + 8 * sky.night)), out);
            }
            // The air takes the colour of the sky behind it, more so with distance.
            const air = sel(is_sky, f(0), f(1) - L.fadeExp(@max(dist - f(35), f(0)) * f(sky.haze)));
            if (@reduce(.Max, air) > 0.002) {
                const level = (V3{ .x = dir.x, .y = @max(dir.y, f(0)) + f(0.02), .z = dir.z }).normalize();
                out = V3.mix3(out, skyColor(sky, level, false), air);
            }
            return .{ out.x, out.y, out.z };
        }

        const sky_kind = 255;

        inline fn is(kinds: L.U, k: wd.Surface) B {
            return kinds == L.u(@intFromEnum(k));
        }

        fn skyColor(s: *const Sky, d: V3, comptime direct: bool) V3 {
            const low = f(1) - L.clamp(d.y, 0, 1);
            var c = V3.mix3(v3(s.horizon), v3(s.zenith), f(1) - low * low * low);
            const k = @max(d.dot(v3(s.sun)), f(0));
            const k4 = k * k * k * k;
            const k16 = k4 * k4 * k4 * k4;
            c = c.mad(v3(s.glow), f(0.35) * k4 + f(0.5) * k16);
            if (!direct) return c;
            const disc = L.smoothstep(0.9991, 0.9995, k);
            c = c.mad(if (s.night > 0.5) v3(.{ 0.9, 0.95, 1.1, 0 }) else v3(s.sun_color).scale(f(4)), disc);
            if (s.night > 0.05) {
                var twinkle: [n]f32 = undefined;
                for (@as([n]f32, d.x), @as([n]f32, d.y), @as([n]f32, d.z), &twinkle) |x, y, z, *t| t.* = stars(.{ x, y, z, 0 });
                c = c.add(V3.splat(.{ 1, 1, 1 }).scale(@as(F, twinkle) * f(s.night) * L.smoothstep(0.02, 0.25, d.y)));
            }
            return c;
        }

        /// How much of the sun reaches each point: four looks at the shadow map, blended.
        fn sunlight(s: *const Stage, p: V3, normal: V3) F {
            const l = &s.lens;
            const q = p.mad(normal, f(0.05)).sub(v3(l.origin));
            const x = f(l.cx - 0.5) + q.dot(v3(l.right)) * f(l.focal);
            const y = f(l.cy - 0.5) - q.dot(v3(l.up)) * f(l.focal);
            const d = f(1.0006) - q.dot(v3(l.forward)) * f(1 / l.far);
            const w: f32 = @floatFromInt(s.shadow.width - 2);
            const inside = both(both(x >= f(0), y >= f(0)), both(x < f(w), y < f(w)));
            const cx = @floor(L.clamp(x, 0, w));
            const cy = @floor(L.clamp(y, 0, w));
            const ix: [n]u32 = @as(L.U, @intFromFloat(cx));
            const iy: [n]u32 = @as(L.U, @intFromFloat(cy));
            var t: [4][n]f32 = undefined;
            const m = s.shadow;
            for (0..n) |k| {
                t[0][k] = m.depth[m.at(ix[k], iy[k])];
                t[1][k] = m.depth[m.at(ix[k] + 1, iy[k])];
                t[2][k] = m.depth[m.at(ix[k], iy[k] + 1)];
                t[3][k] = m.depth[m.at(ix[k] + 1, iy[k] + 1)];
            }
            var lit: [4]F = undefined;
            for (&lit, t) |*a, v| a.* = sel(@as(F, v) <= d, f(1), f(0));
            const u = x - cx;
            const v = y - cy;
            return sel(inside, L.mix(L.mix(lit[0], lit[1], u), L.mix(lit[2], lit[3], u), v), f(1));
        }

        fn solid(s: *const Stage, p: V3, normal: V3, base: V3) V3 {
            const sky = &s.sky;
            const facing = @max(normal.dot(v3(sky.sun)), f(0));
            const sun = if (L.any(facing > f(0))) facing * sunlight(s, p, normal) else f(0);
            var light = V3.mix3(v3(sky.bounce), v3(sky.ambient), f(0.5) + f(0.5) * normal.y).mad(v3(sky.sun_color), sun);
            if (sky.night > 0.01) {
                // Lamplight around the houses.
                for (s.world.homes[0..s.world.n_homes]) |h| {
                    const v = v3(h).sub(p);
                    const up = v.y + f(0.4);
                    const r2 = v.x * v.x + up * up + v.z * v.z;
                    light = light.mad(v3(.{ 0.55, 0.275, 0.1, 0 }), f(sky.night) * @max(f(1) - r2 * f(1.0 / 9.0), f(0)) / (f(0.6) + r2));
                }
                light = light.mad(beam_color, beam(s, p) * f(1.4));
            }
            // Sand darkens where the sea wets it.
            const wet = sel(both(p.y < f(0.2), normal.y > f(0.6)), f(0.62) + f(0.38) * L.smoothstep(0.02, 0.2, p.y), f(1));
            return base.mul(light).scale(wet);
        }

        const beam_color = V3.splat(.{ 1.0, 0.88, 0.6 });

        /// The lighthouse's two turning beams, where they touch something.
        fn beam(s: *const Stage, p: V3) F {
            const x = p.x - f(s.world.lamp[0]);
            const z = p.z - f(s.world.lamp[2]);
            const r = @sqrt(x * x + z * z);
            const a = s.time * 0.8;
            const across = @min(@abs(x * f(@sin(a)) - z * f(@cos(a))) / (f(0.6) + f(0.11) * r), f(1));
            const k = f(1) - across * across;
            return f(s.sky.night * 7) * k * k / (f(3) + r) * @min(f(1), r * f(1.0 / 3.0));
        }

        fn heights(s: *const Stage, x: F, z: F) F {
            var out: [n]f32 = undefined;
            for (@as([n]f32, x), @as([n]f32, z), &out) |a, b, *o| o.* = s.world.heightAt(a, b);
            return out;
        }

        fn water(s: *const Stage, p: V3, d: V3, dist: F) V3 {
            const sky = &s.sky;
            const t = s.time;
            // Waves are slopes only; the surface itself is flat. They fade before they shimmer.
            const calm = f(1) / (f(1) + dist * f(0.018));
            var gx = f(0);
            var gz = f(0);
            const waves = [_][4]f32{ .{ 0.8, 0.6, 0.207, 0.175 }, .{ -0.5, 0.86, 0.334, 0.239 }, .{ 0.97, -0.26, 0.589, 0.35 }, .{ -0.7, -0.71, 0.971, 0.493 }, .{ 0.2, 0.98, 1.544, 0.684 } };
            for (waves, 0..) |q, i| {
                const bend = L.waveTurn(p.x * f(0.049 * q[1]) + p.z * f(0.043) + f(0.16 * @as(f32, @floatFromInt(i))));
                const w = L.waveTurn((p.x * f(q[0]) + p.z * f(q[1])) * f(q[2]) + f(t * q[3]) + bend * f(0.27)) * f(0.022);
                gx += w * f(q[0]);
                gz += w * f(q[1]);
            }
            const nw = (V3{ .x = gx * calm, .y = f(1), .z = gz * calm }).normalize();
            const floor = heights(s, p.x, p.z);
            const depth = @max(-floor, f(0));
            const through = depth / @max(-d.y, f(0.12));

            const lit = sunlight(s, p, .splat(.{ 0, 1, 0 }));
            const light = v3(sky.ambient).mad(v3(sky.sun_color), f(0.75 * @max(sky.sun[1], 0)) * (f(0.35) + f(0.65) * lit));
            const bed = v3(hexv(0xd8c79a)).mul(light);
            const deep = v3(hexv(0x0b4468)).mul(light);
            const shallow = v3(hexv(0x2fb5a8)).mul(light);
            const body = V3.mix3(shallow, deep, f(1) - L.fadeExp(depth * f(0.85)));
            var c = V3{
                .x = L.mix(body.x, bed.x, L.fadeExp(through * f(1.9))),
                .y = L.mix(body.y, bed.y, L.fadeExp(through * f(0.75))),
                .z = L.mix(body.z, bed.z, L.fadeExp(through * f(0.62))),
            };

            // The mirror: the island if a ray off the water meets it, else the sky.
            const dn = d.dot(nw);
            var r = d.mad(nw, f(-2) * dn);
            r.y = @abs(r.y);
            const m = f(1) - L.clamp(-dn, 0, 1);
            const m2 = m * m;
            const fresnel = f(0.03) + f(0.97) * m2 * m2 * m;
            var mirror = skyColor(sky, r, false);
            if (L.any(p.x * p.x + p.z * p.z < f(45 * 45))) {
                const sunny = v3(sky.ambient).mad(v3(sky.sun_color), f(0.4 * @max(sky.sun[1], 0.1)));
                var step: f32 = 0.5;
                var far: f32 = 0.4;
                var open: B = @splat(true);
                for (0..11) |_| {
                    const q = p.mad(r, f(far));
                    const h = heights(s, q.x, q.z);
                    const hit = both(open, q.y < h);
                    if (L.any(hit)) {
                        const g = V3.select(h < f(0.6), v3(hexv(0xcdb98a)), V3.select(h < f(4.5), v3(hexv(0x55752f)), v3(hexv(0x7d766c))));
                        mirror = V3.select(hit, g.mul(sunny), mirror);
                        open = both(open, L.not(hit));
                    }
                    open = both(open, q.y < f(11));
                    if (!L.any(open)) break;
                    far += step;
                    step *= 1.38;
                }
            }
            c = V3.mix3(c, mirror, fresnel);

            // The sun's path on the water.
            const half = v3(sky.sun).sub(d).normalize();
            const k = @max(half.dot((V3{ .x = gx * f(1.6), .y = f(1), .z = gz * f(1.6) }).normalize()), f(0));
            const k2 = k * k;
            const k8 = k2 * k2 * k2 * k2;
            const k16 = k8 * k8;
            const k64 = k16 * k16 * k16 * k16;
            const k256 = k64 * k64 * k64 * k64;
            c = c.mad(v3(sky.sun_color), (k256 * f(1.6) + k64 * f(0.12)) * lit);

            // Foam: a line at the shore, and bands that roll in.
            const near = both(floor > f(-0.62), floor < f(0.3));
            if (L.any(near)) {
                var noise: [n]f32 = undefined;
                for (@as([n]f32, p.x), @as([n]f32, p.z), &noise) |x, z, *o| o.* = wd.fbm(x * 1.7, z * 1.7 + t * 0.12, 3, 2) * 0.16;
                const ragged: F = noise;
                const edge = f(1) - L.smoothstep(0.02, 0.11, depth + ragged * f(0.5));
                const turn = depth * f(1.43) + f(t * 0.143) + ragged * f(1.43);
                const band = L.smoothstep(0.8, 0.97, L.waveTurn(turn)) * (f(1) - L.smoothstep(0.08, 0.55, depth)) * L.smoothstep(-0.2, 0.3, ragged * f(4) + f(0.35));
                const white = v3(sky.ambient).mad(v3(sky.sun_color), f(0.27) * (f(0.4) + f(0.6) * lit));
                c = V3.mix3(c, white, sel(near, L.clamp(edge + band * f(0.75), 0, 0.92), f(0)));
            }
            if (sky.night > 0.01) c = c.mad(v3(hexv(0x4f8f8f)), beam(s, p) * f(0.5));
            return c;
        }
    };
}

fn stars(d: V) f32 {
    const p = d * splat(150);
    const f = @floor(p);
    var h: u32 = 0;
    inline for (0..3) |i| h = (h ^ @as(u32, @bitCast(@as(i32, @intFromFloat(f[i]))))) *% 0x9e3779b1 ^ (h >> 13);
    h = (h ^ (h >> 15)) *% 0x2c1b3c6d;
    if (h >> 22 > 4) return 0;
    const q = p - f - splat(0.5);
    const near = @max(0, 1 - @sqrt(dot(q, q)) * 2.4);
    return near * (0.5 + @as(f32, @floatFromInt(h & 255)) / 255.0);
}

/// Linear light to a pixel: the ACES film curve and a gamma from two square roots.
pub fn develop(c: V) u32 {
    const e = @max(c, splat(0)) * splat(0.54);
    const a = (e * (e * splat(2.51) + splat(0.03))) / (e * (e * splat(2.43) + splat(0.59)) + splat(0.14));
    const x = @min(a, splat(1));
    const r = @sqrt(x);
    const g = @min(r * splat(0.62) + @sqrt(r) * splat(0.46) - splat(0.08), splat(1));
    const q: @Vector(4, u32) = @intFromFloat(@max(g, splat(0)) * splat(255) + splat(0.5));
    return 0xff00_0000 | q[0] << 16 | q[1] << 8 | q[2];
}

test "the sky is continuous through the day" {
    var last = Sky.at(0);
    var h: f32 = 0;
    while (h < 24) : (h += 0.01) {
        const s = Sky.at(h);
        inline for (.{ "sun_color", "zenith", "horizon", "ambient" }) |n| {
            try std.testing.expect(@reduce(.Max, @abs(@field(s, n) - @field(last, n))) < 0.12);
        }
        last = s;
    }
}
