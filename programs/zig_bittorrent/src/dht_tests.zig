//! The DHT: the examples of BEP 5, the vectors of BEP 42 and 44, a network of nodes in memory, and
//! hostile packets. tools/interop.py runs it against libtorrent's.

const std = @import("std");
const bt = @import("zig_bittorrent");
const dht = bt.dht;
const Dht = dht.Dht;
const Address = bt.address.Address;
const testing = std.testing;
const Allocator = std.mem.Allocator;

fn at(text: []const u8) Address {
    return bt.address.parse(text).?;
}

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

test "BEP 42: identities and addresses" {
    // The table of the BEP: the first 21 bits, and the last byte.
    const table = [_]struct { []const u8, [20]u8 }{
        .{ "124.31.75.21:1", hex("5fbfbff10c5d6a4ec8a88e4c6ab4c28b95eee401") },
        .{ "21.75.31.124:1", hex("5a3ce9c14e7a08645677bbd1cfe7d8f956d53256") },
        .{ "65.23.51.170:1", hex("a5d43220bc8f112a3d426c84764f8c2a1150e616") },
        .{ "84.124.73.14:1", hex("1b0321dd1bb1fe518101ceef99462b947a01ff41") },
        .{ "43.213.53.83:1", hex("e56f6cbf5b7c4be0237986d5243b87aa6d51305a") },
    };
    var prng: std.Random.DefaultPrng = .init(1);
    for (&table, 0..) |*x, i| {
        try testing.expect(dht.idFits(&x[1], at(x[0])));
        try testing.expect(!dht.idFits(&x[1], at(table[(i + 1) % table.len][0])));
        for ([_]struct { usize, u8 }{ .{ 0, 0x80 }, .{ 2, 0x08 }, .{ 19, 1 } }) |flip| {
            var other = x[1];
            other[flip[0]] ^= flip[1];
            try testing.expect(!dht.idFits(&other, at(x[0])));
        }
        // The bits behind the 21st are free.
        var other = x[1];
        other[2] ^= 7;
        other[10] ^= 0xff;
        other[19] ^= 0xf8;
        try testing.expect(dht.idFits(&other, at(x[0])));
        for (0..20) |_| try testing.expect(dht.idFits(&dht.idFor(at(x[0]), prng.random()), at(x[0])));
    }
    for ([_][]const u8{ "10.1.1.1:1", "192.168.0.1:1", "172.31.0.1:1", "169.254.1.1:1", "127.0.0.1:1", "[fd00::1]:1", "[fe80::1]:1", "[::1]:1" }) |x| try testing.expect(dht.isLocal(at(x)));
    for ([_][]const u8{ "11.1.1.1:1", "192.169.0.1:1", "172.32.0.1:1", "169.253.1.1:1", "[2001:db8::1]:1", "[::2]:1" }) |x| try testing.expect(!dht.isLocal(at(x)));
}

test "BEP 44: signatures and targets" {
    const value = "12:Hello World!";
    var s: dht.Signed = .{
        .key = hex("77ff84905a91936367c01360803104f92432fcd904a43511876df5cdf3e7e548"),
        .seq = 1,
        .signature = hex("305ac8aeb6c9c151fa120f120ea2cfb923564e11552d06a5d856091e5e853cff1260d3f39e4999684aa92eb73ffd136e6f4f3ecbfda0ce53a1608ecd7ae21f01"),
    };
    try testing.expect(dht.verify(&s, "", value));
    try testing.expect(!dht.verify(&s, "foobar", value));
    try testing.expect(!dht.verify(&s, "", "12:Hello world!"));
    try testing.expectEqual(hex("4a533d47ec9c7d95b1ad75f576cffc641853b750"), dht.targetOf(&s.key, ""));
    s.seq = 2;
    try testing.expect(!dht.verify(&s, "", value));
    s.seq = 1;
    s.signature = hex("6834284b6b24c3204eb2fea824d82f88883a3d95e8b4a21b8c0ded553d17d17ddf9a8a7104b1258f30bed3787e6cb896fca78c58f8e03b5f18f14951a87d9a08");
    try testing.expect(dht.verify(&s, "foobar", value));
    try testing.expectEqual(hex("411eba73b6f087ca51a3795d9c8c938d365e32c1"), dht.targetOf(&s.key, "foobar"));
    try testing.expectEqual(hex("e5f96f6f38320f0f33959cb4d3d656452117aadb"), dht.targetOfValue(value));
    // Numbers below zero are refused, though signed.
    const keys = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(3));
    const mine = try dht.sign(keys, "s", 7, value);
    try testing.expect(dht.verify(&mine, "s", value));
    try testing.expect(!dht.verify(&try dht.sign(keys, "s", -1, value), "s", value));
}

/// Nodes that reach each other.
const Net = struct {
    a: Allocator,
    prng: std.Random.DefaultPrng,
    now: u64 = 1_000_000,
    nodes: std.ArrayList(*One) = .empty,
    packets: std.ArrayList(Packet) = .empty,
    /// Of 100.
    loss: u32 = 0,

    const One = struct { net: *Net, address: Address, dht: Dht, deaf: bool = false, sent: usize = 0 };
    const Packet = struct { from: Address, to: Address, bytes: []const u8 };

    fn init(a: Allocator, seed: u64) !*Net {
        const n = try a.create(Net);
        n.* = .{ .a = a, .prng = .init(seed) };
        return n;
    }
    fn deinit(n: *Net) void {
        for (n.nodes.items) |x| x.dht.deinit();
    }
    fn add(n: *Net, address: Address, options: dht.Options) !*One {
        const x = try n.a.create(One);
        var o = options;
        o.ip6 = address == .ip6;
        // The documentation's addresses are not public either.
        o.local = true;
        x.* = .{ .net = n, .address = address, .dht = .init(testing.allocator, address, o, n.prng.random(), n.now) };
        try n.nodes.append(n.a, x);
        return x;
    }
    fn sink(x: *One) dht.Sink {
        return .{ .ctx = x, .sendFn = put };
    }
    fn put(ctx: *anyopaque, to: Address, bytes: []const u8) bool {
        const x: *One = @ptrCast(@alignCast(ctx));
        const n = x.net;
        std.debug.assert(bytes.len <= 1500);
        x.sent += 1;
        if (n.prng.random().uintLessThan(u32, 100) < n.loss) return true;
        n.packets.append(n.a, .{ .from = x.address, .to = to, .bytes = n.a.dupe(u8, bytes) catch return true }) catch return true;
        return true;
    }
    fn deliver(n: *Net) !void {
        while (n.packets.items.len != 0) {
            var list = n.packets;
            n.packets = .empty;
            for (list.items) |p| for (n.nodes.items) |x| {
                if (bt.address.eql(x.address, p.to) and !x.deaf) try x.dht.receive(p.from, p.bytes, sink(x), n.now);
            };
            list.deinit(n.a);
        }
    }
    fn run(n: *Net, seconds: usize) !void {
        for (0..seconds) |_| {
            n.now += 1000;
            for (n.nodes.items) |x| if (!x.deaf) try x.dht.tick(sink(x), n.now);
            try n.deliver();
        }
    }
    const Result = struct { peers: std.ArrayList(Address) = .empty, answered: usize = 0, stored: usize = 0 };
    fn wait(n: *Net, x: *One, number: u32) !Result {
        var r: Result = .{};
        for (0..60) |_| {
            try n.run(1);
            while (x.dht.nextEvent()) |e| switch (e) {
                .peer => |p| if (p.search == number) try r.peers.append(n.a, p.address),
                .done => |d| if (d.search == number) {
                    r.answered = d.answered;
                    r.stored = d.stored;
                    return r;
                },
            };
        }
        return error.NeverOver;
    }
};

