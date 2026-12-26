//! What the operations leave on the stack. Each runs on a painted stack that is then read.

const std = @import("std");
const kem = @import("ml_kem_api.zig");
const dsa = @import("ml_dsa.zig");
const hybrid = @import("hybrid.zig");
const ntt = @import("ml_kem.zig");
const t = std.testing;

const size = 1 << 20;
const paint_byte = 0x5a;
var copy: [size]u8 = undefined;

noinline fn paint() void {
    @setRuntimeSafety(false);
    var stack: [size]u8 = undefined;
    for (&stack) |*b| @as(*volatile u8, b).* = paint_byte;
}

noinline fn look() void {
    @setRuntimeSafety(false);
    var stack: [size]u8 = undefined;
    for (&stack, &copy) |*b, *c| c.* = @as(*volatile u8, b).*;
}

/// How far down the stack was used, and how far down anything but zeros is left.
fn depths() struct { used: usize, left: usize } {
    const used = std.mem.indexOfNone(u8, &copy, &.{paint_byte}) orelse size;
    const left = std.mem.indexOfNone(u8, &copy, &.{ paint_byte, 0 }) orelse size;
    return .{ .used = size - used, .left = size - left };
}

/// Runs `f` and looks for any 16 bytes of the secrets. A result that a Zig function returns is
/// for its caller to wipe; the C ABI writes results only where it is told.
fn expectNone(name: []const u8, comptime f: anytype, secrets: []const []const u8) !void {
    paint();
    f();
    look();
    const d = depths();
    if (std.c.getenv("WIPE_DEPTHS") != null) std.debug.print("{s}: used {d}, left {d}\n", .{ name, d.used, d.left });
    var found: usize = 0;
    for (secrets, 0..) |s, n| {
        var i: usize = 0;
        while (i + 16 <= s.len) : (i += 16) if (std.mem.indexOf(u8, &copy, s[i..][0..16])) |at| {
            std.debug.print("{s}: secret {d} from byte {d} is {d} bytes down\n", .{ name, n, i, size - at });
            found += 1;
            break;
        };
    }
    if (found > 0) failed = true;
}

var failed = false;

const d_seed = seed(1);
const z_seed = seed(2);
const m_seed = seed(3);
const x_seed = seed(4);
const e_seed = seed(5);
const rnd_seed = seed(6);

fn seed(comptime n: u8) [32]u8 {
    var s: [32]u8 = undefined;
    for (&s, 0..) |*b, i| b.* = @truncate((i + 1) * (2 * @as(usize, n) + 1) * 37 + n);
    return s;
}

// The inputs and results stand here and not on the stack.
var kp: kem.KeyPair768 = undefined;
var enc: kem.EncapsResult768 = undefined;
var secret: [32]u8 = undefined;
var sk: dsa.KeyPair = undefined;
var sig: dsa.Signature = undefined;
var hk: hybrid.HybridKeyPair = undefined;
var he: hybrid.HybridEncapsResult = undefined;

const abi = struct {
    extern fn qv_mlkem768_keygen(*kem.KeyPair768) c_int;
    extern fn qv_mlkem768_encaps(*const kem.EncapsulationKey768, *kem.EncapsResult768) c_int;
    extern fn qv_mlkem768_decaps(*const kem.DecapsulationKey768, *const kem.Ciphertext768, *[32]u8) c_int;
    extern fn qv_mldsa65_keygen(*dsa.KeyPair, ?*const [32]u8) c_int;
    extern fn qv_hybrid_keygen(*hybrid.HybridKeyPair) c_int;
    extern fn qv_hybrid_encaps_v2(*const [1216]u8, *hybrid.HybridEncapsResult) c_int;
    extern fn qv_hybrid_decaps_v2(*const [2432]u8, *const [1120]u8, *[32]u8) c_int;
};

const Runs = struct {
    noinline fn cKemKeys() void {
        std.debug.assert(abi.qv_mlkem768_keygen(&kp) == 0);
    }
    noinline fn cKemEncaps() void {
        std.debug.assert(abi.qv_mlkem768_encaps(&kp.ek, &enc) == 0);
    }
    noinline fn cKemDecaps() void {
        std.debug.assert(abi.qv_mlkem768_decaps(&kp.dk, &enc.c, &secret) == 0);
    }
    noinline fn cDsaKeys() void {
        std.debug.assert(abi.qv_mldsa65_keygen(&sk, null) == 0);
    }
    noinline fn cHybridKeys() void {
        std.debug.assert(abi.qv_hybrid_keygen(&hk) == 0);
    }
    noinline fn cHybridEncaps() void {
        std.debug.assert(abi.qv_hybrid_encaps_v2(&hk.ek, &he) == 0);
    }
    noinline fn cHybridDecaps() void {
        std.debug.assert(abi.qv_hybrid_decaps_v2(&hk.dk, &he.ct, &secret) == 0);
    }
    noinline fn kemKeys() void {
        kp = kem.keyGenInternal768(&d_seed, &z_seed) catch unreachable;
    }
    noinline fn kemEncaps() void {
        enc = kem.encapsInternal768(&kp.ek, &m_seed) catch unreachable;
    }
    noinline fn kemDecaps() void {
        secret = kem.decaps768(&kp.dk, &enc.c);
    }
    noinline fn kemDecapsChecked() void {
        secret = kem.decaps768Checked(&kp.dk, &enc.c) catch unreachable;
    }
    noinline fn dsaKeys() void {
        sk = dsa.keyGen(&d_seed) catch unreachable;
    }
    noinline fn dsaSign() void {
        sig = dsa.signInternalWithRnd(&sk.sk, "message", &rnd_seed) catch unreachable;
    }
    noinline fn dsaSignContext() void {
        sig = dsa.signWithContextRnd(&sk.sk, "message", "context", &rnd_seed) catch unreachable;
    }
    noinline fn hybridKeys() void {
        hk = hybrid.keyGenDeterministic(&d_seed, &z_seed, &x_seed) catch unreachable;
    }
    noinline fn hybridEncaps() void {
        he = hybrid.encapsDeterministic(&hk.ek, .v2, &m_seed, &e_seed) catch unreachable;
    }
    noinline fn hybridDecaps() void {
        secret = hybrid.decapsV2(&hk.dk, &he.ct);
    }
};

