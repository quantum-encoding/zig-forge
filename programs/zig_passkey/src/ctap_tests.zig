//! Tests of the client for authenticators: recordings of a real one, vectors from another
//! client, and authenticators that do not keep to the rules.

const std = @import("std");
const pk = @import("zig_passkey");
const session = @import("session.zig");
const cbor = pk.cbor;
const ctap = pk.ctap;
const hid = pk.ctaphid;
const Authenticator = pk.Authenticator;
const Transport = pk.authenticator.Transport;
const t = std.testing;

const recordings = [_]struct { pk.pin.Protocol, []const u8 }{
    .{ .one, @embedFile("canokey-session-1.txt") },
    .{ .two, @embedFile("canokey-session-2.txt") },
};

fn unhex(buffer: []u8, text: []const u8) []u8 {
    return std.fmt.hexToBytes(buffer, text) catch unreachable;
}

/// Answers with a recording, and insists on being asked what was asked then.
const Replay = struct {
    lines: std.mem.TokenIterator(u8, .scalar),
    random: session.Repeatable,
    now: u64 = 0,
    /// Changes the report with this number.
    damage: ?struct { report: usize, at: usize, to: u8 } = null,
    reports: usize = 0,

    fn transport(r: *Replay) Transport {
        return .{ .context = r, .writeReport = write, .readReport = read, .nowMs = clock, .random = fill };
    }

    fn write(context: *anyopaque, report: []const u8) error{TransportFailed}!void {
        const r: *Replay = @ptrCast(@alignCast(context));
        const line = r.lines.next() orelse return error.TransportFailed;
        var want: [64]u8 = @splat(0);
        _ = unhex(&want, line[2..]);
        if (line[0] != '>' or !std.mem.eql(u8, &want, report)) return error.TransportFailed;
    }

    fn read(context: *anyopaque, buffer: *[64]u8, timeout_ms: u32) error{TransportFailed}!?[]const u8 {
        const r: *Replay = @ptrCast(@alignCast(context));
        const line = r.lines.peek() orelse "";
        if (line.len == 0 or line[0] != '<') {
            r.now += timeout_ms;
            return null;
        }
        _ = r.lines.next();
        r.now += 1;
        buffer.* = @splat(0);
        _ = unhex(buffer, line[2..]);
        if (r.damage) |d| if (d.report == r.reports) {
            buffer[d.at] = d.to;
        };
        r.reports += 1;
        return buffer;
    }

    fn clock(context: *anyopaque) u64 {
        const r: *Replay = @ptrCast(@alignCast(context));
        return r.now;
    }

    fn fill(context: *anyopaque, buffer: []u8) void {
        const r: *Replay = @ptrCast(@alignCast(context));
        r.random.fill(buffer);
    }
};

fn replay(r: *Replay, protocol: pk.pin.Protocol) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var a: Authenticator = undefined;
    try a.open(r.transport(), .{});
    defer a.close();
    try session.run(arena.allocator(), &a, protocol);
}

test "a session with CanoKey, PIN protocols one and two" {
    for (recordings) |x| {
        var r: Replay = .{ .lines = std.mem.tokenizeScalar(u8, x[1], '\n'), .random = .{ .seed = @intFromEnum(x[0]) } };
        errdefer std.debug.print("protocol {t}, before {s}\n", .{ x[0], r.lines.rest()[0..@min(r.lines.rest().len, 200)] });
        try replay(&r, x[0]);
        try t.expectEqual(null, r.lines.next());
    }
}

test "a session with damaged reports ends" {
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const rounds = if (@import("builtin").mode == std.builtin.OptimizeMode.Debug) 1 else 400;
    for (recordings) |x| {
        const total = std.mem.count(u8, x[1], "< ");
        for (0..rounds) |_| {
            var r: Replay = .{
                .lines = std.mem.tokenizeScalar(u8, x[1], '\n'),
                .random = .{ .seed = @intFromEnum(x[0]) },
                .damage = .{ .report = random.uintLessThan(usize, total), .at = random.uintLessThan(usize, 64), .to = random.int(u8) },
            };
            replay(&r, x[0]) catch {};
        }
    }
}

