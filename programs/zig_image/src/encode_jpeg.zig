//! Baseline JPEG encoder. The arithmetic and the tables are those of libjpeg's default ("islow")
//! path, so the same settings give the same bytes as cjpeg.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const types = @import("types.zig");
const zigzag = @import("jpeg.zig").zigzag;

pub const Error = Allocator.Error || Writer.Error || error{TooLarge};

pub const Options = struct {
    /// 1 to 100, on libjpeg's scale.
    quality: u8 = 90,
    subsampling: Subsampling = .@"4:2:0",
    /// Shades of grey only.
    gray: bool = false,
    /// Huffman tables made for the picture: smaller, and takes a second look at it.
    optimize: bool = true,
    /// What is behind pixels that are not opaque.
    background: [3]u8 = .{ 255, 255, 255 },
};

pub const Subsampling = enum { @"4:4:4", @"4:2:2", @"4:2:0" };

const luma_base = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,  12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,  24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
};
const chroma_base = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
};

/// A Huffman table as a DHT segment has it.
const Table = struct {
    counts: [16]u8,
    symbols: [256]u8 = undefined,

    fn len(t: *const Table) usize {
        var n: usize = 0;
        for (t.counts) |c| n += c;
        return n;
    }

    fn of(counts: [16]u8, symbols: []const u8) Table {
        var t: Table = .{ .counts = counts };
        @memcpy(t.symbols[0..symbols.len], symbols);
        return t;
    }

    /// The best code for these frequencies with no code over 16 bits (T.81 K.2), with libjpeg's
    /// choice among equals.
    fn best(frequencies: *const [256]u32) Table {
        var freq: [257]u64 = undefined;
        for (freq[0..256], frequencies) |*f, v| f.* = v;
        // Keeps the code of all ones free.
        freq[256] = 1;
        var size: [257]u16 = @splat(0);
        var others: [257]u16 = @splat(none);
        while (true) {
            var c1: u16 = none;
            var c2: u16 = none;
            for (freq, 0..) |f, i| {
                if (f == 0) continue;
                if (c1 == none or f <= freq[c1]) {
                    c2 = c1;
                    c1 = @intCast(i);
                } else if (c2 == none or f <= freq[c2]) c2 = @intCast(i);
            }
            if (c2 == none) break;
            freq[c1] += freq[c2];
            freq[c2] = 0;
            var k = c1;
            while (true) {
                size[k] += 1;
                if (others[k] == none) break;
                k = others[k];
            }
            others[k] = c2;
            k = c2;
            while (k != none) : (k = others[k]) size[k] += 1;
        }
        var counts: [258]u16 = @splat(0);
        for (size) |s| {
            if (s > 0) counts[s] += 1;
        }
        var i: usize = 257;
        while (i > 16) : (i -= 1) while (counts[i] > 0) {
            var j = i - 2;
            while (counts[j] == 0) j -= 1;
            counts[i] -= 2;
            counts[i - 1] += 1;
            counts[j + 1] += 2;
            counts[j] -= 1;
        };
        while (counts[i] == 0) i -= 1;
        counts[i] -= 1;
        var t: Table = .{ .counts = undefined };
        for (&t.counts, counts[1..17]) |*o, c| o.* = @intCast(c);
        var n: usize = 0;
        for (1..258) |s| for (size[0..256], 0..) |v, symbol| {
            if (v != s) continue;
            t.symbols[n] = @intCast(symbol);
            n += 1;
        };
        return t;
    }

    const none: u16 = 0xffff;
};

const Codes = struct {
    code: [256]u16 = undefined,
    size: [256]u5 = @splat(0),

    fn init(t: *const Table) Codes {
        var c: Codes = .{};
        var code: u32 = 0;
        var n: usize = 0;
        for (t.counts, 1..) |count, size| {
            for (0..count) |_| {
                c.code[t.symbols[n]] = @intCast(code);
                c.size[t.symbols[n]] = @intCast(size);
                code += 1;
                n += 1;
            }
            code <<= 1;
        }
        return c;
    }
};

