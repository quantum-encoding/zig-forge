//! The host as a whole, driven by scapy's frames.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");
const rig = @import("rig.zig");
const options = @import("options");

const ip = vectors.ip;
const Rig = rig.Rig;
const t = std.testing;
const addrconf = ipv6.addrconf;

const slaac = ip("2001:db8:1::ff:fe00:1"); // 2001:db8:1::/64 with the host's EUI-64
const far = ip("2001:db8:9::9");
const near = ip("2001:db8:1::77");
const hour = 3_600_000;

fn entry(r: *Rig, a: ipv6.Address) !*addrconf.Entry {
    return r.h.addresses.find(a) orelse error.NoSuchAddress;
}

// ---- duplicate address detection ----

test "DAD: probe after a random delay, usable a second later, never before" {
    for (0..20) |seed| {
        var r: Rig = try .init(.{ .settled = false, .seed = @intCast(seed) });
        defer r.deinit();
        try r.settle();
        try r.run(3000);
        const probe = for (r.sent.items) |s| {
            if (s.icmp() == 135) break s;
        } else return error.NoProbe;
        try t.expect(probe.at <= 1000);
        const p = probe.ip();
        try t.expect(p.header.src.isUnspecified() and p.header.dst.eql(rig.host_ll.solicitedNode()));
        try t.expect(probe.target().eql(rig.host_ll));
        // Before the probe, only the MLD report for its group; the first Router Solicitation,
        // which has the address as source, after RetransTimer.
        const solicitation = for (r.sent.items) |s| {
            if (s.icmp() == 133) break s;
        } else return error.NoSolicitation;
        try t.expectEqual(probe.at + 1000, solicitation.at);
    }
}

test "DAD: a defender or another prober makes the address a duplicate; with EUI-64 IPv6 goes off" {
    for ([_][]const u8{ "na-dad-defend", "ns-dad-collision" }) |name| {
        // During the start delay, and between the probe and the end.
        for ([_]u64{ 0, 1001 }) |wait| {
            var r: Rig = try .init(.{ .settled = false });
            defer r.deinit();
            try r.run(wait);
            try t.expectEqual(.tentative, (try entry(&r, rig.host_ll)).state);
            try r.message(name);
            try t.expectEqual(.duplicate, (try entry(&r, rig.host_ll)).state);
            try t.expect(r.h.addresses.disabled);
            r.forget();
            try r.run(60_000);
            try r.message("ns-resolving-tentative");
            try r.message("ra-full");
            try r.none();
            try t.expectError(error.Disabled, r.udp(near));
        }
    }
}

test "DAD: solicitations from a real address, or our own probe looped back, are not conflicts" {
    var r: Rig = try .init(.{ .settled = false });
    defer r.deinit();
    try r.run(1001);
    const probe = for (r.sent.items) |s| {
        if (s.icmp() == 135) break s;
    } else return error.NoProbe;
    r.forget();
    try r.message("ns-resolving-tentative");
    try r.none(); // "a node MUST NOT respond to a Neighbor Solicitation for a tentative address"
    try r.receive(probe.frame);
    try t.expectEqual(.tentative, (try entry(&r, rig.host_ll)).state);
    // The same probe with another nonce is another machine.
    var copy: [200]u8 = undefined;
    @memcpy(copy[0..probe.frame.len], probe.frame);
    const body = copy[54..probe.frame.len];
    body[body.len - 1] ^= 1;
    @memset(body[2..4], 0);
    std.mem.writeInt(u16, body[2..4], ipv6.checksum.compute(.unspecified, rig.host_ll.solicitedNode(), 58, body), .big);
    try r.receive(copy[0..probe.frame.len]);
    try t.expectEqual(.duplicate, (try entry(&r, rig.host_ll)).state);
}

test "DAD: a stable identifier that is taken is replaced, three times at most (RFC 7217 section 6)" {
    var r: Rig = try .init(.{ .settled = false, .identifier = .{ .stable = .{ .secret = @splat(7) } } });
    defer r.deinit();
    var seen: [4]ipv6.Address = undefined;
    for (&seen, 0..) |*a, i| {
        const e = &r.h.addresses.entries[0].?;
        try t.expect(e.state == .tentative and e.addr.isLinkLocal());
        a.* = e.addr;
        for (seen[0..i]) |old| try t.expect(!old.eql(e.addr));
        try t.expect(r.h.addresses.advertised(r.now, r.h.csprng.random(), e.addr, 1000));
        try r.settle();
    }
    try t.expectEqual(.duplicate, r.h.addresses.entries[0].?.state);
    try t.expect(!r.h.addresses.disabled);
}

test "stable identifiers: HMAC-SHA-256 as CPython computes it, RFC 7217 section 5" {
    // hmac.new(bytes([7])*32, bytes.fromhex("20010db800010000")+bytes.fromhex("020000000001")+b"net"+b"\0",
    //          "sha256").digest()[-8:]
    try t.expectEqual(
        [8]u8{ 0x7c, 0x53, 0x5d, 0xd0, 0x89, 0xf8, 0x48, 0x8e },
        addrconf.stableId(@splat(7), ip("2001:db8:1::"), rig.host_mac, "net", 0),
    );
}

// ---- router advertisements ----

