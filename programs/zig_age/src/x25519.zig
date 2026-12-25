//! Native X25519 keys: age1... and AGE-SECRET-KEY-1...

const std = @import("std");
const Allocator = std.mem.Allocator;
const X25519 = std.crypto.dh.X25519;
const types = @import("types.zig");
const wrap = @import("wrap.zig");
const secret = @import("secret.zig");
const bech32 = @import("bech32.zig");
const header = @import("header.zig");

pub const stanza_type = "X25519";
const info = "age-encryption.org/v1/X25519";
const recipient_hrp = "age";
const identity_hrp = "AGE-SECRET-KEY-";

pub const Recipient = struct {
    public: [32]u8,

    pub const text_length = bech32.encodedLength(recipient_hrp.len, 32);

    pub fn parse(text: []const u8) error{MalformedKey}!Recipient {
        var r: Recipient = undefined;
        const d = bech32.decode(&r.public, text) catch return error.MalformedKey;
        if (!std.mem.eql(u8, d.hrp, recipient_hrp) or d.data.len != 32) return error.MalformedKey;
        return r;
    }

    pub fn toText(r: *const Recipient) [text_length]u8 {
        var out: [text_length]u8 = undefined;
        _ = bech32.encode(&out, recipient_hrp, &r.public);
        return out;
    }

    pub fn recipient(r: *const Recipient) types.Recipient {
        return .{ .context = r, .mixing = .classic, .wrapFn = wrapFileKey };
    }

    fn wrapFileKey(context: *const anyopaque, _: Allocator, entropy: types.Entropy, file_key: *const types.FileKey, out: *std.Io.Writer) types.WrapError!void {
        const r: *const Recipient = @ptrCast(@alignCast(context));
        var ephemeral: [32]u8 = undefined;
        defer secret.wipe(&ephemeral);
        try entropy.fill(&ephemeral);
        const share = wrap.publicKey(&ephemeral);
        var shared = X25519.scalarmult(ephemeral, r.public) catch return error.InvalidRecipient;
        defer secret.wipe(&shared);
        var key = wrappingKey(&shared, &share, &r.public);
        defer secret.wipe(&key);
        try header.writeStanza(out, &.{ stanza_type, &wrap.encodeArgument(32, &share) }, &wrap.seal(file_key, &key, wrap.zero_nonce));
    }
};

pub const Identity = struct {
    scalar: [32]u8,
    public: [32]u8,

    pub const text_length = bech32.encodedLength(identity_hrp.len, 32);

    pub fn generate(entropy: types.Entropy) error{EntropyUnavailable}!Identity {
        var scalar: [32]u8 = undefined;
        defer secret.wipe(&scalar);
        try entropy.fill(&scalar);
        return fromScalar(&scalar);
    }

    pub fn fromScalar(scalar: *const [32]u8) Identity {
        return .{ .scalar = scalar.*, .public = secret.burning(wrap.publicKey, .{scalar}) };
    }

    pub fn parse(text: []const u8) error{MalformedKey}!Identity {
        var scalar: [32]u8 = undefined;
        defer secret.wipe(&scalar);
        const d = bech32.decode(&scalar, text) catch return error.MalformedKey;
        if (!std.mem.eql(u8, d.hrp, identity_hrp) or d.data.len != 32) return error.MalformedKey;
        return fromScalar(&scalar);
    }

    /// Secret, like the identity.
    pub fn toText(id: *const Identity) [text_length]u8 {
        var out: [text_length]u8 = undefined;
        for (bech32.encode(&out, identity_hrp, &id.scalar)) |*c| c.* = std.ascii.toUpper(c.*);
        return out;
    }

    pub fn wipe(id: *Identity) void {
        secret.wipe(id);
    }

    pub fn toRecipient(id: *const Identity) Recipient {
        return .{ .public = id.public };
    }

    pub fn identity(id: *const Identity) types.Identity {
        return .{ .context = id, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, _: Allocator, stanzas: []const types.Stanza, out: *types.FileKey) types.UnwrapError!bool {
        const id: *const Identity = @ptrCast(@alignCast(context));
        for (stanzas) |s| {
            if (!std.mem.eql(u8, s.type, stanza_type)) continue;
            if (s.args.len != 1) return error.InvalidStanza;
            const share = try wrap.decodeArgument(32, s.args[0]);
            // Refuses the points that make the shared secret zero.
            var shared = X25519.scalarmult(id.scalar, share) catch return error.InvalidStanza;
            defer secret.wipe(&shared);
            var key = wrappingKey(&shared, &share, &id.public);
            defer secret.wipe(&key);
            if (try wrap.open(out, s.body, &key, wrap.zero_nonce)) return true;
        }
        return false;
    }
};

fn wrappingKey(shared: *const [32]u8, share: *const [32]u8, public: *const [32]u8) [32]u8 {
    var prk = wrap.Hkdf.extract(&(share.* ++ public.*), shared);
    defer secret.wipe(&prk);
    var key: [32]u8 = undefined;
    wrap.Hkdf.expand(&key, info, prk);
    return key;
}
