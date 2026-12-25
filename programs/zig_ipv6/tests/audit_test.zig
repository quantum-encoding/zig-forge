//! What a host must keep doing while others on the network misbehave: tables that a flood goes
//! through, limits that must not be readable from outside, addresses that never leave a node.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");
const rig = @import("rig.zig");
const options = @import("options");

const ip = vectors.ip;
const t = std.testing;
const Rig = rig.Rig;

const slaac = ip("2001:db8:1::ff:fe00:1");
const far = ip("2001:db8:9::9");

fn numbered(prefix: []const u8, i: usize) ipv6.Address {
    var a = ip(prefix);
    std.mem.writeInt(u16, a.bytes[14..16], @intCast(i + 1), .big);
    return a;
}

/// An ICMPv6 message in a frame to the host, checksum filled in.
fn icmp(buf: *[1514]u8, src: ipv6.Address, dst: ipv6.Address, hop_limit: u8, body: []const u8) []const u8 {
    buf[0..6].* = if (dst.isMulticast()) dst.multicastMac() else rig.host_mac;
    buf[6..12].* = rig.router_mac;
    buf[12..14].* = .{ 0x86, 0xdd };
    (ipv6.packet.Header{ .payload_len = @intCast(body.len), .next_header = 58, .hop_limit = hop_limit, .src = src, .dst = dst }).write(buf[14..54]);
    const m = buf[54..][0..body.len];
    @memcpy(m, body);
    @memset(m[2..4], 0);
    std.mem.writeInt(u16, m[2..4], ipv6.checksum.compute(src, dst, 58, m), .big);
    return buf[0 .. 54 + body.len];
}

const echo = [_]u8{ 128, 0, 0, 0, 0, 1, 0, 1, 'h', 'i' };

/// On a network with a router that answers, having sent to `far`.
fn online() !Rig {
    var r: Rig = try .init(.{});
    errdefer r.deinit();
    try r.message("ra-prefix-week");
    try r.run(3000);
    r.neighbor(rig.router_ll, rig.router_mac);
    try r.udp(far);
    try r.settle();
    r.forget();
    return r;
}

test "destinations: answering strangers does not push out the destinations in use" {
    var r = try online();
    defer r.deinit();
    var buf: [1514]u8 = undefined;
    // Every ping has another source, and is answered.
    for (0..200) |i| {
        r.now += 1;
        try r.receive(icmp(&buf, numbered("2001:db8:bad::", i), slaac, 60, &echo));
        try t.expectEqual(129, (try r.one()).icmp());
    }
    // So a Packet Too Big about real traffic still counts, and is remembered.
    try r.message("too-big-1400");
    try t.expectEqual(1400, r.h.pathMtu(r.now, far));
    for (0..200) |i| try r.receive(icmp(&buf, numbered("2001:db8:bad::", i), slaac, 60, &echo));
    try t.expectEqual(1400, r.h.pathMtu(r.now, far));
}

test "destinations: packets marked unproven do not push out the destinations in use" {
    var r = try online();
    defer r.deinit();
    for (0..200) |i| {
        r.now += 1;
        try r.h.send(r.now, .{ .dst = numbered("2001:db8:bad::", i), .protocol = 6, .unproven = true }, &@as([20]u8, @splat(0)));
        try r.settle();
    }
    try t.expectEqual(200, r.sent.items.len);
    try t.expect(r.h.destinations.find(far) != null);
    // The caller's own destinations still take turns among themselves.
    for (0..64) |i| {
        r.now += 1;
        try r.udp(numbered("2001:db8:600d::", i));
        try r.settle();
    }
    try t.expectEqual(null, r.h.destinations.find(far));
}

test "neighbors: those never resolved make way before those with a known address" {
    var c: ipv6.neighbor.Cache(4) = .{};
    const known = [_]ipv6.Address{ ip("fe80::1"), ip("fe80::2"), ip("fe80::3") };
    for (known) |a| _ = c.learn(0, a, rig.other_mac);
    for (0..50) |i| try t.expectEqual(null, c.use(10 + i, numbered("fe80::bad:0", i)));
    for (known) |a| try t.expect(c.find(a) != null);
}