test "RA: every field and option of a full one takes effect" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.message("ra-full");
    try t.expectEqual(61, r.h.hop_limit);
    try t.expectEqual(20_000, r.h.base_reachable_ms);
    try t.expect(r.h.neighbors.reachable_ms >= 10_000 and r.h.neighbors.reachable_ms <= 30_000);
    try t.expectEqual(2000, r.h.neighbors.retrans_ms);
    try t.expectEqual(1400, r.h.pathMtu(r.now, far));
    const router = r.h.neighbors.find(rig.router_ll).?;
    try t.expect(router.is_router and router.state == .stale);
    try t.expectEqual(rig.router_mac, router.mac);
    // 2001:db8:1::/64 has A and L; 2001:db8:2::/64 only L.
    try t.expectEqual(.tentative, (try entry(&r, slaac)).state);
    try t.expectEqual(null, r.h.addresses.find(ip("2001:db8:2::ff:fe00:1")));
    try r.run(4000);
    const e = try entry(&r, slaac);
    try t.expectEqual(.assigned, e.state);
    try t.expectEqual(86_400_000, e.valid_until - 20_000);
    try t.expectEqual(14_400_000, e.preferred_until - 20_000);
    // Off-link to the router, on-link to the neighbor itself, which has to be found first.
    try t.expectEqual(rig.router_mac, (try r.hop(far)).?);
    try t.expectEqual(null, try r.hop(near));
    try t.expectEqual(null, try r.hop(ip("2001:db8:2::5")));
}

test "RA: hostile values are refused one by one" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    const base = r.h.base_reachable_ms;
    try r.message("ra-hostile-values");
    try t.expectEqual(64, r.h.hop_limit); // 1 would cut us off
    try t.expectEqual(1500, r.h.link_mtu); // 1279 is under the minimum
    try t.expectEqual(base, r.h.base_reachable_ms); // over an hour
    try t.expectEqual(100, r.h.neighbors.retrans_ms); // 1 ms would flood
    // Preferred over valid, link-local, multicast, /65, /129, valid 0: none makes an address.
    for (r.h.addresses.entries[1..]) |e| try t.expectEqual(null, e);
    try r.message("ra-mtu-9000"); // more than Ethernet has
    try t.expectEqual(1500, r.h.link_mtu);
    try r.message("ra-global-source");
    for (r.h.addresses.entries[1..]) |e| try t.expectEqual(null, e);
    // Any octet missing or changed leaves the host as it is.
    var buf: [2048]u8 = undefined;
    const good = vectors.message("ra-full", &buf);
    for (0..good.len) |i| {
        var fresh: Rig = try .init(.{ .settled = false });
        defer fresh.deinit();
        try fresh.receive(good[0..i]);
        try t.expectEqual(null, fresh.h.addresses.entries[1]);
    }
}

test "routers: lifetime, zero lifetime, turning into a host" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try t.expectError(error.NoRoute, r.udp(far));
    try r.message("ra-lifetime-0");
    try t.expectError(error.NoRoute, r.udp(far));
    try r.message("ra-prefix-week");
    try r.run(1_799_999);
    r.neighbor(rig.router_ll, rig.router_mac);
    try t.expectEqual(rig.router_mac, (try r.hop(far)).?);
    try r.run(1);
    try t.expectError(error.NoRoute, r.udp(far));
    try r.message("ra-prefix-week");
    try t.expectEqual(rig.router_mac, (try r.hop(far)).?);
    try r.message("ra-lifetime-0");
    try t.expectError(error.NoRoute, r.udp(far));
    // Section 7.2.5: IsRouter going from true to false takes it off the list.
    try r.message("ra-prefix-week");
    try r.message("na-router-is-host");
    try t.expectError(error.NoRoute, r.udp(far));
}

test "routers: a dead one is noticed and the other takes over (section 7.3.3)" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.message("ra-prefix-week");
    try r.message("ra-other-router");
    try r.run(3000);
    const first = (try r.hop(far)).?;
    // Nobody answers the probes: 5 s of delay, then 3 s.
    try r.run(8000);
    const second = (try r.hop(far)).?;
    try t.expect(!std.mem.eql(u8, &first, &second));
}

test "routers: with none reachable each gets its turn (section 6.3.6)" {
    var routers: ipv6.route.Routers(4) = .{};
    var cache: ipv6.neighbor.Cache(4) = .{};
    const a = ip("fe80::a");
    const b = ip("fe80::b");
    for ([_]ipv6.Address{ a, b }) |x| try t.expect(routers.update(0, x, 1000));
    var last: ?ipv6.Address = null;
    for (0..6) |_| {
        const got = routers.select(&cache).?;
        try t.expect(got.eql(routers.select(&cache).?)); // asking is free
        if (last) |l| try t.expect(!l.eql(got));
        routers.advance(got);
        last = got;
    }
    _ = cache.learn(0, b, rig.other_mac);
    for (0..3) |_| {
        try t.expect(routers.select(&cache).?.eql(b));
        routers.advance(b);
    }
    // A full list ignores strangers.
    for (0..10) |i| _ = routers.update(0, ip("fe80::").withInterfaceId(@splat(@intCast(i + 1))), 1000);
    try t.expect(!routers.update(0, a, 2000));
}

test "RS: three at most, four seconds apart, and none after an advertisement" {
    var r: Rig = try .init(.{ .settled = false });
    defer r.deinit();
    try r.run(60_000);
    var at: [3]u64 = undefined;
    var n: usize = 0;
    for (r.sent.items) |s| if (s.icmp() == 133) {
        at[n] = s.at;
        n += 1;
    };
    try t.expectEqual(3, n);
    try t.expectEqual(4000, at[1] - at[0]);
    try t.expectEqual(4000, at[2] - at[1]);

    for ([_]struct { []const u8, usize }{ .{ "ra-bare", 1 }, .{ "ra-lifetime-0", 3 } }) |c| {
        var q: Rig = try .init(.{ .settled = false });
        defer q.deinit();
        try q.run(3000);
        try q.message(c[0]);
        try q.run(60_000);
        n = 0;
        for (q.sent.items) |s| n += @intFromBool(s.icmp() == 133);
        try t.expectEqual(c[1], n);
    }
}

