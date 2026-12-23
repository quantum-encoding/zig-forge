//! SHA-1 and SHA-2 with the processor's own instructions where it has them, found out
//! at run time, else with Zig's plain versions. For SHA-384 and SHA-512 they are used
//! only on arm64.
//!
//! The programs are built for the oldest processor of an architecture, so these
//! instructions are written out here instead of left to the compiler.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const plain = std.crypto.hash;
const V = @Vector(4, u32);
const W = @Vector(2, u64);
const arch = builtin.cpu.arch;

// ── What the processor can do ───────────────────────────────────────────────

const Have = struct { sha1: bool = false, sha256: bool = false, sha512: bool = false };

var known: ?Have = null;

fn have() Have {
    if (known) |k| return k;
    const k: Have = switch (arch) {
        .x86_64 => x: {
            if (cpuid(0, 0)[0] < 7) break :x .{};
            // The byte shuffle is SSSE3; SHA itself is one bit for both.
            const ok = cpuid(1, 0)[2] >> 9 & 1 != 0 and cpuid(7, 0)[1] >> 29 & 1 != 0;
            break :x .{ .sha1 = ok, .sha256 = ok };
        },
        .aarch64 => a: {
            // Every arm64 Mac has the older ones. Linux tells in AT_HWCAP; without that, no.
            if (!sys.is_linux) break :a .{ .sha1 = true, .sha256 = true, .sha512 = macHas("hw.optional.armv8_2_sha512") };
            const hwcap = std.os.linux.getauxval(16);
            break :a .{ .sha1 = hwcap >> 5 & 1 != 0, .sha256 = hwcap >> 6 & 1 != 0, .sha512 = hwcap >> 21 & 1 != 0 };
        },
        else => .{},
    };
    known = k;
    return k;
}

fn macHas(name: [*:0]const u8) bool {
    var v: c_int = 0;
    var n: usize = @sizeOf(c_int);
    return std.c.sysctlbyname(name, &v, &n, null, 0) == 0 and v == 1;
}

/// eax, ebx, ecx and edx.
fn cpuid(leaf: u32, sub: u32) [4]u32 {
    var a: u32 = undefined;
    var b: u32 = undefined;
    var c: u32 = undefined;
    var d: u32 = undefined;
    asm volatile ("cpuid"
        : [_] "={eax}" (a),
          [_] "={ebx}" (b),
          [_] "={ecx}" (c),
          [_] "={edx}" (d),
        : [_] "{eax}" (leaf),
          [_] "{ecx}" (sub),
    );
    return .{ a, b, c, d };
}

// ── The hashes ──────────────────────────────────────────────────────────────

pub const Sha1 = Hash(plain.Sha1, u32, 5, .{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 }, "sha1", sha1Blocks);
pub const Sha224 = Hash(plain.sha2.Sha224, u32, 8, .{
    0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939, 0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4,
}, "sha256", sha256Blocks);
pub const Sha256 = Hash(plain.sha2.Sha256, u32, 8, .{
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
}, "sha256", sha256Blocks);
pub const Sha384 = Hash(plain.sha2.Sha384, u64, 8, .{
    0xcbbb9d5dc1059ed8, 0x629a292a367cd507, 0x9159015a3070dd17, 0x152fecd8f70e5939,
    0x67332667ffc00b31, 0x8eb44a8768581511, 0xdb0c2e0d64f98fa7, 0x47b5481dbefa4fa4,
}, "sha512", sha512Blocks);
pub const Sha512 = Hash(plain.sha2.Sha512, u64, 8, .{
    0x6a09e667f3bcc908, 0xbb67ae8584caa73b, 0x3c6ef372fe94f82b, 0xa54ff53a5f1d36f1,
    0x510e527fade682d1, 0x9b05688c2b3e6c1f, 0x1f83d9abfb41bd6b, 0x5be0cd19137e2179,
}, "sha512", sha512Blocks);

