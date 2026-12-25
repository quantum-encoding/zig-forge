//! Lossless WebP encoder: every pixel comes back exactly, the colour under full transparency
//! included. It tries a palette, prediction and neither, and keeps the smallest.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const types = @import("types.zig");
const vp8l = @import("vp8l.zig");

pub const Error = Allocator.Error || Writer.Error || error{TooLarge};

pub const Options = struct {
    /// Places looked at for each match: more is smaller and slower.
    depth: u16 = 32,
};

const max_length = 4096;
/// How far back a match may be; the format's most, less the 120 codes for near places.
const max_distance = (1 << 20) - 120;

const Bits = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    acc: u64 = 0,
    n: u6 = 0,

    fn put(b: *Bits, v: u32, n: u6) Allocator.Error!void {
        std.debug.assert(n <= 32 and (n == 32 or v >> @intCast(n) == 0));
        b.acc |= @as(u64, v) << b.n;
        b.n += n;
        while (b.n >= 8) {
            try b.out.append(b.gpa, @truncate(b.acc));
            b.acc >>= 8;
            b.n -= 8;
        }
    }

    fn finish(b: *Bits) Allocator.Error!void {
        if (b.n > 0) try b.out.append(b.gpa, @truncate(b.acc));
        b.n = 0;
        b.acc = 0;
    }
};

