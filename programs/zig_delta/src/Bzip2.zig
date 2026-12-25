//! Decoding of one bzip2 stream. The format has no specification of its own; this follows
//! J. Tsai's description ("BZIP2: Format Specification", 2016). Blocks that bzip2 before
//! 0.9.5 "randomised" are refused.

const std = @import("std");
const Source = @import("Source.zig");
const Allocator = std.mem.Allocator;

const Bzip2 = @This();

pub const Error = error{ OutOfMemory, Corrupt, Truncated, Unsupported, ReadFailed };

const symbols_max = 258;
const group = 50;
/// As many groups as the largest block can have. More may be listed, and mean nothing.
const selectors_max = 18002;
const code_max = 20;

const Table = struct {
    /// The first code of each length, how many there are, and where its symbols stand.
    first: [code_max + 1]u32 = undefined,
    count: [code_max + 1]u16 = undefined,
    offset: [code_max + 1]u16 = undefined,
    symbol: [symbols_max]u16 = undefined,

    fn build(t: *Table, lengths: []const u5) error{Corrupt}!void {
        @memset(&t.count, 0);
        for (lengths) |l| t.count[l] += 1;
        var code: u32 = 0;
        var at: u16 = 0;
        for (1..code_max + 1) |l| {
            code <<= 1;
            t.first[l] = code;
            t.offset[l] = at;
            code += t.count[l];
            // More codes than there can be.
            if (code > @as(u32, 1) << @intCast(l)) return error.Corrupt;
            for (lengths, 0..) |x, s| if (x == l) {
                t.symbol[at] = @intCast(s);
                at += 1;
            };
        }
    }
};

/// CRC-32 with the highest bit first.
const Crc = struct {
    v: u32 = 0xffffffff,

    const table = blk: {
        @setEvalBranchQuota(5000);
        var t: [256]u32 = undefined;
        for (&t, 0..) |*x, i| {
            x.* = i << 24;
            for (0..8) |_| x.* = x.* << 1 ^ (if (x.* >> 31 == 1) 0x04c11db7 else 0);
        }
        break :blk t;
    };

    fn update(c: *Crc, b: []const u8) void {
        for (b) |x| c.v = c.v << 8 ^ table[c.v >> 24 ^ x];
    }
    fn final(c: Crc) u32 {
        return ~c.v;
    }
};

const Bits = struct {
    source: Source,
    at: u64,
    end: u64,
    buf: [4096]u8 = undefined,
    from: usize = 0,
    len: usize = 0,
    word: u64 = 0,
    have: u6 = 0,

    fn take(b: *Bits, n: u6) Error!u32 {
        while (b.have < n) {
            if (b.from == b.len) {
                const k: usize = @intCast(@min(b.buf.len, b.end - b.at));
                if (k == 0) return error.Truncated;
                try b.source.read(b.at, b.buf[0..k]);
                b.at += k;
                b.from = 0;
                b.len = k;
            }
            b.word = b.word << 8 | b.buf[b.from];
            b.from += 1;
            b.have += 8;
        }
        b.have -= n;
        return @truncate(b.word >> b.have & ((@as(u64, 1) << n) - 1));
    }
};

gpa: Allocator,
bits: Bits,
/// The block: a byte in the low 8 bits, and above them where the next one stands.
block: []u32 = &.{},
selectors: []u8 = &.{},
tables: [6]Table = undefined,
state: enum { start, between, block, ended } = .start,
failed: ?Error = null,

/// Bytes of the block that are left, and the place of the next.
left: u32 = 0,
next: u32 = 0,
/// Four equal bytes are followed by the number of further ones.
last: u16 = 256,
equal: u8 = 0,
repeat: u8 = 0,
block_crc: u32 = 0,
crc: Crc = .{},
all_crc: u32 = 0,

/// The stream stands at `at` of `source`, and before `end`.
pub fn init(gpa: Allocator, source: Source, at: u64, end: u64) Bzip2 {
    return .{ .gpa = gpa, .bits = .{ .source = source, .at = at, .end = end } };
}

pub fn deinit(z: *Bzip2) void {
    z.gpa.free(z.block);
    z.gpa.free(z.selectors);
    z.* = undefined;
}

/// Fill `out` as far as there is something; less only at the end of the stream. Each
/// block's checksum is verified after its last byte was given out.
pub fn read(z: *Bzip2, out: []u8) Error!usize {
    if (z.failed) |e| return e;
    return z.run(out) catch |e| {
        z.failed = e;
        return e;
    };
}

fn run(z: *Bzip2, out: []u8) Error!usize {
    var n: usize = 0;
    while (true) switch (z.state) {
        .ended => return n,
        .start => {
            if (try z.bits.take(24) != 0x425a68) return error.Corrupt; // "BZh"
            const level = try z.bits.take(8);
            if (level < '1' or level > '9') return error.Corrupt;
            z.selectors = try z.gpa.alloc(u8, selectors_max);
            z.block = try z.gpa.alloc(u32, (level - '0') * 100_000);
            z.state = .between;
        },
        .between => {
            const magic = @as(u64, try z.bits.take(24)) << 24 | try z.bits.take(24);
            const crc = try z.bits.take(32);
            switch (magic) {
                0x314159265359 => {
                    z.block_crc = crc;
                    try z.readBlock();
                    z.state = .block;
                },
                0x177245385090 => {
                    if (crc != z.all_crc) return error.Corrupt;
                    z.state = .ended;
                },
                else => return error.Corrupt,
            }
        },
        .block => {
            n += z.unpack(out[n..]);
            if (z.left > 0 or z.repeat > 0) return n;
            const crc = z.crc.final();
            if (crc != z.block_crc) return error.Corrupt;
            z.all_crc = std.math.rotl(u32, z.all_crc, 1) ^ crc;
            z.state = .between;
            if (n == out.len) return n;
        },
    };
}

