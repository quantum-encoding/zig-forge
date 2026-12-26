const std = @import("std");
const dhcp = @import("zig_dhcp");
const world = @import("world.zig");
const message = dhcp.message;
const code = message.code;
const Address = dhcp.ip4.Address;
const Mac = dhcp.ip4.Mac;
const testing = std.testing;

const base = @import("sim_test.zig").subnet;

/// A server, and messages made by hand.
const Bench = struct {
    disk: world.Disk = .{},
    server: dhcp.Server = undefined,
    subnets: [1]dhcp.server.Subnet = undefined,
    now: u64 = 5000,
    out: [message.max_len]u8 = undefined,
    in: [message.max_len]u8 = undefined,

    fn init(b: *Bench, subnet: dhcp.server.Subnet) !void {
        b.subnets = .{subnet};
        b.server = try world.startServer(&b.disk, &b.subnets, b.now);
    }
    fn deinit(b: *Bench) void {
        b.server.deinit(testing.allocator);
        b.disk.deinit();
    }
    fn restart(b: *Bench) !void {
        b.server.deinit(testing.allocator);
        b.server = try world.startServer(&b.disk, &b.subnets, b.now);
    }

    const Ask = struct {
        type: message.Type,
        mac: Mac = .{ 2, 0, 0, 0, 0, 1 },
        from: ?Mac = null,
        ciaddr: Address = .zero,
        giaddr: Address = .zero,
        src: Address = .zero,
        broadcast: bool = false,
        requested: ?Address = null,
        server: ?Address = null,
        options: []const dhcp.server.Extra = &.{},
    };
    const Answer = struct { m: message.Message, to: dhcp.server.Reply.To, len: usize };

    fn ask(b: *Bench, q: Ask) !?Answer {
        var chaddr: [16]u8 = @splat(0);
        chaddr[0..6].* = q.mac;
        var w: message.Writer = .init(&b.in, .{ .op = 1, .xid = 7, .ciaddr = q.ciaddr, .giaddr = q.giaddr, .chaddr = chaddr, .broadcast = q.broadcast });
        try w.put(code.message_type, &.{@intFromEnum(q.type)});
        if (q.requested) |a| try w.put(code.requested_ip, &a.bytes);
        if (q.server) |a| try w.put(code.server_id, &a.bytes);
        for (q.options) |o| try w.put(o.code, o.data);
        const r = b.server.receive(b.now, .{ .link = 0, .mac = q.from orelse q.mac, .src = q.src, .payload = w.finish() }, &b.out) orelse return null;
        return .{ .m = try .parse(r.payload), .to = r.to, .len = r.payload.len };
    }
    /// The whole exchange; the address.
    fn get(b: *Bench, mac: Mac) !?Address {
        const o = try b.ask(.{ .type = .discover, .mac = mac }) orelse return null;
        const a = try b.ask(.{ .type = .request, .mac = mac, .requested = o.m.header.yiaddr, .server = base.server }) orelse return null;
        if (a.m.type != .ack) return null;
        return a.m.header.yiaddr;
    }
};
fn macOf(i: u32) Mac {
    var m: Mac = .{ 2, 1, 0, 0, 0, 0 };
    std.mem.writeInt(u32, m[2..6], i, .big);
    return m;
}

test "RFC 2131 table 3: the fields of an offer and of an ack" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const o = (try b.ask(.{ .type = .discover, .options = &.{.{ .code = code.client_id, .data = "\x00abc" }} })).?;
    try testing.expectEqual(.offer, o.m.type);
    try testing.expectEqual(2, o.m.header.op);
    try testing.expectEqual(7, o.m.header.xid);
    try testing.expect(o.m.header.ciaddr.isZero());
    try testing.expect((try o.m.options.address(code.server_id)).?.eql(base.server));
    try testing.expectEqual(3600, (try o.m.options.int32(code.lease_time)).?);
    try testing.expect(!o.m.options.has(code.requested_ip) and !o.m.options.has(code.parameters) and !o.m.options.has(code.max_size));
    // RFC 6842
    var v: [16]u8 = undefined;
    try testing.expectEqualStrings("\x00abc", (try o.m.options.get(code.client_id, &v)).?);
    // To the client's own MAC and new address; broadcast only when it says so.
    try testing.expect(o.to.direct.address.eql(o.m.header.yiaddr));
    try testing.expectEqual(.broadcast, std.meta.activeTag((try b.ask(.{ .type = .discover, .broadcast = true })).?.to));
    try testing.expect(o.len >= 300);
    try testing.expectEqual(0, b.disk.writes);
}

