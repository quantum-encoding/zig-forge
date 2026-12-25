const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");
const options = @import("options");

const packet = ipv6.packet;
const Address = ipv6.Address;
const t = std.testing;

test "checksum: the RFC 1071 section 3 example, however it is split" {
    const data = [_]u8{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 };
    for (0..data.len + 1) |i| for (i..data.len + 1) |j| {
        var c: ipv6.checksum.Checksum = .{};
        c.add(data[0..i]);
        c.add(data[i..j]);
        c.add(data[j..]);
        try t.expectEqual(0xddf2, c.folded());
        try t.expectEqual(~@as(u16, 0xddf2), c.final());
    };
    // ffff + ffff + 0001: folding the carry in makes a carry again (section 2 (A), and the
    // "fold" loop of section 4.1).
    var twice: ipv6.checksum.Checksum = .{};
    twice.add(&.{ 0xff, 0xff, 0xff, 0xff, 0x00, 0x01 });
    try t.expectEqual(1, twice.folded());
}

test "packets: scapy's headers, chains and checksums read back as scapy built them" {
    var rows: vectors.Rows = .init(@embedFile("packets.tsv"));
    var buf: [9000]u8 = undefined;
    var n: usize = 0;
    while (rows.next()) |r| {
        var row = r;
        if (!std.mem.eql(u8, row.str(), "upper")) continue;
        n += 1;
        const name = row.str();
        errdefer std.debug.print("packet: {s}\n", .{name});
        const raw = row.hex(&buf);
        // Ethernet pads short frames: what follows the payload must not count.
        @memset(buf[raw.len..][0..46], 0xee);
        const p = try packet.Packet.parse(buf[0 .. raw.len + 46]);
        try t.expectEqual(raw.len, p.bytes.len);
        const u = packet.walk(p, .{}).upper;
        try t.expectEqual(row.int(u8), u.protocol);
        try t.expectEqual(row.int(usize), u.offset);
        var a: [16]u8 = undefined;
        try t.expectEqualSlices(u8, row.hex(&a), &p.header.src.bytes);
        try t.expectEqualSlices(u8, row.hex(&a), &p.header.dst.bytes);
        try t.expectEqual(row.int(u8), p.header.traffic_class);
        try t.expectEqual(row.int(u20), p.header.flow_label);
        try t.expectEqual(row.int(u8), p.header.hop_limit);
        try t.expectEqual(std.mem.find(u8, name, "atomic") != null, u.fragmented);
        try t.expectEqual(u.protocol, p.bytes[u.named_at]);

        // The checksum scapy wrote is the one we compute, and any changed octet breaks it.
        const body = raw[u.offset..];
        try t.expect(ipv6.checksum.verify(p.header.src, p.header.dst, u.protocol, body));
        const at: usize = switch (u.protocol) {
            packet.proto.tcp => 16,
            packet.proto.udp => 6,
            else => 2,
        };
        var copy: [2048]u8 = undefined;
        @memcpy(copy[0..body.len], body);
        @memset(copy[at..][0..2], 0);
        try t.expectEqual(
            std.mem.readInt(u16, body[at..][0..2], .big),
            ipv6.checksum.compute(p.header.src, p.header.dst, u.protocol, copy[0..body.len]),
        );
        try t.expect(!ipv6.checksum.verify(p.header.dst, p.header.src, u.protocol, body[0 .. body.len - 1]));

        // And the header writer produces scapy's 40 octets.
        var h: [packet.header_len]u8 = undefined;
        p.header.write(&h);
        try t.expectEqualSlices(u8, raw[0..packet.header_len], &h);
    }
    try t.expect(n >= 28);
}

test "header: too short, wrong version, payload length past the end" {
    var b: [48]u8 = @splat(0);
    b[0] = 0x60;
    b[5] = 8;
    b[6] = 17;
    _ = try packet.Packet.parse(&b);
    for (0..40) |n| try t.expectError(error.TooShort, packet.Packet.parse(b[0..n]));
    try t.expectError(error.LengthMismatch, packet.Packet.parse(b[0..47]));
    b[0] = 0x45;
    try t.expectError(error.NotIpv6, packet.Packet.parse(&b));
}

