//! RFC 9001 Appendix A, read from testdata/rfc9001_appendix_a.txt (extracted from the RFC).
const std = @import("std");
const quic = @import("zig_quic");
const testing = std.testing;
const packet = quic.packet;
const protection = quic.protection;

const vectors = @embedFile("rfc9001_appendix_a");

/// The named vector, decoded into `buf`.
fn vec(name: []const u8, buf: []u8) ![]u8 {
    var lines = std.mem.tokenizeScalar(u8, vectors, '\n');
    while (lines.next()) |line| {
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        if (std.mem.eql(u8, it.next().?, name)) return std.fmt.hexToBytes(buf, it.next().?);
    }
    return error.NoSuchVector;
}

fn expectVec(name: []const u8, actual: []const u8) !void {
    var buf: [2048]u8 = undefined;
    try testing.expectEqualSlices(u8, try vec(name, &buf), actual);
}

test "RFC 9001 A.1: Initial secrets and keys" {
    var b: [64]u8 = undefined;
    const s = protection.initialSecrets(try vec("dcid", &b));
    try expectVec("client_initial_secret", s.client.slice());
    try expectVec("server_initial_secret", s.server.slice());
    const c: protection.Keys = .derive(.aes_128_gcm_sha256, &s.client);
    try expectVec("client_key", c.packet.key[0..16]);
    try expectVec("client_iv", &c.packet.iv);
    try expectVec("client_hp", c.header.key[0..16]);
    const v: protection.Keys = .derive(.aes_128_gcm_sha256, &s.server);
    try expectVec("server_key", v.packet.key[0..16]);
    try expectVec("server_iv", &v.packet.iv);
    try expectVec("server_hp", v.header.key[0..16]);
}

test "RFC 9001 A.2: client Initial, sealed byte for byte and opened" {
    var b: [64]u8 = undefined;
    const dcid = packet.ConnId.from(try vec("dcid", &b)).?;
    const s = protection.initialSecrets(dcid.slice());
    const keys: protection.Keys = .derive(.aes_128_gcm_sha256, &s.client);

    var buf: [1300]u8 = @splat(0);
    var w: quic.wire.Writer = .init(&buf);
    const at = try packet.writeLong(&w, .initial, dcid, .empty, "", 2, 4);
    packet.patchLength(&buf, at, 4 + 1162 + 16);
    try expectVec("client_header", w.written());
    _ = try vec("client_crypto_frame", buf[w.pos..]);
    const n = protection.protect(&keys, 2, &buf, at.pn_offset, 4, 1162);
    try testing.expectEqual(1200, n);
    try expectVec("client_packet", buf[0..n]);

    var in: [1300]u8 = undefined;
    const pkt = try vec("client_packet", &in);
    const h = try packet.parse(pkt, 0);
    try testing.expectEqual(1200, h.len);
    const long = h.header.long;
    try testing.expectEqual(packet.LongType.initial, long.type);
    try testing.expect(long.dcid.eql(&dcid));
    var sample: [16]u8 = undefined;
    _ = try vec("client_sample", &sample);
    try expectVec("client_mask", &keys.header.mask(sample));
    const u = protection.unmask(&keys.header, pkt, long.pn_offset);
    try testing.expectEqual(4, u.pn_len);
    try testing.expectEqual(2, u.truncated_pn);
    const payload = try keys.packet.open(2, pkt, long.pn_offset + 4);
    try testing.expectEqual(1162, payload.len);
    var it: quic.frame.Iterator = .init(payload, .initial);
    const crypto = (try it.next()).?.crypto;
    try testing.expectEqual(0, crypto.offset);
    try testing.expectEqual(241, crypto.data.len);
    try testing.expectEqual(1162 - 245, (try it.next()).?.padding);
    try testing.expectEqual(null, try it.next());

    // The transport parameters another implementation put in that ClientHello.
    const at_tp = std.mem.find(u8, crypto.data, &.{ 0x00, 0x39, 0x00, 0x32 }).?;
    const tp = try quic.transport_params.Params.parse(crypto.data[at_tp + 4 ..][0..0x32], .client);
    try testing.expectEqual(quic.wire.max_varint, tp.initial_max_data);
    try testing.expectEqual(65535, tp.initial_max_stream_data_bidi_local);
    try testing.expectEqual(65535, tp.initial_max_stream_data_uni);
    try testing.expectEqual(16, tp.initial_max_streams_bidi);
    try testing.expectEqual(30000, tp.max_idle_timeout);
    try testing.expect(tp.initial_scid.?.eql(&dcid));
}

test "RFC 9001 A.3: server Initial, sealed byte for byte and opened" {
    var b: [64]u8 = undefined;
    const s = protection.initialSecrets(try vec("dcid", &b));
    const keys: protection.Keys = .derive(.aes_128_gcm_sha256, &s.server);
    const scid = packet.ConnId.from(&.{ 0xf0, 0x67, 0xa5, 0x50, 0x2a, 0x42, 0x62, 0xb5 }).?;
    var buf: [200]u8 = undefined;
    var w: quic.wire.Writer = .init(&buf);
    const at = try packet.writeLong(&w, .initial, .empty, scid, "", 1, 2);
    const payload = try vec("server_payload", buf[w.pos..]);
    packet.patchLength(&buf, at, 2 + payload.len + 16);
    try expectVec("server_header", w.written());
    const n = protection.protect(&keys, 1, &buf, at.pn_offset, 2, payload.len);
    try expectVec("server_packet", buf[0..n]);

    const h = (try packet.parse(buf[0..n], 0)).header.long;
    const u = protection.unmask(&keys.header, buf[0..n], h.pn_offset);
    try testing.expectEqual(1, u.truncated_pn);
    const plain = try keys.packet.open(1, buf[0..n], h.pn_offset + u.pn_len);
    try expectVec("server_payload", plain);
    var it: quic.frame.Iterator = .init(plain, .initial);
    const ack = (try it.next()).?.ack;
    try testing.expectEqual(0, ack.largest);
    try testing.expectEqual(90, (try it.next()).?.crypto.data.len);
}