// ---- address lifetimes ----

test "SLAAC lifetimes: the two-hour rule of RFC 4862 section 5.5.3 (e)" {
    const Case = struct { first: []const u8, wait: u64, then: []const u8, left: u64 };
    for ([_]Case{
        // Longer than what is left: taken.
        .{ .first = "ra-prefix-3h", .wait = 0, .then = "ra-prefix-5h", .left = 5 * hour },
        // Over two hours: taken, though shorter.
        .{ .first = "ra-prefix-5h", .wait = 0, .then = "ra-prefix-3h", .left = 3 * hour },
        // Under two hours with more than that left: two hours.
        .{ .first = "ra-prefix-5h", .wait = 0, .then = "ra-prefix-short", .left = 2 * hour },
        .{ .first = "ra-prefix-5h", .wait = 0, .then = "ra-prefix-withdrawn", .left = 2 * hour },
        // Two hours or less left: ignored.
        .{ .first = "ra-prefix-3h", .wait = 2 * hour, .then = "ra-prefix-short", .left = hour },
        .{ .first = "ra-prefix-3h", .wait = hour, .then = "ra-prefix-withdrawn", .left = 2 * hour },
        // Infinite, and back.
        .{ .first = "ra-prefix-infinite", .wait = hour, .then = "ra-prefix-short", .left = 2 * hour },
        .{ .first = "ra-prefix-short", .wait = 0, .then = "ra-prefix-infinite", .left = ipv6.route.forever },
    }) |c| {
        errdefer std.debug.print("{s} then {s}\n", .{ c.first, c.then });
        var r: Rig = try .init(.{});
        defer r.deinit();
        try r.message(c.first);
        try r.run(c.wait);
        try r.message(c.then);
        const e = try entry(&r, slaac);
        try t.expectEqual(c.left, if (c.left == ipv6.route.forever) e.valid_until else e.valid_until - r.now);
        // The preferred lifetime is always taken.
        if (std.mem.eql(u8, c.then, "ra-prefix-withdrawn")) try t.expect(e.deprecated(r.now));
        if (std.mem.eql(u8, c.then, "ra-prefix-short")) try t.expectEqual(60_000, e.preferred_until - r.now);
    }
}

test "SLAAC: the link-local and multicast prefixes make no address (section 5.5.3 (b))" {
    var a: ipv6.addrconf.Addresses(4) = .{ .settings = .{ .mac = rig.host_mac } };
    var prng: std.Random.DefaultPrng = .init(0);
    for ([_]struct { []const u8, bool }{ .{ "fe80::", false }, .{ "ff02::", false }, .{ "2001:db8:1::", true } }) |c| {
        a.advertisedPrefix(0, prng.random(), .{
            .prefix = .of(ip(c[0]), 64),
            .on_link = true,
            .autonomous = true,
            .valid_s = 1000,
            .preferred_s = 1000,
        }, rig.router_ll, 1000);
        try t.expectEqual(c[1], a.entries[0] != null);
    }
}

test "an address that expires is gone: not a source, not answered for, its group left" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.message("ra-prefix-short");
    try r.run(59_999);
    try t.expect(r.h.addresses.isAssigned(r.now, slaac));
    try t.expect(r.h.sourceFor(r.now, near, false).?.eql(slaac));
    // Both addresses share the group ff02::1:ff00:1, so it stays.
    try r.run(1);
    try t.expect(!r.h.addresses.isAssigned(r.now, slaac));
    try t.expect(r.h.groups.isMember(slaac.solicitedNode()));
    try t.expect(r.h.sourceFor(r.now, near, false).?.eql(rig.host_ll));

    try t.expect(r.h.addAddress(r.now, ip("2001:db8:1::abcd"), 64));
    try r.run(3000);
    try t.expect(r.h.groups.isMember(ip("ff02::1:ff00:abcd")));
    try t.expect(r.h.addresses.removeAddress(ip("2001:db8:1::abcd")));
    try r.run(3000);
    try t.expect(!r.h.groups.isMember(ip("ff02::1:ff00:abcd")));
}

// ---- temporary addresses (RFC 8981) ----

fn temporaries(r: *Rig, out: *[16]addrconf.Entry) []addrconf.Entry {
    var n: usize = 0;
    for (r.h.addresses.entries) |slot| if (slot) |e| if (e.origin == .temporary) {
        out[n] = e;
        n += 1;
    };
    return out[0..n];
}

test "temporary addresses: preferred as source, a day at most, replaced in time, gone after two days" {
    for (0..5) |seed| {
        var r: Rig = try .init(.{ .temporary = true, .seed = @intCast(seed) });
        defer r.deinit();
        try r.message("ra-prefix-week");
        try r.run(3000);
        var buf: [16]addrconf.Entry = undefined;
        const first = temporaries(&r, &buf)[0];
        const day = 24 * hour;
        // TEMP_PREFERRED_LIFETIME - DESYNC_FACTOR, which is at most 0.4 of it.
        try t.expect(first.preferred_until - first.created <= day);
        try t.expect(first.preferred_until - first.created >= day * 6 / 10);
        try t.expectEqual(2 * day, first.valid_until - first.created);
        try t.expect(!std.mem.eql(u8, &first.addr.interfaceId(), &slaac.interfaceId()));
        r.neighbor(rig.router_ll, rig.router_mac);
        try t.expect(r.h.sourceFor(r.now, far, false).?.eql(first.addr));
        try t.expect(r.h.sourceFor(r.now, far, true).?.eql(slaac));

        // Over ten days there is always exactly one, or during the hand-over two, that is not
        // deprecated, and never more than three in all (section 3.8).
        var at: u64 = 0;
        while (at < 10 * day) : (at += hour / 2) {
            if (at % (6 * hour) == 0) try r.message("ra-prefix-week");
            try r.run(hour / 2);
            r.forget();
            const now = temporaries(&r, &buf);
            var preferred: usize = 0;
            for (now) |e| {
                try t.expect(e.valid_until - e.created <= 2 * day);
                if (e.state == .assigned and !e.deprecated(r.now)) preferred += 1;
            }
            try t.expect(now.len <= 4 and preferred >= 1 and preferred <= 2);
        }
        // `first` is long gone.
        try t.expectEqual(null, r.h.addresses.find(first.addr));
    }
}

