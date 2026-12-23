//! Lanes: the arithmetic a kernel needs, for any vector width. `Lanes(1)` is the scalar program
//! and `Lanes(8)` the vector one, from the same source.

const std = @import("std");

pub fn Lanes(comptime n: comptime_int) type {
    return struct {
        pub const len = n;
        pub const F = @Vector(n, f32);
        pub const U = @Vector(n, u32);
        pub const I = @Vector(n, i32);
        pub const B = @Vector(n, bool);

        pub inline fn f(x: f32) F {
            return @splat(x);
        }
        pub inline fn u(x: u32) U {
            return @splat(x);
        }
        pub inline fn sel(m: B, a: F, b: F) F {
            return @select(f32, m, a, b);
        }
        pub inline fn both(a: B, b: B) B {
            return @select(bool, a, b, @as(B, @splat(false)));
        }
        pub inline fn either(a: B, b: B) B {
            return @select(bool, a, @as(B, @splat(true)), b);
        }
        pub inline fn not(a: B) B {
            return @select(bool, a, @as(B, @splat(false)), @as(B, @splat(true)));
        }
        pub inline fn any(a: B) bool {
            return @reduce(.Or, a);
        }
        pub inline fn clamp(x: F, lo: f32, hi: f32) F {
            return @min(@max(x, f(lo)), f(hi));
        }
        pub inline fn mix(a: F, b: F, t: F) F {
            return a + (b - a) * t;
        }
        pub inline fn smoothstep(lo: f32, hi: f32, x: F) F {
            const t = clamp((x - f(lo)) * f(1 / (hi - lo)), 0, 1);
            return t * t * (f(3) - f(2) * t);
        }

        /// Sine and cosine of a full turn times `t`, for t in 0..1. The builtin `@sin` calls libm
        /// once a lane; this stays in vector registers. Off by less than 1e-6.
        pub inline fn sinCosTurn(t: F) struct { F, F } {
            const q = @floor(t * f(4) + f(0.5));
            const r = (t * f(4) - q) * f(std.math.pi / 2.0);
            const r2 = r * r;
            const s = r * (f(1) + r2 * (f(-1.0 / 6.0) + r2 * (f(1.0 / 120.0) + r2 * f(-1.0 / 5040.0))));
            const c = f(1) + r2 * (f(-0.5) + r2 * (f(1.0 / 24.0) + r2 * (f(-1.0 / 720.0) + r2 * f(1.0 / 40320.0))));
            const k: U = @intFromFloat(q);
            const odd = (k & u(1)) == u(1);
            const sin = sel(odd, c, s);
            const cos = sel(odd, s, c);
            const sin_neg = (k & u(2)) != u(0);
            const cos_neg = ((k +% u(1)) & u(2)) != u(0);
            return .{ sel(sin_neg, -sin, sin), sel(cos_neg, -cos, cos) };
        }

        /// Near enough to the cosine of a full turn times `t` for waves and wobbles: parabolas,
        /// off by up to 0.06, for any t.
        pub inline fn waveTurn(t: F) F {
            const a = f(0.25) - @abs(t - @floor(t) - f(0.5));
            return -a * (f(8) - f(16) * @abs(a));
        }

        /// e to the minus x, for x >= 0, within 0.012.
        pub inline fn fadeExp(x: F) F {
            return f(1) / (f(1) + x * (f(1) + x * (f(0.5) + x * (f(1.0 / 6.0) + x * f(1.0 / 24.0)))));
        }

        pub const V3 = struct {
            x: F,
            y: F,
            z: F,

            pub inline fn splat(v: [3]f32) V3 {
                return .{ .x = f(v[0]), .y = f(v[1]), .z = f(v[2]) };
            }
            pub inline fn add(a: V3, b: V3) V3 {
                return .{ .x = a.x + b.x, .y = a.y + b.y, .z = a.z + b.z };
            }
            pub inline fn sub(a: V3, b: V3) V3 {
                return .{ .x = a.x - b.x, .y = a.y - b.y, .z = a.z - b.z };
            }
            pub inline fn mul(a: V3, b: V3) V3 {
                return .{ .x = a.x * b.x, .y = a.y * b.y, .z = a.z * b.z };
            }
            pub inline fn scale(a: V3, s: F) V3 {
                return .{ .x = a.x * s, .y = a.y * s, .z = a.z * s };
            }
            /// a + b * s
            pub inline fn mad(a: V3, b: V3, s: F) V3 {
                return .{ .x = @mulAdd(F, b.x, s, a.x), .y = @mulAdd(F, b.y, s, a.y), .z = @mulAdd(F, b.z, s, a.z) };
            }
            pub inline fn dot(a: V3, b: V3) F {
                return @mulAdd(F, a.x, b.x, @mulAdd(F, a.y, b.y, a.z * b.z));
            }
            pub inline fn cross(a: V3, b: V3) V3 {
                return .{ .x = a.y * b.z - a.z * b.y, .y = a.z * b.x - a.x * b.z, .z = a.x * b.y - a.y * b.x };
            }
            pub inline fn normalize(a: V3) V3 {
                return a.scale(f(1) / @sqrt(@max(a.dot(a), f(1e-20))));
            }
            pub inline fn select(m: B, a: V3, b: V3) V3 {
                return .{ .x = sel(m, a.x, b.x), .y = sel(m, a.y, b.y), .z = sel(m, a.z, b.z) };
            }
            pub inline fn mix3(a: V3, b: V3, t: F) V3 {
                return .{ .x = mix(a.x, b.x, t), .y = mix(a.y, b.y, t), .z = mix(a.z, b.z, t) };
            }
        };
    };
}

test "waveTurn and fadeExp stay near what they stand for" {
    const L = Lanes(1);
    var i: f32 = 0;
    while (i < 500) : (i += 1) {
        const t = i / 100 - 2;
        try std.testing.expectApproxEqAbs(@cos(t * std.math.tau), L.waveTurn(L.f(t))[0], 0.06);
        try std.testing.expectApproxEqAbs(@exp(-i / 60), L.fadeExp(L.f(i / 60))[0], 0.012);
    }
}

test "sinCosTurn against the standard library" {
    const L = Lanes(8);
    var i: f32 = 0;
    while (i < 1000) : (i += 8) {
        const t = (L.f(i) + L.F{ 0, 1, 2, 3, 4, 5, 6, 7 }) / L.f(1008);
        const s, const c = L.sinCosTurn(t);
        inline for (0..8) |k| {
            const a = @as(f64, t[k]) * std.math.tau;
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@sin(a))), s[k], 1e-6);
            try std.testing.expectApproxEqAbs(@as(f32, @floatCast(@cos(a))), c[k], 1e-6);
        }
    }
}