/// Code lengths of at most `limit` bits for these counts, and the codes, first bit lowest.
const Code = struct {
    lens: []u8,
    codes: []u16,
    /// With a single symbol in use, it takes no bits.
    single: bool = false,

    fn init(a: Allocator, counts: []const u32, limit: u5) Allocator.Error!Code {
        const c: Code = .{ .lens = try a.alloc(u8, counts.len), .codes = try a.alloc(u16, counts.len) };
        @memset(c.lens, 0);
        @memset(c.codes, 0);
        const Node = struct { weight: u64, left: u16 = 0, right: u16 = 0, symbol: u16 = 0 };
        const nodes = try a.alloc(Node, 2 * counts.len + 1);
        var used: usize = 0;
        for (counts) |n| used += @intFromBool(n > 0);
        if (used <= 1) {
            for (c.lens, counts) |*l, n| l.* = @intFromBool(n > 0);
            return .{ .lens = c.lens, .codes = c.codes, .single = true };
        }
        var floor: u64 = 1;
        while (true) : (floor *= 2) {
            // Raising the small counts makes the tree flatter, until it is flat enough.
            var n: usize = 0;
            for (counts, 0..) |v, i| if (v > 0) {
                nodes[n] = .{ .weight = @max(v, floor), .symbol = @intCast(i) };
                n += 1;
            };
            std.mem.sort(Node, nodes[0..n], {}, struct {
                fn before(_: void, x: Node, y: Node) bool {
                    return if (x.weight != y.weight) x.weight < y.weight else x.symbol < y.symbol;
                }
            }.before);
            // Two queues: the leaves, and the joined nodes, both in order of weight.
            var leaf: usize = 0;
            var joined = n;
            var end = n;
            while (end < 2 * n - 1) : (end += 1) {
                var pick: [2]u16 = undefined;
                for (&pick) |*p| {
                    if (leaf < n and (joined == end or nodes[leaf].weight <= nodes[joined].weight)) {
                        p.* = @intCast(leaf);
                        leaf += 1;
                    } else {
                        p.* = @intCast(joined);
                        joined += 1;
                    }
                }
                nodes[end] = .{ .weight = nodes[pick[0]].weight + nodes[pick[1]].weight, .left = pick[0], .right = pick[1] };
            }
            // From the root down, `weight` becomes the depth.
            nodes[end - 1].weight = 0;
            var deepest: u64 = 0;
            var i = end;
            while (i > 0) {
                i -= 1;
                const d = nodes[i].weight;
                if (i >= n) {
                    nodes[nodes[i].left].weight = d + 1;
                    nodes[nodes[i].right].weight = d + 1;
                } else {
                    deepest = @max(deepest, d);
                    c.lens[nodes[i].symbol] = @intCast(@min(d, 255));
                }
            }
            if (deepest <= limit) break;
        }
        var code: u32 = 0;
        for (1..@as(usize, limit) + 1) |len| {
            for (c.lens, c.codes) |l, *o| if (l == len) {
                o.* = @intCast(@bitReverse(@as(u16, @intCast(code))) >> @intCast(16 - len));
                code += 1;
            };
            code <<= 1;
        }
        return c;
    }

    fn put(c: *const Code, b: *Bits, symbol: usize) Allocator.Error!void {
        std.debug.assert(c.lens[symbol] > 0);
        if (!c.single) try b.put(c.codes[symbol], @intCast(c.lens[symbol]));
    }

    const order = [19]u8{ 17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

    fn write(c: *const Code, a: Allocator, b: *Bits) Allocator.Error!void {
        var some: [2]u32 = .{ 0, 0 };
        var used: usize = 0;
        for (c.lens, 0..) |l, i| if (l > 0) {
            if (used < 2) some[used] = @intCast(i);
            used += 1;
        };
        if (used <= 2 and some[0] < 256 and some[1] < 256) {
            try b.put(1, 1);
            try b.put(@intFromBool(used == 2), 1);
            const wide = some[0] > 1;
            try b.put(@intFromBool(wide), 1);
            try b.put(some[0], if (wide) 8 else 1);
            if (used == 2) try b.put(some[1], 8);
            return;
        }
        const Token = struct { symbol: u8, extra: u8 = 0, bits: u4 = 0 };
        var tokens: std.ArrayList(Token) = .empty;
        var counts: [19]u32 = @splat(0);
        var i: usize = 0;
        // 16 repeats the last length that was not 0, which starts as 8.
        var last: u8 = 8;
        while (i < c.lens.len) {
            const l = c.lens[i];
            var n: usize = 1;
            while (i + n < c.lens.len and c.lens[i + n] == l) n += 1;
            i += n;
            while (n > 0) {
                const t: Token, const took: usize = if (l == 0 and n >= 11)
                    .{ .{ .symbol = 18, .extra = @intCast(@min(n, 138) - 11), .bits = 7 }, @min(n, 138) }
                else if (l == 0 and n >= 3)
                    .{ .{ .symbol = 17, .extra = @intCast(@min(n, 10) - 3), .bits = 3 }, @min(n, 10) }
                else if (l != 0 and l == last and n >= 3)
                    .{ .{ .symbol = 16, .extra = @intCast(@min(n, 6) - 3), .bits = 2 }, @min(n, 6) }
                else
                    .{ .{ .symbol = l }, 1 };
                if (l != 0) last = l;
                counts[t.symbol] += 1;
                try tokens.append(a, t);
                n -= took;
            }
        }
        const lengths = try Code.init(a, &counts, 7);
        var n: usize = 19;
        while (n > 4 and lengths.lens[order[n - 1]] == 0) n -= 1;
        try b.put(0, 1);
        try b.put(@intCast(n - 4), 4);
        for (order[0..n]) |k| try b.put(lengths.lens[k], 3);
        try b.put(0, 1);
        for (tokens.items) |t| {
            try lengths.put(b, t.symbol);
            try b.put(t.extra, t.bits);
        }
    }
};

/// A literal pixel when `length` is 0, else a copy.
const Step = struct { length: u16, value: u32 };

/// Lengths and distances share one way of writing numbers: a symbol, and further bits.
fn prefix(v: u32) struct { symbol: u8, extra: u32, bits: u5 } {
    const d = v - 1;
    if (d < 4) return .{ .symbol = @intCast(d), .extra = 0, .bits = 0 };
    const top: u5 = @intCast(31 - @clz(d));
    const bits = top - 1;
    return .{ .symbol = @intCast(2 * @as(u32, top) + (d >> bits & 1)), .extra = d & ((@as(u32, 1) << bits) - 1), .bits = bits };
}

/// Cut the pixels into literals and copies.
fn steps(a: Allocator, p: []const u32, w: u32, depth: u16) Allocator.Error![]Step {
    var out: std.ArrayList(Step) = .empty;
    const hash_bits = 16;
    const none = std.math.maxInt(u32);
    const head = try a.alloc(u32, 1 << hash_bits);
    @memset(head, none);
    const chain = try a.alloc(u32, p.len);
    // Codes for near places, by how far up and across they are.
    var codes: [8][16]u8 = @splat(@splat(0));
    for (vp8l.near, 1..) |n, code| {
        const at = &codes[@intCast(n[1])][@intCast(n[0] + 7)];
        if (at.* == 0) at.* = @intCast(code);
    }
    const Search = struct {
        p: []const u32,
        head: []u32,
        chain: []u32,
        w: u32,
        depth: u16,

        fn hash(s: @This(), i: usize) usize {
            const v = @as(u64, s.p[i + 1]) << 32 | s.p[i];
            return @intCast((v *% 0x9e3779b97f4a7c15) >> (64 - hash_bits));
        }
        fn add(s: @This(), i: usize) void {
            if (i + 1 >= s.p.len) return;
            const h = s.hash(i);
            s.chain[i] = s.head[h];
            s.head[h] = @intCast(i);
        }
        fn length(s: @This(), i: usize, j: usize) usize {
            const most = @min(max_length, s.p.len - i);
            var n: usize = 0;
            while (n < most and s.p[i + n] == s.p[j + n]) n += 1;
            return n;
        }
        /// The longest match for `i`, and how far back it is.
        fn find(s: @This(), i: usize) [2]usize {
            var best = [2]usize{ 0, 0 };
            if (i + 1 >= s.p.len) return best;
            // The pixel before and the one above are cheap to name, and often right.
            if (i >= 1) best = .{ s.length(i, i - 1), 1 };
            if (i >= s.w) {
                const n = s.length(i, i - s.w);
                if (n > best[0]) best = .{ n, s.w };
            }
            var j = s.head[s.hash(i)];
            for (0..s.depth) |_| {
                if (j == none or i - j > max_distance or best[0] >= 256) break;
                if (i + best[0] < s.p.len and s.p[j + best[0]] == s.p[i + best[0]]) {
                    const n = s.length(i, j);
                    // A far place costs some more bits, about a pixel's worth.
                    if (n > best[0] + 1) best = .{ n, i - j };
                }
                j = s.chain[j];
            }
            return best;
        }
    };
    const s: Search = .{ .p = p, .head = head, .chain = chain, .w = w, .depth = depth };
    var i: usize = 0;
    var ahead: ?[2]usize = null;
    while (i < p.len) {
        const m = ahead orelse s.find(i);
        ahead = null;
        s.add(i);
        if (m[0] >= 3 or (m[0] == 2 and (m[1] == 1 or m[1] == w))) {
            if (m[0] < 64) {
                const next = s.find(i + 1);
                if (next[0] > m[0] + 1) {
                    try out.append(a, .{ .length = 0, .value = p[i] });
                    i += 1;
                    ahead = next;
                    continue;
                }
            }
            try out.append(a, .{ .length = @intCast(m[0]), .value = place(m[1], w, &codes) });
            for (1..m[0]) |k| s.add(i + k);
            i += m[0];
        } else {
            try out.append(a, .{ .length = 0, .value = p[i] });
            i += 1;
        }
    }
    return out.items;
}

/// The number that stands for a distance.
fn place(distance: usize, w: u32, codes: *const [8][16]u8) u32 {
    const up = distance / w;
    const left = distance % w;
    // `near` counts across to the left.
    if (up < 8 and left <= 8) {
        const c = codes[up][left + 7];
        if (c != 0) return c;
    }
    if (up + 1 < 8 and w - left <= 7) {
        const c = codes[up + 1][7 - (w - left)];
        if (c != 0) return c;
    }
    return @intCast(distance + 120);
}

const Cache = struct {
    colors: []u32,
    bits: u4,

    fn slot(c: Cache, v: u32) usize {
        return (v *% 0x1e35a7bd) >> @intCast(32 - @as(u6, c.bits));
    }
    fn put(c: Cache, v: u32) void {
        if (c.bits > 0) c.colors[c.slot(v)] = v;
    }
    /// The slot a colour is in.
    fn find(c: Cache, v: u32) ?usize {
        if (c.bits == 0) return null;
        const i = c.slot(v);
        return if (c.colors[i] == v) i else null;
    }
};

const sizes = [5]usize{ 256 + 24, 256, 256, 256, 40 };

/// Count or write every symbol: green with lengths and cache slots, red, blue, alpha, distances.
fn walk(p: []const u32, list: []const Step, cache: Cache, counts: ?*const [5][]u32, codes: ?*const [5]Code, b: ?*Bits) Allocator.Error!void {
    @memset(cache.colors, 0);
    var i: usize = 0;
    for (list) |s| {
        if (s.length == 0) {
            const v = s.value;
            if (cache.find(v)) |slot| {
                if (counts) |c| c[0][256 + 24 + slot] += 1;
                if (codes) |c| try c[0].put(b.?, 256 + 24 + slot);
            } else for ([4]u5{ 8, 16, 0, 24 }, 0..) |shift, k| {
                const x = v >> shift & 0xff;
                if (counts) |c| c[k][x] += 1;
                if (codes) |c| try c[k].put(b.?, x);
            }
            cache.put(v);
            i += 1;
            continue;
        }
        const n = prefix(s.length);
        const d = prefix(s.value);
        if (counts) |c| {
            c[0][256 + @as(usize, n.symbol)] += 1;
            c[4][d.symbol] += 1;
        }
        if (codes) |c| {
            try c[0].put(b.?, 256 + @as(usize, n.symbol));
            try b.?.put(n.extra, n.bits);
            try c[4].put(b.?, d.symbol);
            try b.?.put(d.extra, d.bits);
        }
        if (cache.bits > 0) for (p[i..][0..s.length]) |v| cache.put(v);
        i += s.length;
    }
}

/// About how many bits these counts take.
fn cost(counts: []const u32) f64 {
    var sum: f64 = 0;
    var out: f64 = 0;
    for (counts) |n| if (n > 0) {
        const v: f64 = @floatFromInt(n);
        sum += v;
        // And some for the symbol's place in the code itself.
        out += 5 - v * @log2(v);
    };
    return if (sum > 0) out + sum * @log2(sum) else 0;
}

/// Pixels as entropy-coded data. `main` is the picture itself, not a transform's part.
fn pixels(gpa: Allocator, b: *Bits, p: []const u32, w: u32, main: bool, depth: u16) Allocator.Error!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try steps(a, p, w, depth);
    const colors = try a.alloc(u32, 1 << 10);
    var counts: [5][]u32 = undefined;
    for (&counts, sizes, 0..) |*c, n, k| c.* = try a.alloc(u32, n + (if (k == 0) @as(usize, 1 << 10) else 0));
    var best: u4 = 0;
    var least: f64 = std.math.inf(f64);
    for ([_]u4{ 0, 2, 4, 6, 8, 10 }) |bits| {
        for (counts) |c| @memset(c, 0);
        try walk(p, list, .{ .colors = colors[0 .. @as(usize, 1) << bits], .bits = bits }, &counts, null, null);
        var sum: f64 = 0;
        for (counts) |c| sum += cost(c);
        if (sum < least) {
            least = sum;
            best = bits;
        }
    }
    const cache: Cache = .{ .colors = colors[0 .. @as(usize, 1) << best], .bits = best };
    for (counts) |c| @memset(c, 0);
    try walk(p, list, cache, &counts, null, null);
    try b.put(@intFromBool(best > 0), 1);
    if (best > 0) try b.put(best, 4);
    // One set of codes for the whole picture.
    if (main) try b.put(0, 1);
    var codes: [5]Code = undefined;
    for (&codes, counts, 0..) |*c, n, k| {
        const size = sizes[k] + if (k == 0 and best > 0) cache.colors.len else 0;
        c.* = try .init(a, n[0..size], 15);
        try c.write(a, b);
    }
    try walk(p, list, cache, null, &codes, b);
}

