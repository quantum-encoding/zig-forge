//! JPEG (ITU-T T.81): baseline, extended and progressive Huffman-coded pictures, 8 bits a sample;
//! grey, YCbCr, RGB, CMYK and YCCK. Pixels are those of libjpeg-turbo's defaults: the accurate
//! integer inverse DCT and smoothed chroma. Arithmetic coding, lossless and 12-bit files are
//! refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const types = @import("types.zig");
const exif = @import("exif.zig");
const Error = types.Error;
const Context = types.Context;

pub const limits = struct {
    pub const max_scans = 100;
    /// Passes over the blocks of the picture that all scans together may make.
    pub const max_passes = 64;
};

pub const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const Huffman = struct {
    ok: bool = false,
    /// By the next 9 bits: length << 8 | symbol, or 0 when the code is longer.
    fast: [512]u16 = @splat(0),
    max_code: [17]i32 = @splat(-1),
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
                if (code >= @as(i32, 1) << @intCast(len)) return error.Damaged;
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
    /// Samples that hold the picture.
    w: u32 = 0,
    hs: u32 = 0,
    /// Progressive only: coefficients until the last scan.
    coef: []i16 = &.{},
    plane: []u8 = &.{},
    /// The table in force when the component was first scanned.
    quant: ?[64]u16 = null,
    pred: i32 = 0,
    td: u8 = 0,
    ta: u8 = 0,
};

const Bits = struct {
    d: []const u8,
    i: usize,
    held: u64 = 0,
    have: u32 = 0,
    /// Zeros supplied after the data ran into a marker or its end.
    padding: u32 = 0,

    fn fill(b: *Bits) void {
        while (b.have <= 56) {
            var v: u8 = 0;
            if (b.padding == 0 and b.i < b.d.len) {
                v = b.d[b.i];
                if (v != 0xff) {
                    b.i += 1;
                } else if (b.i + 1 < b.d.len and b.d[b.i + 1] == 0) {
                    b.i += 2;
                } else {
                    b.padding = 8;
                    v = 0;
                }
            } else b.padding += 8;
            b.held |= @as(u64, v) << @intCast(56 - b.have);
            b.have += 8;
        }
    }

    fn drop(b: *Bits, n: u5) void {
        b.held <<= n;
        b.have -= n;
    }

    /// Zeros that were never in the file have been read.
    fn overrun(b: *const Bits) bool {
        return b.padding > b.have;
    }

    fn take(b: *Bits, n: u5) i32 {
        if (n == 0) return 0;
        if (b.have < 16) b.fill();
        const v: i32 = @intCast(b.held >> @intCast(64 - @as(u7, n)));
        b.drop(n);
        return v;
    }

    /// Read `n` bits as a signed value the JPEG way.
    fn extend(b: *Bits, n: u5) i32 {
        const v = b.take(n);
        return if (n > 0 and v < @as(i32, 1) << (n - 1)) v - (@as(i32, 1) << n) + 1 else v;
    }

    fn symbol(b: *Bits, h: *const Huffman) Error!u8 {
        if (b.have < 16) b.fill();
        const f = h.fast[@intCast(b.held >> 55)];
        if (f != 0) {
            b.drop(@intCast(f >> 8));
            return @truncate(f);
        }
        for (10..17) |len| {
            const code: i32 = @intCast(b.held >> @intCast(64 - len));
            if (code <= h.max_code[len]) {
                b.drop(@intCast(len));
                return h.symbols[@intCast(std.math.clamp(code + h.offset[len], 0, 255))];
            }
        }
        return error.Damaged;
    }
};

