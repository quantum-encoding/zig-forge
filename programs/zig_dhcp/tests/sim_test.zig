const std = @import("std");
const dhcp = @import("zig_dhcp");
const world = @import("world.zig");
const Address = dhcp.ip4.Address;
const testing = std.testing;
const minute = 60_000;

pub const subnet: dhcp.server.Subnet = .{
    .net = .of(.of(192, 0, 2, 0), 24),
    .server = .of(192, 0, 2, 1),
    .link = 0,
    .ranges = &.{.{ .first = .of(192, 0, 2, 100), .last = .of(192, 0, 2, 109) }},
    .routers = &.{.of(192, 0, 2, 1)},
    .dns = &.{ .of(192, 0, 2, 53), .of(198, 51, 100, 53) },
    .domain = "example.net",
    .search = &.{ "a.example.net", "example.org" },
    .mtu = 1400,
};

const Setup = struct {
    prng: std.Random.DefaultCsprng = .init(@splat(3)),
    disk: world.Disk = .{},
    server: dhcp.Server = undefined,
    wire: world.Wire = undefined,

    fn init(s: *Setup, options: dhcp.client.Options) !void {
        s.server = try world.startServer(&s.disk, &.{subnet}, 1000);
        s.wire = .{ .client = try .init(options, s.prng.random()), .server = &s.server };
    }
    fn deinit(s: *Setup) void {
        s.wire.deinit();
        s.server.deinit(world.gpa);
        s.disk.deinit();
    }
};
const mac: dhcp.ip4.Mac = .{ 2, 0, 0, 0, 0, 1 };

test "sim: discover, offer, request, ack, with every setting" {
    var s: Setup = .{};
    try s.init(.{ .mac = mac, .host_name = "box" });
    defer s.deinit();
    s.wire.client.start(s.wire.now, null);
    try s.wire.run(s.wire.now + 1000);
    const l = s.wire.bound.?;
    try testing.expect(l.address.eql(.of(192, 0, 2, 100)));
    try testing.expectEqual(24, l.len);
    try testing.expectEqual(3600, l.seconds);
    try testing.expectEqual(1_000_000 + 1800 * 1000, l.renew_at);
    try testing.expectEqual(1_000_000 + 3150 * 1000, l.rebind_at);
    try testing.expect(l.routers.slice()[0].eql(.of(192, 0, 2, 1)));
    try testing.expectEqual(2, l.dns.len);
    try testing.expectEqualStrings("example.net", l.domain.?.slice());
    try testing.expectEqualStrings("example.org", l.search.slice()[1].slice());
    try testing.expectEqual(1400, l.mtu.?);
    try testing.expectEqualStrings("box", s.server.table.byAddress(dhcp.server.mapped(l.address)).?.name());
    try testing.expectEqualSlices(dhcp.message.Type, &.{ .discover, .request }, s.wire.sent.items);
}

test "sim: renewed at T1, rebinds and expires without a server, comes back" {
    var s: Setup = .{};
    try s.init(.{ .mac = mac });
    defer s.deinit();
    const w = &s.wire;
    w.client.start(w.now, null);
    try w.run(w.now + 1801 * 1000);
    try testing.expectEqual(1, w.renewals);
    try testing.expectEqual(.bound, w.client.state);
    w.server = null;
    const l = w.bound.?;
    try w.run(l.rebind_at - 1);
    try testing.expectEqual(.renewing, w.client.state);
    try w.run(l.rebind_at);
    try testing.expectEqual(.rebinding, w.client.state);
    try w.run(l.expires_at - 1);
    try testing.expect(w.bound != null);
    try w.run(l.expires_at);
    try testing.expect(w.bound == null);
    try testing.expectEqual(.expired, w.lost.?);
    w.server = &s.server;
    try w.run(w.now + 2 * minute);
    try testing.expect(w.bound.?.address.eql(l.address));
}

test "sim: an address in use elsewhere is declined, and another one taken after ten seconds" {
    var s: Setup = .{};
    try s.init(.{ .mac = mac });
    defer s.deinit();
    const w = &s.wire;
    w.squatter = .of(192, 0, 2, 100);
    w.client.start(w.now, null);
    try w.run(w.now + 9000);
    try testing.expectEqual(1, w.conflicts);
    try testing.expect(w.bound == null);
    try w.run(w.now + 5000);
    try testing.expect(w.bound.?.address.eql(.of(192, 0, 2, 101)));
    try testing.expectEqual(.declined, s.server.table.byAddress(dhcp.server.mapped(.of(192, 0, 2, 100))).?.state);
}

