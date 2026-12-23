//! WebP pictures (RFC 9649): lossless, lossy (VP8 key frames, RFC 6386) with or without a
//! separate alpha, and the first frame of animations. Lossy pictures come out exactly as
//! libwebp gives them, chroma smoothing included. Damaged data gives an error or, past the end
//! of a partition, zeros, as the format allows; sizes are checked before memory is taken.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zr = @import("zraster");
const image = @import("image.zig");
const tables = @import("webp_tables.zig");
const Error = image.Error;

pub fn is(d: []const u8) bool {
    return d.len >= 16 and std.mem.eql(u8, d[0..4], "RIFF") and std.mem.eql(u8, d[8..12], "WEBP");
}

const Chunks = struct {
    d: []const u8,
    i: usize = 0,

    const Chunk = struct { tag: [4]u8, data: []const u8 };

    fn next(c: *Chunks) ?Chunk {
        if (c.d.len - c.i < 8) return null;
        const size = std.mem.readInt(u32, c.d[c.i + 4 ..][0..4], .little);
        const from = c.i + 8;
        // A last chunk cut short is read as far as it goes.
        const n = @min(size, c.d.len - from);
        const out: Chunk = .{ .tag = c.d[c.i..][0..4].*, .data = c.d[from..][0..n] };
        c.i = @min(c.d.len, from + n + n % 2);
        return out;
    }
};

fn int24(d: *const [3]u8) u32 {
    return std.mem.readInt(u24, d, .little);
}

pub fn decode(gpa: Allocator, d: []const u8) Error!image.Image {
    if (!is(d)) return error.BadImage;
    var chunks: Chunks = .{ .d = d, .i = 12 };
    var canvas: ?[2]u32 = null;
    var alpha: ?[]const u8 = null;
    while (chunks.next()) |c| {
        if (std.mem.eql(u8, &c.tag, "VP8X")) {
            if (c.data.len < 10) return error.BadImage;
            canvas = .{ int24(c.data[4..7]) + 1, int24(c.data[7..10]) + 1 };
            try image.checkSize(canvas.?[0], canvas.?[1]);
        } else if (std.mem.eql(u8, &c.tag, "ALPH")) {
            alpha = c.data;
        } else if (std.mem.eql(u8, &c.tag, "VP8 ") or std.mem.eql(u8, &c.tag, "VP8L")) {
            return .{ .surface = try picture(gpa, c, alpha) };
        } else if (std.mem.eql(u8, &c.tag, "ANMF")) {
            const size = canvas orelse return error.BadImage;
            return .{ .surface = try frame(gpa, c.data, size) };
        }
    }
    return error.BadImage;
}

/// The first frame of an animation, on a clear canvas.
fn frame(gpa: Allocator, d: []const u8, canvas: [2]u32) Error!zr.Surface {
    if (d.len < 16) return error.BadImage;
    const x = int24(d[0..3]) * 2;
    const y = int24(d[3..6]) * 2;
    const w = int24(d[6..9]) + 1;
    const h = int24(d[9..12]) + 1;
    if (x + w > canvas[0] or y + h > canvas[1]) return error.BadImage;
    var chunks: Chunks = .{ .d = d, .i = 16 };
    var alpha: ?[]const u8 = null;
    while (chunks.next()) |c| {
        if (std.mem.eql(u8, &c.tag, "ALPH")) alpha = c.data;
        if (!std.mem.eql(u8, &c.tag, "VP8 ") and !std.mem.eql(u8, &c.tag, "VP8L")) continue;
        var part = try picture(gpa, c, alpha);
        if (part.width != w or part.height != h) {
            part.deinit(gpa);
            return error.BadImage;
        }
        if (w == canvas[0] and h == canvas[1]) return part;
        defer part.deinit(gpa);
        const out = zr.Surface.init(gpa, canvas[0], canvas[1]) catch return error.OutOfMemory;
        for (0..h) |j| @memcpy(out.row(@intCast(y + j))[x..][0..w], part.row(@intCast(j))[0..w]);
        return out;
    }
    return error.BadImage;
}

fn picture(gpa: Allocator, c: Chunks.Chunk, alpha: ?[]const u8) Error!zr.Surface {
    if (std.mem.eql(u8, &c.tag, "VP8L")) return lossless(gpa, c.data);
    return lossy(gpa, c.data, alpha);
}

// ---- lossless ----------------------------------------------------------------------------------------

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
        if (b.count < n) return error.BadImage;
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
        if (e.len > b.count) return error.BadImage;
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
            if (code + count[l] > @as(u32, 1) << @intCast(l)) return error.BadImage;
        }
        if (code + count[15] != 1 << 15) return error.BadImage;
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
        if (first >= size) return error.BadImage;
        l[first] = 1;
        if (two) {
            const second = try b.take(8);
            if (second >= size) return error.BadImage;
            l[second] = 1;
        }
        return Code.build(a, l);
    }
    const order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    var own: [19]u8 = @splat(0);
    for (order[0 .. 4 + try b.take(4)]) |s| own[s] = @intCast(try b.take(3));
    const c = try Code.build(a, &own);
    var left: usize = if (try b.take(1) == 1) 2 + try b.take(@intCast(2 + 2 * try b.take(3))) else size;
    if (left > size) return error.BadImage;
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
        if (n > size - i) return error.BadImage;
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

