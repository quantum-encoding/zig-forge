//! What goes over a connection. Whoever speaks proves to know a shared key, and nobody else can read or change it.
//!
//!     hello  "KVNET001", role (1), id of the node (8), a fresh X25519 public key (32): each side sends one
//!     frame  length (4), ChaCha20-Poly1305 of the message under a key for this connection and direction
//!
//! The keys are HKDF-SHA256 of the shared key, the Diffie-Hellman result and both hellos. The nonce counts the
//! frames, and the length is authenticated. The answering side does nothing for a caller before its first
//! frame is right, so a recorded conversation is worth nothing.

const std = @import("std");
const Allocator = std.mem.Allocator;
const X25519 = std.crypto.dh.X25519;
const Aead = std.crypto.aead.chacha_poly.ChaCha20Poly1305;
const base = blk: {
    var b: [32]u8 = @splat(0);
    b[0] = 9;
    break :blk b;
};
const Hkdf = std.crypto.kdf.hkdf.HkdfSha256;

pub const Key = [32]u8;
/// For nodes and clients on one machine, where none was given. Everybody knows it.
pub const no_key: Key = @splat(0);

pub const Role = enum(u8) { peer = 1, client = 2 };

const magic = "KVNET001";
pub const hello_size = 8 + 1 + 8 + 32;
pub const frame_overhead = 4 + Aead.tag_length;

pub const Hello = struct {
    role: Role,
    /// 0 for a client.
    id: u64,
    public: [32]u8,

    pub fn bytes(h: Hello) [hello_size]u8 {
        var b: [hello_size]u8 = undefined;
        b[0..8].* = magic.*;
        b[8] = @intFromEnum(h.role);
        std.mem.writeInt(u64, b[9..17], h.id, .little);
        b[17..49].* = h.public;
        return b;
    }
    pub fn parse(b: *const [hello_size]u8) error{NotTheProtocol}!Hello {
        if (!std.mem.eql(u8, b[0..8], magic)) return error.NotTheProtocol;
        return .{
            .role = std.enums.fromInt(Role, b[8]) orelse return error.NotTheProtocol,
            .id = std.mem.readInt(u64, b[9..17], .little),
            .public = b[17..49].*,
        };
    }
};

/// One's own half of the key exchange, for one connection.
pub const Secret = struct {
    secret: [32]u8,
    public: [32]u8,

    pub fn from(random: [32]u8) error{IdentityElement}!Secret {
        return .{ .secret = random, .public = try X25519.scalarmult(random, base) };
    }
};

pub const Channel = struct {
    out_key: Key,
    in_key: Key,
    out_count: u64 = 0,
    in_count: u64 = 0,

    pub fn init(shared: Key, own: Secret, caller: *const [hello_size]u8, answerer: *const [hello_size]u8, calling: bool) error{IdentityElement}!Channel {
        const theirs = if (calling) answerer else caller;
        var material: [32 + 2 * hello_size]u8 = undefined;
        material[0..32].* = try X25519.scalarmult(own.secret, theirs[17..49].*);
        material[32..][0..hello_size].* = caller.*;
        material[32 + hello_size ..][0..hello_size].* = answerer.*;
        var prk = Hkdf.extract(&shared, &material);
        defer std.crypto.secureZero(u8, &prk);
        std.crypto.secureZero(u8, &material);
        var there: Key = undefined;
        var back: Key = undefined;
        Hkdf.expand(&there, "caller to answerer", prk);
        Hkdf.expand(&back, "answerer to caller", prk);
        return if (calling) .{ .out_key = there, .in_key = back } else .{ .out_key = back, .in_key = there };
    }

    fn nonce(count: u64) [12]u8 {
        var n: [12]u8 = @splat(0);
        std.mem.writeInt(u64, n[4..12], count, .little);
        return n;
    }

    /// Appends the frame. The message is `parts`, one after the other.
    pub fn seal(self: *Channel, gpa: Allocator, out: *std.ArrayListUnmanaged(u8), parts: []const []const u8) error{ OutOfMemory, TooLarge }!void {
        var len: usize = 0;
        for (parts) |p| len += p.len;
        const start = out.items.len;
        const whole = std.math.cast(u32, len + Aead.tag_length) orelse return error.TooLarge;
        const f = try out.addManyAsSlice(gpa, 4 + whole);
        std.mem.writeInt(u32, f[0..4], whole, .little);
        var at: usize = 4;
        for (parts) |p| {
            @memcpy(f[at..][0..p.len], p);
            at += p.len;
        }
        const body = out.items[start + 4 ..][0..len];
        Aead.encrypt(body, out.items[start + 4 + len ..][0..Aead.tag_length], body, f[0..4], nonce(self.out_count), self.out_key);
        self.out_count += 1;
    }

    pub const Opened = struct { message: []u8, used: usize };

    /// The first frame of `in`, decrypted in place; null if it isn't all there. After an error the connection is
    /// of no use.
    pub fn open(self: *Channel, in: []u8, max: usize) error{ TooLarge, Forged }!?Opened {
        if (in.len < 4) return null;
        const whole = std.mem.readInt(u32, in[0..4], .little);
        if (whole < Aead.tag_length) return error.Forged;
        if (whole > max + Aead.tag_length) return error.TooLarge;
        if (in.len - 4 < whole) return null;
        const body = in[4..][0 .. whole - Aead.tag_length];
        const tag = in[4 + body.len ..][0..Aead.tag_length].*;
        Aead.decrypt(body, body, tag, in[0..4], nonce(self.in_count), self.in_key) catch return error.Forged;
        self.in_count += 1;
        return .{ .message = body, .used = 4 + whole };
    }
};

/// The key that a file gives: whatever is in it, but for white space around it.
pub fn keyFrom(text: []const u8) error{KeyTooShort}!Key {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len < 32) return error.KeyTooShort;
    return Hkdf.extract("distributed_kv key 1", t);
}
