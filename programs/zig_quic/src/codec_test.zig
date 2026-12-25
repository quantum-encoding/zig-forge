//! Packet, frame and transport parameter codecs: the RFC's worked examples, a rejection for
//! each rule, and random bytes.
const std = @import("std");
const quic = @import("zig_quic");
const testing = std.testing;
const packet = quic.packet;
const frame = quic.frame;
const wire = quic.wire;

test "RFC 9000 A.1: variable-length integers" {
    const cases = [_]struct { b: []const u8, v: u64 }{
        .{ .b = &.{ 0xc2, 0x19, 0x7c, 0x5e, 0xff, 0x14, 0xe8, 0x8c }, .v = 151_288_809_941_952_652 },
        .{ .b = &.{ 0x9d, 0x7f, 0x3e, 0x7d }, .v = 494_878_333 },
        .{ .b = &.{ 0x7b, 0xbd }, .v = 15_293 },
        .{ .b = &.{0x25}, .v = 37 },
        .{ .b = &.{ 0x40, 0x25 }, .v = 37 },
    };
    for (cases) |c| {
        var r: wire.Reader = .init(c.b);
        try testing.expectEqual(c.v, try r.varint());
        try testing.expect(r.atEnd());
        for (0..c.b.len) |n| {
            var short: wire.Reader = .init(c.b[0..n]);
            try testing.expectError(error.Truncated, short.varint());
        }
        if (c.b.len == 2 and c.v == 37) continue;
        var buf: [8]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        try w.varint(c.v);
        try testing.expectEqualSlices(u8, c.b, w.written());
    }
}

test "RFC 9000 A.2 and A.3: packet number coding" {
    try testing.expectEqual(2, packet.pnLen(0xac5c02, 0xabe8b3));
    try testing.expectEqual(3, packet.pnLen(0xace8fe, 0xabe8b3));
    try testing.expectEqual(1, packet.pnLen(0, null));
    try testing.expectEqual(0xa82f9b32, packet.decodePn(0xa82f30ea + 1, 0x9b32, 2));
    // Both sides of the window, and the ends of the number space.
    try testing.expectEqual(0x1ff, packet.decodePn(0x201, 0xff, 1));
    try testing.expectEqual(0x300, packet.decodePn(0x281, 0x00, 1));
    try testing.expectEqual(0xff, packet.decodePn(0, 0xff, 1));
    try testing.expectEqual((1 << 62) - 1, packet.decodePn((1 << 62) - 1, 0xff, 1));
}

test "a truncated packet number is recovered for every length the encoder picks" {
    var prng: std.Random.DefaultPrng = .init(1);
    const rng = prng.random();
    for (0..20_000) |_| {
        const acked = rng.uintLessThan(u64, 1 << 40);
        const pn = acked + 1 + rng.uintLessThan(u64, @as(u64, 1) << rng.uintLessThan(u5, 23));
        const len = packet.pnLen(pn, acked);
        const low: u32 = @truncate(pn & ((@as(u64, 1) << (@as(u6, len) * 8)) - 1));
        // The receiver has seen something between the acknowledged packet and this one.
        const seen = acked + rng.uintLessThan(u64, pn - acked);
        try testing.expectEqual(pn, packet.decodePn(seen + 1, low, len));
    }
}

fn expectInvalid(b: []const u8, cid_len: usize) !void {
    try testing.expectError(error.InvalidPacket, packet.parse(b, cid_len));
}

