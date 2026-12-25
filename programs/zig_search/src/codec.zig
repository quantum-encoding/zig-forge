//! Posting blocks: up to 128 documents that hold one term, bit-packed, behind a header that
//! bounds what any of them can score.
//!
//!   count - 1            u8
//!   widths               3 x u8   bits per document gap, frequency, length
//!   first, span          varint   first document; last document - first
//!   least length         varint
//!   impacts              u8 n, then n x (frequency, length) varints
//!   gaps - 1             (count - 1) values
//!   frequencies - 1      count values
//!   lengths - least      count values
//!
//! Every value of the block is dominated by one impact: a frequency at least as high in a field
//! at most as long. BM25 rises with the frequency and falls with the length, whatever k1, b and
//! the average length are, so the best impact's score is a bound that stays true as the index
//! grows. The three value arrays each start on a byte.
const std = @import("std");

pub const max_block = 128;
pub const max_impacts = 4;
/// Most bytes `encode` writes.
pub const max_bytes = 4 + 3 * 5 + 1 + max_impacts * 10 + 3 * (max_block * 4);

pub const Error = error{Corrupt};

pub const Posting = struct { doc: u32, tf: u32, len: u32 };
pub const Impact = struct { tf: u32, len: u32 };

// ---- varints ----------------------------------------------------------------------------

pub fn putVarint(out: []u8, value: u64) usize {
    var v = value;
    var i: usize = 0;
    while (v >= 0x80) : (i += 1) {
        out[i] = @as(u8, @truncate(v)) | 0x80;
        v >>= 7;
    }
    out[i] = @intCast(v);
    return i + 1;
}

pub fn appendVarint(gpa: std.mem.Allocator, list: *std.ArrayList(u8), value: u64) !void {
    var b: [10]u8 = undefined;
    try list.appendSlice(gpa, b[0..putVarint(&b, value)]);
}

/// Reads bytes that may be anything.
pub const Reader = struct {
    bytes: []const u8,
    at: usize = 0,

    pub fn byte(r: *Reader) Error!u8 {
        if (r.at >= r.bytes.len) return error.Corrupt;
        defer r.at += 1;
        return r.bytes[r.at];
    }

    pub fn varint(r: *Reader, comptime T: type) Error!T {
        var v: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            const b = try r.byte();
            if (shift == 63 and b > 1) return error.Corrupt;
            v |= @as(u64, b & 0x7F) << shift;
            if (b < 0x80) break;
            if (shift == 63) return error.Corrupt;
            shift += 7;
        }
        return std.math.cast(T, v) orelse error.Corrupt;
    }

    pub fn slice(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.bytes.len - r.at) return error.Corrupt;
        defer r.at += n;
        return r.bytes[r.at..][0..n];
    }

    pub fn rest(r: *Reader) []const u8 {
        defer r.at = r.bytes.len;
        return r.bytes[r.at..];
    }

    pub fn done(r: *const Reader) bool {
        return r.at == r.bytes.len;
    }
};

// ---- bit packing ------------------------------------------------------------------------

fn width(max: u32) u6 {
    return @intCast(32 - @clz(max));
}

fn packedLen(n: usize, bits: u6) usize {
    return (n * bits + 7) / 8;
}

fn pack(values: []const u32, bits: u6, out: []u8) usize {
    var acc: u64 = 0;
    var have: u6 = 0;
    var at: usize = 0;
    for (values) |v| {
        acc |= @as(u64, v) << have;
        have += bits;
        while (have >= 8) : (have -= 8) {
            out[at] = @truncate(acc);
            at += 1;
            acc >>= 8;
        }
    }
    if (have > 0) {
        out[at] = @truncate(acc);
        at += 1;
    }
    return at;
}

/// `bytes` is exactly `packedLen(out.len, bits)` long.
fn unpack(bytes: []const u8, bits: u6, out: []u32) void {
    if (bits == 0) return @memset(out, 0);
    const mask = (@as(u64, 1) << bits) - 1;
    var acc: u64 = 0;
    var have: u6 = 0;
    var at: usize = 0;
    for (out) |*o| {
        if (have < bits) {
            if (bytes.len - at >= 4) {
                acc |= @as(u64, std.mem.readInt(u32, bytes[at..][0..4], .little)) << have;
                at += 4;
                have += 32;
            } else while (have < bits) : (have += 8) {
                acc |= @as(u64, bytes[at]) << have;
                at += 1;
            }
        }
        o.* = @intCast(acc & mask);
        acc >>= bits;
        have -= bits;
    }
}

