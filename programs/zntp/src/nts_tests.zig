//! Tests of nts.zig against RFC 5297's vectors and exchanges recorded with chronyd
//! (tools/chrony_nts.py).

const std = @import("std");
const zntp = @import("zntp");
const nts = zntp.nts;
const packet = zntp.packet;
const testing = std.testing;
const Siv = std.crypto.aead.aes_siv.Aes128Siv;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    return comptime blk: {
        @setEvalBranchQuota(10_000);
        var out: [text.len / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&out, text) catch @compileError("bad hex");
        break :blk out;
    };
}

test "RFC 5297 A.1: AES-SIV with one associated string" {
    const key = hex("fffefdfcfbfaf9f8f7f6f5f4f3f2f1f0f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff");
    const ad = hex("101112131415161718191a1b1c1d1e1f2021222324252627");
    const plain = hex("112233445566778899aabbccddee");
    var c: [plain.len]u8 = undefined;
    var tag: [16]u8 = undefined;
    Siv.encrypt(&c, &tag, &plain, &ad, null, key);
    try testing.expectEqualSlices(u8, &hex("85632d07c6e8f37f950acd320a2ecc93"), &tag);
    try testing.expectEqualSlices(u8, &hex("40c02b9690c4dc04daef7f6afe5c"), &c);
}

test "RFC 5297 A.2: AES-SIV with two associated strings and a nonce" {
    const key = hex("7f7e7d7c7b7a79787776757473727170404142434445464748494a4b4c4d4e4f");
    const ad1 = hex("00112233445566778899aabbccddeeffdeaddadadeaddadaffeeddccbbaa99887766554433221100");
    const ad2 = hex("102030405060708090a0");
    const nonce = hex("09f911029d74e35bd84156c5635688c0");
    const plain = hex("7468697320697320736f6d6520706c61696e7465787420746f20656e6372797074207573696e67205349562d414553");
    var c: [plain.len]u8 = undefined;
    var tag: [16]u8 = undefined;
    Siv.encryptWithAdVector(&c, &tag, &plain, &.{ &ad1, &ad2, &nonce }, key);
    try testing.expectEqualSlices(u8, &hex("7bdb6e3b432667eb06f4d14bff2fbd0f"), &tag);
    try testing.expectEqualSlices(u8, &hex("cb900f2fddbe404326601965c889bf17dba77ceb094fa663b7a3f748ba8af829ea64ad544a272e9c485b62a3fd5c0d"), &c);
}

test "RFC 8915: exporter inputs and retry intervals" {
    // §5.1: protocol 0, AEAD 15, 0x00 for C2S and 0x01 for S2C.
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 15, 0 }, &nts.exporterContext(.client_to_server));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 15, 1 }, &nts.exporterContext(.server_to_client));
    // §4.2: t = min(10 * 1.5^(n-1), 432000).
    try testing.expectEqual(@as(u32, 10), nts.retryDelay(1));
    try testing.expectEqual(@as(u32, 15), nts.retryDelay(2));
    try testing.expectEqual(@as(u32, 22), nts.retryDelay(3));
    try testing.expectEqual(@as(u32, 432_000), nts.retryDelay(1000));
}

/// The words of the nth line that starts with `kind`; hex words are decoded.
const Line = struct {
    storage: [4096]u8 = undefined,
    words: [4][]const u8 = undefined,

    fn read(l: *Line, kind: []const u8, nth: usize) !void {
        var lines = std.mem.tokenizeScalar(u8, @embedFile("chrony_nts.txt"), '\n');
        var left = nth;
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            if (!std.mem.eql(u8, words.next().?, kind)) continue;
            if (left > 0) {
                left -= 1;
                continue;
            }
            var used: usize = 0;
            var n: usize = 0;
            while (words.next()) |w| : (n += 1) {
                if (w.len == 1) {
                    l.words[n] = w;
                    continue;
                }
                l.words[n] = try std.fmt.hexToBytes(l.storage[used..], w);
                used += w.len / 2;
            }
            return;
        }
        return error.NoVector;
    }
};

