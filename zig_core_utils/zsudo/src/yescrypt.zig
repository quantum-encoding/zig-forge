//! yescrypt password hashes ("$y$"), written from the algorithm's reference code:
//! yescrypt-ref.c and yescrypt-common.c, Copyright 2009 Colin Percival and
//! Copyright 2013-2018 Alexander Peslyak, https://github.com/openwall/yescrypt,
//! under the 2-clause BSD licence:
//!
//!   Redistribution and use in source and binary forms, with or without modification, are
//!   permitted provided that the following conditions are met: 1. Redistributions of source
//!   code must retain the above copyright notice, this list of conditions and the following
//!   disclaimer. 2. Redistributions in binary form must reproduce the above copyright notice,
//!   this list of conditions and the following disclaimer in the documentation and/or other
//!   materials provided with the distribution.
//!   THIS SOFTWARE IS PROVIDED BY THE AUTHOR AND CONTRIBUTORS "AS IS" AND ANY EXPRESS OR
//!   IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
//!   MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
//!   AUTHOR OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY,
//!   OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
//!   SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
//!   THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR
//!   OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE
//!   POSSIBILITY OF SUCH DAMAGE.
//!
//! Only the form password tools write is accepted: the read-write mode with the standard
//! S-boxes, no ROM and no hash upgrades. Everything else is an unknown hash.

const std = @import("std");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const Sha256 = std.crypto.hash.sha2.Sha256;
const wipe = std.crypto.secureZero;