const dc_symbols = [12]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 };
/// T.81 K.3.
const usual = [2][2]Table{ .{
    .of(.{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 }, &dc_symbols),
    .of(.{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d }, "\x01\x02\x03\x00\x04\x11\x05\x12\x21\x31\x41\x06\x13\x51\x61\x07" ++
        "\x22\x71\x14\x32\x81\x91\xa1\x08\x23\x42\xb1\xc1\x15\x52\xd1\xf0\x24\x33\x62\x72\x82\x09\x0a\x16\x17\x18\x19\x1a\x25\x26\x27\x28" ++
        "\x29\x2a\x34\x35\x36\x37\x38\x39\x3a\x43\x44\x45\x46\x47\x48\x49\x4a\x53\x54\x55\x56\x57\x58\x59\x5a\x63\x64\x65\x66\x67\x68\x69" ++
        "\x6a\x73\x74\x75\x76\x77\x78\x79\x7a\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3\xa4\xa5\xa6\xa7" ++
        "\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda\xe1\xe2" ++
        "\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf1\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa"),
}, .{
    .of(.{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 }, &dc_symbols),
    .of(.{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 }, "\x00\x01\x02\x03\x11\x04\x05\x21\x31\x06\x12\x41\x51\x07\x61\x71" ++
        "\x13\x22\x32\x81\x08\x14\x42\x91\xa1\xb1\xc1\x09\x23\x33\x52\xf0\x15\x62\x72\xd1\x0a\x16\x24\x34\xe1\x25\xf1\x17\x18\x19\x1a\x26" ++
        "\x27\x28\x29\x2a\x35\x36\x37\x38\x39\x3a\x43\x44\x45\x46\x47\x48\x49\x4a\x53\x54\x55\x56\x57\x58\x59\x5a\x63\x64\x65\x66\x67\x68" ++
        "\x69\x6a\x73\x74\x75\x76\x77\x78\x79\x7a\x82\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3\xa4\xa5" ++
        "\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda" ++
        "\xe2\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa"),
} };

/// Where symbols go: counted, or written.
const Sink = union(enum) {
    count: *[2][2][256]u32,
    write: Bits,

    const Bits = struct { w: *Writer, codes: *const [2][2]Codes, acc: u64 = 0, n: u7 = 0 };

    fn put(s: *Sink, table: usize, ac: usize, symbol: u8, extra: u16, extra_bits: u5) Writer.Error!void {
        switch (s.*) {
            .count => |c| c[table][ac][symbol] += 1,
            .write => |*b| {
                const c = &b.codes[table][ac];
                std.debug.assert(c.size[symbol] > 0);
                b.acc = (b.acc << c.size[symbol] | c.code[symbol]) << extra_bits | extra;
                b.n += @as(u7, c.size[symbol]) + extra_bits;
                while (b.n >= 8) {
                    b.n -= 8;
                    const v: u8 = @truncate(b.acc >> @intCast(b.n));
                    try b.w.writeByte(v);
                    if (v == 0xff) try b.w.writeByte(0);
                }
            },
        }
    }
};

const Component = struct {
    h: u8,
    v: u8,
    table: u1,
    /// Blocks that have some of the picture.
    across: usize = 0,
    down: usize = 0,
    stride: usize = 0,
    /// Samples of one row of MCUs.
    samples: []u8 = &.{},
    last: i32 = 0,
};

