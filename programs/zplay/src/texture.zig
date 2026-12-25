//! Pictures on meshes: a chain of halved copies made once on the CPU, so that both renderers read
//! the same texels, and the software renderer's way of reading them.

const std = @import("std");
const m = @import("math.zig");
const glb = @import("glb.zig");
const V = m.V;
const all = m.all;

pub const TextureId = enum(u16) { _ };
pub const max_textures = 256;

pub const Texture = struct {
    w: u32,
    h: u32,
    /// Colour, stored as sRGB; otherwise the numbers are what they say.
    srgb: bool,
    levels: u32,
    /// 0xAARRGGBB, every level after the one before.
    pixels: []u32,

    pub fn deinit(t: *Texture, gpa: std.mem.Allocator) void {
        gpa.free(t.pixels);
    }

    pub const Level = struct { w: u32, h: u32, pixels: []u32 };
    pub fn level(t: *const Texture, k: u32) Level {
        var at: usize = 0;
        for (0..k) |i| at += area(t.w, t.h, @intCast(i));
        return .{ .w = @max(t.w >> @intCast(k), 1), .h = @max(t.h >> @intCast(k), 1), .pixels = t.pixels[at..][0..area(t.w, t.h, k)] };
    }
    fn area(w: u32, h: u32, k: u32) usize {
        return @as(usize, @max(w >> @intCast(k), 1)) * @max(h >> @intCast(k), 1);
    }

    /// Copy a picture, halved until neither side is over `max_side`.
    pub fn init(gpa: std.mem.Allocator, from: glb.Image, srgb: bool, max_side: u32) !Texture {
        var now = Level{ .w = from.w, .h = from.h, .pixels = from.pixels };
        var held: ?[]u32 = null;
        defer if (held) |p| gpa.free(p);
        while (@max(now.w, now.h) > @max(max_side, 1)) {
            const next = Level{ .w = @max(now.w / 2, 1), .h = @max(now.h / 2, 1), .pixels = try gpa.alloc(u32, @as(usize, @max(now.w / 2, 1)) * @max(now.h / 2, 1)) };
            halve(now, next, srgb);
            if (held) |p| gpa.free(p);
            held = next.pixels;
            now = next;
        }
        var t = Texture{ .w = now.w, .h = now.h, .srgb = srgb, .levels = std.math.log2_int(u32, @max(now.w, now.h)) + 1, .pixels = undefined };
        var n: usize = 0;
        for (0..t.levels) |k| n += area(t.w, t.h, @intCast(k));
        t.pixels = try gpa.alloc(u32, n);
        @memcpy(t.level(0).pixels, now.pixels);
        for (1..t.levels) |k| halve(t.level(@intCast(k - 1)), t.level(@intCast(k)), srgb);
        return t;
    }

    /// Each texel is the mean light of the ones it covers: two a side, or three where a side is odd.
    fn halve(a: Level, b: Level, srgb: bool) void {
        for (0..b.h) |y| for (0..b.w) |x| {
            const x0 = x * a.w / b.w;
            const x1 = @max(((x + 1) * a.w + b.w - 1) / b.w, x0 + 1);
            const y0 = y * a.h / b.h;
            const y1 = @max(((y + 1) * a.h + b.h - 1) / b.h, y0 + 1);
            var sum: V = all(0);
            for (y0..y1) |j| for (x0..x1) |i| {
                sum += texel(a.pixels[j * a.w + i], srgb);
            };
            const c = sum / all(@floatFromInt((x1 - x0) * (y1 - y0)));
            var q: @Vector(4, u32) = @intFromFloat(@min(@max(c, all(0)), all(1)) * all(255) + all(0.5));
            if (srgb) q = .{ byte(c[0]), byte(c[1]), byte(c[2]), q[3] };
            b.pixels[y * b.w + x] = q[3] << 24 | q[0] << 16 | q[1] << 8 | q[2];
        };
    }

    /// Smoothly between texels and between levels. `lod` counts halvings from the full picture.
    pub fn sample(t: *const Texture, uv: [2]f32, lod: f32, wrap: [2]glb.Wrap) V {
        const top: f32 = @floatFromInt(t.levels - 1);
        const k = std.math.clamp(if (std.math.isNan(lod)) 0 else lod, 0, top);
        const a: u32 = @intFromFloat(k);
        const f = k - @floor(k);
        const c = t.smooth(a, uv, wrap);
        return if (f == 0) c else m.mix(c, t.smooth(a + 1, uv, wrap), f);
    }
    fn smooth(t: *const Texture, k: u32, uv: [2]f32, wrap: [2]glb.Wrap) V {
        const l = t.level(k);
        const x = along(uv[0], l.w, wrap[0]);
        const y = along(uv[1], l.h, wrap[1]);
        const p = l.pixels;
        const upper = m.mix(texel(p[y.a * l.w + x.a], t.srgb), texel(p[y.a * l.w + x.b], t.srgb), x.f);
        const lower = m.mix(texel(p[y.b * l.w + x.a], t.srgb), texel(p[y.b * l.w + x.b], t.srgb), x.f);
        return m.mix(upper, lower, y.f);
    }
    /// The two texels either side of a coordinate, and how far it is from the first.
    fn along(u: f32, n: u32, wrap: glb.Wrap) struct { a: usize, b: usize, f: f32 } {
        const side: f32 = @floatFromInt(n);
        // Whole turns change nothing when a picture repeats, and large numbers lose the rest.
        const v = switch (wrap) {
            .repeat => u - @floor(u),
            .clamp => std.math.clamp(u, 0, 1),
            .mirror => 1 - @abs(@mod(u, 2) - 1),
        };
        const x = (if (std.math.isFinite(v)) v else 0) * side - 0.5;
        const i: i64 = @intFromFloat(@floor(x));
        return .{ .a = fold(i, n, wrap), .b = fold(i + 1, n, wrap), .f = x - @floor(x) };
    }
    fn fold(i: i64, n: u32, wrap: glb.Wrap) usize {
        return @intCast(if (wrap == .repeat) @mod(i, n) else std.math.clamp(i, 0, n - 1));
    }
};

