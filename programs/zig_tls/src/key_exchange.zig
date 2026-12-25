//! Ephemeral (EC)DHE over std.crypto's X25519 and P-256. Both scalar multiplications used on
//! secrets are std's constant-time ones.

const std = @import("std");
const crypto = std.crypto;
const X25519 = crypto.dh.X25519;
const P256 = crypto.ecc.P256;
const NamedGroup = @import("messages.zig").NamedGroup;
const Entropy = @import("handshake.zig").Entropy;

pub const KeyPair = struct {
    group: NamedGroup,
    secret: [32]u8,
    public: [65]u8,

    pub fn generate(group: NamedGroup, entropy: Entropy) error{InternalError}!KeyPair {
        var kp: KeyPair = .{ .group = group, .secret = undefined, .public = undefined };
        switch (group) {
            .x25519 => {
                entropy.fill(&kp.secret);
                kp.public[0..32].* = X25519.recoverPublicKey(kp.secret);
                return kp;
            },
            .secp256r1 => {
                // Rejection sampling: one draw in 2^32 is out of range, so 16 misses in a row
                // mean a broken random source, not bad luck.
                for (0..16) |_| {
                    entropy.fill(&kp.secret);
                    P256.scalar.rejectNonCanonical(kp.secret, .big) catch continue;
                    const point = P256.basePoint.mul(kp.secret, .big) catch continue; // zero scalar
                    kp.public = point.toUncompressedSec1();
                    return kp;
                }
                return error.InternalError;
            },
        }
    }

    pub fn publicSlice(kp: *const KeyPair) []const u8 {
        return kp.public[0..kp.group.publicLen()];
    }

    pub fn agree(kp: *const KeyPair, peer: []const u8) error{IllegalParameter}![32]u8 {
        if (peer.len != kp.group.publicLen()) return error.IllegalParameter;
        switch (kp.group) {
            // std refuses an all-zero result (RFC 7748 section 6.1, RFC 8446 section 7.4.2).
            .x25519 => return X25519.scalarmult(kp.secret, peer[0..32].*) catch return error.IllegalParameter,
            .secp256r1 => {
                if (peer[0] != 4) return error.IllegalParameter; // uncompressed only
                const point = P256.fromSec1(peer) catch return error.IllegalParameter;
                const q = point.mul(kp.secret, .big) catch return error.IllegalParameter;
                return q.affineCoordinates().x.toBytes(.big);
            },
        }
    }

    pub fn wipe(kp: *KeyPair) void {
        crypto.secureZero(u8, &kp.secret);
    }
};