const Encoder = struct {
    image: types.Image,
    options: Options,
    parts: []Component,
    h: u8,
    v: u8,
    quant: [2][64]u8,
    /// Colour-converted rows for one row of MCUs, before chroma is made smaller.
    full: [3][]u8,
    width: usize,

    /// The picture's rows from `y` on, as Y, Cb and Cr, padded to whole MCUs.
    fn convert(e: *Encoder, y: usize) void {
        const rows = @as(usize, e.v) * 8;
        const here = @min(rows, e.image.height - y);
        const bg = e.options.background;
        for (0..here) |r| {
            const from = e.image.row(y + r);
            for (0..e.image.width) |x| {
                const p = from[x * 4 ..][0..4];
                var c = [3]i32{ p[0], p[1], p[2] };
                if (p[3] != 255) for (&c, bg) |*o, b| {
                    o.* = @intCast(types.div255(@as(u32, @intCast(o.*)) * p[3] + @as(u32, b) * (255 - p[3])));
                };
                const at = r * e.width + x;
                e.full[0][at] = @intCast((19595 * c[0] + 38470 * c[1] + 7471 * c[2] + 32768) >> 16);
                if (e.parts.len == 1) continue;
                const half = (128 << 16) + 32767;
                e.full[1][at] = @intCast((-11059 * c[0] - 21709 * c[1] + 32768 * c[2] + half) >> 16);
                e.full[2][at] = @intCast((32768 * c[0] - 27439 * c[1] - 5329 * c[2] + half) >> 16);
            }
            for (e.full[0..e.parts.len]) |f| @memset(f[r * e.width + e.image.width ..][0 .. e.width - e.image.width], f[r * e.width + e.image.width - 1]);
        }
        for (e.parts, e.full[0..e.parts.len]) |c, f| {
            const down = e.v / c.v;
            // Rows are first made up to a whole step of chroma, and the rest is then the last
            // sample row again.
            const whole = std.mem.alignForward(usize, here, e.v);
            for (here..whole) |r| @memcpy(f[r * e.width ..][0..e.width], f[(here - 1) * e.width ..][0..e.width]);
            const n = whole / down;
            for (0..n) |r| {
                const out = c.samples[r * c.stride ..][0..c.stride];
                const a = f[r * down * e.width ..][0..e.width];
                if (e.h == c.h) {
                    @memcpy(out, a[0..c.stride]);
                } else if (down == 1) {
                    for (out, 0..) |*o, x| o.* = @intCast((@as(u32, a[2 * x]) + a[2 * x + 1] + (x & 1)) >> 1);
                } else {
                    const b = f[(r * down + 1) * e.width ..][0..e.width];
                    for (out, 0..) |*o, x| o.* = @intCast((@as(u32, a[2 * x]) + a[2 * x + 1] + b[2 * x] + b[2 * x + 1] + 1 + (x & 1)) >> 2);
                }
            }
            for (n..@as(usize, c.v) * 8) |r| @memcpy(c.samples[r * c.stride ..][0..c.stride], c.samples[(n - 1) * c.stride ..][0..c.stride]);
        }
    }

    fn scan(e: *Encoder, sink: *Sink) Writer.Error!void {
        for (e.parts) |*c| c.last = 0;
        const step = @as(usize, e.v) * 8;
        var y: usize = 0;
        var mcu_row: usize = 0;
        while (y < e.image.height) : ({
            y += step;
            mcu_row += 1;
        }) {
            e.convert(y);
            for (0..e.width / (@as(usize, e.h) * 8)) |mx| for (e.parts) |*c| {
                for (0..c.v) |v| for (0..c.h) |h| {
                    const bx = mx * c.h + h;
                    var block: [64]i16 = @splat(0);
                    if (bx < c.across and mcu_row * c.v + v < c.down) {
                        transform(c.samples[v * 8 * c.stride + bx * 8 ..], c.stride, &block);
                        quantize(&block, &e.quant[c.table]);
                    } else {
                        // Outside the picture: the cheapest block there is.
                        block[0] = @intCast(c.last);
                    }
                    try write(sink, c, &block);
                };
            };
        }
        if (sink.* == .write) {
            const b = &sink.write;
            if (b.n > 0) {
                const v: u8 = @truncate(b.acc << @intCast(8 - b.n) | (@as(u64, 1) << @intCast(8 - b.n)) - 1);
                try b.w.writeByte(v);
                if (v == 0xff) try b.w.writeByte(0);
            }
        }
    }

    fn write(sink: *Sink, c: *Component, block: *const [64]i16) Writer.Error!void {
        const diff = block[0] - c.last;
        c.last = block[0];
        const n = bitsOf(diff);
        try sink.put(c.table, 0, n, low(diff, n), n);
        var run: u8 = 0;
        for (zigzag[1..64]) |k| {
            const v: i32 = block[k];
            if (v == 0) {
                run += 1;
                continue;
            }
            while (run > 15) : (run -= 16) try sink.put(c.table, 1, 0xf0, 0, 0);
            const m = bitsOf(v);
            try sink.put(c.table, 1, run << 4 | m, low(v, m), m);
            run = 0;
        }
        if (run > 0) try sink.put(c.table, 1, 0, 0, 0);
    }
};