test "queue: a packet whose neighbor was pushed out of the cache comes back as a failure" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.udp(ip("fe80::77"));
    try r.settle();
    // Solicitations from 64 others fill the cache.
    var buf: [1514]u8 = undefined;
    for (0..64) |i| {
        r.now += 1;
        var ns: [32]u8 = @splat(0);
        ns[0] = 135;
        ns[8..24].* = rig.host_ll.bytes;
        ns[24..32].* = .{ 1, 1, 2, 0, 0, 9, 9, 9 };
        if (r.h.receive(r.now, icmp(&buf, numbered("fe80::bad:0", i), rig.host_ll, 255, &ns))) |e| r.event = e;
        while (r.h.nextFrame()) |_| {}
    }
    try t.expect(r.h.neighbors.find(ip("fe80::77")) == null);
    try t.expectEqual(0, r.h.nextDeadline()); // `poll` has news
    try r.settle();
    const f = r.event.?.failure;
    try t.expect(f.dst.eql(ip("fe80::77")) and f.type == .destination_unreachable and f.code == 3);
    for (&r.h.frames) |*frame| try t.expect(frame.state == .free);
}

test "errors: how many come in a burst differs from one time to the next" {
    // A count that is always the same tells a stranger who shares the limit how many errors
    // others were sent, and so which ports are open (CVE-2020-25705).
    var seen: std.StaticBitSet(64) = .empty;
    var buf: [2048]u8 = undefined;
    var rows: vectors.Rows = .init(@embedFile("linux_answers.tsv"));
    const frame = while (rows.next()) |x| {
        var row = x;
        if (std.mem.eql(u8, row.str(), "unknown-protocol")) break row.hex(&buf);
    } else return error.NoVector;
    for (0..20) |seed| {
        var r: Rig = try .init(.{ .now = 1_000_000, .seed = @intCast(seed) });
        defer r.deinit();
        try t.expect(r.h.addAddress(r.now, ip("2001:db8::1"), 64));
        try r.run(3000);
        r.neighbor(ip("2001:db8::99"), .{ 2, 0, 0, 0, 0, 0x99 });
        r.forget();
        for (0..50) |_| try r.receive(frame);
        try t.expect(r.sent.items.len >= 5 and r.sent.items.len <= 10);
        seen.set(r.sent.items.len);
    }
    try t.expect(seen.count() >= 3);
}

test "send: what never crosses a link is refused" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    // RFC 4291 section 2.7: interface-local is for loopback, and scope 0 is reserved.
    try t.expectError(error.Local, r.udp(ip("ff01::1")));
    try t.expectError(error.Invalid, r.udp(ip("ff00::1")));
    try t.expectError(error.Local, r.h.ping(r.now, ip("ff01::1"), 1, 1, ""));
    // An IPv4-mapped address is IPv4's to send to (RFC 4038 section 4.2).
    try t.expectError(error.Invalid, r.udp(ip("::ffff:192.0.2.1")));
    try t.expectError(error.Invalid, r.h.ping(r.now, ip("::ffff:192.0.2.1"), 1, 1, ""));
    try r.none();
    try r.udp(ip("ff02::1234"));
}

test "RA: one that claims to come from this node is ignored" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    const ra = [_]u8{ 134, 0, 0, 0, 33, 0, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0 };
    var buf: [1514]u8 = undefined;
    try r.receive(icmp(&buf, rig.host_ll, .all_nodes, 255, &ra));
    try t.expectError(error.NoRoute, r.udp(far));
    try t.expectEqual(64, r.h.hop_limit);
    try r.receive(icmp(&buf, rig.router_ll, .all_nodes, 255, &ra));
    try r.udp(far);
}

