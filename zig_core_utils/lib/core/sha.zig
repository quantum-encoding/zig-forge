//! SHA-1, SHA-224 and SHA-256 with the processor's own instructions where it has
//! them, found out at run time, else with Zig's plain versions.
//!
//! The programs are built for the oldest processor of an architecture, so these
//! instructions are written out here instead of left to the compiler.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const plain = std.crypto.hash;
const V = @Vector(4, u32);
const arch = builtin.cpu.arch;

// ── What the processor can do ───────────────────────────────────────────────

const Have = struct { sha1: bool = false, sha256: bool = false };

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
            // Every arm64 Mac has them. Linux tells in AT_HWCAP; without that, no.
            if (!sys.is_linux) break :a .{ .sha1 = true, .sha256 = true };
            const hwcap = std.os.linux.getauxval(16);
            break :a .{ .sha1 = hwcap >> 5 & 1 != 0, .sha256 = hwcap >> 6 & 1 != 0 };
        },
        else => .{},
    };
    known = k;
    return k;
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

pub const Sha1 = Hash(plain.Sha1, 5, .{ 0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0 }, "sha1", sha1Blocks);
pub const Sha224 = Hash(plain.sha2.Sha224, 8, .{
    0xc1059ed8, 0x367cd507, 0x3070dd17, 0xf70e5939, 0xffc00b31, 0x68581511, 0x64f98fa7, 0xbefa4fa4,
}, "sha256", sha256Blocks);
pub const Sha256 = Hash(plain.sha2.Sha256, 8, .{
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
}, "sha256", sha256Blocks);

fn Hash(
    comptime Plain: type,
    comptime words: usize,
    comptime iv: [words]u32,
    comptime feature: []const u8,
    comptime blocks: fn (*[words]u32, []const u8) void,
) type {
    return union(enum) {
        const Self = @This();
        pub const digest_length = Plain.digest_length;
        pub const Options = struct {};

        plain: Plain,
        fast: Fast,

        const Fast = struct {
            s: [words]u32 = iv,
            buf: [64]u8 = undefined,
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
                const n = @min(64 - d.fill, b.len);
                @memcpy(d.buf[d.fill..][0..n], b[0..n]);
                d.fill += n;
                b = b[n..];
                if (d.fill < 64) return;
                blocks(&d.s, &d.buf);
                d.fill = 0;
            }
            const whole = b.len & ~@as(usize, 63);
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
            if (d.fill >= 56) {
                blocks(&d.s, &d.buf);
                @memset(&d.buf, 0);
            }
            std.mem.writeInt(u64, d.buf[56..64], d.len *% 8, .big);
            blocks(&d.s, &d.buf);
            for (d.s[0 .. digest_length / 4], 0..) |v, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], v, .big);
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
    const kinds = .{ .{ Sha1, plain.Sha1, "sha1" }, .{ Sha224, plain.sha2.Sha224, "sha256" }, .{ Sha256, plain.sha2.Sha256, "sha256" } };
    inline for (kinds) |k| {
        const rounds: usize = if (@field(have(), k[2])) 3000 else 0;
        for (0..rounds) |round| {
            const start = r.uintLessThan(usize, 64);
            // Every length near the block limits, then any.
            const len = if (round < 200) round else r.uintLessThan(usize, data.len - 64);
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
}