fn host(i: usize, ip6: bool) Address {
    const j: u16 = @intCast(i);
    // Of the world, so that BEP 42 applies.
    if (ip6) {
        var b: [16]u8 = @splat(0);
        b[0..8].* = .{ 0x20, 1, 0x0d, 0xb8, @truncate(j >> 8), @truncate(j), 0, 0 };
        b[15] = 1;
        return .{ .ip6 = .{ .bytes = b, .port = 6881 } };
    }
    return .{ .ip4 = .{ .bytes = .{ @intCast(20 + i % 100), @truncate(i * 7), @truncate(i), 9 }, .port = 6881 } };
}

test "a network: peers and items are found by everyone" {
    for ([_]bool{ false, true }) |ip6| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const n = try Net.init(arena.allocator(), 5);
        defer n.deinit();
        // Once with nothing lost, to be exact, and once with 3 of 100.
        n.loss = if (ip6) 3 else 0;
        for (0..150) |i| {
            const x = try n.add(host(i, ip6), .{});
            // Each knows one, no more.
            if (i != 0) try x.dht.addStart(host(n.prng.random().uintLessThan(usize, i), ip6));
            if (i % 10 == 0) try n.run(1);
        }
        try n.run(180);
        const r = n.prng.random();
        for (0..5) |_| {
            var hash: dht.Id = undefined;
            r.bytes(&hash);
            const has = n.nodes.items[r.uintLessThan(usize, 150)];
            const wants = n.nodes.items[r.uintLessThan(usize, 150)];
            const told = try n.wait(has, try has.dht.findPeers(hash, 7000));
            has.dht.forget(has.dht.next_search - 1);
            try testing.expectEqual(0, told.peers.items.len);
            try testing.expect(told.stored >= 6);
            // It asked few of them.
            const before = wants.sent;
            const got = try n.wait(wants, try wants.dht.findPeers(hash, null));
            try testing.expect(wants.sent - before < 100);
            errdefer std.debug.print("ip6 {}: told {d} of {d}, got {d} from {d}\n", .{ ip6, told.stored, told.answered, got.peers.items.len, got.answered });
            try testing.expect(got.peers.items.len >= 3);
            for (got.peers.items) |p| try testing.expect(bt.address.eql(p, bt.address.withPort(has.address, 7000)));
            // The nodes that have it are the nearest of all there are.
            var farther: usize = 0;
            var keep: usize = 0;
            for (n.nodes.items) |x| if (x.dht.torrents.contains(hash)) {
                keep += 1;
                var nearer: usize = 0;
                for (n.nodes.items) |y| {
                    const d1 = std.mem.readInt(u160, &x.dht.id, .big) ^ std.mem.readInt(u160, &hash, .big);
                    const d2 = std.mem.readInt(u160, &y.dht.id, .big) ^ std.mem.readInt(u160, &hash, .big);
                    nearer += @intFromBool(d2 < d1);
                }
                farther += @intFromBool(nearer >= @as(usize, if (n.loss == 0) 10 else 14));
            };
            errdefer std.debug.print("keep {d}, farther {d}, told {d}\n", .{ keep, farther, told.stored });
            try testing.expect(keep >= 6 and farther == 0);

            // Items, plain and signed.
            const plain: dht.Item = .{ .value = try std.fmt.allocPrint(n.a, "l5:rounde", .{}) };
            const s1 = try has.dht.putItem(&plain);
            try testing.expect((try n.wait(has, s1)).stored >= 6);
            const g1 = try wants.dht.getItem(plain.target(), "");
            _ = try n.wait(wants, g1);
            try testing.expectEqualStrings(plain.value, wants.dht.found(g1).?.value);
            const keys = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(hash[0..20].* ++ @as([12]u8, @splat(1)));
            for ([_]i64{ 4, 9 }) |seq| {
                const value = try std.fmt.allocPrint(n.a, "i{d}e", .{seq});
                const item: dht.Item = .{ .value = value, .salt = "images", .signed = try dht.sign(keys, "images", seq, value) };
                _ = try n.wait(has, try has.dht.putItem(&item));
                const g = try wants.dht.getItem(item.target(), "images");
                _ = try n.wait(wants, g);
                try testing.expectEqualStrings(value, wants.dht.found(g).?.value);
                try testing.expectEqual(seq, wants.dht.found(g).?.signed.?.seq);
                wants.dht.forget(g);
            }
            for (n.nodes.items) |x| while (x.dht.searches.items.len != 0) x.dht.forget(x.dht.searches.items[0].number);
        }
        // Nobody asks half of them any more once they are gone; the rest still finds its way.
        for (n.nodes.items[0..75]) |x| x.deaf = true;
        try n.run(1200);
        var hash: dht.Id = undefined;
        r.bytes(&hash);
        const has = n.nodes.items[80];
        const told = try n.wait(has, try has.dht.findPeers(hash, 7000));
        try testing.expect(told.stored >= 6);
        const wants = n.nodes.items[140];
        try testing.expect((try n.wait(wants, try wants.dht.findPeers(hash, null))).peers.items.len >= 3);
        // After half an hour it is forgotten.
        try n.run(1900);
        try testing.expectEqual(0, (try n.wait(wants, try wants.dht.findPeers(hash, null))).peers.items.len);
    }
}