test "key establishment with chronyd" {
    var l: Line = .{};
    try l.read("ke", 0);
    try testing.expectEqualSlices(u8, l.words[0], &nts.request);
    const answer = l.words[1];
    const r = try nts.parseResponse(answer);
    try testing.expectEqual(@as(usize, 8), r.cookie_count);
    for (r.cookies[0..8]) |c| try testing.expectEqual(@as(u16, 96), c.len);
    try testing.expectEqual(@as(?u16, 21411), r.port); // "port" in chronyd's configuration
    try testing.expectEqual(@as(?[]const u8, null), r.server);
    for (0..answer.len) |n| try testing.expectError(error.Incomplete, nts.parseResponse(answer[0..n]));

    // chronyd's answer to an unknown critical record: Error, code 0.
    try l.read("ke-error", 0);
    try testing.expectError(error.ServerError, nts.parseResponse(l.words[1]));
}

const next_ntp = "\x80\x01\x00\x02\x00\x00";
const aead_siv = "\x80\x04\x00\x02\x00\x0f";
const cookie_12 = "\x00\x05\x00\x0cabcdefghijkl";
const end = "\x80\x00\x00\x00";

test "key establishment answers that must be refused" {
    _ = try nts.parseResponse(next_ntp ++ aead_siv ++ cookie_12 ++ end);
    // Unknown and not critical: ignored.
    _ = try nts.parseResponse(next_ntp ++ aead_siv ++ "\x40\x00\x00\x01x" ++ cookie_12 ++ end);
    const named = try nts.parseResponse(next_ntp ++ aead_siv ++ "\x00\x06\x00\x09a.example" ++ "\x00\x07\x00\x02\x10\x00" ++ cookie_12 ++ end);
    try testing.expectEqualStrings("a.example", named.server.?);
    try testing.expectEqual(@as(?u16, 4096), named.port);

    const Case = struct { want: nts.ResponseError, bytes: []const u8 };
    const cases = [_]Case{
        .{ .want = error.UnknownCritical, .bytes = next_ntp ++ aead_siv ++ "\xc0\x00\x00\x00" ++ cookie_12 ++ end },
        .{ .want = error.Malformed, .bytes = aead_siv ++ cookie_12 ++ end },
        .{ .want = error.Malformed, .bytes = next_ntp ++ cookie_12 ++ end },
        .{ .want = error.Malformed, .bytes = next_ntp ++ next_ntp ++ aead_siv ++ cookie_12 ++ end },
        .{ .want = error.Malformed, .bytes = next_ntp ++ aead_siv ++ aead_siv ++ cookie_12 ++ end },
        .{ .want = error.Malformed, .bytes = next_ntp ++ aead_siv ++ cookie_12 ++ end ++ "x" },
        .{ .want = error.Malformed, .bytes = next_ntp ++ aead_siv ++ cookie_12 ++ "\x00\x00\x00\x00" },
        .{ .want = error.Malformed, .bytes = next_ntp ++ aead_siv ++ "\x00\x06\x00\x03a\nb" ++ cookie_12 ++ end },
        .{ .want = error.Malformed, .bytes = next_ntp ++ aead_siv ++ "\x00\x07\x00\x02\x00\x00" ++ cookie_12 ++ end },
        .{ .want = error.NotOffered, .bytes = "\x80\x01\x00\x00" ++ aead_siv ++ cookie_12 ++ end },
        .{ .want = error.NotOffered, .bytes = "\x80\x01\x00\x02\x00\x01" ++ aead_siv ++ cookie_12 ++ end },
        .{ .want = error.NotOffered, .bytes = next_ntp ++ "\x80\x04\x00\x00" ++ cookie_12 ++ end },
        .{ .want = error.NotOffered, .bytes = next_ntp ++ "\x80\x04\x00\x02\x00\x1e" ++ cookie_12 ++ end },
        .{ .want = error.NoCookies, .bytes = next_ntp ++ aead_siv ++ end },
        // No extension field can carry it: RFC 7822 wants 16 bytes with the head, in fours.
        .{ .want = error.NoCookies, .bytes = next_ntp ++ aead_siv ++ "\x00\x05\x00\x08abcdefgh" ++ end },
        .{ .want = error.NoCookies, .bytes = next_ntp ++ aead_siv ++ "\x00\x05\x00\x0dabcdefghijklm" ++ end },
        .{ .want = error.ServerError, .bytes = next_ntp ++ aead_siv ++ "\x80\x03\x00\x02\x00\x01" ++ cookie_12 ++ end },
    };
    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        try testing.expectError(case.want, nts.parseResponse(case.bytes));
    }
}

