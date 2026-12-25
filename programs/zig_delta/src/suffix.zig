//! The suffix array of a text, built by induced sorting (G. Nong, S. Zhang, W. H. Chan,
//! "Two Efficient Algorithms for Linear Time Suffix Array Construction", 2011), and the
//! search for the longest match in it. Time to build is linear whatever the text is.

const std = @import("std");
const Allocator = std.mem.Allocator;

const none = std.math.maxInt(u32);
/// Positions are 32 bits.
pub const text_max = none - 1;

/// `sa` gets the start of every suffix of `text`, in the order of the suffixes.
pub fn build(gpa: Allocator, text: []const u8, sa: []u32) Allocator.Error!void {
    std.debug.assert(text.len == sa.len and text.len <= text_max);
    return sort(u8, gpa, text, sa, 256);
}

fn sort(comptime T: type, gpa: Allocator, s: []const T, sa: []u32, symbols: usize) Allocator.Error!void {
    const n = s.len;
    if (n < 2) {
        if (n == 1) sa[0] = 0;
        return;
    }
    // A suffix is "small" when it is less than the one after it, and a "left" one is small
    // behind one that is not. What follows the text is less than anything in it.
    var small = try std.DynamicBitSetUnmanaged.initEmpty(gpa, n);
    defer small.deinit(gpa);
    const ends = try gpa.alloc(u32, symbols);
    defer gpa.free(ends);
    const at = try gpa.alloc(u32, symbols);
    defer gpa.free(at);

    @memset(ends, 0);
    ends[s[n - 1]] += 1;
    var i = n - 1;
    while (i > 0) {
        i -= 1;
        ends[s[i]] += 1;
        if (s[i] < s[i + 1] or (s[i] == s[i + 1] and small.isSet(i + 1))) small.set(i);
    }
    var sum: u32 = 0;
    for (ends) |*e| {
        sum += e.*;
        e.* = sum;
    }

    // Sort the stretches from one left suffix to the next.
    @memset(sa, none);
    @memcpy(at, ends);
    for (1..n) |p| if (isLeft(&small, p)) {
        at[s[p]] -= 1;
        sa[at[s[p]]] = @intCast(p);
    };
    induce(T, s, sa, ends, at);
    var m: usize = 0;
    for (0..n) |j| {
        const p = sa[j];
        if (p != 0 and isLeft(&small, p)) {
            sa[m] = p;
            m += 1;
        }
    }

    // Number them; equal ones get the same number. Two left suffixes are never neighbours,
    // so half of a position is a place of its own.
    @memset(sa[m..], none);
    var names: u32 = 0;
    for (0..m) |j| {
        if (j > 0 and !sameStretch(T, s, &small, sa[j - 1], sa[j])) names += 1;
        sa[m + sa[j] / 2] = names;
    }
    if (m > 0) names += 1;
    var to = n;
    var from = n;
    while (from > m) {
        from -= 1;
        if (sa[from] == none) continue;
        to -= 1;
        sa[to] = sa[from];
    }
    const reduced = sa[n - m ..];
    const order = sa[0..m];
    if (names < m) {
        try sort(u32, gpa, reduced, order, names);
    } else for (reduced, 0..) |x, j| {
        order[x] = @intCast(j);
    }

    // From the order of the left suffixes follows that of all.
    var k: usize = 0;
    for (1..n) |p| if (isLeft(&small, p)) {
        reduced[k] = @intCast(p);
        k += 1;
    };
    for (order) |*x| x.* = reduced[x.*];
    @memset(sa[m..], none);
    @memcpy(at, ends);
    var j = m;
    while (j > 0) {
        j -= 1;
        const p = sa[j];
        sa[j] = none;
        at[s[p]] -= 1;
        sa[at[s[p]]] = p;
    }
    induce(T, s, sa, ends, at);
}

fn isLeft(small: *const std.DynamicBitSetUnmanaged, p: usize) bool {
    return small.isSet(p) and !small.isSet(p - 1);
}

/// Whether the stretches at `p` and `q` are the same up to and with the next left suffix.
fn sameStretch(comptime T: type, s: []const T, small: *const std.DynamicBitSetUnmanaged, p: usize, q: usize) bool {
    var i: usize = 0;
    while (true) : (i += 1) {
        if (p + i >= s.len or q + i >= s.len or s[p + i] != s[q + i]) return false;
        if (i == 0) continue;
        const a = isLeft(small, p + i);
        if (a != isLeft(small, q + i)) return false;
        if (a) return true;
    }
}

/// With the left suffixes at the ends of their buckets, put the others where they belong:
/// first those that are not small, from the front, then the small ones from the back.
fn induce(comptime T: type, s: []const T, sa: []u32, ends: []const u32, at: []u32) void {
    const n = s.len;
    at[0] = 0;
    @memcpy(at[1..], ends[0 .. ends.len - 1]);
    const last = s[n - 1];
    sa[at[last]] = @intCast(n - 1);
    at[last] += 1;
    for (0..n) |j| {
        const p = sa[j];
        if (p == none or p == 0) continue;
        const c = s[p - 1];
        if (c < s[p]) continue;
        sa[at[c]] = p - 1;
        at[c] += 1;
    }
    @memcpy(at, ends);
    var j = n;
    while (j > 0) {
        j -= 1;
        const p = sa[j];
        if (p == none or p == 0) continue;
        const c = s[p - 1];
        // Among equal symbols the small suffixes are the ones placed in this pass.
        if (c > s[p] or (c == s[p] and j < at[c])) continue;
        at[c] -= 1;
        sa[at[c]] = p - 1;
    }
}

