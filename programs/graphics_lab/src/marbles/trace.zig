//! The path tracer on the CPU. One function, `Tracer(n).trace`, follows n rays at once; with
//! n = 1 it is an ordinary scalar tracer. A ray that has ended stays in its lane, masked, until
//! all n have. `marbles.metal` is the same program for the GPU, with the same random numbers.

const std = @import("std");
const Lanes = @import("zplay_cpu").simd.Lanes;
const sc = @import("scene.zig");
const View = sc.View;
const Kind = sc.Kind;

pub const max_bounces = 7;
const eps = 1e-3;
const far = 1e9;
/// Brightest a single sample may be; keeps rare bright paths from leaving specks.
const max_sample = 12.0;

pub fn Tracer(comptime n: comptime_int) type {
    return struct {
        const L = Lanes(n);
        const F = L.F;
        const U = L.U;
        const B = L.B;
        const V3 = L.V3;
        const f = L.f;
        const u = L.u;
        const sel = L.sel;

        /// One random stream for each lane (PCG-RXS-M-XS).
        const Rng = struct {
            s: U,
            inline fn next(r: *Rng) F {
                r.s = r.s *% u(747796405) +% u(2891336453);
                const shift: @Vector(n, u5) = @intCast((r.s >> @splat(28)) +% u(4));
                var w = ((r.s >> shift) ^ r.s) *% u(277803737);
                w = (w >> @splat(22)) ^ w;
                // The top 24 bits, so the result stays below 1.
                return @as(F, @floatFromInt(w >> @splat(8))) * f(1.0 / 16777216.0);
            }
        };

        fn seedOf(px: U, py: U, sample: u32, seed: u32) U {
            var h = px +% py *% u(65537) +% u(sample *% 26699 +% seed *% 7919);
            h = (h ^ (h >> @splat(16))) *% u(0x45d9f3b);
            h = (h ^ (h >> @splat(16))) *% u(0x45d9f3b);
            return h ^ (h >> @splat(16));
        }

        fn v4(a: [4]f32) V3 {
            return .splat(a[0..3].*);
        }

        /// Light arriving from direction `d`. The key light is a soft-edged rectangle, the rim a
        /// round lamp low behind the marbles.
        inline fn sky(v: *const View, d: V3) V3 {
            const h = L.smoothstep(-0.05, 0.9, d.y);
            var c = V3.mix3(v4(v.horizon), v4(v.zenith), h);
            const k = d.dot(v4(v.key_dir));
            const inv = f(1) / @max(k, f(1e-3));
            const a = @abs(d.dot(v4(v.key_u))) * inv;
            const b = @abs(d.dot(v4(v.key_v))) * inv;
            const edge = L.smoothstep(sc.key_half[0], sc.key_half[0] - 0.06, a) * L.smoothstep(sc.key_half[1], sc.key_half[1] - 0.06, b);
            c = c.mad(v4(v.key), sel(k > f(0), edge, f(0)));
            const rim = L.smoothstep(0.93, 0.96, d.dot(v4(v.rim_dir)));
            return c.mad(v4(v.rim), rim);
        }

        inline fn unitVector(r: *Rng) V3 {
            const z = f(1) - f(2) * r.next();
            const s, const c = L.sinCosTurn(r.next());
            const q = @sqrt(@max(f(0), f(1) - z * z));
            return .{ .x = q * c, .y = q * s, .z = z };
        }

        /// Light along n rays through pixels (px, py), one sample each.
        pub fn trace(v: *const View, scene: *const sc.Scene, px: U, py: U, sample: u32) V3 {
            @setFloatMode(.optimized);
            const spheres = &scene.spheres;
            var rng = Rng{ .s = seedOf(px, py, sample, v.seed) };
            // A ray through a random point of the pixel and of the lens.
            const w = f(@floatFromInt(v.width));
            const h = f(@floatFromInt(v.height));
            const sx = (@as(F, @floatFromInt(px)) + rng.next()) / w * f(2) - f(1);
            const sy = f(1) - (@as(F, @floatFromInt(py)) + rng.next()) / h * f(2);
            const ls, const lc = L.sinCosTurn(rng.next());
            const lr = @sqrt(rng.next()) * f(v.lens);
            const right = v4(v.right).normalize();
            const up = v4(v.up).normalize();
            const to_focus = v4(v.forward).mad(v4(v.right), sx).mad(v4(v.up), sy).scale(f(v.focus));
            const lens = right.scale(lr * lc).mad(up, lr * ls);
            var o = v4(v.origin).add(lens);
            var d = to_focus.sub(lens).normalize();

            var light = V3.splat(.{ 0, 0, 0 });
            var through = V3.splat(.{ 1, 1, 1 });
            var alive: B = @splat(true);

            for (0..max_bounces) |bounce| {
                // The nearest sphere, all lanes against each in turn.
                var t = f(far);
                var id: U = @splat(0);
                for (scene.groups[0..scene.n_groups]) |*g| {
                    const go = o.sub(.splat(g.center));
                    const gb = go.dot(d);
                    const gq = go.sub(d.scale(gb));
                    const reach = f(g.radius);
                    // In front, near enough to the line, and not behind something already hit.
                    const near_line = gq.dot(gq) < reach * reach;
                    const ahead = L.both(gb < reach, -gb - reach < t);
                    if (!L.any(L.both(alive, L.both(near_line, ahead)))) continue;
                    for (g.first..g.first + g.count) |i| {
                        const s = &spheres[i];
                        const oc = o.sub(.splat(s.center));
                        const b = oc.dot(d);
                        const q = oc.sub(d.scale(b));
                        const disc = f(s.radius * s.radius) - q.dot(q);
                        const root = @sqrt(@max(disc, f(0)));
                        const near = -b - root;
                        const hit_t = sel(near > f(eps), near, root - b);
                        const hit = L.both(disc > f(0), L.both(hit_t > f(eps), hit_t < t));
                        t = sel(hit, hit_t, t);
                        id = @select(u32, hit, u(@intCast(i)), id);
                    }
                }
                const on_sphere = t < f(far);
                const floor_t = -o.y / sel(@abs(d.y) < f(1e-6), f(1e-6), d.y);
                const on_floor = L.both(floor_t > f(eps), floor_t < t);
                t = sel(on_floor, floor_t, t);

                const missed = L.both(alive, L.not(L.either(on_sphere, on_floor)));
                light = V3.select(missed, light.add(through.mul(sky(v, d))), light);
                alive = L.both(alive, L.not(missed));
                if (!L.any(alive)) break;

                const p = o.mad(d, t);
                // The vector unit has no gather, so each lane fetches its marble by itself.
                var center: [4]F = undefined;
                var color: [3]F = undefined;
                var rough: F = undefined;
                var kind: U = undefined;
                inline for (0..n) |k| {
                    const s = &spheres[id[k]];
                    inline for (0..3) |j| {
                        center[j][k] = s.center[j];
                        color[j][k] = s.color[j];
                    }
                    center[3][k] = s.radius;
                    rough[k] = s.rough;
                    kind[k] = s.kind;
                }
                const outward = p.sub(.{ .x = center[0], .y = center[1], .z = center[2] }).scale(f(1) / center[3]);
                const up3 = V3.splat(.{ 0, 1, 0 });
                const normal = V3.select(on_floor, up3, outward);
                var base = V3.select(on_floor, v4(v.floor), .{ .x = color[0], .y = color[1], .z = color[2] });
                rough = sel(on_floor, f(0.12), rough);
                kind = @select(u32, on_floor, u(Kind.glossy), kind);

                // The floor fades into the backdrop, so there is no horizon line.
                const out_from = @sqrt(p.x * p.x + p.z * p.z);
                const fade = sel(L.both(alive, on_floor), L.smoothstep(7, 20, out_from), f(0));
                light = light.add(through.mul(v4(v.horizon)).scale(fade));
                through = through.scale(f(1) - fade);

                const cos_in = d.dot(normal);
                const inside = cos_in > f(0);
                const nn = V3.select(inside, normal.scale(f(-1)), normal);
                const ci = @abs(cos_in);
                const mirror = d.mad(nn, f(2) * ci);
                const fuzz = unitVector(&rng);
                const shiny = mirror.mad(fuzz, rough).normalize();

                const is_metal = kind == u(Kind.metal);
                const is_glass = kind == u(Kind.glass);
                const pick = rng.next();

                // Glass bends the ray unless it reflects; Schlick with the exit angle inside.
                const eta = sel(inside, f(1.5), f(1.0 / 1.5));
                const k2 = f(1) - eta * eta * (f(1) - ci * ci);
                const ct = @sqrt(@max(k2, f(0)));
                const bent = d.scale(eta).add(nn.scale(eta * ci - ct)).normalize();
                const cf = sel(inside, ct, ci);
                const m1 = f(1) - L.clamp(cf, 0, 1);
                const m5 = m1 * m1 * m1 * m1 * m1;
                const fresnel = f(0.04) + f(0.96) * m5;
                // Reflect more often than the surface does and weigh it down: highlights are where
                // the eye sees noise.
                const p_coat = f(0.22) + f(0.7) * fresnel;
                const total = k2 < f(0);
                const reflects = L.either(total, pick < p_coat);
                const coat_weight = sel(total, f(1), fresnel / p_coat);
                const body_weight = (f(1) - fresnel) / (f(1) - p_coat);

                // Brighter at the middle than at the rim, like a lamp in a frosted shell.
                const glows = L.both(L.both(alive, kind == u(Kind.glow)), L.not(reflects));
                light = V3.select(glows, light.add(through.mul(base).scale(body_weight * (f(0.12) + f(0.88) * ci * ci))), light);
                alive = L.both(alive, L.not(glows));

                // The body under the coat scatters: half the time toward the key light, half by
                // the cosine, weighted by the balance heuristic.
                const lu = f(2) * rng.next() - f(1);
                const lv = f(2) * rng.next() - f(1);
                const to_key = v4(v.key_dir).mad(v4(v.key_u), lu * f(sc.key_half[0])).mad(v4(v.key_v), lv * f(sc.key_half[1])).normalize();
                const by_cos = nn.add(fuzz).normalize();
                const scatter = V3.select(rng.next() < f(0.5), to_key, by_cos);
                const cs = scatter.dot(nn);
                const kd = scatter.dot(v4(v.key_dir));
                const inv = f(1) / @max(kd, f(1e-3));
                const in_key = L.both(kd > f(1e-3), L.both(@abs(scatter.dot(v4(v.key_u))) * inv <= f(sc.key_half[0]), @abs(scatter.dot(v4(v.key_v))) * inv <= f(sc.key_half[1])));
                const area = 4 * sc.key_half[0] * sc.key_half[1];
                const pdf_key = sel(in_key, inv * inv * inv * f(1.0 / area), f(0));
                const lobe = @max(cs, f(0)) * f(1.0 / std.math.pi);
                const weight = lobe / @max(f(0.5) * (lobe + pdf_key), f(1e-6));

                const one = V3.splat(.{ 1, 1, 1 });
                const coat_tint = one.scale(coat_weight);
                const metal_tint = V3.mix3(base, one, m5);
                base = base.scale(weight * body_weight);
                var tint = V3.select(reflects, coat_tint, base);
                tint = V3.select(is_metal, metal_tint, tint);
                const glass_tint = (V3{ .x = color[0], .y = color[1], .z = color[2] }).scale(body_weight);
                tint = V3.select(is_glass, V3.select(reflects, coat_tint, glass_tint), tint);
                var out = V3.select(L.either(reflects, is_metal), shiny, scatter);
                out = V3.select(is_glass, V3.select(reflects, mirror, bent), out);

                through = V3.select(alive, through.mul(tint), through);
                d = out;
                o = p;
                // A direction that points into an opaque marble ends the path.
                const lost = L.both(L.not(is_glass), out.dot(nn) <= f(0));
                alive = L.both(alive, L.not(lost));

                if (bounce >= 2) {
                    const keep = L.clamp(@max(through.x, @max(through.y, through.z)), 0.05, 1);
                    const stays = rng.next() < keep;
                    through = V3.select(stays, through.scale(f(1) / keep), through);
                    alive = L.both(alive, stays);
                }
                if (!L.any(alive)) break;
            }
            const top = @max(light.x, @max(light.y, light.z));
            return light.scale(@min(f(1), f(max_sample) / @max(top, f(1e-6))));
        }

        /// Add `v.samples` samples to pixels `y0..y1` of `sums` (RGB and a count).
        pub fn rows(v: *const View, scene: *const sc.Scene, sums: [][4]f32, y0: usize, y1: usize) void {
            const lane: U = std.simd.iota(u32, n);
            for (y0..y1) |y| {
                const row = sums[y * v.width ..][0..v.width];
                var x: usize = 0;
                while (x < v.width) : (x += n) {
                    const px = u(@intCast(x)) + lane;
                    var sum = V3.splat(.{ 0, 0, 0 });
                    for (0..v.samples) |i| sum = sum.add(trace(v, scene, px, u(@intCast(y)), v.sample + @as(u32, @intCast(i))));
                    const r: [n]f32 = sum.x;
                    const g: [n]f32 = sum.y;
                    const b: [n]f32 = sum.z;
                    for (0..@min(n, v.width - x)) |k| {
                        const s = &row[x + k];
                        const add: [4]f32 = .{ r[k], g[k], b[k], @floatFromInt(v.samples) };
                        s.* = if (v.sample == 0) add else @as(@Vector(4, f32), s.*) + @as(@Vector(4, f32), add);
                    }
                }
            }
        }
    };
}