test "options: those asked for, once, in that order; what does not fit is left out" {
    var b: Bench = .{};
    var s = base;
    s.extra = comptime &.{ .{ .code = 200, .data = &@as([260]u8, @splat('x')) }, .{ .code = 201, .data = "yes" } };
    try b.init(s);
    defer b.deinit();
    const o = (try b.ask(.{ .type = .discover, .options = &.{.{ .code = code.parameters, .data = &.{ 15, 200, 201, 15, 3 } }} })).?;
    var it = o.m.options.iterator();
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(testing.allocator);
    while (it.next()) |p| try got.append(testing.allocator, p.code);
    // 200 is too long for the 548 octets that a client must take, unless it says it takes more.
    try testing.expectEqualSlices(u8, &.{ 53, 54, 51, 58, 59, 1, 15, 201, 3 }, got.items);
    try testing.expect(o.len <= 548);
    const big = (try b.ask(.{ .type = .discover, .options = &.{ .{ .code = code.parameters, .data = &.{200} }, .{ .code = code.max_size, .data = &.{ 5, 220 } } } })).?;
    try testing.expect(big.m.options.has(200));
}

test "RFC 2131 section 4.3.2: requests in every state" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const a = (try b.get(macOf(1))).?;
    // INIT-REBOOT: right, wrong, wrong network, unknown client.
    try testing.expectEqual(.ack, (try b.ask(.{ .type = .request, .mac = macOf(1), .requested = a })).?.m.type);
    const wrong = (try b.ask(.{ .type = .request, .mac = macOf(1), .requested = .of(192, 0, 2, 105) })).?;
    try testing.expectEqual(.nak, wrong.m.type);
    try testing.expectEqual(.broadcast, std.meta.activeTag(wrong.to));
    try testing.expect(!wrong.m.options.has(code.lease_time) and !wrong.m.options.has(code.mask));
    try testing.expectEqual(.nak, (try b.ask(.{ .type = .request, .mac = macOf(1), .requested = .of(10, 0, 0, 1) })).?.m.type);
    try testing.expectEqual(null, try b.ask(.{ .type = .request, .mac = macOf(2), .requested = .of(192, 0, 2, 105) }));
    // RENEWING: to the address itself. Another client's address is refused.
    const r = (try b.ask(.{ .type = .request, .mac = macOf(1), .ciaddr = a, .src = a })).?;
    try testing.expect(r.m.type == .ack and r.to.client.eql(a) and r.m.header.ciaddr.eql(a));
    try testing.expectEqual(.nak, (try b.ask(.{ .type = .request, .mac = macOf(2), .ciaddr = a, .src = a })).?.m.type);
    // SELECTING another server: silence, and the offer is free again.
    const o = (try b.ask(.{ .type = .discover, .mac = macOf(3) })).?;
    try testing.expectEqual(null, try b.ask(.{ .type = .request, .mac = macOf(3), .requested = o.m.header.yiaddr, .server = .of(192, 0, 2, 2) }));
    try testing.expectEqual(.unused, b.server.table.byAddress(dhcp.server.mapped(o.m.header.yiaddr)).?.state);
    // Asking for what another client has.
    try testing.expectEqual(.nak, (try b.ask(.{ .type = .request, .mac = macOf(3), .requested = a, .server = base.server })).?.m.type);
    // Not authoritative: no word about what may be another server's.
    b.subnets[0].authoritative = false;
    try testing.expectEqual(null, try b.ask(.{ .type = .request, .mac = macOf(1), .requested = .of(10, 0, 0, 1) }));
}

