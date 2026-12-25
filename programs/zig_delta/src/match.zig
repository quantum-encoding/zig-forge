//! What of a new file can be taken from an old one. The idea is C. Percival's ("Naive
//! Differences of Executable Code", 2003): follow exact matches, and stretch them over
//! places where only some bytes differ, as the addresses in a program do that was
//! compiled again. The difference of such a stretch is mostly zeros.

const std = @import("std");
const suffix = @import("suffix.zig");

/// Take `copy` bytes of the old file at `old`, with differences, and then `extra` bytes
/// that are new.
pub const Piece = struct { old: usize, new: usize, copy: usize, extra: usize };

/// A match has to be better by this many bytes than going on where the last one was.
const gain = 16;
/// As long as this many bytes in a row are the same, no other match is looked for.
const settled = 32;

pub const Finder = struct {
    index: *const suffix.Index,
    new: []const u8,
    /// The stretch that is being followed starts here in both files.
    old_start: usize = 0,
    new_start: usize = 0,
    at: usize = 0,
    ended: bool = false,

    /// The pieces are in the order of the new file and leave nothing out.
    pub fn next(f: *Finder) ?Piece {
        if (f.ended) return null;
        const old = f.index.text;
        const new = f.new;
        while (f.at < new.len) {
            const p = f.at;
            const q = p - f.new_start + f.old_start;
            if (q < old.len) {
                const same = suffix.common(old[q..], new[p..]);
                if (same >= settled) {
                    f.at += same;
                    continue;
                }
            }
            const m = f.index.longest(new[p..]);
            if (m.len <= gain) {
                f.at += 1;
                continue;
            }
            const here = if (q < old.len) equal(old[q..], new[p..][0..m.len]) else 0;
            if (m.len <= here + gain) {
                // Nearly as good for all of its length. Half of it is safe to pass over,
                // which keeps the work in proportion for input made of repeats.
                f.at += @max(1, if (m.len < 64) 1 else m.len / 2);
                continue;
            }
            const piece = f.cut(p, m.at);
            f.at = p + m.len;
            // At the very start there is nothing before the first match.
            if (piece.copy + piece.extra > 0) return piece;
        }
        f.ended = true;
        const piece = f.cut(new.len, null);
        return if (piece.copy + piece.extra > 0) piece else null;
    }

    /// End the stretch before `p`, and begin one that has `new[p]` at `old[match]`.
    fn cut(f: *Finder, p: usize, match: ?usize) Piece {
        const old = f.index.text;
        const new = f.new;
        const gap = p - f.new_start;

        // As far as more bytes are the same than not.
        var forward: usize = 0;
        {
            var score: isize = 0;
            var best: isize = 0;
            for (0..@min(gap, old.len -| f.old_start)) |i| {
                score += if (old[f.old_start + i] == new[f.new_start + i]) 1 else -1;
                if (score > best) {
                    best = score;
                    forward = i + 1;
                }
            }
        }
        var back: usize = 0;
        if (match) |q| {
            var score: isize = 0;
            var best: isize = 0;
            for (1..@min(gap, q) + 1) |i| {
                score += if (old[q - i] == new[p - i]) 1 else -1;
                if (score > best) {
                    best = score;
                    back = i;
                }
            }
            if (forward + back > gap) {
                // Both want these bytes. Divide them where most are the same.
                const both = forward + back - gap;
                const first = forward - both;
                var split: usize = 0;
                score = 0;
                best = 0;
                for (0..both) |i| {
                    if (old[f.old_start + first + i] == new[f.new_start + first + i]) score += 1;
                    if (old[q - back + i] == new[p - back + i]) score -= 1;
                    if (score > best) {
                        best = score;
                        split = i + 1;
                    }
                }
                forward = first + split;
                back -= split;
            }
        }
        const piece: Piece = .{ .old = f.old_start, .new = f.new_start, .copy = forward, .extra = gap - forward - back };
        f.new_start = p - back;
        f.old_start = if (match) |q| q - back else 0;
        return piece;
    }
};

/// How many bytes are the same at the same place.
fn equal(a: []const u8, b: []const u8) usize {
    const n = @min(a.len, b.len);
    const V = @Vector(32, u8);
    var sum: usize = 0;
    var i: usize = 0;
    while (i + 32 <= n) : (i += 32) {
        const x: V = a[i..][0..32].*;
        const y: V = b[i..][0..32].*;
        sum += @popCount(@as(u32, @bitCast(x == y)));
    }
    while (i < n) : (i += 1) sum += @intFromBool(a[i] == b[i]);
    return sum;
}

const testing = std.testing;

test "the pieces make up the new file" {
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    var old_buf: [600]u8 = undefined;
    var new_buf: [900]u8 = undefined;
    for (0..3000) |_| {
        const old = old_buf[0..r.uintAtMost(usize, old_buf.len)];
        const top: u8 = if (r.boolean()) 1 else 255;
        for (old) |*c| c.* = r.uintAtMost(u8, top);
        var n: usize = 0;
        while (n < 800 and r.uintLessThan(u8, 8) != 0) {
            const k = r.uintAtMost(usize, 100);
            if (old.len > k and r.boolean()) {
                @memcpy(new_buf[n..][0..k], old[r.uintAtMost(usize, old.len - k)..][0..k]);
                if (k > 0 and r.boolean()) new_buf[n + r.uintLessThan(usize, k)] +%= 1;
            } else for (new_buf[n..][0..k]) |*c| {
                c.* = r.uintAtMost(u8, top);
            }
            n += k;
        }
        const new = new_buf[0..n];
        var x: suffix.Index = try .init(testing.allocator, old);
        defer x.deinit(testing.allocator);
        var f: Finder = .{ .index = &x, .new = new };
        var at: usize = 0;
        while (f.next()) |p| {
            try testing.expectEqual(at, p.new);
            try testing.expect(p.copy == 0 or p.old + p.copy <= old.len);
            at += p.copy + p.extra;
        }
        try testing.expectEqual(new.len, at);
    }
}
