//! DHCPv6: the server, asked by hand.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const ipv6 = @import("zig_ipv6");
const world = @import("v6_world.zig");
const Disk = @import("world.zig").Disk;
const v6 = dhcp.v6;
const message = v6.message;
const code = message.code;
const Subnet = v6.server.Subnet;
const a = world.a;
const p = world.p;
const testing = std.testing;
const gpa = testing.allocator;

const Ia = struct { kind: message.Kind = .address, id: u32 = 1, items: []const message.Item = &.{} };
const Ask = struct {
    type: message.Type,
    client: ?[]const u8 = "\x00\x03\x00\x01client",
    server: ?[]const u8 = null,
    ias: []const Ia = &.{.{}},
    extra: []const message.Option = &.{},
    src: ipv6.Address = world.client_address,
    multicast: bool = true,
    link: u32 = 0,
};
const mine: ?[]const u8 = &world.server_duid;
const asked: message.Option = .{ .code = code.option_request, .data = &.{ 0, 23, 0, 24, 0, 32 } };

fn build(buf: []u8, q: Ask) ![]const u8 {
    var w: message.Writer = .{ .buf = buf };
    try w.header(q.type, 0x123456);
    if (q.client) |d| try w.put(code.client_id, d);
    if (q.server) |d| try w.put(code.server_id, d);
    for (q.ias) |ia| {
        var id: [4]u8 = undefined;
        std.mem.writeInt(u32, &id, ia.id, .big);
        const m = try w.beginAssociation(ia.kind, id);
        for (ia.items) |i| try w.putItem(ia.kind, i);
        w.end(m);
    }
    for (q.extra) |e| try w.put(e.code, e.data);
    return w.written();
}

const Bench = struct {
    disk: Disk = .{},
    server: v6.Server = undefined,
    subnets: []const Subnet = undefined,
    now: u64 = 1000,
    out: [message.max_len]u8 = undefined,

    fn init(b: *Bench, subnets: []const Subnet) !void {
        b.subnets = subnets;
        b.server = try world.startServer(&b.disk, subnets, b.now);
    }
    fn restart(b: *Bench) !void {
        b.server.deinit(gpa);
        b.server = try world.startServer(&b.disk, b.subnets, b.now);
    }
    fn deinit(b: *Bench) void {
        b.server.deinit(gpa);
        b.disk.deinit();
    }
    fn ask(b: *Bench, q: Ask) !?message.Message {
        var buf: [message.max_len]u8 = undefined;
        const r = b.server.receive(b.now, .{ .link = q.link, .src = q.src, .multicast = q.multicast, .payload = try build(&buf, q) }, &b.out) orelse return null;
        try testing.expectEqual(message.client_port, r.port);
        const m = try message.Message.parse(r.payload);
        try testing.expectEqual(0x123456, m.xid);
        try testing.expectEqualSlices(u8, &world.server_duid, (try m.options.duid(code.server_id)).?);
        if (q.client) |c| try testing.expectEqualStrings(c, (try m.options.duid(code.client_id)).?);
        return m;
    }
    fn silent(b: *Bench, note: dhcp.server.Note, q: Ask) !void {
        try testing.expectEqual(null, try b.ask(q));
        try testing.expectEqual(note, b.server.note);
    }
    /// What the client has after a request for one address.
    fn get(b: *Bench, client: []const u8) !message.Item {
        const m = (try b.ask(.{ .type = .request, .client = client, .server = mine })).?;
        return (try only(&m)).item orelse error.NothingGranted;
    }
};

const Got = struct { status: message.Status, item: ?message.Item, t1: u32, t2: u32, id: u32 };
fn nth(m: *const message.Message, n: usize) !?Got {
    var it = m.options.iterator();
    var i: usize = 0;
    while (it.next()) |x| {
        const ia = try message.Association.parse(x) orelse continue;
        if (i == n) {
            var items = ia.items();
            return .{ .status = try ia.options.status(), .item = try items.next(), .t1 = ia.t1, .t2 = ia.t2, .id = std.mem.readInt(u32, &ia.id, .big) };
        }
        i += 1;
    }
    return null;
}
fn only(m: *const message.Message) !Got {
    try testing.expectEqual(null, try nth(m, 1));
    return (try nth(m, 0)) orelse error.NoAssociation;
}
fn item(address: ipv6.Address) message.Item {
    return .{ .address = address, .len = 128, .preferred = 0, .valid = 0 };
}

