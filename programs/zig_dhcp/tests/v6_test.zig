//! DHCPv6: the client, with this library's server and against answers made by hand.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const ipv6 = @import("zig_ipv6");
const world = @import("v6_world.zig");
const v6 = dhcp.v6;
const message = v6.message;
const code = message.code;
const a = world.a;
const p = world.p;
const testing = std.testing;

const Setup = world.Setup;

test "v6: solicit, advertise, request, reply: an address, a prefix and settings" {
    var s: Setup = .{};
    try s.init(.{ .mac = world.mac, .prefix = 56 }, world.base);
    defer s.deinit();
    const w = &s.wire;
    try w.run(w.now + 5000);
    try testing.expectEqualSlices(message.Type, &.{ .solicit, .request }, w.sent.items);
    const l = &w.held.?;
    try testing.expectEqual(2, l.items.len);
    const x = l.items.slice()[0];
    const y = l.items.slice()[1];
    try testing.expect(x.kind == .address and x.len == 128 and world.base.net.contains(x.address));
    try testing.expect(y.kind == .prefix and y.len == 56 and world.base.delegations[0].from.contains(y.address));
    try testing.expect(l.settings.dns.len == 2 and l.settings.dns.slice()[0].eql(a("2001:db8::53")));
    try testing.expectEqualStrings("example.org", l.settings.search.slice()[1].slice());
    try testing.expectEqual(1800_000, l.renew_at - (x.valid_until - 3600_000));
    try testing.expectEqual(2880_000, l.rebind_at - (x.valid_until - 3600_000));
}

test "v6: rapid commit: two messages, when both sides want it" {
    for ([_]bool{ true, false }) |both| {
        var s: Setup = .{};
        var sub = world.base;
        sub.rapid_commit = both;
        try s.init(.{ .mac = world.mac, .rapid_commit = true }, sub);
        defer s.deinit();
        try s.wire.run(s.wire.now + 5000);
        try testing.expect(s.wire.held != null);
        try testing.expectEqual(@as(usize, if (both) 1 else 2), s.wire.sent.items.len);
    }
}

test "v6: renewed at T1; without a server rebinds, expires, and comes back with the same address" {
    var s: Setup = .{};
    try s.init(.{ .mac = world.mac }, world.base);
    defer s.deinit();
    const w = &s.wire;
    try w.run(w.now + 5000);
    const first = w.held.?.items.slice()[0];
    try w.run(w.now + 4 * 1800_000);
    try testing.expectEqual(4, w.renewals);
    try testing.expectEqual(4, w.count(.renew));
    w.server = null;
    const began = w.held.?.items.slice()[0].valid_until - 3600_000;
    try w.run(began + 3599_000);
    try testing.expect(w.held != null and w.client.state == .rebinding);
    // 10 s, doubling to 600 s, each a tenth more or less (sections 7.6 and 15).
    const renews = w.count(.renew) - 4;
    try testing.expect(renews >= 6 and renews <= 8);
    try testing.expect(w.count(.rebind) >= 5 and w.count(.rebind) <= 7);
    try w.run(began + 3601_000);
    try testing.expectEqual(.expired, w.lost.?);
    w.server = &s.server;
    try w.run(w.now + 10_000_000);
    try testing.expect(w.held.?.items.slice()[0].address.eql(first.address));
}

test "v6: RFC 8415 section 15: how long between solicits" {
    var w: world.Wire = .{ .client = try .init(.{ .mac = world.mac }, world.prng.random()), .server = null };
    defer w.deinit();
    w.client.start(w.now);
    try testing.expect(w.client.nextDeadline() < w.now + 1000);
    w.now = w.client.nextDeadline();
    try w.drain();
    var before: u64 = 0;
    for (0..16) |i| {
        const wait = w.client.nextDeadline() - w.now;
        if (i == 0) try testing.expect(wait > 1000 and wait <= 1100) else if (before < 1500_000) {
            try testing.expect(wait * 10 >= before * 19 - 10 and wait * 10 <= before * 21 + 10);
        } else try testing.expect(wait >= 3240_000 and wait <= 3960_000);
        before = wait;
        w.now += wait;
        try w.drain();
    }
    try testing.expectEqual(17, w.count(.solicit));
}

