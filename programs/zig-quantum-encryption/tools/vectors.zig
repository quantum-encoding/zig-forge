//! Vectors of others that are too large to be kept here: vectors FILE...
//!   *.json         Wycheproof, testvectors_v1/ml{kem_768,dsa_65}_*.json
//!   *modulus*      CCTV's ML-KEM/modulus/ML-KEM-768.txt, unpacked
//!   accumulated    the sums of src/sums.zig over 10,000 tests and over ML-DSA's field;
//!                  `million` has a million of ML-KEM
//! What has no function here (ML-DSA with mu from outside) is counted as skipped.

const std = @import("std");
const pq = @import("pq");
const kem = pq.kem;
const dsa = pq.dsa;
const Value = std.json.Value;

const Tally = struct { right: usize = 0, wrong: usize = 0, skipped: usize = 0 };

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var wrong: usize = 0;
    for (args[1..]) |name| {
        var t: Tally = .{};
        if (std.mem.eql(u8, name, "accumulated")) {
            t = try accumulated(10_000);
        } else if (std.mem.eql(u8, name, "million")) {
            t = try million();
        } else {
            const text = try std.Io.Dir.cwd().readFileAlloc(init.io, name, a, .limited(1 << 26));
            if (std.mem.endsWith(u8, name, ".json")) {
                const root = try std.json.parseFromSliceLeaky(Value, a, text, .{});
                for (root.object.get("testGroups").?.array.items) |g| for (g.object.get("tests").?.array.items) |x| {
                    const right = one(a, g, x) catch |e| {
                        if (e != error.Skipped) return e;
                        t.skipped += 1;
                        continue;
                    };
                    if (right) t.right += 1 else {
                        t.wrong += 1;
                        std.debug.print("WRONG: {s} {d}\n", .{ std.fs.path.basename(name), x.object.get("tcId").?.integer });
                    }
                };
            } else {
                var lines = std.mem.tokenizeScalar(u8, text, '\n');
                while (lines.next()) |line| {
                    var ek: kem.EncapsulationKey768 = undefined;
                    _ = try std.fmt.hexToBytes(&ek.data, line);
                    if (kem.encaps768(&ek)) |_| t.wrong += 1 else |_| t.right += 1;
                }
            }
        }
        std.debug.print("{s}: {d} right, {d} wrong, {d} skipped\n", .{ std.fs.path.basename(name), t.right, t.wrong, t.skipped });
        wrong += t.wrong;
    }
    if (wrong > 0) std.process.exit(1);
}

fn bytes(a: std.mem.Allocator, from: Value, name: []const u8) !?[]u8 {
    const h = (from.object.get(name) orelse return null).string;
    const b = try a.alloc(u8, h.len / 2);
    return try std.fmt.hexToBytes(b, h);
}

/// The key or ciphertext, unless it has another length than the type.
fn as(comptime T: type, b: []const u8) ?T {
    var x: T = undefined;
    if (b.len != x.data.len) return null;
    @memcpy(&x.data, b);
    return x;
}

fn one(a: std.mem.Allocator, g: Value, x: Value) !bool {
    const kind = g.object.get("type").?.string;
    const valid = std.mem.eql(u8, x.object.get("result").?.string, "valid");
    const eql = std.mem.eql;
    if (eql(u8, kind, "MLKEMKeyGen")) {
        const seed = (try bytes(a, x, "seed")).?;
        const kp = try kem.keyGenInternal768(seed[0..32], seed[32..64]);
        return eql(u8, &kp.ek.data, (try bytes(a, x, "ek")).?) and eql(u8, &kp.dk.data, (try bytes(a, x, "dk")).?);
    }
    if (eql(u8, kind, "MLKEMEncapsTest")) {
        const ek = as(kem.EncapsulationKey768, (try bytes(a, x, "ek")).?) orelse return !valid;
        const m = (try bytes(a, x, "m")).?;
        const e = kem.encapsInternal768(&ek, m[0..32]) catch return !valid;
        return valid and eql(u8, &e.c.data, (try bytes(a, x, "c")).?) and eql(u8, &e.K, (try bytes(a, x, "K")).?);
    }
    if (eql(u8, kind, "MLKEMDecapsValidationTest") or eql(u8, kind, "MLKEMTest")) {
        const dk = if (try bytes(a, x, "seed")) |seed| dk: {
            if (seed.len != 64) return !valid;
            const kp = try kem.keyGenInternal768(seed[0..32], seed[32..64]);
            if (try bytes(a, x, "ek")) |ek| if (!eql(u8, &kp.ek.data, ek)) return false;
            break :dk kp.dk;
        } else as(kem.DecapsulationKey768, (try bytes(a, x, "dk")).?) orelse return !valid;
        const c = as(kem.Ciphertext768, (try bytes(a, x, "c")).?) orelse return !valid;
        const k = kem.decaps768Checked(&dk, &c) catch return !valid;
        return valid and eql(u8, &k, (try bytes(a, x, "K")).?);
    }
    const msg = try bytes(a, x, "msg") orelse return error.Skipped;
    const ctx = try bytes(a, x, "ctx") orelse &.{};
    const want = (try bytes(a, x, "sig")).?;
    if (eql(u8, kind, "MlDsaVerify")) {
        const pk = as(dsa.PublicKey, (try bytes(a, g, "publicKey")).?) orelse return !valid;
        const sig = as(dsa.Signature, want) orelse return !valid;
        return dsa.verifyWithContext(&pk, msg, ctx, &sig) == valid;
    }
    if (!eql(u8, kind, "MlDsaSign")) return error.Skipped;
    const sk = if (try bytes(a, g, "privateSeed")) |seed| sk: {
        if (seed.len != 32) return !valid;
        const kp = try dsa.keyGen(seed[0..32]);
        if (try bytes(a, g, "publicKey")) |pk| if (!eql(u8, &kp.pk.data, pk)) return false;
        break :sk kp.sk;
    } else as(dsa.SecretKey, (try bytes(a, g, "privateKey")).?) orelse return !valid;
    const rnd = try bytes(a, x, "rnd") orelse try a.dupe(u8, &@as([32]u8, @splat(0)));
    const sig = dsa.signWithContextRnd(&sk, msg, ctx, rnd[0..32]) catch return !valid;
    return valid and eql(u8, &sig.data, want);
}

fn accumulated(n: usize) !Tally {
    var t: Tally = .{};
    check(&t, "ML-KEM", &try pq.sums.kemSum(n), "8a518cc63da366322a8e7a818c7a0d63483cb3528d34a4cf42f35d5ad73f22fc");
    check(&t, "ML-DSA", &try pq.sums.dsaSum(n), "5ff5e196f0b830c3b10a9eb5358e7c98a3a20136cb677f3ae3b90175c3ace329");
    check(&t, "ML-DSA's field", &try pq.sums.fieldSum(), "f930663417278156ab05d940294a77210a809c924d8ab63ec72f4526247602c7");
    return t;
}

fn million() !Tally {
    var t: Tally = .{};
    check(&t, "ML-KEM", &try pq.sums.kemSum(1_000_000), "424bf8f0e8ae99b78d788a6e2e8e9cdaf9773fc0c08a6f433507cb559edfd0f0");
    return t;
}

fn check(t: *Tally, what: []const u8, got: *const [32]u8, want: *const [64]u8) void {
    if (std.mem.eql(u8, &std.fmt.bytesToHex(got.*, .lower), want)) t.right += 1 else {
        t.wrong += 1;
        std.debug.print("WRONG: the sum over {s}\n", .{what});
    }
}
