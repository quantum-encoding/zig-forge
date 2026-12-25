//! JPEG: baseline and progressive Huffman-coded pictures, 8 bits a sample; grey, YCbCr, RGB
//! and (inverted) CMYK. Arithmetic coding and lossless modes are refused, as in browsers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const image = @import("image.zig");
const zr = @import("zraster");
const Error = image.Error;

pub const limits = struct {
    pub const max_scans = 100;
    /// Blocks decoded over all scans: many scans over a large picture end here.
    pub const max_blocks: u64 = 60_000_000;
};

const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const Huffman = struct {
    ok: bool = false,
    /// By the next 9 bits: length << 8 | symbol, or 0 when the code is longer.
    fast: [512]u16 = @splat(0),
    max_code: [18]i32 = @splat(-1),
    offset: [17]i32 = @splat(0),
    symbols: [256]u8 = @splat(0),

    fn build(counts: *const [16]u8, symbols: []const u8) Error!Huffman {
        var h: Huffman = .{ .ok = true };
        @memcpy(h.symbols[0..symbols.len], symbols);
        var code: i32 = 0;
        var k: i32 = 0;
        for (counts, 1..) |n, len| {
            h.offset[len] = k - code;
            for (0..n) |_| {
                if (code >= @as(i32, 1) << @intCast(len)) return error.BadImage;
                if (len <= 9) {
                    const first = @as(usize, @intCast(code)) << @intCast(9 - len);
                    for (h.fast[first..][0 .. @as(usize, 1) << @intCast(9 - len)]) |*f| f.* = @intCast(len << 8 | h.symbols[@intCast(k)]);
                }
                code += 1;
                k += 1;
            }
            h.max_code[len] = if (n > 0) code - 1 else -1;
            code <<= 1;
        }
        return h;
    }
};

const Component = struct {
    id: u8 = 0,
    h: u32 = 1,
    v: u32 = 1,
    tq: u8 = 0,
    /// Blocks stored across and down, padded to whole MCUs.
    bw: u32 = 0,
    bh: u32 = 0,
    /// Blocks that hold the picture, for scans of one component.
    sw: u32 = 0,
    sh: u32 = 0,
    coef: []i16 = &.{},
    pred: i32 = 0,
    td: u8 = 0,
    ta: u8 = 0,
};

/// The entropy-coded data, read bit by bit. Decoding a block works on a copy in a local, which the
/// compiler keeps in registers; behind a pointer, every bit taken would go through memory.
const Bits = struct {
    d: []const u8,
    i: usize = 2,
    bits: u32 = 0,
    have: u6 = 0,
    /// The data has run into a marker; zeros follow.
    marker: bool = false,

    /// By value, so that a reader held in a local can stay in registers.
    fn filled(from: Bits) Bits {
        var s = from;
        while (s.have <= 24) {
            var b: u8 = 0;
            if (!s.marker and s.i < s.d.len) {
                b = s.d[s.i];
                if (b == 0xff) {
                    const n = if (s.i + 1 < s.d.len) s.d[s.i + 1] else 0xd9;
                    if (n == 0) {
                        s.i += 2;
                    } else {
                        s.marker = true;
                        b = 0;
                    }
                } else s.i += 1;
            } else s.marker = true;
            s.bits |= @as(u32, b) << @intCast(24 - s.have);
            s.have += 8;
        }
        return s;
    }

    inline fn take(s: *Bits, n: u5) i32 {
        if (n == 0) return 0;
        if (s.have < n) s.* = s.filled();
        const v = s.bits >> @intCast(32 - @as(u6, n));
        s.bits <<= n;
        s.have -= n;
        return @intCast(v);
    }

    /// Read `n` bits as a signed value the JPEG way.
    inline fn extend(s: *Bits, n: u5) i32 {
        const v = s.take(n);
        return if (n > 0 and v < @as(i32, 1) << (n - 1)) v - (@as(i32, 1) << n) + 1 else v;
    }

    inline fn symbol(s: *Bits, h: *const Huffman) Error!u8 {
        if (s.have < 16) s.* = s.filled();
        const f = h.fast[s.bits >> 23];
        if (f != 0) {
            const len: u5 = @intCast(f >> 8);
            s.bits <<= len;
            s.have -= len;
            return @truncate(f);
        }
        var len: u5 = 10;
        while (len <= 16) : (len += 1) {
            const code: i32 = @intCast(s.bits >> @intCast(32 - @as(u6, len)));
            if (h.max_code[len] >= 0 and code <= h.max_code[len]) {
                s.bits <<= len;
                s.have -= len;
                return h.symbols[@intCast(std.math.clamp(code + h.offset[len], 0, 255))];
            }
        }
        return error.BadImage;
    }
};