test "v6: release and conflict" {
    var s: Setup = .{};
    try s.init(.{ .mac = world.mac, .prefix = 0 }, world.base);
    defer s.deinit();
    const w = &s.wire;
    try w.run(w.now + 5000);
    const first = w.held.?.items.slice()[0].address;
    // The address is taken: declined, the prefix kept, and an address asked for again.
    w.client.conflict(w.now, first);
    try w.drain();
    try testing.expectEqual(1, w.held.?.items.len);
    try testing.expectEqual(.prefix, w.held.?.items.slice()[0].kind);
    try testing.expectEqual(.declined, s.server.table.byAddress(first.bytes).?.state);
    try w.run(w.now + 120_000);
    try testing.expectEqual(2, w.held.?.items.len);
    w.client.release(w.now);
    try w.drain();
    try testing.expect(w.held == null and w.client.state == .idle and w.lost.? == .released);
    for (s.server.table.used()) |*e| try testing.expect(e.state != .leased);
    // Without an answer: four times more, then no longer.
    w.client.start(w.now);
    try w.run(w.now + 5000);
    w.server = null;
    const before = w.count(.release);
    w.client.release(w.now);
    try w.run(w.now + 100_000);
    try testing.expectEqual(4, w.count(.release) - before);
    try testing.expectEqual(.idle, w.client.state);
}

test "v6: a neighbour that claims every address slows the client down" {
    var s: Setup = .{};
    try s.init(.{ .mac = world.mac }, world.base);
    defer s.deinit();
    const w = &s.wire;
    const from = w.now;
    var conflicts: usize = 0;
    while (w.now < from + 600_000) {
        try w.run(w.now + 100);
        if (w.held) |*l| {
            conflicts += 1;
            w.client.conflict(w.now, l.items.slice()[0].address);
        }
    }
    try testing.expect(conflicts >= 10 and conflicts <= 18);
}

test "v6: the link came back: confirm for addresses, rebind for a prefix" {
    for ([_]?u8{ null, 56 }) |prefix| {
        var s: Setup = .{};
        try s.init(.{ .mac = world.mac, .prefix = prefix }, world.base);
        defer s.deinit();
        const w = &s.wire;
        try w.run(w.now + 5000);
        w.client.start(w.now);
        try w.run(w.now + 5000);
        try testing.expect(w.held != null and w.lost == null and w.client.state == .bound);
        try testing.expectEqual(1, w.count(if (prefix == null) .confirm else .rebind));
        // No answer: the lease goes on.
        w.server = null;
        w.client.start(w.now);
        try w.run(w.now + 12_000);
        try testing.expect(w.held != null and w.client.state == .bound);
        // Another link.
        var disk: @import("world.zig").Disk = .{};
        defer disk.deinit();
        var elsewhere = world.base;
        elsewhere.net = p("2001:db8:2::/64");
        elsewhere.ranges = comptime &.{.{ .first = a("2001:db8:2::1000"), .last = a("2001:db8:2::2000") }};
        elsewhere.delegations = comptime &.{.{ .from = p("2001:db8:9000::/40"), .len = 56 }};
        var other = try world.startServer(&disk, &.{elsewhere}, 1000);
        defer other.deinit(testing.allocator);
        w.server = &other;
        w.client.start(w.now);
        try w.run(w.now + 20_000);
        try testing.expectEqual(.refused, w.lost.?);
        try testing.expect(elsewhere.net.contains(w.held.?.items.slice()[0].address));
    }
}

test "v6: settings only, and again when they are old" {
    var s: Setup = .{};
    try s.init(.{ .mac = world.mac, .address = false }, world.base);
    defer s.deinit();
    const w = &s.wire;
    try w.run(w.now + 5000);
    try testing.expectEqualSlices(message.Type, &.{.information_request}, w.sent.items);
    try testing.expectEqual(2, w.settings.?.dns.len);
    try w.run(w.now + 86400_000 + 1000);
    try testing.expectEqual(2, w.count(.information_request));
    try testing.expectEqual(0, s.server.table.len);
}

