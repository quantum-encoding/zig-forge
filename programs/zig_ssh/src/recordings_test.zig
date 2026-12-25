//! What OpenSSH sent (tools/record.sh), played again: its answers check our key exchange, key
//! derivation, ciphers and signatures.

const std = @import("std");
const ssh = @import("zig_ssh");
const helpers = @import("testing.zig");
const gpa = std.testing.allocator;
const expect = std.testing.expect;

pub const Recording = struct { role: ssh.transport.Role, method: ssh.kex.Method, cipher: ssh.cipher.Cipher, bytes: []const u8 };

pub const all = [_]Recording{
    .{ .role = .client, .method = .mlkem768x25519_sha256, .cipher = .chacha20_poly1305, .bytes = @embedFile("recordings/server.mlkem768x25519-sha256.chacha20-poly1305") },
    .{ .role = .client, .method = .mlkem768x25519_sha256, .cipher = .aes256_gcm, .bytes = @embedFile("recordings/server.mlkem768x25519-sha256.aes256-gcm") },
    .{ .role = .client, .method = .curve25519_sha256, .cipher = .chacha20_poly1305, .bytes = @embedFile("recordings/server.curve25519-sha256.chacha20-poly1305") },
    .{ .role = .client, .method = .curve25519_sha256, .cipher = .aes256_gcm, .bytes = @embedFile("recordings/server.curve25519-sha256.aes256-gcm") },
    .{ .role = .server, .method = .mlkem768x25519_sha256, .cipher = .chacha20_poly1305, .bytes = @embedFile("recordings/client.mlkem768x25519-sha256.chacha20-poly1305") },
    .{ .role = .server, .method = .mlkem768x25519_sha256, .cipher = .aes256_gcm, .bytes = @embedFile("recordings/client.mlkem768x25519-sha256.aes256-gcm") },
    .{ .role = .server, .method = .curve25519_sha256, .cipher = .chacha20_poly1305, .bytes = @embedFile("recordings/client.curve25519-sha256.chacha20-poly1305") },
    .{ .role = .server, .method = .curve25519_sha256, .cipher = .aes256_gcm, .bytes = @embedFile("recordings/client.curve25519-sha256.aes256-gcm") },
};

pub const Result = struct { accepted: bool, host_key: ?ssh.keys.PublicKey };

/// `most` bytes at a time.
pub fn replay(rec: Recording, bytes: []const u8, most: usize) !Result {
    var random: helpers.Prng = .{ .seed = 3 };
    const host: ssh.keys.PrivateKey = try .fromSeed(helpers.recorded_host_seed);
    var t: ssh.Transport = try .init(gpa, rec.role, .{
        .entropy = random.entropy(),
        .methods = &.{rec.method},
        .ciphers = &.{rec.cipher},
        .host_key = if (rec.role == .server) host.signer() else null,
    });
    defer t.deinit();
    var script: helpers.Script = .{ .t = &t };
    var rest = bytes;
    while (rest.len != 0 and !script.accepted) {
        const room = t.recvBuffer();
        const n = @min(room.len, rest.len, most);
        @memcpy(room[0..n], rest[0..n]);
        t.received(n);
        rest = rest[n..];
        while (!script.accepted) try script.onEvent(try t.next() orelse break);
    }
    return .{ .accepted = script.accepted, .host_key = script.host_key };
}

test "OpenSSH's side of each recorded connection" {
    const host = try ssh.keys.PublicKey.fromLine(@embedFile("recordings/host.pub"));
    for (all) |rec| for ([_]usize{ 1, 7, 1 << 20 }) |most| {
        const r = try replay(rec, rec.bytes, most);
        try expect(r.accepted);
        if (rec.role == .client) try expect(r.host_key.?.eql(host));
    };
}

test "every bit of OpenSSH's signature counts" {
    const rec = all[2];
    // KEX_REPLY ends in the signature: string "ssh-ed25519", string signature.
    const head = "\x00\x00\x00\x0bssh-ed25519\x00\x00\x00\x40";
    const at = std.mem.indexOf(u8, rec.bytes, head).?;
    var bytes: [all[2].bytes.len]u8 = undefined;
    for (0..head.len + 64) |i| {
        bytes = rec.bytes[0..bytes.len].*;
        bytes[at + i] ^= @as(u8, 1) << @intCast(i % 8);
        const result = replay(rec, &bytes, 1 << 20);
        // The two lengths decide how the message is read.
        if (i < 4) try expect(std.meta.isError(result)) else try std.testing.expectError(error.BadSignature, result);
    }
}

// Any bit of what the server sends, up to its NEWKEYS, is covered by its signature or by the
// form of the messages, but for the random padding.
test "a changed bit in the key exchange is noticed" {
    const rec = all[0];
    var bytes: [all[0].bytes.len]u8 = undefined;
    var unnoticed: usize = 0;
    const step = if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) 7 else 1;
    var at: usize = 0;
    while (at < bytes.len) : (at += step) {
        bytes = rec.bytes[0..bytes.len].*;
        bytes[at] ^= 0x04;
        const r = replay(rec, &bytes, 1 << 20) catch continue;
        if (r.accepted) unnoticed += 1;
    }
    // 4 to 11 bytes of padding on each of KEXINIT, KEX_REPLY and NEWKEYS.
    try expect(unnoticed >= 12 / step and unnoticed <= 33);
}