test "RFC 9001 A.4: Retry integrity tag" {
    var b: [64]u8 = undefined;
    var o: [64]u8 = undefined;
    const pkt = try vec("retry_packet", &b);
    const odcid = try vec("dcid", &o);
    try testing.expect(protection.retryValid(odcid, pkt));
    const r = (try packet.parse(pkt, 0)).header.retry;
    try testing.expectEqualStrings("token", r.token);

    // The RFC's first byte has unused bits set where ours has none, so compare from there on.
    const tag = protection.retryTag(odcid, pkt[0 .. pkt.len - 16]).?;
    try testing.expectEqualSlices(u8, &r.tag, &tag);
    for (0..pkt.len) |i| {
        pkt[i] ^= 1;
        try testing.expect(!protection.retryValid(odcid, pkt));
        pkt[i] ^= 1;
    }
    try testing.expect(!protection.retryValid(odcid[0..7], pkt));
}

test "RFC 9001 A.5: ChaCha20-Poly1305 short header and the key update secret" {
    var b: [64]u8 = undefined;
    const suite: protection.Suite = .chacha20_poly1305_sha256;
    const secret: protection.Secret = .from(try vec("chacha_secret", &b));
    const keys: protection.Keys = .derive(suite, &secret);
    try expectVec("chacha_key", &keys.packet.key);
    try expectVec("chacha_iv", &keys.packet.iv);
    try expectVec("chacha_hp", &keys.header.key);
    const next = protection.nextSecret(suite, &secret);
    try expectVec("chacha_ku", next.slice());

    var buf: [64]u8 = undefined;
    var w: quic.wire.Writer = .init(&buf);
    const pn: u64 = 654360564;
    const at = try packet.writeShort(&w, .empty, 0, pn, 3);
    try expectVec("chacha_header", w.written());
    try w.byte(0x01);
    const n = protection.protect(&keys, pn, &buf, at, 3, 1);
    try expectVec("chacha_packet", buf[0..n]);

    const h = (try packet.parse(buf[0..n], 0)).header.short;
    const u = protection.unmask(&keys.header, buf[0..n], h.pn_offset);
    try testing.expectEqual(pn, packet.decodePn(pn, u.truncated_pn, u.pn_len));
    try testing.expectEqualSlices(u8, &.{0x01}, try keys.packet.open(pn, buf[0..n], h.pn_offset + 3));
}

test "every flipped bit of a protected packet is refused" {
    var b: [64]u8 = undefined;
    const s = protection.initialSecrets(try vec("dcid", &b));
    const keys: protection.Keys = .derive(.aes_128_gcm_sha256, &s.server);
    var orig: [200]u8 = undefined;
    const good = try vec("server_packet", &orig);
    for (0..good.len * 8) |bit| {
        var buf: [200]u8 = undefined;
        const pkt = buf[0..good.len];
        @memcpy(pkt, good);
        pkt[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        const h = packet.parse(pkt, 0) catch continue;
        const long = switch (h.header) {
            .long => |l| l,
            else => continue,
        };
        const u = protection.unmask(&keys.header, pkt[0..h.len], long.pn_offset);
        const pn = packet.decodePn(1, u.truncated_pn, u.pn_len);
        try testing.expectError(error.AuthenticationFailed, keys.packet.open(pn, pkt[0..h.len], long.pn_offset + u.pn_len));
    }
}

test "RFC 9001 section 5.4.1: the packet type stays readable, whatever the mask" {
    // Neither of the RFC's long header samples has the mask bit that would show a mistake.
    const s = protection.initialSecrets("12345678");
    const keys: protection.Keys = .derive(.aes_128_gcm_sha256, &s.client);
    for (0..64) |pn| {
        for ([_]packet.LongType{ .initial, .handshake }) |kind| {
            var buf: [100]u8 = @splat(0);
            var w: quic.wire.Writer = .init(&buf);
            const at = try packet.writeLong(&w, kind, .empty, .empty, "", pn, 1);
            packet.patchLength(&buf, at, 1 + 20 + 16);
            const n = protection.protect(&keys, pn, &buf, at.pn_offset, 1, 20);
            try testing.expectEqual(kind, (try packet.parse(buf[0..n], 0)).header.long.type);
        }
        var buf: [100]u8 = @splat(0);
        var w: quic.wire.Writer = .init(&buf);
        const at = try packet.writeShort(&w, .empty, 0, pn, 1);
        _ = protection.protect(&keys, pn, &buf, at, 1, 20);
        try testing.expectEqual(0x40, buf[0] & 0xe0);
    }
}