const Decoder = struct {
    in: Bits,
    w: u32 = 0,
    h: u32 = 0,
    progressive: bool = false,
    n: usize = 0,
    comps: [4]Component = @splat(.{}),
    hmax: u32 = 1,
    vmax: u32 = 1,
    quant: [4][64]u16 = @splat(@splat(1)),
    dc: [4]Huffman = @splat(.{}),
    ac: [4]Huffman = @splat(.{}),
    restart: u32 = 0,
    adobe: ?u8 = null,
    blocks: u64 = 0,
    eob_run: u32 = 0,

    fn word(s: *Decoder) Error!u16 {
        if (s.in.d.len - s.in.i < 2) return error.BadImage;
        s.in.i += 2;
        return std.mem.readInt(u16, s.in.d[s.in.i - 2 ..][0..2], .big);
    }

    fn segment(s: *Decoder) Error![]const u8 {
        const n = try s.word();
        if (n < 2 or n - 2 > s.in.d.len - s.in.i) return error.BadImage;
        s.in.i += n - 2;
        return s.in.d[s.in.i - (n - 2) .. s.in.i];
    }

    // ---- entropy-coded data ----------------------------------------------------------------

    fn baseline(s: *Decoder, c: *Component, b: *[64]i16) Error!void {
        var in = s.in;
        defer s.in = in;
        const t = try in.symbol(&s.dc[c.td]);
        if (t > 15) return error.BadImage;
        c.pred +%= in.extend(@intCast(t));
        b[0] = @truncate(c.pred);
        var k: usize = 1;
        while (k < 64) {
            const rs = try in.symbol(&s.ac[c.ta]);
            const r = rs >> 4;
            const n: u5 = @intCast(rs & 15);
            if (n == 0) {
                if (r != 15) break;
                k += 16;
                continue;
            }
            k += r;
            if (k > 63) return error.BadImage;
            b[zigzag[k]] = @truncate(in.extend(n));
            k += 1;
        }
    }

    const Scan = struct { ss: usize, se: usize, ah: u4, al: u4 };

    fn progressiveBlock(s: *Decoder, c: *Component, b: *[64]i16, p: Scan) Error!void {
        var in = s.in;
        defer s.in = in;
        if (p.ss == 0) {
            if (p.ah == 0) {
                const t = try in.symbol(&s.dc[c.td]);
                if (t > 15) return error.BadImage;
                c.pred +%= in.extend(@intCast(t));
                b[0] = @truncate(c.pred << p.al);
            } else if (in.take(1) == 1) b[0] |= @as(i16, 1) << p.al;
            return;
        }
        if (p.ah == 0) {
            if (s.eob_run > 0) {
                s.eob_run -= 1;
                return;
            }
            var k = p.ss;
            while (k <= p.se) {
                const rs = try in.symbol(&s.ac[c.ta]);
                const r: u5 = @intCast(rs >> 4);
                const n: u5 = @intCast(rs & 15);
                if (n == 0) {
                    if (r < 15) {
                        s.eob_run = (@as(u32, 1) << r) - 1 + @as(u32, @intCast(in.take(r)));
                        return;
                    }
                    k += 16;
                    continue;
                }
                k += r;
                if (k > 63) return error.BadImage;
                b[zigzag[k]] = @truncate(in.extend(n) << p.al);
                k += 1;
            }
            return;
        }
        // Refinement: one more bit for coefficients already there, and a few new ones.
        const bit = @as(i16, 1) << p.al;
        var k = p.ss;
        if (s.eob_run == 0) while (k <= p.se) {
            const rs = try in.symbol(&s.ac[c.ta]);
            var r: u5 = @intCast(rs >> 4);
            var value: i16 = 0;
            if (rs & 15 == 0) {
                if (r < 15) {
                    s.eob_run = (@as(u32, 1) << r) + @as(u32, @intCast(in.take(r)));
                    break;
                }
            } else value = if (in.take(1) == 1) bit else -bit;
            while (k <= p.se) {
                const q = &b[zigzag[k]];
                k += 1;
                if (q.* != 0) {
                    refine(&in, q, bit);
                } else {
                    if (r == 0) {
                        q.* = value;
                        break;
                    }
                    r -= 1;
                }
            }
        };
        if (s.eob_run > 0) {
            while (k <= p.se) : (k += 1) {
                const q = &b[zigzag[k]];
                if (q.* != 0) refine(&in, q, bit);
            }
            s.eob_run -= 1;
        }
    }

    inline fn refine(in: *Bits, q: *i16, bit: i16) void {
        if (in.take(1) == 1 and q.* & bit == 0) q.* +%= if (q.* > 0) bit else -bit;
    }

    // ---- markers ---------------------------------------------------------------------------

    fn frame(s: *Decoder, gpa: Allocator, b: []const u8) Error!void {
        if (s.n != 0 or b.len < 6 or b[0] != 8) return error.BadImage;
        s.h = std.mem.readInt(u16, b[1..3], .big);
        s.w = std.mem.readInt(u16, b[3..5], .big);
        const n = b[5];
        if (n != 1 and n != 3 and n != 4) return error.Unsupported;
        if (b.len < 6 + @as(usize, n) * 3) return error.BadImage;
        try image.checkSize(s.w, s.h);
        for (s.comps[0..n], 0..) |*c, i| {
            const x = b[6 + i * 3 ..][0..3];
            c.* = .{ .id = x[0], .h = x[1] >> 4, .v = x[1] & 15, .tq = x[2] };
            if (c.h < 1 or c.h > 4 or c.v < 1 or c.v > 4 or c.tq > 3) return error.BadImage;
            s.hmax = @max(s.hmax, c.h);
            s.vmax = @max(s.vmax, c.v);
        }
        const mw = (s.w + 8 * s.hmax - 1) / (8 * s.hmax);
        const mh = (s.h + 8 * s.vmax - 1) / (8 * s.vmax);
        for (s.comps[0..n]) |*c| {
            c.bw = mw * c.h;
            c.bh = mh * c.v;
            c.sw = (((s.w * c.h + s.hmax - 1) / s.hmax) + 7) / 8;
            c.sh = (((s.h * c.v + s.vmax - 1) / s.vmax) + 7) / 8;
            c.coef = try gpa.alloc(i16, @as(usize, c.bw) * c.bh * 64);
            @memset(c.coef, 0);
        }
        s.n = n;
    }

    fn tables(s: *Decoder, b: []const u8) Error!void {
        var i: usize = 0;
        while (i < b.len) {
            if (b.len - i < 17) return error.BadImage;
            const id = b[i];
            const counts = b[i + 1 ..][0..16];
            var n: usize = 0;
            for (counts) |c| n += c;
            if (n > 256 or n > b.len - i - 17 or id & 15 > 3 or id >> 4 > 1) return error.BadImage;
            const h = try Huffman.build(counts, b[i + 17 ..][0..n]);
            if (id >> 4 == 0) s.dc[id & 15] = h else s.ac[id & 15] = h;
            i += 17 + n;
        }
    }

    fn quantization(s: *Decoder, b: []const u8) Error!void {
        var i: usize = 0;
        while (i < b.len) {
            const id = b[i];
            const wide = id >> 4 != 0;
            i += 1;
            const n: usize = if (wide) 128 else 64;
            if (id & 15 > 3 or b.len - i < n) return error.BadImage;
            for (0..64) |k| s.quant[id & 15][zigzag[k]] = if (wide) std.mem.readInt(u16, b[i + k * 2 ..][0..2], .big) else b[i + k];
            i += n;
        }
    }

    fn scan(s: *Decoder, b: []const u8) Error!void {
        if (s.n == 0 or b.len < 1) return error.BadImage;
        const n = b[0];
        if (n < 1 or n > s.n or b.len < 4 + @as(usize, n) * 2) return error.BadImage;
        var use: [4]*Component = undefined;
        for (0..n) |i| {
            const c = for (s.comps[0..s.n]) |*c| {
                if (c.id == b[1 + i * 2]) break c;
            } else return error.BadImage;
            for (use[0..i]) |u| if (u == c) return error.BadImage;
            c.td = b[2 + i * 2] >> 4;
            c.ta = b[2 + i * 2] & 15;
            if (c.td > 3 or c.ta > 3) return error.BadImage;
            use[i] = c;
        }
        const tail = b[1 + @as(usize, n) * 2 ..];
        const p: Scan = .{ .ss = tail[0], .se = tail[1], .ah = @intCast(tail[2] >> 4), .al = @intCast(tail[2] & 15) };
        if (s.progressive) {
            if (p.ss > p.se or p.se > 63 or p.al > 13 or (p.ss == 0 and p.se != 0) or (p.ss > 0 and n != 1)) return error.BadImage;
        }
        for (use[0..n]) |c| {
            const need_dc = !s.progressive or (p.ss == 0 and p.ah == 0);
            const need_ac = !s.progressive or p.ss > 0;
            if ((need_dc and !s.dc[c.td].ok) or (need_ac and !s.ac[c.ta].ok)) return error.BadImage;
        }
        s.resetBits();
        const single = n == 1;
        const across = if (single) use[0].sw else use[0].bw / use[0].h;
        const down = if (single) use[0].sh else use[0].bh / use[0].v;
        var until = s.restart;
        for (0..down) |my| for (0..across) |mx| {
            if (s.restart > 0 and until == 0) {
                if (!s.nextRestart()) return;
                until = s.restart;
            }
            until -%= 1;
            for (use[0..n]) |c| {
                const bh: usize = if (single) 1 else c.v;
                const bw: usize = if (single) 1 else c.h;
                for (0..bh) |v| for (0..bw) |h| {
                    const at = ((my * bh + v) * c.bw + mx * bw + h) * 64;
                    const block = c.coef[at..][0..64];
                    s.blocks += 1;
                    if (s.progressive) try s.progressiveBlock(c, block, p) else try s.baseline(c, block);
                };
            }
            if (s.blocks > limits.max_blocks) return error.TooLarge;
            // Nothing but padding is left once the data has ended.
            if (s.in.marker and s.in.have == 0) return;
        };
    }

    fn resetBits(s: *Decoder) void {
        s.in.bits = 0;
        s.in.have = 0;
        s.in.marker = false;
        s.eob_run = 0;
        for (&s.comps) |*c| c.pred = 0;
    }

    /// Move past the next restart marker. False when the scan ends first.
    fn nextRestart(s: *Decoder) bool {
        while (s.in.i + 1 < s.in.d.len) : (s.in.i += 1) {
            if (s.in.d[s.in.i] != 0xff) continue;
            const m = s.in.d[s.in.i + 1];
            if (m >= 0xd0 and m <= 0xd7) {
                s.in.i += 2;
                s.resetBits();
                return true;
            }
            if (m != 0 and m != 0xff) return false;
        }
        return false;
    }

    fn run(s: *Decoder, gpa: Allocator) Error!void {
        var scans: usize = 0;
        while (s.in.i + 1 < s.in.d.len) {
            if (s.in.d[s.in.i] != 0xff) {
                s.in.i += 1;
                continue;
            }
            const m = s.in.d[s.in.i + 1];
            if (m == 0xff) {
                s.in.i += 1;
                continue;
            }
            s.in.i += 2;
            switch (m) {
                0, 1, 0xd0...0xd8 => {},
                0xd9 => return,
                0xc0, 0xc1, 0xc2 => {
                    s.progressive = m == 0xc2;
                    try s.frame(gpa, try s.segment());
                },
                0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return error.Unsupported,
                0xc4 => try s.tables(try s.segment()),
                0xdb => try s.quantization(try s.segment()),
                0xdd => {
                    const b = try s.segment();
                    if (b.len < 2) return error.BadImage;
                    s.restart = std.mem.readInt(u16, b[0..2], .big);
                },
                0xee => {
                    const b = try s.segment();
                    if (b.len >= 12 and std.mem.startsWith(u8, b, "Adobe")) s.adobe = b[11];
                },
                0xda => {
                    scans += 1;
                    if (scans > limits.max_scans) return error.TooLarge;
                    const header = try s.segment();
                    s.scan(header) catch |e| {
                        // Damage after the first scan leaves a picture worth showing.
                        if (e == error.BadImage and scans > 1) return;
                        return e;
                    };
                },
                else => _ = s.segment() catch return,
            }
        }
    }
};