test "reassembly: a congestion mark on any fragment marks the packet (RFC 3168 section 5.3)" {
    const packet = ipv6.packet;
    // Linux, net/ipv4/inet_fragment.c, ip_frag_ecn_table: what the marks seen together give, null
    // for a packet to drop. Bit n of the index stands for codepoint n: 0 Not-ECT, 3 CE. Where
    // the marks leave the packet unmarked, it keeps those of its first fragment.
    const Outcome = enum { keep, mark, drop };
    const table = [16]Outcome{ .keep, .keep, .keep, .drop, .keep, .drop, .keep, .drop, .keep, .drop, .mark, .drop, .mark, .drop, .mark, .drop };
    var id: u32 = 0;
    var r: ipv6.reassembly.Reassembler(.{}) = .{};
    for (0..64) |n| {
        const marks = [3]u2{ @truncate(n), @truncate(n >> 2), @truncate(n >> 4) };
        id += 1;
        var seen: u4 = 0;
        // The first fragment comes last, so that its headers do not decide by accident.
        for ([_]usize{ 1, 2, 0 }) |i| {
            seen |= @as(u4, 1) << marks[i];
            var buf: [packet.header_len + packet.fragment_header_len + 8]u8 = undefined;
            (packet.Header{
                .traffic_class = 0xb8 | @as(u8, marks[i]),
                .payload_len = packet.fragment_header_len + 8,
                .next_header = packet.proto.fragment,
                .hop_limit = 64,
                .src = far,
                .dst = slaac,
            }).write(buf[0..packet.header_len]);
            (packet.FragmentHeader{ .next_header = 17, .offset = @intCast(8 * i), .more = i != 2, .id = id })
                .write(buf[packet.header_len..][0..packet.fragment_header_len]);
            @memset(buf[packet.header_len + packet.fragment_header_len ..], 0);
            const p = try packet.Packet.parse(&buf);
            const f = (packet.walk(p, .{})).fragment;
            const result = r.add(0, p, f, .{}, false);
            if (i != 0) {
                try t.expectEqual(.pending, result);
                continue;
            }
            switch (table[seen]) {
                .drop => try t.expectEqual(ipv6.reassembly.Result.Reason.inconsistent, result.discard),
                .keep => try t.expectEqual(0xb8 | @as(u8, marks[0]), (try packet.Packet.parse(result.complete)).header.traffic_class),
                .mark => try t.expectEqual(0xbb, (try packet.Packet.parse(result.complete)).header.traffic_class),
            }
        }
    }
}

/// An IPv6 packet with any payload, in a frame to the host.
fn raw(buf: *[1514]u8, next: u8, body: []const u8) []const u8 {
    buf[0..6].* = rig.host_mac;
    buf[6..12].* = rig.router_mac;
    buf[12..14].* = .{ 0x86, 0xdd };
    (ipv6.packet.Header{ .payload_len = @intCast(body.len), .next_header = next, .hop_limit = 64, .src = far, .dst = slaac }).write(buf[14..54]);
    @memcpy(buf[54..][0..body.len], body);
    return buf[0 .. 54 + body.len];
}

test "errors: none about a packet cut before its ICMPv6 type" {
    var r = try online();
    defer r.deinit();
    var buf: [1514]u8 = undefined;
    // A Routing header with a segment left, then options of 32 octets of which 16 are there.
    const routing = [_]u8{ 60, 0, 253, 1, 0, 0, 0, 0 };
    try r.receive(raw(&buf, 43, &(routing ++ [_]u8{ 58, 3 } ++ @as([14]u8, @splat(0)))));
    try r.none();
    // Two octets are enough to see that.
    try r.receive(raw(&buf, 43, &(routing ++ [_]u8{ 58, 3 })));
    try r.none();
    // With UDP behind them it cannot have been an error.
    try r.receive(raw(&buf, 43, &(routing ++ [_]u8{ 17, 3 } ++ @as([14]u8, @splat(0)))));
    try t.expectEqual(4, (try r.one()).icmp());
}

test "chain: hop-by-hop options behind a Fragment header are an unrecognized Next Header" {
    var r = try online();
    defer r.deinit();
    var buf: [1514]u8 = undefined;
    // RFC 8200 section 4: a Next Header of zero anywhere but in the IPv6 header.
    const behind = [_]u8{ 58, 0, 1, 4, 0, 0, 0, 0 };
    for ([_]u8{ 0, 1 }) |more| {
        const fh = [_]u8{ 0, 0, 0, more, 0, 0, 0, 7 };
        try r.receive(raw(&buf, 44, &(fh ++ behind ++ echo ++ [_]u8{ 0, 0, 0, 0, 0, 0 })));
        const m = (try r.one()).frame[54..];
        try t.expectEqualSlices(u8, &.{ 4, 1 }, m[0..2]);
        try t.expectEqual(40, std.mem.readInt(u32, m[4..8], .big));
    }
}