test "reject: malformed packet headers" {
    try expectInvalid("", 0);
    // Fixed bit clear, short and long.
    try expectInvalid(&(.{0x00} ++ @as([40]u8, @splat(1))), 0);
    try expectInvalid(&(.{ 0x80, 0, 0, 0, 1, 0, 0, 0, 0x14 } ++ @as([20]u8, @splat(1))), 0);
    // Short header one byte too short to be sampled.
    try expectInvalid(&(.{0x40} ++ @as([8 + 19]u8, @splat(1))), 8);
    _ = try packet.parse(&(.{0x40} ++ @as([8 + 20]u8, @splat(1))), 8);
    // Connection ID of 21 bytes in version 1.
    try expectInvalid(&(.{ 0xc0, 0, 0, 0, 1, 21 } ++ @as([21]u8, @splat(1)) ++ .{ 0, 0, 0x14 } ++ @as([20]u8, @splat(1))), 0);
    // Length past the datagram, then exactly at it, then too short to be sampled.
    try expectInvalid(&(.{ 0xc0, 0, 0, 0, 1, 0, 0, 0, 0x15 } ++ @as([20]u8, @splat(1))), 0);
    _ = try packet.parse(&(.{ 0xc0, 0, 0, 0, 1, 0, 0, 0, 0x14 } ++ @as([20]u8, @splat(1))), 0);
    try expectInvalid(&(.{ 0xc0, 0, 0, 0, 1, 0, 0, 0, 0x13 } ++ @as([20]u8, @splat(1))), 0);
    // Token length past the end.
    try expectInvalid(&(.{ 0xc0, 0, 0, 0, 1, 0, 0, 0x3f } ++ @as([20]u8, @splat(1))), 0);
    // Retry without a token; Version Negotiation with no or a partial version.
    try expectInvalid(&(.{ 0xf0, 0, 0, 0, 1, 0, 0 } ++ @as([16]u8, @splat(1))), 0);
    try expectInvalid(&.{ 0x80, 0, 0, 0, 0, 0, 0 }, 0);
    try expectInvalid(&.{ 0x80, 0, 0, 0, 0, 0, 0, 1, 2, 3 }, 0);
}

test "an unknown version is reported with its connection IDs, up to 255 bytes long" {
    const p = try packet.parse(&(.{ 0x80, 0xba, 0xba, 0xba, 0xba, 200 } ++ @as([200]u8, @splat(7)) ++ .{ 1, 9 }), 0);
    try testing.expectEqual(0xbabababa, p.header.unsupported.version);
    try testing.expectEqual(200, p.header.unsupported.dcid.len);
    try testing.expectEqualSlices(u8, &.{9}, p.header.unsupported.scid);
}

test "Version Negotiation swaps the connection IDs and lists version 1" {
    var buf: [64]u8 = undefined;
    var w: wire.Writer = .init(&buf);
    try packet.writeVersionNegotiation(&w, "dst", "source", 0xff, 0x12345678);
    const vn = (try packet.parse(w.written(), 0)).header.version_negotiation;
    try testing.expectEqualStrings("source", vn.dcid);
    try testing.expectEqualStrings("dst", vn.scid);
    try testing.expect(vn.contains(packet.version_1));
    try testing.expect(vn.contains(0x1a3a5a7a));
}

fn parseOne(b: []const u8, space: packet.Space) !frame.Frame {
    var it: frame.Iterator = .init(b, space);
    const f = (try it.next()).?;
    try testing.expectEqual(null, try it.next());
    return f;
}

test "reject: malformed frames" {
    const bad = [_][]const u8{
        &.{0x1f}, // unknown type
        &.{ 0x40, 0x40 }, // unknown two-byte type
        &.{ 0x02, 5, 0, 0, 6 }, // first range below zero
        &.{ 0x02, 5, 0, 1, 0, 4, 0 }, // gap below zero
        &.{ 0x02, 5, 0, 1, 0, 0, 4 }, // range length below zero
        &.{ 0x02, 5, 0, 9, 0, 0, 0 }, // fewer ranges than counted
        &.{ 0x03, 5, 0, 0, 0, 1, 1 }, // ECN counts cut short
        &.{ 0x06, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 1, 0 }, // CRYPTO past 2^62-1
        &.{ 0x06, 0, 2, 0 }, // CRYPTO cut short
        &.{ 0x07, 0 }, // empty token
        &.{ 0x0e, 0, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 1, 0 }, // STREAM past 2^62-1
        &.{ 0x12, 0xd0, 0, 0, 0, 0, 0, 0, 1 }, // MAX_STREAMS over 2^60
        &.{ 0x17, 0xd0, 0, 0, 0, 0, 0, 0, 1 }, // STREAMS_BLOCKED over 2^60
        &(.{ 0x18, 1, 0, 0 } ++ @as([16]u8, @splat(0))), // empty connection ID
        &(.{ 0x18, 1, 0, 21 } ++ @as([37]u8, @splat(0))), // 21-byte connection ID
        &(.{ 0x18, 1, 2, 4 } ++ @as([20]u8, @splat(0))), // Retire Prior To over Sequence Number
        &.{ 0x1a, 1, 2, 3, 4, 5, 6, 7 }, // PATH_CHALLENGE cut short
        &.{ 0x1c, 1, 0, 5, 'a' }, // reason cut short
    };
    for (bad) |b| try testing.expectError(error.FrameEncodingError, parseOne(b, .application));
    // A frame type in more bytes than it needs.
    try testing.expectError(error.ProtocolViolation, parseOne(&.{ 0x40, 0x01 }, .application));
}