fn bitsOf(v: i32) u5 {
    return @intCast(32 - @clz(@abs(v)));
}

/// The low bits of a value, or of one less for a negative one.
fn low(v: i32, n: u5) u16 {
    const x = if (v < 0) v - 1 else v;
    return @intCast(@as(u32, @bitCast(x)) & ((@as(u32, 1) << n) - 1));
}

fn quantize(b: *[64]i16, q: *const [64]u8) void {
    for (b, q) |*v, d_| {
        // The transform's results are 8 times too large.
        const d = @as(i32, d_) * 8;
        const m = @divFloor(@as(i32, @intCast(@abs(v.*))) + @divFloor(d, 2), d);
        v.* = @intCast(if (v.* < 0) -m else m);
    }
}

/// The forward transform (Loeffler, Ligtenberg and Moschytz) in 13-bit fixed point.
fn transform(from: []const u8, stride: usize, out: *[64]i16) void {
    var d: [64]i32 = undefined;
    for (0..8) |y| for (0..8) |x| {
        d[y * 8 + x] = @as(i32, from[y * stride + x]) - 128;
    };
    for (0..8) |y| pass(&d, y * 8, 1, true);
    for (0..8) |x| pass(&d, x, 8, false);
    for (out, d) |*o, v| o.* = @intCast(v);
}

fn pass(d: *[64]i32, at: usize, step: usize, comptime first: bool) void {
    const shift = if (first) 11 else 15;
    const f = struct {
        fn round(v: i32, comptime n: u5) i32 {
            return (v + (1 << (n - 1))) >> n;
        }
    }.round;
    var s: [8]i32 = undefined;
    for (&s, 0..) |*v, i| v.* = d[at + i * step];
    const t10 = s[0] + s[7] + s[3] + s[4];
    const t13 = s[0] + s[7] - s[3] - s[4];
    const t11 = s[1] + s[6] + s[2] + s[5];
    const t12 = s[1] + s[6] - s[2] - s[5];
    d[at] = if (first) (t10 + t11) << 2 else f(t10 + t11, 2);
    d[at + 4 * step] = if (first) (t10 - t11) << 2 else f(t10 - t11, 2);
    const e = (t12 + t13) * 4433;
    d[at + 2 * step] = f(e + t13 * 6270, shift);
    d[at + 6 * step] = f(e - t12 * 15137, shift);
    const t4 = s[3] - s[4];
    const t5 = s[2] - s[5];
    const t6 = s[1] - s[6];
    const t7 = s[0] - s[7];
    const z5 = (t4 + t6 + t5 + t7) * 9633;
    const z1 = (t4 + t7) * -7373;
    const z2 = (t5 + t6) * -20995;
    const z3 = (t4 + t6) * -16069 + z5;
    const z4 = (t5 + t7) * -3196 + z5;
    d[at + 7 * step] = f(t4 * 2446 + z1 + z3, shift);
    d[at + 5 * step] = f(t5 * 16819 + z2 + z4, shift);
    d[at + 3 * step] = f(t6 * 25172 + z2 + z3, shift);
    d[at + step] = f(t7 * 12299 + z1 + z4, shift);
}

fn segment(w: *Writer, marker: u8, len: usize) Writer.Error!void {
    try w.writeAll(&.{ 0xff, marker });
    try w.writeInt(u16, @intCast(len + 2), .big);
}

