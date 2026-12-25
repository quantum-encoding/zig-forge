//! The client against answers made by hand.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const message = dhcp.message;
const frame = dhcp.frame;
const code = message.code;
const Address = dhcp.ip4.Address;
const Client = dhcp.Client;
const testing = std.testing;

const mac: dhcp.ip4.Mac = .{ 2, 0, 0, 0, 0, 1 };
const server: Address = .of(192, 0, 2, 1);
const other: Address = .of(192, 0, 2, 2);
const mine: Address = .of(192, 0, 2, 100);
var prng: std.Random.DefaultCsprng = .init(@splat(9));

const Option = struct { u8, []const u8 };
const Answer = struct {
    type: message.Type,
    server: Address = server,
    yiaddr: Address = mine,
    chaddr: dhcp.ip4.Mac = mac,
    xid: ?u32 = null,
    lease: u32 = 3600,
    mask: Address = .of(255, 255, 255, 0),
    options: []const Option = &.{},
};

fn give(c: *Client, now: u64, a: Answer) void {
    var buf: [frame.max_frame]u8 = undefined;
    var chaddr: [16]u8 = @splat(0);
    chaddr[0..6].* = a.chaddr;
    var w: message.Writer = .init(buf[frame.headers..], .{ .op = 2, .xid = a.xid orelse c.xid, .yiaddr = if (a.type == .nak) .zero else a.yiaddr, .chaddr = chaddr });
    w.put(code.message_type, &.{@intFromEnum(a.type)}) catch unreachable;
    w.put(code.server_id, &a.server.bytes) catch unreachable;
    if (a.type != .nak) {
        w.putInt(code.lease_time, u32, a.lease) catch unreachable;
        w.put(code.mask, &a.mask.bytes) catch unreachable;
    }
    for (a.options) |o| w.put(o[0], o[1]) catch unreachable;
    c.receive(now, frame.wrapUdp(&buf, .{ .src_mac = @splat(4), .dst_mac = mac, .src = a.server, .dst = .broadcast, .src_port = 67, .dst_port = 68, .payload = w.finish() }), .verify);
}

/// Take everything the client has to say now; how many messages it sent.
fn drain(c: *Client, now: u64) usize {
    var buf: [frame.max_frame]u8 = undefined;
    var sent: usize = 0;
    while (c.poll(now, &buf)) |o| if (o == .send and frame.parse(o.send, .verify).? == .udp) {
        sent += 1;
    };
    return sent;
}

fn fresh(o: dhcp.client.Options) Client {
    var c = Client.init(o, prng.random()) catch unreachable;
    c.start(0, null);
    _ = drain(&c, 0);
    return c;
}
/// With a lease from `server`, that began at 0.
fn bound(options: []const Option) Client {
    var c = fresh(.{ .mac = mac, .probes = 0 });
    give(&c, 0, .{ .type = .offer });
    _ = drain(&c, 0);
    give(&c, 0, .{ .type = .ack, .options = options });
    _ = drain(&c, 0);
    std.debug.assert(c.state == .bound);
    return c;
}

test "answers that are not for this exchange, this client or from a listed server" {
    var c = fresh(.{ .mac = mac, .probes = 0, .servers = &.{server} });
    give(&c, 1, .{ .type = .offer, .xid = c.xid +% 1 });
    give(&c, 1, .{ .type = .offer, .chaddr = .{ 2, 0, 0, 0, 0, 2 } });
    give(&c, 1, .{ .type = .offer, .server = other });
    give(&c, 1, .{ .type = .offer, .options = &.{.{ code.client_id, "\x01other" }} });
    give(&c, 1, .{ .type = .ack });
    try testing.expectEqual(.selecting, c.state);
    give(&c, 1, .{ .type = .offer, .options = &.{.{ code.client_id, &(.{1} ++ mac) }} });
    try testing.expectEqual(.requesting, c.state);
    // Only the chosen server decides now, and only about what it offered.
    c.options.servers = &.{};
    give(&c, 1, .{ .type = .ack, .server = other });
    give(&c, 1, .{ .type = .nak, .server = other });
    give(&c, 1, .{ .type = .ack, .yiaddr = .of(192, 0, 2, 101) });
    try testing.expectEqual(.requesting, c.state);
    give(&c, 1, .{ .type = .ack });
    try testing.expectEqual(.checking, c.state);
}