const Catch = struct {
    a: Allocator,
    list: std.ArrayList([]const u8) = .empty,
    fn sink(c: *Catch) dht.Sink {
        return .{ .ctx = c, .sendFn = put };
    }
    fn put(ctx: *anyopaque, _: Address, b: []const u8) bool {
        const c: *Catch = @ptrCast(@alignCast(ctx));
        c.list.append(c.a, c.a.dupe(u8, b) catch return false) catch return false;
        return true;
    }
    fn last(c: *Catch) ![]const u8 {
        if (c.list.items.len == 0) return error.Silence;
        defer c.list.clearRetainingCapacity();
        return c.list.items[0];
    }
};

const local = at("10.0.0.9:7");
const ip_of_local = "2:ip6:\x0a\x00\x00\x09\x00\x07";

test "the packets of BEP 5" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var c: Catch = .{ .a = arena.allocator() };
    var prng: std.Random.DefaultPrng = .init(2);
    var d: Dht = .init(testing.allocator, null, .{ .local = true }, prng.random(), 0);
    defer d.deinit();
    d.id = "mnopqrstuvwxyz123456".*;
    const s = c.sink();
    try d.receive(local, "d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe", s, 0);
    // The BEP's answer. For the "ip" of BEP 42 the question was too short.
    try testing.expectEqualStrings("d1:rd2:id20:mnopqrstuvwxyz123456e1:t2:aa1:y1:re", try c.last());
    // To more than that, whoever has not been heard from before gets a question first.
    const find_node = "d1:ad2:id20:abcdefghij01234567896:target20:mnopqrstuvwxyz123456e1:q9:find_node1:t2:aa1:y1:qe";
    try d.receive(local, find_node, s, 0);
    try testing.expectEqual(1, c.list.items.len);
    try testing.expectEqual(0, d.nodeCount());
    const question = c.list.items[0];
    try testing.expectEqualStrings("d1:ad2:id20:mnopqrstuvwxyz123456e1:q4:ping1:t4:", question[0 .. question.len - 11]);
    const tid = question[question.len - 11 ..][0..4];
    var b: [200]u8 = undefined;
    const reply = try std.fmt.bufPrint(&b, "d1:rd2:id20:abcdefghij0123456789e1:t4:{s}1:y1:re", .{tid});
    // Not from elsewhere.
    try d.receive(at("10.0.0.8:7"), reply, s, 0);
    try testing.expectEqual(0, d.nodeCount());
    try d.receive(local, reply, s, 0);
    try testing.expectEqual(1, d.nodeCount());
    _ = c.list.orderedRemove(0);
    try testing.expectEqualStrings("d" ++ ip_of_local ++ "1:rd2:id20:mnopqrstuvwxyz1234565:nodes26:abcdefghij0123456789\x0a\x00\x00\x09\x00\x07e1:t2:aa1:y1:re", try c.last());

    const get_peers = "d1:ad2:id20:abcdefghij01234567899:info_hash20:mnopqrstuvwxyz123456e1:q9:get_peers1:t2:aa1:y1:qe";
    try d.receive(local, get_peers, s, 0);
    const answer = try c.last();
    const where = std.mem.indexOf(u8, answer, "5:token8:").? + 9;
    const token = answer[where..][0..8].*;
    // Announced with a wrong token, the right one from elsewhere, and the right one.
    const announce = struct {
        fn f(out: []u8, t: []const u8) ![]const u8 {
            return std.fmt.bufPrint(out, "d1:ad2:id20:abcdefghij012345678912:implied_porti0e9:info_hash20:mnopqrstuvwxyz1234564:porti6881e5:token8:{s}e1:q13:announce_peer1:t2:aa1:y1:qe", .{t});
        }
    }.f;
    try d.receive(local, try announce(&b, "aoeusnth"), s, 0);
    try testing.expectEqualStrings("d1:eli203e17:invalid argumentse" ++ ip_of_local ++ "1:t2:aa1:y1:ee", try c.last());
    try d.receive(at("10.0.0.8:7"), try announce(&b, &token), s, 0);
    try testing.expect(std.mem.startsWith(u8, try c.last(), "d1:eli203e"));
    // Tokens are good for five minutes at least, and no more than ten.
    try d.tick(s, 299_000);
    c.list.clearRetainingCapacity();
    try d.receive(local, try announce(&b, &token), s, 299_000);
    try testing.expectEqualStrings("d" ++ ip_of_local ++ "1:rd2:id20:mnopqrstuvwxyz123456e1:t2:aa1:y1:re", try c.last());
    try d.receive(local, get_peers, s, 299_000);
    try testing.expect(std.mem.indexOf(u8, try c.last(), "6:valuesl6:\x0a\x00\x00\x09\x1a\xe1e") != null);
    try d.tick(s, 300_000);
    try d.tick(s, 600_000);
    c.list.clearRetainingCapacity();
    try d.receive(local, try announce(&b, &token), s, 600_000);
    try testing.expect(std.mem.startsWith(u8, try c.last(), "d1:eli203e"));

    try d.receive(local, "d1:ad2:id20:abcdefghij0123456789e1:q4:dance1:t2:aa1:y1:qe", s, 600_000);
    try testing.expectEqual(0, c.list.items.len); // not bencoding: "4:danc" and "e"
    try d.receive(local, "d1:ad2:id20:abcdefghij0123456789e1:q5:dance1:t2:aa1:y1:qe", s, 600_000);
    try testing.expectEqualStrings("d1:eli204e14:method unknowne" ++ ip_of_local ++ "1:t2:aa1:y1:ee", try c.last());

    // BEP 43: no answers, and it says so.
    var ro: Dht = .init(testing.allocator, null, .{ .read_only = true, .local = true }, prng.random(), 0);
    defer ro.deinit();
    try ro.receive(local, get_peers, s, 0);
    try testing.expectEqual(0, c.list.items.len);
    try ro.addStart(local);
    try ro.tick(s, 1);
    try testing.expect(std.mem.indexOf(u8, try c.last(), "2:roi1e") != null);
    // One that says so is answered, and not asked.
    try d.receive(at("10.0.0.77:7"), "d1:ad2:id20:abcdefghij0123456780e1:q4:ping2:roi1e1:t2:aa1:y1:qe", s, 600_000);
    try testing.expectEqual(1, c.list.items.len);
}

