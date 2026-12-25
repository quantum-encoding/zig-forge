//! RSA-PSS signing for the BoGo shim only, so the runner's default RSA certificates can be
//! served through `PrivateKey.external`. Test keys only: it has had no side-channel review and
//! is no part of the library.

const std = @import("std");
const tls = @import("zig_tls");
const asn1 = std.crypto.codecs.asn1;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Modulus = std.crypto.ff.Modulus(4096);

pub const Key = struct {
    n: []const u8,
    d: []const u8,

    /// `der` is an unencrypted PKCS#8 RSA key and must outlive the result.
    pub fn fromPkcs8(der: []const u8) !Key {
        var x: asn1.der.Decoder = .{ .bytes = der };
        _ = try x.sequence();
        _ = try x.element(.init(.integer, false, .universal));
        const alg = try x.sequence();
        x.index = alg.slice.end;
        const inner = try x.element(.init(.octetstring, false, .universal));
        var k: asn1.der.Decoder = .{ .bytes = x.view(inner) };
        _ = try k.sequence();
        var ints: [4][]const u8 = undefined; // version, n, e, d
        for (&ints) |*i| {
            i.* = std.mem.trimStart(u8, k.view(try k.element(.init(.integer, false, .universal))), &.{0});
        }
        return .{ .n = ints[1], .d = ints[3] };
    }

    pub fn privateKey(k: *Key) tls.PrivateKey {
        return .{ .external = .{ .ctx = k, .scheme = .rsa_pss_rsae_sha256, .signFn = sign } };
    }

    fn sign(ctx: *anyopaque, msg: []const u8, out: *[tls.credentials.max_signature_len]u8) error{SigningFailed}!usize {
        const k: *Key = @ptrCast(@alignCast(ctx));
        return k.signPss(msg, out) catch return error.SigningFailed;
    }

    /// RSASSA-PSS (RFC 8017 section 8.1.1) with SHA-256, MGF1-SHA-256 and a 32-byte salt.
    fn signPss(k: *const Key, msg: []const u8, out: []u8) !usize {
        const len = k.n.len;
        var em_buf: [512]u8 = @splat(0);
        const em = em_buf[0..len];
        var salt: [32]u8 = undefined;
        tls.system.entropy.fill(&salt);
        var m_hash: [32]u8 = undefined;
        Sha256.hash(msg, &m_hash, .{});
        var h = Sha256.init(.{});
        h.update(&@as([8]u8, @splat(0)));
        h.update(&m_hash);
        h.update(&salt);
        const db_len = len - 33;
        const digest = em[db_len..][0..32];
        h.final(digest);
        em[db_len - 33] = 1;
        em[db_len - 32 ..][0..32].* = salt;
        em[len - 1] = 0xbc;
        var counter: u32 = 0;
        var at: usize = 0;
        while (at < db_len) : (counter += 1) {
            var c: [4]u8 = undefined;
            std.mem.writeInt(u32, &c, counter, .big);
            var mask: [32]u8 = undefined;
            var g = Sha256.init(.{});
            g.update(digest);
            g.update(&c);
            g.final(&mask);
            for (mask) |b| {
                if (at == db_len) break;
                em[at] ^= b;
                at += 1;
            }
        }
        em[0] &= 0x7f;
        const n = try Modulus.fromBytes(k.n, .big);
        const s = try n.powWithEncodedExponent(try Modulus.Fe.fromBytes(n, em, .big), k.d, .big);
        try s.toBytes(out[0..len], .big);
        return len;
    }
};
