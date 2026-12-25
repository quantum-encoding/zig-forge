//! ICC profiles (ICC.1, versions 2 and 4) to sRGB: grey, RGB by matrix and curves, and RGB or
//! CMYK by the tables of A2B0 (lut8Type, lut16Type, lutAToBType). Perceptual intent, no black
//! point compensation. A profile is untrusted: anything out of place in it is `error.Unusable`,
//! and the caller shows the picture without it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");

pub const Error = error{ OutOfMemory, Unusable };

const Matrix = [3][3]f32;

/// sRGB's primaries, adapted to D50 by the Bradford method, as in IEC 61966-2-1's profile.
const srgb_to_xyz: Matrix = .{ .{ 0.4360747, 0.3850649, 0.1430804 }, .{ 0.2225045, 0.7168786, 0.0606169 }, .{ 0.0139322, 0.0971045, 0.7141733 } };
const d50 = [3]f32{ 0.9642, 1.0, 0.8249 };

fn invert(m: Matrix) ?Matrix {
    const c = struct {
        fn f(a: Matrix, i: usize, j: usize) f64 {
            const r = [2]usize{ (i + 1) % 3, (i + 2) % 3 };
            const k = [2]usize{ (j + 1) % 3, (j + 2) % 3 };
            return @as(f64, a[r[0]][k[0]]) * a[r[1]][k[1]] - @as(f64, a[r[0]][k[1]]) * a[r[1]][k[0]];
        }
    }.f;
    var det: f64 = 0;
    for (0..3) |j| det += m[0][j] * c(m, 0, j);
    if (!(@abs(det) > 1e-9)) return null;
    var out: Matrix = undefined;
    for (0..3) |i| for (0..3) |j| {
        out[i][j] = @floatCast(c(m, j, i) / det);
    };
    return out;
}

fn multiply(a: Matrix, b: Matrix) Matrix {
    var out: Matrix = undefined;
    for (&out, a) |*r, x| for (r, 0..) |*v, j| {
        v.* = x[0] * b[0][j] + x[1] * b[1][j] + x[2] * b[2][j];
    };
    return out;
}

fn apply(m: Matrix, v: [3]f32) [3]f32 {
    var out: [3]f32 = undefined;
    for (&out, m) |*o, r| o.* = r[0] * v[0] + r[1] * v[1] + r[2] * v[2];
    return out;
}

/// Between 0 and 1, whatever comes in.
fn unit(v: f32) f32 {
    return if (v > 0) @min(v, 1) else 0;
}