test "v6: section 16: messages a server discards" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    for ([_]message.Type{ .advertise, .reply, .reconfigure }) |t| try b.silent(.malformed, .{ .type = t });
    // With a server identifier where there is none, without one where there is, with another's.
    for ([_]message.Type{ .solicit, .confirm, .rebind }) |t| {
        try b.silent(.malformed, .{ .type = t, .server = mine });
        try b.silent(.not_ours, .{ .type = t, .multicast = false });
    }
    for ([_]message.Type{ .request, .renew, .release, .decline }) |t| {
        try b.silent(.malformed, .{ .type = t });
        try b.silent(.not_ours, .{ .type = t, .server = "\x00\x03other" });
        try b.silent(.malformed, .{ .type = t, .server = mine, .client = null });
        // Section 18.4: told to use multicast, and nothing else.
        const m = (try b.ask(.{ .type = t, .server = mine, .multicast = false })).?;
        try testing.expectEqual(.use_multicast, try m.options.status());
        try testing.expectEqual(null, try nth(&m, 0));
    }
    try b.silent(.malformed, .{ .type = .solicit, .client = null });
    try b.silent(.malformed, .{ .type = .information_request });
    try b.silent(.not_ours, .{ .type = .information_request, .ias = &.{}, .server = "\x00\x03other" });
    try b.silent(.not_ours, .{ .type = .solicit, .link = 1 });
    try b.silent(.not_ours, .{ .type = .solicit, .src = a("2001:db8:77::1") });
    try testing.expectEqual(0, b.server.table.len);
}

test "v6: an offer costs no write; a lease is on the disk first" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    const size = b.disk.file.items.len;
    const offered = (try only(&(try b.ask(.{ .type = .solicit })).?)).item.?;
    try testing.expectEqual(size, b.disk.file.items.len);
    const got = try b.get("\x00\x03\x00\x01client");
    try testing.expect(got.address.eql(offered.address));
    try testing.expect(b.disk.file.items.len > size);
    // Asked again at once: the same, without a write.
    const after = b.disk.file.items.len;
    try testing.expect((try b.get("\x00\x03\x00\x01client")).address.eql(got.address));
    try testing.expectEqual(after, b.disk.file.items.len);
    // After a restart it is still the client's, and nobody else's.
    try b.restart();
    try testing.expect(!(try b.get("\x00\x03\x00\x01other")).address.eql(got.address));
    try testing.expect((try b.get("\x00\x03\x00\x01client")).address.eql(got.address));
}

test "v6: nothing is promised that cannot be stored" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    b.disk.budget = 0;
    try b.silent(.storage_failed, .{ .type = .request, .server = mine });
    for (b.server.table.used()) |*e| try testing.expect(e.state != .leased);
    b.disk.budget = std.math.maxInt(usize);
    _ = try b.get("\x00\x03\x00\x01client");
}

test "v6: addresses cannot be guessed from one another, and hints are honoured when free" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    var last: u64 = 0;
    for (0..50) |i| {
        var id = "\x00\x03\x00\x01cl00".*;
        id[7] = @intCast('0' + i);
        const x = std.mem.readInt(u64, &(try b.get(&id)).address.interfaceId(), .big);
        try testing.expect(@max(x, last) - @min(x, last) > 1024);
        last = x;
    }
    const want = a("2001:db8:1::abcd");
    const q: Ask = .{ .type = .request, .server = mine, .ias = &.{.{ .items = &.{item(want)} }} };
    try testing.expect((try only(&(try b.ask(q)).?)).item.?.address.eql(want));
    var other = q;
    other.client = "\x00\x03\x00\x01other";
    try testing.expect(!(try only(&(try b.ask(other)).?)).item.?.address.eql(want));
}