/// Inverse DCT of dequantized coefficients, 8 samples a row into `out`.
fn idct(coef: *const [64]i16, q: *const [64]u16, out: []u8, stride: usize) void {
    const V = @Vector(8, f32);
    var m: [8]V = undefined;
    for (&m, 0..) |*r, y| {
        const c: @Vector(8, i16) = coef[y * 8 ..][0..8].*;
        const k: @Vector(8, u16) = q[y * 8 ..][0..8].*;
        const ci: @Vector(8, i32) = c;
        const ki: @Vector(8, i32) = k;
        r.* = @floatFromInt(ci * ki);
    }
    pass(&m);
    transpose(&m);
    pass(&m);
    transpose(&m);
    for (m, 0..) |r, y| {
        const v = r / @as(V, @splat(8)) + @as(V, @splat(128.5));
        const lo = @max(v, @as(V, @splat(0)));
        const hi: @Vector(8, u8) = @intFromFloat(@min(lo, @as(V, @splat(255))));
        out[y * stride ..][0..8].* = hi;
    }
}

fn transpose(m: *[8]@Vector(8, f32)) void {
    var a: [8][8]f32 = undefined;
    for (m, 0..) |r, y| a[y] = r;
    for (m, 0..) |*r, y| {
        var t: [8]f32 = undefined;
        for (&t, 0..) |*v, x| v.* = a[x][y];
        r.* = t;
    }
}