/// Two hosts of `zig_ipv6` on one wire: the client runs on [0], the server on [1].
const Stack = struct {
    const Host = ipv6.Host(.{});
    hosts: []Host,
    server: *v6.Server,
    client: v6.Client,

    fn sendUdp(h: *Host, now: u64, dst: ipv6.Address, from: u16, to: u16, payload: []const u8) !void {
        var buf: [8 + message.max_len]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], from, .big);
        std.mem.writeInt(u16, buf[2..4], to, .big);
        std.mem.writeInt(u16, buf[4..6], @intCast(8 + payload.len), .big);
        buf[6..8].* = .{ 0, 0 };
        @memcpy(buf[8..][0..payload.len], payload);
        try h.send(now, .{ .dst = dst, .protocol = 17, .checksum_at = 6 }, buf[0 .. 8 + payload.len]);
    }

    /// Bring every waiting frame across. True when the ping was answered.
    fn exchange(s: *Stack, now: u64) !bool {
        var answered = false;
        for (s.hosts) |*h| while (h.poll(now)) |_| {};
        var moved = true;
        while (moved) {
            moved = false;
            for (s.hosts, 0..) |*h, i| while (h.nextFrame()) |f| {
                moved = true;
                var copy: [ipv6.host.max_frame]u8 = undefined;
                @memcpy(copy[0..f.len], f);
                switch (s.hosts[1 - i].receive(now, copy[0..f.len]) orelse continue) {
                    .echo_reply => answered = true,
                    .failure => {},
                    .datagram => |d| {
                        const u = d.payload;
                        const port = std.mem.readInt(u16, u[2..4], .big);
                        if (i == 0 and port == message.server_port) {
                            var out: [message.max_len]u8 = undefined;
                            const r = s.server.receive(now / 1000, .{ .link = 0, .src = d.src, .multicast = d.dst.isMulticast(), .payload = u[8..] }, &out) orelse continue;
                            try sendUdp(&s.hosts[1], now, d.src, message.server_port, r.port, r.payload);
                        } else if (i == 1 and port == message.client_port) s.client.receive(now, u[8..]);
                    },
                }
            };
        }
        return answered;
    }
};

test "v6: over zig_ipv6: SLAAC's link-local address, a duplicate declined, the next address used" {
    const hosts = try testing.allocator.alloc(Stack.Host, 2);
    defer testing.allocator.free(hosts);
    for (hosts, [_]u8{ 1, 0xaa }) |*h, n| h.init(0, .{ .addresses = .{ .mac = .{ 2, 0, 0, 0, 0, n } }, .seed = @splat(n) });
    try testing.expect(hosts[1].addAddress(0, a("2001:db8:1::1"), 64));
    try hosts[1].join(0, message.servers);
    var disk: @import("world.zig").Disk = .{};
    defer disk.deinit();
    var sub = world.base;
    sub.ranges = comptime &.{.{ .first = a("2001:db8:1::10"), .last = a("2001:db8:1::11") }};
    var server = try world.startServer(&disk, &.{sub}, 0);
    defer server.deinit(testing.allocator);
    var s: Stack = .{ .hosts = hosts, .server = &server, .client = try .init(.{ .mac = world.mac }, world.prng.random()) };

    var started = false;
    var first: ?ipv6.Address = null;
    var mine: ?ipv6.Address = null;
    var configure_at: u64 = dhcp.client.never;
    var conflicts: usize = 0;
    var now: u64 = 0;
    const answered = while (now < 60_000) : (now += 50) {
        if (!started and hosts[0].addresses.linkLocal() != null and hosts[1].addresses.linkLocal() != null) {
            started = true;
            s.client.start(now);
            // As a router advertisement would tell.
            _ = hosts[0].addRouter(now, hosts[1].addresses.linkLocal().?);
        }
        var buf: [message.max_len]u8 = undefined;
        while (s.client.poll(now, &buf)) |o| switch (o) {
            .send => |m| try Stack.sendUdp(&hosts[0], now, message.servers, message.client_port, message.server_port, m),
            .event => |e| if (e == .bound) {
                mine = e.bound.items.slice()[0].address;
                configure_at = now;
                if (first == null) {
                    // Another host has that address already.
                    first = mine;
                    try testing.expect(hosts[1].addAddress(now, mine.?, 64));
                    configure_at = now + 5000;
                }
            },
        };
        if (now >= configure_at) {
            configure_at = dhcp.client.never;
            try testing.expect(hosts[0].addAddress(now, mine.?, 128));
        }
        if (mine) |m| if (hosts[0].addresses.find(m)) |e| switch (e.state) {
            .duplicate => {
                conflicts += 1;
                _ = hosts[0].addresses.removeAddress(m);
                mine = null;
                s.client.conflict(now, m);
            },
            .assigned => hosts[0].ping(now, a("2001:db8:1::1"), 1, 1, "x") catch {},
            else => {},
        };
        if (try s.exchange(now)) break true;
    } else false;
    try testing.expect(answered);
    try testing.expectEqual(1, conflicts);
    try testing.expect(!mine.?.eql(first.?));
    try testing.expectEqual(.declined, server.table.byAddress(first.?.bytes).?.state);
}