// ---- blocks -----------------------------------------------------------------------------

/// `postings` in ascending order of document, 1 to `max_block` of them.
pub fn encode(postings: []const Posting, out: *[max_bytes]u8) []const u8 {
    std.debug.assert(postings.len >= 1 and postings.len <= max_block);
    var gaps: [max_block]u32 = undefined;
    var tfs: [max_block]u32 = undefined;
    var lens: [max_block]u32 = undefined;
    var least: u32 = std.math.maxInt(u32);
    for (postings) |p| least = @min(least, p.len);
    var or_gap: u32 = 0;
    var or_tf: u32 = 0;
    var or_len: u32 = 0;
    for (postings, 0..) |p, i| {
        if (i > 0) {
            gaps[i - 1] = p.doc - postings[i - 1].doc - 1;
            or_gap |= gaps[i - 1];
        }
        tfs[i] = p.tf - 1;
        lens[i] = p.len - least;
        or_tf |= tfs[i];
        or_len |= lens[i];
    }
    const n = postings.len;
    out[0] = @intCast(n - 1);
    out[1] = width(or_gap);
    out[2] = width(or_tf);
    out[3] = width(or_len);
    var at: usize = 4;
    at += putVarint(out[at..], postings[0].doc);
    at += putVarint(out[at..], postings[n - 1].doc - postings[0].doc);
    at += putVarint(out[at..], least);
    var best: [max_block]Impact = undefined;
    const impacts = frontier(postings, &best);
    out[at] = @intCast(impacts.len);
    at += 1;
    for (impacts) |x| {
        at += putVarint(out[at..], x.tf);
        at += putVarint(out[at..], x.len);
    }
    at += pack(gaps[0 .. n - 1], width(or_gap), out[at..]);
    at += pack(tfs[0..n], width(or_tf), out[at..]);
    at += pack(lens[0..n], width(or_len), out[at..]);
    return out[0..at];
}

/// At most `max_impacts` pairs that between them dominate every posting.
fn frontier(postings: []const Posting, buf: *[max_block]Impact) []const Impact {
    for (postings, buf[0..postings.len]) |p, *o| o.* = .{ .tf = p.tf, .len = p.len };
    const all = buf[0..postings.len];
    std.sort.pdq(Impact, all, {}, struct {
        fn less(_: void, a: Impact, b: Impact) bool {
            return a.tf > b.tf or (a.tf == b.tf and a.len < b.len);
        }
    }.less);
    var n: usize = 0;
    for (all) |x| {
        if (n > 0 and buf[n - 1].len <= x.len) continue;
        buf[n] = x;
        n += 1;
    }
    while (n > max_impacts) {
        // Merge the two neighbours that are closest.
        var at: usize = 0;
        var least: f64 = std.math.inf(f64);
        for (0..n - 1) |i| {
            const cost = ratio(buf[i].tf, buf[i + 1].tf) * ratio(buf[i].len, buf[i + 1].len);
            if (cost < least) {
                least = cost;
                at = i;
            }
        }
        buf[at].len = buf[at + 1].len;
        std.mem.copyForwards(Impact, buf[at + 1 .. n - 1], buf[at + 2 .. n]);
        n -= 1;
    }
    return buf[0..n];
}

fn ratio(a: u32, b: u32) f64 {
    return (@as(f64, @floatFromInt(a)) + 1) / (@as(f64, @floatFromInt(b)) + 1);
}