pub fn encode(gpa: Allocator, w: *Writer, image: types.Image, options: Options) Error!void {
    std.debug.assert(image.width > 0 and image.height > 0 and image.pixels.len == @as(usize, image.width) * image.height * 4);
    if (image.width > 65500 or image.height > 65500) return error.TooLarge;
    const q: u32 = std.math.clamp(options.quality, 1, 100);
    const scale = if (q < 50) 5000 / q else 200 - 2 * q;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const h: u8 = if (options.gray or options.subsampling == .@"4:4:4") 1 else 2;
    const v: u8 = if (options.gray or options.subsampling != .@"4:2:0") 1 else 2;
    var list = [3]Component{ .{ .h = h, .v = v, .table = 0 }, .{ .h = 1, .v = 1, .table = 1 }, .{ .h = 1, .v = 1, .table = 1 } };
    var e: Encoder = .{
        .image = image,
        .options = options,
        .parts = list[0..if (options.gray) 1 else 3],
        .h = h,
        .v = v,
        .quant = undefined,
        .full = undefined,
        .width = std.mem.alignForward(usize, image.width, @as(usize, h) * 8),
    };
    for (&e.quant, [2]*const [64]u8{ &luma_base, &chroma_base }) |*to, base| for (to, base) |*o, b| {
        o.* = @intCast(std.math.clamp((b * scale + 50) / 100, 1, 255));
    };
    for (e.full[0..e.parts.len]) |*f| f.* = try a.alloc(u8, e.width * v * 8);
    for (e.parts) |*c| {
        c.stride = e.width * c.h / h;
        c.across = (@as(usize, image.width) * c.h + @as(usize, h) * 8 - 1) / (@as(usize, h) * 8);
        c.down = (@as(usize, image.height) * c.v + @as(usize, v) * 8 - 1) / (@as(usize, v) * 8);
        c.samples = try a.alloc(u8, c.stride * c.v * 8);
    }

    const tables = try a.create([2][2]Table);
    tables.* = usual;
    if (options.optimize) {
        const counts = try a.create([2][2][256]u32);
        counts.* = @splat(@splat(@splat(0)));
        var sink: Sink = .{ .count = counts };
        try e.scan(&sink);
        for (tables[0..if (options.gray) 1 else 2], counts[0..if (options.gray) 1 else 2]) |*t, *c| for (t, c) |*o, *f| {
            o.* = .best(f);
        };
    }
    const codes = try a.create([2][2]Codes);
    for (codes, tables) |*c, *t| for (c, t) |*o, *x| {
        o.* = .init(x);
    };

    try w.writeAll("\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00");
    const sets: usize = if (options.gray) 1 else 2;
    for (e.quant[0..sets], 0..) |*t, i| {
        try segment(w, 0xdb, 65);
        try w.writeByte(@intCast(i));
        for (zigzag[0..64]) |k| try w.writeByte(t[k]);
    }
    try segment(w, 0xc0, 6 + 3 * e.parts.len);
    try w.writeByte(8);
    try w.writeInt(u16, @intCast(image.height), .big);
    try w.writeInt(u16, @intCast(image.width), .big);
    try w.writeByte(@intCast(e.parts.len));
    for (e.parts, 1..) |c, id| try w.writeAll(&.{ @intCast(id), c.h << 4 | c.v, c.table });
    for (tables[0..sets], 0..) |*pair, i| for (pair, 0..) |*t, class| {
        const n = t.len();
        try segment(w, 0xc4, 17 + n);
        try w.writeByte(@intCast(class << 4 | i));
        try w.writeAll(&t.counts);
        try w.writeAll(t.symbols[0..n]);
    };
    try segment(w, 0xda, 4 + 2 * e.parts.len);
    try w.writeByte(@intCast(e.parts.len));
    for (e.parts, 1..) |c, id| try w.writeAll(&.{ @intCast(id), @as(u8, c.table) * 0x11 });
    try w.writeAll(&.{ 0, 63, 0 });
    var sink: Sink = .{ .write = .{ .w = w, .codes = codes } };
    try e.scan(&sink);
    try w.writeAll("\xff\xd9");
}