comptime {
    // The algorithm's words are little-endian and are used in place.
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

/// The most memory a hash may ask for, and the most of it that may be rewritten.
pub const max_memory: u64 = 256 << 20;
pub const max_work: u64 = 1 << 30;

pub const digest_chars = 43;
pub const max_salt = 64;

pub const Params = struct {
    n_log2: u6,
    r: u32,
    p: u32 = 1,
    t: u32 = 0,

    fn n(x: Params) u64 {
        return @as(u64, 1) << x.n_log2;
    }

    /// Valid for the algorithm, and within the limits.
    pub fn ok(x: Params) bool {
        if (x.n_log2 < 1 or x.n_log2 > 30 or x.r < 1 or x.p < 1 or x.r > 1 << 16 or x.p > 1 << 10 or x.t > 1 << 10) return false;
        const memory = 128 * x.n() * x.r;
        if (memory > max_memory) return false;
        if (x.n() / x.p <= 1) return false;
        // Each lane also has S-boxes of its own.
        if (@as(u64, 128) * x.r * x.p + @as(u64, sbox_bytes) * x.p > max_memory) return false;
        return memory * (@as(u64, 2) + x.t) <= max_work;
    }
};

const simple = 2;
const gather = 4;
const rounds = 6;
const s_width = 8;
const pwx_words = simple * gather * 2;
const sbox_bytes = 3 * (1 << s_width) * simple * 8;
/// 64-bit entries in one of the three S-boxes.
const sbox_len = (1 << s_width) * simple;
const s_mask = ((1 << s_width) - 1) * simple * 8;

const Lane = struct {
    s: *[3 * sbox_len]u64,
    /// Where S0, S1 and S2 start in `s`.
    at: [3]u32 = undefined,
    w: usize = undefined,
};

/// Salsa20 over a block whose words are in the shuffled order `shuffle` makes.
fn salsa20(b: *[16]u32, comptime double_rounds: usize) void {
    var x: [16]u32 = undefined;
    for (0..16) |i| x[i * 5 % 16] = b[i];
    const q = struct {
        inline fn f(v: *[16]u32, a: usize, c: usize, d: usize, e: usize) void {
            const rotl = std.math.rotl;
            v[c] ^= rotl(u32, v[a] +% v[e], 7);
            v[d] ^= rotl(u32, v[c] +% v[a], 9);
            v[e] ^= rotl(u32, v[d] +% v[c], 13);
            v[a] ^= rotl(u32, v[e] +% v[d], 18);
        }
    }.f;
    for (0..double_rounds) |_| {
        q(&x, 0, 4, 8, 12);
        q(&x, 5, 9, 13, 1);
        q(&x, 10, 14, 2, 6);
        q(&x, 15, 3, 7, 11);
        q(&x, 0, 1, 2, 3);
        q(&x, 5, 6, 7, 4);
        q(&x, 10, 11, 8, 9);
        q(&x, 15, 12, 13, 14);
    }
    for (0..16) |i| b[i] +%= x[i * 5 % 16];
}

fn xorInto(d: []u32, s: []const u32) void {
    for (d, s) |*a, b| a.* ^= b;
}

/// BlockMix with Salsa20/8, for one pair of blocks: only the S-boxes are made with it.
fn blockMixSalsa(b: *[32]u32) void {
    var x: [16]u32 = b[16..32].*;
    xorInto(&x, b[0..16]);
    salsa20(&x, 4);
    b[0..16].* = x;
    xorInto(&x, b[16..32]);
    salsa20(&x, 4);
    b[16..32].* = x;
}

fn pwxform(x: *[pwx_words]u32, l: *Lane) void {
    const s = l.s;
    const s0 = l.at[0];
    const s1 = l.at[1];
    const s2 = l.at[2];
    var w = l.w;
    for (0..rounds) |i| {
        for (0..gather) |j| {
            const lane = x[j * 4 ..][0..4];
            const p0 = s0 + (lane[0] & s_mask) / 8;
            const p1 = s1 + (lane[1] & s_mask) / 8;
            inline for (0..simple) |k| {
                const v = (@as(u64, lane[2 * k + 1]) *% lane[2 * k] +% s[p0 + k]) ^ s[p1 + k];
                lane[2 * k] = @truncate(v);
                lane[2 * k + 1] = @truncate(v >> 32);
                if (i != 0 and i != rounds - 1) {
                    s[s2 + w] = v;
                    w += 1;
                }
            }
        }
    }
    l.at = .{ s2, s0, s1 };
    l.w = w & (sbox_len - 1);
}

fn blockMixPwx(b: []u32, l: *Lane) void {
    const last = b.len - 16;
    var x: [16]u32 = b[last..][0..16].*;
    var i: usize = 0;
    while (i < b.len) : (i += 16) {
        xorInto(&x, b[i..][0..16]);
        pwxform(&x, l);
        b[i..][0..16].* = x;
    }
    salsa20(b[last..][0..16], 1);
}

fn integerify(x: []const u32) u64 {
    const b = x[x.len - 16 ..];
    return @as(u64, b[13]) << 32 | b[0];
}

fn shuffle(x: []u32, b: []const u32) void {
    var k: usize = 0;
    while (k < b.len) : (k += 16) for (0..16) |i| {
        x[k + i] = b[k + i * 5 % 16];
    };
}

fn unshuffle(b: []u32, x: []const u32) void {
    var k: usize = 0;
    while (k < b.len) : (k += 16) for (0..16) |i| {
        b[k + i * 5 % 16] = x[k + i];
    };
}

fn p2floor(x: u64) u64 {
    return @as(u64, 1) << @intCast(63 - @clz(x));
}

/// Fill `v` with `n` blocks.
fn smix1(b: []u32, n: u64, v: []u32, x: []u32, lane: *Lane) void {
    const s = b.len;
    shuffle(x, b);
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        @memcpy(v[i * s ..][0..s], x);
        if (i > 1) {
            const f = p2floor(i);
            const j = (integerify(x) & (f - 1)) + (i - f);
            xorInto(x, v[j * s ..][0..s]);
        }
        blockMixPwx(x, lane);
    }
    unshuffle(b, x);
}

fn smix2(b: []u32, n: u64, loops: u64, write: bool, v: []u32, x: []u32, lane: *Lane) void {
    const s = b.len;
    shuffle(x, b);
    var i: u64 = 0;
    while (i < loops) : (i += 1) {
        const j = integerify(x) & (n - 1);
        const vj = v[j * s ..][0..s];
        xorInto(x, vj);
        if (write) @memcpy(vj, x);
        blockMixPwx(x, lane);
    }
    unshuffle(b, x);
}

/// The S-boxes: scrypt's first loop over the lane's first 128 bytes.
fn makeSboxes(b: *[32]u32, lane: *Lane) void {
    const out: *[3 * sbox_len * 2]u32 = @ptrCast(lane.s);
    var x: [32]u32 = undefined;
    shuffle(&x, b);
    var i: usize = 0;
    while (i < out.len) : (i += 32) {
        out[i..][0..32].* = x;
        blockMixSalsa(&x);
    }
    unshuffle(b, &x);
    lane.at = .{ 2 * sbox_len, sbox_len, 0 };
    lane.w = 0;
}