/// The ACES film curve (Narkowicz's fit) and sRGB, for one row of sums.
pub fn develop(sums: []const [4]f32, out: []u32) void {
    @setFloatMode(.optimized);
    const V = @Vector(4, f32);
    for (sums, out) |s, *p| {
        const c = @as(V, s) * @as(V, @splat(0.74 / @max(s[3], 1)));
        const a = (c * (c * @as(V, @splat(2.51)) + @as(V, @splat(0.03)))) / (c * (c * @as(V, @splat(2.43)) + @as(V, @splat(0.59))) + @as(V, @splat(0.14)));
        const x = @min(@max(a, @as(V, @splat(0))), @as(V, @splat(1)));
        // sRGB's curve from three square roots, within half a level of the exact one.
        const s1 = @sqrt(x);
        const s2 = @sqrt(s1);
        const s3 = @sqrt(s2);
        const e = @as(V, @splat(0.585122381)) * s1 + @as(V, @splat(0.783140355)) * s2 - @as(V, @splat(0.368262736)) * s3;
        const g = @select(f32, x < @as(V, @splat(0.0031308)), x * @as(V, @splat(12.92)), e);
        const q: @Vector(4, u32) = @intFromFloat(@min(@max(g, @as(V, @splat(0))), @as(V, @splat(1))) * @as(V, @splat(255)) + @as(V, @splat(0.5)));
        p.* = 0xff00_0000 | q[0] << 16 | q[1] << 8 | q[2];
    }
}
