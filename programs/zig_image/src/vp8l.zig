//! Lossless WebP pictures (RFC 9649, section 3), decoded.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Error = @import("types.zig").Error;

/// Where the 120 nearest distance codes of lossless WebP point: across and up (RFC 9649).
pub const near: [120][2]i8 = .{ .{ 0, 1 }, .{ 1, 0 }, .{ 1, 1 }, .{ -1, 1 }, .{ 0, 2 }, .{ 2, 0 }, .{ 1, 2 }, .{ -1, 2 }, .{ 2, 1 }, .{ -2, 1 }, .{ 2, 2 }, .{ -2, 2 }, .{ 0, 3 }, .{ 3, 0 }, .{ 1, 3 }, .{ -1, 3 }, .{ 3, 1 }, .{ -3, 1 }, .{ 2, 3 }, .{ -2, 3 }, .{ 3, 2 }, .{ -3, 2 }, .{ 0, 4 }, .{ 4, 0 }, .{ 1, 4 }, .{ -1, 4 }, .{ 4, 1 }, .{ -4, 1 }, .{ 3, 3 }, .{ -3, 3 }, .{ 2, 4 }, .{ -2, 4 }, .{ 4, 2 }, .{ -4, 2 }, .{ 0, 5 }, .{ 3, 4 }, .{ -3, 4 }, .{ 4, 3 }, .{ -4, 3 }, .{ 5, 0 }, .{ 1, 5 }, .{ -1, 5 }, .{ 5, 1 }, .{ -5, 1 }, .{ 2, 5 }, .{ -2, 5 }, .{ 5, 2 }, .{ -5, 2 }, .{ 4, 4 }, .{ -4, 4 }, .{ 3, 5 }, .{ -3, 5 }, .{ 5, 3 }, .{ -5, 3 }, .{ 0, 6 }, .{ 6, 0 }, .{ 1, 6 }, .{ -1, 6 }, .{ 6, 1 }, .{ -6, 1 }, .{ 2, 6 }, .{ -2, 6 }, .{ 6, 2 }, .{ -6, 2 }, .{ 4, 5 }, .{ -4, 5 }, .{ 5, 4 }, .{ -5, 4 }, .{ 3, 6 }, .{ -3, 6 }, .{ 6, 3 }, .{ -6, 3 }, .{ 0, 7 }, .{ 7, 0 }, .{ 1, 7 }, .{ -1, 7 }, .{ 5, 5 }, .{ -5, 5 }, .{ 7, 1 }, .{ -7, 1 }, .{ 4, 6 }, .{ -4, 6 }, .{ 6, 4 }, .{ -6, 4 }, .{ 2, 7 }, .{ -2, 7 }, .{ 7, 2 }, .{ -7, 2 }, .{ 3, 7 }, .{ -3, 7 }, .{ 7, 3 }, .{ -7, 3 }, .{ 5, 6 }, .{ -5, 6 }, .{ 6, 5 }, .{ -6, 5 }, .{ 8, 0 }, .{ 4, 7 }, .{ -4, 7 }, .{ 7, 4 }, .{ -7, 4 }, .{ 8, 1 }, .{ 8, 2 }, .{ 6, 6 }, .{ -6, 6 }, .{ 8, 3 }, .{ 5, 7 }, .{ -5, 7 }, .{ 7, 5 }, .{ -7, 5 }, .{ 8, 4 }, .{ 6, 7 }, .{ -6, 7 }, .{ 7, 6 }, .{ -7, 6 }, .{ 8, 5 }, .{ 7, 7 }, .{ -7, 7 }, .{ 8, 6 }, .{ 8, 7 } };

const Bits = struct {
    d: []const u8,
    i: usize = 0,
    held: u64 = 0,
    count: u7 = 0,

    fn fill(b: *Bits) void {
        while (b.count <= 56 and b.i < b.d.len) {
            b.held |= @as(u64, b.d[b.i]) << @intCast(b.count);
            b.i += 1;
            b.count += 8;
        }
    }

    fn take(b: *Bits, n: u6) Error!u32 {
        if (b.count < n) b.fill();
        if (b.count < n) return error.Damaged;
        const v: u32 = @truncate(b.held & ((@as(u64, 1) << n) - 1));
        b.held >>= n;
        b.count -= n;
        return v;
    }
};