test "Table 3: which frames Initial and Handshake packets may carry" {
    const cases = [_]struct { b: []const u8, ok: bool }{
        .{ .b = &.{0x00}, .ok = true },
        .{ .b = &.{0x01}, .ok = true },
        .{ .b = &.{ 0x02, 0, 0, 0, 0 }, .ok = true },
        .{ .b = &.{ 0x04, 0, 0, 0 }, .ok = false },
        .{ .b = &.{ 0x05, 0, 0 }, .ok = false },
        .{ .b = &.{ 0x06, 0, 0 }, .ok = true },
        .{ .b = &.{ 0x07, 1, 0 }, .ok = false },
        .{ .b = &.{ 0x08, 0 }, .ok = false },
        .{ .b = &.{ 0x10, 0 }, .ok = false },
        .{ .b = &.{ 0x11, 0, 0 }, .ok = false },
        .{ .b = &.{ 0x12, 0 }, .ok = false },
        .{ .b = &.{ 0x14, 0 }, .ok = false },
        .{ .b = &.{ 0x15, 0, 0 }, .ok = false },
        .{ .b = &.{ 0x16, 0 }, .ok = false },
        .{ .b = &(.{ 0x18, 1, 0, 1 } ++ @as([17]u8, @splat(0))), .ok = false },
        .{ .b = &.{ 0x19, 0 }, .ok = false },
        .{ .b = &(.{0x1a} ++ @as([8]u8, @splat(0))), .ok = false },
        .{ .b = &(.{0x1b} ++ @as([8]u8, @splat(0))), .ok = false },
        .{ .b = &.{ 0x1c, 0, 0, 0 }, .ok = true },
        .{ .b = &.{ 0x1d, 0, 0 }, .ok = false },
        .{ .b = &.{0x1e}, .ok = false },
    };
    for (cases) |c| {
        _ = try parseOne(c.b, .application);
        for ([_]packet.Space{ .initial, .handshake }) |space| {
            if (c.ok) {
                _ = try parseOne(c.b, space);
            } else try testing.expectError(error.ProtocolViolation, parseOne(c.b, space));
        }
    }
}

test "ACK ranges by hand from section 19.3.1" {
    // Largest 100, 100..98; gap 2 -> next largest 98-2-2 = 94, 94..93; gap 0 -> 91, 91..91.
    const a = (try parseOne(&.{ 0x02, 0x40, 100, 7, 2, 2, 2, 1, 0, 0 }, .application)).ack;
    var it = a.iterator();
    try testing.expectEqual(frame.Range{ .smallest = 98, .largest = 100 }, it.next().?);
    try testing.expectEqual(frame.Range{ .smallest = 93, .largest = 94 }, it.next().?);
    try testing.expectEqual(frame.Range{ .smallest = 91, .largest = 91 }, it.next().?);
    try testing.expectEqual(null, it.next());

    const ranges = [_]frame.Range{
        .{ .smallest = 98, .largest = 100 },
        .{ .smallest = 93, .largest = 94 },
        .{ .smallest = 91, .largest = 91 },
    };
    var buf: [64]u8 = undefined;
    var w: wire.Writer = .init(&buf);
    try frame.writeAck(&w, &ranges, 7, null);
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x40, 100, 7, 2, 2, 2, 1, 0, 0 }, w.written());
    // One byte short: the oldest range goes, the frame stays valid.
    w = .init(buf[0..9]);
    try frame.writeAck(&w, &ranges, 7, null);
    try testing.expectEqual(1, (try parseOne(w.written(), .application)).ack.range_count);
    w = .init(buf[0..5]);
    try testing.expectError(error.NoSpace, frame.writeAck(&w, &ranges, 7, null));
    try testing.expectEqual(0, w.pos);
}

