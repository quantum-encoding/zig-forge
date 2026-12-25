//! Ed25519 keys of SSH as age uses them, and OpenSSH's files of them.
//!
//! Such a file names its recipient: the header has the start of the key's hash.

const std = @import("std");
const Allocator = std.mem.Allocator;
const X25519 = std.crypto.dh.X25519;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha512 = std.crypto.hash.sha2.Sha512;
const key_file = @import("ssh_key_file");
const types = @import("types.zig");
const wrap = @import("wrap.zig");
const secret = @import("secret.zig");
const header = @import("header.zig");

pub const stanza_type = "ssh-ed25519";
const info = "age-encryption.org/v1/ssh-ed25519";
/// What is before the 32 bytes of the key (RFC 8709, section 4).
const blob_head = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x20";
const blob_length = blob_head.len + 32;
const base64 = std.base64.standard;

pub const Recipient = struct {
    ed25519: [32]u8,
    /// The same point for X25519.
    montgomery: [32]u8,

    pub const text_length = stanza_type.len + 1 + base64.Encoder.calcSize(blob_length);

    pub fn fromKey(ed25519: *const [32]u8) error{MalformedKey}!Recipient {
        const key = std.crypto.sign.Ed25519.PublicKey.fromBytes(ed25519.*) catch return error.MalformedKey;
        return .{ .ed25519 = ed25519.*, .montgomery = X25519.publicKeyFromEd25519(key) catch return error.MalformedKey };
    }

    /// A line of a .pub or an authorized_keys file without options. A comment is ignored.
    pub fn parse(text: []const u8) error{MalformedKey}!Recipient {
        var words = std.mem.tokenizeAny(u8, text, " \t");
        if (!std.mem.eql(u8, words.next() orelse "", stanza_type)) return error.MalformedKey;
        const encoded = words.next() orelse return error.MalformedKey;
        var bytes: [blob_length]u8 = undefined;
        if ((base64.Decoder.calcSizeForSlice(encoded) catch 0) != blob_length) return error.MalformedKey;
        base64.Decoder.decode(&bytes, encoded) catch return error.MalformedKey;
        if (!std.mem.startsWith(u8, &bytes, blob_head)) return error.MalformedKey;
        return fromKey(bytes[blob_head.len..]);
    }

    pub fn toText(r: *const Recipient) [text_length]u8 {
        var out: [text_length]u8 = undefined;
        const head = stanza_type ++ " ";
        out[0..head.len].* = head.*;
        _ = base64.Encoder.encode(out[head.len..], &r.blob());
        return out;
    }

    fn blob(r: *const Recipient) [blob_length]u8 {
        return blob_head.* ++ r.ed25519;
    }

    pub fn fingerprint(r: *const Recipient) [6]u8 {
        var hash: [32]u8 = undefined;
        Sha256.hash(&r.blob(), &hash, .{});
        return wrap.encodeArgument(4, hash[0..4]);
    }

    /// Whether one of the stanzas may be for this key. It is the shape that is wrong, if there
    /// is an error.
    pub fn named(r: *const Recipient, stanzas: []const types.Stanza) error{InvalidStanza}!bool {
        for (stanzas) |s| {
            if (try r.share(s) != null) return true;
        }
        return false;
    }

    /// The ephemeral share, if the stanza may be for this key.
    fn share(r: *const Recipient, s: types.Stanza) error{InvalidStanza}!?[32]u8 {
        if (!std.mem.eql(u8, s.type, stanza_type)) return null;
        if (s.args.len != 2) return error.InvalidStanza;
        const bytes = try wrap.decodeArgument(32, s.args[1]);
        return if (std.mem.eql(u8, s.args[0], &r.fingerprint())) bytes else null;
    }

    pub fn recipient(r: *const Recipient) types.Recipient {
        return .{ .context = r, .mixing = .classic, .wrapFn = wrapFileKey };
    }

    fn wrapFileKey(context: *const anyopaque, _: Allocator, entropy: types.Entropy, file_key: *const types.FileKey, out: *std.Io.Writer) types.WrapError!void {
        const r: *const Recipient = @ptrCast(@alignCast(context));
        var ephemeral: [32]u8 = undefined;
        defer secret.wipe(&ephemeral);
        try entropy.fill(&ephemeral);
        const ours = wrap.publicKey(&ephemeral);
        var key = r.wrappingKey(&ephemeral, &r.montgomery, &ours) catch return error.InvalidRecipient;
        defer secret.wipe(&key);
        try header.writeStanza(out, &.{ stanza_type, &r.fingerprint(), &wrap.encodeArgument(32, &ours) }, &wrap.seal(file_key, &key, wrap.zero_nonce));
    }

    fn wrappingKey(r: *const Recipient, scalar: *const [32]u8, point: *const [32]u8, ephemeral_share: *const [32]u8) error{WeakShare}![32]u8 {
        var first = X25519.scalarmult(scalar.*, point.*) catch return error.WeakShare;
        defer secret.wipe(&first);
        // Ties the result to the SSH key: two of them have the same X25519 key.
        var tweak: [32]u8 = undefined;
        wrap.Hkdf.expand(&tweak, info, wrap.Hkdf.extract(&r.blob(), ""));
        var shared = X25519.scalarmult(tweak, first) catch return error.WeakShare;
        defer secret.wipe(&shared);
        var prk = wrap.Hkdf.extract(&(ephemeral_share.* ++ r.montgomery), &shared);
        defer secret.wipe(&prk);
        var key: [32]u8 = undefined;
        wrap.Hkdf.expand(&key, info, prk);
        return key;
    }
};