test "neighbors: an address under duplicate detection is not one" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    const own = ip("2001:db8::1");
    try t.expect(r.h.addAddress(r.now, own, 64));
    // Someone asks for the link-local address, claiming to be the one not yet assigned.
    var buf: [1514]u8 = undefined;
    const question = [_]u8{ 135, 0, 0, 0, 0, 0, 0, 0 } ++ rig.host_ll.bytes ++ [_]u8{ 1, 1 } ++ rig.other_mac;
    _ = r.h.receive(r.now, icmp(&buf, own, rig.host_ll, 255, &question));
    try t.expect(!r.h.neighbors.has(own));
    try t.expectError(error.Local, r.h.send(r.now, .{ .dst = own, .protocol = 17 }, "12345678"));
}

test "destinations: what an entry costs to lose" {
    var d: ipv6.route.Destinations(3) = .{};
    const a, const b, const c, const e, const f = .{ ip("2001:db8::a"), ip("2001:db8::b"), ip("2001:db8::c"), ip("2001:db8::e"), ip("2001:db8::f") };
    _ = d.touch(1, a, true);
    _ = d.touch(2, b, false);
    _ = d.touch(3, c, false);
    // The stranger's gives way first, older though the other is; then the older stranger's.
    try t.expect(d.touch(4, e, true) != null);
    try t.expect(d.find(a) != null and d.find(b) == null and d.find(c) != null);
    // One seen as a stranger's becomes one in use, and an answer to it does not undo that.
    _ = d.touch(5, c, true);
    _ = d.touch(6, c, false);
    try t.expectEqual(null, d.touch(7, f, false));
    try t.expect(d.find(a) != null and d.find(c) != null and d.find(e) != null);
    try t.expect(d.touch(8, f, true) != null);
    try t.expectEqual(null, d.find(a));
}

test "path MTU: never above what the link carries now" {
    var d: ipv6.route.Destinations(3) = .{};
    _ = d.touch(0, far, true);
    try t.expect(d.tooBig(0, far, 1450, 1500));
    try t.expectEqual(1450, d.pathMtu(1, far, 1500));
    try t.expectEqual(1400, d.pathMtu(1, far, 1400));
}

test "errors: who and what gets none (RFC 4443 section 2.4 (e))" {
    const port: ipv6.icmpv6.Error = .{ .unreachable_ = .port };
    var buf: [1514]u8 = undefined;
    try t.expect(port.allowed(icmp(&buf, far, slaac, 64, &echo)[14..], false));
    try t.expect(!port.allowed(icmp(&buf, .unspecified, slaac, 64, &echo)[14..], false));
    // A later fragment may be of an error.
    for ([_]u8{ 58, 17 }) |protocol| {
        const f = raw(&buf, 44, &[_]u8{ protocol, 0, 0, 8, 0, 0, 0, 1, 128, 0, 0, 0, 0, 0, 0, 0 });
        try t.expectEqual(protocol == 17, port.allowed(f[14..], false));
    }
}

test "echo: no answer to the unspecified address, nor to a code" {
    var r = try online();
    defer r.deinit();
    var buf: [1514]u8 = undefined;
    for ([_]u64{ 1, 2 }) |n| {
        var body = echo;
        if (n == 2) body[1] = 1;
        const before = r.h.stats.icmp_ignored;
        try r.receive(icmp(&buf, if (n == 1) .unspecified else far, slaac, 64, &body));
        try r.none();
        try t.expectEqual(before + 1, r.h.stats.icmp_ignored);
    }
}

test "errors received: only by unicast, and only about packets from our addresses" {
    var r = try online();
    defer r.deinit();
    var buf: [1514]u8 = undefined;
    const Case = struct { to: ipv6.Address, about: ipv6.Address, taken: bool };
    for ([_]Case{
        .{ .to = slaac, .about = slaac, .taken = true },
        .{ .to = .all_nodes, .about = slaac, .taken = false },
        .{ .to = slaac, .about = ip("2001:db8:1::77"), .taken = false },
    }) |c| {
        var body: [8 + 48]u8 = undefined;
        body[0..8].* = .{ 1, 4, 0, 0, 0, 0, 0, 0 };
        (ipv6.packet.Header{ .payload_len = 8, .next_header = 17, .hop_limit = 9, .src = c.about, .dst = far }).write(body[8..48]);
        body[48..56].* = .{ 0, 9, 0, 9, 0, 8, 1, 1 };
        try r.receive(icmp(&buf, rig.router_ll, c.to, 64, &body));
        try t.expectEqual(c.taken, r.event != null);
    }
}