test "written frames have the layout of section 19" {
    const cases = [_]struct { f: frame.Frame, b: []const u8 }{
        .{ .f = .ping, .b = &.{0x01} },
        .{ .f = .{ .reset_stream = .{ .id = 4, .code = 0x100, .final_size = 9 } }, .b = &.{ 0x04, 4, 0x41, 0x00, 9 } },
        .{ .f = .{ .stop_sending = .{ .id = 4, .code = 3 } }, .b = &.{ 0x05, 4, 3 } },
        .{ .f = .{ .crypto = .{ .offset = 1, .data = "ab" } }, .b = &.{ 0x06, 1, 2, 'a', 'b' } },
        .{ .f = .{ .max_stream_data = .{ .id = 1, .max = 2 } }, .b = &.{ 0x11, 1, 2 } },
        .{ .f = .{ .max_streams_uni = 3 }, .b = &.{ 0x13, 3 } },
        .{ .f = .{ .stream_data_blocked = .{ .id = 1, .limit = 2 } }, .b = &.{ 0x15, 1, 2 } },
        .{ .f = .{ .new_connection_id = .{ .seq = 2, .retire_prior_to = 1, .cid = packet.ConnId.from("cid").?, .reset_token = @splat(9) } }, .b = .{ 0x18, 2, 1, 3, 'c', 'i', 'd' } ++ &@as([16]u8, @splat(9)) },
        .{ .f = .{ .connection_close = .{ .code = 0x0a, .frame_type = 6, .reason = "x" } }, .b = &.{ 0x1c, 0x0a, 6, 1, 'x' } },
        .{ .f = .{ .connection_close = .{ .code = 0x0a, .frame_type = null, .reason = "" } }, .b = &.{ 0x1d, 0x0a, 0 } },
        .{ .f = .handshake_done, .b = &.{0x1e} },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        var w: wire.Writer = .init(&buf);
        try frame.write(&w, c.f);
        try testing.expectEqualSlices(u8, c.b, w.written());
        w = .init(buf[0 .. c.b.len - 1]);
        try testing.expectError(error.NoSpace, frame.write(&w, c.f));
        try testing.expectEqual(0, w.pos);
    }
    var buf: [64]u8 = undefined;
    var w: wire.Writer = .init(&buf);
    try frame.writeStream(&w, .{ .id = 4, .offset = 0, .fin = true, .data = "hi" });
    try frame.writeStream(&w, .{ .id = 4, .offset = 64, .fin = false, .data = "x" });
    try testing.expectEqualSlices(u8, &.{ 0x0b, 4, 2, 'h', 'i', 0x0e, 4, 0x40, 64, 1, 'x' }, w.written());
    try testing.expectEqual(5, frame.streamOverhead(4, 64, 1));
}

const Params = quic.transport_params.Params;

test "reject: transport parameters out of range, duplicated, or from the wrong side" {
    const bad = [_][]const u8{
        &.{ 0x01, 1, 5, 0x01, 1, 5 }, // duplicate
        &.{ 0x21, 0, 0x21, 0 }, // duplicate unknown
        &.{ 0x03, 2, 0x44, 0xaf }, // max_udp_payload_size 1199
        &.{ 0x08, 8, 0xd0, 0, 0, 0, 0, 0, 0, 1 }, // max streams over 2^60
        &.{ 0x0a, 1, 21 }, // ack_delay_exponent
        &.{ 0x0b, 4, 0x80, 0, 0x40, 0 }, // max_ack_delay 2^14
        &.{ 0x0c, 1, 0 }, // flag with a value
        &.{ 0x0e, 1, 1 }, // active_connection_id_limit 1
        &(.{ 0x0f, 21 } ++ @as([21]u8, @splat(0))), // 21-byte connection ID
        &.{ 0x04, 2, 5, 0 }, // value shorter than its length
        &.{ 0x04, 1, 0x40 }, // value longer than its length
        &.{ 0x04, 9, 0 }, // length past the end
        &.{0x04}, // no length
        &(.{ 0x0d, 41 } ++ @as([41]u8, @splat(0))), // preferred address with an empty connection ID
        &(.{ 0x02, 15 } ++ @as([15]u8, @splat(0))), // short reset token
    };
    for (bad) |b| try testing.expectError(error.TransportParameterError, Params.parse(b, .server));
    const server_only = [_][]const u8{
        &.{ 0x00, 0 },
        &(.{ 0x02, 16 } ++ @as([16]u8, @splat(0))),
        &(.{ 0x0d, 42 } ++ @as([24]u8, @splat(0)) ++ .{ 1, 1 } ++ @as([16]u8, @splat(0))),
        &.{ 0x10, 0 },
    };
    for (server_only) |b| {
        _ = try Params.parse(b, .server);
        try testing.expectError(error.TransportParameterError, Params.parse(b, .client));
    }
}

