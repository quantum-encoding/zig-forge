//! Matches of 64 bytes and more anywhere in a large window, for little memory: only
//! about one position of 128 is remembered, chosen by what stands before it.

const std = @import("std");
const match = @import("match.zig");

const entry_max = 8;
const rate = 7;

/// Any 256 numbers without a pattern do.
const gear = blk: {
    @setEvalBranchQuota(10000);
    var t: [256]u64 = undefined;
    var prng: std.Random.SplitMix64 = .init(0x9E3779B97F4A7C15);
    for (&t) |*x| x.* = prng.next();
    break :blk t;
};

pub const Long = struct { at: usize, len: usize, offset: usize };

pub const Finder = struct {
    const Entry = struct { at: u32, check: u32 };

    gpa: std.mem.Allocator,
    entries: []Entry,
    heads: []u8,
    size: usize,
    /// Of a match.
    min: usize,

    pub fn init(gpa: std.mem.Allocator, window: u5, min: usize) error{OutOfMemory}!Finder {
        const log = @max(window, 6 + rate) - rate;
        const entries = try gpa.alloc(Entry, @as(usize, 1) << @intCast(@max(log, 3)));
        errdefer gpa.free(entries);
        @memset(entries, .{ .at = 0, .check = 0 });
        const heads = try gpa.alloc(u8, entries.len / entry_max);
        @memset(heads, 0);
        return .{ .gpa = gpa, .entries = entries, .heads = heads, .size = @as(usize, 1) << window, .min = min };
    }

    pub fn deinit(f: *Finder) void {
        f.gpa.free(f.entries);
        f.gpa.free(f.heads);
        f.* = undefined;
    }

    pub fn slide(f: *Finder, n: u32) void {
        for (f.entries) |*x| x.at -|= n;
    }

    /// Matches in `b[start..end]` that do not overlap, in order. They refer to nothing
    /// before `low`. With `out` empty the positions are only remembered.
    pub fn find(f: *Finder, b: []const u8, start: usize, end: usize, low: usize, out: []Long) []Long {
        const mask = @as(u64, (1 << rate) - 1) << @intCast(@min(f.min, 64) - rate);
        var n: usize = 0;
        var done = start;
        var i = start -| f.min;
        var from = i;
        var h: u64 = 0;
        while (i < end) {
            h = (h << 1) +% gear[b[i]];
            i += 1;
            if (h & mask != mask or i - from < f.min or i <= start) continue;
            const at = i - f.min;
            if (at == 0) continue;
            const x = std.hash.XxHash64.hash(0, b[at..i]);
            const row: usize = @intCast(x & (f.heads.len - 1));
            const check: u32 = @truncate(x >> 32);
            const entries = f.entries[row * entry_max ..][0..entry_max];
            var best: Long = .{ .at = 0, .len = 0, .offset = 0 };
            if (out.len > n and i > done) for (entries) |e| {
                if (e.check != check or e.at == 0 or e.at < low or e.at < i -| f.size) continue;
                // Only what is not taken yet, and goes on to both sides.
                var p = @max(at, done);
                const offset = at - e.at;
                if (p >= end or p < offset + low) continue;
                var len = match.common(b, p, p - offset, end);
                while (p > done and p - offset > low and b[p - 1] == b[p - 1 - offset]) {
                    p -= 1;
                    len += 1;
                }
                if (len >= f.min and len > best.len) best = .{ .at = p, .len = len, .offset = offset };
            };
            entries[f.heads[row]] = .{ .at = @intCast(at), .check = check };
            f.heads[row] = (f.heads[row] + 1) % entry_max;
            if (best.len == 0) continue;
            out[n] = best;
            n += 1;
            done = best.at + best.len;
            if (done > i + f.min) {
                // Go on where the match ends, with the bytes before it.
                i = done - f.min;
                from = i;
                h = 0;
            }
        }
        return out[0..n];
    }
};