fn blocksAcross(n: u32, bits: u5) u32 {
    return (n + (@as(u32, 1) << bits) - 1) >> bits;
}

const Lossless = struct {
    a: Allocator,
    b: Bits,
    /// Decoded pixels so far, over all the sub-pictures; a bound on the work.
    lens: []u8,

    /// An entropy-coded picture. Only the main one has several groups of codes.
    fn pixels(l: *Lossless, w: u32, h: u32, main: bool) Error![]u32 {
        const b = &l.b;
        const a = l.a;
        const cache_bits: u5 = if (try b.take(1) == 1) @intCast(try b.take(4)) else 0;
        if (cache_bits > 11) return error.BadImage;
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
                    const p = tables.near[far - 1];
                    const v = @as(i64, p[1]) * w + p[0];
                    break :blk @intCast(@max(1, v));
                };
                if (back > i) return error.BadImage;
                count = @min(count, n - i);
                for (0..count) |k| out[i + k] = out[i + k - back];
            } else {
                const k = s - 256 - 24;
                if (k >= cache.len) return error.BadImage;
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
            if (seen[kind]) return error.BadImage;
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

fn addPixels(a: u32, b: u32) u32 {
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
            const guess = switch (mode) {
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
            p[i] = addPixels(p[i], guess);
            i += 1;
        }
    }
}

/// Longest alphabet: green, length codes and the largest colour cache.
const max_alphabet = 256 + 24 + 2048;

fn lossless(gpa: Allocator, d: []const u8) Error!zr.Surface {
    if (d.len < 5 or d[0] != 0x2f) return error.BadImage;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l: Lossless = .{ .a = a, .b = .{ .d = d[1..] }, .lens = try a.alloc(u8, max_alphabet) };
    const w = try l.b.take(14) + 1;
    const h = try l.b.take(14) + 1;
    const has_alpha = try l.b.take(1) == 1;
    if (try l.b.take(3) != 0) return error.BadImage;
    try image.checkSize(w, h);
    const p = try l.run(w, h);
    const out = zr.Surface.init(gpa, w, h) catch return error.OutOfMemory;
    for (out.pixels, p) |*o, x| o.* = if (!has_alpha) x | 0xff000000 else zr.color.premultiply(@truncate(x >> 16), @truncate(x >> 8), @truncate(x), @truncate(x >> 24));
    return out;
}

// ---- lossy ---------------------------------------------------------------------------------------------

/// The arithmetic decoder of RFC 6386, section 7. Past the end it reads zeros.
const Bools = struct {
    d: []const u8,
    i: usize = 0,
    value: u64 = 0,
    range: u32 = 255,
    /// Bits held below the byte being compared.
    bits: i32 = -8,

    fn init(d: []const u8) Bools {
        var b: Bools = .{ .d = d };
        b.fill();
        return b;
    }

    fn fill(b: *Bools) void {
        while (b.bits <= 40) {
            b.value = b.value << 8 | if (b.i < b.d.len) b.d[b.i] else 0;
            b.i += 1;
            b.bits += 8;
        }
    }

    fn bit(b: *Bools, prob: u8) bool {
        if (b.bits < 0) b.fill();
        const split = 1 + ((b.range - 1) * prob >> 8);
        const big = @as(u64, split) << @intCast(b.bits);
        const set = b.value >= big;
        if (set) {
            b.range -= split;
            b.value -= big;
        } else b.range = split;
        const shift = @clz(b.range) - 24;
        b.range <<= @intCast(shift);
        b.bits -= shift;
        return set;
    }

    fn one(b: *Bools) u1 {
        return @intFromBool(b.bit(128));
    }

    fn number(b: *Bools, n: usize) u32 {
        var v: u32 = 0;
        for (0..n) |_| v = v << 1 | b.one();
        return v;
    }

    fn signed(b: *Bools, n: usize) i32 {
        const v: i32 = @intCast(b.number(n));
        return if (b.one() == 1) -v else v;
    }

    fn optional(b: *Bools, n: usize) i32 {
        return if (b.one() == 1) b.signed(n) else 0;
    }
};

const Mode = enum(u8) { dc, tm, ve, he, ld, rd, vr, vl, hd, hu };

const Quant = struct { y: [2]i32, y2: [2]i32, uv: [2]i32 };

const Filter = struct { limit: u8 = 0, inner_limit: u8 = 0, high: u8 = 0, inner: bool = false };

const Planes = struct {
    /// Whole macroblocks, before cropping.
    y: []u8,
    u: []u8,
    v: []u8,
    across: usize,
};