test "nothing secret stays on the stack" {
    Runs.kemKeys();
    Runs.kemEncaps();
    const g = ntt.hashG(&(d_seed ++ [_]u8{3}));
    var s_hat: [3][256]i16 = undefined;
    for (&s_hat, 0..) |*p, i| ntt.byteDecode(12, kp.dk.data[i * 384 ..][0..384], p);
    const s0 = std.mem.sliceAsBytes(&s_hat);
    const h = ntt.hashH(&kp.ek.data);
    const r = ntt.hashG(&(m_seed ++ h)).b;

    try expectNone("ML-KEM keys", Runs.kemKeys, &.{ &d_seed, &g.b, s0 });
    try expectNone("ML-KEM encaps", Runs.kemEncaps, &.{ &m_seed, &r });
    try expectNone("ML-KEM decaps", Runs.kemDecaps, &.{ &m_seed, &r, s0, &z_seed, kp.dk.data[0..1152] });
    try expectNone("ML-KEM decaps, checked", Runs.kemDecapsChecked, &.{ &m_seed, &r, s0, &z_seed, kp.dk.data[0..1152] });

    Runs.dsaKeys();
    var expanded: [128]u8 = undefined;
    std.crypto.hash.sha3.Shake256.hash(&(d_seed ++ [_]u8{ 6, 5 }), &expanded, .{});
    var small: [11][256]i32 = undefined;
    for (sk.sk.data[128..][0 .. 11 * 128], 0..) |b, i| {
        small[i / 128][i % 128 * 2] = 4 - @as(i32, b & 15);
        small[i / 128][i % 128 * 2 + 1] = 4 - @as(i32, b >> 4);
    }
    const all = [_][]const u8{ &d_seed, expanded[32..96], expanded[96..128], sk.sk.data[128..], std.mem.sliceAsBytes(&small), &rnd_seed };
    try expectNone("ML-DSA keys", Runs.dsaKeys, &.{ &d_seed, expanded[32..96], std.mem.sliceAsBytes(&small) });
    try expectNone("ML-DSA sign", Runs.dsaSign, &all);
    try expectNone("ML-DSA sign, context", Runs.dsaSignContext, &all);

    Runs.hybridKeys();
    Runs.hybridEncaps();
    const ss_x = try std.crypto.dh.X25519.scalarmult(x_seed, he.ct[1088..].*);
    try expectNone("hybrid keys", Runs.hybridKeys, &.{ &d_seed, &g.b, s0 });
    try expectNone("hybrid encaps", Runs.hybridEncaps, &.{ &m_seed, &e_seed, &ss_x, &enc.K });
    try expectNone("hybrid decaps", Runs.hybridDecaps, &.{ &m_seed, &x_seed, &ss_x, &enc.K, s0, &z_seed });

    // Through the C ABI, whose results are known only afterwards.
    _ = @import("quantum_vault_ffi.zig");
    try expectNone("C: ML-KEM keys", Runs.cKemKeys, &.{ kp.dk.data[0..1152], kp.dk.data[2368..] });
    try expectNone("C: ML-KEM encaps", Runs.cKemEncaps, &.{&enc.K});
    try expectNone("C: ML-KEM decaps", Runs.cKemDecaps, &.{ &enc.K, kp.dk.data[0..1152], kp.dk.data[2368..] });
    try expectNone("C: ML-DSA keys", Runs.cDsaKeys, &.{ sk.sk.data[32..64], sk.sk.data[128..] });
    try expectNone("C: hybrid keys", Runs.cHybridKeys, &.{ hk.dk[0..1152], hk.dk[2368..] });
    try expectNone("C: hybrid encaps", Runs.cHybridEncaps, &.{&he.K});
    try expectNone("C: hybrid decaps", Runs.cHybridDecaps, &.{ &he.K, hk.dk[0..1152], hk.dk[2368..] });
    try t.expect(!failed);
}