/// A session with chronyd's keys that has just sent the nth recorded request.
fn recorded(l: *Line, nth: usize) !nts.Session {
    try l.read("keys", 0);
    var s: nts.Session = .{ .c2s = l.words[0][0..32].*, .s2c = l.words[1][0..32].* };
    const cookie = l.words[2];
    for (&s.cookies) |*c| {
        c.len = @intCast(cookie.len);
        @memcpy(c.bytes[0..cookie.len], cookie);
    }
    try l.read("ntp", nth);
    s.count = l.words[0][0] - '0' + 1;
    var prng = std.Random.DefaultPrng.init(8915); // as tools/nts_probe.zig
    var header: [48]u8 = undefined;
    packet.Header.request(0x0123456789abcdef).encode(&header);
    var out: [packet.max_datagram]u8 = undefined;
    // chronyd accepted exactly these bytes.
    try testing.expectEqualSlices(u8, l.words[1], try s.protect(&header, prng.random(), &out));
    return s;
}

test "requests chronyd accepted, and its answers: cookies are made up to eight" {
    for (0..3) |nth| {
        var l: Line = .{};
        var s = try recorded(&l, nth);
        const held = s.count;
        const answer = l.words[2];
        // chronyd sends one cookie for each cookie or placeholder in the request.
        try testing.expectEqual(48 + 36 + 40 + 100 * (8 - held), answer.len);
        try testing.expectEqual(nts.Verdict.authentic, s.verify(answer));
        try testing.expectEqual(@as(usize, 8), s.count);
        for (s.cookies[held..], held..) |a, i| for (s.cookies[0..i]) |b|
            try testing.expect(!std.mem.eql(u8, a.slice(), b.slice()));
        // A replay is not for any outstanding request.
        try testing.expectEqual(nts.Verdict.bad, s.verify(answer));
        try testing.expectEqual(@as(usize, 8), s.count);
    }
}

test "chronyd's answer with any byte changed is refused and changes nothing" {
    var l: Line = .{};
    var s = try recorded(&l, 1);
    var answer: [packet.max_datagram]u8 = undefined;
    const n = l.words[2].len;
    @memcpy(answer[0..n], l.words[2]);
    const before = s.count;
    for (0..n) |i| for ([_]u8{ 1, 0x80 }) |flip| {
        answer[i] ^= flip;
        defer answer[i] ^= flip;
        try testing.expectEqual(nts.Verdict.bad, s.verify(answer[0..n]));
        try testing.expect(s.count == before and s.outstanding);
    };
    for (0..n) |len| try testing.expectEqual(nts.Verdict.bad, s.verify(answer[0..len]));
    try testing.expectEqual(nts.Verdict.authentic, s.verify(answer[0..n]));
}

test "fields after the authenticator are not used" {
    var l: Line = .{};
    var s = try recorded(&l, 0);
    var answer: [packet.max_datagram]u8 = undefined;
    const n = l.words[2].len;
    @memcpy(answer[0..n], l.words[2]);
    answer[n..][0..16].* = "\x02\x04\x00\x10forged-cooki".*;
    s.count = 2;
    try testing.expectEqual(nts.Verdict.authentic, s.verify(answer[0 .. n + 16]));
    try testing.expectEqual(@as(usize, 3), s.count);
}

