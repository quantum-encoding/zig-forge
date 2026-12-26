//! Honest clients beside hosts that say anything, in anybody's name, from their own place. What an
//! honest client was promised must hold whatever the others do.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const ipv6 = @import("zig_ipv6");
const world = @import("world.zig");
const world6 = @import("v6_world.zig");
const options = @import("options");
const testing = std.testing;
const gpa = testing.allocator;
const Address = dhcp.ip4.Address;
const Mac = dhcp.ip4.Mac;
const mapped = dhcp.server.mapped;

const honest = 6;
const hostile = 4;
const Promise = struct { address: [16]u8, len: u8 = 128, until: u64 };

test "attack: what other hosts send does not cost a client its lease" {
    const code = dhcp.message.code;
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 10);
    const r = prng.random();
    var subnet = @import("sim_test.zig").subnet;
    subnet.hosts = comptime &.{.{ .mac = .{ 2, 0, 0, 0, 0, 1 }, .address = .of(192, 0, 2, 103) }};
    const far: dhcp.server.Subnet = .{
        .net = .of(.of(10, 9, 0, 0), 24),
        .server = subnet.server,
        .relays = &.{.of(10, 9, 0, 1)},
        .ranges = &.{.{ .first = .of(10, 9, 0, 10), .last = .of(10, 9, 0, 12) }},
    };
    const subnets = [_]dhcp.server.Subnet{ subnet, far };
    var disk: world.Disk = .{};
    defer disk.deinit();
    var now: u64 = 1000;
    var s = try world.startServer(&disk, &subnets, now);
    defer s.deinit(gpa);
    var held: [honest]?Promise = @splat(null);
    var bound: usize = 0;
    for (0..60_000 * options.fuzz) |_| {
        now += if (r.uintLessThan(u8, 200) == 0) r.uintLessThan(u64, 5000) else r.uintLessThan(u64, 4);
        if (r.uintLessThan(u16, 2000) == 0) {
            s.deinit(gpa);
            s = try world.startServer(&disk, &subnets, now);
        }
        const attack = r.uintLessThan(u8, 4) != 0;
        const who = r.uintLessThan(u8, if (attack) hostile else honest);
        const mac: Mac = .{ if (attack) 6 else 2, 0, 0, 0, 0, who };
        const alias = r.uintLessThan(u8, honest);
        // For an honest client, the step that follows from what it has.
        const promise = if (attack) held[alias] else held[who];
        const running = promise != null and promise.?.until > now;
        // Whoever comes first with an identifier has it, so others learn it from its holder here.
        const id: ?u8 = if (attack) (if (running and r.boolean()) alias else null) else if (who % 2 == 0) who else null;
        const known: Address = if (running) .{ .bytes = promise.?.address[12..16].* } else .of(192, 0, 2, 98 + r.uintLessThan(u8, 14));
        var ciaddr: Address = .zero;
        var requested: ?Address = null;
        var server: ?Address = null;
        var giaddr: Address = .zero;
        var src: Address = .zero;
        const T = dhcp.message.Type;
        var kind: T = undefined;
        if (attack) {
            kind = @enumFromInt(r.intRangeAtMost(u8, 1, 8));
            if (r.boolean()) ciaddr = if (r.uintLessThan(u8, 4) == 0) .fromInt(r.int(u32)) else known;
            if (r.boolean()) requested = if (r.boolean()) known else .of(192, 0, 2, 98 + r.uintLessThan(u8, 14));
            if (r.uintLessThan(u8, 3) != 0) server = subnet.server;
            if (r.uintLessThan(u8, 8) == 0) giaddr = if (r.boolean()) .of(10, 9, 0, 1) else .fromInt(r.int(u32));
            src = if (r.boolean()) ciaddr else .fromInt(r.int(u32));
        } else if (running) {
            kind = .request;
            src = known;
            ciaddr = known;
            if (r.uintLessThan(u8, 20) == 0) {
                kind = .release;
                server = subnet.server;
                held[who] = null;
            }
        } else kind = .discover;

        var again = true;
        while (again) {
            again = false;
            var in: [dhcp.message.max_len]u8 = undefined;
            var out: [dhcp.message.max_len]u8 = undefined;
            var chaddr: [16]u8 = @splat(0);
            chaddr[0..6].* = mac;
            var w: dhcp.message.Writer = .init(&in, .{ .op = 1, .xid = r.int(u32), .ciaddr = ciaddr, .giaddr = giaddr, .chaddr = chaddr, .broadcast = r.boolean() });
            try w.put(code.message_type, &.{@intFromEnum(kind)});
            if (id) |i| try w.put(code.client_id, &.{ 0, i });
            if (requested) |a| try w.put(code.requested_ip, &a.bytes);
            if (server) |a| try w.put(code.server_id, &a.bytes);
            if (r.boolean()) try w.put(code.host_name, &.{'a' + r.uintLessThan(u8, 26)});
            const writes = disk.writes;
            const reply = s.receive(now, .{ .link = 0, .mac = mac, .src = src, .payload = w.finish() }, &out);
            try testing.expect(disk.writes - writes <= 2);
            if (reply) |a| {
                const m = try dhcp.message.Message.parse(a.payload);
                switch (a.to) {
                    .broadcast => {},
                    .direct => |d| try testing.expect(std.mem.eql(u8, &d.mac, &mac) and a.subnet.net.hasHost(d.address)),
                    .client => |x| try testing.expect(a.subnet.net.hasHost(x)),
                    .relay => |x| try testing.expect(x.eql(.of(10, 9, 0, 1))),
                }
                const given = m.header.yiaddr;
                if (m.type == .ack and !given.isZero()) for (held, 0..) |h, i| if (h) |p| {
                    // Only who names itself with the same identifier is told the same address.
                    const same = if (attack) id != null and id.? == i else i == who;
                    if (p.until > now and std.mem.eql(u8, &p.address, &mapped(given))) try testing.expect(same);
                };
                if (!attack) switch (m.type) {
                    .offer => {
                        kind = .request;
                        requested = given;
                        server = subnet.server;
                        again = true;
                    },
                    .ack => {
                        held[who] = .{ .address = mapped(given), .until = now + (try m.options.int32(code.lease_time)).? };
                        bound += 1;
                    },
                    // Nobody may lose a lease that runs.
                    else => try testing.expect(!running),
                };
            } else if (!attack and kind == .request) try testing.expect(false);
            for (held, 0..) |h, i| if (h) |p| if (p.until > now) {
                const e = s.table.byAddress(p.address).?;
                try testing.expect(e.state == .leased and e.until >= p.until and e.mac[0] == 2 and e.mac[5] == i);
            };
        }
    }
    try testing.expect(bound > 1000);
}