test "no address is held by two clients, whatever they ask" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    var holder: [10]?Mac = @splat(null);
    for (0..10) |i| {
        const a = (try b.get(macOf(@intCast(i)))).?;
        const slot = a.bytes[3] - 100;
        try testing.expectEqual(null, holder[slot]);
        holder[slot] = macOf(@intCast(i));
    }
    // Full: silence for new clients, and those that have an address keep it.
    try testing.expectEqual(null, try b.get(macOf(50)));
    try testing.expectEqual(.pool_full, b.server.note);
    try testing.expectEqual(.nak, (try b.ask(.{ .type = .request, .mac = macOf(50), .requested = .of(192, 0, 2, 100), .server = base.server })).?.m.type);
    b.now += 1800;
    for (holder, 0..) |m, i| {
        const a: Address = .of(192, 0, 2, @intCast(100 + i));
        try testing.expectEqual(.ack, (try b.ask(.{ .type = .request, .mac = m.?, .ciaddr = a, .src = a })).?.m.type);
    }
    // All run out; the old client of an address gets it back even after others asked.
    b.now += 4000;
    try testing.expect((try b.get(holder[4].?)).?.eql(.of(192, 0, 2, 104)));
}

test "a lease ends when it was granted to, not a second before" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const a = (try b.get(macOf(1))).?;
    const e = b.server.table.byAddress(dhcp.server.mapped(a)).?;
    b.now += 3600;
    b.server.table.sweep(b.now);
    try testing.expectEqual(.leased, e.state);
    b.now += 1;
    b.server.table.sweep(b.now);
    try testing.expectEqual(.unused, e.state);
}

test "offers: free again after half a minute, reused after two seconds when all are out" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    for (0..10) |i| _ = (try b.ask(.{ .type = .discover, .mac = macOf(@intCast(i)) })).?;
    b.now += 1;
    try testing.expectEqual(null, try b.ask(.{ .type = .discover, .mac = macOf(20) }));
    b.now += 1;
    const o = (try b.ask(.{ .type = .discover, .mac = macOf(20) })).?;
    try testing.expect(o.m.header.yiaddr.eql(.of(192, 0, 2, 100)));
    try testing.expectEqual(0, b.disk.writes);
}

test "leases of new clients are short when the pool is nearly full" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    for (0..9) |i| _ = (try b.get(macOf(@intCast(i)))).?;
    const o = (try b.ask(.{ .type = .discover, .mac = macOf(9) })).?;
    try testing.expectEqual(600, (try o.m.options.int32(code.lease_time)).?);
}

test "lease times: what the client asks for, within bounds" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    for ([_][2]u32{ .{ 1, 120 }, .{ 7200, 7200 }, .{ 0xffffffff, 86400 } }) |c| {
        var v: [4]u8 = undefined;
        std.mem.writeInt(u32, &v, c[0], .big);
        const o = (try b.ask(.{ .type = .discover, .options = &.{.{ .code = code.lease_time, .data = &v }} })).?;
        try testing.expectEqual(c[1], (try o.m.options.int32(code.lease_time)).?);
    }
}

test "decline and release: only by the holder, to this server; a quarter of the pool at most" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const a = (try b.get(macOf(1))).?;
    const e = b.server.table.byAddress(dhcp.server.mapped(a)).?;
    _ = try b.ask(.{ .type = .decline, .mac = macOf(2), .requested = a, .server = base.server });
    _ = try b.ask(.{ .type = .release, .mac = macOf(2), .ciaddr = a, .server = base.server });
    _ = try b.ask(.{ .type = .release, .mac = macOf(1), .ciaddr = a, .server = .of(192, 0, 2, 9) });
    _ = try b.ask(.{ .type = .release, .mac = macOf(1), .ciaddr = .of(192, 0, 2, 101), .server = base.server });
    try testing.expectEqual(.leased, e.state);
    _ = try b.ask(.{ .type = .release, .mac = macOf(1), .ciaddr = a, .server = base.server });
    try testing.expectEqual(.unused, e.state);
    // The same address again, then it is found taken.
    try testing.expect((try b.get(macOf(1))).?.eql(a));
    _ = try b.ask(.{ .type = .decline, .mac = macOf(1), .requested = a, .server = base.server });
    try testing.expectEqual(.declined, e.state);
    try testing.expect(!(try b.get(macOf(1))).?.eql(a));
    for (10..40) |i| {
        const x = try b.get(macOf(@intCast(i))) orelse continue;
        _ = try b.ask(.{ .type = .decline, .mac = macOf(@intCast(i)), .requested = x, .server = base.server });
    }
    try testing.expectEqual(2, b.server.table.pools[0].declined);
    try testing.expect(try b.get(macOf(99)) != null);
}