test "v6: RFC 5453: reserved interface identifiers are not given out" {
    // Subnet-router anycast, and one of the subnet anycast addresses.
    for ([_][2]ipv6.Address{
        .{ a("2001:db8:1::"), a("2001:db8:1::1") },
        .{ a("2001:db8:1::fdff:ffff:ffff:ff7f"), a("2001:db8:1::fdff:ffff:ffff:ff80") },
    }, 0..) |ends, i| {
        var sub = world.base;
        sub.ranges = &.{.{ .first = ends[0], .last = ends[1] }};
        var b: Bench = .{};
        try b.init(&.{sub});
        defer b.deinit();
        const reserved = ends[i];
        const m = (try b.ask(.{ .type = .request, .server = mine, .ias = &.{.{ .items = &.{item(reserved)} }} })).?;
        try testing.expect((try only(&m)).item.?.address.eql(ends[1 - i]));
        const n = (try b.ask(.{ .type = .request, .server = mine, .client = "\x00\x03other" })).?;
        try testing.expectEqual(.no_addresses, (try only(&n)).status);
    }
}

test "v6: request for an address of another link" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    const got = try only(&(try b.ask(.{ .type = .request, .server = mine, .ias = &.{.{ .items = &.{item(a("2001:db8:9::1"))} }} })).?);
    try testing.expect(got.status == .not_on_link and got.item == null);
}

test "v6: section 18.3.3: confirm" {
    for ([_]bool{ true, false }) |authoritative| {
        var b: Bench = .{};
        var sub = world.base;
        sub.authoritative = authoritative;
        try b.init(&.{sub});
        defer b.deinit();
        const here = item(a("2001:db8:1::5"));
        const there = item(a("2001:db8:2::5"));
        const yes = (try b.ask(.{ .type = .confirm, .ias = &.{.{ .items = &.{here} }} })).?;
        try testing.expect(try yes.options.get(code.status) != null and try yes.options.status() == .success);
        const q: Ask = .{ .type = .confirm, .ias = &.{.{ .items = &.{ here, there } }} };
        if (authoritative) try testing.expectEqual(.not_on_link, try (try b.ask(q)).?.options.status()) else try b.silent(.unknown_client, q);
        // Without an address there is nothing to confirm.
        try b.silent(.unknown_client, .{ .type = .confirm });
    }
}

test "v6: section 18.3.4: renew: extended, wrong addresses ended, a new binding made" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    const got = try b.get("\x00\x03\x00\x01client");
    b.now += 1800;
    const wrong = a("2001:db8:1::77");
    const m = (try b.ask(.{ .type = .renew, .server = mine, .ias = &.{ .{ .items = &.{ item(got.address), item(wrong) } }, .{ .kind = .prefix, .id = 9 } } })).?;
    var found: usize = 0;
    var it = m.options.iterator();
    while (it.next()) |x| if (try message.Association.parse(x)) |ia| {
        try testing.expect(ia.t1 == 1800 and ia.t2 == 2880);
        var items = ia.items();
        while (try items.next()) |i| {
            found += 1;
            if (i.address.eql(wrong)) try testing.expectEqual(0, i.valid) else try testing.expectEqual(3600, i.valid);
        }
    };
    try testing.expectEqual(3, found);
    // It counts from the renewal, over a restart too.
    b.now += 3500;
    try b.restart();
    try testing.expectEqual(.leased, b.server.table.byAddress(got.address.bytes).?.state);
}

test "v6: section 18.3.5: rebind without a binding" {
    const T = struct { authoritative: bool, rapid: bool, foreign: bool, expect: enum { silent, ended, no_binding, leased } };
    for ([_]T{
        .{ .authoritative = true, .rapid = false, .foreign = true, .expect = .ended },
        .{ .authoritative = true, .rapid = false, .foreign = false, .expect = .no_binding },
        .{ .authoritative = true, .rapid = true, .foreign = false, .expect = .leased },
        .{ .authoritative = false, .rapid = false, .foreign = true, .expect = .silent },
        .{ .authoritative = false, .rapid = false, .foreign = false, .expect = .silent },
        .{ .authoritative = false, .rapid = true, .foreign = false, .expect = .silent },
    }) |t| {
        var b: Bench = .{};
        var sub = world.base;
        sub.authoritative = t.authoritative;
        sub.rapid_commit = t.rapid;
        try b.init(&.{sub});
        defer b.deinit();
        const x = item(if (t.foreign) a("2001:db8:9::5") else a("2001:db8:1::5000"));
        const q: Ask = .{ .type = .rebind, .ias = &.{.{ .items = &.{x} }} };
        if (t.expect == .silent) {
            try b.silent(.unknown_client, q);
            continue;
        }
        const got = try only(&(try b.ask(q)).?);
        switch (t.expect) {
            .ended => try testing.expect(got.item.?.valid == 0 and got.item.?.address.eql(x.address)),
            .no_binding => try testing.expect(got.status == .no_binding and got.item == null),
            .leased => try testing.expect(got.item.?.valid == 3600 and got.item.?.address.eql(x.address)),
            .silent => unreachable,
        }
    }
}