fn subtract(x: u32, y: u32) u32 {
    return ((0x00ff00ff +% (x & 0xff00ff00) -% (y & 0xff00ff00)) & 0xff00ff00) | ((0xff00ff00 +% (x & 0x00ff00ff) -% (y & 0x00ff00ff)) & 0x00ff00ff);
}

const block_bits = 4;

/// Write the predictor transform, and give what is left of the pixels.
fn predicted(gpa: Allocator, a: Allocator, b: *Bits, p: []const u32, w: u32, h: u32, depth: u16) Allocator.Error![]u32 {
    const across = vp8l.blocksAcross(w, block_bits);
    const down = vp8l.blocksAcross(h, block_bits);
    const modes = try a.alloc(u32, @as(usize, across) * down);
    const out = try a.alloc(u32, p.len);
    for (0..down) |by| for (0..across) |bx| {
        var best: u32 = 0;
        var least: u64 = std.math.maxInt(u64);
        const y1 = @min(h, (by + 1) << block_bits);
        const x1 = @min(w, (bx + 1) << block_bits);
        for (0..14) |mode| {
            var sum: u64 = 0;
            for (by << block_bits..y1) |y| for (bx << block_bits..x1) |x| {
                sum += distanceOf(subtract(p[y * w + x], guess(p, w, x, y, @intCast(mode))));
            };
            if (sum < least) {
                least = sum;
                best = @intCast(mode);
            }
        }
        modes[by * across + bx] = 0xff000000 | best << 8;
        for (by << block_bits..y1) |y| for (bx << block_bits..x1) |x| {
            out[y * w + x] = subtract(p[y * w + x], guess(p, w, x, y, best));
        };
    };
    try b.put(1, 1);
    try b.put(0, 2);
    try b.put(block_bits - 2, 3);
    try pixels(gpa, b, modes, across, false, depth);
    return out;
}

