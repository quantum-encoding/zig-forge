//! DHCPv6 under invented messages, and its journal through power cuts.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const ipv6 = @import("zig_ipv6");
const world = @import("v6_world.zig");
const Disk = @import("world.zig").Disk;
const Edge = @import("fuzz_test.zig").Edge;
const options = @import("options");
const v6 = dhcp.v6;
const message = v6.message;
const code = message.code;
const a = world.a;
const testing = std.testing;

const small: v6.server.Subnet = blk: {
    var s = world.base;
    s.ranges = &.{.{ .first = a("2001:db8:1::10"), .last = a("2001:db8:1::17") }};
    s.delegations = &.{.{ .from = world.p("2001:db8:8000::/53"), .len = 56 }};
    s.rapid_commit = true;
    s.hosts = &.{.{ .duid = &.{ 0, 3, 5 }, .address = a("2001:db8:1::12"), .prefix = world.p("2001:db8:8000:200::/56") }};
    break :blk s;
};
const far: v6.server.Subnet = .{
    .net = world.p("2001:db8:5::/64"),
    .relays = &.{a("2001:db8::9")},
    .ranges = &.{.{ .first = a("2001:db8:5::10"), .last = a("2001:db8:5::13") }},
};

const codes = [_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 13, 14, 18, 23, 24, 25, 26, 32, 82, 83 };

/// Options, some with options inside; mostly of the right sizes.
fn invent(r: std.Random, w: *message.Writer, depth: usize) message.WriteError!void {
    for (0..r.uintLessThan(usize, 7)) |_| {
        const c = codes[r.uintLessThan(usize, codes.len)];
        const mark = try w.begin(c);
        const fixed: usize = switch (c) {
            1, 2 => 3,
            3, 25 => 12,
            4, 32, 82, 83 => 4,
            5 => 24,
            26 => 25,
            6, 8, 13 => 2,
            7 => 1,
            23 => 16,
            else => r.uintLessThan(usize, 40),
        };
        var b: [64]u8 = undefined;
        r.bytes(&b);
        switch (r.uintLessThan(u8, 4)) {
            0 => {},
            1 => @memset(&b, 0),
            // Identifiers, addresses and lifetimes that mean something.
            else => switch (c) {
                1 => b[0..3].* = .{ 0, 3, r.uintLessThan(u8, 12) },
                2 => b[0..3].* = .{ 0, 3, 200 },
                3, 25 => b[0..12].* = .{ 0, 0, 0, r.uintLessThan(u8, 3), 0, 0, 0, 0, 0, 0, 0, 0 },
                5, 23 => {
                    b[0..16].* = a("2001:db8:1::").bytes;
                    b[15] = 0x10 + r.uintLessThan(u8, 9);
                    b[16..24].* = .{ 0, 0, 1, 0, 0, 0, 2, r.int(u8) };
                },
                26 => {
                    b[0..9].* = .{ 0, 0, 1, 0, 0, 0, 2, 0, 56 };
                    b[9..25].* = a("2001:db8:8000::").bytes;
                    b[15] = r.uintLessThan(u8, 8);
                },
                6 => b[0..2].* = .{ 0, 23 },
                13 => b[0..2].* = .{ 0, r.uintLessThan(u8, 7) },
                else => {},
            },
        }
        try w.bytes(b[0..if (r.uintLessThan(u8, 12) == 0) r.uintAtMost(usize, fixed) else fixed]);
        if (depth < 3 and (c == 3 or c == 5 or c == 25 or c == 26)) try invent(r, w, depth + 1);
        w.end(mark);
    }
}

/// A message, in relay agents' envelopes sometimes, damaged sometimes.
fn make(r: std.Random, buf: *[message.max_len]u8, kind: ?u8, xid: u24, front: []const message.Option) []u8 {
    var w: message.Writer = .{ .buf = buf };
    const relays = if (kind == null and r.uintLessThan(u8, 4) == 0) r.uintLessThan(usize, 11) else 0;
    var marks: [11]usize = undefined;
    fill: {
        for (0..relays) |i| {
            w.bytes(&.{ 12, 0 }) catch break :fill;
            w.bytes(&a("2001:db8:5::1").bytes) catch break :fill;
            w.bytes(&world.client_address.bytes) catch break :fill;
            marks[i] = w.begin(code.relay_message) catch break :fill;
        }
        w.bytes(&.{kind orelse r.intRangeAtMost(u8, 1, 13)}) catch break :fill;
        w.int(u24, xid) catch break :fill;
        for (front) |o| w.put(o.code, o.data) catch break :fill;
        invent(r, &w, 0) catch break :fill;
        for (0..relays) |i| w.end(marks[relays - 1 - i]);
    }
    const n = w.at;
    if (r.uintLessThan(u8, 5) == 0) for (0..r.uintLessThan(usize, 4)) |_| {
        buf[r.uintLessThan(usize, n)] = r.int(u8);
    };
    return buf[0..if (r.uintLessThan(u8, 10) == 0) r.uintAtMost(usize, n) else n];
}