const Decoder = struct {
    c: Context,
    d: []const u8,
    i: usize = 2,
    w: u32 = 0,
    h: u32 = 0,
    progressive: bool = false,
    n: usize = 0,
    comps: [4]Component = @splat(.{}),
    hmax: u32 = 1,
    vmax: u32 = 1,
    quant: [4]?[64]u16 = @splat(null),
    dc: [4]Huffman = @splat(.{}),
    ac: [4]Huffman = @splat(.{}),
    restart: u32 = 0,
    jfif: bool = false,
    adobe: ?u8 = null,
    orientation: types.Orientation = .normal,
    /// Where the pieces of the colour profile are, by their numbers.
    icc: [255][]const u8 = @splat(&.{}),
    icc_count: usize = 0,
    icc_seen: usize = 0,
    /// Blocks decoded over all scans, and the most there may be.
    blocks: u64 = 0,
    max_blocks: u64 = 0,
    complete: bool = true,
    b: Bits,
    eob_run: u32 = 0,

    fn deinit(s: *Decoder) void {
        for (&s.comps) |*c| {
            s.c.gpa.free(c.coef);
            s.c.gpa.free(c.plane);
        }
    }

    fn segment(s: *Decoder) Error![]const u8 {
        if (s.d.len - s.i < 2) return error.Damaged;
        const n = std.mem.readInt(u16, s.d[s.i..][0..2], .big);
        if (n < 2 or n > s.d.len - s.i) return error.Damaged;
        s.i += n;
        return s.d[s.i - n + 2 .. s.i];
    }

    // ---- blocks ----------------------------------------------------------------------------

    fn baseline(s: *Decoder, c: *Component, b: *[64]i16) Error!void {
        const t = try s.b.symbol(&s.dc[c.td]);
        if (t > 15) return error.Damaged;
        c.pred +%= s.b.extend(@intCast(t));
        b[0] = @truncate(c.pred);
        const h = &s.ac[c.ta];
        var k: usize = 1;
        while (k < 64) {
            const rs = try s.b.symbol(h);
            const r = rs >> 4;
            const n: u5 = @intCast(rs & 15);
            if (n == 0) {
                if (r != 15) break;
                k += 16;
                continue;
            }
            k += r;
            if (k > 63) return error.Damaged;
            b[zigzag[k]] = @truncate(s.b.extend(n));
            k += 1;
        }
    }

    const Scan = struct { ss: usize, se: usize, ah: u4, al: u4 };

    fn progressiveBlock(s: *Decoder, c: *Component, b: *[64]i16, p: Scan) Error!void {
        if (p.ss == 0) {
            if (p.ah == 0) {
                const t = try s.b.symbol(&s.dc[c.td]);
                if (t > 15) return error.Damaged;
                c.pred +%= s.b.extend(@intCast(t));
                b[0] = @truncate(c.pred << p.al);
            } else if (s.b.take(1) == 1) b[0] |= @as(i16, 1) << p.al;
            return;
        }
        const h = &s.ac[c.ta];
        if (p.ah == 0) {
            if (s.eob_run > 0) {
                s.eob_run -= 1;
                return;
            }
            var k = p.ss;
            while (k <= p.se) {
                const rs = try s.b.symbol(h);
                const r: u5 = @intCast(rs >> 4);
                const n: u5 = @intCast(rs & 15);
                if (n == 0) {
                    if (r < 15) {
                        s.eob_run = (@as(u32, 1) << r) - 1 + @as(u32, @intCast(s.b.take(r)));
                        return;
                    }
                    k += 16;
                    continue;
                }
                k += r;
                if (k > 63) return error.Damaged;
                b[zigzag[k]] = @truncate(s.b.extend(n) << p.al);
                k += 1;
            }
            return;
        }
        // Refinement: one more bit for coefficients already there, and a few new ones.
        const bit = @as(i16, 1) << p.al;
        var k = p.ss;
        if (s.eob_run == 0) while (k <= p.se) {
            const rs = try s.b.symbol(h);
            var r: u5 = @intCast(rs >> 4);
            var value: i16 = 0;
            if (rs & 15 == 0) {
                if (r < 15) {
                    s.eob_run = (@as(u32, 1) << r) + @as(u32, @intCast(s.b.take(r)));
                    break;
                }
            } else value = if (s.b.take(1) == 1) bit else -bit;
            while (k <= p.se) {
                const q = &b[zigzag[k]];
                k += 1;
                if (q.* != 0) {
                    s.refine(q, bit);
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
                if (q.* != 0) s.refine(q, bit);
            }
            s.eob_run -= 1;
        }
    }

    fn refine(s: *Decoder, q: *i16, bit: i16) void {
        if (s.b.take(1) == 1 and q.* & bit == 0) q.* +%= if (q.* > 0) bit else -bit;
    }

    // ---- segments --------------------------------------------------------------------------

    fn frame(s: *Decoder, b: []const u8) Error!void {
        if (s.n != 0 or b.len < 6) return error.Damaged;
        if (b[0] != 8) return error.Unsupported;
        s.h = std.mem.readInt(u16, b[1..3], .big);
        s.w = std.mem.readInt(u16, b[3..5], .big);
        const n = b[5];
        if (n != 1 and n != 3 and n != 4) return error.Unsupported;
        if (b.len < 6 + @as(usize, n) * 3) return error.Damaged;
        // A height of 0 is given later, by a DNL marker; nothing writes these.
        if (s.h == 0) return error.Unsupported;
        try s.c.limits.check(s.w, s.h);
        for (s.comps[0..n], 0..) |*c, i| {
            const x = b[6 + i * 3 ..][0..3];
            c.* = .{ .id = x[0], .h = x[1] >> 4, .v = x[1] & 15, .tq = x[2] };
            if (c.h < 1 or c.h > 4 or c.v < 1 or c.v > 4 or c.tq > 3) return error.Damaged;
            s.hmax = @max(s.hmax, c.h);
            s.vmax = @max(s.vmax, c.v);
        }
        const mw = (s.w + 8 * s.hmax - 1) / (8 * s.hmax);
        const mh = (s.h + 8 * s.vmax - 1) / (8 * s.vmax);
        for (s.comps[0..n]) |*c| {
            if (s.hmax % c.h != 0 or s.vmax % c.v != 0) return error.Unsupported;
            c.bw = mw * c.h;
            c.bh = mh * c.v;
            c.w = (s.w * c.h + s.hmax - 1) / s.hmax;
            c.hs = (s.h * c.v + s.vmax - 1) / s.vmax;
            c.sw = (c.w + 7) / 8;
            c.sh = (c.hs + 7) / 8;
            s.max_blocks += @as(u64, c.bw) * c.bh * limits.max_passes;
        }
        s.n = n;
    }

    /// Memory for the samples, taken when the first of them arrive.
    fn planes(s: *Decoder) Error!void {
        for (s.comps[0..s.n]) |*c| {
            const n = @as(usize, c.bw) * c.bh * 64;
            if (s.progressive) {
                c.coef = try s.c.gpa.alloc(i16, n);
                @memset(c.coef, 0);
            } else {
                c.plane = try s.c.gpa.alloc(u8, n);
                @memset(c.plane, 128);
            }
        }
    }

    fn tables(s: *Decoder, b: []const u8) Error!void {
        var i: usize = 0;
        while (i < b.len) {
            if (b.len - i < 17) return error.Damaged;
            const id = b[i];
            const counts = b[i + 1 ..][0..16];
            var n: usize = 0;
            for (counts) |c| n += c;
            if (n > 256 or n > b.len - i - 17 or id & 15 > 3 or id >> 4 > 1) return error.Damaged;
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
            if (id & 15 > 3 or id >> 4 > 1 or b.len - i < n) return error.Damaged;
            var q: [64]u16 = undefined;
            for (0..64) |k| q[zigzag[k]] = if (wide) std.mem.readInt(u16, b[i + k * 2 ..][0..2], .big) else b[i + k];
            s.quant[id & 15] = q;
            i += n;
        }
    }

    fn application(s: *Decoder, m: u8, b: []const u8) void {
        switch (m) {
            0xe0 => if (std.mem.startsWith(u8, b, "JFIF\x00")) {
                s.jfif = true;
            },
            0xe1 => if (std.mem.startsWith(u8, b, "Exif\x00") and b.len > 6 and s.orientation == .normal) {
                s.orientation = exif.orientation(b[6..]);
            },
            0xe2 => if (std.mem.startsWith(u8, b, "ICC_PROFILE\x00") and b.len > 14) {
                const at = b[12];
                if (at == 0 or at > b[13] or s.icc[at - 1].len > 0) return;
                if (s.icc_seen > 0 and s.icc_count != b[13]) return;
                s.icc_count = b[13];
                s.icc[at - 1] = b[14..];
                s.icc_seen += 1;
            },
            0xee => if (std.mem.startsWith(u8, b, "Adobe") and b.len >= 12) {
                s.adobe = b[11];
            },
            else => {},
        }
    }

    fn profile(s: *const Decoder) Error!?[]u8 {
        if (s.icc_seen == 0 or s.icc_seen != s.icc_count) return null;
        const parts = s.icc[0..s.icc_count];
        var n: usize = 0;
        for (parts) |p| n += p.len;
        if (n > s.c.limits.max_profile) return null;
        return try std.mem.concat(s.c.gpa, u8, parts);
    }

    fn scan(s: *Decoder, b: []const u8) Error!void {
        if (s.n == 0 or b.len < 1) return error.Damaged;
        const n = b[0];
        if (n < 1 or n > s.n or b.len < 4 + @as(usize, n) * 2) return error.Damaged;
        var use: [4]*Component = undefined;
        var in_mcu: u32 = 0;
        for (0..n) |i| {
            const c = for (s.comps[0..s.n]) |*c| {
                if (c.id == b[1 + i * 2]) break c;
            } else return error.Damaged;
            for (use[0..i]) |u| if (u == c) return error.Damaged;
            c.td = b[2 + i * 2] >> 4;
            c.ta = b[2 + i * 2] & 15;
            if (c.td > 3 or c.ta > 3) return error.Damaged;
            use[i] = c;
            in_mcu += c.h * c.v;
        }
        if (n > 1 and in_mcu > 10) return error.Damaged;
        const tail = b[1 + @as(usize, n) * 2 ..];
        const p: Scan = .{ .ss = tail[0], .se = tail[1], .ah = @intCast(tail[2] >> 4), .al = @intCast(tail[2] & 15) };
        if (s.progressive) {
            if (p.ss > p.se or p.se > 63 or p.al > 13 or (p.ss == 0 and p.se != 0) or (p.ss > 0 and n != 1)) return error.Damaged;
        }
        for (use[0..n]) |c| {
            const need_dc = !s.progressive or (p.ss == 0 and p.ah == 0);
            const need_ac = !s.progressive or p.ss > 0;
            if ((need_dc and !s.dc[c.td].ok) or (need_ac and !s.ac[c.ta].ok)) return error.Damaged;
            if (c.quant == null) c.quant = s.quant[c.tq] orelse return error.Damaged;
        }
        if (s.comps[0].coef.len == 0 and s.comps[0].plane.len == 0) try s.planes();

        const single = n == 1;
        const across: usize = if (single) use[0].sw else use[0].bw / use[0].h;
        const down: usize = if (single) use[0].sh else use[0].bh / use[0].v;
        const total = across * down;
        s.begin(s.i);
        defer s.i = s.b.i;
        var done: usize = 0;
        var until: usize = if (s.restart > 0) s.restart else total;
        var next_marker: u3 = 0;
        while (done < total) {
            const stop = @min(total, until);
            const ok = if (s.interval(use[0..n], p, done, stop, across)) |_| true else |e| switch (e) {
                error.Damaged => false,
                else => |x| return x,
            };
            if (!ok) {
                try s.c.damaged();
                s.complete = false;
            }
            done = stop;
            if (done == total) break;
            // The marker between two intervals. One that is not the next in turn means that some
            // were lost.
            const lost = s.nextRestart(next_marker) orelse {
                try s.c.damaged();
                s.complete = false;
                return;
            };
            if (lost > 0) {
                try s.c.damaged();
                s.complete = false;
                done += @as(usize, lost) * s.restart;
            }
            next_marker +%= lost +% 1;
            until = done + s.restart;
        }
    }

    fn begin(s: *Decoder, at: usize) void {
        s.b = .{ .d = s.d, .i = at };
        s.eob_run = 0;
        for (&s.comps) |*c| c.pred = 0;
    }

    /// Decode MCUs `from` up to `to`, between two restart markers.
    fn interval(s: *Decoder, use: []const *Component, p: Scan, from: usize, to: usize, across: usize) Error!void {
        const single = use.len == 1;
        var mx = from % across;
        var my = from / across;
        for (from..to) |_| {
            for (use) |c| {
                const bh: usize = if (single) 1 else c.v;
                const bw: usize = if (single) 1 else c.h;
                s.blocks += bh * bw;
                for (0..bh) |v| for (0..bw) |h| {
                    const y = my * bh + v;
                    const x = mx * bw + h;
                    if (s.progressive) {
                        try s.progressiveBlock(c, c.coef[(y * c.bw + x) * 64 ..][0..64], p);
                    } else {
                        var block: [64]i16 = @splat(0);
                        try s.baseline(c, &block);
                        const stride = @as(usize, c.bw) * 8;
                        idct(&block, &c.quant.?, c.plane[y * 8 * stride + x * 8 ..], stride);
                    }
                };
            }
            if (s.blocks > s.max_blocks) return error.TooLarge;
            if (s.b.overrun()) return error.Damaged;
            mx += 1;
            if (mx == across) {
                mx = 0;
                my += 1;
            }
        }
    }

    /// Move past the next restart marker. Gives how many before it are missing; null when the
    /// scan ends first.
    fn nextRestart(s: *Decoder, want: u3) ?u3 {
        var i = s.b.i;
        while (i + 1 < s.d.len) : (i += 1) {
            if (s.d[i] != 0xff) continue;
            const m = s.d[i + 1];
            if (m >= 0xd0 and m <= 0xd7) {
                s.begin(i + 2);
                return @as(u3, @intCast(m - 0xd0)) -% want;
            }
            if (m != 0 and m != 0xff) return null;
        }
        return null;
    }

    /// Read segments up to the first scan, or with `all` to the end of the picture.
    fn run(s: *Decoder, all: bool) Error!void {
        var scans: usize = 0;
        while (true) {
            // Bytes before a marker, and markers' own padding, are passed over.
            while (s.i + 1 < s.d.len and (s.d[s.i] != 0xff or s.d[s.i + 1] == 0xff or s.d[s.i + 1] == 0)) s.i += 1;
            if (s.i + 1 >= s.d.len) {
                // Only the end marker is missing: nothing of the picture is.
                if (scans == 0) return error.Damaged;
                return;
            }
            const m = s.d[s.i + 1];
            s.i += 2;
            switch (m) {
                1, 0xd0...0xd8 => {},
                0xd9 => return if (scans == 0) error.Damaged,
                0xda => {
                    if (!all) return if (s.n == 0) error.Damaged;
                    scans += 1;
                    if (scans > limits.max_scans) return error.TooLarge;
                    if (s.segment()) |header| {
                        if (s.scan(header)) |_| continue else |e| if (e != error.Damaged) return e;
                    } else |_| {}
                    try s.c.damaged();
                    if (s.blocks == 0) return error.Damaged;
                    s.complete = false;
                    return;
                },
                0xc3, 0xc5...0xc7, 0xc8...0xcb, 0xcd...0xcf => return error.Unsupported,
                else => s.other(m) catch |e| {
                    if (e != error.Damaged) return e;
                    try s.c.damaged();
                    if (s.blocks == 0) return error.Damaged;
                    s.complete = false;
                    return;
                },
            }
        }
    }

    fn other(s: *Decoder, m: u8) Error!void {
        const b = try s.segment();
        switch (m) {
            0xc0, 0xc1, 0xc2 => {
                // A second one is refused, and must leave what the first one said.
                try s.frame(b);
                s.progressive = m == 0xc2;
            },
            0xc4 => try s.tables(b),
            0xdb => try s.quantization(b),
            0xdd => {
                if (b.len < 2) return error.Damaged;
                s.restart = std.mem.readInt(u16, b[0..2], .big);
            },
            0xe0...0xef => s.application(m, b),
            else => {},
        }
    }

    const Layout = enum { gray, rgb, ycc, cmyk, ycck };

    /// As libjpeg guesses it.
    fn layout(s: *const Decoder) Layout {
        const c = &s.comps;
        return switch (s.n) {
            1 => .gray,
            3 => if (s.jfif) .ycc else if (s.adobe) |a| (if (a == 0) .rgb else .ycc) else if (c[0].id == 'R' and c[1].id == 'G' and c[2].id == 'B') .rgb else .ycc,
            else => if (s.adobe == 2) .ycck else .cmyk,
        };
    }
};

/// Inverse DCT of coefficients in place of their multiples, 8 samples a row into `out`: the
/// Loeffler-Ligtenberg-Moschytz method in 13-bit fixed point, rounded where libjpeg rounds.
fn idct(coef: *const [64]i16, q: *const [64]u16, out: []u8, stride: usize) void {
    const V = @Vector(8, i32);
    var m: [8]V = undefined;
    var ac: bool = false;
    for (coef[1..]) |c| ac = ac or c != 0;
    if (!ac) {
        const dc: i16 = @truncate(@as(i32, coef[0]) *% q[0]);
        const v: u8 = @intCast(std.math.clamp(((@as(i32, dc) + 4) >> 3) + 128, 0, 255));
        for (0..8) |y| @memset(out[y * stride ..][0..8], v);
        return;
    }
    for (&m, 0..) |*r, y| {
        const c: V = @as(@Vector(8, i16), coef[y * 8 ..][0..8].*);
        const k: V = @as(@Vector(8, u16), q[y * 8 ..][0..8].*);
        r.* = @as(@Vector(8, i16), @truncate(c *% k));
    }
    pass(&m, 11);
    transpose(&m);
    pass(&m, 18);
    transpose(&m);
    for (m, 0..) |r, y| {
        const v = r +% @as(V, @splat(128));
        const b: @Vector(8, u8) = @intCast(@max(@min(v, @as(V, @splat(255))), @as(V, @splat(0))));
        out[y * stride ..][0..8].* = b;
    }
}

fn transpose(m: *[8]@Vector(8, i32)) void {
    var a: [8][8]i32 = undefined;
    for (m, 0..) |r, y| a[y] = r;
    for (m, 0..) |*r, y| {
        var t: [8]i32 = undefined;
        for (&t, 0..) |*v, x| v.* = a[x][y];
        r.* = t;
    }
}

/// One dimension over eight columns at once.
fn pass(m: *[8]@Vector(8, i32), comptime shift: u5) void {
    const V = @Vector(8, i32);
    const k = struct {
        fn f(comptime v: i32) V {
            return @splat(v);
        }
        fn down(v: V) V {
            return (v +% f(1 << (shift - 1))) >> @splat(shift);
        }
    };
    const e = (m[2] +% m[6]) *% k.f(4433);
    const e2 = e -% m[6] *% k.f(15137);
    const e3 = e +% m[2] *% k.f(6270);
    const a0 = (m[0] +% m[4]) << @splat(13);
    const a1 = (m[0] -% m[4]) << @splat(13);
    const t10 = a0 +% e3;
    const t13 = a0 -% e3;
    const t11 = a1 +% e2;
    const t12 = a1 -% e2;
    const z5 = (m[7] +% m[3] +% m[5] +% m[1]) *% k.f(9633);
    const z1 = (m[7] +% m[1]) *% k.f(-7373);
    const z2 = (m[5] +% m[3]) *% k.f(-20995);
    const z3 = (m[7] +% m[3]) *% k.f(-16069) +% z5;
    const z4 = (m[5] +% m[1]) *% k.f(-3196) +% z5;
    const o0 = m[7] *% k.f(2446) +% z1 +% z3;
    const o1 = m[5] *% k.f(16819) +% z2 +% z4;
    const o2 = m[3] *% k.f(25172) +% z2 +% z3;
    const o3 = m[1] *% k.f(12299) +% z1 +% z4;
    m[0] = k.down(t10 +% o3);
    m[7] = k.down(t10 -% o3);
    m[1] = k.down(t11 +% o2);
    m[6] = k.down(t11 -% o2);
    m[2] = k.down(t12 +% o1);
    m[5] = k.down(t12 -% o1);
    m[3] = k.down(t13 +% o0);
    m[4] = k.down(t13 -% o0);
}

pub fn is(d: []const u8) bool {
    return std.mem.startsWith(u8, d, "\xff\xd8\xff");
}

pub fn info(c: Context, d: []const u8) Error!types.Info {
    if (!is(d)) return error.Damaged;
    var s: Decoder = .{ .c = c, .d = d, .b = .{ .d = d, .i = 0 } };
    defer s.deinit();
    try s.run(false);
    return .{ .format = .jpeg, .width = s.w, .height = s.h, .orientation = s.orientation, .has_profile = s.icc_seen > 0 };
}

pub fn decode(c: Context, d: []const u8) Error!types.Raw {
    if (!is(d)) return error.Damaged;
    const gpa = c.gpa;
    var s: Decoder = .{ .c = c, .d = d, .b = .{ .d = d, .i = 0 } };
    defer s.deinit();
    try s.run(true);
    if (s.blocks == 0) return error.Damaged;
    for (s.comps[0..s.n]) |*k| {
        // A component that no scan had.
        if (k.quant == null) {
            try c.damaged();
            s.complete = false;
            k.quant = @splat(1);
        }
        if (!s.progressive) continue;
        const stride = @as(usize, k.bw) * 8;
        k.plane = try gpa.alloc(u8, stride * k.bh * 8);
        for (0..k.bh) |y| for (0..k.bw) |x| {
            idct(k.coef[(y * k.bw + x) * 64 ..][0..64], &k.quant.?, k.plane[y * 8 * stride + x * 8 ..], stride);
        };
        gpa.free(k.coef);
        k.coef = &.{};
    }

    var out = try types.Image.init(gpa, s.w, s.h);
    errdefer out.deinit(gpa);
    out.complete = s.complete;
    const w: usize = s.w;
    const lines = try gpa.alloc(u8, w * s.n);
    defer gpa.free(lines);
    const how = s.layout();
    for (0..s.h) |y| {
        for (s.comps[0..s.n], 0..) |*k, i| upsample(&s, k, y, lines[i * w ..][0..w]);
        const row = out.row(y);
        const a = lines[0..w];
        if (how == .gray) {
            for (a, 0..) |v, x| row[x * 4 ..][0..4].* = .{ v, v, v, 255 };
            continue;
        }
        const b = lines[w..][0..w];
        const e = lines[2 * w ..][0..w];
        switch (how) {
            .gray => unreachable,
            .rgb => for (a, b, e, 0..) |v0, v1, v2, x| {
                row[x * 4 ..][0..4].* = .{ v0, v1, v2, 255 };
            },
            .ycc => for (a, b, e, 0..) |v0, v1, v2, x| {
                row[x * 4 ..][0..4].* = ycc(v0, v1, v2) ++ [1]u8{255};
            },
            .cmyk, .ycck => for (a, b, e, lines[3 * w ..], 0..) |v0, v1, v2, v3, x| {
                // Ink is stored inverted by everything that writes these files.
                var p: [3]u8 = .{ v0, v1, v2 };
                if (how == .ycck) {
                    p = ycc(v0, v1, v2);
                    for (&p) |*v| v.* = 255 - v.*;
                }
                row[x * 4 ..][0..4].* = p ++ [1]u8{v3};
            },
        }
    }
    const icc = try s.profile();
    return .{
        .image = out,
        .space = switch (how) {
            .gray => .gray,
            .rgb, .ycc => .rgb,
            .cmyk, .ycck => .cmyk,
        },
        .orientation = s.orientation,
        .icc = icc,
    };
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

/// Row `y` of a component at full size. Halved components are interpolated, three parts near to
/// one part far, with libjpeg's rounding; other ratios repeat samples.
fn upsample(s: *const Decoder, c: *const Component, y: usize, out: []u8) void {
    const stride = @as(usize, c.bw) * 8;
    const cw: usize = c.w;
    const half_x = c.h * 2 == s.hmax;
    const half_y = c.v * 2 == s.vmax;
    const rowAt = struct {
        fn f(k: *const Component, n: usize, j: usize) []const u8 {
            return k.plane[j * n ..][0..n];
        }
    }.f;
    const near = rowAt(c, stride, y * c.v / s.vmax);
    const far = if (!half_y) near else rowAt(c, stride, if (y % 2 == 0) (y / 2) -| 1 else @min(y / 2 + 1, c.hs - 1));
    if (c.h == s.hmax) {
        if (!half_y) return @memcpy(out, near[0..out.len]);
        const bias: u32 = if (y % 2 == 0) 1 else 2;
        for (out, near[0..out.len], far[0..out.len]) |*o, p, q| o.* = @intCast((@as(u32, p) * 3 + q + bias) >> 2);
        return;
    }
    if (half_x and cw > 2 and c.v == s.vmax) {
        for (out, 0..) |*o, x| {
            const i = x / 2;
            const j = if (x % 2 == 0) i -| 1 else @min(i + 1, cw - 1);
            o.* = if (i == j) near[i] else @intCast((@as(u32, near[i]) * 3 + near[j] + 1 + x % 2) >> 2);
        }
        return;
    }
    if (half_x and cw > 2 and half_y) {
        for (out, 0..) |*o, x| {
            const i = x / 2;
            const j = if (x % 2 == 0) i -| 1 else @min(i + 1, cw - 1);
            const a = @as(u32, near[i]) * 3 + far[i];
            const b = @as(u32, near[j]) * 3 + far[j];
            o.* = @intCast((a * 3 + b + 8 - x % 2) >> 4);
        }
        return;
    }
    const step = s.hmax / c.h;
    for (out, 0..) |*o, x| o.* = near[x / step];
}