fn unpack(z: *Bzip2, out: []u8) usize {
    var n: usize = 0;
    while (n < out.len) {
        if (z.repeat > 0) {
            const k = @min(z.repeat, out.len - n);
            @memset(out[n..][0..k], @intCast(z.last));
            z.repeat -= @intCast(k);
            n += k;
            continue;
        }
        if (z.left == 0) break;
        const x = z.block[z.next];
        z.next = x >> 8;
        z.left -= 1;
        const c: u8 = @truncate(x);
        if (z.equal == 4) {
            z.repeat = c;
            z.equal = 0;
            continue;
        }
        z.equal = if (c == z.last) z.equal + 1 else 1;
        z.last = c;
        out[n] = c;
        n += 1;
    }
    z.crc.update(out[0..n]);
    return n;
}

fn readBlock(z: *Bzip2) Error!void {
    const b = &z.bits;
    if (try b.take(1) != 0) return error.Unsupported;
    const origin = try b.take(24);

    // The bytes that occur.
    var bytes: [256]u8 = undefined;
    var used: usize = 0;
    const rows = try b.take(16);
    for (0..16) |i| {
        if (rows >> @intCast(15 - i) & 1 == 0) continue;
        const row = try b.take(16);
        for (0..16) |j| if (row >> @intCast(15 - j) & 1 != 0) {
            bytes[used] = @intCast(16 * i + j);
            used += 1;
        };
    }
    if (used == 0) return error.Corrupt;
    const symbols = used + 2;

    const tables = try b.take(3);
    if (tables < 2 or tables > 6) return error.Corrupt;
    const listed = try b.take(15);
    var recent = [6]u8{ 0, 1, 2, 3, 4, 5 };
    for (0..listed) |i| {
        var j: usize = 0;
        while (try b.take(1) != 0) {
            j += 1;
            if (j == tables) return error.Corrupt;
        }
        toFront(&recent, j);
        if (i < selectors_max) z.selectors[i] = recent[0];
    }
    const selectors = z.selectors[0..@min(listed, selectors_max)];

    for (z.tables[0..tables]) |*t| {
        var lengths: [symbols_max]u5 = undefined;
        var l = try b.take(5);
        for (lengths[0..symbols]) |*x| {
            while (true) {
                if (l < 1 or l > code_max) return error.Corrupt;
                if (try b.take(1) == 0) break;
                if (try b.take(1) == 0) l += 1 else l -= 1;
            }
            x.* = @intCast(l);
        }
        try t.build(lengths[0..symbols]);
    }

    // The bytes, moved to the front, with runs of the first one counted.
    var counts: [256]u32 = @splat(0);
    var len: usize = 0;
    var run_len: u32 = 0;
    var run_digit: u32 = 1;
    var at: usize = 0;
    var in_group: usize = 0;
    const end = symbols - 1;
    while (true) {
        if (in_group == 0) {
            if (at == selectors.len) return error.Corrupt;
            in_group = group;
            at += 1;
        }
        in_group -= 1;
        const s = try z.symbol(&z.tables[selectors[at - 1]]);
        if (s < 2) {
            // No run is longer than the block, so the digits end here at the latest.
            if (run_digit > z.block.len) return error.Corrupt;
            run_len += run_digit << @intCast(s);
            run_digit *= 2;
            continue;
        }
        if (run_len > 0) {
            if (run_len > z.block.len - len) return error.Corrupt;
            @memset(z.block[len..][0..run_len], bytes[0]);
            counts[bytes[0]] += run_len;
            len += run_len;
            run_len = 0;
        }
        run_digit = 1;
        if (s == end) break;
        if (len == z.block.len) return error.Corrupt;
        toFront(bytes[0..used], s - 1);
        z.block[len] = bytes[0];
        counts[bytes[0]] += 1;
        len += 1;
    }
    if (origin >= len) return error.Corrupt;

    // Undo the sorting: link each byte to the one that follows it.
    var sum: u32 = 0;
    for (&counts) |*c| {
        const n = c.*;
        c.* = sum;
        sum += n;
    }
    for (0..len) |i| {
        const c: u8 = @truncate(z.block[i]);
        z.block[counts[c]] |= @as(u32, @intCast(i)) << 8;
        counts[c] += 1;
    }
    z.next = z.block[origin] >> 8;
    z.left = @intCast(len);
    z.last = 256;
    z.equal = 0;
    z.crc = .{};
}

fn symbol(z: *Bzip2, t: *const Table) Error!usize {
    var code: u32 = 0;
    for (1..code_max + 1) |l| {
        code = code << 1 | try z.bits.take(1);
        const i = code -% t.first[l];
        if (i < t.count[l]) return t.symbol[t.offset[l] + i];
    }
    return error.Corrupt;
}

fn toFront(b: []u8, i: usize) void {
    const x = b[i];
    @memmove(b[1 .. i + 1], b[0..i]);
    b[0] = x;
}

test "more codes than there can be" {
    var t: Table = undefined;
    try t.build(&.{ 1, 2, 2 });
    try t.build(&.{ 2, 2 });
    try std.testing.expectError(error.Corrupt, t.build(&.{ 1, 1, 1 }));
    try std.testing.expectError(error.Corrupt, t.build(&.{ 1, 2, 2, 20 }));
}