const Lossy = struct {
    a: Allocator,
    b: Bools,
    w: u32,
    h: u32,
    mbw: usize,
    mbh: usize,
    probs: [4][8][3][11]u8 = tables.coefficients,
    planes: Planes,

    const zigzag = [16]u8{ 0, 1, 4, 8, 5, 2, 3, 6, 9, 12, 13, 10, 7, 11, 14, 15 };
    const bands = [17]u8{ 0, 1, 2, 3, 6, 4, 5, 6, 6, 6, 6, 6, 6, 6, 6, 7, 0 };

    fn quantizer(q: i32, delta: [5]i32) Quant {
        const at = struct {
            fn f(v: i32, top: i32) usize {
                return @intCast(std.math.clamp(v, 0, top));
            }
        }.f;
        return .{
            .y = .{ tables.dc[at(q + delta[0], 127)], tables.ac[at(q, 127)] },
            .y2 = .{ @as(i32, tables.dc[at(q + delta[1], 127)]) * 2, @max(8, @divTrunc(@as(i32, tables.ac[at(q + delta[2], 127)]) * 155, 100)) },
            .uv = .{ tables.dc[at(q + delta[3], 117)], tables.ac[at(q + delta[4], 127)] },
        };
    }

    /// Read one block's coefficients. Gives the place after the last one that is not zero.
    fn block(l: *const Lossy, b: *Bools, kind: usize, first: usize, ctx_in: usize, q: [2]i32, out: *[16]i16) usize {
        var n = first;
        var p = &l.probs[kind][bands[n]][ctx_in];
        while (n < 16) {
            if (!b.bit(p[0])) return n;
            while (!b.bit(p[1])) {
                n += 1;
                if (n == 16) return 16;
                p = &l.probs[kind][bands[n]][0];
            }
            var v: i32 = 1;
            var ctx: usize = 1;
            if (b.bit(p[2])) {
                ctx = 2;
                v = large(b, p);
            }
            if (b.bit(128)) v = -v;
            out[zigzag[n]] = @truncate(v * q[@intFromBool(n > 0)]);
            n += 1;
            p = &l.probs[kind][bands[n]][ctx];
        }
        return 16;
    }

    fn large(b: *Bools, p: *const [11]u8) i32 {
        const bit = struct {
            fn f(x: *Bools, prob: u8) i32 {
                return @intFromBool(x.bit(prob));
            }
        }.f;
        if (!b.bit(p[3])) return if (!b.bit(p[4])) 2 else 3 + bit(b, p[5]);
        if (!b.bit(p[6])) {
            if (!b.bit(p[7])) return 5 + bit(b, 159);
            const high = bit(b, 165);
            return 7 + 2 * high + bit(b, 145);
        }
        const high: usize = @intFromBool(b.bit(p[8]));
        const cat = 2 * high + @intFromBool(b.bit(p[9 + high]));
        const extra = [4][]const u8{ &.{ 173, 148, 140 }, &.{ 176, 155, 140, 135 }, &.{ 180, 157, 141, 134, 130 }, &.{ 254, 254, 243, 230, 196, 177, 153, 140, 133, 130, 129 } };
        var v: i32 = 0;
        for (extra[cat]) |x| v = v * 2 + bit(b, x);
        return v + 3 + (@as(i32, 8) << @intCast(cat));
    }

    fn smallMode(b: *Bools, p: *const [9]u8) Mode {
        if (!b.bit(p[0])) return .dc;
        if (!b.bit(p[1])) return .tm;
        if (!b.bit(p[2])) return .ve;
        if (!b.bit(p[3])) {
            if (!b.bit(p[4])) return .he;
            return if (!b.bit(p[5])) .rd else .vr;
        }
        if (!b.bit(p[6])) return .ld;
        if (!b.bit(p[7])) return .vl;
        return if (!b.bit(p[8])) .hd else .hu;
    }
};

fn clip(v: i32) u8 {
    return @intCast(std.math.clamp(v, 0, 255));
}

/// The inverse transform of section 14, added to what is predicted.
fn addResidue(c: *const [16]i16, to: []u8, stride: usize) void {
    const m1 = struct {
        fn f(v: i32) i32 {
            return @as(i32, @intCast(@as(i64, v) * 20091 >> 16)) + v;
        }
    }.f;
    const m2 = struct {
        fn f(v: i32) i32 {
            return @intCast(@as(i64, v) * 35468 >> 16);
        }
    }.f;
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a = @as(i32, c[i]) + c[8 + i];
        const b = @as(i32, c[i]) - c[8 + i];
        const d = m2(c[4 + i]) - m1(c[12 + i]);
        const e = m1(c[4 + i]) + m2(c[12 + i]);
        t[i * 4 + 0] = a + e;
        t[i * 4 + 1] = b + d;
        t[i * 4 + 2] = b - d;
        t[i * 4 + 3] = a - e;
    }
    for (0..4) |i| {
        const dc = t[i] + 4;
        const a = dc + t[8 + i];
        const b = dc - t[8 + i];
        const d = m2(t[4 + i]) - m1(t[12 + i]);
        const e = m1(t[4 + i]) + m2(t[12 + i]);
        const row = to[i * stride ..][0..4];
        for (row, [4]i32{ a + e, b + d, b - d, a - e }) |*o, v| o.* = clip(o.* + (v >> 3));
    }
}