test "two nodes with IPv6" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const n = try Net.init(arena.allocator(), 5);
    defer n.deinit();
    const x = try n.add(host(1, true), .{});
    const y = try n.add(host(2, true), .{});
    try y.dht.addStart(x.address);
    try n.run(5);
    const hash: dht.Id = @splat(7);
    try testing.expectEqual(1, (try n.wait(y, try y.dht.findPeers(hash, 7000))).stored);
    try testing.expectEqual(1, x.dht.torrents.count());
    const number = try y.dht.findPeers(hash, null);
    try y.dht.tick(Net.sink(y), n.now);
    try x.dht.receive(y.address, n.packets.items[n.packets.items.len - 1].bytes, Net.sink(x), n.now);
    const got = try n.wait(y, number);
    try testing.expectEqual(1, got.peers.items.len);
    try testing.expect(bt.address.eql(got.peers.items[0], bt.address.withPort(y.address, 7000)));
}

test "storing items: BEP 44's rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c: Catch = .{ .a = a };
    var prng: std.Random.DefaultPrng = .init(2);
    var d: Dht = .init(testing.allocator, null, .{ .max_items = 40, .answer_rate = 10 << 20, .local = true }, prng.random(), 0);
    defer d.deinit();
    const s = c.sink();
    const Peer = struct {
        token: []const u8,
        from: Address,
        fn hello(x: *Dht, y: *Catch, from: Address) !@This() {
            try x.receive(from, "d1:ad2:id20:abcdefghij01234567896:target20:mnopqrstuvwxyz123456e1:q3:get2:roi1e1:t2:aa1:y1:qe", y.sink(), 0);
            const answer = try y.last();
            return .{ .from = from, .token = answer[std.mem.indexOf(u8, answer, "5:token8:").? + 9 ..][0..8] };
        }
        /// The code of the refusal, or 0.
        fn put(p: @This(), x: *Dht, y: *Catch, salt: []const u8, signed: ?dht.Signed, cas: ?i64, v: []const u8) !u32 {
            var w: std.Io.Writer.Allocating = .init(y.a);
            try w.writer.writeAll("d1:ad");
            if (cas) |n| try w.writer.print("3:casi{d}e", .{n});
            try w.writer.writeAll("2:id20:abcdefghij0123456789");
            if (signed) |*q| {
                try w.writer.print("1:k32:{s}", .{&q.key});
                if (salt.len != 0) try w.writer.print("4:salt{d}:{s}", .{ salt.len, salt });
                try w.writer.print("3:seqi{d}e3:sig64:{s}", .{ q.seq, &q.signature });
            }
            try w.writer.print("5:token8:{s}1:v{s}e1:q3:put2:roi1e1:t2:aa1:y1:qe", .{ p.token, v });
            try x.receive(p.from, w.written(), y.sink(), 0);
            const answer = try y.last();
            if (!std.mem.startsWith(u8, answer, "d1:eli")) return 0;
            return std.fmt.parseInt(u32, answer[6..9], 10);
        }
    };
    const p = try Peer.hello(&d, &c, local);
    const keys = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(3));
    try testing.expectEqual(0, try p.put(&d, &c, "", null, null, "3:abc"));
    try testing.expect(d.items.contains(dht.targetOfValue("3:abc")));
    // The longest, and one byte more.
    const long = try std.fmt.allocPrint(a, "996:{s}", .{try a.dupe(u8, &@as([996]u8, @splat('l')))});
    try testing.expectEqual(1000, long.len);
    try testing.expectEqual(0, try p.put(&d, &c, "", null, null, long));
    try testing.expectEqual(205, try p.put(&d, &c, "", null, null, try std.fmt.allocPrint(a, "997:{s}l", .{long[4..]})));
    const five = try dht.sign(keys, "", 5, "3:abc");
    try testing.expectEqual(0, try p.put(&d, &c, "", five, null, "3:abc"));
    try testing.expectEqual(206, try p.put(&d, &c, "", five, null, "3:abd"));
    try testing.expectEqual(206, try p.put(&d, &c, "x", five, null, "3:abc"));
    try testing.expectEqual(207, try p.put(&d, &c, &@as([65]u8, @splat('s')), five, null, "3:abc"));
    // The same again is fine; another with the same number or a lower one is not.
    try testing.expectEqual(0, try p.put(&d, &c, "", five, null, "3:abc"));
    try testing.expectEqual(302, try p.put(&d, &c, "", try dht.sign(keys, "", 5, "3:abd"), null, "3:abd"));
    try testing.expectEqual(302, try p.put(&d, &c, "", try dht.sign(keys, "", 4, "3:abc"), null, "3:abc"));
    try testing.expectEqual(301, try p.put(&d, &c, "", try dht.sign(keys, "", 6, "3:abd"), 4, "3:abd"));
    try testing.expectEqual(0, try p.put(&d, &c, "", try dht.sign(keys, "", 6, "3:abd"), 5, "3:abd"));
    const target = dht.targetOf(&five.key, "");
    try testing.expectEqualStrings("3:abd", d.items.get(target).?.value);
    // Who has number 6 gets the number and nothing else.
    for ([_]struct { i64, bool }{ .{ 5, true }, .{ 6, false } }) |x| {
        try d.receive(local, try std.fmt.allocPrint(a, "d1:ad2:id20:abcdefghij01234567893:seqi{d}e6:target20:{s}e3:pad200:{s}1:q3:get2:roi1e1:t2:aa1:y1:qe", .{ x[0], &target, &@as([200]u8, @splat(0)) }), s, 0);
        const answer = try c.last();
        try testing.expect(std.mem.indexOf(u8, answer, "3:seqi6e") != null);
        try testing.expectEqual(x[1], std.mem.indexOf(u8, answer, "1:v3:abd") != null);
        try testing.expectEqual(x[1], std.mem.indexOf(u8, answer, "3:sig64:") != null);
    }
    // One host gets a quarter of the room.
    var kept: usize = 0;
    for (0..40) |i| kept += @intFromBool(try p.put(&d, &c, "", null, null, try std.fmt.allocPrint(a, "i{d}e", .{i})) == 0);
    try testing.expectEqual(10, d.items.count());
    try testing.expectEqual(7, kept);
    const q = try Peer.hello(&d, &c, at("10.0.0.10:7"));
    try testing.expectEqual(0, try q.put(&d, &c, "", null, null, "1:q"));
    // Two hours later all are gone.
    try d.tick(s, 121 * 60_000);
    try testing.expectEqual(0, d.items.count());
}