test "temporary addresses: none for a deprecated prefix, a new one when it comes back, none when off" {
    var r: Rig = try .init(.{ .temporary = true });
    defer r.deinit();
    var buf: [16]addrconf.Entry = undefined;
    try r.message("ra-prefix-preferred-0");
    try t.expectEqual(0, temporaries(&r, &buf).len);
    try r.message("ra-prefix-week");
    try r.run(3000);
    try t.expectEqual(1, temporaries(&r, &buf).len);
    // Section 3.5: deprecated by a zero lifetime, it gets no successor.
    try r.message("ra-prefix-preferred-0");
    try r.run(3000);
    try t.expectEqual(1, temporaries(&r, &buf).len);
    try t.expect(temporaries(&r, &buf)[0].deprecated(r.now));
    // Preferred again, and it is still replaced in time.
    try r.message("ra-prefix-week");
    try t.expect(!temporaries(&r, &buf)[0].deprecated(r.now));
    try r.run(24 * hour);
    try t.expectEqual(2, temporaries(&r, &buf).len);

    var off: Rig = try .init(.{});
    defer off.deinit();
    try off.message("ra-prefix-week");
    try t.expectEqual(0, temporaries(&off, &buf).len);
}

test "temporary addresses: a collision makes another, four tries in all" {
    var r: Rig = try .init(.{ .temporary = true });
    defer r.deinit();
    try r.message("ra-prefix-week");
    var buf: [16]addrconf.Entry = undefined;
    for (0..4) |i| {
        const e = temporaries(&r, &buf);
        try t.expectEqual(1, e.len);
        try t.expectEqual(.tentative, e[0].state);
        try t.expectEqual(i, e[0].attempts);
        try t.expect(r.h.addresses.advertised(r.now, r.h.csprng.random(), e[0].addr, 1000));
        try r.settle();
    }
    try t.expectEqual(.duplicate, temporaries(&r, &buf)[0].state);
    try r.message("ra-prefix-week"); // given up: not again on this link
    try t.expectEqual(1, temporaries(&r, &buf).len);
}

// ---- neighbors ----

test "resolution: scapy's solicitation, the queue, and release in order" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    const peer = ip("fe80::77");
    for (0..3) |i| try r.h.send(r.now, .{ .dst = peer, .protocol = 17 }, &.{ 0, @intCast(i), 0, 0, 0, 8, 0, 1 });
    try r.settle();
    try r.expectSent("want-ns-multicast");
    // An answer, scapy's with the addresses changed, releases all three, first come first out.
    var buf: [2048]u8 = undefined;
    var na: [86]u8 = undefined;
    @memcpy(&na, vectors.message("na-R0-S1-O1-same", &buf));
    na[14 + 8 ..][0..16].* = peer.bytes;
    na[14 + 48 ..][0..16].* = peer.bytes;
    @memset(na[56..58], 0);
    std.mem.writeInt(u16, na[56..58], ipv6.checksum.compute(peer, rig.host_ll, 58, na[54..86]), .big);
    try r.receive(&na);
    try t.expectEqual(3, r.sent.items.len);
    for (r.sent.items, 0..) |s, i| {
        try t.expectEqual(rig.other_mac, s.frame[0..6].*);
        try t.expectEqual(i, s.frame[55]);
    }
}

test "unreachability: scapy's unicast probe; then each packet that waited comes back as a failure" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    const peer = ip("fe80::77");
    _ = r.h.neighbors.learn(r.now, peer, rig.other_mac);
    try r.udp(peer);
    try r.settle();
    r.forget();
    try r.run(5000);
    try r.expectSent("want-ns-unicast");
    try r.run(3000);
    r.forget();

    // Gone now. Two packets wait, nobody answers: code 3 for both (section 7.2.2).
    try r.udp(peer);
    try r.udp(peer);
    var failures: usize = 0;
    for (0..10) |_| {
        while (r.h.poll(r.now)) |e| {
            const f = e.failure;
            failures += 1;
            try t.expectEqual(.destination_unreachable, f.type);
            try t.expectEqual(3, f.code);
            try t.expect(f.dst.eql(peer) and f.from.eql(rig.host_ll) and f.protocol == 17);
            try t.expectEqual(8, f.payload.len);
        }
        while (r.h.nextFrame()) |_| {}
        r.now += 500;
    }
    try t.expectEqual(2, failures);
}

