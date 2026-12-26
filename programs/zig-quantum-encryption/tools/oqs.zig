//! This library beside liboqs, with keys, ciphertexts and signatures right and damaged:
//!   oqs SECONDS SEED
//! Both get the same randomness, so that everything has to be the same to the byte. The numbers
//! at the end tell how much was compared, and how often a damaged one was refused.
//!
//! Where they may differ: a decapsulation key with a coefficient that is too large in its public
//! part, but with the right hash of it, is refused here only (FIPS 203 asks for the hash alone).
const std = @import("std");
const pq = @import("pq");
const kem = pq.kem;
const dsa = pq.dsa;
const hybrid = pq.hybrid;
const Sha3 = std.crypto.hash.sha3.Sha3_256;
const X25519 = std.crypto.dh.X25519;
extern fn OQS_KEM_ml_kem_768_keypair_derand(*[1184]u8, *[2400]u8, *const [64]u8) c_int;
extern fn OQS_KEM_ml_kem_768_encaps_derand(*[1088]u8, *[32]u8, *const [1184]u8, *const [32]u8) c_int;
extern fn OQS_KEM_ml_kem_768_decaps(*[32]u8, *const [1088]u8, *const [2400]u8) c_int;
extern fn OQS_SIG_ml_dsa_65_keypair(*[1952]u8, *[4032]u8) c_int;
extern fn OQS_SIG_ml_dsa_65_sign_with_ctx_str([*]u8, *usize, [*]const u8, usize, [*]const u8, usize, *const [4032]u8) c_int;
extern fn OQS_SIG_ml_dsa_65_verify_with_ctx_str([*]const u8, usize, [*]const u8, usize, [*]const u8, usize, *const [1952]u8) c_int;
extern fn OQS_randombytes_custom_algorithm(*const fn ([*]u8, usize) callconv(.c) void) void;
extern fn OQS_init() void;
var feed: [32]u8 = undefined;
fn give(p: [*]u8, n: usize) callconv(.c) void {
    if (n != 32) @panic("other length");
    @memcpy(p[0..32], &feed);
}
var c = std.EnumArray(enum { kem, ct_bad, ek_bad, ek_refused, dk_bad, dk_refused, dk_only_we, dsa, sk_bad, sk_err, sig_bad, sig_ok, pk_bad, hybrid }, u64).initFill(0);
fn bad(what: []const u8) noreturn {
    std.debug.print("DIFFERS: {s}\n", .{what});
    std.process.exit(1);
}
fn hurt(r: std.Random, b: []u8) void {
    switch (r.uintLessThan(u8, 6)) {
        0, 1, 2 => b[r.uintLessThan(usize, b.len)] ^= @as(u8, 1) << r.int(u3),
        3 => {
            const a = r.uintLessThan(usize, b.len);
            @memset(b[a..@min(b.len, a + 1 + r.uintLessThan(usize, 40))], if (r.boolean()) 0xff else 0);
        },
        4 => r.bytes(b[r.uintLessThan(usize, b.len)..]),
        else => {
            const a = r.uintLessThan(usize, b.len);
            const d = r.uintLessThan(usize, b.len);
            std.mem.swap(u8, &b[a], &b[d]);
        },
    }
}
/// Points that lead to zero, or are written in another way than the usual.
const points = [_][32]u8{
    @splat(0),
    [_]u8{1} ++ @as([31]u8, @splat(0)),
    [_]u8{0xec} ++ @as([30]u8, @splat(0xff)) ++ [_]u8{0x7f},
    [_]u8{0xed} ++ @as([30]u8, @splat(0xff)) ++ [_]u8{0x7f},
    @splat(0xff),
};

