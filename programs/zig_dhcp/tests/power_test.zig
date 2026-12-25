//! The journal through power cuts, full disks and damage.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const world = @import("world.zig");
const options = @import("options");
const message = dhcp.message;
const code = message.code;
const Address = dhcp.ip4.Address;
const Mac = dhcp.ip4.Mac;
const testing = std.testing;
const subnet = @import("sim_test.zig").subnet;

const Held = struct { mac: Mac, address: Address, until: u64 };

fn request(s: *dhcp.Server, now: u64, mac: Mac, kind: message.Type, address: ?Address, renewing: bool) ?message.Message {
    const S = struct {
        var in: [message.max_len]u8 = undefined;
        var out: [message.max_len]u8 = undefined;
    };
    var chaddr: [16]u8 = @splat(0);
    chaddr[0..6].* = mac;
    var w: message.Writer = .init(&S.in, .{ .op = 1, .xid = 7, .chaddr = chaddr, .ciaddr = if (renewing or kind == .release) address.? else .zero });
    w.put(code.message_type, &.{@intFromEnum(kind)}) catch unreachable;
    if (kind != .discover and !renewing) w.put(code.server_id, &subnet.server.bytes) catch unreachable;
    if (!renewing and kind != .release) if (address) |a| w.put(code.requested_ip, &a.bytes) catch unreachable;
    const r = s.receive(now, .{ .link = 0, .mac = mac, .src = .zero, .payload = w.finish() }, &S.out) orelse return null;
    return message.Message.parse(r.payload) catch unreachable;
}

test "power: every lease a client was told of is there after a cut, at any write" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed);
    const random = prng.random();
    for (0..200 * options.fuzz) |_| {
        var disk: world.Disk = .{};
        defer disk.deinit();
        var now: u64 = 1_000_000;
        var held: std.ArrayList(Held) = .empty;
        defer held.deinit(testing.allocator);
        var s = try world.startServer(&disk, &.{subnet}, now);
        for (0..5) |_| {
            // Writes fail from some point on: a full disk, or the power going.
            disk.budget = random.uintLessThan(usize, 40);
            for (0..30) |_| {
                now += random.uintLessThan(u64, 900);
                const mac: Mac = .{ 2, 0, 0, 0, 0, random.uintLessThan(u8, 14) };
                const mine = for (held.items, 0..) |h, i| {
                    if (std.mem.eql(u8, &h.mac, &mac)) break i;
                } else null;
                if (mine) |i| if (held.items[i].until > now) {
                    if (random.uintLessThan(u8, 4) == 0) {
                        _ = request(&s, now, mac, .release, held.items[i].address, false);
                        _ = held.swapRemove(i);
                    } else if (request(&s, now, mac, .request, held.items[i].address, true)) |a| {
                        try testing.expectEqual(.ack, a.type);
                        held.items[i].until = now + (try a.options.int32(code.lease_time)).?;
                    }
                    continue;
                };
                if (mine) |i| _ = held.swapRemove(i);
                const o = request(&s, now, mac, .discover, null, false) orelse continue;
                const a = request(&s, now, mac, .request, o.header.yiaddr, false) orelse continue;
                if (a.type != .ack) continue;
                // Nobody else has it.
                for (held.items) |h| if (h.until > now) try testing.expect(!h.address.eql(a.header.yiaddr));
                try held.append(testing.allocator, .{ .mac = mac, .address = a.header.yiaddr, .until = now + (try a.options.int32(code.lease_time)).? });
            }
            s.deinit(testing.allocator);
            disk.budget = std.math.maxInt(usize);
            // The machine may come back with its clock reset.
            const clock = if (random.boolean()) now else random.uintLessThan(u64, now);
            s = try world.startServer(&disk, &.{subnet}, clock);
            for (held.items) |h| if (h.until > now) {
                const e = s.table.byAddress(dhcp.server.mapped(h.address)) orelse return error.LeaseLost;
                try testing.expectEqual(.leased, e.state);
                try testing.expect(e.until >= h.until);
                try testing.expectEqualSlices(u8, &h.mac, &e.mac);
            };
            // From here the test's clock is the server's.
            s.ahead = 0;
        }
        s.deinit(testing.allocator);
    }
}

test "power: a clock that was reset neither stops time nor ends leases" {
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 1_000_000);
    const mac: Mac = .{ 2, 0, 0, 0, 0, 1 };
    const a = request(&s, 1_000_000, mac, .discover, null, false).?.header.yiaddr;
    _ = request(&s, 1_000_000, mac, .request, a, false).?;
    s.deinit(testing.allocator);
    s = try world.startServer(&disk, &.{subnet}, 5);
    defer s.deinit(testing.allocator);
    const e = s.table.byAddress(dhcp.server.mapped(a)).?;
    _ = request(&s, 3000, .{ 2, 0, 0, 0, 0, 2 }, .discover, null, false);
    try testing.expectEqual(.leased, e.state);
    _ = request(&s, 3700, .{ 2, 0, 0, 0, 0, 2 }, .discover, null, false);
    try testing.expectEqual(.unused, e.state);
}