test "queue: eight frames wait per neighbor, the oldest replaced; half the pool for all" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    for (0..12) |i| try r.h.send(r.now, .{ .dst = ip("fe80::77"), .protocol = 17 }, &.{ 0, @intCast(i), 0, 0, 0, 8, 0, 1 });
    var numbers: std.StaticBitSet(12) = .empty;
    for (&r.h.frames) |*f| if (f.state == .waiting) numbers.set(f.bytes[55]);
    try t.expectEqual(8, numbers.count());
    try t.expectEqual(4, numbers.findFirstSet().?);
    for (0..40) |i| try r.udp(ip("fe80::").withInterfaceId(@splat(@intCast(i + 1))));
    var waiting: usize = 0;
    for (&r.h.frames) |*f| waiting += @intFromBool(f.state == .waiting);
    try t.expectEqual(16, waiting);
    // So a known neighbor can still be reached.
    r.neighbor(ip("fe80::88"), rig.other_mac);
    try r.udp(ip("fe80::88"));
    // Frames nobody takes are not overwritten.
    var sent: usize = 1;
    while (true) : (sent += 1) r.udp(ip("fe80::88")) catch |err| {
        try t.expectEqual(error.QueueFull, err);
        break;
    };
    try t.expectEqual(16, sent);
}

test "queue: a packet whose source address expired while it waited is not sent" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.message("ra-prefix-short");
    try r.run(59_000);
    const peer = ip("2001:db8:1::77");
    try t.expect(r.h.sourceFor(r.now, peer, false).?.eql(slaac));
    try r.udp(peer);
    try r.run(1500);
    r.forget();
    // The answer comes after the address is gone. (It is sent to the link-local address.)
    try r.message("na-R0-S1-O1-same");
    try t.expectEqual(.reachable, r.h.neighbors.find(peer).?.state);
    try r.none();
}

// ---- redirects (section 8) ----

test "redirects: to a better router or the destination itself, from the current router only" {
    const Case = struct { name: []const u8, mac: ?u8 };
    for ([_]Case{
        .{ .name = "redirect-router", .mac = 0x55 },
        .{ .name = "redirect-on-link", .mac = 0x55 },
        .{ .name = "redirect-global-target", .mac = null },
        .{ .name = "redirect-multicast", .mac = null },
        .{ .name = "redirect-not-the-router", .mac = null },
        .{ .name = "redirect-global-source", .mac = null },
        .{ .name = "redirect-forwarded", .mac = null },
        .{ .name = "redirect-unknown-destination", .mac = null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.name});
        var r: Rig = try .init(.{});
        defer r.deinit();
        try r.message("ra-prefix-week");
        r.neighbor(rig.router_ll, rig.router_mac); // it answers; the redirect's target will not
        try r.run(3000);
        try t.expectEqual(rig.router_mac, (try r.hop(far)).?);
        try r.message(c.name);
        const want: ipv6.Mac = if (c.mac) |m| .{ 2, 0, 0, 0, 0, m } else rig.router_mac;
        try t.expectEqual(want, (try r.hop(far)).?);
        if (c.mac == null) continue;
        // A change of routers does not undo it; the new hop failing does.
        try r.message("ra-other-router");
        try t.expectEqual(want, (try r.hop(far)).?);
        try r.run(9000);
        try t.expectEqual(rig.router_mac, (try r.hop(far)).?);
        const target = r.h.neighbors.find(ip("fe80::55"));
        try t.expectEqual(null, target);
    }
}

// ---- path MTU (RFC 8201) ----

test "path MTU: down only, not under 1280, for destinations in use, and forgotten after ten minutes" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.message("ra-prefix-week");
    try r.run(3000);
    try t.expectEqual(rig.router_mac, (try r.hop(far)).?);
    for ([_]struct { []const u8, u16, bool }{
        .{ "too-big-1279", 1500, false },
        .{ "too-big-70000", 1500, true },
        .{ "too-big-1500", 1500, true },
        .{ "too-big-1450", 1450, true },
        .{ "too-big-1500", 1450, true },
        .{ "too-big-1400", 1400, true },
        .{ "too-big-1450", 1400, true },
        .{ "too-big-stranger", 1400, false },
        .{ "too-big-1280", 1280, true },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try r.message(c[0]);
        try t.expectEqual(c[1], r.h.pathMtu(r.now, far));
        // The packetization layer hears about its packet either way (section 5.2).
        try t.expectEqual(c[2], r.event != null);
        if (r.event) |e| {
            try t.expectEqual(.packet_too_big, e.failure.type);
            try t.expect(e.failure.dst.eql(far));
            try t.expectEqual(17, e.failure.protocol);
        }
    }
    try t.expectEqual(1500, r.h.pathMtu(r.now, near));
    try t.expectEqual(1500, r.h.pathMtu(r.now, ip("2001:db8:7::7")));

    // What does not fit is refused, or cut to the path.
    r.neighbor(rig.router_ll, rig.router_mac);
    r.forget();
    const data: [3000]u8 = @splat(1);
    try t.expectError(error.TooBig, r.h.send(r.now, .{ .dst = far, .protocol = 17 }, data[0..1241]));
    try r.h.send(r.now, .{ .dst = far, .protocol = 17 }, data[0..1240]);
    try r.h.send(r.now, .{ .dst = far, .protocol = 17, .fragment = true }, &data);
    try r.settle();
    try t.expectEqual(4, r.sent.items.len);
    for (r.sent.items) |s| try t.expect(s.frame.len <= 14 + 1280);

    try r.run(599_999);
    try t.expectEqual(1280, r.h.pathMtu(r.now, far));
    try r.run(1);
    try t.expectEqual(1500, r.h.pathMtu(r.now, far));
}