/// How far a difference is from none.
fn distanceOf(v: u32) u32 {
    const d: @Vector(4, u8) = @bitCast(v);
    return @reduce(.Add, @as(@Vector(4, u32), @min(d, @as(@Vector(4, u8), @splat(0)) -% d)));
}

fn guess(p: []const u32, w: u32, x: usize, y: usize, mode: u32) u32 {
    const i = y * w + x;
    if (y == 0) return if (x == 0) 0xff000000 else p[i - 1];
    if (x == 0) return p[i - w];
    return vp8l.predict(mode, p[i - 1], p[i - w], p[i - w - 1], p[i - w + 1]);
}

/// The colours, sorted, if there are at most 256.
fn palette(p: []const u32, out: *[256]u32) ?[]u32 {
    var n: usize = 0;
    var last: ?u32 = null;
    for (p) |v| {
        if (v == last) continue;
        last = v;
        const at = std.sort.lowerBound(u32, out[0..n], v, struct {
            fn f(x: u32, y: u32) std.math.Order {
                return std.math.order(x, y);
            }
        }.f);
        if (at < n and out[at] == v) continue;
        if (n == 256) return null;
        std.mem.copyBackwards(u32, out[at + 1 .. n + 1], out[at..n]);
        out[at] = v;
        n += 1;
    }
    return out[0..n];
}