test "v6: release and decline: by the holder only" {
    for ([_]message.Type{ .release, .decline }) |t| {
        var b: Bench = .{};
        try b.init(&.{world.base});
        defer b.deinit();
        const got = try b.get("\x00\x03\x00\x01client");
        const state = struct {
            fn f(x: *Bench, addr: ipv6.Address) dhcp.table.State {
                return x.server.table.byAddress(addr.bytes).?.state;
            }
        }.f;
        const good: Ask = .{ .type = t, .server = mine, .ias = &.{.{ .items = &.{item(got.address)} }} };
        // Another client; another address; from another place.
        var q = good;
        q.client = "\x00\x03\x00\x01other";
        try testing.expectEqual(.no_binding, (try only(&(try b.ask(q)).?)).status);
        q = good;
        q.ias = &.{.{ .items = &.{item(a("2001:db8:1::77"))} }};
        _ = (try b.ask(q)).?;
        q = good;
        q.src = a("fe80::bad");
        _ = (try b.ask(q)).?;
        try testing.expectEqual(.leased, state(&b, got.address));
        const m = (try b.ask(good)).?;
        try testing.expect(try m.options.get(code.status) != null and try m.options.status() == .success);
        try b.restart();
        try testing.expectEqual(@as(dhcp.table.State, if (t == .release) .unused else .declined), state(&b, got.address));
        // A declined address is not given out for an hour.
        const next = try b.get("\x00\x03\x00\x01client");
        try testing.expectEqual(t == .release, next.address.eql(got.address));
    }
}

test "v6: declines cannot use a pool up" {
    var b: Bench = .{};
    var sub = world.base;
    sub.ranges = &.{.{ .first = a("2001:db8:1::10"), .last = a("2001:db8:1::1f") }};
    try b.init(&.{sub});
    defer b.deinit();
    for (0..100) |_| {
        const got = try b.get("\x00\x03\x00\x01client");
        _ = try b.ask(.{ .type = .decline, .server = mine, .ias = &.{.{ .items = &.{item(got.address)} }} });
    }
    try testing.expect(b.server.table.pools[0].declined <= 4);
}

test "v6: a full pool: told so; offers make room, leases do not" {
    var b: Bench = .{};
    var sub = world.base;
    sub.ranges = &.{.{ .first = a("2001:db8:1::10"), .last = a("2001:db8:1::15") }};
    sub.lease = 7200;
    try b.init(&.{sub});
    defer b.deinit();
    for ([_][]const u8{ "\x00\x03A", "\x00\x03B", "\x00\x03C", "\x00\x03G", "\x00\x03H" }) |c| _ = try b.get(c);
    _ = (try b.ask(.{ .type = .solicit, .client = "\x00\x03D" })).?;
    // The offer is fresh.
    const no = try only(&(try b.ask(.{ .type = .request, .server = mine, .client = "\x00\x03E" })).?);
    try testing.expectEqual(.no_addresses, no.status);
    b.now += 3;
    // The last ones get a short lease.
    try testing.expectEqual(600, (try b.get("\x00\x03E")).valid);
    b.now += 100;
    const full = try only(&(try b.ask(.{ .type = .request, .server = mine, .client = "\x00\x03F" })).?);
    try testing.expectEqual(.no_addresses, full.status);
    // Expired ones are used again.
    b.now += 8000;
    _ = try b.get("\x00\x03F");
}

test "v6: a client gets a few leases per message, and the message always has an end" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    var ias: [40]Ia = undefined;
    for (&ias, 0..) |*x, i| x.* = .{ .id = @intCast(i / 2), .kind = if (i % 4 < 2) .address else .prefix };
    const m = (try b.ask(.{ .type = .request, .server = mine, .ias = &ias, .extra = &.{asked} })).?;
    try testing.expect(try nth(&m, 7) != null and try nth(&m, 8) == null);
    try testing.expectEqual(8, b.server.table.len);
    try testing.expect(try m.options.get(code.dns) != null);
}

