//! Authenticator data (WebAuthn Level 3 section 6.1).

const std = @import("std");
const cbor = @import("cbor.zig");

pub const Flags = packed struct(u8) {
    user_present: bool,
    reserved1: bool = false,
    user_verified: bool,
    backup_eligible: bool,
    backed_up: bool,
    reserved2: bool = false,
    attested: bool,
    extensions: bool,
};

pub const Attested = struct {
    aaguid: [16]u8,
    credential_id: []const u8,
    /// A COSE_Key, not yet looked at.
    public_key: cbor.Item,
};

pub const max_credential_id = 1023;

pub const AuthenticatorData = struct {
    raw: []const u8,
    rp_id_hash: *const [32]u8,
    flags: Flags,
    sign_count: u32,
    attested: ?Attested,
    /// A CBOR map.
    extensions: ?cbor.Item,

    pub const Error = error{BadAuthenticatorData};

    pub fn parse(bytes: []const u8) Error!AuthenticatorData {
        if (bytes.len < 37) return error.BadAuthenticatorData;
        const flags: Flags = @bitCast(bytes[32]);
        var rest = bytes[37..];
        var attested: ?Attested = null;
        if (flags.attested) {
            if (rest.len < 18) return error.BadAuthenticatorData;
            const len = std.mem.readInt(u16, rest[16..18], .big);
            if (len > max_credential_id or len > rest.len - 18) return error.BadAuthenticatorData;
            const key = cbor.parsePrefix(rest[18 + len ..], .{ .tags = false, .max_depth = 4 }) catch return error.BadAuthenticatorData;
            attested = .{ .aaguid = rest[0..16].*, .credential_id = rest[18..][0..len], .public_key = key };
            rest = rest[18 + len + key.raw.len ..];
        }
        var extensions: ?cbor.Item = null;
        if (flags.extensions) {
            const map = cbor.parsePrefix(rest, .{}) catch return error.BadAuthenticatorData;
            if (map.kind() != .map) return error.BadAuthenticatorData;
            extensions = map;
            rest = rest[map.raw.len..];
        }
        if (rest.len != 0) return error.BadAuthenticatorData;
        return .{
            .raw = bytes,
            .rp_id_hash = bytes[0..32],
            .flags = flags,
            .sign_count = std.mem.readInt(u32, bytes[33..37], .big),
            .attested = attested,
            .extensions = extensions,
        };
    }
};