test "journal: damaged, foreign and cut records are passed over" {
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 1000);
    for (0..8) |i| {
        const mac: Mac = .{ 2, 0, 0, 0, 0, @intCast(i) };
        _ = request(&s, 1000, mac, .request, request(&s, 1000, mac, .discover, null, false).?.header.yiaddr, false).?;
    }
    s.deinit(testing.allocator);
    const good = try testing.allocator.dupe(u8, disk.file.items);
    defer testing.allocator.free(good);
    try testing.expectEqual(8 * 128, good.len);
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed);
    for (0..500 * options.fuzz) |_| {
        disk.file.clearRetainingCapacity();
        try disk.file.appendSlice(testing.allocator, good[0..prng.random().uintAtMost(usize, good.len)]);
        var hit: [8]bool = @splat(false);
        for (0..3) |_| if (disk.file.items.len != 0) {
            const at = prng.random().uintLessThan(usize, disk.file.items.len);
            disk.file.items[at] +%= prng.random().intRangeAtMost(u8, 1, 255);
            hit[at / 128] = true;
        };
        const whole = disk.file.items.len / 128;
        s = try world.startServer(&disk, &.{subnet}, 1000);
        defer s.deinit(testing.allocator);
        for (0..whole) |i| if (!hit[i]) {
            try testing.expectEqual(.leased, s.table.byAddress(dhcp.server.mapped(.of(192, 0, 2, @intCast(100 + i)))).?.state);
        };
    }
}

test "journal: written anew when it has grown, and leases of a changed configuration dropped" {
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 1000);
    const mac: Mac = .{ 2, 0, 0, 0, 0, 1 };
    const a = request(&s, 1000, mac, .discover, null, false).?.header.yiaddr;
    _ = request(&s, 1000, mac, .request, a, false).?;
    var now: u64 = 1000;
    for (0..3000) |_| {
        now += 1000;
        try testing.expectEqual(.ack, request(&s, now, mac, .request, a, true).?.type);
    }
    try testing.expect(disk.file.items.len <= 1025 * 128 and disk.rewrites >= 3);
    s.deinit(testing.allocator);
    var other = subnet;
    other.ranges = &.{.{ .first = .of(192, 0, 2, 150), .last = .of(192, 0, 2, 159) }};
    s = try world.startServer(&disk, &.{other}, now);
    defer s.deinit(testing.allocator);
    try testing.expectEqual(0, s.table.len);
}

test "journal: one changed octet, anywhere, is noticed" {
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 1000);
    defer s.deinit(testing.allocator);
    const mac: Mac = .{ 2, 0, 0, 0, 0, 1 };
    _ = request(&s, 1000, mac, .request, request(&s, 1000, mac, .discover, null, false).?.header.yiaddr, false).?;
    var r = disk.file.items[disk.file.items.len - 128 ..][0..128].*;
    try testing.expect(dhcp.journal.Record.decode(&r) != null);
    for (0..128) |i| {
        r[i] ^= 1;
        try testing.expectEqual(null, dhcp.journal.Record.decode(&r));
        r[i] ^= 1;
    }
}

test "journal: after a write that failed half way, later leases are still found" {
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 1000);
    var given: [3]dhcp.ip4.Address = undefined;
    for (&given, 0..) |*a, i| {
        const mac: Mac = .{ 2, 0, 0, 0, 0, @intCast(i) };
        a.* = request(&s, 1000, mac, .discover, null, false).?.header.yiaddr;
        if (i == 1) {
            disk.budget = 0;
            try testing.expectEqual(null, request(&s, 1000, mac, .request, a.*, false));
            disk.budget = 1000;
        }
        try testing.expectEqual(.ack, request(&s, 1000, mac, .request, a.*, false).?.type);
    }
    s.deinit(testing.allocator);
    s = try world.startServer(&disk, &.{subnet}, 1000);
    defer s.deinit(testing.allocator);
    for (given) |a| try testing.expectEqual(.leased, s.table.byAddress(dhcp.server.mapped(a)).?.state);
}

test "table: a client that gets another address leaves the first one without an owner" {
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 1000);
    defer s.deinit(testing.allocator);
    const t = &s.table;
    const a = t.create(0, dhcp.server.mapped(.of(192, 0, 2, 100)), 128).?;
    const b = t.create(0, dhcp.server.mapped(.of(192, 0, 2, 101)), 128).?;
    const key: dhcp.table.Key = @splat(5);
    t.assign(a, key);
    t.assign(b, key);
    try testing.expect(!a.owned(key) and b.owned(key) and t.byKey(key).? == b);
}