test "absent transport parameters take the RFC's defaults" {
    const p = try Params.parse("", .client);
    try testing.expectEqual(65527, p.max_udp_payload_size);
    try testing.expectEqual(3, p.ack_delay_exponent);
    try testing.expectEqual(25, p.max_ack_delay);
    try testing.expectEqual(2, p.active_connection_id_limit);
    try testing.expectEqual(0, p.initial_max_data);
}

test "hostile: random bytes never crash the parsers, and what parses writes back" {
    var prng: std.Random.DefaultPrng = .init(0x9000);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    for (0..200_000) |i| {
        const b = buf[0..rng.uintAtMost(usize, buf.len)];
        rng.bytes(b);
        // Steer half the runs past the version check.
        if (i % 2 == 0 and b.len > 7) {
            b[0] |= 0xc0;
            b[1..5].* = .{ 0, 0, 0, 1 };
            b[5] %= 24;
        }
        if (packet.parse(b, rng.uintAtMost(usize, 20))) |p| {
            try testing.expect(p.len <= b.len and p.len > 0);
        } else |_| {}
        for (b) |*x| {
            if (rng.boolean()) x.* &= 0x1f;
        }
        _ = Params.parse(b, .server) catch {};
        var it: frame.Iterator = .init(b, .application);
        while (it.next() catch null) |f| switch (f) {
            .ack => |a| {
                var ranges = a.iterator();
                var n: u64 = 0;
                while (ranges.next()) |r| : (n += 1) try testing.expect(r.smallest <= r.largest);
                try testing.expectEqual(a.range_count + 1, n);
            },
            .stream => |s| {
                var out: [300]u8 = undefined;
                var w: wire.Writer = .init(&out);
                try frame.writeStream(&w, s);
                try testing.expectEqualDeep(f, try parseOne(w.written(), .application));
            },
            else => {
                var out: [300]u8 = undefined;
                var w: wire.Writer = .init(&out);
                try frame.write(&w, f);
                try testing.expectEqualDeep(f, try parseOne(w.written(), .application));
            },
        };
    }
}

// ---- for `zig build test-codec --fuzz` ----

test "fuzz: every parser of untrusted bytes" {
    try testing.fuzz({}, fuzzParsers, .{ .corpus = &.{ "\xc0\x00\x00\x00\x01\x08", "\x02\x05\x00\x01\x00\x00\x00", "\x01\x01\x05" } });
}

fn fuzzParsers(_: void, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const b = buf[0..smith.slice(&buf)];
    if (quic.packet.parse(b, 8)) |p| try testing.expect(p.len > 0 and p.len <= b.len) else |_| {}
    _ = quic.transport_params.Params.parse(b, .server) catch {};
    {
        var d: quic.qpack.Decoder = .init(testing.allocator, 512, 2000);
        defer d.deinit();
        try d.onEncoderStream(&.{ 0x3f, 0xe1, 0x03, 0x41, 'a', 0x01, 'b' });
        const cut = b.len / 2;
        if (d.onEncoderStream(b[0..cut])) |_| {
            var s: quic.qpack.Section = .{};
            defer s.deinit(testing.allocator);
            if (d.decode(0, b[cut..], &s)) |_| {
                _ = quic.h3_message.checkRequest(s.fields.items) catch {};
                _ = quic.h3_message.checkResponse(s.fields.items) catch {};
            } else |_| {}
        } else |_| {}
    }
    var it: quic.frame.Iterator = .init(b, .application);
    while (it.next() catch null) |f| if (f == .ack) {
        var r = f.ack.iterator();
        while (r.next()) |x| try testing.expect(x.smallest <= x.largest);
    };
}