test "path MTU: the table itself refuses values under 1280" {
    var d: ipv6.route.Destinations(2) = .{};
    _ = d.touch(0, far, true);
    try t.expect(!d.tooBig(0, far, 1279, 1500));
    try t.expectEqual(1500, d.pathMtu(0, far, 1500));
    try t.expect(d.tooBig(0, far, 1280, 1500));
    // A full table forgets the destination used longest ago.
    _ = d.touch(1, near, true);
    _ = d.touch(2, far, true);
    _ = d.touch(3, ip("2001:db8::3"), true);
    try t.expect(d.find(near) == null and d.find(far) != null);
}

// ---- multicast listeners (RFC 9777) ----

const group = ip("ff0e::7");

fn reports(r: *Rig) usize {
    var n: usize = 0;
    for (r.sent.items) |s| switch (s.icmp()) {
        131, 132, 143 => n += 1,
        else => {},
    };
    return n;
}

test "MLD: joining and leaving, twice each, within a second" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    for ([_][]const u8{ "want-mld2-join", "want-mld2-leave" }) |want| {
        const start = r.now;
        if (std.mem.eql(u8, want, "want-mld2-join")) try r.h.join(r.now, group) else r.h.leave(r.now, group);
        try r.settle();
        try r.expectSent(want);
        try r.run(10_000);
        try t.expect(r.sent.items[0].at > start and r.sent.items[0].at <= start + 1000);
        try r.expectSent(want);
    }
    try t.expect(!r.h.groups.isMember(group));
    // Joins are counted; ff02::1 and node-local groups are never reported.
    try r.h.join(r.now, group);
    try r.h.join(r.now, group);
    r.h.leave(r.now, group);
    try t.expect(r.h.groups.isMember(group));
    try r.run(3000);
    r.forget();
    try r.h.join(r.now, .all_nodes);
    try r.h.join(r.now, ip("ff01::5"));
    try r.run(3000);
    try r.none();
    try t.expectError(error.NotMulticast, r.h.join(r.now, far));
}

test "MLD: queries are answered once, with the right record, inside the maximum delay" {
    const Case = struct { query: []const u8, want: ?[]const u8, within: u64 = 1000 };
    for ([_]Case{
        .{ .query = "mld2-general", .want = "want-mld2-current" },
        // 0x9234 is (0x234 | 0x1000) << (1 + 3) = 74560 ms (section 5.1.3).
        .{ .query = "mld2-general-float", .want = "want-mld2-current", .within = 74_560 },
        .{ .query = "mld2-group", .want = "want-mld2-group" },
        .{ .query = "mld2-sources", .want = "want-mld2-sources" },
        .{ .query = "mld2-sources-many", .want = "want-mld2-group" }, // too many to list
        // Section 6.2: each of these is dropped.
        .{ .query = "mld-no-router-alert", .want = null },
        .{ .query = "mld-hop-limit-2", .want = null },
        .{ .query = "mld-global-source", .want = null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.query});
        var latest: u64 = 0;
        for (0..30) |seed| {
            var r: Rig = try .init(.{ .seed = @intCast(seed) });
            defer r.deinit();
            try r.h.join(r.now, group);
            try r.run(3000);
            r.forget();
            const start = r.now;
            try r.message(c.query);
            try r.message(c.query); // asked twice, answered once
            try r.run(100_000);
            if (c.want) |want| {
                latest = @max(latest, r.sent.items[0].at - start);
                try r.expectSent(want);
            } else try r.none();
        }
        if (c.want != null) try t.expect(latest <= c.within and latest > c.within / 2);
    }
    // For a group we do not listen to: silence.
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.message("mld2-group");
    try r.run(3000);
    try r.none();
}

test "MLD: an answer to a general query that comes first covers a group query (rule 1)" {
    var covered: usize = 0;
    var separate: usize = 0;
    for (0..40) |seed| {
        var r: Rig = try .init(.{ .seed = @intCast(seed) });
        defer r.deinit();
        try r.h.join(r.now, group);
        try r.run(3000);
        try r.message("mld2-general");
        try r.message("mld2-group");
        const general_at = r.h.groups.general_at orelse continue; // drew no delay at all
        for (r.h.groups.groups) |slot| if (slot) |g| {
            if (!g.addr.eql(group)) continue;
            if (g.answer_at) |at| {
                try t.expect(at < general_at);
                separate += 1;
            } else covered += 1;
        };
    }
    try t.expect(covered > 5 and separate > 5);
}

test "MLDv1: a version 1 querier gets version 1 messages, until it has been gone long enough" {
    var r: Rig = try .init(.{});
    defer r.deinit();
    try r.h.join(r.now, group);
    try r.run(3000);
    r.forget();
    try r.message("mld1-general");
    try r.run(3000);
    // One report for each group: the host's solicited-node group and ff0e::7.
    try t.expectEqual(2, r.sent.items.len);
    var buf: [2048]u8 = undefined;
    const want = vectors.message("want-mld1-report", &buf);
    const ours: usize = if (r.sent.items[0].frame[2] == 0) 0 else 1;
    try t.expectEqualSlices(u8, want, r.sent.items[ours].frame);
    r.forget();
    // Someone else reports the group first: no need to (RFC 2710 section 4).
    try r.message("mld1-general");
    const asked = r.now;
    try r.message("mld1-overheard");
    try r.run(3000);
    try t.expectEqual(1, r.sent.items.len);
    r.forget();
    r.h.leave(r.now, group);
    try r.run(3000);
    try r.expectSent("want-mld1-done");
    // 2 * 125 s + 1 s after the last version 1 query it is version 2 again (section 9.12).
    r.now = asked + 251_000 - 1;
    try r.h.join(r.now, group);
    try r.settle();
    try t.expectEqual(131, (try r.one()).icmp());
    r.now += 3000;
    try r.settle();
    r.forget();
    r.h.leave(r.now, group);
    try r.settle();
    try t.expectEqual(143, (try r.one()).icmp());
}

