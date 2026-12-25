//! Finds where a match could begin from the bytes that every match begins with: one string,
//! up to three bytes, or up to 64 strings at once (Teddy, from Intel's Hyperscan). It may
//! name places where there is no match, but never passes over one where there is.

const std = @import("std");
const builtin = @import("builtin");
const parse = @import("parse.zig");
const unicode = @import("unicode.zig");
const Allocator = std.mem.Allocator;
const Node = parse.Node;

const avx2 = builtin.zig_backend == .stage2_llvm and builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .avx2);
/// The larger one only when compiled for a processor that has it.
const width = if (avx2) 32 else 16;
const V = @Vector(width, u8);
const Mask = if (avx2) u32 else u16;

pub const Prefilter = struct {
    /// All strings, one after the other.
    bytes: []const u8,
    literals: []const Literal,
    kind: Kind,
    longest: usize,
    /// The pattern is one string and nothing else.
    exact: bool,

    pub const Literal = struct { from: u32, len: u32 };
    const Kind = union(enum) { few: [3]u8, string: String, teddy: *const Teddy };

    pub fn deinit(p: *Prefilter, gpa: Allocator) void {
        if (p.kind == .teddy) gpa.destroy(p.kind.teddy);
        gpa.free(p.bytes);
        gpa.free(p.literals);
    }

    pub fn literal(p: *const Prefilter, i: usize) []const u8 {
        return p.bytes[p.literals[i].from..][0..p.literals[i].len];
    }

    /// How far a search from `from` that gave `got` can go ahead when more text will come: near
    /// the end a string may be there in part, and it may begin before one that is there.
    pub fn sure(p: *const Prefilter, text: []const u8, from: usize, got: ?usize) usize {
        const edge = @max(from, text.len -| (p.longest - 1));
        return @min(edge, got orelse edge);
    }

    /// The first place at or after `from` where one of the strings lies in `text`.
    pub fn find(p: *const Prefilter, text: []const u8, from: usize) ?usize {
        return switch (p.kind) {
            .few => |f| findFew(text, from, f),
            .string => |s| s.find(p.bytes, text, from),
            .teddy => |t| t.find(p, text, from),
        };
    }
};

fn load(text: []const u8, at: usize) V {
    return text[at..][0..width].*;
}

fn mask(v: @Vector(width, bool)) Mask {
    return @bitCast(v);
}

fn findFew(text: []const u8, from: usize, few: [3]u8) ?usize {
    var i = from;
    while (i + width <= text.len) : (i += width) {
        const v = load(text, i);
        const m = mask(v == @as(V, @splat(few[0]))) | mask(v == @as(V, @splat(few[1]))) | mask(v == @as(V, @splat(few[2])));
        if (m != 0) return i + @ctz(m);
    }
    while (i < text.len) : (i += 1) {
        const b = text[i];
        if (b == few[0] or b == few[1] or b == few[2]) return i;
    }
    return null;
}

/// About how often a byte occurs in text and in programs; a larger number is more often.
fn common(b: u8) u8 {
    return switch (b) {
        ' ' => 255,
        'e', 't', 'a', 'o', 'n', 'i', 's', 'r' => 240,
        'h', 'l', 'd', 'c', 'u', 'm', 'p', 'f', '\n' => 210,
        'g', 'w', 'y', 'b', '.', ',', '_', '0', '1', '-', '/', '"', '=', '(', ')' => 170,
        'v', 'k', '2'...'9', ':', ';', 'A', 'C', 'E', 'I', 'S', 'T', 0 => 130,
        'x', 'j', 'q', 'z', '<', '>', '{', '}', '[', ']', '*', '\'', '\t' => 90,
        'B', 'D', 'F'...'H', 'J'...'R', 'U'...'Z' => 80,
        0x80...0xbf => 100,
        else => 40,
    };
}

