//! A bit set over block or inode numbers that allocates 4 KiB pages as bits are set, so a
//! 16 TiB filesystem that uses little of it costs little memory.

const std = @import("std");

pub const Bitmap = struct {
    gpa: std.mem.Allocator,
    pages: []?*Page,
    len: u64,

    const bits_per_page = 32768;
    const Page = [bits_per_page / 64]u64;

    pub fn init(gpa: std.mem.Allocator, len: u64) error{OutOfMemory}!Bitmap {
        const n = std.math.cast(usize, len / bits_per_page + 1) orelse return error.OutOfMemory;
        const pages = try gpa.alloc(?*Page, n);
        @memset(pages, null);
        return .{ .gpa = gpa, .pages = pages, .len = len };
    }

    pub fn deinit(b: *Bitmap) void {
        for (b.pages) |p| if (p) |q| b.gpa.destroy(q);
        b.gpa.free(b.pages);
        b.* = undefined;
    }

    pub fn get(b: *const Bitmap, i: u64) bool {
        if (i >= b.len) return false;
        const p = b.pages[@intCast(i / bits_per_page)] orelse return false;
        const r: usize = @intCast(i % bits_per_page);
        return p[r / 64] >> @intCast(r % 64) & 1 != 0;
    }

    /// Set bit `i`; returns whether it was already set. Out-of-range bits are ignored.
    pub fn set(b: *Bitmap, i: u64) error{OutOfMemory}!bool {
        if (i >= b.len) return false;
        const slot = &b.pages[@intCast(i / bits_per_page)];
        const p = slot.* orelse blk: {
            const q = try b.gpa.create(Page);
            @memset(q, 0);
            slot.* = q;
            break :blk q;
        };
        const r: usize = @intCast(i % bits_per_page);
        const mask = @as(u64, 1) << @intCast(r % 64);
        const was = p[r / 64] & mask != 0;
        p[r / 64] |= mask;
        return was;
    }

    /// Set every bit that is set in `other`, which must be as long.
    pub fn merge(b: *Bitmap, other: *const Bitmap) error{OutOfMemory}!void {
        for (b.pages, other.pages) |*to, from| {
            const q = from orelse continue;
            if (to.*) |p| {
                for (p, q) |*x, y| x.* |= y;
            } else {
                to.* = try b.gpa.create(Page);
                to.*.?.* = q.*;
            }
        }
    }

    pub fn clear(b: *Bitmap, i: u64) void {
        if (i >= b.len) return;
        const p = b.pages[@intCast(i / bits_per_page)] orelse return;
        const r: usize = @intCast(i % bits_per_page);
        p[r / 64] &= ~(@as(u64, 1) << @intCast(r % 64));
    }

    /// The first clear bit in [from, to), skipping whole words.
    pub fn firstClear(b: *const Bitmap, from: u64, to: u64) ?u64 {
        var i = from;
        const end = @min(to, b.len);
        while (i < end) {
            const p = b.pages[@intCast(i / bits_per_page)] orelse return i;
            const r: usize = @intCast(i % bits_per_page);
            const word = ~p[r / 64] >> @intCast(r % 64);
            if (word != 0) {
                const found = i + @ctz(word);
                return if (found < end) found else null;
            }
            i += 64 - r % 64;
        }
        return null;
    }

    /// The first set bit in [from, to).
    pub fn firstSet(b: *const Bitmap, from: u64, to: u64) ?u64 {
        var i = from;
        const end = @min(to, b.len);
        while (i < end) {
            const r: usize = @intCast(i % bits_per_page);
            const p = b.pages[@intCast(i / bits_per_page)] orelse {
                i += bits_per_page - r;
                continue;
            };
            const word = p[r / 64] >> @intCast(r % 64);
            if (word != 0) {
                const found = i + @ctz(word);
                return if (found < end) found else null;
            }
            i += 64 - r % 64;
        }
        return null;
    }

    pub fn count(b: *const Bitmap, from: u64, to: u64) u64 {
        var n: u64 = 0;
        var i = from;
        const end = @min(to, b.len);
        while (i < end) {
            const r: usize = @intCast(i % bits_per_page);
            const p = b.pages[@intCast(i / bits_per_page)] orelse {
                i += bits_per_page - r;
                continue;
            };
            var word = p[r / 64] >> @intCast(r % 64);
            const span = @min(64 - r % 64, end - i);
            if (span < 64) word &= (@as(u64, 1) << @intCast(span)) - 1;
            n += @popCount(word);
            i += span;
        }
        return n;
    }

    /// Copy bits [from, from+n) into `out`, least significant bit first; bits past `n` are 0.
    pub fn exportBits(b: *const Bitmap, from: u64, n: u64, out: []u8) void {
        @memset(out, 0);
        var i: u64 = 0;
        while (b.firstSet(from + i, from + n)) |s| {
            i = s - from;
            out[@intCast(i / 8)] |= @as(u8, 1) << @intCast(i % 8);
            i += 1;
        }
    }
};

test "bitmap against a plain bool array" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var b: Bitmap = try .init(gpa, 100_000);
    defer b.deinit();
    const model = try gpa.alloc(bool, 100_000);
    defer gpa.free(model);
    @memset(model, false);
    for (0..20_000) |_| {
        const base = if (r.boolean()) r.uintLessThan(u64, 99_000) else 40_000;
        const i = base + r.uintLessThan(u64, 1000);
        if (r.uintLessThan(u8, 4) == 0) {
            b.clear(i);
            model[@intCast(i)] = false;
        } else {
            try std.testing.expectEqual(model[@intCast(i)], try b.set(i));
            model[@intCast(i)] = true;
        }
    }
    for (0..2000) |_| {
        const from = r.uintLessThan(u64, 100_000);
        const to = from + r.uintLessThan(u64, 100_000 - from + 1);
        var n: u64 = 0;
        var clear: ?u64 = null;
        var set: ?u64 = null;
        for (model[@intCast(from)..@intCast(to)], from..) |v, i| {
            if (v) n += 1;
            if (v and set == null) set = i;
            if (!v and clear == null) clear = i;
        }
        try std.testing.expectEqual(n, b.count(from, to));
        try std.testing.expectEqual(set, b.firstSet(from, to));
        try std.testing.expectEqual(clear, b.firstClear(from, to));
    }
    try std.testing.expect(!b.get(100_000) and !try b.set(100_000));
}