test "offers that no host could use" {
    const T = Answer;
    for ([_]T{
        .{ .type = .offer, .yiaddr = .zero },
        .{ .type = .offer, .yiaddr = .of(127, 0, 0, 5) },
        .{ .type = .offer, .yiaddr = .of(224, 0, 0, 5) },
        .{ .type = .offer, .yiaddr = .broadcast },
        .{ .type = .offer, .yiaddr = server },
        .{ .type = .offer, .yiaddr = .of(192, 0, 2, 0) },
        .{ .type = .offer, .yiaddr = .of(192, 0, 2, 255) },
        .{ .type = .offer, .mask = .of(255, 0, 255, 0) },
        .{ .type = .offer, .mask = .zero },
        .{ .type = .offer, .server = .of(127, 0, 0, 1) },
        .{ .type = .offer, .lease = 59 },
        .{ .type = .offer, .lease = 0 },
    }) |bad| {
        var c = fresh(.{ .mac = mac });
        give(&c, 1, bad);
        try testing.expectEqual(.selecting, c.state);
        // Google Cloud gives /32.
        give(&c, 1, .{ .type = .offer, .mask = .broadcast });
        try testing.expectEqual(.requesting, c.state);
    }
}

test "settings: what is unusable is left out, the rest stays" {
    const c = bound(&.{
        .{ code.dns, &(.{ 127, 0, 0, 1 } ++ .{ 224, 0, 0, 1 } ++ .{ 0, 0, 0, 0 } ++ .{ 192, 0, 2, 53 }) },
        .{ code.ntp, &.{ 192, 0, 2 } },
        .{ code.domain, "x\nnameserver 192.0.2.66" },
        .{ code.host_name, "$(reboot)" },
        .{ code.mtu, &.{ 0, 68 } },
        .{ code.routers, &.{ 192, 0, 2, 1 } },
        .{ code.classless_routes, &(.{ 0, 192, 0, 2, 1 } ++ .{ 1, 0, 192, 0, 2, 66 } ++ .{ 8, 127, 192, 0, 2, 66 } ++ .{ 24, 10, 1, 1, 0, 0, 0, 0 }) },
    });
    const l = &c.lease;
    try testing.expectEqual(1, l.dns.len);
    try testing.expect(l.dns.slice()[0].eql(.of(192, 0, 2, 53)));
    try testing.expect(l.ntp.len == 0 and l.domain == null and l.host_name == null and l.mtu == null);
    // Classless routes replace the router; 0/1 and loopback are out.
    try testing.expectEqual(0, l.routers.len);
    try testing.expectEqual(2, l.routes.len);
    try testing.expectFmt("0.0.0.0/0", "{f}", .{l.routes.slice()[0].to});
    try testing.expectFmt("10.1.1.0/24", "{f}", .{l.routes.slice()[1].to});
}

test "static_routes = false leaves only the default route" {
    var c = fresh(.{ .mac = mac, .static_routes = false });
    give(&c, 0, .{ .type = .offer, .options = &.{.{ code.classless_routes, &.{ 0, 192, 0, 2, 1, 8, 10, 192, 0, 2, 66 } }} });
    try testing.expectEqual(1, c.offer.?.routes.len);
    try testing.expectEqual(0, c.offer.?.routes.slice()[0].to.len);
}

test "T1 and T2: the server's when they make sense, else a half and seven eighths" {
    const s = struct {
        fn n(comptime v: u32) *const [4]u8 {
            return &comptime std.mem.toBytes(std.mem.nativeToBig(u32, v));
        }
    };
    for ([_]struct { *const [4]u8, *const [4]u8, u64, u64 }{
        .{ s.n(100), s.n(200), 100_000, 200_000 },
        .{ s.n(1), s.n(200), 1_800_000, 3_150_000 },
        .{ s.n(200), s.n(100), 1_800_000, 3_150_000 },
        .{ s.n(100), s.n(3600), 1_800_000, 3_150_000 },
        .{ s.n(100), s.n(0xffffffff), 1_800_000, 3_150_000 },
    }) |t| {
        const c = bound(&.{ .{ code.t1, t[0] }, .{ code.t2, t[1] } });
        try testing.expectEqual(t[2], c.lease.renew_at);
        try testing.expectEqual(t[3], c.lease.rebind_at);
    }
}

test "a lease counts from the request, and one without end needs no timers" {
    var c = fresh(.{ .mac = mac, .probes = 0 });
    give(&c, 1000, .{ .type = .offer });
    _ = drain(&c, 1000);
    give(&c, 3000, .{ .type = .ack });
    _ = drain(&c, 3000);
    try testing.expectEqual(1000 + 3600_000, c.lease.expires_at);
    c = fresh(.{ .mac = mac, .probes = 0 });
    give(&c, 0, .{ .type = .offer, .lease = 0xffffffff });
    _ = drain(&c, 0);
    give(&c, 0, .{ .type = .ack, .lease = 0xffffffff });
    _ = drain(&c, 0);
    _ = drain(&c, 2000);
    try testing.expectEqual(dhcp.client.never, c.nextDeadline());
}