const light = table: {
    @setEvalBranchQuota(100_000);
    var t: [256]f32 = undefined;
    for (&t, 0..) |*x, i| {
        const c = @as(f32, @floatFromInt(i)) / 255;
        x.* = if (c <= 0.04045) c / 12.92 else std.math.pow(f32, (c + 0.055) / 1.055, 2.4);
    }
    break :table t;
};
/// The least light that rounds to each byte as sRGB, then one that nothing reaches. Made by the
/// compiler, so that every platform shrinks a picture to the same texels: `pow` ends in the C
/// library's `expf` in some builds and not in others, and they differ in the last digit.
const steps = table: {
    @setEvalBranchQuota(1_000_000);
    var t: [257]f32 = undefined;
    t[0] = 0;
    t[256] = std.math.inf(f32);
    // Floats from 0 up are in the order of their bits.
    var low: u32 = 0;
    for (t[1..256], 1..) |*x, k| {
        var high: u32 = @bitCast(@as(f32, 1));
        while (low < high) {
            const mid = low + (high - low) / 2;
            if (glb.encode(@bitCast(mid)) * 255 + 0.5 >= k) high = mid else low = mid + 1;
        }
        x.* = @bitCast(low);
    }
    break :table t;
};
/// The byte for the least light in each part of the range. The parts are narrower than any step.
const parts = 4096;
const first = table: {
    @setEvalBranchQuota(100_000);
    var t: [parts + 1]u8 = undefined;
    var k: u8 = 0;
    for (&t, 0..) |*x, i| {
        while (k < 255 and steps[k + 1] <= @as(f32, @floatFromInt(i)) / parts) k += 1;
        x.* = k;
    }
    break :table t;
};
/// Light from 0 up, as an sRGB byte.
inline fn byte(x: f32) u32 {
    const k: u32 = first[@intFromFloat(@min(x, 1) * parts)];
    return k + @intFromBool(x >= steps[k + 1]);
}
inline fn texel(c: u32, srgb: bool) V {
    const alpha = @as(f32, @floatFromInt(c >> 24)) / 255;
    if (srgb) return .{ light[c >> 16 & 255], light[c >> 8 & 255], light[c & 255], alpha };
    return V{ @floatFromInt(c >> 16 & 255), @floatFromInt(c >> 8 & 255), @floatFromInt(c & 255), 0 } / all(255) + V{ 0, 0, 0, alpha };
}