pub const Identity = struct {
    scalar: [32]u8,
    public: Recipient,

    pub fn fromSeed(seed: *const [32]u8) error{MalformedKey}!Identity {
        return secret.burning(expand, .{seed});
    }

    fn expand(seed: *const [32]u8) error{MalformedKey}!Identity {
        var pair = std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed.*) catch return error.MalformedKey;
        defer secret.wipe(&pair);
        var hash: [64]u8 = undefined;
        defer secret.wipe(&hash);
        Sha512.hash(seed, &hash, .{});
        return .{ .scalar = hash[0..32].*, .public = try .fromKey(&pair.public_key.toBytes()) };
    }

    pub const FileError = key_file.Error;

    /// An OpenSSH private key file. The passphrase may be null if the file has none.
    pub fn fromFile(gpa: Allocator, text: []const u8, passphrase: ?[]const u8) FileError!Identity {
        return secret.burning(readFile, .{ gpa, text, passphrase });
    }

    fn readFile(gpa: Allocator, text: []const u8, passphrase: ?[]const u8) FileError!Identity {
        var wiping: secret.WipingAllocator = .{ .child = gpa };
        var loaded = try key_file.parse(wiping.allocator(), text, passphrase);
        defer loaded.deinit(wiping.allocator());
        var seed = loaded.key.pair.secret_key.seed();
        defer secret.wipe(&seed);
        return fromSeed(&seed) catch error.NotAKey;
    }

    /// The public key of such a file, which needs no passphrase.
    pub fn recipientOfFile(gpa: Allocator, text: []const u8) FileError!Recipient {
        const key = try key_file.publicKey(gpa, text);
        return Recipient.fromKey(&key.bytes) catch error.NotAKey;
    }

    pub fn wipe(id: *Identity) void {
        secret.wipe(id);
    }

    pub fn toRecipient(id: *const Identity) Recipient {
        return id.public;
    }

    pub fn identity(id: *const Identity) types.Identity {
        return .{ .context = id, .unwrapFn = unwrap };
    }

    fn unwrap(context: *const anyopaque, _: Allocator, stanzas: []const types.Stanza, out: *types.FileKey) types.UnwrapError!bool {
        const id: *const Identity = @ptrCast(@alignCast(context));
        for (stanzas) |s| {
            const share = try id.public.share(s) orelse continue;
            var key = id.public.wrappingKey(&id.scalar, &share, &share) catch return error.InvalidStanza;
            defer secret.wipe(&key);
            // Four bytes of a hash may be another key's too, so that whatever is wrong with the
            // body only says that it is not for this key.
            if (wrap.open(out, s.body, &key, wrap.zero_nonce) catch false) return true;
        }
        return false;
    }
};
