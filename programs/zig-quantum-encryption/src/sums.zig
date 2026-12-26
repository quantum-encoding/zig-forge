//! Accumulated tests: inputs from one SHAKE128, results into another, and what comes out of
//! that at the end is known. Those of ML-DSA are in https://github.com/C2SP/CCTV, those of ML-KEM
//! in Go's crypto/mlkem/mlkem_test.go (CCTV has them for the draft of FIPS 203 only). And single cases of CCTV and Wycheproof.

const std = @import("std");
const kem = @import("ml_kem_api.zig");
const dsa = @import("ml_dsa.zig");
const Shake128 = std.crypto.hash.sha3.Shake128;

pub fn kemSum(n: usize) ![32]u8 {
    var in: Shake128 = .init(.{});
    var out: Shake128 = .init(.{});
    for (0..n) |_| {
        var d: [32]u8 = undefined;
        var z: [32]u8 = undefined;
        var m: [32]u8 = undefined;
        var other: kem.Ciphertext768 = undefined;
        for ([_][]u8{ &d, &z, &m, &other.data }) |b| in.squeeze(b);
        const kp = try kem.keyGenInternal768(&d, &z);
        const e = try kem.encapsInternal768(&kp.ek, &m);
        const k = kem.decaps768(&kp.dk, &e.c);
        for ([_][]const u8{ &kp.ek.data, &e.c.data, &k, &kem.decaps768(&kp.dk, &other) }) |b| out.update(b);
        if (!std.mem.eql(u8, &k, &e.K)) return @splat(0);
    }
    return sum(&out);
}

pub fn dsaSum(n: usize) ![32]u8 {
    var in: Shake128 = .init(.{});
    var out: Shake128 = .init(.{});
    for (0..n) |_| {
        var seed: [32]u8 = undefined;
        in.squeeze(&seed);
        const kp = try dsa.keyGen(&seed);
        const s = try dsa.signWithContext(&kp.sk, "", "", false);
        out.update(&kp.pk.data);
        out.update(&s.data);
        if (!dsa.verifyWithContext(&kp.pk, "", "", &s)) return @splat(0);
    }
    return sum(&out);
}

/// Every element of ML-DSA's field: centred, rounded, decomposed and with a hint.
pub fn fieldSum() ![32]u8 {
    var out: Shake128 = .init(.{});
    var r: i32 = 0;
    while (r < dsa.Q) : (r += 1) {
        const c = dsa.centerReduce(r);
        const p = dsa.power2Round(r);
        const other = decompose44(r);
        // The hint moves away from zero, round a circle of 44.
        const hinted = @mod(other.high + @as(i32, if (other.low > 0) 1 else -1), 44);
        const low = dsa.lowBits(r);
        var buf: [160]u8 = undefined;
        out.update(try std.fmt.bufPrint(&buf, "{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n{d}\n", .{
            c,         @abs(c),         p.r1,            @mod(p.r0, dsa.Q), other.high, hinted,
            other.low, @abs(other.low), dsa.highBits(r), dsa.useHint(1, r), low,        @abs(low),
        }));
    }
    return sum(&out);
}

/// The sum has the numbers of ML-DSA-44 as well, which has no code here.
fn decompose44(r: i32) struct { high: i32, low: i32 } {
    const width = (dsa.Q - 1) / 44;
    var low = @mod(r, width);
    if (low > width / 2) low -= width;
    if (r - low == dsa.Q - 1) return .{ .high = 0, .low = low - 1 };
    return .{ .high = @divExact(r - low, width), .low = low };
}

fn sum(out: *Shake128) [32]u8 {
    var s: [32]u8 = undefined;
    out.squeeze(&s);
    return s;
}

const testing = std.testing;

test "a hundred accumulated tests" {
    try testing.expectEqualStrings("1114b1b6699ed191734fa339376afa7e285c9e6acf6ff0177d346696ce564415", &std.fmt.bytesToHex(try kemSum(100), .lower));
    try testing.expectEqualStrings("8358a1843220194417cadbc2651295cd8fc65125b5a5c1a239a16dc8b57ca199", &std.fmt.bytesToHex(try dsaSum(100), .lower));
}

fn hex(comptime n: usize, text: []const u8) ![n]u8 {
    var b: [n]u8 = undefined;
    try testing.expectEqual(n, (try std.fmt.hexToBytes(&b, text)).len);
    return b;
}

fn field(text: []const u8, comptime name: []const u8) []const u8 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, name ++ " = ")) return l[name.len + 3 ..];
    unreachable;
}

test "a matrix that takes more of the XOF than usual" {
    const v = @embedFile("cctv_unluckysample");
    // Its seed is one for the draft, where the keys came from it in another way.
    const m = try hex(32, field(v, "m"));
    const ek: kem.EncapsulationKey768 = .{ .data = try hex(1184, field(v, "ek")) };
    const dk: kem.DecapsulationKey768 = .{ .data = try hex(2400, field(v, "dk")) };
    const e = try kem.encapsInternal768(&ek, &m);
    try testing.expectEqualSlices(u8, &try hex(1088, field(v, "c")), &e.c.data);
    try testing.expectEqualSlices(u8, &try hex(32, field(v, "K")), &e.K);
    try testing.expectEqualSlices(u8, &e.K, &(try kem.decaps768Checked(&dk, &e.c)));
}

test "a ciphertext that is right up to its first zero" {
    const v = @embedFile("cctv_strcmp");
    const dk: kem.DecapsulationKey768 = .{ .data = try hex(2400, field(v, "dk")) };
    const c: kem.Ciphertext768 = .{ .data = try hex(1088, field(v, "c")) };
    try testing.expectEqualSlices(u8, &try hex(32, field(v, "K")), &kem.decaps768(&dk, &c));
}

test "signatures at the limits: a hint too many, all the hints there may be, every rejection" {
    var cases = std.mem.tokenizeSequence(u8, @embedFile("wycheproof_mldsa65_sign"), "\n\n");
    var n: usize = 0;
    while (cases.next()) |v| : (n += 1) {
        const kp = try dsa.keyGen(&try hex(32, field(v, "seed")));
        var buf: [64]u8 = undefined;
        const msg = try std.fmt.hexToBytes(&buf, field(v, "msg"));
        const s = try dsa.signWithContext(&kp.sk, msg, "", false);
        try testing.expectEqualSlices(u8, &try hex(3309, field(v, "sig")), &s.data);
        try testing.expect(dsa.verifyWithContext(&kp.pk, msg, "", &s));
    }
    try testing.expectEqual(4, n);
}