/// A prefix code. The table is no larger than the longest code needs, since a file may hold
/// tens of thousands of them.
const Code = struct {
    const Entry = packed struct(u32) { value: u16, len: u16 };
    /// Codes of up to `root` bits, then the tails of longer ones.
    table: []const Entry,
    root: u4,

    const max_root = 8;

    fn read(c: *const Code, b: *Bits) Error!u16 {
        if (b.count < 15) b.fill();
        const v: u32 = @truncate(b.held & 0x7fff);
        var e = c.table[v & ((@as(u32, 1) << c.root) - 1)];
        if (e.len > c.root) e = c.table[@as(usize, e.value) + ((v >> c.root) & ((@as(u32, 1) << @intCast(e.len - c.root)) - 1))];
        if (e.len > b.count) return error.Damaged;
        b.held >>= @intCast(e.len);
        b.count -= @intCast(e.len);
        return e.value;
    }

    fn build(a: Allocator, lens: []const u8) Error!Code {
        var count: [16]u32 = @splat(0);
        var only: u16 = 0;
        var used: usize = 0;
        var longest: u8 = 0;
        for (lens, 0..) |l, i| if (l > 0) {
            count[l] += 1;
            used += 1;
            only = @intCast(i);
            longest = @max(longest, l);
        };
        if (used <= 1) {
            // One symbol, which takes no bits.
            const t = try a.alloc(Entry, 1);
            t[0] = .{ .value = only, .len = 0 };
            return .{ .table = t, .root = 0 };
        }
        var next: [16]u32 = @splat(0);
        var code: u32 = 0;
        for (1..16) |l| {
            code = (code + count[l - 1]) << 1;
            next[l] = code;
            if (code + count[l] > @as(u32, 1) << @intCast(l)) return error.Damaged;
        }
        if (code + count[15] != 1 << 15) return error.Damaged;
        const flip = struct {
            fn f(v: u32, n: u8) u32 {
                return @bitReverse(v) >> @intCast(32 - @as(u6, @intCast(n)));
            }
        }.f;
        const root: u8 = @min(longest, max_root);
        const heads = @as(usize, 1) << @intCast(root);
        const mask: u32 = @intCast(heads - 1);
        var tail: [1 << max_root]u8 = @splat(0);
        var at = next;
        if (longest > root) for (lens) |l| if (l > 0) {
            const c = flip(at[l], l);
            at[l] += 1;
            if (l > root) tail[c & mask] = @max(tail[c & mask], l - root);
        };
        var size = heads;
        var start: [1 << max_root]u16 = @splat(0);
        for (tail[0..heads], start[0..heads]) |t, *s| if (t > 0) {
            s.* = @intCast(size);
            size += @as(usize, 1) << @intCast(t);
        };
        const table = try a.alloc(Entry, size);
        for (tail[0..heads], start[0..heads], table[0..heads]) |t, s, *e| if (t > 0) {
            e.* = .{ .value = s, .len = @as(u16, root) + t };
        };
        at = next;
        for (lens, 0..) |l, i| if (l > 0) {
            const c = flip(at[l], l);
            at[l] += 1;
            const e: Entry = .{ .value = @intCast(i), .len = l };
            const long = l > root;
            const step = @as(u32, 1) << @intCast(if (long) l - root else l);
            const to: usize = if (long) @as(usize, 1) << @intCast(tail[c & mask]) else heads;
            const base: usize = if (long) start[c & mask] else 0;
            var k: usize = if (long) c >> @intCast(root) else c;
            while (k < to) : (k += step) table[base + k] = e;
        };
        return .{ .table = table, .root = @intCast(root) };
    }
};