/// The transform that joins the sixteen luma blocks' first coefficients.
fn spreadFirst(c: *const [16]i16, out: *[16][16]i16) void {
    var t: [16]i32 = undefined;
    for (0..4) |i| {
        const a0 = @as(i32, c[i]) + c[12 + i];
        const a1 = @as(i32, c[4 + i]) + c[8 + i];
        const a2 = @as(i32, c[4 + i]) - c[8 + i];
        const a3 = @as(i32, c[i]) - c[12 + i];
        t[i] = a0 + a1;
        t[8 + i] = a0 - a1;
        t[4 + i] = a3 + a2;
        t[12 + i] = a3 - a2;
    }
    for (0..4) |i| {
        const r = t[i * 4 ..][0..4];
        const dc = r[0] + 3;
        const a0 = dc + r[3];
        const a1 = r[1] + r[2];
        const a2 = r[1] - r[2];
        const a3 = dc - r[3];
        for ([4]i32{ a0 + a1, a3 + a2, a0 - a1, a3 - a2 }, 0..) |v, k| out[i * 4 + k][0] = @truncate(v >> 3);
    }
}

/// Predict a whole square block of `n` from the row above and the column to the left.
fn predict(p: []u8, at: usize, stride: usize, n: usize, mode: Mode, x: usize, y: usize) void {
    switch (mode) {
        .ve => for (0..n) |j| {
            if (y == 0) @memset(p[at + j * stride ..][0..n], 127) else @memcpy(p[at + j * stride ..][0..n], p[at - stride ..][0..n]);
        },
        .he => for (0..n) |j| {
            @memset(p[at + j * stride ..][0..n], if (x == 0) 129 else p[at + j * stride - 1]);
        },
        .tm => {
            const corner: i32 = if (y == 0) 127 else if (x == 0) 129 else p[at - stride - 1];
            for (0..n) |j| {
                const left: i32 = if (x == 0) 129 else p[at + j * stride - 1];
                for (0..n) |i| p[at + j * stride + i] = clip(left + (if (y == 0) @as(i32, 127) else p[at - stride + i]) - corner);
            }
        },
        else => {
            var sum: usize = 0;
            var count: usize = 0;
            if (y > 0) {
                for (p[at - stride ..][0..n]) |v| sum += v;
                count += n;
            }
            if (x > 0) {
                for (0..n) |j| sum += p[at + j * stride - 1];
                count += n;
            }
            const v: u8 = if (count == 0) 128 else @intCast((sum + count / 2) / count);
            for (0..n) |j| @memset(p[at + j * stride ..][0..n], v);
        },
    }
}

/// Predict a 4 by 4 block. `e` holds the pixels around it: the left column from the bottom up,
/// the corner at 4, and eight along the top.
fn predictSmall(p: []u8, at: usize, stride: usize, mode: Mode, e: *const [13]u8) void {
    const three = struct {
        fn f(a: u8, b: u8, c: u8) u8 {
            return @intCast((@as(u32, a) + 2 * @as(u32, b) + c + 2) >> 2);
        }
    }.f;
    const T = struct {
        e: *const [13]u8,
        /// The smoothed pixel at `i`, and the one half way to the next.
        fn s(t: @This(), i: usize) u8 {
            return three(t.e[i - 1], t.e[i], t.e[i + 1]);
        }
        fn h(t: @This(), i: usize) u8 {
            return @intCast((@as(u32, t.e[i]) + t.e[i + 1] + 1) >> 1);
        }
    };
    const t: T = .{ .e = e };
    var b: [4][4]u8 = undefined;
    switch (mode) {
        .dc => {
            var v: u32 = 4;
            for (0..4) |i| v += @as(u32, e[i]) + e[5 + i];
            b = @splat(@splat(@intCast(v >> 3)));
        },
        .tm => for (0..4) |r| for (0..4) |c| {
            b[r][c] = clip(@as(i32, e[3 - r]) + e[5 + c] - e[4]);
        },
        .ve => b = @splat(.{ t.s(5), t.s(6), t.s(7), t.s(8) }),
        .he => for (0..4) |r| {
            b[r] = @splat(if (r == 3) three(e[1], e[0], e[0]) else three(e[4 - r], e[3 - r], e[2 - r]));
        },
        .ld => for (0..4) |r| for (0..4) |c| {
            const i = r + c;
            b[r][c] = if (i == 6) three(e[11], e[12], e[12]) else t.s(6 + i);
        },
        .rd => for (0..4) |r| for (0..4) |c| {
            b[r][c] = t.s(4 + c - r);
        },
        .vr => b = .{
            .{ t.h(4), t.h(5), t.h(6), t.h(7) },
            .{ t.s(4), t.s(5), t.s(6), t.s(7) },
            .{ t.s(3), t.h(4), t.h(5), t.h(6) },
            .{ t.s(2), t.s(4), t.s(5), t.s(6) },
        },
        .vl => b = .{
            .{ t.h(5), t.h(6), t.h(7), t.h(8) },
            .{ t.s(6), t.s(7), t.s(8), t.s(9) },
            .{ t.h(6), t.h(7), t.h(8), t.s(10) },
            .{ t.s(7), t.s(8), t.s(9), t.s(11) },
        },
        .hd => b = .{
            .{ t.h(3), t.s(4), t.s(5), t.s(6) },
            .{ t.h(2), t.s(3), t.h(3), t.s(4) },
            .{ t.h(1), t.s(2), t.h(2), t.s(3) },
            .{ t.h(0), t.s(1), t.h(1), t.s(2) },
        },
        .hu => {
            const l = [4]u8{ e[3], e[2], e[1], e[0] };
            const h = struct {
                fn f(x: u8, y: u8) u8 {
                    return @intCast((@as(u32, x) + y + 1) >> 1);
                }
            }.f;
            const v = l[3];
            b = .{
                .{ h(l[0], l[1]), three(l[0], l[1], l[2]), h(l[1], l[2]), three(l[1], l[2], l[3]) },
                .{ h(l[1], l[2]), three(l[1], l[2], l[3]), h(l[2], l[3]), three(l[2], l[3], l[3]) },
                .{ h(l[2], l[3]), three(l[2], l[3], l[3]), v, v },
                .{ v, v, v, v },
            };
        },
    }
    for (0..4) |r| @memcpy(p[at + r * stride ..][0..4], &b[r]);
}