test "RFC 2131 section 4.1: 4, 8, 16, 32, 64 seconds between tries, give or take one" {
    var c = fresh(.{ .mac = mac });
    var last: u64 = 0;
    for ([_]u64{ 4, 8, 16, 32, 64, 64, 64 }) |s| {
        const next = c.nextDeadline();
        try testing.expect(next - last >= (s - 1) * 1000 and next - last < (s + 1) * 1000);
        try testing.expectEqual(1, drain(&c, next));
        last = next;
    }
}

test "RFC 2131 section 4.4.5: renewing halves the time left, not under a minute" {
    var c = bound(&.{});
    var times: [16]u64 = undefined;
    var n: usize = 0;
    while (true) {
        const next = c.nextDeadline();
        if (next >= c.lease.expires_at) break;
        if (drain(&c, next) == 1) {
            times[n] = next / 1000;
            n += 1;
        }
    }
    try testing.expectEqualSlices(u64, &.{ 1800, 2475, 2812, 2981, 3065, 3125, 3150, 3375, 3487, 3547 }, times[0..n]);
}

test "while renewing, only the server that gave the lease can end it; while rebinding, any" {
    var c = bound(&.{});
    _ = drain(&c, c.lease.renew_at);
    give(&c, c.lease.renew_at, .{ .type = .nak, .server = other });
    give(&c, c.lease.renew_at, .{ .type = .ack, .server = other });
    try testing.expectEqual(.renewing, c.state);
    _ = drain(&c, c.lease.rebind_at);
    give(&c, c.lease.rebind_at, .{ .type = .nak, .server = other });
    try testing.expectEqual(.waiting, c.state);
    try testing.expect(!c.held);
}

test "refusals: each time it waits longer to start over" {
    var c = fresh(.{ .mac = mac });
    var now: u64 = 0;
    for ([_]u64{ 1, 2, 4, 8, 16, 32, 64, 64 }) |s| {
        give(&c, now, .{ .type = .offer });
        _ = drain(&c, now);
        give(&c, now, .{ .type = .nak });
        try testing.expectEqual(now + s * 1000, c.nextDeadline());
        now = c.nextDeadline();
        try testing.expectEqual(1, drain(&c, now));
    }
}

test "a running lease outlives an unanswered check after the link came back" {
    var c = bound(&.{});
    c.start(1000, mine);
    try testing.expectEqual(.rebooting, c.state);
    var now: u64 = 1000;
    while (c.state == .rebooting) {
        now = @max(now, c.nextDeadline());
        _ = drain(&c, now);
    }
    try testing.expect(c.state == .bound and c.held and now < 20_000);
    // Without a previous address the lease is given up.
    c.start(now, null);
    var buf: [frame.max_frame]u8 = undefined;
    try testing.expectEqual(.abandoned, c.poll(now, &buf).?.event.lost.why);
}

test "RFC 5227 section 2.1.1: what is a conflict, and what is not" {
    const probe: dhcp.ip4.Mac = .{ 2, 0, 0, 0, 0, 7 };
    const T = struct { frame.Arp, bool };
    for ([_]T{
        .{ .{ .op = .reply, .sender_mac = probe, .sender = mine, .target = .zero }, true },
        .{ .{ .op = .request, .sender_mac = probe, .sender = mine, .target = server }, true },
        .{ .{ .op = .request, .sender_mac = probe, .sender = .zero, .target = mine }, true },
        // Its own packets, coming back.
        .{ .{ .op = .request, .sender_mac = mac, .sender = .zero, .target = mine }, false },
        .{ .{ .op = .request, .sender_mac = mac, .sender = mine, .target = mine }, false },
        // Somebody only asks for it.
        .{ .{ .op = .request, .sender_mac = probe, .sender = server, .target = mine }, false },
    }) |t| {
        var c = fresh(.{ .mac = mac });
        give(&c, 0, .{ .type = .offer });
        _ = drain(&c, 0);
        give(&c, 0, .{ .type = .ack });
        _ = drain(&c, 0);
        var buf: [42]u8 = undefined;
        c.receive(1, frame.writeArp(&buf, t[0]), .verify);
        try testing.expectEqual(@as(dhcp.client.State, if (t[1]) .waiting else .checking), c.state);
    }
}

test "collecting offers: the preferred server's, whenever it comes" {
    var c = fresh(.{ .mac = mac, .collect_ms = 500, .preferred = other });
    give(&c, 10, .{ .type = .offer });
    give(&c, 200, .{ .type = .offer, .server = other, .yiaddr = .of(192, 0, 2, 150) });
    give(&c, 300, .{ .type = .offer });
    try testing.expectEqual(.selecting, c.state);
    try testing.expectEqual(510, c.nextDeadline());
    _ = drain(&c, 510);
    try testing.expectEqual(.requesting, c.state);
    try testing.expect(c.offer.?.server.eql(other));
}