test "chronyd's NTS NAK is a kiss, and only for the request it answers" {
    var l: Line = .{};
    var s = try recorded(&l, 2);
    try l.read("nak", 0);
    const nak = l.words[1];
    try testing.expectEqual(packet.Kiss.nts_nak, packet.kiss(packet.Header.decode(nak[0..48])).?);
    s.unique_id[31] ^= 1;
    try testing.expectEqual(nts.Verdict.bad, s.verify(nak));
    s.unique_id[31] ^= 1;
    try testing.expectEqual(nts.Verdict.kiss, s.verify(nak));
    // The same without a kiss code is an unprotected answer.
    s.outstanding = true;
    var plain: [84]u8 = nak[0..84].*;
    plain[1] = 2;
    try testing.expectEqual(nts.Verdict.bad, s.verify(&plain));
}

test "a source with NTS takes nothing from unverified packets" {
    var l: Line = .{};
    var s = try recorded(&l, 0);
    const answer = l.words[2];
    var c = try zntp.Client.init(.{ .floor = 1_700_000_000 });
    _ = try c.add(0, true);
    var prng = std.Random.DefaultPrng.init(1);
    _ = c.next(0, prng.random()).?;
    c.sources[0].nonce = 0x0123456789abcdef;
    try testing.expectEqual(.ignored_unauthenticated, c.receive(0, answer, 1_000_000_000, false));
    var deny: [48]u8 = answer[0..48].*;
    deny[1] = 0;
    deny[12..16].* = "DENY".*;
    try testing.expectEqual(.ignored_unauthenticated, c.receive(0, &deny, 1_000_000_000, false));
    const ok = s.verify(answer) != .bad;
    try testing.expectEqual(.sample, c.receive(0, answer, 1_000_000_000, ok));
}

test "an unprotected kiss: the protected answer still counts, and without one it is acted on later" {
    var l: Line = .{};
    const ms = std.time.ns_per_ms;
    for ([_]*const [4]u8{ "NTSN", "DENY", "RSTR", "RATE" }) |code| {
        var s = try recorded(&l, 0);
        const answer = l.words[2];
        var c = try zntp.Client.init(.{ .floor = 1_700_000_000 });
        _ = try c.add(0, true);
        var prng = std.Random.DefaultPrng.init(1);
        _ = c.next(0, prng.random()).?;
        c.sources[0].nonce = 0x0123456789abcdef;
        const fresh = c;

        // Made by someone who saw the request: right origin, right unique identifier, no key.
        var forged: [84]u8 = @splat(0);
        forged[0..48].* = answer[0..48].*;
        forged[1] = 0;
        forged[2] = 17;
        forged[12..16].* = code.*;
        forged[48..84].* = "\x01\x04\x00\x24".* ++ s.unique_id;
        for (0..2) |_| {
            try testing.expectEqual(nts.Verdict.kiss, s.verify(&forged));
            try testing.expectEqual(.kiss_unconfirmed, c.unprotectedKiss(0, &forged));
        }
        try testing.expect(c.confirmedKiss() == null);
        var other = forged;
        other[24] ^= 1;
        try testing.expectEqual(.ignored_wrong_origin, c.unprotectedKiss(0, &other));

        const waiting = c;
        try testing.expectEqual(nts.Verdict.authentic, s.verify(answer));
        try testing.expectEqual(.sample, c.receive(0, answer, 1000 * ms, true));
        try testing.expect(c.confirmedKiss() == null);
        try testing.expectEqual(fresh.sources[0].min_poll, c.sources[0].min_poll);

        // Nothing else came.
        c = waiting;
        try testing.expectEqual(0, c.expired(5000 * ms).?);
        const k = c.confirmedKiss().?;
        try testing.expectEqual(packet.kiss(packet.Header.decode(forged[0..48])).?, k.code);
        try testing.expect(c.confirmedKiss() == null);
        try testing.expectEqual(.active, c.sources[0].state);
        // One step slower, not the 36 hours the packet asks for.
        const slower: u5 = if (k.code == .rate) 1 else 0;
        try testing.expectEqual(fresh.sources[0].min_poll + slower, c.sources[0].min_poll);
        if (k.code == .rate) try testing.expect(c.sources[0].next_at >= 128_000 * ms and c.sources[0].next_at < 300_000 * ms);

        // Or the next request went out first.
        c = waiting;
        _ = c.next(200_000 * ms, prng.random()).?;
        try testing.expectEqual(k.code, c.confirmedKiss().?.code);
        try testing.expect(c.sources[0].nonce != null);
    }
}