fn indexed(gpa: Allocator, a: Allocator, b: *Bits, p: []const u32, w: u32, h: u32, colors: []const u32, depth: u16) Allocator.Error!void {
    try b.put(1, 1);
    try b.put(3, 2);
    try b.put(@intCast(colors.len - 1), 8);
    const steps_ = try a.alloc(u32, colors.len);
    steps_[0] = colors[0];
    for (steps_[1..], colors[1..], colors[0 .. colors.len - 1]) |*o, c, before| o.* = subtract(c, before);
    try pixels(gpa, b, steps_, @intCast(colors.len), false, depth);
    try b.put(0, 1);
    const pack: u5 = if (colors.len <= 2) 3 else if (colors.len <= 4) 2 else if (colors.len <= 16) 1 else 0;
    const across = vp8l.blocksAcross(w, pack);
    const out = try a.alloc(u32, @as(usize, across) * h);
    @memset(out, 0xff000000);
    const each = (@as(usize, 1) << pack) - 1;
    for (0..h) |y| for (p[y * w ..][0..w], 0..) |v, x| {
        const k: u32 = @intCast(std.sort.lowerBound(u32, colors, v, struct {
            fn f(m: u32, n: u32) std.math.Order {
                return std.math.order(m, n);
            }
        }.f));
        out[y * across + (x >> pack)] |= k << @intCast(8 + (x & each) * (@as(usize, 8) >> pack));
    };
    try pixels(gpa, b, out, across, true, depth);
}