test "PIN protocols, against python-fido2" {
    var lines = std.mem.tokenizeScalar(u8, @embedFile("pin.txt"), '\n');
    var n: usize = 0;
    while (lines.next()) |line| : (n += 1) {
        errdefer std.debug.print("line {d}\n", .{n + 1});
        var bufs: [9][128]u8 = undefined;
        var c: [9][]const u8 = undefined;
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const protocol: pk.pin.Protocol = if (words.next().?[0] == '1') .one else .two;
        for (&c, &bufs) |*column, *b| column.* = unhex(b, words.next().?);
        const private, const peer, const sent, const shared, const iv, const text, const encrypted, const mac, const token_mac = c;
        var s: pk.pin.Secret = try .agree(protocol, try cbor.parse(peer, .ctap2), private[0..32]);
        try t.expectEqualSlices(u8, shared[0..32], &s.hmac_key);
        try t.expectEqualSlices(u8, shared[shared.len - 32 ..], &s.aes_key);
        var key_buffer: [80]u8 = undefined;
        var e: cbor.Encoder = .init(&key_buffer);
        try s.writeKey(&e);
        try t.expectEqualSlices(u8, sent, try e.finish());
        var out: [80]u8 = undefined;
        s.encrypt(out[0..encrypted.len], text, iv[0..16]);
        try t.expectEqualSlices(u8, encrypted, out[0..encrypted.len]);
        try t.expectEqualSlices(u8, text, try s.decrypt(&out, encrypted));
        try t.expectEqualSlices(u8, mac, s.authenticate(&.{ encrypted[0..5], encrypted[5..] }).slice());
        // Tokens have 32 bytes, or 16 with protocol one.
        if (text.len == 32 or (text.len == 16 and protocol == .one)) {
            var token = try s.openToken(encrypted);
            try t.expectEqualSlices(u8, text, token.bytes[0..token.len]);
            token.erase();
            try t.expect(std.mem.allEqual(u8, &token.bytes, 0));
        } else try t.expectError(error.BadCiphertext, s.openToken(encrypted));
        for ([_]usize{ 1, 15, encrypted.len - 1 }) |len| try t.expectError(error.BadCiphertext, s.openToken(encrypted[0..len]));
        const token: pk.pin.Token = .{ .protocol = protocol, .bytes = shared[0..32].*, .len = 32 };
        try t.expectEqualSlices(u8, token_mac, token.authenticate(&.{text}).slice());

        // Keys that are not what they should be.
        const E = struct { []const u8, []const u8 };
        for ([_]E{
            .{ "\xa5\x01\x02\x03\x38\x18\x20\x01", "\xa5\x01\x02\x03\x38\x18\x20\x02" },
            .{ "\xa5\x01\x02\x03\x38\x18\x20\x01", "\xa5\x01\x01\x03\x38\x18\x20\x01" },
            .{ "\xa5\x01\x02\x03\x38\x18\x20\x01", "\xa5\x01\x02\x03\x38\x19\x20\x01" },
            .{ peer[peer.len - 1 ..], &.{peer[peer.len - 1] ^ 1} }, // off the curve
        }) |x| {
            var bad: [128]u8 = undefined;
            @memcpy(bad[0..peer.len], peer);
            const at = if (x[0].len == 1) peer.len - 1 else std.mem.find(u8, peer, x[0]).?;
            @memcpy(bad[at..][0..x[1].len], x[1]);
            try t.expectError(error.BadPeerKey, pk.pin.Secret.agree(protocol, try cbor.parse(bad[0..peer.len], .ctap2), private[0..32]));
        }
        // The point at infinity in the spelling of some libraries.
        var zeros: [128]u8 = undefined;
        @memcpy(zeros[0..peer.len], peer);
        @memset(zeros[peer.len - 32 ..][0..32], 0);
        @memset(zeros[peer.len - 32 - 3 - 32 ..][0..32], 0);
        try t.expectError(error.BadPeerKey, pk.pin.Secret.agree(protocol, try cbor.parse(zeros[0..peer.len], .ctap2), private[0..32]));
        for ([_][32]u8{ @splat(0), @splat(0xff) }) |r| try t.expectError(error.BadRandom, pk.pin.Secret.agree(protocol, try cbor.parse(peer, .ctap2), &r));
        s.erase();
        try t.expect(std.mem.allEqual(u8, &s.hmac_key, 0) and std.mem.allEqual(u8, &s.aes_key, 0));
    }
    try t.expectEqual(8, n);
}