// ---- sending and errors ----

test "send: every refusal, and the checksum it fills in" {
    var r: Rig = try .init(.{ .settled = false });
    defer r.deinit();
    try t.expectError(error.NoSource, r.udp(ip("fe80::77")));
    try r.run(20_000);
    try t.expectError(error.NoRoute, r.udp(far));
    try t.expectError(error.Local, r.udp(rig.host_ll));
    try t.expectError(error.Invalid, r.udp(.unspecified));
    try t.expectError(error.Invalid, r.udp(.loopback));
    const peer = ip("fe80::77");
    try t.expectError(error.BadSource, r.h.send(r.now, .{ .dst = peer, .src = far, .protocol = 17 }, "12345678"));
    try t.expectError(error.Invalid, r.h.send(r.now, .{ .dst = peer, .protocol = 17, .checksum_at = 6 }, "1234567"));
    try t.expectError(error.Invalid, r.h.send(r.now, .{ .dst = peer, .protocol = 17, .checksum_at = 0 }, ""));
    const big: [9000]u8 = @splat(0);
    try t.expectError(error.TooBig, r.h.send(r.now, .{ .dst = peer, .protocol = 17, .fragment = true }, &big));
    r.forget();
    r.neighbor(peer, rig.other_mac);
    try r.udp(peer);
    try r.settle();
    const p = (try r.one()).ip();
    try t.expect(ipv6.checksum.verify(p.header.src, p.header.dst, 17, p.bytes[40..]));
    // A UDP checksum that comes out as zero is sent as ffff (RFC 8200 section 8.1).
    const c = ipv6.checksum.compute(rig.host_ll, peer, 17, &.{ 0, 9, 0, 9, 0, 10, 0, 0, 0, 0 });
    var zero = [_]u8{ 0, 9, 0, 9, 0, 10, 0, 0, @intCast(c >> 8), @truncate(c) };
    try r.h.send(r.now, .{ .dst = peer, .protocol = 17, .checksum_at = 6 }, &zero);
    try r.settle();
    try t.expectEqual([2]u8{ 0xff, 0xff }, (try r.one()).frame[60..62].*);
}

test "receive: a datagram is delivered with its addresses; one from ::1, ourselves or nobody is not" {
    for ([_]struct { []const u8, bool }{
        .{ "fe80::77", true }, .{ "::1", false },             .{ "fe80::ff:fe00:1", false },
        .{ "::", false },      .{ "::ffff:10.0.0.1", false }, .{ "ff02::1", false },
    }) |c| {
        errdefer std.debug.print("from {s}\n", .{c[0]});
        var r: Rig = try .init(.{});
        defer r.deinit();
        var f: [66]u8 = undefined;
        f[0..6].* = rig.host_mac;
        f[6..12].* = rig.other_mac;
        f[12..14].* = .{ 0x86, 0xdd };
        (ipv6.packet.Header{ .payload_len = 12, .next_header = 17, .hop_limit = 9, .src = ip(c[0]), .dst = rig.host_ll }).write(f[14..54]);
        f[54..66].* = .{ 0, 1, 0, 2, 0, 10, 0, 0, 'h', 'i', 0xee, 0xee }; // 2 octets more than UDP says
        std.mem.writeInt(u16, f[60..62], ipv6.checksum.compute(ip(c[0]), rig.host_ll, 17, f[54..64]), .big);
        try r.receive(&f);
        try t.expectEqual(c[1], r.event != null);
        if (r.event) |e| {
            try t.expect(e.datagram.src.eql(ip(c[0])) and e.datagram.dst.eql(rig.host_ll));
            try t.expectEqualStrings("hi", e.datagram.payload[8..]);
        }
    }
}

test "errors: at most ten in a burst, then ten a second (RFC 4443 section 2.4 (f))" {
    var r: Rig = try .init(.{ .now = 1_000_000 });
    defer r.deinit();
    var rows: vectors.Rows = .init(@embedFile("linux_answers.tsv"));
    var buf: [2048]u8 = undefined;
    const frame = while (rows.next()) |x| {
        var row = x;
        if (std.mem.eql(u8, row.str(), "unknown-protocol")) break row.hex(&buf);
    } else return error.NoVector;
    try t.expect(r.h.addAddress(r.now, ip("2001:db8::1"), 64));
    try r.run(3000);
    r.neighbor(ip("2001:db8::99"), .{ 2, 0, 0, 0, 0, 0x99 });
    r.forget();
    for (0..50) |_| try r.receive(frame);
    const burst = r.sent.items.len;
    try t.expect(burst >= 5 and burst <= 10);
    try t.expectEqual(50 - burst, r.h.stats.errors_limited);
    for (0..200) |_| {
        r.now += 50;
        try r.receive(frame);
    }
    // A hundred tokens in ten seconds, at one or two each.
    const steady = r.sent.items.len - burst;
    try t.expect(steady >= 55 and steady <= 100);
}

test "ping: an echo request goes out whole and its reply comes back as an event" {
    var a: Rig = try .init(.{});
    defer a.deinit();
    a.neighbor(ip("fe80::77"), rig.other_mac);
    try a.h.ping(a.now, ip("fe80::77"), 0x1234, 7, "hello");
    try a.settle();
    const s = try a.one();
    try t.expectEqual(128, s.icmp());
    // Turn it into the reply.
    var reply: [100]u8 = undefined;
    const f = reply[0..s.frame.len];
    @memcpy(f, s.frame);
    f[0..6].* = rig.host_mac;
    f[14 + 8 ..][0..16].* = ip("fe80::77").bytes;
    f[14 + 24 ..][0..16].* = rig.host_ll.bytes;
    f[54] = 129;
    @memset(f[56..58], 0);
    std.mem.writeInt(u16, f[56..58], ipv6.checksum.compute(ip("fe80::77"), rig.host_ll, 58, f[54..]), .big);
    try a.receive(f);
    const e = a.event.?.echo_reply;
    try t.expect(e.src.eql(ip("fe80::77")) and e.id == 0x1234 and e.sequence == 7);
    try t.expectEqualStrings("hello", e.data);
}