/// One dimension of the inverse DCT over eight columns at once, scaled by 2√2.
fn pass(m: *[8]@Vector(8, f32)) void {
    const V = @Vector(8, f32);
    const c = struct {
        fn k(comptime x: f32) V {
            return @splat(x);
        }
    }.k;
    // √2 · cos(k π / 16)
    const c1 = c(1.387039845);
    const c2 = c(1.306562965);
    const c3 = c(1.175875602);
    const c5 = c(0.785694958);
    const c6 = c(0.541196100);
    const c7 = c(0.275899379);
    const a0 = m[0] + m[4];
    const a1 = m[0] - m[4];
    const a2 = m[2] * c2 + m[6] * c6;
    const a3 = m[2] * c6 - m[6] * c2;
    const e0 = a0 + a2;
    const e3 = a0 - a2;
    const e1 = a1 + a3;
    const e2 = a1 - a3;
    const o0 = m[1] * c1 + m[3] * c3 + m[5] * c5 + m[7] * c7;
    const o1 = m[1] * c3 - m[3] * c7 - m[5] * c1 - m[7] * c5;
    const o2 = m[1] * c5 - m[3] * c1 + m[5] * c7 + m[7] * c3;
    const o3 = m[1] * c7 - m[3] * c5 + m[5] * c3 - m[7] * c1;
    m[0] = e0 + o0;
    m[7] = e0 - o0;
    m[1] = e1 + o1;
    m[6] = e1 - o1;
    m[2] = e2 + o2;
    m[5] = e2 - o2;
    m[3] = e3 + o3;
    m[4] = e3 - o3;
}