pub fn encode(gpa: Allocator, w: *Writer, image: types.Image, options: Options) Error!void {
    std.debug.assert(image.width > 0 and image.height > 0 and image.pixels.len == @as(usize, image.width) * image.height * 4);
    if (image.width > 1 << 14 or image.height > 1 << 14) return error.TooLarge;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try a.alloc(u32, image.pixels.len / 4);
    for (p, 0..) |*o, i| {
        const c = image.pixels[i * 4 ..][0..4];
        o.* = @as(u32, c[3]) << 24 | @as(u32, c[0]) << 16 | @as(u32, c[1]) << 8 | c[2];
    }
    const depth = @max(1, options.depth);
    var best: ?[]const u8 = null;
    var room: [256]u32 = undefined;
    const few = palette(p, &room);
    if (few) |colors| {
        var b: Bits = .{ .gpa = a };
        try indexed(gpa, a, &b, p, image.width, image.height, colors, depth);
        try b.finish();
        best = b.out.items;
    }
    // With so few colours nothing else is as small.
    if (few == null or few.?.len > 16) {
        for (p) |*v| {
            const g = v.* >> 8 & 0xff;
            v.* = subtract(v.*, g << 16 | g);
        }
        for ([2]bool{ true, false }) |predict| {
            var b: Bits = .{ .gpa = a };
            // Taking green away comes first here, so it is undone last.
            try b.put(1, 1);
            try b.put(2, 2);
            const left = if (predict) try predicted(gpa, a, &b, p, image.width, image.height, depth) else p;
            try b.put(0, 1);
            try pixels(gpa, &b, left, image.width, true, depth);
            try b.finish();
            if (best == null or b.out.items.len < best.?.len) best = b.out.items;
        }
    }
    const data = best.?;
    const n = 5 + data.len;
    const total = std.math.cast(u32, 12 + n + (n & 1)) orelse return error.TooLarge;
    try w.writeAll("RIFF");
    try w.writeInt(u32, total, .little);
    try w.writeAll("WEBPVP8L");
    try w.writeInt(u32, @intCast(n), .little);
    try w.writeByte(0x2f);
    try w.writeInt(u32, (image.width - 1) | (image.height - 1) << 14 | @as(u32, @intFromBool(!image.isOpaque())) << 28, .little);
    try w.writeAll(data);
    if (n & 1 == 1) try w.writeByte(0);
}