test "sim: release, and init-reboot with a good and with a wrong address" {
    var s: Setup = .{};
    try s.init(.{ .mac = mac });
    defer s.deinit();
    const w = &s.wire;
    w.client.start(w.now, null);
    try w.run(w.now + 1000);
    w.client.start(w.now, w.bound.?.address);
    try w.run(w.now + 1000);
    try testing.expectEqualSlices(dhcp.message.Type, &.{ .discover, .request, .request }, w.sent.items);
    w.client.release();
    try w.drain();
    try testing.expectEqual(.released, w.lost.?);
    try testing.expectEqual(.unused, s.server.table.used()[0].state);
    try testing.expectEqual(std.math.maxInt(u64), w.client.nextDeadline());
    // From another network: refused, then a new address.
    w.client.start(w.now, .of(10, 1, 1, 1));
    try w.run(w.now + 5000);
    try testing.expect(w.bound.?.address.eql(.of(192, 0, 2, 100)));
}

test "sim: released while the address was still being checked" {
    var s: Setup = .{};
    try s.init(.{ .mac = mac });
    defer s.deinit();
    const w = &s.wire;
    w.client.start(w.now, null);
    try w.drain();
    try testing.expectEqual(.checking, w.client.state);
    try testing.expectEqual(.leased, s.server.table.used()[0].state);
    w.client.release();
    try w.drain();
    try testing.expect(w.bound == null and w.lost == null);
    try testing.expectEqual(.unused, s.server.table.used()[0].state);
}

test "sim: an anonymous client sends only what RFC 7844 lists" {
    var s: Setup = .{};
    try s.init(.{ .mac = mac, .anonymous = true, .host_name = "secret", .vendor_class = "secret", .identifier = .{ .bytes = "secret" } });
    defer s.deinit();
    var orders: std.AutoHashMap(u64, void) = .init(testing.allocator);
    defer orders.deinit();
    for (0..40) |_| {
        s.wire.client.start(s.wire.now, null);
        var buf: [dhcp.frame.max_frame]u8 = undefined;
        while (s.wire.client.poll(s.wire.now, &buf)) |o| if (o == .send) {
            const m = try dhcp.message.Message.parse(dhcp.frame.parse(o.send, .verify).?.udp.payload);
            var it = m.options.iterator();
            var order: u64 = 0;
            while (it.next()) |p| {
                order = order * 256 + p.code;
                switch (p.code) {
                    53, 55 => {},
                    // Hardware type and address, and nothing else.
                    61 => try testing.expectEqualSlices(u8, &(.{1} ++ mac), p.data),
                    else => return error.TellsTooMuch,
                }
                if (p.code == 55) {
                    // RFC 3442: classless routes are asked for before the router.
                    const at = std.mem.indexOfScalar(u8, p.data, 121).?;
                    try testing.expect(at < std.mem.indexOfScalar(u8, p.data, 3).?);
                }
            }
            try orders.put(order, {});
        };
    }
    try testing.expectEqual(6, orders.count());
}

test "sim: RFC 4361 identifier: 255, IAID, DUID" {
    var s: Setup = .{};
    const duid = [_]u8{ 0, 3, 0, 1, 2, 0, 0, 0, 0, 1 };
    try s.init(.{ .mac = mac, .identifier = .{ .duid = .{ .iaid = .{ 1, 2, 3, 4 }, .duid = &duid } } });
    defer s.deinit();
    var buf: [dhcp.client.max_identifier]u8 = undefined;
    try testing.expectEqualSlices(u8, &(.{ 255, 1, 2, 3, 4 } ++ duid), s.wire.client.identifier(&buf).?);
    s.wire.client.start(s.wire.now, null);
    try s.wire.run(s.wire.now + 1000);
    try testing.expect(s.wire.bound != null);
    const net = [_]u8{ 192, 0, 2, 0, 24 };
    try testing.expect(s.server.table.byKey(dhcp.table.keyOf(&.{ &net, "id", s.wire.client.identifier(&buf).? })) != null);
}