/// An IPv6 header naming `first`, then `rest`.
fn chain(buf: []u8, first: u8, rest: []const u8) packet.Packet {
    (packet.Header{
        .payload_len = @intCast(rest.len),
        .next_header = first,
        .hop_limit = 64,
        .src = Address.loopback,
        .dst = Address.all_nodes,
    }).write(buf[0..40]);
    @memcpy(buf[40..][0..rest.len], rest);
    return packet.Packet.parse(buf[0 .. 40 + rest.len]) catch @panic("the header above is valid");
}

test "options: the action bits of an unrecognized option decide (RFC 8200 section 4.2)" {
    var buf: [100]u8 = undefined;
    for ([_]u8{ packet.proto.hop_by_hop, packet.proto.destination_options }) |kind| {
        for (0..256) |v| {
            const opt: u8 = @intCast(v);
            if (opt < 2 or opt == 5) continue;
            const got = packet.walk(chain(&buf, kind, &.{ 17, 0, 0, opt, 1, 0xff, 1, 0, 1, 2, 3, 4, 5, 6, 7, 8 }), .{});
            switch (opt >> 6) {
                0 => try t.expectEqual(48, got.upper.offset),
                1 => try t.expectEqual(packet.Walk.Reason.option, got.discard),
                else => try t.expectEqual(packet.Problem{
                    .code = .unrecognized_option,
                    .pointer = 43,
                    .even_multicast = opt >> 6 == 2,
                }, got.problem),
            }
        }
    }
}

test "options are read in order: the first that stops the packet wins" {
    var buf: [100]u8 = undefined;
    const drop_first = packet.walk(chain(&buf, 60, &.{ 17, 0, 0x40, 0, 0x80, 0, 0, 0 }), .{});
    try t.expectEqual(packet.Walk.Reason.option, drop_first.discard);
    const report_first = packet.walk(chain(&buf, 60, &.{ 17, 0, 0x80, 0, 0x40, 0, 0, 0 }), .{});
    try t.expectEqual(42, report_first.problem.pointer);
}

test "chains: hop-by-hop only comes first, routing with segments left is refused, no next header ends" {
    var buf: [200]u8 = undefined;
    const pad = [_]u8{ 1, 4, 0, 0, 0, 0 };
    // Section 4: a zero Next Header outside the IPv6 header, pointing at the octet that says it.
    const hbh_second = packet.walk(chain(&buf, 60, &([_]u8{ 0, 0 } ++ pad ++ [_]u8{ 17, 0 } ++ pad)), .{});
    try t.expectEqual(packet.Problem{ .code = .unrecognized_next_header, .pointer = 40 }, hbh_second.problem);
    // Section 4.4: point at the Routing Type.
    for ([_]u8{ 0, 2, 4, 253 }) |routing_type| {
        const rh = packet.walk(chain(&buf, 43, &.{ 17, 0, routing_type, 1, 0, 0, 0, 0 }), .{});
        try t.expectEqual(packet.Problem{ .code = .erroneous_field, .pointer = 42 }, rh.problem);
        const done = packet.walk(chain(&buf, 43, &.{ 17, 0, routing_type, 0, 0, 0, 0, 0 }), .{});
        try t.expectEqual(48, done.upper.offset);
    }
    try t.expectEqual(packet.Walk.Reason.no_next_header, packet.walk(chain(&buf, 59, "ignored"), .{}).discard);
    // ESP and AH are not skipped over: without a key nothing after them can be trusted.
    for ([_]u8{ 50, 51 }) |p| try t.expectEqual(p, packet.walk(chain(&buf, p, &@as([24]u8, @splat(0))), .{}).upper.protocol);
}