test "inform: settings without a lease, to the address that asked" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const me: Address = .of(192, 0, 2, 7);
    const r = (try b.ask(.{ .type = .inform, .ciaddr = me, .src = me })).?;
    try testing.expect(r.m.type == .ack and r.to.client.eql(me) and r.m.header.yiaddr.isZero());
    try testing.expect(!r.m.options.has(code.lease_time) and r.m.options.has(code.dns));
    // Answers are not sent to where somebody else says.
    try testing.expectEqual(null, try b.ask(.{ .type = .inform, .ciaddr = me, .src = .of(192, 0, 2, 8) }));
    try testing.expectEqual(null, try b.ask(.{ .type = .inform, .ciaddr = .of(198, 51, 100, 7), .src = .of(198, 51, 100, 7) }));
    try testing.expectEqual(null, try b.ask(.{ .type = .inform }));
}

test "relays: only those configured; option 82 comes back last; a nak is broadcast" {
    var b: Bench = .{};
    var s = base;
    s.link = null;
    s.server = .of(198, 51, 100, 1);
    s.relays = comptime &.{.of(192, 0, 2, 1)};
    try b.init(s);
    defer b.deinit();
    const info: dhcp.server.Extra = .{ .code = code.relay_info, .data = "\x01\x03abc" };
    const o = (try b.ask(.{ .type = .discover, .from = @splat(4), .giaddr = .of(192, 0, 2, 1), .options = &.{info} })).?;
    try testing.expect(o.to.relay.eql(.of(192, 0, 2, 1)));
    var it = o.m.options.iterator();
    var last: message.Options.Piece = undefined;
    while (it.next()) |p| last = p;
    try testing.expectEqual(code.relay_info, last.code);
    try testing.expectEqualStrings(info.data, last.data);
    try testing.expectEqual(null, try b.ask(.{ .type = .discover, .giaddr = .of(192, 0, 2, 2) }));
    try testing.expectEqual(null, try b.ask(.{ .type = .discover }));
    const n = (try b.ask(.{ .type = .request, .giaddr = .of(192, 0, 2, 1), .requested = .of(10, 0, 0, 1) })).?;
    try testing.expect(n.m.type == .nak and n.m.header.broadcast);
    // Renewing goes past the relay, through a router whose MAC the frame has.
    const a = o.m.header.yiaddr;
    try testing.expectEqual(.ack, (try b.ask(.{ .type = .request, .giaddr = .of(192, 0, 2, 1), .requested = a, .server = s.server })).?.m.type);
    const again = (try b.ask(.{ .type = .request, .from = @splat(4), .ciaddr = a, .src = a })).?;
    try testing.expect(again.m.type == .ack and again.to.client.eql(a));
    try testing.expectEqual(null, try b.ask(.{ .type = .request, .from = @splat(4), .ciaddr = a, .src = .of(192, 0, 2, 9) }));
}

test "a client is who sent the frame, and has one individual Ethernet address" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    try testing.expectEqual(null, try b.ask(.{ .type = .discover, .from = @splat(4) }));
    try testing.expectEqual(.wrong_mac, b.server.note);
    try testing.expectEqual(null, try b.ask(.{ .type = .discover, .mac = @splat(0xff) }));
    try testing.expectEqual(null, try b.ask(.{ .type = .offer }));
}