const String = struct {
    /// Where its two rarest bytes are.
    a: u32,
    b: u32,

    fn init(s: []const u8) String {
        var r: String = .{ .a = 0, .b = @intCast(s.len - 1) };
        for (s, 0..) |c, i| if (common(c) < common(s[r.a])) {
            r.a = @intCast(i);
        };
        if (r.a == r.b) r.b = 0;
        for (s, 0..) |c, i| if (i != r.a and common(c) < common(s[r.b])) {
            r.b = @intCast(i);
        };
        return r;
    }

    fn find(s: String, what: []const u8, text: []const u8, from: usize) ?usize {
        if (text.len < what.len) return null;
        const last = text.len - what.len;
        var i = from;
        const a: V = @splat(what[s.a]);
        const b: V = @splat(what[s.b]);
        const far = @max(s.a, s.b);
        while (i <= last and text.len - i >= far + width) : (i += width) {
            var m = mask(load(text, i + s.a) == a) & mask(load(text, i + s.b) == b);
            while (m != 0) : (m &= m - 1) {
                const at = i + @ctz(m);
                if (at > last) return null;
                if (std.mem.eql(u8, text[at..][0..what.len], what)) return at;
            }
        }
        while (i <= last) : (i += 1)
            if (text[i + s.a] == what[s.a] and std.mem.eql(u8, text[i..][0..what.len], what)) return i;
        return null;
    }
};

// Looking bytes up in a table of sixteen, a vector at once. Zig has no builtin for it.
const llvm = builtin.zig_backend == .stage2_llvm;
const has_neon = llvm and builtin.cpu.arch == .aarch64 and builtin.cpu.has(.aarch64, .neon);
const has_sse = llvm and builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .sse2);

fn canShuffle() bool {
    if (has_neon) return true;
    if (!has_sse) return false;
    if (comptime builtin.cpu.has(.x86, .ssse3)) return true;
    var a: u32 = 1;
    var c: u32 = 0;
    asm volatile ("cpuid"
        : [a] "+{eax}" (a),
          [c] "+{ecx}" (c),
        :
        : .{ .ebx = true, .edx = true });
    return c >> 9 & 1 == 1;
}

inline fn shuffle(table: V, i: V) V {
    if (has_neon) return asm ("tbl %[o].16b, {%[t].16b}, %[i].16b"
        : [o] "=w" (-> V),
        : [t] "w" (table),
          [i] "w" (i),
    );
    if (avx2) return asm ("vpshufb %[i], %[t], %[o]"
        : [o] "=x" (-> V),
        : [t] "x" (table),
          [i] "x" (i),
    );
    if (has_sse) return asm ("pshufb %[i], %[o]"
        : [o] "=x" (-> V),
        : [t] "0" (table),
          [i] "x" (i),
    );
    unreachable;
}

const Teddy = struct {
    /// For each of the first bytes and each half of it, the buckets that have it.
    low: [3]V,
    high: [3]V,
    /// Bytes that are looked at, three at most.
    n: u8,
    vector: bool,
    /// The strings of a bucket: from bucket[i] to bucket[i + 1].
    bucket: [9]u8,
    first: std.StaticBitSet(256),

    fn find(t: *const Teddy, p: *const Prefilter, text: []const u8, from: usize) ?usize {
        var i = from;
        if ((has_neon or has_sse) and t.vector) {
            const nibble: V = @splat(15);
            while (text.len -| i >= width + 2) : (i += width) {
                var hits: V = @splat(0xff);
                for (0..t.n) |k| {
                    const v = load(text, i + k);
                    hits &= shuffle(t.low[k], v & nibble) & shuffle(t.high[k], v >> @splat(4));
                }
                var m = mask(hits != @as(V, @splat(0)));
                if (m == 0) continue;
                const each: [width]u8 = hits;
                while (m != 0) : (m &= m - 1) {
                    const at = @ctz(m);
                    var buckets = each[at];
                    while (buckets != 0) : (buckets &= buckets - 1) {
                        const b = @ctz(buckets);
                        if (lies(p, t.bucket[b], t.bucket[@as(usize, b) + 1], text, i + at)) return i + at;
                    }
                }
            }
        }
        while (i < text.len) : (i += 1)
            if (t.first.isSet(text[i]) and lies(p, 0, p.literals.len, text, i)) return i;
        return null;
    }

    fn lies(p: *const Prefilter, from: usize, to: usize, text: []const u8, at: usize) bool {
        for (from..to) |k| if (std.mem.startsWith(u8, text[at..], p.literal(k))) return true;
        return false;
    }
};