fn srgbDecode(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

fn srgbEncode(v: f32) f32 {
    return if (v <= 0.0031308) v * 12.92 else 1.055 * std.math.pow(f32, v, 1.0 / 2.4) - 0.055;
}

const Curve = union(enum) {
    identity,
    /// g, a, b, c, d, e, f of the general parametric curve: (aX+b)^g+e from d on, cX+f below it.
    parametric: [7]f32,
    bytes: []const u8,
    /// Big-endian 16-bit numbers.
    words: []const u8,

    /// Reads a curve; gives it and its length in bytes.
    fn read(d: []const u8) Error!struct { Curve, usize } {
        if (d.len < 12) return error.Unusable;
        if (std.mem.eql(u8, d[0..4], "curv")) {
            const n = std.mem.readInt(u32, d[8..12], .big);
            if (n > (d.len - 12) / 2) return error.Unusable;
            const table = d[12..][0 .. n * 2];
            const size = 12 + table.len;
            if (n == 0) return .{ .identity, size };
            if (n == 1) return .{ .{ .parametric = .{ @as(f32, @floatFromInt(std.mem.readInt(u16, table[0..2], .big))) / 256, 1, 0, 0, 0, 0, 0 } }, size };
            return .{ .{ .words = table }, size };
        }
        if (!std.mem.eql(u8, d[0..4], "para")) return error.Unusable;
        const kind = std.mem.readInt(u16, d[8..10], .big);
        if (kind > 4) return error.Unusable;
        const n = ([5]usize{ 1, 3, 4, 5, 7 })[kind];
        if (d.len < 12 + n * 4) return error.Unusable;
        var p: [7]f32 = @splat(0);
        for (p[0..n], 0..) |*v, i| v.* = fixed(d[12 + i * 4 ..][0..4]);
        const g = p[0];
        const all: [7]f32 = switch (kind) {
            0 => .{ g, 1, 0, 0, 0, 0, 0 },
            1, 2 => blk: {
                if (p[1] == 0) return error.Unusable;
                break :blk .{ g, p[1], p[2], 0, -p[2] / p[1], p[3], p[3] };
            },
            3 => .{ g, p[1], p[2], p[3], p[4], 0, 0 },
            else => p,
        };
        return .{ .{ .parametric = all }, 12 + n * 4 };
    }

    fn at(c: Curve, x_: f32) f32 {
        const x = unit(x_);
        switch (c) {
            .identity => return x,
            .parametric => |p| {
                if (x < p[4]) return unit(p[3] * x + p[6]);
                const base = p[1] * x + p[2];
                return unit((if (base > 0) std.math.pow(f32, base, p[0]) else 0) + p[5]);
            },
            inline .bytes, .words => |t, kind| {
                const width = if (kind == .words) 2 else 1;
                const n = t.len / width;
                const f = x * @as(f32, @floatFromInt(n - 1));
                const i: usize = @intFromFloat(f);
                const a = number(t, i, width);
                if (i + 1 >= n) return a;
                return a + (number(t, i + 1, width) - a) * (f - @as(f32, @floatFromInt(i)));
            },
        }
    }
};

/// The number at `i` in a table of `width` bytes each, as a part of 1.
fn number(t: []const u8, i: usize, width: usize) f32 {
    if (width == 1) return @as(f32, @floatFromInt(t[i])) / 255;
    return @as(f32, @floatFromInt(std.mem.readInt(u16, t[i * 2 ..][0..2], .big))) / 65535;
}

/// An s15Fixed16Number.
fn fixed(d: *const [4]u8) f32 {
    return @as(f32, @floatFromInt(std.mem.readInt(i32, d, .big))) / 65536;
}

const Profile = struct {
    d: []const u8,

    fn tag(p: Profile, name: *const [4]u8) ?[]const u8 {
        const n = @min(std.mem.readInt(u32, p.d[128..132], .big), 200);
        for (0..n) |i| {
            const at = 132 + i * 12;
            if (p.d.len - at < 12) return null;
            const e = p.d[at..][0..12];
            if (!std.mem.eql(u8, e[0..4], name)) continue;
            const from = std.mem.readInt(u32, e[4..8], .big);
            const size = std.mem.readInt(u32, e[8..12], .big);
            if (from > p.d.len or size > p.d.len - from) return null;
            return p.d[from..][0..size];
        }
        return null;
    }

    fn curve(p: Profile, name: *const [4]u8) Error!Curve {
        return (try Curve.read(p.tag(name) orelse return error.Unusable))[0];
    }

    fn xyz(p: Profile, name: *const [4]u8) Error![3]f32 {
        const d = p.tag(name) orelse return error.Unusable;
        if (d.len < 20 or !std.mem.eql(u8, d[0..4], "XYZ ")) return error.Unusable;
        return .{ fixed(d[8..12]), fixed(d[12..16]), fixed(d[16..20]) };
    }
};

/// A lookup table from device colour to the connection space.
const Lut = struct {
    inputs: usize,
    lab: bool,
    /// lut16Type writes Lab with 0xff00 for 100, whatever the profile's version.
    legacy: bool = false,
    a: [4][256]f32 = undefined,
    grid: [4]usize = @splat(1),
    /// Table values, `width` bytes each; empty when there is no table.
    table: []const u8 = &.{},
    width: usize = 1,
    m: [3]Curve = @splat(.identity),
    matrix: Matrix = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    offset: [3]f32 = @splat(0),
    b: [3]Curve = @splat(.identity),

    fn read(d: []const u8, inputs: usize, lab: bool) Error!Lut {
        if (d.len < 32 or d[8] != inputs or d[9] != 3) return error.Unusable;
        var l: Lut = .{ .inputs = inputs, .lab = lab };
        const kind = d[0..4];
        if (std.mem.eql(u8, kind, "mAB ")) {
            try l.readParts(d);
            return l;
        }
        const wide = std.mem.eql(u8, kind, "mft2");
        if (!wide and !std.mem.eql(u8, kind, "mft1")) return error.Unusable;
        l.width = if (wide) 2 else 1;
        l.legacy = wide;
        if (d.len < 52) return error.Unusable;
        const in: usize = if (wide) std.mem.readInt(u16, d[48..50], .big) else 256;
        const out: usize = if (wide) std.mem.readInt(u16, d[50..52], .big) else 256;
        if (in < 2 or in > 4096 or out < 2 or out > 4096) return error.Unusable;
        var rest = d[if (wide) 52 else 48..];
        for (0..inputs) |i| l.sample(i, try curveOf(&rest, in, l.width));
        l.grid = @splat(d[10]);
        try l.takeTable(&rest);
        for (&l.b) |*c| c.* = try curveOf(&rest, out, l.width);
        return l;
    }

    fn curveOf(rest: *[]const u8, n: usize, width: usize) Error!Curve {
        if (rest.len < n * width) return error.Unusable;
        const t = rest.*[0 .. n * width];
        rest.* = rest.*[t.len..];
        return if (width == 2) .{ .words = t } else .{ .bytes = t };
    }

    fn sample(l: *Lut, i: usize, c: Curve) void {
        for (&l.a[i], 0..) |*v, k| v.* = c.at(@as(f32, @floatFromInt(k)) / 255);
    }

    fn takeTable(l: *Lut, rest: *[]const u8) Error!void {
        var n: usize = 3 * l.width;
        for (l.grid[0..l.inputs]) |g| {
            if (g < 2) return error.Unusable;
            // At most 255^4 * 6, which 64 bits hold; and no more than there is.
            n = std.math.mul(usize, n, g) catch return error.Unusable;
        }
        if (n > rest.len) return error.Unusable;
        l.table = rest.*[0..n];
        rest.* = rest.*[n..];
    }

    fn readParts(l: *Lut, d: []const u8) Error!void {
        const part = struct {
            fn f(x: []const u8, at: usize) Error!?[]const u8 {
                const from = std.mem.readInt(u32, x[at..][0..4], .big);
                if (from == 0) return null;
                if (from > x.len) return error.Unusable;
                return x[from..];
            }
            fn curves(x: []const u8, out: []Curve) Error!void {
                var rest = x;
                for (out) |*c| {
                    c.*, const n = try Curve.read(rest);
                    rest = rest[@min(rest.len, std.mem.alignForward(usize, n, 4))..];
                }
            }
        };
        try part.curves(try part.f(d, 12) orelse return error.Unusable, &l.b);
        if (try part.f(d, 16)) |x| {
            if (x.len < 48) return error.Unusable;
            for (0..9) |i| l.matrix[i / 3][i % 3] = fixed(x[i * 4 ..][0..4]);
            for (&l.offset, 0..) |*o, i| o.* = fixed(x[36 + i * 4 ..][0..4]);
        }
        if (try part.f(d, 20)) |x| try part.curves(x, &l.m);
        const table = try part.f(d, 24) orelse {
            // Without a table the A curves have no place either.
            if (l.inputs != 3) return error.Unusable;
            for (0..3) |i| l.sample(i, .identity);
            return;
        };
        if (table.len < 20) return error.Unusable;
        for (l.grid[0..l.inputs], table[0..l.inputs]) |*g, v| g.* = v;
        l.width = table[16];
        if (l.width != 1 and l.width != 2) return error.Unusable;
        var rest = table[20..];
        try l.takeTable(&rest);
        var a: [4]Curve = @splat(.identity);
        try part.curves(try part.f(d, 28) orelse return error.Unusable, a[0..l.inputs]);
        for (0..l.inputs) |i| l.sample(i, a[i]);
    }

    fn node(l: *const Lut, i: usize) [3]f32 {
        return .{ number(l.table, i, l.width), number(l.table, i + 1, l.width), number(l.table, i + 2, l.width) };
    }

    /// Tetrahedral interpolation over the last three inputs, from the entry `base` on.
    fn tetrahedral(l: *const Lut, base: usize, v: [3]f32) [3]f32 {
        const g = l.grid[l.inputs - 3 .. l.inputs];
        const step = [3]usize{ g[1] * g[2] * 3, g[2] * 3, 3 };
        var at = base;
        var part: [3]f32 = undefined;
        var up: [3]usize = undefined;
        for (v, 0..) |x, i| {
            const f = x * @as(f32, @floatFromInt(g[i] - 1));
            const k: usize = @intFromFloat(f);
            part[i] = f - @as(f32, @floatFromInt(k));
            at += k * step[i];
            up[i] = if (k + 1 < g[i]) step[i] else 0;
        }
        // From the near corner to the far one along the edges, the longest way first.
        var order = [3]u8{ 0, 1, 2 };
        if (part[order[0]] < part[order[1]]) std.mem.swap(u8, &order[0], &order[1]);
        if (part[order[1]] < part[order[2]]) std.mem.swap(u8, &order[1], &order[2]);
        if (part[order[0]] < part[order[1]]) std.mem.swap(u8, &order[0], &order[1]);
        var from = l.node(at);
        var out = from;
        for (order) |i| {
            at += up[i];
            const to = l.node(at);
            for (&out, from, to) |*o, a, b| o.* += (b - a) * part[i];
            from = to;
        }
        return out;
    }

    fn toXyz(l: *const Lut, px: [4]u8) [3]f32 {
        var v: [3]f32 = undefined;
        if (l.table.len == 0) {
            for (&v, 0..) |*o, i| o.* = l.a[i][px[i]];
        } else if (l.inputs == 3) {
            v = l.tetrahedral(0, .{ l.a[0][px[0]], l.a[1][px[1]], l.a[2][px[2]] });
        } else {
            const f = l.a[0][px[0]] * @as(f32, @floatFromInt(l.grid[0] - 1));
            const k: usize = @intFromFloat(f);
            const rest: [3]f32 = .{ l.a[1][px[1]], l.a[2][px[2]], l.a[3][px[3]] };
            const step = l.grid[1] * l.grid[2] * l.grid[3] * 3;
            v = l.tetrahedral(k * step, rest);
            const part = f - @as(f32, @floatFromInt(k));
            if (part > 0) for (&v, l.tetrahedral((k + 1) * step, rest)) |*o, b| {
                o.* += (b - o.*) * part;
            };
        }
        for (&v, l.m) |*o, c| o.* = c.at(o.*);
        v = apply(l.matrix, v);
        for (&v, l.offset, l.b) |*o, add, c| o.* = c.at(o.* + add);
        if (!l.lab) {
            for (&v) |*o| o.* *= 1 + 32767.0 / 32768.0;
            return v;
        }
        if (l.legacy) for (&v) |*o| {
            o.* *= 65535.0 / 65280.0;
        };
        const y = (v[0] * 100 + 16) / 116;
        const back = struct {
            fn f(t: f32) f32 {
                return if (t > 24.0 / 116.0) t * t * t else (t - 16.0 / 116.0) * 108.0 / 841.0;
            }
        }.f;
        return .{
            d50[0] * back(y + (v[1] * 255 - 128) / 500),
            back(y),
            d50[2] * back(y - (v[2] * 255 - 128) / 200),
        };
    }
};

/// A way from a file's samples to sRGB.
pub const Transform = struct {
    how: How,
    from_xyz: Matrix,
    /// sRGB values for light in 65536 steps.
    encode: []u8,

    const How = union(enum) {
        gray: [256]f32,
        matrix: struct { curves: [3][256]f32, m: Matrix },
        lut: Lut,
    };

    /// Null when the profile says what sRGB says.
    pub fn init(gpa: Allocator, d: []const u8, space: types.Raw.Space) Error!?*Transform {
        if (d.len < 132 or !std.mem.eql(u8, d[36..40], "acsp")) return error.Unusable;
        const p: Profile = .{ .d = d };
        const device = d[16..20];
        const lab = std.mem.eql(u8, d[20..24], "Lab ");
        if (!lab and !std.mem.eql(u8, d[20..24], "XYZ ")) return error.Unusable;
        const cmyk = std.mem.eql(u8, device, "CMYK");
        const gray = std.mem.eql(u8, device, "GRAY");
        if (!cmyk and !gray and !std.mem.eql(u8, device, "RGB ")) return error.Unusable;
        if (cmyk != (space == .cmyk) or (gray and space != .gray)) return error.Unusable;
        if (gray) {
            var t: [256]f32 = undefined;
            const c = try p.curve("kTRC");
            for (&t, 0..) |*v, i| {
                v.* = c.at(@as(f32, @floatFromInt(i)) / 255);
                // Such a curve gives lightness, not light.
                if (lab) v.* = if (v.* > 0.08) std.math.pow(f32, (v.* + 0.16) / 1.16, 3) else v.* * 100 / 903.2963;
            }
            if (isSrgb(&t)) return null;
            return try make(gpa, .{ .gray = t });
        }
        if (p.tag("A2B0")) |t| return try make(gpa, .{ .lut = try Lut.read(t, if (cmyk) 4 else 3, lab) });
        if (cmyk or lab) return error.Unusable;
        var how: How = .{ .matrix = undefined };
        const to = &how.matrix;
        inline for (.{ "rTRC", "gTRC", "bTRC" }, .{ "rXYZ", "gXYZ", "bXYZ" }, 0..) |c, x, i| {
            const curve = try p.curve(c);
            for (&to.curves[i], 0..) |*v, k| v.* = curve.at(@as(f32, @floatFromInt(k)) / 255);
            const v = try p.xyz(x);
            for (&to.m, v) |*r, e| r[i] = e;
        }
        return finish(gpa, how);
    }

    /// From primaries and an exponent.
    pub fn described(gpa: Allocator, k: types.Raw.Described) Error!?*Transform {
        // Within the 5% that libpng takes for the same, 1/2.2 means sRGB.
        const usual = @abs(k.gamma * 2.2 - 1) < 0.05;
        var how: How = .{ .matrix = .{ .curves = undefined, .m = srgb_to_xyz } };
        for (&how.matrix.curves[0], 0..) |*v, i| {
            const x = @as(f32, @floatFromInt(i)) / 255;
            v.* = if (usual) srgbDecode(x) else std.math.pow(f32, x, @floatCast(1 / k.gamma));
        }
        how.matrix.curves[1] = how.matrix.curves[0];
        how.matrix.curves[2] = how.matrix.curves[0];
        if (k.primaries) |p| how.matrix.m = try fromPrimaries(p);
        return finish(gpa, how);
    }

    fn finish(gpa: Allocator, how: How) Error!?*Transform {
        const p = &how.matrix;
        var same = true;
        for (p.m, srgb_to_xyz) |r, s| for (r, s) |a, b| {
            if (!std.math.isFinite(a) or @abs(a) > 16) return error.Unusable;
            same = same and @abs(a - b) < 0.003;
        };
        for (&p.curves) |*c| same = same and isSrgb(c);
        return if (same) null else try make(gpa, how);
    }

    fn make(gpa: Allocator, how: How) Error!*Transform {
        const t = try gpa.create(Transform);
        errdefer gpa.destroy(t);
        const encode = try gpa.alloc(u8, 65536);
        for (encode, 0..) |*o, i| o.* = @intFromFloat(srgbEncode(@as(f32, @floatFromInt(i)) / 65535) * 255 + 0.5);
        t.* = .{ .how = how, .from_xyz = invert(srgb_to_xyz).?, .encode = encode };
        if (how == .matrix) t.how.matrix.m = multiply(t.from_xyz, how.matrix.m);
        return t;
    }

    pub fn deinit(t: *Transform, gpa: Allocator) void {
        gpa.free(t.encode);
        gpa.destroy(t);
    }

    fn out(t: *const Transform, light: [3]f32) [3]u8 {
        var o: [3]u8 = undefined;
        for (&o, light) |*v, x| v.* = t.encode[@intFromFloat(unit(x) * 65535 + 0.5)];
        return o;
    }

    /// Convert RGBA pixels, or CMYK ones with 255 for no ink, which come out opaque.
    pub fn run(t: *const Transform, from: []const u8, to: []u8) void {
        std.debug.assert(from.len == to.len);
        var last: [4]u8 = undefined;
        var was: [4]u8 = undefined;
        var i: usize = 0;
        while (i < from.len) : (i += 4) {
            const p = from[i..][0..4].*;
            // Neighbours are often equal.
            if (i > 0 and std.mem.eql(u8, &p, &last)) {
                to[i..][0..4].* = was;
                continue;
            }
            last = p;
            switch (t.how) {
                .gray => |*g| {
                    const v = t.encode[@intFromFloat(unit(g[p[0]]) * 65535 + 0.5)];
                    was = .{ v, v, v, p[3] };
                },
                .matrix => |*m| was = t.out(apply(m.m, .{ m.curves[0][p[0]], m.curves[1][p[1]], m.curves[2][p[2]] })) ++ [1]u8{p[3]},
                .lut => |*l| {
                    const ink = l.inputs == 4;
                    const v = l.toXyz(if (ink) .{ 255 - p[0], 255 - p[1], 255 - p[2], 255 - p[3] } else p);
                    was = t.out(apply(t.from_xyz, v)) ++ [1]u8{if (ink) 255 else p[3]};
                },
            }
            to[i..][0..4].* = was;
        }
    }
};

/// Whether light for each of the 256 values is sRGB's, to less than half a step.
fn isSrgb(c: *const [256]f32) bool {
    for (c, 0..) |v, i| if (@abs(srgbEncode(unit(v)) * 255 - @as(f32, @floatFromInt(i))) > 0.5) return false;
    return true;
}

/// Light of three primaries that together make white, to XYZ under D50.
fn fromPrimaries(p: [4][2]f64) Error!Matrix {
    var xyz: [4][3]f32 = undefined;
    for (&xyz, p) |*o, v| {
        if (!(v[1] > 1e-4)) return error.Unusable;
        o.* = .{ @floatCast(v[0] / v[1]), 1, @floatCast((1 - v[0] - v[1]) / v[1]) };
    }
    var m: Matrix = undefined;
    for (0..3) |i| for (0..3) |j| {
        m[i][j] = xyz[j + 1][i];
    };
    const share = apply(invert(m) orelse return error.Unusable, xyz[0]);
    for (&m) |*r| for (r, share) |*v, s| {
        v.* *= s;
    };
    const bradford: Matrix = .{ .{ 0.8951, 0.2664, -0.1614 }, .{ -0.7502, 1.7135, 0.0367 }, .{ 0.0389, -0.0685, 1.0296 } };
    const white = apply(bradford, xyz[0]);
    const goal = apply(bradford, d50);
    var scale: Matrix = @splat(@splat(0));
    for (0..3) |i| {
        if (!(@abs(white[i]) > 1e-4)) return error.Unusable;
        scale[i][i] = goal[i] / white[i];
    }
    return multiply(multiply(multiply(invert(bradford).?, scale), bradford), m);
}