/// The hybrid from liboqs's ML-KEM and the standard library's X25519 and hashes.
fn hybridCase(r: std.Random) void {
    var seeds: [160]u8 = undefined;
    r.bytes(&seeds);
    const d = seeds[0..32];
    const z = seeds[32..64];
    const m = seeds[64..96];
    const x = seeds[96..128];
    const e = seeds[128..160];
    const kp = hybrid.keyGenDeterministic(d, z, x) catch bad("hybrid keys");
    var ek: [1184]u8 = undefined;
    var dk: [2400]u8 = undefined;
    if (OQS_KEM_ml_kem_768_keypair_derand(&ek, &dk, seeds[0..64]) != 0) bad("their keygen");
    const pk = hybrid.recoverPublicKey(x.*) catch bad("X25519 key");
    if (!std.mem.eql(u8, &kp.ek, &(ek ++ pk)) or !std.mem.eql(u8, &kp.dk, &(dk ++ x.*))) bad("hybrid keys");
    for ([_]hybrid.Version{ .v1, .v2 }) |v| {
        var to = kp.ek;
        switch (r.uintLessThan(u8, 4)) {
            0 => hurt(r, to[0..1184]),
            1 => to[1184..].* = points[r.uintLessThan(usize, points.len)],
            else => {},
        }
        var c1: [1088]u8 = undefined;
        var k: [32]u8 = undefined;
        const theirs = OQS_KEM_ml_kem_768_encaps_derand(&c1, &k, to[0..1184], m) == 0;
        const shared: ?[32]u8 = X25519.scalarmult(e.*, to[1184..].*) catch null;
        const eph = hybrid.recoverPublicKey(e.*) catch bad("X25519 key");
        if (hybrid.encapsDeterministic(&to, v, m, e)) |got| {
            if (!theirs or shared == null) bad("hybrid: a public key that must be refused");
            if (!std.mem.eql(u8, &got.ct, &(c1 ++ eph))) bad("hybrid ciphertext");
            if (!std.mem.eql(u8, &got.K, &combined(v, &k, &shared.?, &eph, to[1184..]))) bad("hybrid secret");
        } else |_| if (theirs and shared != null) bad("hybrid: a good public key is refused");

        var ct = (hybrid.encapsDeterministic(&kp.ek, v, m, e) catch bad("hybrid encaps")).ct;
        switch (r.uintLessThan(u8, 4)) {
            0 => hurt(r, ct[0..1088]),
            1 => hurt(r, ct[1088..]),
            2 => ct[1088..].* = points[r.uintLessThan(usize, points.len)],
            else => {},
        }
        if (OQS_KEM_ml_kem_768_decaps(&k, ct[0..1088], &dk) != 0) bad("their decaps");
        const s = X25519.scalarmult(x.*, ct[1088..].*) catch @as([32]u8, @splat(0));
        if (!std.mem.eql(u8, &hybrid.decapsVersioned(&kp.dk, &ct, v), &combined(v, &k, &s, ct[1088..], &pk))) bad("hybrid decaps");
        c.getPtr(.hybrid).* += 1;
    }
}

fn combined(v: hybrid.Version, ss_m: *const [32]u8, ss_x: *const [32]u8, ct_x: *const [32]u8, pk_x: *const [32]u8) [32]u8 {
    var out: [32]u8 = undefined;
    if (v == .v1) {
        Sha3.hash("HYBRID-ML-KEM-768-X25519-v1" ++ ss_m ++ ss_x, &out, .{});
        return out;
    }
    const Hmac = std.crypto.auth.hmac.Hmac(Sha3);
    var prk: [32]u8 = undefined;
    Hmac.create(&prk, ss_m ++ ss_x ++ ct_x ++ pk_x, &@as([32]u8, @splat(0)));
    Hmac.create(&out, "HYBRID-ML-KEM-768-X25519-v2\x01", &prk);
    return out;
}