test "attack: v6: what other hosts send does not cost a client its lease" {
    const message = dhcp.v6.message;
    const code = message.code;
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 11);
    const r = prng.random();
    var subnet = world6.base;
    subnet.ranges = comptime &.{.{ .first = world6.a("2001:db8:1::10"), .last = world6.a("2001:db8:1::1f") }};
    subnet.delegations = comptime &.{.{ .from = world6.p("2001:db8:8000::/52"), .len = 56 }};
    const subnets = [_]dhcp.v6.server.Subnet{subnet};
    var disk: world.Disk = .{};
    defer disk.deinit();
    var now: u64 = 1000;
    var s = try world6.startServer(&disk, &subnets, now);
    defer s.deinit(gpa);
    var held: [honest]?Promise = @splat(null);
    var bound: usize = 0;
    for (0..60_000 * options.fuzz) |_| {
        now += if (r.uintLessThan(u8, 200) == 0) r.uintLessThan(u64, 5000) else r.uintLessThan(u64, 4);
        if (r.uintLessThan(u16, 2000) == 0) {
            s.deinit(gpa);
            s = try world6.startServer(&disk, &subnets, now);
        }
        const attack = r.uintLessThan(u8, 4) != 0;
        const who = r.uintLessThan(u8, if (attack) hostile else honest);
        const alias = r.uintLessThan(u8, honest + 2);
        // Whoever comes first with an identifier has it, so others learn it from its holder here.
        const name = if (!attack) who else if (alias < honest and (held[alias] == null or held[alias].?.until <= now)) honest else alias;
        const src: ipv6.Address = .fromGroups(.{ 0xfe80, 0, 0, 0, 0, 0, if (attack) 6 else 2, who });
        const kind_of: message.Kind = if (name % 2 == 0) .address else .prefix;
        const promise = if (name < honest) held[name] else null;
        const running = promise != null and promise.?.until > now;
        const kind: message.Type = if (attack) ([_]message.Type{ .solicit, .request, .confirm, .renew, .rebind, .release, .decline, .information_request })[r.uintLessThan(usize, 8)] else if (running) (if (r.uintLessThan(u8, 20) == 0) .release else .renew) else .request;
        if (!attack and kind == .release) held[who] = null;
        var in: [message.max_len]u8 = undefined;
        var out: [message.max_len]u8 = undefined;
        var w: message.Writer = .{ .buf = &in };
        try w.header(kind, r.int(u24));
        try w.put(code.client_id, &.{ 0, 3, 0, name });
        switch (kind) {
            .request, .renew, .release, .decline => try w.put(code.server_id, &world6.server_duid),
            else => {},
        }
        for (0..if (attack) r.uintLessThan(usize, 4) else 1) |n| {
            const k: message.Kind = if (attack and r.uintLessThan(u8, 4) == 0) (if (r.boolean()) .address else .prefix) else kind_of;
            const mark = try w.beginAssociation(k, .{ 0, 0, 0, if (attack) @intCast(n) else 0 });
            if (running) try w.putItem(k, .{ .address = .{ .bytes = promise.?.address }, .len = promise.?.len, .preferred = 0, .valid = 0 });
            if (attack and r.boolean()) {
                var a = world6.a("2001:db8:1::10");
                a.bytes[15] += r.uintLessThan(u8, 18);
                try w.putItem(k, .{ .address = a, .len = 128, .preferred = 1, .valid = 1 });
            }
            w.end(mark);
        }
        const writes = disk.writes;
        const reply = s.receive(now, .{ .link = 0, .src = src, .multicast = true, .payload = w.written() }, &out);
        try testing.expect(disk.writes - writes <= 4);
        if (!attack and kind != .release) {
            const m = try message.Message.parse(reply.?.payload);
            var it = m.options.iterator();
            const got: ?message.Item = while (it.next()) |x| {
                const ia = try message.Association.parse(x) orelse continue;
                var items = ia.items();
                break try items.next();
            } else null;
            if (got) |i| {
                if (running) try testing.expect(std.mem.eql(u8, &i.address.bytes, &promise.?.address) and i.valid > 0);
                held[who] = .{ .address = i.address.bytes, .len = i.len, .until = now + i.valid };
                bound += 1;
            } else try testing.expect(!running);
        }
        for (held, 0..) |h, i| if (h) |p| if (p.until > now) {
            const e = s.table.byAddress(p.address).?;
            try testing.expect(e.state == .leased and e.until >= p.until and e.name()[3] == i);
            for (held[0..i]) |o| if (o) |q| if (q.until > now) try testing.expect(!std.mem.eql(u8, &p.address, &q.address));
        };
    }
    try testing.expect(bound > 1000);
}