fn smix(b: []u32, a: Params, v: []u32, x: []u32, lanes: []Lane, key: *[32]u8) void {
    const s: usize = 32 * @as(usize, a.r);
    const n = a.n();
    var chunk = n / a.p;
    var all = chunk;
    if (a.t <= 1) {
        if (a.t == 1) all *= 2;
        all = (all + 2) / 3;
    } else all *= a.t - 1;
    var rw = all / a.p;
    chunk &= ~@as(u64, 1);
    all = (all + 1) & ~@as(u64, 1);
    rw = (rw + 1) & ~@as(u64, 1);

    for (lanes, 0..) |*l, i| {
        const from = chunk * i;
        const size = if (i + 1 < a.p) chunk else n - from;
        const bp = b[i * s ..][0..s];
        const vp = v[from * s ..];
        makeSboxes(bp[0..32], l);
        if (i == 0) HmacSha256.create(key, &@as([32]u8, key.*), std.mem.sliceAsBytes(bp[s - 16 ..]));
        smix1(bp, size, vp, x, l);
        smix2(bp, p2floor(size), rw, true, vp, x, l);
    }
    for (lanes, 0..) |*l, i| smix2(b[i * s ..][0..s], n, all - rw, false, v, x, l);
}

/// Working memory, one allocation, so that wiping it wipes everything.
const Memory = struct {
    all: []align(64) u8,
    v: []u32,
    b: []u32,
    x: []u32,
    s: [][3 * sbox_len]u64,
    lanes: []Lane,
};

fn body(m: Memory, a: Params, passwd: []const u8, salt: []const u8, prehash: bool, out: *[32]u8) !void {
    var key: [32]u8 = undefined;
    defer wipe(u8, &key);
    HmacSha256.create(&key, passwd, if (prehash) "yescrypt-prehash" else "yescrypt");
    const b = m.b[0 .. 32 * @as(usize, a.r) * a.p];
    const bytes = std.mem.sliceAsBytes(b);
    try std.crypto.pwhash.pbkdf2(bytes, &key, salt, 1, HmacSha256);
    key = bytes[0..32].*;
    for (m.lanes, m.s) |*l, *s| l.* = .{ .s = s };
    smix(b, a, m.v, m.x, m.lanes, &key);
    try std.crypto.pwhash.pbkdf2(out, &key, bytes, 1, HmacSha256);
    if (prehash) return;
    var client: [32]u8 = undefined;
    defer wipe(u8, &client);
    HmacSha256.create(&client, "Client Key", out);
    Sha256.hash(&client, out, .{});
}

pub fn kdf(gpa: std.mem.Allocator, a: Params, passwd: []const u8, salt: []const u8, out: *[32]u8) !void {
    if (!a.ok()) return error.Unsupported;
    const s: usize = 32 * @as(usize, a.r);
    const v_len: usize = @intCast(a.n() * s);
    const v_size = v_len * 4;
    const b_size = s * a.p * 4;
    const s_size = @as(usize, a.p) * sbox_bytes;
    const l_size = std.mem.alignForward(usize, @as(usize, a.p) * @sizeOf(Lane), 64);
    const all = try gpa.alignedAlloc(u8, .@"64", v_size + b_size + s * 4 + s_size + l_size);
    defer {
        wipe(u8, all);
        gpa.free(all);
    }
    var at: usize = 0;
    const m: Memory = .{
        .all = all,
        .v = part(u32, all, &at, v_size),
        .b = part(u32, all, &at, b_size),
        .x = part(u32, all, &at, s * 4),
        .s = part([3 * sbox_len]u64, all, &at, s_size),
        .lanes = part(Lane, all, &at, @as(usize, a.p) * @sizeOf(Lane)),
    };
    var pre: [32]u8 = undefined;
    defer wipe(u8, &pre);
    var pw = passwd;
    if (a.n() / a.p >= 0x100 and a.n() / a.p * a.r >= 0x20000) {
        var small = a;
        small.n_log2 -= 6;
        small.t = 0;
        try body(m, small, pw, salt, true, &pre);
        pw = &pre;
    }
    try body(m, a, pw, salt, false, out);
}

fn part(comptime T: type, all: []align(64) u8, at: *usize, size: usize) []T {
    defer at.* += size;
    return @alignCast(std.mem.bytesAsSlice(T, all[at.*..][0..size]));
}

// ── The text form ───────────────────────────────────────────────────────────

const alphabet = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

fn value(c: u8) ?u32 {
    return switch (c) {
        '.'...'9' => c - '.',
        'A'...'Z' => c - 'A' + 12,
        'a'...'z' => c - 'a' + 38,
        else => null,
    };
}