test "v6: reservations: for their client, over a restart, and for nobody else" {
    const host: v6.server.Host = .{ .duid = "\x00\x03\x00\x01client", .address = a("2001:db8:1::10"), .prefix = p("2001:db8:8000:4200::/56") };
    var sub = world.base;
    sub.ranges = &.{.{ .first = a("2001:db8:1::10"), .last = a("2001:db8:1::11") }};
    sub.delegations = &.{.{ .from = p("2001:db8:8000:4200::/55"), .len = 56 }};
    sub.hosts = &.{host};
    var b: Bench = .{};
    try b.init(&.{sub});
    defer b.deinit();
    const both: []const Ia = &.{ .{}, .{ .kind = .prefix } };
    const other = (try b.ask(.{ .type = .request, .server = mine, .client = "\x00\x03\x00\x01other", .ias = both })).?;
    try testing.expect((try nth(&other, 0)).?.item.?.address.eql(a("2001:db8:1::11")));
    try testing.expect((try nth(&other, 1)).?.item.?.address.eql(a("2001:db8:8000:4300::")));
    const third = (try b.ask(.{ .type = .request, .server = mine, .client = "\x00\x03\x00\x01third", .ias = both })).?;
    try testing.expectEqual(.no_addresses, (try nth(&third, 0)).?.status);
    try testing.expectEqual(.no_prefixes, (try nth(&third, 1)).?.status);
    for (0..2) |_| {
        const m = (try b.ask(.{ .type = .request, .server = mine, .ias = both })).?;
        try testing.expect((try nth(&m, 0)).?.item.?.address.eql(host.address.?));
        try testing.expect((try nth(&m, 1)).?.item.?.address.eql(host.prefix.?.addr));
        try b.restart();
    }
    // Clients that are not in the list, when only those are served.
    sub.known_only = true;
    b.subnets = &.{sub};
    try b.restart();
    try b.silent(.unknown_client, .{ .type = .renew, .server = mine, .client = "\x00\x03\x00\x01other" });
    _ = (try b.ask(.{ .type = .renew, .server = mine })).?;
}

test "v6: settings are sent when asked for" {
    var sub = world.base;
    sub.extra = &.{.{ .code = 31, .data = "0123456789abcdef" }};
    sub.preference = 9;
    var b: Bench = .{};
    try b.init(&.{sub});
    defer b.deinit();
    const q: Ask = .{ .type = .information_request, .ias = &.{}, .client = null, .extra = &.{asked} };
    const m = (try b.ask(q)).?;
    try testing.expectEqual(32, (try m.options.get(code.dns)).?.len);
    try testing.expectEqualStrings("\x07example\x03net\x00\x07example\x03org\x00", (try m.options.get(code.search)).?);
    try testing.expectEqual(86400, (try m.options.int(u32, code.refresh_time)).?);
    try testing.expectEqual(null, try m.options.get(31));
    try testing.expectEqual(null, try m.options.get(code.client_id));
    var bare = q;
    bare.extra = &.{.{ .code = code.option_request, .data = &.{ 0, 31 } }};
    const n = (try b.ask(bare)).?;
    try testing.expect(try n.options.get(31) != null and try n.options.get(code.dns) == null);
    const s = (try b.ask(.{ .type = .solicit })).?;
    try testing.expectEqual(.advertise, s.type);
    try testing.expectEqual(9, (try s.options.int(u8, code.preference)).?);
}

// ---- relay agents ----

const far: Subnet = .{
    .net = p("2001:db8:5::/64"),
    .relays = &.{a("2001:db8::ffff")},
    .ranges = &.{.{ .first = a("2001:db8:5::1000"), .last = a("2001:db8:5::ffff") }},
};
const Hop = struct { link: ipv6.Address = .unspecified, peer: ipv6.Address = world.client_address, interface: ?[]const u8 = null };