test "requests with the largest cookies fit a datagram; without cookies there is none" {
    var s: nts.Session = .{ .c2s = @splat(1), .s2c = @splat(2) };
    for (&s.cookies) |*c| c.* = .{ .len = nts.max_cookie_len, .bytes = @splat(7) };
    s.count = 1;
    var prng = std.Random.DefaultPrng.init(1);
    var out: [packet.max_datagram]u8 = undefined;
    const header: [48]u8 = @splat(0);
    const sent = try s.protect(&header, prng.random(), &out);
    // 48 + 36, the cookie and three placeholders of 260, 40.
    try testing.expectEqual(@as(usize, 1164), sent.len);
    try testing.expectError(error.NoCookies, s.protect(&header, prng.random(), &out));

    // A fifth field of 236 would end at 1264, leaving no room for the authenticator.
    s.cookies[0].len = 232;
    s.count = 1;
    try testing.expectEqual(@as(usize, 84 + 4 * 236 + 40), (try s.protect(&header, prng.random(), &out)).len);
}

test "an answer sealed with the right key but without the unique identifier is refused" {
    var l: Line = .{};
    var s = try recorded(&l, 0);
    var d: [88]u8 = @splat(0);
    d[0..48].* = l.words[2][0..48].*;
    d[48..56].* = .{ 0x04, 0x04, 0, 40, 0, 16, 0, 16 };
    Siv.encrypt(&.{}, d[72..88], &.{}, d[0..48], d[56..72], s.s2c);
    try testing.expectEqual(nts.Verdict.bad, s.verify(&d));
}

test "two unique identifiers, a kiss with none, and more cookies than there is room for" {
    var l: Line = .{};
    var s = try recorded(&l, 0);
    const id = "\x01\x04\x00\x24".* ++ s.unique_id;
    var d: [160]u8 = @splat(0);
    d[0..48].* = l.words[2][0..48].*;
    d[48..84].* = id;
    d[84..120].* = id;
    d[120..128].* = .{ 0x04, 0x04, 0, 40, 0, 16, 0, 16 };
    Siv.encrypt(&.{}, d[144..160], &.{}, d[0..120], d[128..144], s.s2c);
    try testing.expectEqual(nts.Verdict.bad, s.verify(&d));

    s.count = nts.max_cookies;
    const first = s.cookies[0];
    try testing.expectEqual(nts.Verdict.authentic, s.verify(l.words[2]));
    try testing.expectEqual(nts.max_cookies, s.count);
    try testing.expectEqualSlices(u8, first.slice(), s.cookies[0].slice());

    try l.read("nak", 0);
    s.outstanding = true;
    try testing.expectEqual(nts.Verdict.bad, s.verify(l.words[1][0..48]));
}