pub const Slot = struct { id: TextureId, wrap: [2]glb.Wrap };

/// What a mesh from a file is made of, with its pictures among the scene's.
pub const Material = struct {
    numbers: Numbers,
    maps: [kinds]?Slot = @splat(null),
    glass: bool = false,

    pub const kinds = 5;
    pub const Kind = enum(u3) { base, normal, rough, occlude, emissive };

    /// Read by the shaders as it is.
    pub const Numbers = extern struct {
        base: [4]f32 = .{ 1, 1, 1, 1 },
        emissive: [3]f32 = .{ 0, 0, 0 },
        metal: f32 = 0,
        rough: f32 = 1,
        bend: f32 = 1,
        occlude: f32 = 1,
        /// A bit for each map there is.
        has: u32 = 0,
    };
};

test "light becomes the byte its curve rounds to" {
    const t = std.testing;
    try t.expectEqual(@as(u32, 0), byte(0));
    try t.expectEqual(@as(u32, 255), byte(1));
    try t.expectEqual(@as(u32, 255), byte(1.0001));
    for (1..256) |k| {
        const x = steps[k];
        try t.expectEqual(@as(u32, @intCast(k)), byte(x));
        try t.expectEqual(@as(u32, @intCast(k - 1)), byte(std.math.nextAfter(f32, x, 0)));
        // The curve worked out at run time may be off in the last digit, not by more.
        try t.expectApproxEqAbs(@as(f32, @floatFromInt(k)) - 0.5, glb.encode(x) * 255, 1e-3);
    }
    // Every byte comes back from its own light.
    for (light, 0..) |x, k| try t.expectEqual(@as(u32, @intCast(k)), byte(x));
}

test "halving keeps the light, and reading between texels wraps as asked" {
    const t = std.testing;
    var px = [_]u32{ 0xffffffff, 0xff000000, 0xff000000, 0xffffffff, 0xffffffff, 0xff000000 };
    var a = try Texture.init(t.allocator, .{ .w = 2, .h = 3, .pixels = &px }, true, 8);
    defer a.deinit(t.allocator);
    try t.expectEqual(2, a.levels);
    // Half the light is 188 as sRGB, not 128.
    try t.expectEqual(@as(u32, 0xffbcbcbc), a.level(1).pixels[0]);
    var row = [_]u32{ 0xff000000, 0xffffffff };
    var b = try Texture.init(t.allocator, .{ .w = 2, .h = 1, .pixels = &row }, false, 8);
    defer b.deinit(t.allocator);
    const at = struct {
        fn f(q: *const Texture, u: f32, w: glb.Wrap) f32 {
            return q.sample(.{ u, 0.5 }, 0, .{ w, w })[0];
        }
    }.f;
    try t.expectApproxEqAbs(@as(f32, 0.5), at(&b, 0.5, .clamp), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 0), at(&b, 0, .clamp), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 0.5), at(&b, 3, .repeat), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 1), at(&b, 1.25, .mirror), 1e-6);
    try t.expectApproxEqAbs(@as(f32, 0), at(&b, 1.25, .repeat), 1e-6);
    // A picture over the limit comes in smaller.
    var big: [64]u32 = @splat(0xff336699);
    var c = try Texture.init(t.allocator, .{ .w = 16, .h = 4, .pixels = &big }, true, 4);
    defer c.deinit(t.allocator);
    try t.expectEqual(4, c.w);
    try t.expectEqual(1, c.h);
    try t.expectEqual(@as(u32, 0xff336699), c.pixels[0]);
}