test "what others say is bounded, and not believed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var c: Catch = .{ .a = arena.allocator() };
    var prng: std.Random.DefaultPrng = .init(2);
    const s = c.sink();
    {
        // Answers cost no more than the limit.
        var d: Dht = .init(testing.allocator, null, .{ .answer_rate = 20_000 }, prng.random(), 0);
        defer d.deinit();
        for (0..5000) |i| try d.receive(at("8.8.8.8:7"), "d1:ad2:id20:abcdefghij01234567899:info_hash20:mnopqrstuvwxyz123456e1:q9:get_peers2:roi1e1:t2:aa1:y1:qe", s, i / 5);
        var bytes: usize = 0;
        for (c.list.items) |x| bytes += x.len;
        try testing.expect(bytes > 20_000 and bytes < 41_500);
        c.list.clearRetainingCapacity();
    }
    // A node of the world names nodes and peers in this network, with wrong identities, and itself.
    for ([_]bool{ false, true }) |allowed| {
        c.list.clearRetainingCapacity();
        var d: Dht = .init(testing.allocator, null, .{ .local = allowed }, prng.random(), 0);
        defer d.deinit();
        const from = at("8.8.8.8:7");
        try d.addStart(from);
        try d.tick(s, 1);
        const id = dht.idFor(from, prng.random());
        var good = dht.idFor(at("1.0.0.1:9"), prng.random());
        const question = try c.last();
        const tid = question[question.len - 11 ..][0..4];
        var w: std.Io.Writer.Allocating = .init(arena.allocator());
        try w.writer.print("d1:rd2:id20:{s}5:nodes104:{s}\x0a\x00\x00\x01\x00\x09{s}\x01\x00\x00\x01\x00\x09", .{ &id, &good, &good });
        good[0] ^= 1;
        try w.writer.print("{s}\x1e\x01\x02\x04\x00\x09{s}\x1e\x01\x02\x05\x00\x00e1:t4:{s}1:y1:re", .{ &good, &good, tid });
        try d.receive(from, w.written(), s, 2);
        try testing.expectEqual(1, d.nodeCount());
        const list = d.searches.items[0].list.items;
        try testing.expectEqual(2, list.len);
        for (list) |x| try testing.expect(bt.address.eql(x.node.address, from) or bt.address.eql(x.node.address, at("1.0.0.1:9")));
    }

    // An answer under another name than the one that was asked: not counted.
    var e: Dht = .init(testing.allocator, null, .{}, prng.random(), 0);
    defer e.deinit();
    const n: usize = 4;
    for (0..n) |i| {
        // Where it is, as three say, and one lies.
        const voter = host(i, false);
        try e.receive(voter, "d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe", s, 5);
        try testing.expect(e.ownAddress() == null);
    }
    const own = at("9.9.9.9:1");
    c.list.clearRetainingCapacity();
    for (0..5) |i| {
        try e.addStart(host(i, false));
    }
    try e.tick(s, 6);
    var said: usize = 0;
    for (c.list.items) |x| {
        if (std.mem.indexOf(u8, x, "9:find_node") == null) continue;
        const t = x[x.len - 11 ..][0..4];
        var b: [200]u8 = undefined;
        const voter = host(said, false);
        const claim: []const u8 = if (said == 1) "\x01\x02\x03\x04\x00\x01" else "\x09\x09\x09\x09\x00\x01";
        said += 1;
        const before = e.id;
        try e.receive(voter, try std.fmt.bufPrint(&b, "d2:ip6:{s}1:rd2:id20:{s}e1:t4:{s}1:y1:re", .{ claim, &dht.idFor(voter, prng.random()), t }), s, 7);
        try testing.expectEqual(before, e.id);
        // Three of four are not enough.
        if (said < 5) try testing.expect(e.ownAddress() == null);
    }
    try testing.expectEqual(5, said);
    try testing.expect(bt.address.eql(e.ownAddress().?, bt.address.withPort(own, 0)));
    try testing.expect(!dht.idFits(&e.id, own));
    try e.tick(s, 8);
    try testing.expect(dht.idFits(&e.id, own));
    try testing.expectEqual(5, e.nodeCount());
}

test "any packets in any order" {
    const rounds = @import("config").rounds;
    var prng: std.Random.DefaultPrng = .init(rounds);
    const r = prng.random();
    const words = [_][]const u8{
        "1:a", "1:q", "1:r", "1:e", "1:t", "1:y", "1:v", "1:k", "2:id", "2:ip", "2:ro", "3:seq", "3:sig", "3:cas", "4:salt", "4:port", "5:nodes", "5:token", "6:target", "6:values", "9:info_hash",
    };
    for (0..rounds) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const n = try Net.init(arena.allocator(), r.int(u64));
        defer n.deinit();
        for (0..6) |i| {
            const x = try n.add(if (r.boolean()) host(i, false) else .{ .ip4 = .{ .bytes = .{ 10, 0, 0, @intCast(i + 1) }, .port = 5 } }, .{ .max_items = 8, .max_torrents = 8, .max_peers = 4 });
            if (i != 0) try x.dht.addStart(n.nodes.items[0].address);
        }
        for (0..60) |_| {
            const x = n.nodes.items[r.uintLessThan(usize, 6)];
            switch (r.uintLessThan(u8, 5)) {
                0 => _ = x.dht.findPeers(@splat(r.int(u8)), if (r.boolean()) 5 else null) catch 0,
                1 => _ = x.dht.putItem(&.{ .value = if (r.boolean()) "i5e" else "li1ee" }) catch 0,
                2 => _ = x.dht.getItem(dht.targetOfValue("i5e"), "") catch 0,
                3 => while (x.dht.searches.items.len != 0) x.dht.forget(x.dht.searches.items[0].number),
                else => {},
            }
            n.now += r.uintLessThan(u64, 4000);
            for (n.nodes.items) |y| try y.dht.tick(Net.sink(y), n.now);
            // Real packets with a part changed, taken out or put in from elsewhere, and given on.
            for (n.packets.items) |*p| {
                if (r.uintLessThan(u8, 3) != 0) continue;
                var bytes: std.ArrayList(u8) = .empty;
                try bytes.appendSlice(n.a, p.bytes);
                for (0..r.uintLessThan(usize, 4)) |_| {
                    if (bytes.items.len < 8) break;
                    const where = r.uintLessThan(usize, bytes.items.len - 4);
                    switch (r.uintLessThan(u8, 4)) {
                        0 => bytes.items[where] ^= @as(u8, 1) << r.int(u3),
                        1 => try bytes.replaceRange(n.a, where, r.uintLessThan(usize, 5), ""),
                        2 => if (std.mem.indexOf(u8, bytes.items, words[r.uintLessThan(usize, words.len)])) |i| {
                            const w = words[r.uintLessThan(usize, words.len)];
                            if (i + w.len <= bytes.items.len) @memcpy(bytes.items[i..][0..w.len], w);
                        },
                        else => bytes.shrinkRetainingCapacity(where),
                    }
                }
                p.bytes = bytes.items;
            }
            try n.deliver();
            for (n.nodes.items) |y| {
                try testing.expect(y.dht.torrents.count() <= 8 and y.dht.items.count() <= 8);
                for (y.dht.searches.items) |*q| {
                    if (q.open == std.math.maxInt(usize)) continue;
                    var open: usize = 0;
                    for (q.list.items) |*x2| open += @intFromBool(x2.state == .asked);
                    try testing.expectEqual(open, q.open);
                }
                for (&y.dht.buckets) |*b| try testing.expect(b.len <= dht.k);
            }
        }
    }
}