fn readCode(a: Allocator, b: *Bits, size: usize, lens: []u8) Error!Code {
    const l = lens[0..size];
    @memset(l, 0);
    if (try b.take(1) == 1) {
        const two = try b.take(1) == 1;
        const wide = try b.take(1) == 1;
        const first = try b.take(if (wide) 8 else 1);
        if (first >= size) return error.Damaged;
        l[first] = 1;
        if (two) {
            const second = try b.take(8);
            if (second >= size) return error.Damaged;
            l[second] = 1;
        }
        return Code.build(a, l);
    }
    const order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var own: [19]u8 = @splat(0);
    for (order[0 .. 4 + try b.take(4)]) |s| own[s] = @intCast(try b.take(3));
    const c = try Code.build(a, &own);
    var left: usize = if (try b.take(1) == 1) 2 + try b.take(@intCast(2 + 2 * try b.take(3))) else size;
    if (left > size) return error.Damaged;
    var i: usize = 0;
    var before: u8 = 8;
    while (i < size and left > 0) : (left -= 1) {
        const v: u8 = @intCast(try c.read(b));
        if (v < 16) {
            l[i] = v;
            i += 1;
            if (v != 0) before = v;
            continue;
        }
        const n: usize = switch (v) {
            16 => 3 + try b.take(2),
            17 => 3 + try b.take(3),
            else => 11 + try b.take(7),
        };
        if (n > size - i) return error.Damaged;
        @memset(l[i..][0..n], if (v == 16) before else 0);
        i += n;
    }
    return Code.build(a, l);
}

const Transform = union(enum) {
    predict: Blocks,
    color: Blocks,
    green,
    palette: struct { colors: []const u32, bits: u5, width: u32 },

    const Blocks = struct { bits: u5, data: []const u32, width: u32 };
};

pub fn blocksAcross(n: u32, bits: u5) u32 {
    return (n + (@as(u32, 1) << bits) - 1) >> bits;
}