/// `hops[0]` is the one nearest to the client.
fn relayed(buf: []u8, q: Ask, hops: []const Hop) ![]const u8 {
    var inner: [message.max_len]u8 = undefined;
    const m = try build(&inner, q);
    var w: message.Writer = .{ .buf = buf };
    var marks: [40]usize = undefined;
    for (0..hops.len) |i| {
        const h = hops[hops.len - 1 - i];
        try w.int(u8, @intFromEnum(message.Type.relay_forward));
        try w.int(u8, @intCast(hops.len - 1 - i));
        try w.bytes(&h.link.bytes);
        try w.bytes(&h.peer.bytes);
        if (h.interface) |x| try w.put(code.interface_id, x);
        marks[i] = try w.begin(code.relay_message);
    }
    try w.bytes(m);
    for (0..hops.len) |i| w.end(marks[hops.len - 1 - i]);
    return w.written();
}

test "v6: section 19: through relay agents, and back the same way" {
    var b: Bench = .{};
    try b.init(&.{ world.base, far });
    defer b.deinit();
    const relay = far.relays[0];
    var buf: [message.max_len]u8 = undefined;
    // The inner relay names the link, the outer one does not know it.
    const hops = [_]Hop{ .{ .link = a("2001:db8:5::1"), .interface = "eth7" }, .{ .peer = a("2001:db8:6::1") } };
    const q = try relayed(&buf, .{ .type = .request, .server = mine }, &hops);
    const r = b.server.receive(b.now, .{ .link = 0, .src = relay, .multicast = false, .payload = q }, &b.out).?;
    try testing.expectEqual(message.server_port, r.port);
    const outer = (try message.Relay.parse(r.payload)).?;
    try testing.expect(outer.type == .relay_reply and outer.hops == 1 and outer.peer.eql(hops[1].peer) and outer.interface_id == null);
    const inner = (try message.Relay.parse(outer.message)).?;
    try testing.expect(inner.hops == 0 and inner.link.eql(hops[0].link) and inner.peer.eql(world.client_address));
    try testing.expectEqualStrings("eth7", inner.interface_id.?);
    const m = try message.Message.parse(inner.message);
    try testing.expect(far.net.contains((try only(&m)).item.?.address));

    // From someone else than the relay agent, on another link's behalf, or with no link at all.
    for ([_]struct { ipv6.Address, ipv6.Address }{
        .{ a("2001:db8::fffe"), hops[0].link },
        .{ relay, a("2001:db8:1::1") },
        .{ relay, a("2001:db8:7::1") },
        .{ relay, .unspecified },
    }) |t| {
        const x = try relayed(&buf, .{ .type = .solicit }, &.{.{ .link = t[1] }});
        try testing.expectEqual(null, b.server.receive(b.now, .{ .link = 0, .src = t[0], .multicast = false, .payload = x }, &b.out));
        try testing.expectEqual(.not_ours, b.server.note);
    }
}

test "v6: a relay chain has an end, and so has the answer" {
    var b: Bench = .{};
    try b.init(&.{ world.base, far });
    defer b.deinit();
    var buf: [message.max_len]u8 = undefined;
    const hop: Hop = .{ .link = a("2001:db8:5::1") };
    const many: [message.max_relays + 1]Hop = @splat(hop);
    for ([_]usize{ message.max_relays, message.max_relays + 1 }) |n| {
        const q = try relayed(&buf, .{ .type = .solicit }, many[0..n]);
        const r = b.server.receive(b.now, .{ .link = 0, .src = far.relays[0], .multicast = false, .payload = q }, &b.out);
        try testing.expectEqual(n == message.max_relays, r != null);
    }
    // The envelope leaves no room for the answer.
    const long = [_]Hop{.{ .link = hop.link, .interface = &@as([1130]u8, @splat('x')) }};
    const q = try relayed(&buf, .{ .type = .solicit }, &long);
    try testing.expectEqual(null, b.server.receive(b.now, .{ .link = 0, .src = far.relays[0], .multicast = false, .payload = q }, &b.out));
}