// ---- answers made by hand ----

const Ia = struct { kind: message.Kind = .address, id: [4]u8 = world.mac[2..6].*, t1: u32 = 0, t2: u32 = 0, status: ?message.Status = null, items: []const message.Item = &.{} };
const good: message.Item = .{ .address = a("2001:db8:1::5"), .len = 128, .preferred = 3600, .valid = 7200 };

const Answer = struct {
    type: message.Type,
    xid: ?u24 = null,
    server: ?[]const u8 = &world.server_duid,
    client: ?[]const u8 = &message.duidOf(world.mac),
    status: ?message.Status = null,
    ias: []const Ia = &.{.{ .items = &.{good} }},
    extra: []const message.Option = &.{},
};
/// Hand in an answer; how many messages and events came of it.
fn give(c: *v6.Client, now: u64, x: Answer) !usize {
    var buf: [message.max_len]u8 = undefined;
    var w: message.Writer = .{ .buf = &buf };
    try w.header(x.type, x.xid orelse c.xid);
    if (x.server) |d| try w.put(code.server_id, d);
    if (x.client) |d| try w.put(code.client_id, d);
    if (x.status) |s| try w.putStatus(s);
    for (x.ias) |ia| {
        const m = try w.beginAssociation(ia.kind, ia.id);
        for (ia.items) |i| try w.putItem(ia.kind, i);
        if (ia.status) |s| try w.putStatus(s);
        w.setTimes(m, ia.t1, ia.t2);
        w.end(m);
    }
    for (x.extra) |e| try w.put(e.code, e.data);
    c.receive(now, w.written());
    var n: usize = 0;
    while (c.poll(now, &buf)) |_| n += 1;
    return n;
}
fn soliciting(o: v6.client.Options) !v6.Client {
    var c: v6.Client = try .init(o, world.prng.random());
    var buf: [message.max_len]u8 = undefined;
    c.options.max_delay_ms = 0;
    c.start(0);
    while (c.poll(0, &buf)) |_| {}
    return c;
}
const at_once: message.Option = .{ .code = code.preference, .data = &.{255} };
fn boundTo(ias: []const Ia) !v6.Client {
    var c = try soliciting(.{ .mac = world.mac, .prefix = 0 });
    _ = try give(&c, 0, .{ .type = .advertise, .ias = ias, .extra = &.{at_once} });
    try testing.expectEqual(.requesting, c.state);
    _ = try give(&c, 0, .{ .type = .reply, .ias = ias });
    return c;
}