fn now() i64 {
    var t: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &t);
    return t.sec;
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const end = now() + try std.fmt.parseInt(i64, args[1], 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, args[2], 10));
    const r = prng.random();
    OQS_init();
    OQS_randombytes_custom_algorithm(give);
    while (now() < end) {
        { // ML-KEM
            var dz: [64]u8 = undefined;
            var m: [32]u8 = undefined;
            r.bytes(&dz);
            r.bytes(&m);
            if (r.uintLessThan(u8, 16) == 0) @memset(&dz, if (r.boolean()) 0 else 0xff);
            var ek: [1184]u8 = undefined;
            var dk: [2400]u8 = undefined;
            var ct: [1088]u8 = undefined;
            var k: [32]u8 = undefined;
            if (OQS_KEM_ml_kem_768_keypair_derand(&ek, &dk, &dz) != 0) bad("their keygen");
            const kp = try kem.keyGenInternal768(dz[0..32], dz[32..]);
            if (!std.mem.eql(u8, &ek, &kp.ek.data) or !std.mem.eql(u8, &dk, &kp.dk.data)) bad("kem keys");
            if (OQS_KEM_ml_kem_768_encaps_derand(&ct, &k, &ek, &m) != 0) bad("their encaps");
            const e = try kem.encapsInternal768(&kp.ek, &m);
            if (!std.mem.eql(u8, &ct, &e.c.data) or !std.mem.eql(u8, &k, &e.K)) bad("encaps");
            if (!std.mem.eql(u8, &k, &try kem.decaps768Checked(&kp.dk, &e.c))) bad("decaps");
            c.getPtr(.kem).* += 1;
            for (0..6) |i| {
                var x = e.c;
                if (i == 5) r.bytes(&x.data) else hurt(r, &x.data);
                if (OQS_KEM_ml_kem_768_decaps(&k, &x.data, &dk) != 0) bad("their decaps");
                if (!std.mem.eql(u8, &k, &try kem.decaps768Checked(&kp.dk, &x))) bad("decaps of a damaged ciphertext");
                c.getPtr(.ct_bad).* += 1;
            }
            for (0..4) |_| {
                var x = kp.ek;
                hurt(r, &x.data);
                const theirs = OQS_KEM_ml_kem_768_encaps_derand(&ct, &k, &x.data, &m) == 0;
                c.getPtr(.ek_bad).* += 1;
                if (kem.encapsInternal768(&x, &m)) |y| {
                    if (!theirs) bad("ek taken here only");
                    if (!std.mem.eql(u8, &ct, &y.c.data) or !std.mem.eql(u8, &k, &y.K)) bad("encaps to a damaged key");
                } else |_| {
                    if (theirs) bad("ek refused here only");
                    c.getPtr(.ek_refused).* += 1;
                }
            }
            for (0..4) |i| {
                var x = kp.dk;
                if (i < 2) hurt(r, x.data[0..1152]) else hurt(r, &x.data);
                if (i == 3) Sha3.hash(x.data[1152..2336], x.data[2336..2368], .{});
                const theirs = OQS_KEM_ml_kem_768_decaps(&k, &e.c.data, &x.data) == 0;
                c.getPtr(.dk_bad).* += 1;
                if (kem.decaps768Checked(&x, &e.c)) |y| {
                    if (!theirs) bad("dk taken here only");
                    if (!std.mem.eql(u8, &k, &y)) bad("decaps with a damaged key");
                } else |_| {
                    if (theirs) {
                        if (i != 3) bad("dk refused here only");
                        c.getPtr(.dk_only_we).* += 1;
                    }
                    c.getPtr(.dk_refused).* += 1;
                }
            }
        }
        hybridCase(r);
        { // ML-DSA
            r.bytes(&feed);
            var pk: [1952]u8 = undefined;
            var sk: [4032]u8 = undefined;
            var sig: [3309]u8 = undefined;
            var n: usize = 0;
            if (OQS_SIG_ml_dsa_65_keypair(&pk, &sk) != 0) bad("their dsa keygen");
            const kp = try dsa.keyGen(&feed);
            if (!std.mem.eql(u8, &pk, &kp.pk.data) or !std.mem.eql(u8, &sk, &kp.sk.data)) bad("dsa keys");
            var buf: [2000]u8 = undefined;
            const msg = buf[0..r.uintAtMost(usize, buf.len)];
            r.bytes(msg);
            var cb: [255]u8 = undefined;
            const ctx = cb[0..if (r.boolean()) 0 else r.uintAtMost(usize, 255)];
            r.bytes(ctx);
            for (0..3) |_| {
                r.bytes(&feed);
                if (OQS_SIG_ml_dsa_65_sign_with_ctx_str(&sig, &n, msg.ptr, msg.len, ctx.ptr, ctx.len, &sk) != 0) bad("their sign");
                const s = try dsa.signWithContextRnd(&kp.sk, msg, ctx, &feed);
                if (!std.mem.eql(u8, &sig, &s.data)) bad("signature");
                if (!dsa.verifyWithContext(&kp.pk, msg, ctx, &s)) bad("verify");
                c.getPtr(.dsa).* += 1;
                for (0..6) |i| {
                    var x = s;
                    switch (i) {
                        0 => hurt(r, &x.data),
                        1 => hurt(r, x.data[48..][0..3200]),
                        2, 3 => hurt(r, x.data[3248..]),
                        4 => {
                            const a = 3248 + r.uintLessThan(usize, 61);
                            x.data[a] +%= if (r.boolean()) 1 else 255;
                        },
                        else => {
                            const a = 3248 + r.uintLessThan(usize, 54);
                            std.mem.swap(u8, &x.data[a], &x.data[a + 1]);
                        },
                    }
                    const theirs = OQS_SIG_ml_dsa_65_verify_with_ctx_str(msg.ptr, msg.len, &x.data, 3309, ctx.ptr, ctx.len, &pk) == 0;
                    if (theirs != dsa.verifyWithContext(&kp.pk, msg, ctx, &x)) bad("verdict on a damaged signature");
                    c.getPtr(.sig_bad).* += 1;
                    if (theirs) c.getPtr(.sig_ok).* += 1;
                }
                var p = kp.pk;
                hurt(r, &p.data);
                if ((OQS_SIG_ml_dsa_65_verify_with_ctx_str(msg.ptr, msg.len, &s.data, 3309, ctx.ptr, ctx.len, &p.data) == 0) != dsa.verifyWithContext(&p, msg, ctx, &s)) bad("verdict with a damaged key");
                c.getPtr(.pk_bad).* += 1;
            }
            var x = kp.sk;
            hurt(r, &x.data);
            const theirs = OQS_SIG_ml_dsa_65_sign_with_ctx_str(&sig, &n, msg.ptr, msg.len, ctx.ptr, ctx.len, &x.data) == 0;
            c.getPtr(.sk_bad).* += 1;
            if (dsa.signWithContextRnd(&x, msg, ctx, &feed)) |s| {
                if (theirs and !std.mem.eql(u8, &sig, &s.data)) bad("signature with a damaged key");
                if (!theirs) c.getPtr(.sk_err).* += 1;
            } else |_| c.getPtr(.sk_err).* += 1;
        }
    }
    var it = c.iterator();
    while (it.next()) |e| std.debug.print("{s} {d}  ", .{ @tagName(e.key), e.value.* });
    std.debug.print("\n", .{});
}