/// Packets with where they go, answered by the test.
const Wire = struct {
    a: Allocator,
    d: *Dht,
    now: u64 = 1,
    list: std.ArrayList(struct { to: Address, bytes: []const u8 }) = .empty,

    fn sink(w: *Wire) dht.Sink {
        return .{ .ctx = w, .sendFn = put };
    }
    fn put(ctx: *anyopaque, to: Address, b: []const u8) bool {
        const w: *Wire = @ptrCast(@alignCast(ctx));
        w.list.append(w.a, .{ .to = to, .bytes = w.a.dupe(u8, b) catch return false }) catch return false;
        return true;
    }
    fn give(w: *Wire, from: Address, bytes: []const u8) !usize {
        w.list.clearRetainingCapacity();
        try w.d.receive(from, bytes, w.sink(), w.now);
        var n: usize = 0;
        for (w.list.items) |x| n += x.bytes.len;
        return n;
    }
    /// Answer the question for `to` that has this method: `more` is what follows the identity.
    fn reply(w: *Wire, to: Address, method: []const u8, id: *const dht.Id, more: []const u8) !void {
        for (0..5) |_| {
            for (w.list.items, 0..) |x, i| {
                if (!bt.address.eql(x.to, to) or std.mem.indexOf(u8, x.bytes, method) == null) continue;
                const tid = x.bytes[x.bytes.len - 11 ..][0..4].*;
                _ = w.list.orderedRemove(i);
                return w.d.receive(to, try std.fmt.allocPrint(w.a, "d1:rd2:id20:{s}{s}e1:t4:{s}1:y1:re", .{ id, more, &tid }), w.sink(), w.now);
            }
            w.now += 500;
            try w.d.tick(w.sink(), w.now);
        }
        return error.NotAsked;
    }
};

test "whoever may not have asked gets no more than was sent" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try Net.init(a, 9);
    defer n.deinit();
    // A node with much to tell.
    const x = try n.add(host(0, false), .{});
    for (1..40) |i| {
        const y = try n.add(host(i, false), .{});
        try y.dht.addStart(x.address);
    }
    try n.run(60);
    const hash: dht.Id = @splat('h');
    for (n.nodes.items[1..30]) |y| _ = try n.wait(y, try y.dht.findPeers(hash, 7000));
    const item: dht.Item = .{ .value = try std.fmt.allocPrint(a, "900:{s}", .{&@as([900]u8, @splat('v'))}) };
    _ = try x.dht.keepItem(&(try bt.bencode.parse(a, try std.fmt.allocPrint(a, "d1:v{s}e", .{item.value}), .{})).dict, host(3, false), n.now);
    if (!x.dht.torrents.contains(hash)) try x.dht.torrents.put(testing.allocator, hash, .{ .owner = host(1, false) });
    for (0..60) |i| _ = try x.dht.keepPeer(&hash, host(i, false), n.now);

    var w: Wire = .{ .a = a, .d = &x.dht, .now = n.now };
    const target = item.target();
    const questions = [_][]const u8{
        "e1:q4:ping",
        "6:target20:hhhhhhhhhhhhhhhhhhhhe1:q9:find_node",
        "9:info_hash20:hhhhhhhhhhhhhhhhhhhhe1:q9:get_peers",
        try std.fmt.allocPrint(a, "6:target20:{s}e1:q3:get", .{&target}),
        "9:info_hash20:hhhhhhhhhhhhhhhhhhhh4:porti1e5:token8:aaaaaaaae1:q13:announce_peer",
        "5:token8:aaaaaaaa1:v1:xe1:q3:put",
        "e1:q1:x",
        "6:target1:he1:q9:find_node",
    };
    var random = n.prng.random();
    for (0..2000) |i| {
        const q = questions[random.uintLessThan(usize, questions.len)];
        const pad = random.uintLessThan(usize, 2) * random.uintLessThan(usize, 700);
        const text = try std.fmt.allocPrint(a, "d1:ad2:id20:abcdefghij0123456789{s}{s}1:t{d}:{s}1:y1:qe", .{ q, if (random.boolean()) "2:roi1e" else "", pad + 1, try a.dupe(u8, (&@as([701]u8, @splat('t')))[0 .. pad + 1]) });
        w.now += random.uintLessThan(u64, 300);
        if (i % 10 == 0) try x.dht.tick(w.sink(), w.now);
        const lie = host(1000 + random.uintLessThan(usize, 9), false);
        try testing.expect(try w.give(lie, text) <= text.len);
        try testing.expect(x.dht.held.items.len <= 64);
    }

    // Who answers gets the whole answer to what was asked before, once.
    w.now += 10_000;
    try x.dht.tick(w.sink(), w.now);
    try testing.expectEqual(0, x.dht.held.items.len);
    const from = host(500, false);
    const id = dht.idFor(from, random);
    const question = try std.fmt.allocPrint(a, "d1:ad2:id20:{s}{s}1:t2:aa1:y1:qe", .{ &id, questions[2] });
    for (0..6) |i| {
        // Four are kept; for the rest there is a short answer. One question is enough for all.
        const got = try w.give(from, question);
        try testing.expect(if (i == 0) got == 58 else if (i < 4) got == 0 else got > 58 and got <= question.len);
        if (i == 0) try testing.expect(std.mem.indexOf(u8, w.list.items[0].bytes, "4:ping") != null);
    }
    const tid = x.dht.queries.items[x.dht.queries.items.len - 1].tid;
    const all = try w.give(from, try std.fmt.allocPrint(a, "d1:rd2:id20:{s}e1:t4:{s}1:y1:re", .{ &id, &tid }));
    try testing.expectEqual(4, w.list.items.len);
    try testing.expect(w.list.items[0].bytes.len > 500 and all < 4 * 1400);
    try testing.expect(std.mem.indexOf(u8, w.list.items[0].bytes, "6:valuesl6:") != null);
    // From then on at once, but not more than a few thousand bytes in a second.
    var second: usize = 0;
    w.now += 1000;
    for (0..100) |_| {
        const got = try w.give(from, question);
        if (got > question.len) second += got;
    }
    try testing.expect(second > 1000 and second <= 4096);
    // And only for ten minutes.
    w.now += 10 * 60_000 + 1;
    try testing.expect(try w.give(from, question) <= question.len);

    // A read-only node's question is as long as the answer it wants.
    const ro = try n.add(host(700, false), .{ .read_only = true });
    try ro.dht.addStart(x.address);
    n.now = w.now;
    try n.run(3);
    const g = try ro.dht.getItem(target, "");
    _ = try n.wait(ro, g);
    try testing.expectEqualStrings(item.value, ro.dht.found(g).?.value);
}

