//! The two packet ciphers, both of which authenticate: chacha20-poly1305@openssh.com
//! (draft-ietf-sshm-chacha20-poly1305) and aes256-gcm@openssh.com (RFC 5647 with the
//! negotiation of OpenSSH's PROTOCOL 1.6).

const std = @import("std");
const ChaCha = std.crypto.stream.chacha.ChaCha20With64BitNonce;
const Poly1305 = std.crypto.onetimeauth.Poly1305;
const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;

pub const tag_length = 16;
pub const max_key_length = 64;
pub const max_iv_length = 12;

pub const Cipher = enum {
    chacha20_poly1305,
    aes256_gcm,

    pub fn name(c: Cipher) []const u8 {
        return switch (c) {
            .chacha20_poly1305 => "chacha20-poly1305@openssh.com",
            .aes256_gcm => "aes256-gcm@openssh.com",
        };
    }

    pub fn fromName(text: []const u8) ?Cipher {
        for (std.enums.values(Cipher)) |c| if (std.mem.eql(u8, c.name(), text)) return c;
        return null;
    }

    pub fn keyLength(c: Cipher) usize {
        return switch (c) {
            .chacha20_poly1305 => 64,
            .aes256_gcm => 32,
        };
    }

    pub fn blockLength(c: Cipher) usize {
        return switch (c) {
            .chacha20_poly1305 => 8,
            .aes256_gcm => 16,
        };
    }

    /// AES first where the processor has instructions for it; ChaCha20 needs none.
    pub const default_order: []const Cipher = if (std.crypto.core.aes.has_hardware_support)
        &.{ .aes256_gcm, .chacha20_poly1305 }
    else
        &.{ .chacha20_poly1305, .aes256_gcm };
};

/// The keys of one direction. A packet is `length (4) || padding length, payload, padding`,
/// and is worked on in place.
pub const State = union(enum) {
    /// Before the first key exchange.
    clear,
    chacha20_poly1305: struct { packet: [32]u8, length: [32]u8 },
    aes256_gcm: struct { key: [32]u8, nonce: [12]u8 },

    pub fn init(c: Cipher, key: *const [max_key_length]u8, iv: *const [max_iv_length]u8) State {
        return switch (c) {
            .chacha20_poly1305 => .{ .chacha20_poly1305 = .{ .packet = key[0..32].*, .length = key[32..64].* } },
            .aes256_gcm => .{ .aes256_gcm = .{ .key = key[0..32].*, .nonce = iv.* } },
        };
    }

    pub fn wipe(s: *State) void {
        std.crypto.secureZero(u8, std.mem.asBytes(s));
        s.* = .clear;
    }

    pub fn blockLength(s: *const State) usize {
        return switch (s.*) {
            .clear, .chacha20_poly1305 => 8,
            .aes256_gcm => 16,
        };
    }

    pub fn tagLength(s: *const State) usize {
        return if (s.* == .clear) 0 else tag_length;
    }

    pub fn seal(s: *State, sequence: u32, packet: []u8, tag: *[tag_length]u8) void {
        switch (s.*) {
            .clear => unreachable, // the caller has no tag to give
            .chacha20_poly1305 => |*k| {
                const nonce = sequenceNonce(sequence);
                ChaCha.xor(packet[0..4], packet[0..4], 0, k.length, nonce);
                ChaCha.xor(packet[4..], packet[4..], 1, k.packet, nonce);
                polyTag(tag, packet, &k.packet, nonce);
            },
            .aes256_gcm => |*k| {
                Aes256Gcm.encrypt(packet[4..], tag, packet[4..], packet[0..4], k.nonce, k.key);
                advance(&k.nonce);
            },
        }
    }

    /// The packet's length field. It is not authenticated yet: only good for knowing how
    /// much to wait for.
    pub fn length(s: *const State, sequence: u32, header: [4]u8) u32 {
        var h = header;
        switch (s.*) {
            .clear, .aes256_gcm => {},
            .chacha20_poly1305 => |*k| ChaCha.xor(&h, &h, 0, k.length, sequenceNonce(sequence)),
        }
        return std.mem.readInt(u32, &h, .big);
    }

    /// Checks, then decrypts. On an error the packet's contents are not to be used.
    pub fn open(s: *State, sequence: u32, packet: []u8, tag: [tag_length]u8) error{CorruptPacket}!void {
        switch (s.*) {
            .clear => unreachable,
            .chacha20_poly1305 => |*k| {
                const nonce = sequenceNonce(sequence);
                var expected: [tag_length]u8 = undefined;
                polyTag(&expected, packet, &k.packet, nonce);
                if (!std.crypto.timing_safe.eql([tag_length]u8, expected, tag)) return error.CorruptPacket;
                ChaCha.xor(packet[0..4], packet[0..4], 0, k.length, nonce);
                ChaCha.xor(packet[4..], packet[4..], 1, k.packet, nonce);
            },
            .aes256_gcm => |*k| {
                Aes256Gcm.decrypt(packet[4..], packet[4..], tag, packet[0..4], k.nonce, k.key) catch
                    return error.CorruptPacket;
                advance(&k.nonce);
            },
        }
    }
};

fn sequenceNonce(sequence: u32) [8]u8 {
    var n: [8]u8 = undefined;
    std.mem.writeInt(u64, &n, sequence, .big);
    return n;
}

fn polyTag(tag: *[tag_length]u8, packet: []const u8, key: *const [32]u8, nonce: [8]u8) void {
    var one_time: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &one_time);
    ChaCha.stream(&one_time, 0, key.*, nonce);
    Poly1305.create(tag, packet, &one_time);
}

/// RFC 5647 section 7.1: a fixed field of 4 bytes, then a counter of packets.
fn advance(nonce: *[12]u8) void {
    std.mem.writeInt(u64, nonce[4..], std.mem.readInt(u64, nonce[4..], .big) +% 1, .big);
}