test "v6: answers that are not for this exchange or this client" {
    var c = try soliciting(.{ .mac = world.mac, .servers = &.{&world.server_duid} });
    for ([_]Answer{
        .{ .type = .advertise, .xid = c.xid +% 1 },
        .{ .type = .advertise, .server = null },
        .{ .type = .advertise, .server = "\x00\x03other" },
        .{ .type = .advertise, .client = null },
        .{ .type = .advertise, .client = "\x00\x03other" },
        .{ .type = .advertise, .status = .unspecified },
        .{ .type = .advertise, .ias = &.{} },
        .{ .type = .advertise, .ias = &.{.{ .status = .no_addresses }} },
        .{ .type = .advertise, .ias = &.{.{ .id = @splat(9), .items = &.{good} }} },
        // Not asked for.
        .{ .type = .advertise, .ias = &.{.{ .kind = .prefix, .items = &.{.{ .address = a("2001:db8:8000::"), .len = 56, .preferred = 600, .valid = 600 }} }} },
        .{ .type = .reply },
        .{ .type = .reply, .extra = &.{.{ .code = code.rapid_commit, .data = "" }} },
    }) |bad| {
        var x = bad;
        x.extra = if (bad.extra.len == 0) &.{at_once} else bad.extra;
        _ = try give(&c, 1, x);
        try testing.expectEqual(.soliciting, c.state);
        try testing.expectEqual(null, c.chosen);
    }
    _ = try give(&c, 1, .{ .type = .advertise, .extra = &.{at_once} });
    try testing.expectEqual(.requesting, c.state);
    c.options.servers = &.{};
    _ = try give(&c, 1, .{ .type = .reply, .server = "\x00\x03other" });
    _ = try give(&c, 1, .{ .type = .reply, .status = .unspecified });
    try testing.expectEqual(.requesting, c.state);
    _ = try give(&c, 1, .{ .type = .reply });
    try testing.expectEqual(.bound, c.state);
}

test "v6: the best advertisement of the first second is taken" {
    var c = try soliciting(.{ .mac = world.mac });
    const pref = struct {
        fn f(comptime v: u8) []const message.Option {
            return comptime &.{.{ .code = code.preference, .data = &.{v} }};
        }
    }.f;
    _ = try give(&c, 10, .{ .type = .advertise, .server = "\x00\x03one" });
    _ = try give(&c, 20, .{ .type = .advertise, .server = "\x00\x03two", .extra = pref(7) });
    _ = try give(&c, 30, .{ .type = .advertise, .server = "\x00\x03three", .extra = pref(7) });
    try testing.expectEqual(.soliciting, c.state);
    var buf: [message.max_len]u8 = undefined;
    const now = c.nextDeadline();
    while (c.poll(now, &buf)) |o| {
        const m = try message.Message.parse(o.send);
        try testing.expectEqual(.request, m.type);
        try testing.expectEqualStrings("\x00\x03two", (try m.options.duid(code.server_id)).?);
    }
}

test "v6: addresses and prefixes that nobody can use" {
    for ([_]Ia{
        .{ .items = &.{.{ .address = a("::"), .len = 128, .preferred = 600, .valid = 600 }} },
        .{ .items = &.{.{ .address = a("::1"), .len = 128, .preferred = 600, .valid = 600 }} },
        .{ .items = &.{.{ .address = a("fe80::1"), .len = 128, .preferred = 600, .valid = 600 }} },
        .{ .items = &.{.{ .address = a("ff02::1"), .len = 128, .preferred = 600, .valid = 600 }} },
        .{ .items = &.{.{ .address = a("::ffff:192.0.2.1"), .len = 128, .preferred = 600, .valid = 600 }} },
        // Section 21.6: preferred for longer than valid.
        .{ .items = &.{.{ .address = good.address, .len = 128, .preferred = 601, .valid = 600 }} },
        .{ .items = &.{.{ .address = good.address, .len = 128, .preferred = 59, .valid = 59 }} },
        .{ .items = &.{.{ .address = good.address, .len = 128, .preferred = 0, .valid = 0 }} },
        // Section 21.4: T1 after T2.
        .{ .t1 = 300, .t2 = 200, .items = &.{good} },
        .{ .kind = .prefix, .items = &.{.{ .address = a("2001:db8::"), .len = 8, .preferred = 600, .valid = 600 }} },
        .{ .kind = .prefix, .items = &.{.{ .address = a("2001:db8::"), .len = 128, .preferred = 600, .valid = 600 }} },
        .{ .kind = .prefix, .items = &.{.{ .address = a("fe80::"), .len = 64, .preferred = 600, .valid = 600 }} },
    }) |bad| {
        var ia = bad;
        if (ia.kind == .prefix) ia.id = world.mac[2..6].*;
        var c = try soliciting(.{ .mac = world.mac, .prefix = 0 });
        _ = try give(&c, 1, .{ .type = .advertise, .ias = &.{ia}, .extra = &.{at_once} });
        try testing.expectEqual(.soliciting, c.state);
    }
}