test "reservations: by MAC or identifier, and never given to others" {
    var b: Bench = .{};
    var s = base;
    s.hosts = comptime &.{ .{ .mac = macOf(1), .address = .of(192, 0, 2, 200), .name = "printer" }, .{ .identifier = "\x00me", .address = .of(192, 0, 2, 100) } };
    try b.init(s);
    defer b.deinit();
    try testing.expect((try b.get(macOf(1))).?.eql(.of(192, 0, 2, 200)));
    const id: dhcp.server.Extra = .{ .code = code.client_id, .data = "\x00me" };
    for (10..30) |i| if (try b.get(macOf(@intCast(i)))) |a| try testing.expect(!a.eql(.of(192, 0, 2, 100)));
    try testing.expectEqual(.nak, (try b.ask(.{ .type = .request, .mac = macOf(40), .requested = .of(192, 0, 2, 100), .server = s.server })).?.m.type);
    try testing.expect((try b.ask(.{ .type = .discover, .mac = macOf(41), .options = &.{id} })).?.m.header.yiaddr.eql(.of(192, 0, 2, 100)));
    var v: [16]u8 = undefined;
    const o = (try b.ask(.{ .type = .discover, .mac = macOf(1) })).?;
    try testing.expectEqualStrings("printer", (try o.m.options.get(code.host_name, &v)).?);
    b.subnets[0].known_only = true;
    try testing.expectEqual(null, try b.ask(.{ .type = .discover, .mac = macOf(77) }));
    // Nor one that had an address before.
    try testing.expectEqual(null, try b.ask(.{ .type = .discover, .mac = macOf(10) }));
}

test "renewing again and again writes nothing; a real renewal does" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const a = (try b.get(macOf(1))).?;
    const w = b.disk.writes;
    for (0..100) |_| {
        b.now += 1;
        const r = (try b.ask(.{ .type = .request, .mac = macOf(1), .ciaddr = a, .src = a })).?;
        try testing.expect((try r.m.options.int32(code.lease_time)).? <= 3600 - 1);
    }
    try testing.expectEqual(w, b.disk.writes);
    b.now += 1700;
    const r = (try b.ask(.{ .type = .request, .mac = macOf(1), .ciaddr = a, .src = a })).?;
    try testing.expectEqual(3600, (try r.m.options.int32(code.lease_time)).?);
    try testing.expectEqual(w + 1, b.disk.writes);
}

test "configurations that are refused" {
    const T = struct { e: anyerror, f: *const fn (*dhcp.server.Subnet) void };
    const cases = [_]T{
        .{ .e = error.BadServerAddress, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.server = .of(10, 0, 0, 1);
            }
        }.f },
        .{ .e = error.BadRange, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.ranges = comptime &.{.{ .first = .of(192, 0, 2, 1), .last = .of(192, 0, 2, 9) }};
            }
        }.f },
        .{ .e = error.BadRange, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.ranges = comptime &.{.{ .first = .of(192, 0, 2, 9), .last = .of(192, 0, 2, 255) }};
            }
        }.f },
        .{ .e = error.RangesOverlap, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.ranges = comptime &.{ .{ .first = .of(192, 0, 2, 9), .last = .of(192, 0, 2, 20) }, .{ .first = .of(192, 0, 2, 20), .last = .of(192, 0, 2, 30) } };
            }
        }.f },
        .{ .e = error.BadName, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.domain = "a b";
            }
        }.f },
        .{ .e = error.BadLeaseTimes, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.min_lease = 0;
            }
        }.f },
        .{ .e = error.BadOption, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.extra = comptime &.{.{ .code = 54, .data = "abcd" }};
            }
        }.f },
        .{ .e = error.NoClients, .f = struct {
            fn f(s: *dhcp.server.Subnet) void {
                s.link = null;
            }
        }.f },
    };
    for (cases) |c| {
        var s = base;
        c.f(&s);
        var d: world.Disk = .{};
        defer d.deinit();
        try testing.expectError(c.e, world.startServer(&d, &.{s}, 0));
    }
    var d: world.Disk = .{};
    defer d.deinit();
    try testing.expectError(error.SubnetsOverlap, world.startServer(&d, &.{ base, base }, 0));
}