/// A block is sixteen words, of which the length takes the last two.
fn Hash(
    comptime Plain: type,
    comptime Word: type,
    comptime words: usize,
    comptime iv: [words]Word,
    comptime feature: []const u8,
    comptime blocks: fn (*[words]Word, []const u8) void,
) type {
    return union(enum) {
        const Self = @This();
        pub const digest_length = Plain.digest_length;
        pub const Options = struct {};
        const block = 16 * @sizeOf(Word);

        plain: Plain,
        fast: Fast,

        const Fast = struct {
            s: [words]Word = iv,
            buf: [block]u8 = undefined,
            fill: usize = 0,
            len: u64 = 0,
        };

        pub fn init(_: Options) Self {
            return if (@field(have(), feature)) .{ .fast = .{} } else .{ .plain = .init(.{}) };
        }

        pub fn update(x: *Self, input: []const u8) void {
            const d = switch (x.*) {
                .plain => |*p| return p.update(input),
                .fast => |*f| f,
            };
            var b = input;
            d.len +%= b.len;
            if (d.fill > 0) {
                const n = @min(block - d.fill, b.len);
                @memcpy(d.buf[d.fill..][0..n], b[0..n]);
                d.fill += n;
                b = b[n..];
                if (d.fill < block) return;
                blocks(&d.s, &d.buf);
                d.fill = 0;
            }
            const whole = b.len & ~@as(usize, block - 1);
            if (whole > 0) blocks(&d.s, b[0..whole]);
            @memcpy(d.buf[0 .. b.len - whole], b[whole..]);
            d.fill = b.len - whole;
        }

        pub fn final(x: *Self, out: *[digest_length]u8) void {
            const d = switch (x.*) {
                .plain => |*p| return p.final(out),
                .fast => |*f| f,
            };
            d.buf[d.fill] = 0x80;
            @memset(d.buf[d.fill + 1 ..], 0);
            if (d.fill >= block - 2 * @sizeOf(Word)) {
                blocks(&d.s, &d.buf);
                @memset(&d.buf, 0);
            }
            std.mem.writeInt(u64, d.buf[block - 8 ..][0..8], d.len *% 8, .big);
            blocks(&d.s, &d.buf);
            const n = @sizeOf(Word);
            for (d.s[0 .. digest_length / n], 0..) |v, i| std.mem.writeInt(Word, out[i * n ..][0..n], v, .big);
        }
    };
}

// ── SHA-256 ─────────────────────────────────────────────────────────────────