test "v6: T1 and T2: the server's when they make sense, never all the time" {
    const T = struct { ia: Ia, t1: u64, t2: u64 };
    for ([_]T{
        .{ .ia = .{ .t1 = 1000, .t2 = 2000, .items = &.{good} }, .t1 = 1000, .t2 = 2000 },
        // Left to the client: half and eight tenths of the preferred lifetime.
        .{ .ia = .{ .items = &.{good} }, .t1 = 1800, .t2 = 2880 },
        .{ .ia = .{ .t1 = 1, .t2 = 2, .items = &.{good} }, .t1 = 30, .t2 = 30 },
        .{ .ia = .{ .t1 = 99999, .t2 = 99999, .items = &.{good} }, .t1 = 7200, .t2 = 7200 },
    }) |t| {
        const c = try boundTo(&.{t.ia});
        try testing.expectEqual(.bound, c.state);
        try testing.expectEqual(t.t1 * 1000, c.lease.renew_at);
        try testing.expectEqual(t.t2 * 1000, c.lease.rebind_at);
    }
    const for_ever: message.Item = .{ .address = good.address, .len = 128, .preferred = message.infinity, .valid = message.infinity };
    const c = try boundTo(&.{.{ .items = &.{for_ever} }});
    try testing.expectEqual(dhcp.client.never, c.nextDeadline());
}

test "v6: what a renewal can do: end one address, bring another, say no" {
    const second: message.Item = .{ .address = a("2001:db8:1::6"), .len = 128, .preferred = 3600, .valid = 7200 };
    var end = good;
    end.preferred = 0;
    end.valid = 0;
    var buf: [message.max_len]u8 = undefined;
    var c = try boundTo(&.{.{ .items = &.{good} }});
    const now = c.nextDeadline();
    while (c.poll(now, &buf)) |_| {}
    try testing.expectEqual(.renewing, c.state);
    // Only the server the lease is from is asked; an answer without our IA is none.
    _ = try give(&c, now, .{ .type = .reply, .server = "\x00\x03other" });
    _ = try give(&c, now, .{ .type = .reply, .ias = &.{} });
    try testing.expectEqual(.renewing, c.state);
    _ = try give(&c, now, .{ .type = .reply, .ias = &.{.{ .items = &.{ end, second } }} });
    try testing.expectEqual(.bound, c.state);
    try testing.expectEqual(1, c.lease.items.len);
    try testing.expect(c.lease.items.slice()[0].address.eql(second.address));
    // The server has forgotten: asked for anew, the address kept meanwhile.
    const later = c.nextDeadline();
    while (c.poll(later, &buf)) |_| {}
    _ = try give(&c, later, .{ .type = .reply, .ias = &.{.{ .status = .no_binding }} });
    try testing.expect(c.state == .requesting and c.held);
    _ = try give(&c, later, .{ .type = .reply, .ias = &.{.{ .status = .no_binding }} });
    try testing.expect(c.state == .bound and c.held);
    try testing.expectEqual(later + 60_000, c.nextDeadline());
    // The last one ended.
    while (c.poll(later + 60_000, &buf)) |_| {}
    end.address = second.address;
    _ = try give(&c, later + 60_000, .{ .type = .reply, .ias = &.{.{ .items = &.{end} }} });
    try testing.expect(c.state == .waiting and !c.held);
}