const Lossless = struct {
    a: Allocator,
    b: Bits,
    /// Room for the code lengths of one alphabet.
    lens: []u8,

    /// An entropy-coded picture. Only the main one has several groups of codes.
    fn pixels(l: *Lossless, w: u32, h: u32, main: bool) Error![]u32 {
        const b = &l.b;
        const a = l.a;
        const cache_bits: u5 = if (try b.take(1) == 1) @intCast(try b.take(4)) else 0;
        if (cache_bits > 11) return error.Damaged;
        const cache_size: usize = if (cache_bits > 0) @as(usize, 1) << cache_bits else 0;
        var groups: usize = 1;
        var map: []u32 = &.{};
        var map_bits: u5 = 0;
        if (main and try b.take(1) == 1) {
            map_bits = @intCast(2 + try b.take(3));
            map = try l.pixels(blocksAcross(w, map_bits), blocksAcross(h, map_bits), false);
            for (map) |*m| {
                m.* = (m.* >> 8) & 0xffff;
                groups = @max(groups, m.* + 1);
            }
        }
        // Each group takes its codes from the data, which so bounds how many there can be.
        const codes = try a.alloc([5]Code, groups);
        for (codes) |*g| for (g, [5]usize{ 256 + 24 + cache_size, 256, 256, 256, 40 }) |*c, size| {
            c.* = try readCode(a, b, size, l.lens);
        };
        const cache = try a.alloc(u32, cache_size);
        @memset(cache, 0);
        const n = @as(usize, w) * h;
        const out = try a.alloc(u32, n);
        const across = if (map.len > 0) blocksAcross(w, map_bits) else 0;
        var i: usize = 0;
        var x: u32 = 0;
        var y: u32 = 0;
        var g = &codes[0];
        while (i < n) {
            if (map.len > 0) g = &codes[map[@as(usize, y >> map_bits) * across + (x >> map_bits)]];
            const s = try g[0].read(b);
            var count: usize = 1;
            if (s < 256) {
                const red = try g[1].read(b);
                const blue = try g[2].read(b);
                const alpha = try g[3].read(b);
                out[i] = @as(u32, alpha) << 24 | @as(u32, red) << 16 | @as(u32, s) << 8 | blue;
            } else if (s < 256 + 24) {
                count = try distance(b, s - 256);
                const far = try distance(b, try g[4].read(b));
                const back: usize = if (far > 120) far - 120 else blk: {
                    const p = near[far - 1];
                    const v = @as(i64, p[1]) * w + p[0];
                    break :blk @intCast(@max(1, v));
                };
                if (back > i) return error.Damaged;
                count = @min(count, n - i);
                for (0..count) |k| out[i + k] = out[i + k - back];
            } else {
                const k = s - 256 - 24;
                if (k >= cache.len) return error.Damaged;
                out[i] = cache[k];
            }
            if (cache_bits > 0) for (out[i..][0..count]) |p| {
                cache[(p *% 0x1e35a7bd) >> @intCast(32 - @as(u6, cache_bits))] = p;
            };
            i += count;
            x += @intCast(count);
            while (x >= w) {
                x -= w;
                y += 1;
            }
        }
        return out;
    }

    /// Lengths and distances share one way of writing numbers.
    fn distance(b: *Bits, s: u32) Error!usize {
        if (s < 4) return s + 1;
        const extra: u6 = @intCast((s - 2) >> 1);
        return (@as(usize, 2 + (s & 1)) << extra) + try b.take(extra) + 1;
    }

    /// The stream after its header: transforms, then the picture they are undone on.
    fn run(l: *Lossless, w: u32, h: u32) Error![]u32 {
        const b = &l.b;
        var list: [4]Transform = undefined;
        var n: usize = 0;
        var seen: [4]bool = @splat(false);
        var width = w;
        while (try b.take(1) == 1) {
            const kind = try b.take(2);
            if (seen[kind]) return error.Damaged;
            seen[kind] = true;
            list[n] = switch (kind) {
                0, 1 => blk: {
                    const bits: u5 = @intCast(2 + try b.take(3));
                    const across = blocksAcross(width, bits);
                    const t: Transform.Blocks = .{ .bits = bits, .width = across, .data = try l.pixels(across, blocksAcross(h, bits), false) };
                    break :blk if (kind == 0) .{ .predict = t } else .{ .color = t };
                },
                2 => .green,
                else => blk: {
                    const size = try b.take(8) + 1;
                    const colors = try l.pixels(size, 1, false);
                    for (1..size) |i| colors[i] = addPixels(colors[i], colors[i - 1]);
                    const bits: u5 = if (size <= 2) 3 else if (size <= 4) 2 else if (size <= 16) 1 else 0;
                    const t: Transform = .{ .palette = .{ .colors = colors, .bits = bits, .width = width } };
                    width = blocksAcross(width, bits);
                    break :blk t;
                },
            };
            n += 1;
        }
        var p = try l.pixels(width, h, true);
        while (n > 0) {
            n -= 1;
            switch (list[n]) {
                .green => for (p) |*x| {
                    const g = (x.* >> 8) & 0xff;
                    x.* = (x.* & 0xff00ff00) | (((x.* & 0x00ff00ff) +% (g << 16 | g)) & 0x00ff00ff);
                },
                .color => |t| undoColor(p, width, t),
                .predict => |t| undoPredict(p, width, t),
                .palette => |t| {
                    const out = try l.a.alloc(u32, @as(usize, t.width) * h);
                    const depth: u5 = @intCast(@as(u32, 8) >> t.bits);
                    const each = (@as(u32, 1) << t.bits) - 1;
                    for (0..h) |y| for (0..t.width) |x| {
                        const v = p[y * width + (x >> t.bits)] >> 8 & 0xff;
                        const k = if (t.bits == 0) v else v >> @intCast((x & each) * depth) & ((@as(u32, 1) << depth) - 1);
                        out[y * t.width + x] = if (k < t.colors.len) t.colors[k] else 0;
                    };
                    p = out;
                    width = t.width;
                },
            }
        }
        return p;
    }
};

pub fn addPixels(a: u32, b: u32) u32 {
    return (((a & 0xff00ff00) +% (b & 0xff00ff00)) & 0xff00ff00) | (((a & 0x00ff00ff) +% (b & 0x00ff00ff)) & 0x00ff00ff);
}

fn undoColor(p: []u32, w: u32, t: Transform.Blocks) void {
    const part = struct {
        fn f(m: u32, c: u32) u32 {
            const v = @as(i32, @as(i8, @bitCast(@as(u8, @truncate(m))))) * @as(i8, @bitCast(@as(u8, @truncate(c))));
            return @bitCast(v >> 5);
        }
    }.f;
    for (p, 0..) |*x, i| {
        const m = t.data[(i / w >> t.bits) * t.width + (i % w >> t.bits)];
        const green = x.* >> 8;
        const red = (x.* >> 16) +% part(m, green) & 0xff;
        const blue = x.* +% part(m >> 8, green) +% part(m >> 16, red) & 0xff;
        x.* = (x.* & 0xff00ff00) | red << 16 | blue;
    }
}