fn lossy(gpa: Allocator, d: []const u8, alpha: ?[]const u8) Error!zr.Surface {
    if (d.len < 10) return error.BadImage;
    const tag = int24(d[0..3]);
    // Only key frames stand alone.
    if (tag & 1 != 0 or !std.mem.eql(u8, d[3..6], "\x9d\x01\x2a")) return error.BadImage;
    const w: u32 = std.mem.readInt(u16, d[6..8], .little) & 0x3fff;
    const h: u32 = std.mem.readInt(u16, d[8..10], .little) & 0x3fff;
    try image.checkSize(w, h);
    const first_size: usize = tag >> 5;
    const rest = d[10..];
    if (first_size > rest.len) return error.BadImage;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const mbw: usize = (w + 15) / 16;
    const mbh: usize = (h + 15) / 16;
    const planes: Planes = .{
        .y = try a.alloc(u8, mbw * mbh * 256),
        .u = try a.alloc(u8, mbw * mbh * 64),
        .v = try a.alloc(u8, mbw * mbh * 64),
        .across = mbw * 16,
    };
    var l: Lossy = .{ .a = a, .b = .init(rest[0..first_size]), .w = w, .h = h, .mbw = mbw, .mbh = mbh, .planes = planes };
    const filters = try reconstruct(&l, rest[first_size..]);
    if (filters.list.len > 0) smooth(&l, filters);
    const cover = if (alpha) |x| try alphaPlane(a, x, w, h) else null;
    const out = zr.Surface.init(gpa, w, h) catch return error.OutOfMemory;
    paint(&l, out, cover);
    return out;
}

const Filters = struct { list: []Filter, simple: bool };

