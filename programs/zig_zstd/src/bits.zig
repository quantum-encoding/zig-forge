//! Reading and writing of bits. Little-endian; entropy-coded streams are written
//! forwards and read backwards, from a final 1 that marks their end.

const std = @import("std");

pub inline fn read64(b: []const u8, at: usize) u64 {
    return std.mem.readInt(u64, b[at..][0..8], .little);
}
pub inline fn read32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .little);
}

/// Reads a stream from its end. After `refill` there are at least 57 bits to read,
/// or all that are left. Reading more than there is gives meaningless bits, never a
/// fault: `overrun` tells.
pub const Backward = struct {
    b: []const u8,
    /// The eight bytes at `at`, or all of a shorter stream.
    word: u64,
    at: usize,
    /// Bits of `word` that are gone, from the top.
    used: u32,

    pub fn init(b: []const u8) error{Corrupt}!Backward {
        if (b.len == 0 or b[b.len - 1] == 0) return error.Corrupt;
        return position(b, b.len * 8 - 1 - @clz(b[b.len - 1]));
    }

    /// With `left` bits still to read.
    pub fn position(b: []const u8, left: usize) Backward {
        if (b.len < 8) {
            var w: [8]u8 = @splat(0);
            @memcpy(w[0..b.len], b);
            return .{ .b = b, .word = read64(&w, 0), .at = 0, .used = @intCast(64 - left) };
        }
        const at = (left + 7) / 8 -| 8;
        return .{ .b = b, .word = read64(b, at), .at = at, .used = @intCast((at + 8) * 8 - left) };
    }

    pub inline fn refill(r: *Backward) void {
        const n = @min(r.used >> 3, r.at);
        if (n == 0) return;
        r.at -= n;
        r.used -= @intCast(n * 8);
        r.word = read64(r.b, r.at);
    }

    /// The next `n` bits, fewer than 64, without taking them.
    pub inline fn peek(r: *const Backward, n: u6) u64 {
        return (r.word << @truncate(r.used)) >> 1 >> (63 - n);
    }

    pub inline fn read(r: *Backward, n: u6) u64 {
        const v = r.peek(n);
        r.used += n;
        return v;
    }

    pub inline fn overrun(r: *const Backward) bool {
        return r.used > 64;
    }

    /// Exactly everything was read.
    pub inline fn done(r: *const Backward) bool {
        return r.at == 0 and r.used == 64;
    }
};

/// Reads from the beginning, for the descriptions of tables.
pub const Forward = struct {
    b: []const u8,
    at: usize = 0,

    pub fn read(r: *Forward, n: u5) error{Corrupt}!u32 {
        var v: u32 = 0;
        for (0..n) |i| {
            if (r.at >= r.b.len * 8) return error.Corrupt;
            v |= @as(u32, r.b[r.at >> 3] >> @intCast(r.at & 7) & 1) << @intCast(i);
            r.at += 1;
        }
        return v;
    }
};

/// Writes bits to `b`. A stream that does not fit sets `full` and is worthless.
pub const Writer = struct {
    b: []u8,
    at: usize = 0,
    word: u64 = 0,
    n: u32 = 0,
    full: bool = false,

    /// Up to 57 bits between two calls of `flush`, `v` having no others.
    pub inline fn add(w: *Writer, v: u64, n: u32) void {
        w.word |= v << @intCast(w.n);
        w.n += n;
    }

    pub inline fn flush(w: *Writer) void {
        if (w.b.len - w.at < 8) return w.flushSlow();
        std.mem.writeInt(u64, w.b[w.at..][0..8], w.word, .little);
        const k = w.n >> 3;
        w.at += k;
        w.word = if (k == 8) 0 else w.word >> @intCast(k * 8);
        w.n &= 7;
    }

    fn flushSlow(w: *Writer) void {
        while (w.n >= 8) {
            if (w.at == w.b.len) {
                w.full = true;
                w.n &= 7;
                w.word = 0;
                return;
            }
            w.b[w.at] = @truncate(w.word);
            w.at += 1;
            w.word >>= 8;
            w.n -= 8;
        }
    }

    /// Fill the last byte with zeros. Null if it did not fit.
    pub fn finish(w: *Writer) ?usize {
        w.flush();
        if (w.n > 0) {
            w.n = 8;
            w.flushSlow();
        }
        return if (w.full) null else w.at;
    }

    /// Finish a stream that is read backwards.
    pub fn finishMarked(w: *Writer) ?usize {
        w.flush();
        w.add(1, 1);
        return w.finish();
    }
};

test "what is written forwards is read backwards" {
    var b: [600]u8 = undefined;
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (1..200) |count| {
        var v: [200]u64 = undefined;
        var n: [200]u6 = undefined;
        var w: Writer = .{ .b = &b };
        for (v[0..count], n[0..count]) |*x, *k| {
            k.* = r.uintLessThan(u6, 20);
            x.* = r.int(u64) & ((@as(u64, 1) << k.*) - 1);
            w.add(x.*, k.*);
            w.flush();
        }
        var back: Backward = try .init(b[0..w.finishMarked().?]);
        var i = count;
        while (i > 0) {
            i -= 1;
            back.refill();
            try std.testing.expectEqual(v[i], back.read(n[i]));
        }
        try std.testing.expect(back.done());
    }
}