/// The number of bytes that `a` and `b` have in common at the start.
pub fn common(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i + 8 <= n) : (i += 8) {
        const x = std.mem.readInt(u64, a[i..][0..8], .little) ^ std.mem.readInt(u64, b[i..][0..8], .little);
        if (x != 0) return i + @ctz(x) / 8;
    }
    while (i < n and a[i] == b[i]) i += 1;
    return i;
}

pub const Match = struct { at: usize, len: usize };

pub const Index = struct {
    text: []const u8,
    sa: []u32,
    /// Where the suffixes start that begin with a pair of bytes, or are greater.
    pairs: []u32,

    pub fn init(gpa: Allocator, text: []const u8) (Allocator.Error || error{TooLarge})!Index {
        if (text.len > text_max) return error.TooLarge;
        const sa = try gpa.alloc(u32, text.len);
        errdefer gpa.free(sa);
        try build(gpa, text, sa);
        const pairs = try gpa.alloc(u32, 65537);
        @memset(pairs, 0);
        // The last suffix is one byte long and stands before every pair with it.
        if (text.len > 0) {
            pairs[@as(usize, text[text.len - 1]) << 8] += 1;
            for (text[0 .. text.len - 1], text[1..]) |a, b| pairs[(@as(usize, a) << 8 | b) + 1] += 1;
        }
        var sum: u32 = 0;
        for (pairs) |*p| {
            sum += p.*;
            p.* = sum;
        }
        return .{ .text = text, .sa = sa, .pairs = pairs };
    }

    pub fn deinit(x: *Index, gpa: Allocator) void {
        gpa.free(x.sa);
        gpa.free(x.pairs);
        x.* = undefined;
    }

    /// The longest match of the start of `s`, of at least two bytes.
    pub fn longest(x: *const Index, s: []const u8) Match {
        if (s.len < 2) return .{ .at = 0, .len = 0 };
        const pair = @as(usize, s[0]) << 8 | s[1];
        var lo: usize = x.pairs[pair];
        var hi: usize = x.pairs[pair + 1];
        // The one suffix of a single byte may stand behind the pairs with 255.
        if (s[1] == 255 and x.text.len > 0 and @as(usize, x.text[x.text.len - 1]) == @as(usize, s[0]) + 1) hi -= 1;
        var best: Match = .{ .at = 0, .len = 0 };
        // What `s` shares with the suffixes just outside of lo..hi: those inside share
        // at least as much as the lesser of the two.
        var low: usize = 2;
        var high: usize = 2;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const p = x.sa[mid];
            const known = @min(low, high);
            const len = known + common(x.text[p + known ..], s[known..]);
            if (len > best.len) best = .{ .at = p, .len = len };
            if (len == s.len) break;
            if (p + len == x.text.len or x.text[p + len] < s[len]) {
                lo = mid + 1;
                low = len;
            } else {
                hi = mid;
                high = len;
            }
        }
        return best;
    }
};

const testing = std.testing;

fn expectSorted(text: []const u8) !void {
    var x: Index = try .init(testing.allocator, text);
    defer x.deinit(testing.allocator);
    const seen = try testing.allocator.alloc(bool, text.len);
    defer testing.allocator.free(seen);
    @memset(seen, false);
    for (x.sa, 0..) |p, i| {
        try testing.expect(!seen[p]);
        seen[p] = true;
        if (i > 0) try testing.expect(std.mem.lessThan(u8, text[x.sa[i - 1]..], text[p..]));
    }
}

test "suffixes are in order" {
    // The example of the paper by Nong, Zhang and Chan, and the usual hard ones.
    for ([_][]const u8{ "", "a", "ab", "ba", "aa", "mmiissiissiippii", "mississippi", "banana", "abracadabra", "\xff\xff\x00\xff", "\x00\x00\x00\x00" }) |t| try expectSorted(t);
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    var buf: [300]u8 = undefined;
    for (0..2000) |_| {
        const n = r.uintAtMost(usize, buf.len);
        const top = ([_]u8{ 0, 1, 2, 5, 255 })[r.uintLessThan(usize, 5)];
        for (buf[0..n]) |*c| c.* = 255 - r.uintAtMost(u8, top);
        // Repeats, which make the sort go deeper.
        if (n > 8 and r.boolean()) {
            const period = r.intRangeAtMost(usize, 1, 7);
            for (period..n) |i| buf[i] = buf[i - period];
        }
        try expectSorted(buf[0..n]);
    }
}

test "the longest match is the longest" {
    var prng: std.Random.DefaultPrng = .init(2);
    const r = prng.random();
    var text: [200]u8 = undefined;
    var s: [40]u8 = undefined;
    for (0..500) |_| {
        const t = text[0..r.uintAtMost(usize, text.len)];
        for (t) |*c| c.* = r.uintAtMost(u8, 2);
        var x: Index = try .init(testing.allocator, t);
        defer x.deinit(testing.allocator);
        for (0..20) |_| {
            const q = s[0..r.uintAtMost(usize, s.len)];
            for (q) |*c| c.* = r.uintAtMost(u8, 2);
            var want: usize = 0;
            for (0..t.len) |i| want = @max(want, common(t[i..], q));
            const got = x.longest(q);
            try testing.expectEqual(if (want < 2) 0 else want, got.len);
            try testing.expectEqualStrings(q[0..got.len], t[got.at..][0..got.len]);
        }
    }
}