test "nodes of this machine and its network are for those who allow them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    for ([_]bool{ false, true }) |allowed| for ([_][]const u8{ "10.0.0.1:1", "127.0.0.1:1", "192.168.1.1:1", "100.64.0.1:1", "[::1]:1", "[fd00::1]:1", "[2001:db8::1]:1" }) |text| {
        const a = at(text);
        var d: Dht = .init(testing.allocator, null, .{ .ip6 = a == .ip6, .local = allowed }, prng.random(), 0);
        defer d.deinit();
        var w: Wire = .{ .a = arena.allocator(), .d = &d };
        try d.addStart(a);
        try d.tick(w.sink(), 1);
        try testing.expectEqual(allowed, w.list.items.len != 0);
        w.list.clearRetainingCapacity();
        try testing.expectEqual(allowed, try w.give(a, "d1:ad2:id20:abcdefghij0123456789e1:q4:ping1:t2:aa1:y1:qe") != 0);
    };
    // Someone in the network does not send this node to its own machine.
    var d: Dht = .init(testing.allocator, null, .{ .local = true }, prng.random(), 0);
    defer d.deinit();
    var w: Wire = .{ .a = arena.allocator(), .d = &d };
    try d.addStart(local);
    try w.reply(local, "find_node", "abcdefghij0123456789", "5:nodes52:ABCDEFGHIJ0123456789\x7f\x00\x00\x01\x00\x09BBCDEFGHIJ0123456789\x0a\x00\x00\x05\x00\x09");
    const list = d.searches.items[0].list.items;
    try testing.expectEqual(2, list.len);
    for (list) |x| try testing.expect(x.node.address.ip4.bytes[0] == 10);
}

test "answers to a search are checked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(4);
    const nodes = [2]Address{ at("8.8.8.8:7"), at("9.9.9.9:7") };
    const ids = [2]dht.Id{ dht.idFor(nodes[0], prng.random()), dht.idFor(nodes[1], prng.random()) };
    const keys = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(3));
    const others = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(4));
    const with = struct {
        fn with(arena_: Allocator, s: dht.Signed, v: []const u8) ![]const u8 {
            return std.fmt.allocPrint(arena_, "1:k32:{s}3:seqi{d}e3:sig64:{s}1:v{s}", .{ &s.key, s.seq, &s.signature, v });
        }
    }.with;
    var forged = try dht.sign(keys, "", 9, "3:new");
    forged.seq = 10;
    const mine = dht.targetOf(&keys.public_key.toBytes(), "");
    const plain = dht.targetOfValue("3:abc");
    const Case = struct { target: dht.Id, answers: [2][]const u8, found: ?[]const u8 };
    for ([_]Case{
        .{ .target = plain, .answers = .{ "1:v3:abd", "1:v3:abc" }, .found = "3:abc" },
        .{ .target = plain, .answers = .{ "1:v3:abd", "" }, .found = null },
        .{ .target = mine, .answers = .{ try with(a, try dht.sign(keys, "", 9, "3:new"), "3:new"), try with(a, try dht.sign(keys, "", 4, "3:old"), "3:old") }, .found = "3:new" },
        .{ .target = mine, .answers = .{ try with(a, try dht.sign(keys, "", 4, "3:old"), "3:old"), try with(a, try dht.sign(keys, "", 9, "3:new"), "3:new") }, .found = "3:new" },
        .{ .target = mine, .answers = .{ try with(a, try dht.sign(others, "", 9, "3:new"), "3:new"), "" }, .found = null },
        .{ .target = mine, .answers = .{ try with(a, forged, "3:new"), "" }, .found = null },
        .{ .target = mine, .answers = .{ "1:v3:abc", "" }, .found = null },
    }) |x| {
        var d: Dht = .init(testing.allocator, null, .{}, prng.random(), 0);
        defer d.deinit();
        var w: Wire = .{ .a = a, .d = &d };
        for (nodes) |y| try d.addStart(y);
        for (nodes, &ids) |y, *id| try w.reply(y, "find_node", id, "");
        try testing.expectEqual(2, d.nodeCount());
        const number = try d.getItem(x.target, "");
        for (nodes, &ids, x.answers) |y, *id, more| try w.reply(y, "3:get", id, more);
        if (x.found) |v| try testing.expectEqualStrings(v, d.found(number).?.value) else try testing.expect(d.found(number) == null);
    }

    // Peers in this network are not named from outside, though allowed here. Wrong identities stay out.
    var d: Dht = .init(testing.allocator, null, .{ .local = true }, prng.random(), 0);
    defer d.deinit();
    var w: Wire = .{ .a = a, .d = &d };
    try d.addStart(nodes[0]);
    try w.reply(nodes[0], "find_node", &ids[0], "");
    try d.addStart(nodes[1]);
    d.started_at = null;
    try w.reply(nodes[1], "find_node", "abcdefghij0123456789", "");
    try testing.expectEqual(1, d.nodeCount());
    _ = try d.findPeers(@splat(1), null);
    try w.reply(nodes[0], "get_peers", &ids[0], "6:valuesl6:\x0a\x00\x00\x01\x00\x096:\x01\x01\x01\x01\x00\x09e");
    try testing.expect(bt.address.eql(d.nextEvent().?.peer.address, at("1.1.1.1:9")));
    try testing.expect(d.nextEvent().? == .done);
}