test "receive: TCP needs its header and a right checksum, and any frame our address" {
    var r = try online();
    defer r.deinit();
    var buf: [1514]u8 = undefined;
    var segment: [20]u8 = .{ 0, 80, 0, 81, 0, 0, 0, 1, 0, 0, 0, 0, 0x50, 2, 1, 0, 0, 0, 0, 0 };
    std.mem.writeInt(u16, segment[16..18], ipv6.checksum.compute(far, slaac, 6, &segment), .big);
    const f = buf[0..raw(&buf, 6, &segment).len];
    try r.receive(f);
    try t.expectEqual(6, r.event.?.datagram.protocol);
    f[5] ^= 0x10; // a switch that floods, or a card that takes everything
    try r.receive(f);
    try t.expectEqual(null, r.event);
    f[5] ^= 0x10;
    f[54 + 17] ^= 1;
    try r.receive(f);
    try t.expectEqual(null, r.event);
    // Nineteen octets that add up.
    var short = segment[0..19].*;
    short[16..18].* = .{ 0, 0 };
    std.mem.writeInt(u16, short[16..18], ipv6.checksum.compute(far, slaac, 6, &short), .big);
    try r.receive(raw(&buf, 6, &short));
    try t.expectEqual(null, r.event);
}

test "RA: the MTU stays under the configured one" {
    var h: rig.Host = undefined;
    h.init(0, .{ .seed = @splat(1), .mtu = 1400, .addresses = .{ .mac = rig.host_mac, .dad_transmits = 0 } });
    while (h.poll(5000)) |_| {}
    while (h.nextFrame()) |_| {}
    var buf: [1514]u8 = undefined;
    for ([_]struct { u16, u16 }{ .{ 1500, 1400 }, .{ 1300, 1300 }, .{ 1400, 1400 } }) |c| {
        const advert = [_]u8{ 134, 0, 0, 0, 64, 0, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0, 5, 1, 0, 0, 0, 0, @intCast(c[0] >> 8), @truncate(c[0]) };
        _ = h.receive(5000, icmp(&buf, rig.router_ll, .all_nodes, 255, &advert));
        try t.expectEqual(c[1], h.link_mtu);
    }
}

test "solicitation: from the address of the packet that asks (RFC 4861 section 7.2.2)" {
    var r = try online();
    defer r.deinit();
    // Left to itself the host would use the global address.
    const near = ip("2001:db8:1::99");
    try r.h.send(r.now, .{ .src = rig.host_ll, .dst = near, .protocol = 17 }, "12345678");
    try r.settle();
    const s = try r.one();
    try t.expectEqual(135, s.icmp());
    try t.expect(s.target().eql(near) and s.ip().header.src.eql(rig.host_ll));
}

fn pick(rng: std.Random, comptime T: type, from: []const T) T {
    return from[rng.uintLessThan(usize, from.len)];
}

