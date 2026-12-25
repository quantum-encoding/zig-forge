//! Ephemeral (EC)DHE over std.crypto's X25519, P-256 and P-384. The scalar multiplications used
//! on secrets are std's constant-time ones.

const std = @import("std");
const crypto = std.crypto;
const X25519 = crypto.dh.X25519;
const NamedGroup = @import("messages.zig").NamedGroup;
const Secret = @import("key_schedule.zig").Secret;
const Entropy = @import("handshake.zig").Entropy;

pub const KeyPair = struct {
    group: NamedGroup,
    secret: [48]u8 = @splat(0),
    public: [97]u8 = undefined,

    pub fn generate(group: NamedGroup, entropy: Entropy) error{InternalError}!KeyPair {
        var kp: KeyPair = .{ .group = group };
        switch (group) {
            .x25519 => {
                entropy.fill(kp.secret[0..32]);
                kp.public[0..32].* = X25519.recoverPublicKey(kp.secret[0..32].*);
            },
            inline .secp256r1, .secp384r1 => |g| {
                const Curve = CurveOf(g);
                const n = Curve.scalar.encoded_length;
                // Rejection sampling: one draw in 2^32 or fewer is out of range, so 16 misses
                // in a row mean a broken random source, not bad luck.
                for (0..16) |_| {
                    entropy.fill(kp.secret[0..n]);
                    Curve.scalar.rejectNonCanonical(kp.secret[0..n].*, .big) catch continue;
                    const point = Curve.basePoint.mul(kp.secret[0..n].*, .big) catch continue; // zero scalar
                    kp.public[0..comptime g.publicLen()].* = point.toUncompressedSec1();
                    return kp;
                }
                return error.InternalError;
            },
        }
        return kp;
    }

    pub fn publicSlice(kp: *const KeyPair) []const u8 {
        return kp.public[0..kp.group.publicLen()];
    }

    /// The shared secret, or IllegalParameter for a share that is not a proper public key.
    pub fn agree(kp: *const KeyPair, peer: []const u8) error{IllegalParameter}!Secret {
        if (peer.len != kp.group.publicLen()) return error.IllegalParameter;
        switch (kp.group) {
            .x25519 => {
                // std refuses an all-zero result (RFC 7748 section 6.1, RFC 8446 section 7.4.2).
                const s = X25519.scalarmult(kp.secret[0..32].*, peer[0..32].*) catch return error.IllegalParameter;
                return .fromSlice(&s);
            },
            inline .secp256r1, .secp384r1 => |g| {
                const Curve = CurveOf(g);
                // Of the forms of a point only the uncompressed one has this length.
                const point = Curve.fromSec1(peer) catch return error.IllegalParameter;
                const q = point.mul(kp.secret[0..Curve.scalar.encoded_length].*, .big) catch return error.IllegalParameter;
                return .fromSlice(&q.affineCoordinates().x.toBytes(.big));
            },
        }
    }

    pub fn wipe(kp: *KeyPair) void {
        crypto.secureZero(u8, &kp.secret);
    }
};

fn CurveOf(comptime g: NamedGroup) type {
    return switch (g) {
        .secp256r1 => crypto.ecc.P256,
        .secp384r1 => crypto.ecc.P384,
        .x25519 => unreachable,
    };
}

test "a P-256 or P-384 share is an uncompressed point on the curve" {
    inline for (.{ crypto.ecc.P256, crypto.ecc.P384 }, .{ NamedGroup.secp256r1, NamedGroup.secp384r1 }) |Curve, group| {
        var kp: KeyPair = .{ .group = group };
        kp.secret[Curve.scalar.encoded_length - 1] = 1;
        const good = Curve.basePoint.toUncompressedSec1();
        const shared = try kp.agree(&good);
        try std.testing.expectEqualSlices(u8, good[1..][0..Curve.scalar.encoded_length], shared.slice());
        for (0..256) |form| if (form != 4) {
            var bad = good;
            bad[0] = @intCast(form);
            try std.testing.expectError(error.IllegalParameter, kp.agree(&bad));
        };
        var off = good;
        off[good.len - 1] ^= 1;
        try std.testing.expectError(error.IllegalParameter, kp.agree(&off));
        try std.testing.expectError(error.IllegalParameter, kp.agree(good[0 .. good.len - 1]));
        try std.testing.expectError(error.IllegalParameter, kp.agree(&Curve.basePoint.toCompressedSec1()));
    }
}