test "v6: configurations that are refused" {
    const T = struct { v6.server.ConfigError, Subnet };
    const t = struct {
        fn with(comptime field: []const u8, comptime v: @FieldType(Subnet, field)) Subnet {
            var s = world.base;
            @field(s, field) = v;
            return s;
        }
    }.with;
    const duid = "\x00\x03\x00\x01client";
    for ([_]T{
        .{ error.BadAddress, t("net", p("fe80::/64")) },
        .{ error.BadAddress, t("net", ipv6.Prefix{ .addr = a("2001:db8:1::1"), .len = 64 }) },
        .{ error.NoClients, t("link", null) },
        .{ error.BadAddress, t("relays", &.{a("ff02::1")}) },
        .{ error.BadRange, t("ranges", &.{.{ .first = a("2001:db8:1::9"), .last = a("2001:db8:1::8") }}) },
        .{ error.BadRange, t("ranges", &.{.{ .first = a("2001:db8:1::9"), .last = a("2001:db8:2::8") }}) },
        .{ error.RangesOverlap, t("ranges", &.{ .{ .first = a("2001:db8:1::1"), .last = a("2001:db8:1::8") }, .{ .first = a("2001:db8:1::8"), .last = a("2001:db8:1::9") } }) },
        .{ error.BadRange, t("delegations", &.{.{ .from = p("2001:db8:8000::/40"), .len = 39 }}) },
        .{ error.RangesOverlap, t("delegations", &.{.{ .from = p("2001:db8::/32"), .len = 56 }}) },
        .{ error.BadHost, t("hosts", &.{.{ .duid = "x" }}) },
        .{ error.BadHost, t("hosts", &.{.{ .duid = duid, .address = a("2001:db8:2::1") }}) },
        .{ error.BadHost, t("hosts", &.{ .{ .duid = duid }, .{ .duid = duid } }) },
        .{ error.BadHost, t("hosts", &.{ .{ .duid = duid, .address = a("2001:db8:1::9") }, .{ .duid = "\x00\x03other", .address = a("2001:db8:1::9") } }) },
        .{ error.BadLeaseTimes, t("lease", 60) },
        .{ error.BadLeaseTimes, t("preferred", 3601) },
        .{ error.BadAddress, t("dns", &.{a("::1")}) },
        .{ error.BadName, t("search", &.{"a b"}) },
        .{ error.BadOption, t("extra", &.{.{ .code = code.server_id, .data = "" }}) },
    }) |x| {
        var d: Disk = .{};
        defer d.deinit();
        try testing.expectError(x[0], world.startServer(&d, &.{x[1]}, 0));
    }
    var d: Disk = .{};
    defer d.deinit();
    try testing.expectError(error.SubnetsOverlap, world.startServer(&d, &.{ world.base, world.base }, 0));
}

test "v6: leases of a changed configuration are dropped" {
    var b: Bench = .{};
    try b.init(&.{world.base});
    defer b.deinit();
    _ = (try b.ask(.{ .type = .request, .server = mine, .ias = &.{ .{}, .{ .kind = .prefix } } })).?;
    try b.restart();
    try testing.expectEqual(2, b.server.table.len);
    var other = world.base;
    other.ranges = &.{.{ .first = a("2001:db8:1::10"), .last = a("2001:db8:1::1f") }};
    other.delegations = &.{.{ .from = p("2001:db8:8000::/40"), .len = 60 }};
    b.subnets = &.{other};
    try b.restart();
    try testing.expectEqual(0, b.server.table.len);
}

test "v6: renewing in another's name from elsewhere does not make the lease that place's" {
    for ([_]message.Type{ .release, .decline }) |t| {
        var b: Bench = .{};
        try b.init(&.{world.base});
        defer b.deinit();
        const got = try b.get("\x00\x03\x00\x01client");
        const ias: []const Ia = &.{.{ .items = &.{item(got.address)} }};
        const w = b.disk.writes;
        _ = (try b.ask(.{ .type = .renew, .server = mine, .src = a("fe80::bad"), .ias = ias })).?;
        try testing.expectEqual(w, b.disk.writes);
        b.now += 3600;
        _ = (try b.ask(.{ .type = .renew, .server = mine, .src = a("fe80::bad"), .ias = ias })).?;
        _ = (try b.ask(.{ .type = t, .server = mine, .src = a("fe80::bad"), .ias = ias })).?;
        const e = b.server.table.byAddress(got.address.bytes).?;
        try testing.expectEqual(.leased, e.state);
        _ = (try b.ask(.{ .type = t, .server = mine, .ias = ias })).?;
        try testing.expect(e.state != .leased);
    }
}