test "v6: SOL_MAX_RT counts within its bounds only, even with a refusal" {
    var c = try soliciting(.{ .mac = world.mac });
    for ([_]struct { u32, u64 }{ .{ 59, 3600 }, .{ 86401, 3600 }, .{ 120, 120 } }) |t| {
        var v: [4]u8 = undefined;
        std.mem.writeInt(u32, &v, t[0], .big);
        _ = try give(&c, 1, .{ .type = .advertise, .status = .no_addresses, .ias = &.{}, .extra = &.{.{ .code = code.sol_max_rt, .data = &v }} });
        try testing.expectEqual(t[1] * 1000, c.sol_max);
    }
}

test "v6: section 14.1: no more than 20 messages at once, whatever a server does" {
    var c = try soliciting(.{ .mac = world.mac });
    var sent: usize = 1;
    var now: u64 = 0;
    // A server that offers at once and then refuses.
    while (now < 100_000) : (now += 10) {
        var buf: [message.max_len]u8 = undefined;
        while (c.poll(now, &buf)) |_| sent += 1;
        c.setbacks = 0;
        sent += switch (c.state) {
            .soliciting => try give(&c, now, .{ .type = .advertise, .extra = &.{at_once} }),
            .requesting => try give(&c, now, .{ .type = .reply, .status = .not_on_link }),
            else => 0,
        };
    }
    try testing.expect(sent > 100 and sent <= 20 + 100);
}

test "v6: an anonymous client sends only what RFC 7844 lists" {
    var orders: std.AutoHashMap(u64, void) = .init(testing.allocator);
    defer orders.deinit();
    for (0..600) |_| {
        var c: v6.Client = try .init(.{ .mac = world.mac, .duid = "\x00\x02secret", .iaid = "abcd".*, .anonymous = true, .max_delay_ms = 0 }, world.prng.random());
        c.start(0);
        var buf: [message.max_len]u8 = undefined;
        while (c.poll(0, &buf)) |o| {
            const m = try message.Message.parse(o.send);
            var it = m.options.iterator();
            var order: u64 = 0;
            while (it.next()) |x| {
                order = order * 100 + x.code;
                switch (x.code) {
                    // DUID-LL of the address in use.
                    code.client_id => try testing.expectEqualSlices(u8, &(.{ 0, 3, 0, 1 } ++ world.mac), x.data),
                    code.ia_na => try testing.expectEqualSlices(u8, &.{ 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, x.data),
                    code.elapsed_time => {},
                    code.option_request => try testing.expectEqual(6, x.data.len),
                    else => return error.TellsTooMuch,
                }
            }
            try orders.put(order, {});
        }
        // Settings only: no identifier at all (section 4.3.1).
        c.inform(0);
        while (c.poll(0, &buf)) |o| {
            const m = try message.Message.parse(o.send);
            try testing.expectEqual(null, try m.options.get(code.client_id));
        }
        _ = try give(&c, 0, .{ .type = .reply, .ias = &.{} });
        try testing.expectEqual(.informing, c.state);
        _ = try give(&c, 0, .{ .type = .reply, .ias = &.{}, .client = null });
        try testing.expectEqual(.informed, c.state);
    }
    try testing.expectEqual(24, orders.count());
}

test "v6: messages that are refused" {
    for ([_][]const u8{
        "",
        "\x07",
        "\x07\x00\x00",
        "\x00\x00\x00\x01", // no such type
        "\x0e\x00\x00\x01",
        "\x0c\x00\x00\x01", // a relay's
        "\x07\x00\x00\x01\x00", // half an option
        "\x07\x00\x00\x01\x00\x01\x00\x05abcd", // past the end
    }) |b| try testing.expectError(error.Malformed, message.Message.parse(b));
    // Twice what may be there once.
    const m = try message.Message.parse("\x07\x00\x00\x01\x00\x01\x00\x03abc\x00\x01\x00\x03abc");
    try testing.expectError(error.Malformed, m.options.duid(code.client_id));
    for ([_][]const u8{ "ab", &@as([131]u8, @splat(1)) }) |d| try testing.expect(!message.validDuid(d));
    try testing.expect(message.validDuid(&@as([130]u8, @splat(1))));
}