// Which strings a pattern begins with ----------------------------------------------------------

const max_literals = 64;
const max_length = 16;
const max_class = 10;
const max_depth = 24;

const Lit = struct {
    s: []const u8,
    /// All of a match, as far as was looked, and not only its beginning.
    whole: bool,
};

const Finder = struct {
    a: Allocator,
    bytes: bool,

    const List = []Lit;

    /// The strings one of which every match of the node begins with; null when they are too
    /// many or unknown.
    fn of(f: Finder, node: *const Node, depth: usize) error{OutOfMemory}!?List {
        if (depth == max_depth) return null;
        switch (node.kind) {
            .empty, .look => return try f.one("", true),
            .fail => return &.{},
            .any_byte => return null,
            .literal => |l| return try f.one(l[0..@min(l.len, max_length)], l.len <= max_length),
            .class => |c| {
                var n: usize = 0;
                for (c.ranges) |r| {
                    n += r.hi - r.lo + 1;
                    if (n > max_class) return null;
                }
                const out = try f.a.alloc(Lit, n);
                n = 0;
                for (c.ranges) |r| for (r.lo..r.hi + 1) |ch| {
                    if (ch >= 0xd800 and ch <= 0xdfff) return null;
                    var b: [4]u8 = undefined;
                    var len: usize = 1;
                    if (f.bytes) b[0] = @intCast(ch) else len = unicode.encode(@intCast(ch), &b);
                    out[n] = .{ .s = try f.a.dupe(u8, b[0..len]), .whole = true };
                    n += 1;
                };
                return out;
            },
            .group => |g| return f.of(g.sub, depth + 1),
            .concat => |all| {
                var acc = try f.one("", true);
                for (all) |*x| {
                    for (acc) |l| {
                        if (l.whole) break;
                    } else break;
                    const next = try f.of(x, depth + 1);
                    acc = try f.cross(acc, next) orelse {
                        for (acc) |*l| l.whole = false;
                        break;
                    };
                }
                return acc;
            },
            .alternate => |all| {
                var out: std.ArrayList(Lit) = .empty;
                for (all) |*x| {
                    const part = try f.of(x, depth + 1) orelse return null;
                    if (out.items.len + part.len > max_literals) return null;
                    try out.appendSlice(f.a, part);
                }
                return out.items;
            },
            .repeat => |r| {
                if (r.max == 0) return try f.one("", true);
                const part = try f.of(r.sub, depth + 1) orelse return null;
                if (r.max != 1) for (part) |*l| {
                    l.whole = false;
                };
                if (r.min > 0) return part;
                const out = try f.a.alloc(Lit, part.len + 1);
                @memcpy(out[0..part.len], part);
                out[part.len] = .{ .s = "", .whole = true };
                return out;
            },
        }
    }

    fn one(f: Finder, s: []const u8, whole: bool) error{OutOfMemory}!List {
        const out = try f.a.alloc(Lit, 1);
        out[0] = .{ .s = s, .whole = whole };
        return out;
    }

    fn cross(f: Finder, a: List, b_: ?List) error{OutOfMemory}!?List {
        const b = b_ orelse return null;
        var n: usize = 0;
        for (a) |x| n += if (x.whole) b.len else 1;
        if (n > max_literals) return null;
        const out = try f.a.alloc(Lit, n);
        n = 0;
        for (a) |x| {
            if (!x.whole) {
                out[n] = x;
                n += 1;
                continue;
            }
            for (b) |y| {
                const len = @min(y.s.len, max_length - x.s.len);
                out[n] = .{ .s = try std.mem.concat(f.a, u8, &.{ x.s, y.s[0..len] }), .whole = y.whole and len == y.s.len };
                n += 1;
            }
        }
        return out;
    }
};

fn less(_: void, a: Lit, b: Lit) bool {
    return std.mem.order(u8, a.s, b.s) == .lt;
}