fn average(a: u32, b: u32) u32 {
    return ((a ^ b) & 0xfefefefe) / 2 + (a & b);
}

fn channel(p: u32, i: u5) i32 {
    return @intCast(p >> (i * 8) & 0xff);
}

/// What a mode of the predictor transform expects from the pixels before.
pub inline fn predict(mode: u32, left: u32, top: u32, corner: u32, right: u32) u32 {
    return switch (mode) {
        1 => left,
        2 => top,
        3 => right,
        4 => corner,
        5 => average(average(left, right), top),
        6 => average(left, corner),
        7 => average(left, top),
        8 => average(corner, top),
        9 => average(top, right),
        10 => average(average(left, corner), average(top, right)),
        11 => blk: {
            var d: i32 = 0;
            for (0..4) |c| d += @as(i32, @intCast(@abs(channel(top, @intCast(c)) - channel(corner, @intCast(c))))) - @as(i32, @intCast(@abs(channel(left, @intCast(c)) - channel(corner, @intCast(c)))));
            break :blk if (d < 0) left else top;
        },
        12 => blk: {
            var v: u32 = 0;
            for (0..4) |c| v |= @as(u32, @intCast(std.math.clamp(channel(left, @intCast(c)) + channel(top, @intCast(c)) - channel(corner, @intCast(c)), 0, 255))) << @intCast(c * 8);
            break :blk v;
        },
        13 => blk: {
            const m = average(left, top);
            var v: u32 = 0;
            for (0..4) |c| {
                const q = channel(m, @intCast(c));
                v |= @as(u32, @intCast(std.math.clamp(q + @divTrunc(q - channel(corner, @intCast(c)), 2), 0, 255))) << @intCast(c * 8);
            }
            break :blk v;
        },
        else => 0xff000000,
    };
}

fn undoPredict(p: []u32, w: u32, t: Transform.Blocks) void {
    if (p.len == 0) return;
    p[0] = addPixels(p[0], 0xff000000);
    for (1..@min(w, p.len)) |i| p[i] = addPixels(p[i], p[i - 1]);
    var i: usize = w;
    var y: usize = 1;
    while (i < p.len) : (y += 1) {
        p[i] = addPixels(p[i], p[i - w]);
        i += 1;
        for (1..w) |x| {
            const mode = t.data[(y >> t.bits) * t.width + (x >> t.bits)] >> 8 & 15;
            const left = p[i - 1];
            const top = p[i - w];
            const corner = p[i - w - 1];
            // Past the right edge this is the first pixel of the row itself.
            const right = p[i - w + 1];
            p[i] = addPixels(p[i], predict(mode, left, top, corner, right));
            i += 1;
        }
    }
}

/// Longest alphabet: green, length codes and the largest colour cache.
const max_alphabet = 256 + 24 + 2048;

pub const Size = struct { w: u32, h: u32, has_alpha: bool };

pub fn sizeOf(d: []const u8) Error!Size {
    if (d.len < 5 or d[0] != 0x2f) return error.Damaged;
    const v = std.mem.readInt(u32, d[1..5], .little);
    if (v >> 29 != 0) return error.Damaged;
    return .{ .w = (v & 0x3fff) + 1, .h = (v >> 14 & 0x3fff) + 1, .has_alpha = v >> 28 & 1 == 1 };
}

/// Pixels as 0xAARRGGBB, from an arena. The caller has checked the size.
pub fn decode(a: Allocator, d: []const u8) Error![]u32 {
    const s = try sizeOf(d);
    return run(a, d[5..], s.w, s.h);
}

/// The stream without its header, as alpha is stored.
pub fn run(a: Allocator, d: []const u8, w: u32, h: u32) Error![]u32 {
    var l: Lossless = .{ .a = a, .b = .{ .d = d }, .lens = try a.alloc(u8, max_alphabet) };
    return l.run(w, h);
}