/// A well-formed control message with random fields: Neighbor Discovery, MLD or an error.
fn control(rng: std.Random, buf: *[1514]u8, sent: ?[]const u8) []const u8 {
    const hosts = [_]ipv6.Address{ rig.router_ll, ip("fe80::fd"), ip("fe80::77"), ip("2001:db8::99"), ip("2001:db8::1"), rig.host_ll, .unspecified };
    const groups = [_]ipv6.Address{ .all_nodes, rig.host_ll, rig.host_ll, ip("2001:db8::1"), rig.host_ll.solicitedNode(), ip("ff02::1:ff00:1"), ip("ff02::5") };
    const lifetimes = [_]u32{ 0, 1, 1799, 7200, 7201, 65535, 0x7fff_ffff, 0xffff_ffff };
    var src = pick(rng, ipv6.Address, &hosts);
    const dst = pick(rng, ipv6.Address, &groups);
    var body: [1200]u8 = undefined;
    var n: usize = 0;
    const kind = pick(rng, u8, &.{ 130, 131, 134, 134, 134, 135, 135, 136, 136, 136, 137, 1, 2, 2, 3, 4 });
    body[0..4].* = .{ kind, 0, 0, 0 };
    rng.bytes(body[4..8]);
    n = 8;
    switch (kind) {
        134 => {
            src = pick(rng, ipv6.Address, hosts[0..3]);
            body[4..6].* = .{ rng.int(u8), rng.int(u8) & 0xc0 };
            std.mem.writeInt(u16, body[6..8], @truncate(pick(rng, u32, &lifetimes)), .big);
            for ([_]usize{ 8, 12 }) |at| std.mem.writeInt(u32, body[at..][0..4], pick(rng, u32, &(lifetimes ++ .{ 30_000, 100 })), .big);
            n = 16;
        },
        135, 136 => {
            if (kind == 136) body[4] &= 0xe0;
            body[8..24].* = pick(rng, ipv6.Address, &hosts).bytes;
            n = 24;
        },
        137 => {
            src = pick(rng, ipv6.Address, hosts[0..2]);
            body[8..24].* = pick(rng, ipv6.Address, &(hosts ++ .{ far, far })).bytes;
            body[24..40].* = pick(rng, ipv6.Address, &.{ far, ip("2001:db8::99") }).bytes;
            n = 40;
        },
        130, 131 => {
            src = pick(rng, ipv6.Address, hosts[0..3]);
            std.mem.writeInt(u16, body[4..6], pick(rng, u16, &.{ 0, 1, 1000, 10000, 0x8000, 0xffff }), .big);
            body[8..24].* = pick(rng, ipv6.Address, &(groups ++ .{ipv6.Address.unspecified})).bytes;
            n = 24;
            if (rng.boolean()) {
                body[24..28].* = .{ 0, 0, 0, 0 };
                n = 28;
            }
        },
        else => {
            const about = sent orelse return control(rng, buf, null);
            std.mem.writeInt(u32, body[4..8], pick(rng, u32, &.{ 0, 1279, 1280, 1400, 1500, 9000, 0xffff_ffff }), .big);
            const len = @min(about.len - 14, 1000);
            @memcpy(body[8..][0..len], about[14..][0..len]);
            n = 8 + len;
        },
    }
    if (kind >= 134) for (0..rng.uintLessThan(usize, 5)) |_| {
        const o = body[n..];
        const t2 = pick(rng, u8, &.{ 1, 2, 3, 3, 3, 5, 5, 14, 25 });
        const len: usize = switch (t2) {
            3 => 4,
            else => 1,
        };
        rng.bytes(o[0 .. len * 8]);
        o[0..2].* = .{ t2, @intCast(len) };
        switch (t2) {
            1, 2 => o[2..8].* = .{ 2, 0, 0, 0, 0, pick(rng, u8, &.{ 0xfe, 0x77, 1 }) },
            3 => {
                o[2] = pick(rng, u8, &.{ 64, 64, 64, 0, 48, 128 });
                for ([_]usize{ 4, 8 }) |at| std.mem.writeInt(u32, o[at..][0..4], pick(rng, u32, &lifetimes), .big);
                o[16..32].* = numbered("2001:db8:5::", rng.uintLessThan(usize, 30)).bytes;
                std.mem.swap(u8, &o[16 + 7], &o[31]);
            },
            5 => std.mem.writeInt(u32, o[4..8], pick(rng, u32, &.{ 0, 1279, 1280, 1400, 1500, 9000 }), .big),
            else => {},
        }
        n += len * 8;
    };
    if (kind == 130 or kind == 131) { // behind a Router Alert
        const alert = [_]u8{ 58, 0, 5, 2, 0, 0, 1, 0 };
        const f = icmp(buf, src, dst, 1, body[0..n]);
        std.mem.copyBackwards(u8, buf[62..][0..n], f[54..]);
        buf[54..62].* = alert;
        buf[20] = 0;
        std.mem.writeInt(u16, buf[18..20], @intCast(n + 8), .big);
        return buf[0 .. 62 + n];
    }
    return icmp(buf, src, dst, 255, body[0..n]);
}