/// Leaves strings out that begin with another one: the shorter one finds them as well.
fn shorten(list: []Lit, most: usize) []Lit {
    for (list) |*l| if (l.s.len > most) {
        l.* = .{ .s = l.s[0..most], .whole = false };
    };
    std.mem.sortUnstable(Lit, list, {}, less);
    var n: usize = 0;
    for (list) |l| {
        if (n > 0 and std.mem.startsWith(u8, l.s, list[n - 1].s)) continue;
        list[n] = l;
        n += 1;
    }
    return list[0..n];
}

/// Null when nothing is known that is worth looking for.
pub fn init(gpa: Allocator, patterns: []const Node, bytes: bool) error{OutOfMemory}!?Prefilter {
    // A pattern that is a string is looked for as it is, however long.
    if (patterns.len == 1 and patterns[0].kind == .literal) {
        const s = patterns[0].kind.literal;
        return try make(gpa, &.{.{ .s = s, .whole = true }}, true);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const f: Finder = .{ .a = arena.allocator(), .bytes = bytes };
    var all: std.ArrayList(Lit) = .empty;
    for (patterns) |*n| {
        const part = try f.of(n, 0) orelse return null;
        if (all.items.len + part.len > max_literals) return null;
        try all.appendSlice(f.a, part);
    }
    var list = shorten(all.items, max_length);
    if (list.len > 16) list = shorten(list, 4);
    if (list.len > 16) list = shorten(list, 3);
    if (list.len == 0) return null;
    var least: usize = max_length;
    for (list) |l| least = @min(least, l.s.len);
    if (least == 0) return null;
    if (list.len > 3 and least == 1) return null;
    return try make(gpa, list, false);
}

fn make(gpa: Allocator, list: []const Lit, exact: bool) error{OutOfMemory}!Prefilter {
    var total: usize = 0;
    var least: usize = std.math.maxInt(usize);
    var p: Prefilter = .{ .bytes = &.{}, .literals = &.{}, .kind = undefined, .longest = 0, .exact = exact };
    for (list) |l| {
        total += l.s.len;
        least = @min(least, l.s.len);
        p.longest = @max(p.longest, l.s.len);
    }
    const bytes = try gpa.alloc(u8, total);
    errdefer gpa.free(bytes);
    const literals = try gpa.alloc(Prefilter.Literal, list.len);
    errdefer gpa.free(literals);
    total = 0;
    for (list, literals) |l, *x| {
        x.* = .{ .from = @intCast(total), .len = @intCast(l.s.len) };
        @memcpy(bytes[total..][0..l.s.len], l.s);
        total += l.s.len;
    }
    p.bytes = bytes;
    p.literals = literals;
    if (list.len == 1 and total > 1) {
        p.kind = .{ .string = .init(bytes) };
    } else if (list.len <= 3 and least == 1) {
        // Of a longer string the first byte has to do.
        p.kind = .{ .few = .{ list[0].s[0], list[@min(1, list.len - 1)].s[0], list[list.len - 1].s[0] } };
    } else {
        const t = try gpa.create(Teddy);
        t.* = .{
            .low = @splat(@splat(0)),
            .high = @splat(@splat(0)),
            .n = @intCast(@min(least, 3)),
            .vector = canShuffle(),
            .bucket = undefined,
            .first = .empty,
        };
        var low: [3][16]u8 = @splat(@splat(0));
        var high: [3][16]u8 = @splat(@splat(0));
        for (&t.bucket, 0..) |*b, i| b.* = @intCast(i * list.len / 8);
        for (0..8) |b| for (list[t.bucket[b]..t.bucket[b + 1]]) |l| {
            t.first.set(l.s[0]);
            for (0..t.n) |k| {
                low[k][l.s[k] & 15] |= @as(u8, 1) << @intCast(b);
                high[k][l.s[k] >> 4] |= @as(u8, 1) << @intCast(b);
            }
        };
        for (0..3) |k| {
            // Each half of a wide vector is looked up by itself.
            var wide: [2][width]u8 = undefined;
            for (&wide[0], &wide[1], 0..) |*l, *h, i| {
                l.* = low[k][i & 15];
                h.* = high[k][i & 15];
            }
            t.low[k] = wide[0];
            t.high[k] = wide[1];
        }
        p.kind = .{ .teddy = t };
    }
    return p;
}