test "announcements have limits, for all and for each host" {
    var prng: std.Random.DefaultPrng = .init(4);
    var d: Dht = .init(testing.allocator, null, .{ .max_torrents = 40, .max_peers = 20 }, prng.random(), 0);
    defer d.deinit();
    var kept: usize = 0;
    for (0..40) |i| kept += @intFromBool(try d.keepPeer(&@as(dht.Id, @splat(@intCast(i))), at("8.8.8.8:7"), 0));
    try testing.expectEqual(10, kept);
    for (0..100) |i| kept += @intFromBool(try d.keepPeer(&@as(dht.Id, @splat(@intCast(100 + i))), host(i, false), 0));
    try testing.expectEqual(40, kept);
    try testing.expectEqual(40, d.torrents.count());
    // One host with many ports, then many hosts, then one that is there already.
    kept = 0;
    for (0..20) |i| kept += @intFromBool(try d.keepPeer(&@splat(0), bt.address.withPort(at("8.8.4.4:7"), @intCast(i + 1)), 0));
    try testing.expectEqual(8, kept);
    for (0..40) |i| kept += @intFromBool(try d.keepPeer(&@splat(0), host(i, false), 0));
    try testing.expectEqual(19, kept);
    try testing.expectEqual(20, d.torrents.get(@splat(0)).?.peers.items.len);
    try testing.expect(try d.keepPeer(&@splat(0), at("8.8.8.8:7"), 0));
}

test "who is in the table" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(4);
    const Known = struct {
        fn at(d: *Dht, a: Address) bool {
            for (&d.buckets) |*b| for (b.list[0..b.len]) |*c| if (bt.address.eql(c.node.address, a)) return true;
            return false;
        }
    };
    // The same identity or the same host again: the first one stays.
    for ([_]struct { Address, Address, bool }{ .{ at("10.0.0.1:7"), at("10.0.0.2:7"), true }, .{ at("8.8.8.8:7"), at("8.8.8.8:8"), false } }) |x| {
        var d: Dht = .init(testing.allocator, null, .{ .local = true }, prng.random(), 0);
        defer d.deinit();
        var w: Wire = .{ .a = arena.allocator(), .d = &d };
        try d.addStart(x[0]);
        try d.addStart(x[1]);
        const first = dht.idFor(x[0], prng.random());
        try w.reply(x[0], "find_node", &first, "");
        try w.reply(x[1], "find_node", &if (x[2]) first else dht.idFor(x[1], prng.random()), "");
        try testing.expectEqual(1, d.nodeCount());
        try testing.expect(Known.at(&d, x[0]));
    }
    // Questions end. One that did not answer once is asked again, and is then as good as before.
    const nodes = [2]Address{ at("8.8.8.8:7"), at("9.9.9.9:7") };
    const ids = [2]dht.Id{ dht.idFor(nodes[0], prng.random()), dht.idFor(nodes[1], prng.random()) };
    var d: Dht = .init(testing.allocator, null, .{}, prng.random(), 0);
    defer d.deinit();
    var w: Wire = .{ .a = arena.allocator(), .d = &d };
    for (nodes) |a| try d.addStart(a);
    for (nodes, &ids) |a, *id| try w.reply(a, "find_node", id, "");
    _ = try d.findPeers(@splat(1), null);
    try w.reply(nodes[0], "get_peers", &ids[0], "");
    // The first one answers everything else too, the second nothing.
    while (for (d.queries.items) |*q| {
        if (bt.address.eql(q.to, nodes[0])) break q.tid;
    } else null) |tid| try d.receive(nodes[0], try std.fmt.allocPrint(w.a, "d1:rd2:id20:{s}e1:t4:{s}1:y1:re", .{ &ids[0], &tid }), w.sink(), w.now);
    w.now += 3000;
    w.list.clearRetainingCapacity();
    try d.tick(w.sink(), w.now);
    for (d.queries.items) |*q| try testing.expect(q.at == w.now);
    try testing.expect(d.nextEvent().?.done.answered == 1);
    var near: [8]dht.Node = undefined;
    try testing.expectEqual(1, d.nearest(&d.id, &near).len);
    try w.reply(nodes[1], "4:ping", &ids[1], "");
    try testing.expectEqual(2, d.nearest(&d.id, &near).len);
}

test "one party has one voice and one share, however many addresses of IPv6 it has" {
    var prng: std.Random.DefaultPrng = .init(3);
    var d: Dht = .init(testing.allocator, null, .{ .ip6 = true, .max_torrents = 40 }, prng.random(), 0);
    defer d.deinit();
    var stored: usize = 0;
    for (0..40) |i| {
        var b: [16]u8 = .{ 0x26, 0, 1, 2, 3, 4, 5, 6, 0, 0, 0, 0, 0, 0, 0, @intCast(i) };
        var hash: [20]u8 = @splat(@intCast(i));
        stored += @intFromBool(try d.keepPeer(&hash, .{ .ip6 = .{ .bytes = b, .port = 7 } }, 1));
        // From elsewhere there is room.
        b[7] = @intCast(100 + i);
        hash[0] ^= 0xff;
        if (i < 5) try testing.expect(try d.keepPeer(&hash, .{ .ip6 = .{ .bytes = b, .port = 7 } }, 1));
    }
    try testing.expectEqual(10, stored);
    const a = bt.address.parse;
    try testing.expect(bt.address.sameParty(a("1.2.3.4:5").?, a("1.2.3.4:6").?));
    try testing.expect(!bt.address.sameParty(a("1.2.3.4:5").?, a("1.2.3.5:5").?));
    try testing.expect(bt.address.sameParty(a("[2600:1:2:3::1]:5").?, a("[2600:1:2:3:4::]:6").?));
    try testing.expect(!bt.address.sameParty(a("[2600:1:2:3::1]:5").?, a("[2600:1:2:4::1]:5").?));
    // In a network of one's own each machine is its own.
    try testing.expect(!bt.address.sameParty(a("[fd00::1]:5").?, a("[fd00::2]:5").?));
}