const k256 = [64]u32{
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

/// `b` holds whole blocks. Only called where the processor has the instructions.
fn sha256Blocks(s: *[8]u32, b: []const u8) void {
    switch (arch) {
        .x86_64 => {
            var abef: V = .{ s[5], s[4], s[1], s[0] };
            var cdgh: V = .{ s[7], s[6], s[3], s[2] };
            var i: usize = 0;
            while (i < b.len) : (i += 64) {
                const abef0 = abef;
                const cdgh0 = cdgh;
                var w: [4]V = undefined;
                inline for (0..16) |g| {
                    // w is a ring of the last four groups of four words.
                    if (g < 4) {
                        w[g] = loadX86(b[i + g * 16 ..][0..16], swap_words);
                    } else {
                        const old = asm ("sha256msg1 %[b], %[a]"
                            : [a] "=x" (-> V),
                            : [_] "0" (w[g % 4]),
                              [b] "x" (w[(g + 1) % 4]),
                        );
                        const mid = @shuffle(u32, w[(g + 2) % 4], w[(g + 3) % 4], [4]i32{ 1, 2, 3, -1 });
                        w[g % 4] = asm ("sha256msg2 %[b], %[a]"
                            : [a] "=x" (-> V),
                            : [_] "0" (old +% mid),
                              [b] "x" (w[(g + 3) % 4]),
                        );
                    }
                    const m = w[g % 4] +% @as(V, k256[g * 4 ..][0..4].*);
                    cdgh = rounds2(cdgh, abef, m);
                    abef = rounds2(abef, cdgh, @shuffle(u32, m, undefined, [4]i32{ 2, 3, 2, 3 }));
                }
                abef +%= abef0;
                cdgh +%= cdgh0;
            }
            s.* = .{ abef[3], abef[2], cdgh[3], cdgh[2], abef[1], abef[0], cdgh[1], cdgh[0] };
        },
        .aarch64 => {
            var abcd: V = s[0..4].*;
            var efgh: V = s[4..8].*;
            var i: usize = 0;
            while (i < b.len) : (i += 64) {
                const abcd0 = abcd;
                const efgh0 = efgh;
                var w: [4]V = undefined;
                inline for (0..16) |g| {
                    if (g < 4) w[g] = loadArm(b[i + g * 16 ..][0..16]) else {
                        w[g % 4] = asm (
                            \\.arch_extension sha2
                            \\sha256su0 %[a].4s, %[b].4s
                            \\sha256su1 %[a].4s, %[c].4s, %[d].4s
                            : [a] "=&w" (-> V),
                            : [_] "0" (w[g % 4]),
                              [b] "w" (w[(g + 1) % 4]),
                              [c] "w" (w[(g + 2) % 4]),
                              [d] "w" (w[(g + 3) % 4]),
                        );
                    }
                    const m = w[g % 4] +% @as(V, k256[g * 4 ..][0..4].*);
                    const old = abcd;
                    abcd = asm (
                        \\.arch_extension sha2
                        \\sha256h %[a:q], %[e:q], %[m].4s
                        : [a] "=w" (-> V),
                        : [_] "0" (abcd),
                          [e] "w" (efgh),
                          [m] "w" (m),
                    );
                    efgh = asm (
                        \\.arch_extension sha2
                        \\sha256h2 %[e:q], %[a:q], %[m].4s
                        : [e] "=w" (-> V),
                        : [_] "0" (efgh),
                          [a] "w" (old),
                          [m] "w" (m),
                    );
                }
                abcd +%= abcd0;
                efgh +%= efgh0;
            }
            s[0..4].* = abcd;
            s[4..8].* = efgh;
        },
        else => unreachable,
    }
}

inline fn rounds2(a: V, b: V, m: V) V {
    return asm ("sha256rnds2 %[b], %[a]"
        : [a] "=x" (-> V),
        : [_] "0" (a),
          [b] "x" (b),
          [_] "{xmm0}" (m),
    );
}

/// Big-endian words in order, or for SHA-1 the first word on top.
const swap_words = [16]u8{ 3, 2, 1, 0, 7, 6, 5, 4, 11, 10, 9, 8, 15, 14, 13, 12 };
const swap_all = [16]u8{ 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0 };

inline fn loadX86(p: *const [16]u8, order: [16]u8) V {
    const v: @Vector(16, u8) = p.*;
    const o: @Vector(16, u8) = order;
    const r = asm ("pshufb %[o], %[v]"
        : [v] "=x" (-> @Vector(16, u8)),
        : [_] "0" (v),
          [o] "x" (o),
    );
    return @bitCast(r);
}

inline fn loadArm(p: *const [16]u8) V {
    return @byteSwap(@as(V, @bitCast(p.*)));
}

// ── SHA-512 ─────────────────────────────────────────────────────────────────

/// FIPS 180-4, 4.2.3: the first 64 bits of the fractions of the cube roots of the first
/// eighty primes.
const k512 = [80]u64{
    0x428a2f98d728ae22, 0x7137449123ef65cd, 0xb5c0fbcfec4d3b2f, 0xe9b5dba58189dbbc,
    0x3956c25bf348b538, 0x59f111f1b605d019, 0x923f82a4af194f9b, 0xab1c5ed5da6d8118,
    0xd807aa98a3030242, 0x12835b0145706fbe, 0x243185be4ee4b28c, 0x550c7dc3d5ffb4e2,
    0x72be5d74f27b896f, 0x80deb1fe3b1696b1, 0x9bdc06a725c71235, 0xc19bf174cf692694,
    0xe49b69c19ef14ad2, 0xefbe4786384f25e3, 0x0fc19dc68b8cd5b5, 0x240ca1cc77ac9c65,
    0x2de92c6f592b0275, 0x4a7484aa6ea6e483, 0x5cb0a9dcbd41fbd4, 0x76f988da831153b5,
    0x983e5152ee66dfab, 0xa831c66d2db43210, 0xb00327c898fb213f, 0xbf597fc7beef0ee4,
    0xc6e00bf33da88fc2, 0xd5a79147930aa725, 0x06ca6351e003826f, 0x142929670a0e6e70,
    0x27b70a8546d22ffc, 0x2e1b21385c26c926, 0x4d2c6dfc5ac42aed, 0x53380d139d95b3df,
    0x650a73548baf63de, 0x766a0abb3c77b2a8, 0x81c2c92e47edaee6, 0x92722c851482353b,
    0xa2bfe8a14cf10364, 0xa81a664bbc423001, 0xc24b8b70d0f89791, 0xc76c51a30654be30,
    0xd192e819d6ef5218, 0xd69906245565a910, 0xf40e35855771202a, 0x106aa07032bbd1b8,
    0x19a4c116b8d2d0c8, 0x1e376c085141ab53, 0x2748774cdf8eeb99, 0x34b0bcb5e19b48a8,
    0x391c0cb3c5c95a63, 0x4ed8aa4ae3418acb, 0x5b9cca4f7763e373, 0x682e6ff3d6b2b8a3,
    0x748f82ee5defb2fc, 0x78a5636f43172f60, 0x84c87814a1f0ab72, 0x8cc702081a6439ec,
    0x90befffa23631e28, 0xa4506cebde82bde9, 0xbef9a3f7b2c67915, 0xc67178f2e372532b,
    0xca273eceea26619c, 0xd186b8c721c0c207, 0xeada7dd6cde0eb1e, 0xf57d4f7fee6ed178,
    0x06f067aa72176fba, 0x0a637dc5a2c898a6, 0x113f9804bef90dae, 0x1b710b35131c471b,
    0x28db77f523047d84, 0x32caab7b40c72493, 0x3c9ebe0a15c9bebc, 0x431d67c49c100d4c,
    0x4cc5d4becb3e42b6, 0x597f299cfc657e2a, 0x5fcb6fab3ad6faec, 0x6c44198c4a475817,
};

/// `b` holds whole blocks. Only called where the processor has the instructions.
fn sha512Blocks(s: *[8]u64, b: []const u8) void {
    if (arch != .aarch64) unreachable;
    var ab: W = s[0..2].*;
    var cd: W = s[2..4].*;
    var ef: W = s[4..6].*;
    var gh: W = s[6..8].*;
    var i: usize = 0;
    while (i < b.len) : (i += 128) {
        const start = [4]W{ ab, cd, ef, gh };
        // A ring of the last eight pairs of words.
        var w: [8]W = undefined;
        inline for (0..40) |g| {
            if (g < 8) w[g] = @byteSwap(@as(W, @bitCast(b[i + g * 16 ..][0..16].*))) else {
                w[g % 8] = asm (
                    \\.arch_extension sha3
                    \\sha512su0 %[a].2d, %[b].2d
                    \\sha512su1 %[a].2d, %[c].2d, %[d].2d
                    : [a] "=&w" (-> W),
                    : [_] "0" (w[g % 8]),
                      [b] "w" (w[(g + 1) % 8]),
                      [c] "w" (w[(g + 7) % 8]),
                      [d] "w" (middle(w[(g + 4) % 8], w[(g + 5) % 8])),
                );
            }
            // Two rounds; the instructions want the second word's sum first.
            const m = w[g % 8] +% @as(W, k512[g * 2 ..][0..2].*);
            const t = asm (
                \\.arch_extension sha3
                \\sha512h %[t:q], %[x:q], %[y].2d
                : [t] "=w" (-> W),
                : [_] "0" (gh +% W{ m[1], m[0] }),
                  [x] "w" (middle(ef, gh)),
                  [y] "w" (middle(cd, ef)),
            );
            gh = ef;
            ef = cd +% t;
            const next = asm (
                \\.arch_extension sha3
                \\sha512h2 %[t:q], %[c:q], %[a].2d
                : [t] "=w" (-> W),
                : [_] "0" (t),
                  [c] "w" (cd),
                  [a] "w" (ab),
            );
            cd = ab;
            ab = next;
        }
        ab +%= start[0];
        cd +%= start[1];
        ef +%= start[2];
        gh +%= start[3];
    }
    s.* = .{ ab[0], ab[1], cd[0], cd[1], ef[0], ef[1], gh[0], gh[1] };
}

/// The second word of `a` and the first of `b`.
inline fn middle(a: W, b: W) W {
    return .{ a[1], b[0] };
}

// ── SHA-1 ───────────────────────────────────────────────────────────────────

const k1 = [4]u32{ 0x5a827999, 0x6ed9eba1, 0x8f1bbcdc, 0xca62c1d6 };

fn sha1Blocks(s: *[5]u32, b: []const u8) void {
    switch (arch) {
        .x86_64 => {
            var abcd: V = .{ s[3], s[2], s[1], s[0] };
            var e0: V = .{ 0, 0, 0, s[4] };
            var i: usize = 0;
            while (i < b.len) : (i += 64) {
                const abcd0 = abcd;
                var before = abcd;
                var w: [4]V = undefined;
                inline for (0..20) |g| {
                    if (g < 4) {
                        w[g] = loadX86(b[i + g * 16 ..][0..16], swap_all);
                    } else {
                        const old = asm ("sha1msg1 %[b], %[a]"
                            : [a] "=x" (-> V),
                            : [_] "0" (w[g % 4]),
                              [b] "x" (w[(g + 1) % 4]),
                        );
                        w[g % 4] = asm ("sha1msg2 %[b], %[a]"
                            : [a] "=x" (-> V),
                            : [_] "0" (old ^ w[(g + 2) % 4]),
                              [b] "x" (w[(g + 3) % 4]),
                        );
                    }
                    const e = if (g == 0) e0 +% w[0] else nextE(before, w[g % 4]);
                    before = abcd;
                    abcd = asm ("sha1rnds4 %[f], %[e], %[a]"
                        : [a] "=x" (-> V),
                        : [_] "0" (abcd),
                          [e] "x" (e),
                          [f] "i" (@as(u8, g / 5)),
                    );
                }
                e0 = nextE(before, e0);
                abcd +%= abcd0;
            }
            s.* = .{ abcd[3], abcd[2], abcd[1], abcd[0], e0[3] };
        },
        .aarch64 => {
            var abcd: V = s[0..4].*;
            var e: V = .{ s[4], 0, 0, 0 };
            var i: usize = 0;
            while (i < b.len) : (i += 64) {
                const abcd0 = abcd;
                const e0 = e;
                var w: [4]V = undefined;
                inline for (0..20) |g| {
                    if (g < 4) w[g] = loadArm(b[i + g * 16 ..][0..16]) else {
                        w[g % 4] = asm (
                            \\.arch_extension sha2
                            \\sha1su0 %[a].4s, %[b].4s, %[c].4s
                            \\sha1su1 %[a].4s, %[d].4s
                            : [a] "=&w" (-> V),
                            : [_] "0" (w[g % 4]),
                              [b] "w" (w[(g + 1) % 4]),
                              [c] "w" (w[(g + 2) % 4]),
                              [d] "w" (w[(g + 3) % 4]),
                        );
                    }
                    const m = w[g % 4] +% @as(V, @splat(k1[g / 5]));
                    const next = asm (
                        \\.arch_extension sha2
                        \\sha1h %[o:s], %[a:s]
                        : [o] "=w" (-> V),
                        : [a] "w" (abcd),
                    );
                    abcd = asm (".arch_extension sha2\n" ++ switch (g / 5) {
                            0 => "sha1c",
                            2 => "sha1m",
                            else => "sha1p",
                        } ++ " %[a:q], %[e:s], %[m].4s"
                        : [a] "=w" (-> V),
                        : [_] "0" (abcd),
                          [e] "w" (e),
                          [m] "w" (m),
                    );
                    e = next;
                }
                abcd +%= abcd0;
                e = .{ e[0] +% e0[0], 0, 0, 0 };
            }
            s[0..4].* = abcd;
            s[4] = e[0];
        },
        else => unreachable,
    }
}

inline fn nextE(a: V, w: V) V {
    return asm ("sha1nexte %[w], %[a]"
        : [a] "=x" (-> V),
        : [_] "0" (a),
          [w] "x" (w),
    );
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "the processor's instructions agree with the plain versions" {
    // Published vectors are tested in hash.zig, which uses these. Here: random data,
    // lengths, alignments and pieces, the fast way and the plain way.
    var prng: std.Random.DefaultPrng = .init(0x5ea1);
    const r = prng.random();
    var data: [5000]u8 = undefined;
    r.bytes(&data);
    const kinds = .{ .{ Sha1, plain.Sha1, "sha1" }, .{ Sha224, plain.sha2.Sha224, "sha256" }, .{ Sha256, plain.sha2.Sha256, "sha256" }, .{ Sha384, plain.sha2.Sha384, "sha512" }, .{ Sha512, plain.sha2.Sha512, "sha512" } };
    inline for (kinds) |k| {
        const rounds: usize = if (@field(have(), k[2])) 3000 else 0;
        for (0..rounds) |round| {
            const start = r.uintLessThan(usize, 64);
            // Every length near the block limits, then any.
            const len = if (round < 400) round else r.uintLessThan(usize, data.len - 64);
            const b = data[start..][0..len];
            var fast: k[0] = .{ .fast = .{} };
            var i: usize = 0;
            while (i < b.len) {
                const n = @min(b.len - i, 1 + r.uintLessThan(usize, if (round % 2 == 0) 5000 else 100));
                fast.update(b[i..][0..n]);
                i += n;
            }
            var got: [k[0].digest_length]u8 = undefined;
            fast.final(&got);
            var want: [k[0].digest_length]u8 = undefined;
            k[1].hash(b, &want, .{});
            try std.testing.expectEqualSlices(u8, &want, &got);
        }
    }
}

test "without the instructions the plain versions do the work" {
    const saved = known;
    defer known = saved;
    known = .{};
    var h: Sha256 = .init(.{});
    try std.testing.expect(h == .plain);
    h.update("abc");
    var got: [32]u8 = undefined;
    h.final(&got);
    // FIPS 180-4 example
    var want: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
    try std.testing.expectEqualSlices(u8, &want, &got);

    var h5: Sha512 = .init(.{});
    try std.testing.expect(h5 == .plain);
    h5.update("abc");
    var got5: [64]u8 = undefined;
    h5.final(&got5);
    var want5: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want5, "ddaf35a193617abacc417349ae20413112e6fa4e89a97ea20a9eeee64b55d39a" ++
        "2192992a274fc1a836ba3c23a3feebbd454d4423643ce80e2a9ac94fa54ca49f");
    try std.testing.expectEqualSlices(u8, &want5, &got5);
}