// ---- hostile input ----

test "fuzz: mutated traffic never breaks the host, its bounds or its timers" {
    var corpus: std.ArrayList([]const u8) = .empty;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ @embedFile("messages.tsv"), @embedFile("linux_answers.tsv") }) |file| {
        var rows: vectors.Rows = .init(file);
        while (rows.next()) |x| {
            var row = x;
            _ = row.str();
            try corpus.append(a, row.hex(try a.alloc(u8, 2048)));
        }
    }
    var prng: std.Random.DefaultPrng = .init(0x4861 ^ options.fuzz_seed);
    const rng = prng.random();
    var h: rig.Host = undefined;
    var buf: [2048]u8 = undefined;
    for (0..10 * @as(usize, options.fuzz)) |round| {
        var now: u64 = 0;
        h.init(now, .{
            .seed = @splat(@truncate(round)),
            .addresses = .{ .mac = rig.host_mac, .temporary = round % 2 == 0, .dad_transmits = @intCast(round % 3) },
        });
        _ = h.addAddress(now, ip("2001:db8::1"), 64);
        for (0..1500) |_| {
            const base = corpus.items[rng.uintLessThan(usize, corpus.items.len)];
            var len = base.len;
            @memcpy(buf[0..len], base);
            for (0..rng.uintLessThan(usize, 4)) |_| {
                const at = rng.uintLessThan(usize, len);
                switch (rng.uintLessThan(u8, 4)) {
                    0 => buf[at] = rng.int(u8),
                    1 => buf[at] ^= @as(u8, 1) << rng.int(u3),
                    2 => len = @max(at, 1),
                    else => {
                        const from = corpus.items[rng.uintLessThan(usize, corpus.items.len)];
                        const end = @min(from.len, len);
                        if (at < end) @memcpy(buf[at..end], from[at..end]);
                    },
                }
            }
            if (rng.uintLessThan(u8, 8) != 0) fixUp(buf[0..len]);
            if (h.receive(now, buf[0..len])) |event| switch (event) {
                .datagram => |d| h.reject(now, d, .{ .unreachable_ = .port }),
                else => {},
            };
            if (rng.uintLessThan(u8, 4) == 0) {
                const dst = ip(([_][]const u8{ "2001:db8::99", "fe80::77", "2001:db8:9::9", "ff02::5" })[rng.uintLessThan(usize, 4)]);
                h.send(now, .{ .dst = dst, .protocol = 17, .checksum_at = 6, .fragment = true }, buf[0..@max(8, rng.uintLessThan(usize, 2000))]) catch {};
            }
            // The caller takes frames before it lets time pass.
            while (h.nextFrame()) |_| {}
            if (rng.boolean()) now += rng.uintLessThan(u64, ([_]u64{ 10, 5000, 10_000_000 })[rng.uintLessThan(usize, 3)]);
            while (true) {
                const event = h.poll(now);
                var took = false;
                while (h.nextFrame()) |f| {
                    took = true;
                    // Whatever goes out is well-formed.
                    const p = try ipv6.packet.Packet.parse(f[14..]);
                    try t.expect(f.len <= 1514 and p.bytes.len == f.len - 14);
                    try t.expect(!p.header.src.isMulticast());
                    errdefer std.debug.print("frame: {x}\n", .{f});
                    try t.expect(p.header.src.isUnspecified() or h.addresses.find(p.header.src) != null);
                }
                if (event == null and !took) break;
            }
            errdefer std.debug.print("now {d}: reassembly {?d}, groups {?d}, addresses {?d}, neighbors {?d}, routers {?d}, prefixes {?d}, solicit {d}@{d}, redraw {d}, mtu {d}, hop limit {d}\n", .{
                now, h.reassembler.nextDeadline(), h.groups.nextDeadline(), h.addresses.nextDeadline(h.neighbors.retrans_ms), h.neighbors.nextDeadline(), h.routers.nextDeadline(), h.prefixes.nextDeadline(), h.solicitations_left, h.solicit_at, h.redraw_at, h.link_mtu, h.hop_limit,
            });
            if (h.nextDeadline()) |at| try t.expect(at > now);
            try t.expect(h.link_mtu >= 1280 and h.hop_limit >= 32);
        }
    }
}

/// Make lengths and the ICMPv6 checksum right again, so that mutations get past the first checks.
fn fixUp(f: []u8) void {
    if (f.len < 62) return;
    std.mem.writeInt(u16, f[18..20], @intCast(f.len - 54), .big);
    const p = ipv6.packet.Packet.parse(f[14..]) catch return;
    const u = ipv6.packet.skim(p.bytes) orelse return;
    const at: usize = switch (u.protocol) {
        58 => 2,
        17 => 6,
        6 => 16,
        else => return,
    };
    const body = f[14 + u.offset ..];
    if (body.len < at + 2 or !u.first_fragment) return;
    @memset(body[at..][0..2], 0);
    std.mem.writeInt(u16, body[at..][0..2], ipv6.checksum.compute(p.header.src, p.header.dst, u.protocol, body), .big);
}