test "v6 fuzz: a server under invented messages keeps its table and its promises" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 10);
    const r = prng.random();
    const edge: Edge = try .init();
    defer edge.deinit();
    var disk: Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{ small, far }, 0);
    defer s.deinit(testing.allocator);
    var now: u64 = 0;
    var answers: usize = 0;
    var given: usize = 0;
    for (0..60_000 * options.fuzz) |_| {
        now += r.uintLessThan(u64, 60);
        var buf: [message.max_len]u8 = undefined;
        const server_first = r.boolean();
        const id: message.Option = .{ .code = code.client_id, .data = &.{ 0, 3, r.uintLessThan(u8, 12) } };
        const in = edge.place(make(r, &buf, null, 5, if (server_first) &.{ id, .{ .code = code.server_id, .data = &world.server_duid } } else &.{id}));
        const relayed = in.len != 0 and in[0] == 12;
        var out: [message.max_len]u8 = undefined;
        const reply = s.receive(now, .{ .link = 0, .src = if (relayed) far.relays[0] else world.client_address, .multicast = r.uintLessThan(u8, 8) != 0, .payload = in }, &out) orelse continue;
        answers += 1;
        try testing.expectEqual(@as(u16, if (relayed) message.server_port else message.client_port), reply.port);
        var inner = reply.payload;
        while (try message.Relay.parse(inner)) |x| inner = x.message;
        const m = try message.Message.parse(inner);
        try testing.expect(m.type == .advertise or m.type == .reply);
        var it = m.options.iterator();
        while (it.next()) |x| if (try message.Association.parse(x)) |ia| {
            var items = ia.items();
            while (try items.next()) |i| if (i.valid != 0) {
                given += 1;
                try testing.expect(i.preferred <= i.valid and ia.t1 <= ia.t2 and ia.t2 <= i.valid);
                const sub = if (relayed) far else small;
                if (ia.kind == .address) try testing.expect(sub.net.contains(i.address)) else try testing.expect(i.len == 56 and small.delegations[0].from.contains(i.address));
                if (m.type == .reply) try testing.expectEqual(.leased, s.table.byAddress(i.address.bytes).?.state);
            };
        };
    }
    try testing.expect(answers > 1000 and given > 1000);
    var taken: [4]u32 = @splat(0);
    for (s.table.used(), 0..) |*e, i| {
        if (e.state == .leased or e.state == .declined) taken[e.pool] += 1;
        for (s.table.used()[0..i]) |*o| {
            try testing.expect(!std.mem.eql(u8, &e.address, &o.address));
            if (!e.owned(dhcp.table.no_key)) try testing.expect(!e.owned(o.key));
        }
    }
    for (taken, s.table.pools) |t, p| try testing.expectEqual(t, p.taken);
}

/// One address, for the client of the test below.
const association = [_]u8{ 0, 0, 0, 1 } ++ [_]u8{ 0, 0, 0, 90, 0, 0, 0, 200, 0, 5, 0, 24 } ++ a("2001:db8:1::77").bytes ++ [_]u8{ 0, 0, 1, 0, 0, 0, 2, 0 };