test "a lease that could not be stored is as it was before" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const a = (try b.get(macOf(1))).?;
    const e = b.server.table.byAddress(dhcp.server.mapped(a)).?;
    const until = e.until;
    b.now += 1800;
    b.disk.budget = 0;
    const q: Bench.Ask = .{ .type = .request, .mac = macOf(1), .ciaddr = a, .src = a, .options = &.{.{ .code = code.host_name, .data = "new" }} };
    try testing.expectEqual(null, try b.ask(q));
    try testing.expectEqual(.storage_failed, b.server.note);
    try testing.expect(e.state == .leased and e.until == until and e.name().len == 0);
    b.disk.budget = 100;
    try testing.expectEqual(.ack, (try b.ask(q)).?.m.type);
    try testing.expectEqualStrings("new", e.name());
}

test "a client identifier sent by another host does not free or move the lease" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const id: []const dhcp.server.Extra = &.{.{ .code = code.client_id, .data = "\x00victim" }};
    const o = (try b.ask(.{ .type = .discover, .mac = macOf(1), .options = id })).?;
    const a = o.m.header.yiaddr;
    try testing.expectEqual(.ack, (try b.ask(.{ .type = .request, .mac = macOf(1), .requested = a, .server = base.server, .options = id })).?.m.type);
    const e = b.server.table.byAddress(dhcp.server.mapped(a)).?;
    // Renewing in its name does not make it the other's.
    _ = try b.ask(.{ .type = .request, .mac = macOf(2), .ciaddr = a, .src = a, .options = id });
    b.now += 1800;
    _ = try b.ask(.{ .type = .request, .mac = macOf(2), .ciaddr = a, .src = a, .options = id });
    _ = try b.ask(.{ .type = .release, .mac = macOf(2), .ciaddr = a, .server = base.server, .options = id });
    _ = try b.ask(.{ .type = .decline, .mac = macOf(2), .requested = a, .server = base.server, .options = id });
    try testing.expectEqual(.nak, (try b.ask(.{ .type = .request, .mac = macOf(2), .requested = .of(192, 0, 2, 105), .server = base.server, .options = id })).?.m.type);
    try testing.expectEqual(.leased, e.state);
    // The holder can do both.
    try testing.expectEqual(.ack, (try b.ask(.{ .type = .request, .mac = macOf(1), .requested = .of(192, 0, 2, 105), .server = base.server, .options = id })).?.m.type);
    try testing.expectEqual(.unused, e.state);
    const moved = b.server.table.byAddress(dhcp.server.mapped(.of(192, 0, 2, 105))).?;
    _ = try b.ask(.{ .type = .release, .mac = macOf(1), .ciaddr = .of(192, 0, 2, 105), .server = base.server, .options = id });
    try testing.expectEqual(.unused, moved.state);
}

test "no answer leaves for an address outside the subnet" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    for ([_]Address{ .of(198, 51, 100, 7), .broadcast, .of(192, 0, 2, 255), .of(192, 0, 2, 0) }) |x| {
        const o = (try b.ask(.{ .type = .discover, .ciaddr = x, .src = x })).?;
        try testing.expect(o.to.direct.address.eql(o.m.header.yiaddr));
        const k = (try b.ask(.{ .type = .request, .ciaddr = x, .src = x, .requested = o.m.header.yiaddr, .server = base.server })).?;
        try testing.expect(k.m.type == .ack and k.to.direct.address.eql(o.m.header.yiaddr));
    }
}

test "another name with every renewal costs no writes" {
    var b: Bench = .{};
    try b.init(base);
    defer b.deinit();
    const a = (try b.get(macOf(1))).?;
    const w = b.disk.writes;
    for ([_][]const u8{ "a", "b", "a", "b" }) |n|
        try testing.expectEqual(.ack, (try b.ask(.{ .type = .request, .mac = macOf(1), .ciaddr = a, .src = a, .options = &.{.{ .code = code.host_name, .data = n }} })).?.m.type);
    try testing.expectEqual(w, b.disk.writes);
}