fn reconstruct(l: *Lossy, rest: []const u8) Error!Filters {
    const b = &l.b;
    const a = l.a;
    _ = b.number(2); // colour space and clamping
    // Segments: up to four kinds of macroblock with settings of their own.
    const segmented = b.one() == 1;
    var with_map = false;
    var absolute = false;
    var segment_q: [4]i32 = @splat(0);
    var segment_level: [4]i32 = @splat(0);
    var segment_probs: [3]u8 = @splat(255);
    if (segmented) {
        with_map = b.one() == 1;
        if (b.one() == 1) {
            absolute = b.one() == 1;
            for (&segment_q) |*q| q.* = b.optional(7);
            for (&segment_level) |*q| q.* = b.optional(6);
        }
        if (with_map) for (&segment_probs) |*p| {
            p.* = if (b.one() == 1) @intCast(b.number(8)) else 255;
        };
    }
    const simple = b.one() == 1;
    const level: i32 = @intCast(b.number(6));
    const sharpness: i32 = @intCast(b.number(3));
    const adjusted = b.one() == 1;
    var for_frame: i32 = 0;
    var for_small: i32 = 0;
    if (adjusted and b.one() == 1) {
        for (0..4) |i| {
            const v = b.optional(6);
            if (i == 0) for_frame = v;
        }
        for (0..4) |i| {
            const v = b.optional(6);
            if (i == 0) for_small = v;
        }
    }
    const parts = @as(usize, 1) << @intCast(b.number(2));
    const q: i32 = @intCast(b.number(7));
    var delta: [5]i32 = undefined;
    for (&delta) |*x| x.* = b.optional(4);
    _ = b.one();
    for (&l.probs, tables.coefficient_updates) |*p4, u4_| for (p4, u4_) |*p3, u3_| for (p3, u3_) |*p2, u2_| for (p2, u2_) |*p, u| {
        if (b.bit(u)) p.* = @intCast(b.number(8));
    };
    const skips = b.one() == 1;
    const skip_prob: u8 = if (skips) @intCast(b.number(8)) else 0;

    if (rest.len < 3 * (parts - 1)) return error.BadImage;
    var data = rest[3 * (parts - 1) ..];
    const streams = try a.alloc(Bools, parts);
    for (streams, 0..) |*s, i| {
        const n = if (i + 1 < parts) @min(int24(rest[i * 3 ..][0..3]), data.len) else data.len;
        s.* = .init(data[0..n]);
        data = data[n..];
    }

    var quants: [4]Quant = undefined;
    var levels: [4]i32 = undefined;
    for (0..4) |i| {
        quants[i] = Lossy.quantizer(if (!segmented) q else if (absolute) segment_q[i] else q + segment_q[i], delta);
        levels[i] = if (!segmented) level else if (absolute) segment_level[i] else level + segment_level[i];
    }
    const filters: []Filter = if (level > 0) try a.alloc(Filter, l.mbw * l.mbh) else &.{};

    const Beside = struct { y2: bool = false, y: [4]bool = @splat(false), u: [2]bool = @splat(false), v: [2]bool = @splat(false), modes: [4]Mode = @splat(.dc) };
    const above = try a.alloc(Beside, l.mbw);
    @memset(above, .{});
    const p = l.planes;
    const across = p.across;
    for (0..l.mbh) |my| {
        const s = &streams[my % parts];
        // A picture cut off part way would otherwise cost as much as a whole one.
        if (b.i > b.d.len + 16) return error.BadImage;
        var left: Beside = .{};
        for (0..l.mbw) |mx| {
            const up = &above[mx];
            const segment: usize = if (!with_map) 0 else if (b.bit(segment_probs[0])) 2 + @as(usize, @intFromBool(b.bit(segment_probs[2]))) else @intFromBool(b.bit(segment_probs[1]));
            const skipped = skips and b.bit(skip_prob);
            const small = !b.bit(145);
            var modes: [16]Mode = undefined;
            var whole: Mode = .dc;
            if (small) {
                for (0..4) |r| for (0..4) |c| {
                    const m = Lossy.smallMode(b, &tables.small_modes[@intFromEnum(up.modes[c])][@intFromEnum(left.modes[r])]);
                    modes[r * 4 + c] = m;
                    up.modes[c] = m;
                    left.modes[r] = m;
                };
            } else {
                whole = if (b.bit(156)) (if (b.bit(128)) .tm else .he) else (if (b.bit(163)) .ve else .dc);
                up.modes = @splat(whole);
                left.modes = @splat(whole);
            }
            const chroma: Mode = if (!b.bit(142)) .dc else if (!b.bit(114)) .ve else if (b.bit(183)) .tm else .he;

            var c: [24][16]i16 = @splat(@splat(0));
            var any = false;
            if (!skipped) {
                const qz = &quants[segment];
                var kind: usize = 3;
                var from: usize = 0;
                if (!small) {
                    var first: [16]i16 = @splat(0);
                    const n = l.block(s, 1, 0, @as(usize, @intFromBool(up.y2)) + @intFromBool(left.y2), qz.y2, &first);
                    up.y2 = n > 0;
                    left.y2 = n > 0;
                    spreadFirst(&first, c[0..16]);
                    kind = 0;
                    from = 1;
                }
                for (0..4) |r| for (0..4) |k| {
                    const o = &c[r * 4 + k];
                    const n = l.block(s, kind, from, @as(usize, @intFromBool(up.y[k])) + @intFromBool(left.y[r]), qz.y, o);
                    up.y[k] = n > from;
                    left.y[r] = n > from;
                    any = any or n > 1 or o[0] != 0;
                };
                inline for (.{ "u", "v" }, .{ 16, 20 }) |name, base| for (0..2) |r| for (0..2) |k| {
                    const o = &c[base + r * 2 + k];
                    const n = l.block(s, 2, 0, @as(usize, @intFromBool(@field(up, name)[k])) + @intFromBool(@field(left, name)[r]), qz.uv, o);
                    @field(up, name)[k] = n > 0;
                    @field(left, name)[r] = n > 0;
                    any = any or n > 1 or o[0] != 0;
                };
            } else {
                up.y = @splat(false);
                up.u = @splat(false);
                up.v = @splat(false);
                left.y = @splat(false);
                left.u = @splat(false);
                left.v = @splat(false);
                if (!small) {
                    up.y2 = false;
                    left.y2 = false;
                }
            }

            const at = my * 16 * across + mx * 16;
            if (small) {
                // The four pixels up and to the right serve all the blocks on that side.
                var beyond: [4]u8 = @splat(127);
                if (my > 0) beyond = if (mx + 1 < l.mbw) p.y[at - across + 16 ..][0..4].* else @splat(p.y[at - across + 15]);
                for (0..16) |i| {
                    const x = i % 4;
                    const y = i / 4;
                    const o = at + y * 4 * across + x * 4;
                    const has_top = my > 0 or y > 0;
                    const has_left = mx > 0 or x > 0;
                    var e: [13]u8 = undefined;
                    for (0..4) |k| {
                        e[3 - k] = if (has_left) p.y[o + k * across - 1] else 129;
                        e[5 + k] = if (has_top) p.y[o - across + k] else 127;
                    }
                    e[4] = if (!has_top) 127 else if (!has_left) 129 else p.y[o - across - 1];
                    const upper: [4]u8 = if (x == 3) beyond else if (has_top) p.y[o - across + 4 ..][0..4].* else @splat(127);
                    e[9..13].* = upper;
                    predictSmall(p.y, o, across, modes[i], &e);
                    if (any) addResidue(&c[i], p.y[o..], across);
                }
            } else {
                predict(p.y, at, across, 16, whole, mx, my);
                if (any) for (0..16) |i| addResidue(&c[i], p.y[at + i / 4 * 4 * across + i % 4 * 4 ..], across);
            }
            const half = across / 2;
            const at2 = my * 8 * half + mx * 8;
            for ([2][]u8{ p.u, p.v }, [2]usize{ 16, 20 }) |plane, base| {
                predict(plane, at2, half, 8, chroma, mx, my);
                if (any) for (0..4) |i| addResidue(&c[base + i], plane[at2 + i / 2 * 4 * half + i % 2 * 4 ..], half);
            }

            if (filters.len > 0) {
                var v = levels[segment];
                if (adjusted) v += for_frame + if (small) for_small else 0;
                v = std.math.clamp(v, 0, 63);
                var in = v;
                if (sharpness > 0) in = @min(if (sharpness > 4) in >> 2 else in >> 1, 9 - sharpness);
                in = @max(in, 1);
                filters[my * l.mbw + mx] = if (v == 0) .{} else .{
                    .limit = @intCast(2 * v + in),
                    .inner_limit = @intCast(in),
                    .high = if (v >= 40) 2 else if (v >= 15) 1 else 0,
                    .inner = small or any,
                };
            }
        }
    }
    return .{ .list = filters, .simple = simple };
}