test "fuzz: storms of well-formed control messages leave a host that works" {
    var prng: std.Random.DefaultPrng = .init(0x4862 ^ options.fuzz_seed);
    const rng = prng.random();
    var h: rig.Host = undefined;
    var buf: [1514]u8 = undefined;
    var learned: usize = 0;
    var recovered: usize = 0;
    const rounds = 20 * @as(usize, options.fuzz);
    for (0..rounds) |round| {
        var now: u64 = rng.int(u32);
        const dad = round % 3;
        h.init(now, .{ .seed = @splat(@truncate(round)), .addresses = .{ .mac = rig.host_mac, .temporary = round % 2 == 0, .dad_transmits = @intCast(dad) } });
        try t.expect(h.addAddress(now, ip("2001:db8::1"), 64));
        var last: [1514]u8 = undefined;
        var last_len: usize = 0;
        for (0..1500) |_| {
            _ = h.receive(now, control(rng, &buf, if (last_len == 0) null else last[0..last_len]));
            if (rng.uintLessThan(u8, 3) == 0) {
                const dst = pick(rng, ipv6.Address, &.{ far, ip("2001:db8::99"), ip("fe80::77"), numbered("2001:db8:7::", rng.uintLessThan(usize, 100)) });
                h.send(now, .{ .dst = dst, .protocol = 17, .checksum_at = 6, .fragment = true, .unproven = rng.boolean() }, buf[0 .. 8 + rng.uintLessThan(usize, 1500)]) catch {};
            }
            if (rng.boolean()) now += rng.uintLessThan(u64, pick(rng, u64, &.{ 50, 3000, 40_000, 8_000_000 }));
            var turns: usize = 0;
            while (true) : (turns += 1) {
                try t.expect(turns < 1000);
                const event = h.poll(now);
                var took = false;
                while (h.nextFrame()) |f| {
                    took = true;
                    const p = try ipv6.packet.Packet.parse(f[14..]);
                    try t.expect(f.len <= 1514 and p.bytes.len == f.len - 14);
                    errdefer std.debug.print("round {d}, mtu {d}: {x}\n", .{ round, h.link_mtu, f });
                    try t.expect(!p.header.src.isMulticast() and !p.header.dst.isUnspecified() and !p.header.dst.isLoopback());
                    // Neighbor Discovery never waits, so its addresses are those of this moment.
                    if (p.header.next_header == 58 and p.bytes[40] >= 133 and p.bytes[40] <= 137) {
                        try t.expect(p.header.src.isUnspecified() or h.addresses.find(p.header.src) != null);
                        try t.expect(h.addresses.find(p.header.dst) == null);
                    }
                    try t.expect(p.header.dst.isMulticast() == (f[0] == 0x33));
                    if (p.header.next_header == 58) {
                        try t.expect(ipv6.checksum.verify(p.header.src, p.header.dst, 58, p.bytes[40..]));
                    } else if (p.header.next_header == 17 or p.header.next_header == 44) {
                        @memcpy(last[0..f.len], f);
                        last_len = f.len;
                    }
                }
                if (event == null and !took) break;
            }
            if (h.nextDeadline()) |at| try t.expect(at > now);
            try t.expect(h.link_mtu >= 1280 and h.link_mtu <= 1500 and h.hop_limit >= 32);
            // An address lost to a conflict is another host's; one of ours is nobody's neighbor.
            for ([_]ipv6.Address{ rig.host_ll, ip("2001:db8::1") }) |own| {
                errdefer std.debug.print("round {d}: {f} is a neighbor\n", .{ round, own });
                try t.expect(h.addresses.find(own) == null or !h.neighbors.has(own));
            }
            for (&h.destinations.entries) |*slot| if (slot.*) |*e| if (e.pmtu) |m| try t.expect(m >= 1280);
            if (h.neighbors.has(rig.router_ll)) learned += 1;
        }
        // Forged for good: an address conflict, or a prefix that puts the whole world on the link.
        if (h.addresses.disabled or h.prefixes.onLink(ip("2a00:1450::1"))) continue;
        // Forty quiet days, then the router is back.
        now += 40 * 86_400_000;
        while (h.poll(now)) |_| {}
        while (h.nextFrame()) |_| {}
        const advert = [_]u8{ 134, 0, 0, 0, 64, 0, 7, 8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 1 } ++ rig.router_mac;
        _ = h.receive(now, icmp(&buf, rig.router_ll, .all_nodes, 255, &advert));
        while (h.poll(now)) |_| {}
        while (h.nextFrame()) |_| {}
        try h.ping(now, ip("2a00:1450::1"), 1, 2, "");
        errdefer std.debug.print("round {d}: next hop {f}, waiting {}\n", .{ round, h.destinations.find(ip("2a00:1450::1")).?.next_hop.?, h.nextDeadline() == 0 });
        const f = h.nextFrame() orelse return error.NothingSent;
        try t.expectEqualSlices(u8, &rig.router_mac, f[0..6]);
        recovered += 1;
    }
    try t.expect(learned > 100 * rounds and recovered >= rounds / 10);
}