const Text = struct {
    s: []const u8,

    fn next(t: *Text) ?u32 {
        if (t.s.len == 0) return null;
        defer t.s = t.s[1..];
        return value(t.s[0]);
    }

    /// A number of up to six characters; the first says how many follow.
    fn number(t: *Text, min: u32) ?u32 {
        var start: u32 = 0;
        var end: u32 = 47;
        var chars: u32 = 1;
        var bits: u32 = 0;
        const c = t.next() orelse return null;
        var v: u64 = min;
        while (c > end) {
            v += @as(u64, end + 1 - start) << @intCast(bits);
            start = end + 1;
            end = start + (62 - end) / 2;
            chars += 1;
            bits += 6;
        }
        v += @as(u64, c - start) << @intCast(bits);
        while (chars > 1) : (chars -= 1) {
            bits -= 6;
            v += @as(u64, t.next() orelse return null) << @intCast(bits);
        }
        return std.math.cast(u32, v);
    }
};

/// The bytes of a salt: whole bytes only, with no stray bits.
fn decode(text: []const u8, buf: *[max_salt]u8) ?[]const u8 {
    if (text.len > (max_salt * 8 + 5) / 6) return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const g = text[i..@min(i + 4, text.len)];
        i += g.len;
        if (g.len == 1) return null;
        var v: u32 = 0;
        for (g, 0..) |c, k| v |= (value(c) orelse return null) << @intCast(6 * k);
        for (0..g.len - 1) |_| {
            if (n == buf.len) return null;
            buf[n] = @truncate(v);
            n += 1;
            v >>= 8;
        }
        if (v != 0) return null;
    }
    return buf[0..n];
}

fn encode(d: *const [32]u8, out: *[digest_chars]u8) void {
    var i: usize = 0;
    var o: usize = 0;
    while (i < d.len) {
        var v: u32 = 0;
        var bits: u32 = 0;
        while (bits < 24 and i < d.len) : (bits += 8) {
            v |= @as(u32, d[i]) << @intCast(bits);
            i += 1;
        }
        var b: u32 = 0;
        while (b < bits) : (b += 6) {
            out[o] = alphabet[v & 63];
            o += 1;
            v >>= 6;
        }
    }
    std.debug.assert(o == out.len);
}

/// The read-write mode with six rounds, four gathers, two lanes and 12 KiB S-boxes.
const standard_flavour = 2 + ((0x004 | 0x010 | 0x020 | 0x080) >> 2);

pub const Setting = struct { params: Params, salt: []const u8, digest: []const u8 };

/// Take "$y$params$salt$digest" apart. Null: not one this accepts.
pub fn parse(hash: []const u8) ?Setting {
    if (!std.mem.startsWith(u8, hash, "$y$")) return null;
    var it = std.mem.splitScalar(u8, hash[3..], '$');
    var t: Text = .{ .s = it.next() orelse return null };
    const salt = it.next() orelse return null;
    const digest = it.next() orelse return null;
    if (it.next() != null or digest.len != digest_chars) return null;
    for (digest) |c| if (value(c) == null) return null;
    if ((t.number(0) orelse return null) != standard_flavour) return null;
    const n_log2 = t.number(1) orelse return null;
    if (n_log2 > 30) return null;
    var a: Params = .{ .n_log2 = @intCast(n_log2), .r = t.number(1) orelse return null };
    if (t.s.len > 0) {
        const have = t.number(1) orelse return null;
        if (have & ~@as(u32, 3) != 0) return null;
        if (have & 1 != 0) a.p = t.number(2) orelse return null;
        if (have & 2 != 0) a.t = t.number(1) orelse return null;
        if (t.s.len > 0) return null;
    }
    var buf: [max_salt]u8 = undefined;
    if (decode(salt, &buf) == null or !a.ok()) return null;
    return .{ .params = a, .salt = salt, .digest = digest };
}

/// The digest of `passwd` under `s`, in the text form.
pub fn hashText(gpa: std.mem.Allocator, s: Setting, passwd: []const u8, out: *[digest_chars]u8) !void {
    var buf: [max_salt]u8 = undefined;
    const salt = decode(s.salt, &buf) orelse return error.Unsupported;
    var d: [32]u8 = undefined;
    defer wipe(u8, &d);
    try kdf(gpa, s.params, passwd, salt, &d);
    encode(&d, out);
}