// ---- the loop filter, section 15 -----------------------------------------------------------------------

fn small8(v: i32) i32 {
    return std.math.clamp(v, -128, 127);
}

fn toPixel(v: i32) u8 {
    return @intCast(small8(v) + 128);
}

const Edge = struct {
    p: []u8,
    /// From one pixel to the next across the edge.
    s: usize,

    fn at(e: Edge, o: usize) i32 {
        return @as(i32, e.p[o]) - 128;
    }

    fn within(e: Edge, o: usize, limit: i32) bool {
        const s = e.s;
        return @abs(e.at(o - s) - e.at(o)) * 2 + @abs(e.at(o - 2 * s) - e.at(o + s)) / 2 <= limit;
    }

    fn calm(e: Edge, o: usize, limit: i32) bool {
        const s = e.s;
        const near = struct {
            fn f(x: Edge, i: usize, j: usize, n: i32) bool {
                return @abs(x.at(i) - x.at(j)) <= n;
            }
        }.f;
        return near(e, o - 4 * s, o - 3 * s, limit) and near(e, o - 3 * s, o - 2 * s, limit) and near(e, o - 2 * s, o - s, limit) and
            near(e, o + 3 * s, o + 2 * s, limit) and near(e, o + 2 * s, o + s, limit) and near(e, o + s, o, limit);
    }

    fn sharp(e: Edge, o: usize, limit: i32) bool {
        return @abs(e.at(o - 2 * e.s) - e.at(o - e.s)) > limit or @abs(e.at(o + e.s) - e.at(o)) > limit;
    }

    fn adjust(e: Edge, o: usize, wide: bool) i32 {
        const s = e.s;
        const p0 = e.at(o - s);
        const q0 = e.at(o);
        const x = small8((if (wide) small8(e.at(o - 2 * s) - e.at(o + s)) else 0) + 3 * (q0 - p0));
        const b = small8(x + 3) >> 3;
        const a = small8(x + 4) >> 3;
        e.p[o] = toPixel(q0 - a);
        e.p[o - s] = toPixel(p0 + b);
        return a;
    }

    fn outer(e: Edge, o: usize, limit: i32, f: Filter) void {
        if (!e.within(o, limit) or !e.calm(o, f.inner_limit)) return;
        if (e.sharp(o, f.high)) {
            _ = e.adjust(o, true);
            return;
        }
        const s = e.s;
        const w = small8(small8(e.at(o - 2 * s) - e.at(o + s)) + 3 * (e.at(o) - e.at(o - s)));
        for ([3]i32{ 27, 18, 9 }, 0..) |k, i| {
            const a = small8((k * w + 63) >> 7);
            e.p[o + i * s] = toPixel(e.at(o + i * s) - a);
            e.p[o - (i + 1) * s] = toPixel(e.at(o - (i + 1) * s) + a);
        }
    }

    fn inner(e: Edge, o: usize, limit: i32, f: Filter) void {
        if (!e.within(o, limit) or !e.calm(o, f.inner_limit)) return;
        const s = e.s;
        const high = e.sharp(o, f.high);
        const p1 = e.at(o - 2 * s);
        const q1 = e.at(o + s);
        const a = (e.adjust(o, high) + 1) >> 1;
        if (high) return;
        e.p[o + s] = toPixel(q1 - a);
        e.p[o - 2 * s] = toPixel(p1 + a);
    }
};