test "new PINs" {
    const padded = pk.pin.padded;
    try t.expectError(error.PinTooShort, padded("123", 4));
    try t.expectError(error.PinTooShort, padded("\u{e4}\u{f6}\u{fc}", 4)); // 6 bytes
    try t.expectError(error.PinTooShort, padded("12345", 6));
    try t.expectError(error.PinTooShort, padded("123", 0));
    try t.expectError(error.PinTooLong, padded(&@as([64]u8, @splat('1')), 4));
    try t.expectError(error.BadPin, padded("1234\xff", 4));
    try t.expectError(error.BadPin, padded("1234\x00", 4));
    try t.expectEqualStrings("1234" ++ @as([60]u8, @splat(0)), &try padded("1234", 4));
    _ = try padded(&@as([63]u8, @splat('1')), 4);
}

test "messages in reports" {
    var payload: [7610]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @truncate(i *% 31);
    try t.expectEqual(7609, hid.maxMessage(64));
    for ([_]u8{ 64, 32, 8 }) |size| for ([_]usize{ 0, 1, 2, 57, 58, 116, 117, 385, 7609 }) |len| {
        if (len > hid.maxMessage(size)) continue;
        var buffer: [7609]u8 = undefined;
        var c: hid.Channel = .{ .buffer = &buffer, .report_size = size, .id = 0x01020304 };
        var packets = try c.start(.cbor, payload[0..len]);
        var report: [64]u8 = undefined;
        var n: usize = 0;
        while (packets.next(&report)) |r| : (n += 1) {
            try t.expectEqual(size, r.len);
            const got = try c.receive(r);
            if (got == .message) {
                try t.expectEqualSlices(u8, payload[0..len], got.message);
                try t.expectEqual(null, packets.next(&report));
            } else try t.expect(got == .nothing);
        }
        const rest = len -| (size - 7);
        try t.expectEqual(1 + (rest + size - 6) / (size - 5), n);
        try t.expectEqual(null, c.waiting);
    };
    var c: hid.Channel = .{ .buffer = &.{}, .id = 1 };
    try t.expectError(error.RequestTooLong, c.start(.cbor, &payload));
    c.id = hid.broadcast;
    try t.expectError(error.NotOpen, c.start(.cbor, ""));
}

