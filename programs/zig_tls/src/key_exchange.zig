//! Ephemeral (EC)DHE over std.crypto's X25519 and P-256. Both scalar multiplications used on
//! secrets are std's constant-time ones.

const std = @import("std");
const crypto = std.crypto;
const X25519 = crypto.dh.X25519;
const P256 = crypto.ecc.P256;
const NamedGroup = @import("messages.zig").NamedGroup;
const Entropy = @import("handshake.zig").Entropy;

pub const Result = struct {
    public: [65]u8 = undefined,
    public_len: u8 = 0,
    shared: [32]u8 = undefined,

    pub fn publicSlice(r: *const Result) []const u8 {
        return r.public[0..r.public_len];
    }

    pub fn wipe(r: *Result) void {
        crypto.secureZero(u8, &r.shared);
    }
};

/// Generate our ephemeral key and compute the shared secret with `peer` in one step, so the
/// private key never outlives this call.
pub fn exchange(group: NamedGroup, peer: []const u8, entropy: Entropy) error{ IllegalParameter, InternalError }!Result {
    if (peer.len != group.publicLen()) return error.IllegalParameter;
    var out: Result = .{};
    var secret: [32]u8 = undefined;
    defer crypto.secureZero(u8, &secret);
    switch (group) {
        .x25519 => {
            entropy.fill(&secret);
            out.public[0..32].* = X25519.recoverPublicKey(secret);
            out.public_len = 32;
            // std refuses an all-zero result (RFC 7748 section 6.1, RFC 8446 section 7.4.2).
            out.shared = X25519.scalarmult(secret, peer[0..32].*) catch return error.IllegalParameter;
        },
        .secp256r1 => {
            if (peer[0] != 4) return error.IllegalParameter; // uncompressed only
            const point = P256.fromSec1(peer) catch return error.IllegalParameter;
            // Rejection sampling: one draw in 2^32 is out of range, so 16 misses in a row
            // mean a broken random source, not bad luck.
            for (0..16) |_| {
                entropy.fill(&secret);
                P256.scalar.rejectNonCanonical(secret, .big) catch continue;
                const mine = P256.basePoint.mul(secret, .big) catch continue; // zero scalar
                out.public = mine.toUncompressedSec1();
                out.public_len = 65;
                const q = point.mul(secret, .big) catch return error.IllegalParameter;
                out.shared = q.affineCoordinates().x.toBytes(.big);
                return out;
            }
            return error.InternalError;
        },
    }
    return out;
}