fn smooth(l: *const Lossy, filters: Filters) void {
    const p = l.planes;
    for (0..l.mbh) |my| for (0..l.mbw) |mx| {
        const f = filters.list[my * l.mbw + mx];
        if (f.limit == 0) continue;
        const planes = [3]struct { []u8, usize, usize }{ .{ p.y, p.across, 16 }, .{ p.u, p.across / 2, 8 }, .{ p.v, p.across / 2, 8 } };
        // Upright edges first, then level ones.
        for ([2]bool{ true, false }) |upright| for (planes[0..if (filters.simple) 1 else 3]) |q| {
            const stride = q[1];
            const n = q[2];
            const at = my * n * stride + mx * n;
            const e: Edge = .{ .p = q[0], .s = if (upright) 1 else stride };
            const along: usize = if (upright) stride else 1;
            if ((if (upright) mx else my) > 0) for (0..n) |i| {
                const o = at + i * along;
                const limit = @as(i32, f.limit) + 4;
                if (!filters.simple) e.outer(o, limit, f) else if (e.within(o, limit)) _ = e.adjust(o, true);
            };
            if (f.inner) {
                var k: usize = 4;
                while (k < n) : (k += 4) for (0..n) |i| {
                    const o = at + k * e.s + i * along;
                    if (!filters.simple) e.inner(o, f.limit, f) else if (e.within(o, f.limit)) _ = e.adjust(o, true);
                };
            }
        };
    };
}

// ---- colour and alpha ----------------------------------------------------------------------------------

fn paint(l: *const Lossy, out: zr.Surface, cover: ?[]const u8) void {
    const p = l.planes;
    const half = p.across / 2;
    const rows = (l.h + 1) / 2;
    for (0..l.h) |y| {
        // A row lies between two rows of chroma, nearer to its own.
        const own = y / 2;
        const other = if (y % 2 == 0) own -| 1 else @min(own + 1, rows - 1);
        const row = out.row(@intCast(y));
        const u: Chroma = .{ .near = p.u[own * half ..][0..half], .far = p.u[other * half ..][0..half], .w = l.w };
        const v: Chroma = .{ .near = p.v[own * half ..][0..half], .far = p.v[other * half ..][0..half], .w = l.w };
        for (row, 0..) |*o, x| {
            const c = rgb(p.y[y * p.across + x], u.at(x), v.at(x));
            const a = if (cover) |k| k[y * l.w + x] else 255;
            o.* = zr.color.premultiply(c[0], c[1], c[2], a);
        }
    }
}

const Chroma = struct {
    near: []const u8,
    far: []const u8,
    w: u32,

    /// Weighted 9, 3, 3, 1 from the four samples around, rounded in the two steps libwebp
    /// takes.
    fn at(c: Chroma, x: usize) u8 {
        const n = c.near;
        const f = c.far;
        if (x == 0 or x == c.w - 1 and c.w % 2 == 0) {
            const i = x / 2;
            return @intCast((3 * @as(u32, n[i]) + f[i] + 2) >> 2);
        }
        const i = x / 2;
        const j = if (x % 2 == 0) i - 1 else i + 1;
        const sum = @as(u32, n[i]) + n[j] + f[i] + f[j] + 8;
        const mixed = (sum + 2 * (@as(u32, n[j]) + f[i])) >> 3;
        return @intCast((mixed + n[i]) >> 1);
    }
};

fn rgb(y: u8, u: u8, v: u8) [3]u8 {
    const hi = struct {
        fn f(x: u8, k: i32) i32 {
            return @as(i32, x) * k >> 8;
        }
    }.f;
    const l = hi(y, 19077);
    const c = [3]i32{ l + hi(v, 26149) - 14234, l - hi(u, 6419) - hi(v, 13320) + 8708, l + hi(u, 33050) - 17685 };
    var out: [3]u8 = undefined;
    for (&out, c) |*o, x| o.* = clip(x >> 6);
    return out;
}

fn alphaPlane(a: Allocator, d: []const u8, w: u32, h: u32) Error![]const u8 {
    if (d.len < 1) return error.BadImage;
    const n = @as(usize, w) * h;
    const out = try a.alloc(u8, n);
    switch (d[0] & 3) {
        0 => {
            if (d.len - 1 < n) return error.BadImage;
            @memcpy(out, d[1..][0..n]);
        },
        1 => {
            var l: Lossless = .{ .a = a, .b = .{ .d = d[1..] }, .lens = try a.alloc(u8, max_alphabet) };
            for (out, try l.run(w, h)) |*o, p| o.* = @truncate(p >> 8);
        },
        else => return error.BadImage,
    }
    const how = d[0] >> 2 & 3;
    if (how == 0) return out;
    for (0..h) |y| for (0..w) |x| {
        const i = y * w + x;
        const guess: u8 = if (i == 0) 0 else if (y == 0) out[i - 1] else if (x == 0) out[i - w] else switch (how) {
            1 => out[i - 1],
            2 => out[i - w],
            else => clip(@as(i32, out[i - 1]) + out[i - w] - out[i - w - 1]),
        };
        out[i] +%= guess;
    };
    return out;
}