pub fn decode(gpa: Allocator, d: []const u8) Error!image.Image {
    var s: Decoder = .{ .in = .{ .d = d } };
    defer for (s.comps) |c| gpa.free(c.coef);
    try s.run(gpa);
    if (s.n == 0 or s.blocks == 0) return error.BadImage;

    // Samples of each component, then colour.
    var planes: [4][]u8 = @splat(&.{});
    defer for (planes) |p| gpa.free(p);
    for (s.comps[0..s.n], planes[0..s.n]) |*c, *p| {
        const stride = @as(usize, c.bw) * 8;
        p.* = try gpa.alloc(u8, stride * c.bh * 8);
        for (0..c.bh) |y| for (0..c.bw) |x| {
            idct(c.coef[(y * c.bw + x) * 64 ..][0..64], &s.quant[c.tq], p.*[y * 8 * stride + x * 8 ..], stride);
        };
    }
    var out = zr.Surface.init(gpa, s.w, s.h) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSize => error.TooLarge,
    };
    errdefer out.deinit(gpa);
    const lines = try gpa.alloc(u8, @as(usize, s.w) * s.n);
    defer gpa.free(lines);
    const is_rgb = s.n == 3 and (s.adobe == 0 or (s.adobe == null and s.comps[0].id == 'R' and s.comps[1].id == 'G' and s.comps[2].id == 'B'));
    for (0..s.h) |y| {
        for (s.comps[0..s.n], 0..) |*c, i| upsample(&s, c, planes[i], y, lines[i * s.w ..][0..s.w]);
        const row = out.row(@intCast(y));
        const a = lines[0..s.w];
        if (s.n == 1) {
            for (row, a) |*p, v| p.* = zr.color.pack(255, v, v, v);
            continue;
        }
        const b = lines[s.w..][0..s.w];
        const e = lines[2 * s.w ..][0..s.w];
        for (row, a, b, e, 0..) |*p, v0, v1, v2, x| {
            var rgb: [3]u8 = .{ v0, v1, v2 };
            if (!is_rgb and !(s.n == 4 and s.adobe != 2)) rgb = ycc(v0, v1, v2);
            if (s.n == 4) {
                // Adobe stores CMYK inverted, so every value is already "how much light".
                const k: u32 = lines[3 * s.w + x];
                for (&rgb) |*q| q.* = @intCast(zr.color.div255(@as(u32, q.*) * k));
            }
            p.* = zr.color.pack(255, rgb[0], rgb[1], rgb[2]);
        }
    }
    return .{ .surface = out };
}