/// A block whose header has been read. Borrows the bytes.
pub const Block = struct {
    count: usize,
    first: u32,
    last: u32,
    least: u32,
    impacts: [max_impacts]Impact,
    impact_count: usize,
    widths: [3]u6,
    gaps: []const u8,
    tfs: []const u8,
    lens: []const u8,

    pub fn parse(bytes: []const u8) Error!Block {
        var r: Reader = .{ .bytes = bytes };
        const b = try parsePrefix(&r);
        if (!r.done()) return error.Corrupt;
        return b;
    }

    /// Leaves `r` behind the block.
    pub fn parsePrefix(r: *Reader) Error!Block {
        var b: Block = undefined;
        b.count = @as(usize, try r.byte()) + 1;
        if (b.count > max_block) return error.Corrupt;
        for (&b.widths) |*w| {
            const v = try r.byte();
            if (v > 32) return error.Corrupt;
            w.* = @intCast(v);
        }
        b.first = try r.varint(u32);
        b.last = std.math.add(u32, b.first, try r.varint(u32)) catch return error.Corrupt;
        if (b.last == std.math.maxInt(u32)) return error.Corrupt;
        b.least = try r.varint(u32);
        b.impact_count = try r.byte();
        if (b.impact_count == 0 or b.impact_count > max_impacts) return error.Corrupt;
        for (b.impacts[0..b.impact_count]) |*x| x.* = .{ .tf = try r.varint(u32), .len = try r.varint(u32) };
        b.gaps = try r.slice(packedLen(b.count - 1, b.widths[0]));
        b.tfs = try r.slice(packedLen(b.count, b.widths[1]));
        b.lens = try r.slice(packedLen(b.count, b.widths[2]));
        return b;
    }

    /// Fills `out[0..count]`, ascending from `first` to `last`.
    pub fn docs(b: *const Block, out: *[max_block]u32) Error!void {
        unpack(b.gaps, b.widths[0], out[1..b.count]);
        var doc: u64 = b.first;
        out[0] = b.first;
        for (out[1..b.count]) |*x| {
            doc += @as(u64, x.*) + 1;
            // Wrong values are caught below: the sum only grows.
            x.* = @truncate(doc);
        }
        if (doc != b.last) return error.Corrupt;
    }

    pub fn weights(b: *const Block, tfs: *[max_block]u32, lens: *[max_block]u32) Error!void {
        unpack(b.tfs, b.widths[1], tfs[0..b.count]);
        unpack(b.lens, b.widths[2], lens[0..b.count]);
        for (tfs[0..b.count], lens[0..b.count]) |*tf, *len| {
            // A term is not more frequent than its field is long.
            const l = @as(u64, len.*) + b.least;
            if (@as(u64, tf.*) + 1 > l or l > std.math.maxInt(u32)) return error.Corrupt;
            tf.* += 1;
            len.* = @intCast(l);
        }
    }
};

test "codec: blocks come back as they went in, and impacts dominate" {
    var prng = std.Random.DefaultPrng.init(1);
    const rnd = prng.random();
    for (0..3000) |_| {
        var in: [max_block]Posting = undefined;
        const n = rnd.intRangeAtMost(usize, 1, max_block);
        const gap_bits = rnd.uintLessThan(u5, 25);
        var doc: u32 = rnd.uintLessThan(u32, 1000);
        for (in[0..n]) |*p| {
            const tf = 1 + rnd.int(u32) % (@as(u32, 1) << rnd.uintLessThan(u5, 12));
            p.* = .{ .doc = doc, .tf = tf, .len = tf + rnd.uintLessThan(u32, 5000) };
            doc += 1 + rnd.int(u32) % (@as(u32, 1) << gap_bits);
        }
        var buf: [max_bytes]u8 = undefined;
        const b = try Block.parse(encode(in[0..n], &buf));
        var docs: [max_block]u32 = undefined;
        var tfs: [max_block]u32 = undefined;
        var lens: [max_block]u32 = undefined;
        try b.docs(&docs);
        try b.weights(&tfs, &lens);
        try std.testing.expectEqual(n, b.count);
        for (in[0..n], docs[0..n], tfs[0..n], lens[0..n]) |p, d, tf, len| {
            try std.testing.expectEqual(p, Posting{ .doc = d, .tf = tf, .len = len });
            for (b.impacts[0..b.impact_count]) |x| {
                if (x.tf >= tf and x.len <= len) break;
            } else return error.NotDominated;
        }
    }
}

test "codec: any bytes are parsed or refused" {
    var prng = std.Random.DefaultPrng.init(2);
    const rnd = prng.random();
    var docs: [max_block]u32 = undefined;
    var other: [max_block]u32 = undefined;
    for (0..100_000) |_| {
        // An allocation of the exact size, so that reading past it is seen.
        const bytes = try std.testing.allocator.alloc(u8, rnd.uintLessThan(usize, 80));
        defer std.testing.allocator.free(bytes);
        rnd.bytes(bytes);
        for (bytes[0..@min(bytes.len, 4)]) |*b| b.* &= 0x0F;
        const b = Block.parse(bytes) catch continue;
        b.docs(&docs) catch {};
        b.weights(&docs, &other) catch {};
    }
}