test "v6 fuzz: a client under invented answers never takes what was not checked" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 11);
    const r = prng.random();
    const edge: Edge = try .init();
    defer edge.deinit();
    var csprng: std.Random.DefaultCsprng = .init(@splat(2));
    var bound: usize = 0;
    for (0..3000 * options.fuzz) |_| {
        var c: v6.Client = try .init(.{ .mac = .{ 0, 0, 0, 0, 0, 1 }, .duid = &.{ 0, 3, 1 }, .prefix = if (r.boolean()) 56 else null, .rapid_commit = r.boolean() }, csprng.random());
        var now: u64 = r.uintLessThan(u64, 1 << 40);
        if (r.uintLessThan(u8, 8) == 0) c.inform(now) else c.start(now);
        var out: [message.max_len]u8 = undefined;
        for (0..40) |_| {
            var polls: usize = 0;
            while (c.poll(now, &out)) |o| {
                polls += 1;
                try testing.expect(polls < 20);
                switch (o) {
                    .send => |m| _ = try message.Message.parse(m),
                    .event => |e| switch (e) {
                        .bound, .renewed => |l| {
                            bound += 1;
                            try testing.expect(l.items.len != 0 and l.renew_at <= l.rebind_at);
                            for (l.items.slice()) |i| {
                                try testing.expect(i.preferred_until <= i.valid_until and i.valid_until > now);
                                try testing.expect(!i.address.isMulticast() and !i.address.isLinkLocal() and !i.address.isUnspecified());
                                try testing.expect(if (i.kind == .address) i.len == 128 else i.len < 128 and i.address.masked(i.len).eql(i.address));
                            }
                            try settings(&l.settings);
                        },
                        .settings => |x| try settings(x),
                        .lost => {},
                    },
                }
            }
            // Never a deadline that has passed: the caller would spin.
            try testing.expect(c.nextDeadline() > now);
            switch (r.uintLessThan(u8, 8)) {
                0, 1 => {
                    now = @max(now, @min(c.nextDeadline(), now + 1 << 32));
                    continue;
                },
                2 => if (c.held) c.conflict(now, c.lease.items.slice()[0].address),
                else => {},
            }
            var buf: [message.max_len]u8 = undefined;
            const front = [_]message.Option{
                .{ .code = code.client_id, .data = &.{ 0, 3, 1 } },
                .{ .code = code.server_id, .data = &.{ 0, 3, 200 } },
                .{ .code = code.preference, .data = &.{255} },
                .{ .code = code.ia_na, .data = &association },
            };
            const n: usize = if (r.boolean()) 4 else 2;
            c.receive(now, edge.place(make(r, &buf, if (c.state == .soliciting and !c.options.rapid_commit) 2 else 7, c.xid, front[0..n])));
        }
    }
    try testing.expect(bound > 100);
}
fn settings(s: *const v6.client.Settings) !void {
    for (s.search.slice()) |*n| try testing.expect(dhcp.text.valid(n.slice()));
    for (s.dns.slice()) |x| try testing.expect(!x.isMulticast() and !x.isUnspecified() and !x.isLoopback());
    var text: [dhcp.resolv.max_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    try dhcp.resolv.write(s, "eth0", &w);
}

test "v6: resolv.conf: a link-local name server has its link beside it" {
    var s: v6.client.Settings = .{};
    s.dns.add(a("fe80::1"));
    s.dns.add(a("2001:db8::53"));
    var text: [dhcp.resolv.max_len]u8 = undefined;
    var w: std.Io.Writer = .fixed(&text);
    try dhcp.resolv.write(&s, "eth0", &w);
    try testing.expectEqualStrings("# From DHCP on eth0\nnameserver fe80::1%eth0\nnameserver 2001:db8::53\n", w.buffered());
}

test "v6 power: every lease a client was told of is there after a cut, at any write" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 12);
    const r = prng.random();
    const Held = struct { client: u8, item: message.Item, until: u64 };
    var sub = small;
    sub.hosts = &.{};
    for (0..100 * options.fuzz) |_| {
        var disk: Disk = .{};
        defer disk.deinit();
        var now: u64 = 1_000_000;
        var held: std.ArrayList(Held) = .empty;
        defer held.deinit(testing.allocator);
        var s = try world.startServer(&disk, &.{sub}, now);
        for (0..5) |_| {
            disk.budget = r.uintLessThan(usize, 40);
            for (0..30) |_| {
                now += r.uintLessThan(u64, 900);
                const client = r.uintLessThan(u8, 6);
                const release = r.uintLessThan(u8, 5) == 0;
                var buf: [message.max_len]u8 = undefined;
                var w: message.Writer = .{ .buf = &buf };
                try w.header(if (release) .release else .request, 1);
                try w.put(code.client_id, &.{ 0, 3, client });
                try w.put(code.server_id, &world.server_duid);
                for ([_]message.Kind{ .address, .prefix }) |k| {
                    const m = try w.beginAssociation(k, @splat(0));
                    for (held.items) |h| if (h.client == client and (h.item.len == 128) == (k == .address)) try w.putItem(k, h.item);
                    w.end(m);
                }
                // From here on nothing is promised to it but what the answer says.
                var i: usize = 0;
                while (i < held.items.len) if (held.items[i].client == client and (release or held.items[i].until <= now)) {
                    _ = held.swapRemove(i);
                } else {
                    i += 1;
                };
                var out: [message.max_len]u8 = undefined;
                const reply = s.receive(now, .{ .link = 0, .src = world.client_address, .multicast = true, .payload = w.written() }, &out) orelse continue;
                const m = try message.Message.parse(reply.payload);
                var it = m.options.iterator();
                while (it.next()) |x| if (try message.Association.parse(x)) |ia| {
                    var items = ia.items();
                    while (try items.next()) |got| {
                        for (held.items, 0..) |h, n| if (h.item.address.eql(got.address)) {
                            try testing.expect(h.client == client or h.until <= now);
                            _ = held.swapRemove(n);
                            break;
                        };
                        try held.append(testing.allocator, .{ .client = client, .item = got, .until = now + got.valid });
                    }
                };
            }
            s.deinit(testing.allocator);
            disk.budget = std.math.maxInt(usize);
            const clock = if (r.boolean()) now else r.uintLessThan(u64, now);
            s = try world.startServer(&disk, &.{sub}, clock);
            for (held.items) |h| if (h.until > now) {
                const e = s.table.byAddress(h.item.address.bytes) orelse return error.LeaseLost;
                try testing.expect(e.state == .leased and e.until >= h.until and e.len == h.item.len);
                try testing.expectEqualSlices(u8, &.{ 0, 3, h.client }, e.name());
            };
            s.ahead = 0;
        }
        s.deinit(testing.allocator);
    }
}