test "limits: header count, header octets, option count, padding" {
    var buf: [3000]u8 = undefined;
    const link = [_]u8{ 60, 0, 1, 4, 0, 0, 0, 0 };
    const last = [_]u8{ 17, 0, 1, 4, 0, 0, 0, 0 };
    var many: [2000]u8 = undefined;
    for (0..9) |i| many[i * 8 ..][0..8].* = if (i == 8) last else link;
    try t.expectEqual(packet.Walk.Reason.limit, packet.walk(chain(&buf, 60, many[0..72]), .{}).discard);
    try t.expectEqual(40 + 64, packet.walk(chain(&buf, 60, many[8..72]), .{}).upper.offset);

    // One header of 520 octets is over the limit, 512 is not.
    @memset(&many, 0);
    for ([_]u8{ 63, 64 }) |len8| {
        many[0..2].* = .{ 17, len8 };
        // Fill with skippable options of 252 octets of data and one shorter.
        const size = (@as(usize, len8) + 1) * 8;
        var at: usize = 2;
        while (at < size) {
            const n = @min(size - at - 2, 252);
            many[at] = 0x1e;
            many[at + 1] = @intCast(n);
            at += 2 + n;
        }
        const got = packet.walk(chain(&buf, 60, many[0..size]), .{});
        if (len8 == 63) try t.expectEqual(40 + 512, got.upper.offset) else try t.expectEqual(packet.Walk.Reason.limit, got.discard);
    }

    // Eight options pass, nine do not.
    const opts = [_]u8{ 0x1e, 0 };
    var eight: [24]u8 = @splat(0);
    eight[0..2].* = .{ 17, 2 };
    for (0..9) |i| eight[2 + i * 2 ..][0..2].* = opts;
    eight[20..24].* = .{ 1, 2, 0, 0 };
    try t.expectEqual(packet.Walk.Reason.limit, packet.walk(chain(&buf, 60, &eight), .{}).discard);
    eight[18..24].* = .{ 1, 4, 0, 0, 0, 0 };
    try t.expectEqual(64, packet.walk(chain(&buf, 60, &eight), .{}).upper.offset);

    // Non-zero PadN octets, and more padding than alignment ever needs.
    try t.expectEqual(packet.Walk.Reason.limit, packet.walk(chain(&buf, 60, &.{ 17, 0, 1, 4, 0, 0, 0, 1 }), .{}).discard);
    try t.expectEqual(packet.Walk.Reason.limit, packet.walk(chain(&buf, 60, &.{ 17, 1, 1, 4, 0, 0, 0, 0, 1, 6, 0, 0, 0, 0, 0, 0 }), .{}).discard);
}

test "truncation: a chain cut at any octet is never delivered as something else" {
    var rows: vectors.Rows = .init(@embedFile("packets.tsv"));
    var buf: [9000]u8 = undefined;
    while (rows.next()) |r| {
        var row = r;
        if (!std.mem.eql(u8, row.str(), "upper")) continue;
        if (!std.mem.eql(u8, row.str(), "hbh-dst-rh-dst-tcp")) continue;
        const raw = row.hex(&buf);
        const whole = packet.walk(try .parse(raw), .{}).upper;
        for (40..whole.offset) |n| {
            std.mem.writeInt(u16, buf[4..6], @intCast(n - 40), .big);
            try t.expectEqual(packet.Walk.Reason.truncated, packet.walk(try .parse(buf[0..n]), .{}).discard);
        }
    }
}

test "fuzz: walking random and mutated packets terminates in bounds" {
    var prng: std.Random.DefaultPrng = .init(0x6c78 ^ options.fuzz_seed);
    const rng = prng.random();
    var buf: [400]u8 = undefined;
    const kinds = [_]u8{ 0, 43, 44, 60, 59, 17, 58, 51 };
    for (0..20_000 * @as(usize, options.fuzz)) |_| {
        const len = 40 + rng.uintLessThan(usize, buf.len - 40);
        const data = buf[0..len];
        rng.bytes(data);
        data[0] = 0x60;
        std.mem.writeInt(u16, data[4..6], @intCast(len - 40), .big);
        data[6] = kinds[rng.uintLessThan(usize, kinds.len)];
        // Make long chains likely: small lengths and known next headers.
        var at: usize = 40;
        while (at + 8 <= len and rng.uintLessThan(u8, 8) != 0) : (at += 8) {
            data[at] = kinds[rng.uintLessThan(usize, kinds.len)];
            data[at + 1] = 0;
            if (rng.boolean()) data[at + 2 ..][0..6].* = .{ 1, 4, 0, 0, 0, 0 };
            if (rng.boolean()) data[at + 3] = 0;
        }
        const p = try packet.Packet.parse(data);
        switch (packet.walk(p, .{})) {
            .upper => |u| try t.expect(u.offset <= len and u.named_at < u.offset),
            .fragment => |f| try t.expect(f.offset + 8 <= len),
            .problem => |pr| try t.expect(pr.pointer < len),
            .discard => {},
        }
    }
}
