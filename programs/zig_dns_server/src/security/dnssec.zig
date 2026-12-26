//! Ed25519 keys for DNSSEC (RFC 8080): key tags, DS records and signatures over bytes that are
//! given. Nothing here signs a zone or checks an answer.

const std = @import("std");
const types = @import("../protocol/types.zig");

const Ed25519 = std.crypto.sign.Ed25519;
const Name = types.Name;
const DNSKEYRecord = types.DNSKEYRecord;
const DSRecord = types.DSRecord;

pub const DNSSECKey = struct {
    pair: Ed25519.KeyPair,
    flags: u16,

    pub const algorithm: types.DNSSECAlgorithm = .ed25519;
    const protocol = 3;

    pub fn generate(is_ksk: bool) !DNSSECKey {
        var seed: [32]u8 = undefined;
        @import("zig_tls").system.entropy.fill(&seed);
        defer std.crypto.secureZero(u8, &seed);
        return fromSeed(seed, is_ksk);
    }

    pub fn fromSeed(seed: [32]u8, is_ksk: bool) !DNSSECKey {
        return .{
            .pair = try Ed25519.KeyPair.generateDeterministic(seed),
            .flags = @as(u16, DNSKEYRecord.FLAG_ZONE_KEY) | if (is_ksk) @as(u16, DNSKEYRecord.FLAG_SEP) else 0,
        };
    }

    /// The data of its DNSKEY record.
    pub fn rdata(self: *const DNSSECKey) [36]u8 {
        return [4]u8{ @intCast(self.flags >> 8), @truncate(self.flags), protocol, @intFromEnum(algorithm) } ++ self.pair.public_key.bytes;
    }

    pub fn toDNSKEY(self: *const DNSSECKey) DNSKEYRecord {
        var dnskey: DNSKEYRecord = .{ .flags = self.flags, .protocol = protocol, .algorithm = algorithm, .key_len = 32 };
        dnskey.public_key[0..32].* = self.pair.public_key.bytes;
        return dnskey;
    }

    pub fn keyTag(self: *const DNSSECKey) u16 {
        return keyTagOf(&self.rdata());
    }

    /// With SHA-256.
    pub fn toDS(self: *const DNSSECKey, owner: *const Name) DSRecord {
        var lower: [types.MAX_NAME_LENGTH]u8 = undefined;
        var hash: std.crypto.hash.sha2.Sha256 = .init(.{});
        hash.update(std.ascii.lowerString(&lower, owner.wireFormat()));
        hash.update(&self.rdata());
        var ds: DSRecord = .{ .key_tag = self.keyTag(), .algorithm = algorithm, .digest_type = .sha256, .digest_len = 32 };
        ds.digest[0..32].* = hash.finalResult();
        return ds;
    }

    pub fn sign(self: *const DNSSECKey, data: []const u8) ![64]u8 {
        return (try self.pair.sign(data, null)).toBytes();
    }
};

/// RFC 4034 appendix B, for all algorithms but 1.
pub fn keyTagOf(rdata: []const u8) u16 {
    var sum: u32 = 0;
    for (rdata, 0..) |b, i| sum += if (i % 2 == 0) @as(u32, b) << 8 else b;
    sum += sum >> 16;
    return @truncate(sum);
}

fn decode(comptime n: usize, text: []const u8) ![n]u8 {
    var out: [n]u8 = undefined;
    try std.base64.standard.Decoder.decode(&out, text);
    return out;
}

test "the examples of RFC 8080 section 6.1" {
    inline for (.{
        .{ "ODIyNjAzODQ2MjgwODAxMjI2NDUxOTAyMDQxNDIyNjI=", "l02Woi0iS8Aa25FQkUd9RMzZHJpBoRQwAQEX1SxZJA4=", 3613, "3aa5ab37efce57f737fc1627013fee07bdf241bd10f3b1964ab55c78e79a304b", "oL9krJun7xfBOIWcGHi7mag5/hdZrKWw15jPGrHpjQeRAvTdszaPD+QLs3fx8A4M3e23mRZ9VrbpMngwcrqNAg==" },
        .{ "DSSF3o0s0f+ElWzj9E/Osxw8hLpk55chkmx0LYN5WiY=", "zPnZ/QwEe7S8C5SPz2OfS5RR40ATk2/rYnE9xHIEijs=", 35217, "401781b934e392de492ec77ae2e15d70f6575a1c0bc59c5275c04ebe80c6614c", "zXQ0bkYgQTEFyfLyi9QoiY6D8ZdYo4wyUhVioYZXFdT410QPRITQSqJSnzQoSm5poJ7gD7AQR0O7KuI5k2pcBg==" },
    }) |c| {
        const key: DNSSECKey = try .fromSeed(try decode(32, c[0]), true);
        try std.testing.expectEqual(try decode(32, c[1]), key.pair.public_key.bytes);
        try std.testing.expectEqual(c[2], key.keyTag());
        const owner = try Name.fromString("Example.com");
        var digest: [32]u8 = undefined;
        _ = try std.fmt.hexToBytes(&digest, c[3]);
        try std.testing.expectEqualSlices(u8, &digest, key.toDS(&owner).digest[0..32]);
        // Its RRSIG over the MX set: the record's data without the signature, then the set.
        const signed = "\x00\x0f\x0f\x02\x00\x00\x0e\x10\x55\xd4\xfc\x60\x55\xb9\x4c\xe0" ++
            [2]u8{ c[2] >> 8, c[2] & 0xff } ++ "\x07example\x03com\x00" ++
            "\x07example\x03com\x00\x00\x0f\x00\x01\x00\x00\x0e\x10\x00\x14\x00\x0a\x04mail\x07example\x03com\x00";
        try std.testing.expectEqual(try decode(64, c[4]), try key.sign(signed));
    }
}