test "random and mutated NTS input never crashes" {
    var l: Line = .{};
    var s = try recorded(&l, 0);
    var k: Line = .{};
    try k.read("ke", 0);
    var prng = std.Random.DefaultPrng.init(99);
    const random = prng.random();
    for (0..20_000) |i| {
        var b: [1400]u8 = undefined;
        random.bytes(&b);
        const base = if (i % 2 == 0) l.words[2] else k.words[1];
        @memcpy(b[0..base.len], base);
        // Mostly lengths and types: the first bytes of fields and records.
        for (0..random.uintLessThan(usize, 4)) |_| b[random.uintLessThan(usize, 130)] = random.int(u8);
        const n = random.uintAtMost(usize, b.len);
        _ = nts.parseResponse(b[0..n]) catch {};
        const before = s.count;
        if (s.verify(b[0..n]) != .bad) s = try recorded(&l, 0) else try testing.expectEqual(before, s.count);
    }
    // Hostile plaintext under a valid key: a server that has gone bad.
    for (0..5_000) |_| {
        var inner: [256]u8 = undefined;
        random.bytes(&inner);
        for (0..8) |j| inner[j * 32 + 2] = 0;
        const len = random.uintAtMost(usize, inner.len);
        var d: [600]u8 = @splat(0);
        d[0..48].* = l.words[2][0..48].*;
        d[48..84].* = "\x01\x04\x00\x24".* ++ s.unique_id;
        const padded = std.mem.alignForward(usize, len, 4);
        std.mem.writeInt(u16, d[84..86], 0x0404, .big);
        std.mem.writeInt(u16, d[86..88], @intCast(40 + padded), .big);
        std.mem.writeInt(u16, d[88..90], 16, .big);
        std.mem.writeInt(u16, d[90..92], @intCast(16 + len), .big);
        Siv.encrypt(d[124..][0..len], d[108..124], inner[0..len], d[0..84], d[92..108], s.s2c);
        s.outstanding = true;
        s.count = 0;
        try testing.expectEqual(nts.Verdict.authentic, s.verify(d[0 .. 124 + padded]));
        try testing.expect(s.count <= nts.max_cookies);
    }
}

test "fuzz: key establishment answers" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            try answer(buf[0..n]);
            // The same bytes as changes to chronyd's answer, which get past the first records.
            var l: Line = .{};
            try l.read("ke", 0);
            var good: [2048]u8 = undefined;
            const len = l.words[1].len;
            @memcpy(good[0..len], l.words[1]);
            var i: usize = 0;
            while (i + 2 < n) : (i += 3) good[std.mem.readInt(u16, buf[i..][0..2], .little) % len] ^= buf[i + 2];
            try answer(good[0..len]);
        }
        fn answer(bytes: []const u8) !void {
            const r = nts.parseResponse(bytes) catch return;
            if (r.server) |h| try testing.expect(h.len != 0 and h.len <= 253);
            if (r.port) |p| try testing.expect(p != 0);
            const s: nts.Session = .init(@splat(1), @splat(2), &r);
            try testing.expect(s.count != 0 and s.count <= nts.max_cookies);
        }
    }.one, .{});
}

test "fuzz: protected answers" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var l: Line = .{};
            var s = try recorded(&l, 0);
            const before = s.count;
            var d: [2048]u8 = undefined;
            const len = l.words[2].len;
            @memcpy(d[0..len], l.words[2]);
            var i: usize = 0;
            while (i + 2 < n) : (i += 3) d[std.mem.readInt(u16, buf[i..][0..2], .little) % len] ^= buf[i + 2];
            // Nobody without the key makes an answer that counts.
            if (s.verify(d[0..len]) == .authentic) try testing.expectEqualSlices(u8, l.words[2], d[0..len]) else try testing.expectEqual(before, s.count);
            // A server that has the key and seals anything at all.
            s = try recorded(&l, 0);
            const inner = buf[0 .. n & ~@as(usize, 3)];
            d[48..84].* = "\x01\x04\x00\x24".* ++ s.unique_id;
            std.mem.writeInt(u16, d[84..86], 0x0404, .big);
            std.mem.writeInt(u16, d[86..88], @intCast(40 + inner.len), .big);
            std.mem.writeInt(u16, d[88..90], 16, .big);
            std.mem.writeInt(u16, d[90..92], @intCast(16 + inner.len), .big);
            Siv.encrypt(d[124..][0..inner.len], d[108..124], inner, d[0..84], d[92..108], s.s2c);
            try testing.expectEqual(nts.Verdict.authentic, s.verify(d[0 .. 124 + inner.len]));
            try testing.expect(s.count <= nts.max_cookies);
        }
    }.one, .{});
}