fn ycc(y_: u8, cb_: u8, cr_: u8) [3]u8 {
    const y = @as(i32, y_) << 16;
    const cb = @as(i32, cb_) - 128;
    const cr = @as(i32, cr_) - 128;
    const half = 1 << 15;
    return .{
        clamp8((y + 91881 * cr + half) >> 16),
        clamp8((y - 22554 * cb - 46802 * cr + half) >> 16),
        clamp8((y + 116130 * cb + half) >> 16),
    };
}

fn clamp8(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// Row `y` of a component at full size. Halved components are interpolated, three parts near
/// to one part far, as libjpeg does; other ratios repeat samples.
fn upsample(s: *const Decoder, c: *const Component, plane: []const u8, y: usize, out: []u8) void {
    const stride = @as(usize, c.bw) * 8;
    const cw = (s.w * c.h + s.hmax - 1) / s.hmax;
    const ch = (s.h * c.v + s.vmax - 1) / s.vmax;
    const half_x = c.h * 2 == s.hmax;
    const half_y = c.v * 2 == s.vmax;
    if (half_x and (half_y or c.v == s.vmax) and cw > 1) {
        const near = if (half_y) y / 2 else y;
        const far = if (!half_y) near else if (y % 2 == 0) near -| 1 else @min(near + 1, ch - 1);
        const p = plane[near * stride ..][0..cw];
        const q = plane[far * stride ..][0..cw];
        for (out, 0..) |*o, x| {
            const i = x / 2;
            const j = if (x % 2 == 0) i -| 1 else @min(i + 1, cw - 1);
            const a: u32 = @as(u32, p[i]) * 3 + q[i];
            const b: u32 = @as(u32, p[j]) * 3 + q[j];
            o.* = @intCast((a * 3 + b + if (x % 2 == 0) @as(u32, 8) else 7) >> 4);
        }
        return;
    }
    const row = plane[(y * c.v / s.vmax) * stride ..][0..stride];
    if (c.h == s.hmax) return @memcpy(out, row[0..out.len]);
    for (out, 0..) |*o, x| o.* = row[x * c.h / s.hmax];
}