fn packet(comptime text: []const u8) [64]u8 {
    @setEvalBranchQuota(4000);
    var out: [64]u8 = @splat(0);
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

test "what a channel takes" {
    var buffer: [100]u8 = undefined;
    var c: hid.Channel = .{ .buffer = &buffer };
    const nonce = [8]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const good = packet("ffffffff860011" ++ "0102030405060708" ++ "0a0b0c0d" ++ "02050607" ++ "05");
    try t.expect(try c.receive(&good) == .nothing); // nothing was asked
    _ = c.open(nonce);
    try t.expect(try c.receive(&packet("ffffffff860011" ++ "0102030405060709" ++ "0a0b0c0d" ++ "02050607" ++ "05")) == .nothing); // for another
    try t.expect(try c.receive(&packet("ffffffff860010" ++ "0102030405060708" ++ "0a0b0c0d" ++ "02050607" ++ "05")) == .nothing); // too short
    try t.expect(try c.receive(&packet("ffffffff900001")) == .nothing);
    try t.expect(try c.receive(&good) == .opened);
    try t.expectEqual(0x0a0b0c0d, c.id);
    try t.expectEqual([3]u8{ 5, 6, 7 }, c.version);
    try t.expect(c.capabilities.wink and c.capabilities.cbor and !c.capabilities.no_msg);
    for ([_][]const u8{
        &packet("ffffffff860011" ++ "0102030405060708" ++ "00000000" ++ "02050607" ++ "05"),
        &packet("ffffffff860011" ++ "0102030405060708" ++ "ffffffff" ++ "02050607" ++ "05"),
    }) |x| {
        var other: hid.Channel = .{ .buffer = &buffer };
        _ = other.open(nonce);
        try t.expectError(error.BadPacket, other.receive(x));
    }
    // Opened again, it must stay the same channel.
    _ = c.open(nonce);
    try t.expectError(error.BadPacket, c.receive(&packet("0a0b0c0d860011" ++ "0102030405060708" ++ "0a0b0c0e" ++ "02050607" ++ "05")));
    _ = c.open(nonce);
    try t.expect(try c.receive(&packet("0a0b0c0d860012" ++ "0102030405060708" ++ "0a0b0c0d" ++ "02050607" ++ "05ff")) == .opened); // longer

    const first = packet("0a0b0c0d900041" ++ "00");
    const S = struct { []const []const u8, hid.Channel.Error };
    for ([_]S{
        .{ &.{ &first, &packet("0a0b0c0d01") }, error.BadPacket }, // sequence
        .{ &.{ &first, &first }, error.BadPacket },
        .{ &.{ &first, &packet("0a0b0c0dbb000101") }, error.BadPacket },
        .{ &.{&packet("0a0b0c0d810001")}, error.BadPacket }, // the answer to a ping
        .{ &.{&packet("0a0b0c0d900065")}, error.ResponseTooLong },
        .{ &.{&packet("0a0b0c0dbb000201")}, error.BadPacket },
        .{ &.{&packet("0a0b0c0dbf000206")}, error.BadPacket },
        .{ &.{first[0..63]}, error.BadPacket },
        .{ &.{""}, error.BadPacket },
    }) |x| {
        _ = try c.start(.cbor, "\x04");
        for (x[0][0 .. x[0].len - 1]) |r| try t.expect(try c.receive(r) == .nothing);
        try t.expectError(x[1], c.receive(x[0][x[0].len - 1]));
        try t.expect(try c.receive(&first) == .nothing);
    }
    _ = try c.start(.cbor, "\x04");
    try t.expect(try c.receive(&packet("0a0b0c0d00")) == .nothing); // left over
    try t.expect(try c.receive(&packet("0a0b0c0e900001")) == .nothing); // another channel
    try t.expectEqual(.user_presence_needed, (try c.receive(&packet("0a0b0c0dbb000102"))).keepalive);
    try t.expectEqual(.channel_busy, (try c.receive(&packet("0a0b0c0dbf000106"))).refused);
    try t.expectEqual(null, c.waiting);
}

test "HID report descriptors" {
    var buf: [64]u8 = undefined;
    // Section 11.2.8.2, with 64 bytes each way.
    const fido = unhex(&buf, "06d0f10901a1010920150026ff007508954081020921150026ff00750895409102c0");
    try t.expectEqual(hid.Interface{ .input_size = 64, .output_size = 64 }, hid.interface(fido).?);
    for (0..fido.len - 1) |n| try t.expectEqual(null, hid.interface(fido[0..n]));
    var buf2: [64]u8 = undefined;
    // A keyboard's, from the HID specification's appendix E.6.
    try t.expectEqual(null, hid.interface(unhex(&buf2, "05010906a101050719e029e71500250175019508810295017508810195057501050819012905910295017503910195067508150025650507190029658100c0")));
    for ([_][2][]const u8{ .{ "\x09\x01", "\x09\x02" }, .{ "\xa1\x01", "\xa1\x02" }, .{ "\xd0\xf1", "\xd1\xf1" }, .{ "\x95\x40", "\x95\x01" }, .{ "\x75\x08", "\xfe\x08" } }) |e| {
        var bad: [64]u8 = undefined;
        @memcpy(bad[0..fido.len], fido);
        @memcpy(bad[std.mem.find(u8, fido, e[0]).?..][0..2], e[1]);
        try t.expectEqual(null, hid.interface(bad[0..fido.len]));
    }
    try t.expectEqual(null, hid.interface(unhex(&buf2, "06d0f10901a10177ffffffff97ffffffff8102c0")));
}

/// An authenticator that opens channels properly and answers CBOR requests with what it is given.
const Scripted = struct {
    /// The status and CBOR for each request in turn.
    answers: []const []const u8,
    behaviour: enum { answers, busy, deaf, keepalive, replugged } = .answers,
    now: u64 = 0,
    asked: usize = 0,
    cancelled: usize = 0,
    opened: usize = 0,
    capabilities: u8 = 0x04,
    packets: ?hid.Packets = null,
    payload: [17]u8 = undefined,

    fn transport(s: *Scripted) Transport {
        return .{ .context = s, .writeReport = write, .readReport = read, .nowMs = clock, .random = fill };
    }

    fn write(context: *anyopaque, r: []const u8) error{TransportFailed}!void {
        const s: *Scripted = @ptrCast(@alignCast(context));
        switch (r[4]) {
            0x86 => {
                s.opened += 1;
                if (s.behaviour == .replugged and r[0] != 0xff) {
                    s.packets = .{ .channel = 9, .command = .@"error", .payload = "\x0b", .size = 64 };
                    return;
                }
                s.payload = r[7..15].* ++ [_]u8{ 0, 0, 0, 9, 2, 0, 0, 0, s.capabilities };
                s.packets = .{ .channel = std.mem.readInt(u32, r[0..4], .big), .command = .init, .payload = &s.payload, .size = 64 };
            },
            0x90 => {
                if (s.asked == s.answers.len) return error.TransportFailed;
                s.packets = .{ .channel = 9, .command = .cbor, .payload = s.answers[s.asked], .size = 64 };
                s.asked += 1;
                if (s.asked == 1) return;
                switch (s.behaviour) {
                    .answers, .replugged => {},
                    .busy => s.packets = .{ .channel = 9, .command = .@"error", .payload = "\x06", .size = 64 },
                    .deaf, .keepalive => s.packets = null,
                }
            },
            0x91 => {
                s.cancelled += 1;
                if (s.behaviour == .keepalive) s.packets = .{ .channel = 9, .command = .cbor, .payload = "\x2d", .size = 64 };
            },
            else => {},
        }
    }

    fn read(context: *anyopaque, buffer: *[64]u8, timeout_ms: u32) error{TransportFailed}!?[]const u8 {
        const s: *Scripted = @ptrCast(@alignCast(context));
        s.now += 10;
        if (s.packets) |*p| if (p.next(buffer)) |r| return r;
        if (s.behaviour == .keepalive and s.asked > 1) {
            buffer.* = packet("00000009bb000102");
            return buffer;
        }
        s.now += timeout_ms;
        return null;
    }

    fn clock(context: *anyopaque) u64 {
        const s: *Scripted = @ptrCast(@alignCast(context));
        return s.now;
    }

    fn fill(_: *anyopaque, buffer: []u8) void {
        @memset(buffer, 7);
    }
};

const plain_info = "\x00\xa2\x01\x81\x68FIDO_2_0\x03\x50" ++ @as([16]u8, @splat(0));
const hash: [32]u8 = @splat(3);
const get: ctap.GetAssertion = .{ .rp_id = "example.org", .client_data_hash = &hash };

fn stopAtOnce(_: *anyopaque, state: hid.KeepAlive) bool {
    return state != .user_presence_needed;
}

test "authenticators that keep the client waiting" {
    var a: Authenticator = undefined;
    var u2f: Scripted = .{ .answers = &.{}, .capabilities = 0 };
    try t.expectError(error.NotCtap2, a.open(u2f.transport(), .{}));

    var deaf: Scripted = .{ .answers = &.{ plain_info, "", "\x2e" }, .behaviour = .deaf };
    try a.open(deaf.transport(), .{});
    try t.expectError(error.TimedOut, a.getAssertion(get, null));
    try t.expect(deaf.now >= 61_000 and deaf.now < 62_000);
    try t.expectEqual(1, deaf.cancelled);
    // Afterwards it begins with a new channel.
    deaf.behaviour = .answers;
    try t.expectError(error.Status, a.getAssertion(get, null));
    try t.expectEqual(.no_credentials, a.status);
    try t.expectEqual(2, deaf.opened);

    // Unplugged and back, it does not know the channel: the second try asks for a new one.
    var back: Scripted = .{ .answers = &.{ plain_info, "", "\x2e", "\x2e" }, .behaviour = .deaf };
    try a.open(back.transport(), .{});
    try t.expectError(error.TimedOut, a.getAssertion(get, null));
    back.behaviour = .replugged;
    try t.expectError(error.Refused, a.getAssertion(get, null));
    try t.expectError(error.Status, a.getAssertion(get, null));

    // Keepalives do not make the wait longer.
    var slow: Scripted = .{ .answers = &.{ plain_info, "" }, .behaviour = .keepalive };
    try a.open(slow.transport(), .{});
    try t.expectError(error.TimedOut, a.getAssertion(get, null));
    try t.expect(slow.now >= 60_000 and slow.now < 61_000);
    try t.expectEqual(1, slow.cancelled);

    var stopped: Scripted = .{ .answers = &.{ plain_info, "" }, .behaviour = .keepalive };
    try a.open(stopped.transport(), .{ .progress = stopAtOnce });
    try t.expectError(error.TimedOut, a.getAssertion(get, null));
    try t.expect(stopped.now < 1_000);

    var busy: Scripted = .{ .answers = &.{ plain_info, "" }, .behaviour = .busy };
    try a.open(busy.transport(), .{});
    try t.expectError(error.Refused, a.getAssertion(get, null));
    try t.expectEqual(.channel_busy, a.refusal);
    try t.expectEqual(1, busy.opened);

    // Larger than it takes: not sent at all.
    var small: Scripted = .{ .answers = &.{plain_info} };
    try a.open(small.transport(), .{});
    try t.expectError(error.RequestTooLong, a.getAssertion(.{ .rp_id = "example.org", .client_data_hash = &hash, .allow = &.{&@as([1000]u8, @splat(1))} }, null));
    try t.expectEqual(1, small.asked);
    var bad = get;
    bad.rp_id = "\xff";
    try t.expectError(error.BadRequest, a.getAssertion(bad, null));
    bad = get;
    bad.extensions = try cbor.parse("\xa2\x61b\xf5\x61a\xf5", .{});
    try t.expectError(error.BadRequest, a.getAssertion(bad, null));
    try t.expectEqual(1, small.asked);
    // A PIN that cannot be right is not sent.
    a.info.client_pin = true;
    a.info.protocol = .one;
    try t.expectError(error.PinTooShort, a.tokenFromPin("", .{}, null));
    try t.expectError(error.PinTooShort, a.changePin("123", "12345"));
    a.info.client_pin = null;
    try t.expectEqual(1, small.asked);
    try t.expectError(error.NotSupported, a.setPin("12345"));
    try t.expectError(error.NotSupported, a.tokenFromPin("12345", .{}, null));
    try t.expectError(error.NotSupported, a.tokenFromUv(.{}, null));
    try t.expectError(error.NotSupported, a.select());
    try t.expectError(error.NotSupported, a.wink());
}

test "authenticatorGetInfo" {
    const I = ctap.Info;
    const least = plain_info[1..];
    const i: I = try .parse(least);
    try t.expect(i.fido_2_0 and !i.fido_2_1 and i.client_pin == null and i.protocol == null);
    try t.expectEqual(1024, i.max_message);
    const aaguid = "\x03\x50" ++ @as([16]u8, @splat(0));
    const v = "\x01\x81\x68FIDO_2_1";
    const with_pin: I = try .parse("\xa3" ++ v ++ aaguid ++ "\x04\xa1\x69clientPin\xf4");
    try t.expect(with_pin.fido_2_1 and with_pin.client_pin == false and with_pin.protocol == .one);
    const lists = struct { []const u8, ?pk.pin.Protocol };
    inline for ([_]lists{ .{ "\x82\x02\x01", .two }, .{ "\x82\x01\x02", .one }, .{ "\x83\x03\x02\x01", .two }, .{ "\x81\x18\x63", null } }) |x|
        try t.expectEqual(x[1], (try I.parse("\xa3" ++ v ++ aaguid ++ "\x06" ++ x[0])).protocol);
    inline for (.{
        "",
        "\xa0",
        "\x80",
        "\xa1" ++ v,
        "\xa1" ++ aaguid,
        "\xa2" ++ v ++ "\x03\x4f" ++ @as([15]u8, @splat(0)),
        "\xa2" ++ v ++ aaguid ++ "\x00",
        "\xa2\x01\x81\x01" ++ aaguid,
        "\xa3" ++ v ++ aaguid ++ "\x04\xa1\x69clientPin\x01",
        "\xa3" ++ v ++ aaguid ++ "\x05\x20",
        "\xa3" ++ v ++ aaguid ++ "\x06\x81\x61a",
        "\xa3" ++ v ++ aaguid ++ "\x03\x40",
    }) |bad| try t.expectError(error.BadResponse, I.parse(bad));
}

/// The first response in a recording to a request with this command.
fn recorded(buffer: []u8, command: u8, skip: usize) ![]const u8 {
    var lines = std.mem.tokenizeScalar(u8, recordings[0][1], '\n');
    var c: hid.Channel = .{ .buffer = buffer };
    var left = skip;
    while (lines.next()) |line| {
        var r: [64]u8 = @splat(0);
        _ = unhex(&r, line[2..]);
        if (line[0] == '>') {
            if (r[4] != 0x90 or r[7] != command) continue;
            c.id = std.mem.readInt(u32, r[0..4], .big);
            _ = try c.start(.cbor, "");
        } else switch (try c.receive(&r)) {
            .message => |m| if (m[0] == 0) {
                if (left == 0) return m[1..];
                left -= 1;
            },
            else => {},
        }
    }
    return error.NotFound;
}

test "responses must answer the request" {
    var buffer: [2048]u8 = undefined;
    const make: ctap.MakeCredential = .{ .client_data_hash = &hash, .rp_id = "example.org", .user = .{ .id = "\x01" }, .algorithms = &.{.es256} };
    const made = try recorded(&buffer, 1, 0);
    _ = try ctap.Created.parse(made, &make);
    var other = make;
    other.rp_id = "example.com";
    try t.expectError(error.BadResponse, ctap.Created.parse(made, &other));
    other = make;
    other.algorithms = &.{.eddsa};
    try t.expectError(error.BadResponse, ctap.Created.parse(made, &other));

    var buffer2: [2048]u8 = undefined;
    const asserted = try recorded(&buffer2, 2, 0);
    const first: ctap.Assertion = try .parse(asserted, &get);
    try t.expectEqual(2, first.credentials);
    var request = get;
    request.allow = &.{first.credential_id};
    _ = try ctap.Assertion.parse(asserted, &request);
    request.allow = &.{ "another", "one" };
    try t.expectError(error.BadResponse, ctap.Assertion.parse(asserted, &request));
    request = get;
    request.rp_id = "example.com";
    try t.expectError(error.BadResponse, ctap.Assertion.parse(asserted, &request));
    request = get;
    request.user_presence = false;
    try t.expectError(error.BadResponse, ctap.Assertion.parse(asserted, &request));

    // Without the credential, which goes only if one was allowed; then without a user, too.
    const map = (try cbor.parse(asserted, .{})).map().?;
    var small: [1024]u8 = undefined;
    for ([_]bool{ true, false }) |with_user| {
        var e: cbor.Encoder = .init(&small);
        try e.map(if (with_user) 3 else 2);
        for ([_]i64{ 2, 3 }) |k| {
            try e.integer(k);
            try e.raw(map.getInt(k).?.raw);
        }
        if (with_user) {
            try e.integer(4);
            try e.raw(map.getInt(4).?.raw);
        }
        const bytes = small[0..e.end];
        request = get;
        try t.expectError(error.BadResponse, ctap.Assertion.parse(bytes, &request));
        request.allow = &.{"it"};
        try t.expectEqualStrings("it", (try ctap.Assertion.parse(bytes, &request)).credential_id);
        request.allow = &.{ "it", "or" };
        try t.expectError(error.BadResponse, ctap.Assertion.parse(bytes, &request));
    }

    // A credential that was found without its ID comes with its user.
    {
        var e: cbor.Encoder = .init(&small);
        try e.map(3);
        for ([_]i64{ 1, 2, 3 }) |k| {
            try e.integer(k);
            try e.raw(map.getInt(k).?.raw);
        }
        try t.expectError(error.BadResponse, ctap.Assertion.parse(small[0..e.end], &get));
        request = get;
        request.allow = &.{first.credential_id};
        _ = try ctap.Assertion.parse(small[0..e.end], &request);
    }

    // Asked for verification, the authenticator must say that it did it.
    var a: Authenticator = undefined;
    var token: pk.pin.Token = .{ .protocol = .one, .bytes = @splat(1), .len = 32 };
    var answer: [2048]u8 = undefined;
    answer[0] = 0;
    @memcpy(answer[1..][0..asserted.len], asserted);
    const flags = 1 + @intFromPtr(first.data.raw.ptr) - @intFromPtr(asserted.ptr) + 32;
    for ([_]u8{ 0x05, 0x01 }) |value| {
        answer[flags] = value;
        var s: Scripted = .{ .answers = &.{ plain_info, answer[0 .. 1 + asserted.len] } };
        try a.open(s.transport(), .{});
        const got = a.getAssertion(get, &token);
        if (value == 0x05) _ = try got else try t.expectError(error.BadResponse, got);

        // The way without a token, as in CTAP 2.0.
        s = .{ .answers = &.{ plain_info, answer[0 .. 1 + asserted.len] } };
        try a.open(s.transport(), .{});
        var uv = get;
        uv.user_verification = true;
        const without = a.getAssertion(uv, null);
        if (value == 0x05) _ = try without else try t.expectError(error.BadResponse, without);

        // The assertions after the first one, too.
        var before = answer;
        before[flags] = 0x05;
        s = .{ .answers = &.{ plain_info, before[0 .. 1 + asserted.len], answer[0 .. 1 + asserted.len], answer[0 .. 1 + asserted.len] } };
        try a.open(s.transport(), .{});
        _ = try a.getAssertion(get, &token);
        const next = a.nextAssertion(get);
        if (value == 0x05) _ = try next else try t.expectError(error.BadResponse, next);
        _ = try a.getAssertion(get, null);
    }
    const created: ctap.Created = try .parse(made, &make);
    @memcpy(answer[1..][0..made.len], made);
    const made_flags = 1 + @intFromPtr(created.data.raw.ptr) - @intFromPtr(made.ptr) + 32;
    for ([_]u8{ 0x45, 0x41 }) |value| {
        answer[made_flags] = value;
        var s: Scripted = .{ .answers = &.{ plain_info, answer[0 .. 1 + made.len] } };
        try a.open(s.transport(), .{});
        const got = a.makeCredential(make, &token);
        if (value == 0x45) _ = try got else try t.expectError(error.BadResponse, got);

        s = .{ .answers = &.{ plain_info, answer[0 .. 1 + made.len] } };
        try a.open(s.transport(), .{});
        var uv = make;
        uv.user_verification = true;
        const without = a.makeCredential(uv, null);
        if (value == 0x45) _ = try without else try t.expectError(error.BadResponse, without);
    }
}
