//! Swarms that talk to each other through memory, in pieces of any size, with a clock of their
//! own. That the bytes mean the same to others is tested against libtorrent (tools/interop.py).

const std = @import("std");
const bt = @import("zig_bittorrent");
const config = @import("config");
const os = @import("os.zig");
const wire = bt.wire;
const merkle = bt.merkle;
const Swarm = bt.swarm.Swarm;
const PeerId = bt.swarm.PeerId;
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Bits = std.DynamicBitSetUnmanaged;

const Torrent = struct {
    bytes: []const u8,
    /// Piece by piece, each in room for a whole one.
    data: []u8,

    fn parse(t: *const Torrent, a: Allocator) !bt.Metainfo {
        return bt.metainfo.parse(a, t.bytes);
    }
};

const Shape = struct {
    lengths: []const u64 = &.{ 200_000, 5, 0, 70_000 },
    format: bt.create.Format = .v2,
    piece_length: u32 = 32768,
    private: bool = false,
};

fn torrent(a: Allocator, shape: Shape) !Torrent {
    var prng: std.Random.DefaultPrng = .init(7);
    const inputs = try a.alloc(bt.create.Input, shape.lengths.len);
    for (inputs, shape.lengths, 0..) |*in, n, i| in.* = .{ .path = try std.fmt.allocPrint(a, "f{d:0>3}", .{i}), .length = n };
    var c = try bt.create.Creator.init(a, inputs, .{ .name = "t", .format = shape.format, .piece_length = shape.piece_length, .private = shape.private });
    var all: std.ArrayList([]u8) = .empty;
    for (inputs) |in| {
        const bytes = try a.alloc(u8, @intCast(in.length));
        prng.random().bytes(bytes);
        try all.append(a, bytes);
        try c.write(bytes);
        try c.endFile();
    }
    var w: std.Io.Writer.Allocating = .init(a);
    try c.finish(&w.writer);
    const m = try bt.metainfo.parse(a, w.written());
    const data = try a.alloc(u8, @as(usize, m.piece_count) * m.piece_length);
    @memset(data, 0);
    for (0..m.piece_count) |i| {
        const piece: u32 = @intCast(i);
        var at = i * m.piece_length;
        var it = m.extents(piece, 0, m.pieceLength(piece));
        while (it.next()) |x| {
            const f = &m.files[x.file];
            if (!f.padding) {
                const n = try std.fmt.parseInt(usize, f.path[f.path.len - 3 ..], 10);
                @memcpy(data[at..][0..x.length], all.items[n][@intCast(x.offset)..][0..x.length]);
            }
            at += x.length;
        }
    }
    return .{ .bytes = w.written(), .data = data };
}

const Node = struct {
    net: *Net,
    index: u8,
    swarm: Swarm,
    store: []u8,
    have: Bits = .{},
    complete: bool = false,
    metadata: bool = false,
    failed: bool = false,
    writes: u32 = 0,
    write_fails: bool = false,
    read_fails: bool = false,
    found: std.ArrayList(bt.address.Address) = .empty,
    nodes: std.ArrayList(bt.address.Address) = .empty,
    closed: [std.enums.values(bt.swarm.Reason).len]u32 = @splat(0),
    public: bool = false,

    fn storage(n: *Node) bt.swarm.Storage {
        return .{ .ctx = n, .readFn = read, .writeFn = write };
    }
    fn read(ctx: *anyopaque, piece: u32, begin: u32, out: []u8) error{StorageFailed}!void {
        const n: *Node = @ptrCast(@alignCast(ctx));
        if (n.read_fails) return error.StorageFailed;
        // Only what has been checked is ever read.
        std.debug.assert(n.swarm.have.isSet(piece));
        @memcpy(out, n.store[@as(usize, piece) * n.swarm.m.?.piece_length + begin ..][0..out.len]);
    }
    fn write(ctx: *anyopaque, piece: u32, data: []const u8) error{StorageFailed}!void {
        const n: *Node = @ptrCast(@alignCast(ctx));
        if (n.write_fails) return error.StorageFailed;
        n.writes += 1;
        const at = @as(usize, piece) * n.swarm.m.?.piece_length;
        // Nothing is stored that is not the torrent's.
        std.debug.assert(std.mem.eql(u8, data, n.net.t.data[at..][0..data.len]));
        @memcpy(n.store[at..][0..data.len], data);
    }
    fn start(n: *Node, full: bool) !void {
        const m = &n.swarm.m.?;
        var have: Bits = if (full) try .initFull(testing.allocator, m.piece_count) else try .initEmpty(testing.allocator, m.piece_count);
        defer have.deinit(testing.allocator);
        try n.swarm.start(n.storage(), &have, n.net.now);
    }
    fn where(n: *const Node) bt.address.Address {
        return .{ .ip4 = .{ .bytes = .{ if (n.public) 8 else 10, 0, 0, n.index + 1 }, .port = 7000 } };
    }
};

const Link = struct {
    ends: [2]u8,
    ids: [2]PeerId,
    /// Bytes that have left one end and not reached the other.
    air: [2]std.ArrayList(u8) = @splat(.empty),
    ending: [2]bool = @splat(false),
    open: bool = true,
};

const Net = struct {
    a: Allocator,
    t: *const Torrent,
    prng: std.Random.DefaultPrng,
    now: u64 = 1_000_000,
    nodes: [8]*Node = undefined,
    count: u8 = 0,
    links: std.ArrayList(Link) = .empty,
    /// Damages what a node sends; one block in so many.
    liar: ?u8 = null,
    lies: u32 = 0,
    /// Largest number of bytes moved in one go.
    chunk: usize = 40_000,

    fn init(a: Allocator, t: *const Torrent, seed: u64) Net {
        return .{ .a = a, .t = t, .prng = .init(seed) };
    }
    fn deinit(net: *Net) void {
        for (net.nodes[0..net.count]) |n| n.swarm.deinit();
    }

    const Kind = enum { seed, leech, magnet };
    fn add(net: *Net, kind: Kind, options: struct { pex: bool = true, slots: u32 = 8, magnet: enum { both, v1, v2 } = .both, no_layers: bool = false, dht_port: u16 = 0 }) !*Node {
        const n = try net.a.create(Node);
        const store = try net.a.alloc(u8, net.t.data.len);
        if (kind == .seed) @memcpy(store, net.t.data) else @memset(store, 0);
        var id: [20]u8 = undefined;
        net.prng.random().bytes(&id);
        var m = try net.t.parse(net.a);
        const o: bt.swarm.Options = .{ .peer_id = id, .listen_port = 7000, .max_peers = 16, .upload_slots = options.slots, .peer_exchange = options.pex, .dht_port = options.dht_port, .piece_memory = 1 << 20 };
        if (options.no_layers) m = blk: {
            var bare = try bt.metainfo.parseInfo(net.a, m.info);
            bare.trackers = m.trackers;
            break :blk bare;
        };
        n.* = .{ .net = net, .index = net.count, .store = store, .swarm = try .init(testing.allocator, if (kind == .magnet) .{ .hashes = .{
            .v1 = if (options.magnet != .v2) m.v1 else null,
            .v2 = if (options.magnet != .v1) m.v2 else null,
        } } else .{ .metainfo = m }, o, net.prng.random()) };
        net.nodes[net.count] = n;
        net.count += 1;
        if (kind != .magnet) try n.start(kind == .seed);
        return n;
    }

    fn connect(net: *Net, from: *Node, to: *Node) !void {
        const a = try from.swarm.add(true, to.where(), net.now);
        var other = from.where();
        other.ip4.port = 40000;
        const b = try to.swarm.add(false, other, net.now);
        try net.links.append(net.a, .{ .ends = .{ from.index, to.index }, .ids = .{ a, b } });
    }

    fn cut(net: *Net, l: *Link) !void {
        if (!l.open) return;
        l.open = false;
        for (l.ends, l.ids) |e, id| try net.nodes[e].swarm.remove(id, net.now);
    }

    fn step(net: *Net) !void {
        const r = net.prng.random();
        for (net.links.items) |*l| {
            if (!l.open) continue;
            for (0..2) |side| {
                const from = net.nodes[l.ends[side]];
                const to = net.nodes[l.ends[1 - side]];
                const out = from.swarm.output(l.ids[side]);
                if (out.len != 0) {
                    const n = 1 + r.uintLessThan(usize, @min(out.len, net.chunk));
                    const at = l.air[side].items.len;
                    try l.air[side].appendSlice(net.a, out[0..n]);
                    if (net.liar == from.index and n > 600 and r.uintLessThan(u32, 4) == 0) {
                        // Far enough in to be data and not a length, with these seeds.
                        l.air[side].items[at + 300 + r.uintLessThan(usize, n - 600)] ^= 1;
                        net.lies += 1;
                    }
                    try from.swarm.sent(l.ids[side], n, net.now);
                }
                const air = &l.air[side];
                if (air.items.len != 0) {
                    const n = 1 + r.uintLessThan(usize, air.items.len);
                    try to.swarm.receive(l.ids[1 - side], air.items[0..n], net.now);
                    air.replaceRangeAssumeCapacity(0, n, &.{});
                }
            }
            for (0..2) |side| if (l.ending[side] and net.nodes[l.ends[side]].swarm.output(l.ids[side]).len == 0 and l.air[side].items.len == 0) {
                try net.cut(l);
                break;
            };
        }
        for (net.nodes[0..net.count]) |n| {
            try n.swarm.tick(net.now);
            while (n.swarm.nextEvent()) |e| switch (e) {
                .piece => {},
                .complete => n.complete = true,
                .metadata => {
                    n.metadata = true;
                    try n.start(false);
                },
                .failed => n.failed = true,
                .found => |a| try n.found.append(net.a, a),
                .dht_node => |a| try n.nodes.append(net.a, a),
                .close => |c| {
                    n.closed[@backingInt(c.reason)] += 1;
                    for (net.links.items) |*l| for (0..2) |side| {
                        if (l.open and l.ends[side] == n.index and l.ids[side] == c.peer) l.ending[side] = true;
                    };
                },
            };
        }
        net.now += 50;
    }

    fn run(net: *Net, steps: usize) !void {
        for (0..steps) |_| {
            try net.step();
            for (net.nodes[0..net.count]) |n| {
                if (!n.complete) break;
            } else return;
        }
    }

    fn expectAll(net: *Net) !void {
        for (net.nodes[0..net.count]) |n| {
            errdefer std.debug.print("node {d}: {d} of {any}\n", .{ n.index, n.swarm.have_count, if (n.swarm.m) |m| m.piece_count else null });
            try testing.expect(n.complete);
            try testing.expectEqual(0, n.swarm.left());
            try testing.expectEqualSlices(u8, net.t.data, n.store);
        }
    }

    fn open(net: *const Net) usize {
        var n: usize = 0;
        for (net.links.items) |*l| n += @intFromBool(l.open);
        return n;
    }
};

fn reason(n: *const Node, r: bt.swarm.Reason) u32 {
    return n.closed[@backingInt(r)];
}

test "one seed, three others, every version" {
    for ([_]bt.create.Format{ .v1, .v2, .hybrid }) |format| for (0..6) |seed| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .format = format });
        var net: Net = .init(arena.allocator(), &t, seed);
        defer net.deinit();
        if (seed % 2 == 1) net.chunk = 700;
        const s = try net.add(.seed, .{});
        for (0..3) |_| _ = try net.add(.leech, .{});
        // Two of them reach the seed only through the first.
        try net.connect(net.nodes[1], s);
        try net.connect(net.nodes[2], net.nodes[1]);
        try net.connect(net.nodes[1], net.nodes[3]);
        try net.run(20_000);
        try net.expectAll();
        try testing.expectEqual(3, net.open());
        for (net.nodes[1..4]) |n| try testing.expectEqual(n.swarm.m.?.piece_count, n.writes);
    };
}

test "from the hash alone: metadata, then piece layers, from peers" {
    const Case = struct { format: bt.create.Format, magnet: @FieldType(@typeInfo(@TypeOf(Net.add)).@"fn".param_types[2].?, "magnet") };
    for ([_]Case{
        .{ .format = .v1, .magnet = .v1 },
        .{ .format = .v2, .magnet = .v2 },
        .{ .format = .hybrid, .magnet = .both },
        .{ .format = .hybrid, .magnet = .v2 },
    }, 0..) |case, seed| {
        errdefer std.debug.print("case {d}\n", .{seed});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        // More than one request's worth of hashes, two files alike, one of a single piece.
        const t = try torrent(arena.allocator(), .{ .format = case.format, .piece_length = 16384, .lengths = &.{ 700 * 16384 + 1, 40_000, 3, 16384 } });
        var net: Net = .init(arena.allocator(), &t, seed);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const n = try net.add(.magnet, .{ .magnet = case.magnet });
        const after = try net.add(.magnet, .{ .magnet = case.magnet });
        try net.connect(n, s);
        try net.connect(after, n);
        try net.connect(after, s);
        try net.run(20_000);
        try testing.expect(n.metadata and after.metadata);
        try net.expectAll();
        // What was learned is enough to serve others.
        try testing.expect(n.swarm.m.?.layersComplete());
    }
}

test "a hybrid known by its version 1 hash is connected to again for its hashes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .format = .hybrid });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{});
    const n = try net.add(.magnet, .{ .magnet = .v1 });
    // The one that connects does not know that there is a version 2; the one that accepts does.
    try net.connect(n, s);
    try net.run(300);
    try testing.expect(n.metadata);
    if (!n.complete) {
        try testing.expectEqual(1, reason(n, .upgrade));
        try net.connect(n, s);
    }
    try net.run(5000);
    try net.expectAll();
}

test "a peer that sends wrong data is found out and left" {
    for (0..8) |seed| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .format = if (seed % 2 == 0) .v2 else .v1, .lengths = &.{3_000_000}, .piece_length = 65536 });
        var net: Net = .init(arena.allocator(), &t, seed);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const liar = try net.add(.seed, .{});
        const n = try net.add(.leech, .{});
        net.liar = liar.index;
        net.chunk = 1 << 20;
        try net.connect(n, liar);
        try net.connect(n, s);
        try net.run(20_000);
        try net.expectAll();
        try testing.expect(net.lies != 0);
        // The honest one stays, whoever is suspected on the way.
        try testing.expect(net.links.items[1].open);
        try testing.expect(!net.links.items[0].open);
        try testing.expectEqual(1, reason(n, .bad_data) + reason(n, .protocol_error));
    }
}

test "two that connect to each other at once keep one connection" {
    for (0..10) |seed| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{});
        var net: Net = .init(arena.allocator(), &t, seed);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const n = try net.add(.leech, .{});
        try net.connect(n, s);
        try net.connect(s, n);
        try net.run(5000);
        for (0..200) |_| try net.step();
        try testing.expectEqual(1, net.open());
        try net.expectAll();
    }
}

test "a connection to oneself, to another torrent, and a second one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{});
    var net: Net = .init(arena.allocator(), &t, 3);
    defer net.deinit();
    const s = try net.add(.seed, .{});
    const n = try net.add(.leech, .{});
    try net.connect(s, s);
    for (0..100) |_| try net.step();
    try testing.expectEqual(0, net.open());
    try testing.expect(reason(s, .duplicate) != 0);
    try net.connect(n, s);
    for (0..500) |_| try net.step();
    try net.connect(n, s);
    for (0..500) |_| try net.step();
    try testing.expectEqual(1, net.open());

    const id = try s.swarm.add(false, null, net.now);
    const h: wire.Handshake = .{ .reserved = .{}, .hash = @splat(9), .peer_id = @splat(1) };
    try s.swarm.receive(id, &h.encode(), net.now);
    try testing.expectEqual(bt.swarm.Reason.wrong_torrent, s.swarm.nextEvent().?.close.reason);
    // Someone unknown is told nothing.
    try testing.expectEqualStrings("", s.swarm.output(id));

    // Its own name, though nobody else here has it.
    const own = try s.swarm.add(false, null, net.now);
    const mirror: wire.Handshake = .{ .reserved = .{}, .hash = s.swarm.v2.?[0..20].*, .peer_id = s.swarm.options.peer_id };
    try s.swarm.receive(own, &mirror.encode(), net.now);
    try testing.expectEqual(bt.swarm.Reason.duplicate, s.swarm.nextEvent().?.close.reason);
}

test "peers are told about peers, and never those of a private torrent" {
    for ([_]bool{ false, true }) |private| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .private = private });
        var net: Net = .init(arena.allocator(), &t, 5);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const x = try net.add(.leech, .{});
        const y = try net.add(.leech, .{});
        try net.connect(x, s);
        try net.connect(y, s);
        for (0..3000) |_| try net.step();
        try net.expectAll();
        if (private) {
            try testing.expectEqual(0, x.found.items.len + y.found.items.len + s.found.items.len);
        } else {
            try testing.expect(x.found.items.len != 0);
            try testing.expect(bt.address.eql(x.found.items[0], y.where()));
            try testing.expect(bt.address.eql(y.found.items[0], x.where()));
        }
    }
}

test "a peer from outside names no address of our own network" {
    for ([_]struct { bool, bool, bool }{ .{ true, false, false }, .{ true, true, true }, .{ false, true, true }, .{ false, false, true } }) |case| {
        const teller_public, const named_public, const found = case;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{});
        var net: Net = .init(arena.allocator(), &t, 5);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const x = try net.add(.leech, .{});
        const y = try net.add(.leech, .{});
        s.public = teller_public;
        y.public = named_public;
        try net.connect(x, s);
        try net.connect(y, s);
        for (0..3000) |_| try net.step();
        try net.expectAll();
        try testing.expectEqual(found, x.found.items.len != 0);
    }
}

test "peers are told of the DHT node, and never those of a private torrent" {
    for ([_]bool{ false, true }) |private| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .private = private });
        var net: Net = .init(arena.allocator(), &t, 5);
        defer net.deinit();
        const s = try net.add(.seed, .{ .dht_port = 7001 });
        const x = try net.add(.leech, .{ .dht_port = 7002 });
        const y = try net.add(.leech, .{});
        try net.connect(x, s);
        try net.connect(y, s);
        for (0..1000) |_| try net.step();
        try testing.expectEqual(0, y.nodes.items.len);
        // The one that dialled knows an address to put the port on.
        try testing.expectEqual(@as(usize, if (private) 0 else 1), x.nodes.items.len);
        if (!private) try testing.expect(bt.address.eql(x.nodes.items[0], bt.address.withPort(s.where(), 7001)));
    }
}

test "storage that fails ends the exchange and says so" {
    for ([_]bool{ true, false }) |writing| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{});
        var net: Net = .init(arena.allocator(), &t, 5);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const n = try net.add(.leech, .{});
        n.write_fails = writing;
        s.read_fails = !writing;
        try net.connect(n, s);
        for (0..1000) |_| try net.step();
        try testing.expect(!n.complete);
        try testing.expectEqual(writing, n.failed);
        try testing.expectEqual(!writing, s.failed);
    }
}

/// One swarm and a peer whose messages the test writes.
const Raw = struct {
    net: *Net,
    n: *Node,
    id: PeerId,

    fn init(net: *Net, n: *Node, reserved: wire.Reserved, v2: bool) !Raw {
        const id = try n.swarm.add(false, null, net.now);
        const m = &n.swarm.m.?;
        const h: wire.Handshake = .{ .reserved = reserved, .hash = if (v2) m.v2.?[0..20].* else m.v1.?, .peer_id = @splat('r') };
        try n.swarm.receive(id, &h.encode(), net.now);
        return .{ .net = net, .n = n, .id = id };
    }
    fn send(r: *const Raw, m: wire.Message) !void {
        const h = wire.encode(m);
        try r.n.swarm.receive(r.id, h.slice(), r.net.now);
        switch (m) {
            .piece => |x| try r.n.swarm.receive(r.id, x.data, r.net.now),
            .bitfield => |x| try r.n.swarm.receive(r.id, x, r.net.now),
            .extended => |x| try r.n.swarm.receive(r.id, x.payload, r.net.now),
            else => {},
        }
    }
    /// The next message with this tag, everything before it dropped.
    fn expect(r: *const Raw, tag: std.meta.Tag(wire.Message)) !wire.Message {
        while (true) {
            const out = r.n.swarm.output(r.id);
            const skip: usize = if (out.len >= 68 and out[0] == 19 and out[1] == 'B') 68 else 0;
            const d = try wire.decode(out[skip..], 1 << 24) orelse return error.NoSuchMessage;
            // Kept, for the output is overwritten.
            var m = d.message;
            switch (m) {
                .piece => |*x| x.data = try r.net.a.dupe(u8, x.data),
                .hashes => |*x| x.hashes = try r.net.a.dupe(u8, x.hashes),
                .extended => |*x| x.payload = try r.net.a.dupe(u8, x.payload),
                .bitfield => |*x| x.* = try r.net.a.dupe(u8, x.*),
                else => {},
            }
            try r.n.swarm.sent(r.id, skip + d.len, r.net.now);
            if (m == tag) return m;
        }
    }
    /// What it wants to have, without what it has taken back; that is refused, as BEP 6 asks.
    fn wanted(r: *const Raw) ![]wire.Block {
        var list: std.ArrayList(wire.Block) = .empty;
        var back: std.ArrayList(wire.Block) = .empty;
        defer for (back.items) |b| r.send(.{ .reject = b }) catch {};
        while (true) {
            const out = r.n.swarm.output(r.id);
            const skip: usize = if (out.len >= 68 and out[0] == 19 and out[1] == 'B') 68 else 0;
            const d = try wire.decode(out[skip..], 1 << 24) orelse return list.items;
            switch (d.message) {
                .request => |b| try list.append(r.net.a, b),
                .cancel => |b| {
                    try back.append(r.net.a, b);
                    for (list.items, 0..) |x, i| if (x.eql(b)) {
                        _ = list.orderedRemove(i);
                        break;
                    };
                },
                else => {},
            }
            try r.n.swarm.sent(r.id, skip + d.len, r.net.now);
        }
    }
    fn closed(r: *const Raw) ?bt.swarm.Reason {
        while (r.n.swarm.nextEvent()) |e| if (e == .close) return e.close.reason;
        return null;
    }
};

test "what breaks the protocol ends the connection" {
    const fast: wire.Reserved = .{ .fast = true, .extensions = true };
    const block: wire.Block = .{ .piece = 0, .begin = 0, .length = 16384 };
    const root: merkle.Hash = @splat(1);
    const Case = struct { ?bt.swarm.Reason, wire.Reserved, []const wire.Message };
    for ([_]Case{
        .{ null, fast, &.{ .have_none, .interested, .{ .request = block }, .{ .have = 0 } } },
        .{ .protocol_error, .{}, &.{.have_all} },
        .{ .protocol_error, .{}, &.{.have_none} },
        .{ .protocol_error, .{}, &.{.{ .extended = .{ .id = 0, .payload = "de" } }} },
        .{ .protocol_error, fast, &.{ .interested, .have_all } },
        .{ .protocol_error, fast, &.{ .have_none, .{ .bitfield = "\xff\x80" } } },
        .{ .protocol_error, fast, &.{.{ .bitfield = "\xff" }} },
        .{ .protocol_error, fast, &.{.{ .bitfield = "\xff\xff\xff" }} },
        // Bits behind the last piece.
        .{ .protocol_error, fast, &.{.{ .bitfield = "\xff\xff" }} },
        .{ .protocol_error, fast, &.{.{ .have = 11 }} },
        .{ .protocol_error, fast, &.{.{ .have = 0xffffffff }} },
        .{ .protocol_error, fast, &.{.{ .reject = block }} },
        .{ .protocol_error, fast, &.{.{ .piece = .{ .piece = 0, .begin = 0, .data = "x" } }} },
        .{ .protocol_error, fast, &.{.{ .request = .{ .piece = 11, .begin = 0, .length = 1 } }} },
        .{ .protocol_error, fast, &.{.{ .request = .{ .piece = 0, .begin = 32768, .length = 1 } }} },
        .{ .protocol_error, fast, &.{.{ .request = .{ .piece = 0, .begin = 32767, .length = 2 } }} },
        .{ .protocol_error, fast, &.{.{ .request = .{ .piece = 0, .begin = 0xffffffff, .length = 16384 } }} },
        .{ .protocol_error, fast, &.{.{ .extended = .{ .id = 0, .payload = "i1e" } }} },
        .{ .protocol_error, fast, &.{.{ .extended = .{ .id = 0, .payload = "d1:md6:ut_pexi256eee" } }} },
        .{ .protocol_error, fast, &.{.{ .extended = .{ .id = 1, .payload = "de" } }} },
        .{ .protocol_error, fast, &.{.{ .extended = .{ .id = 2, .payload = "d5:added5:aaaaae" } }} },
        .{ .protocol_error, fast, &.{ .{ .extended = .{ .id = 2, .payload = "de" } }, .{ .extended = .{ .id = 2, .payload = "de" } } } },
        .{ .protocol_error, fast, &.{.{ .hash_reject = .{ .root = root, .base = 1, .index = 0, .length = 2, .proof_layers = 0 } }} },
        // Not over version 1.
        .{ .protocol_error, fast, &.{.{ .hash_request = .{ .root = root, .base = 1, .index = 0, .length = 2, .proof_layers = 0 } }} },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .format = .hybrid });
        var net: Net = .init(arena.allocator(), &t, i);
        defer net.deinit();
        const n = try net.add(.leech, .{});
        try testing.expectEqual(11, n.swarm.m.?.piece_count);
        const raw: Raw = try .init(&net, n, case[1], false);
        for (case[2]) |m| {
            try testing.expectEqual(null, raw.closed());
            try raw.send(m);
        }
        try testing.expectEqual(case[0], raw.closed());
    }
}

test "blocks are served as asked, and only to those whose turn it is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .format = .hybrid });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{});
    const raw: Raw = try .init(&net, s, .{ .fast = true }, false);
    const b: wire.Block = .{ .piece = 6, .begin = 0, .length = 3392 };
    try raw.send(.{ .request = b });
    try testing.expectEqual(b, (try raw.expect(.reject)).reject);
    try raw.send(.interested);
    _ = try raw.expect(.unchoke);
    try raw.send(.{ .request = b });
    try testing.expectEqualSlices(u8, t.data[6 * 32768 ..][0..3392], (try raw.expect(.piece)).piece.data);
    // Version 1 knows the padding as part of the piece.
    try raw.send(.{ .request = .{ .piece = 6, .begin = 0, .length = 16384 } });
    const got = (try raw.expect(.piece)).piece.data;
    try testing.expectEqualSlices(u8, t.data[6 * 32768 ..][0..3392], got[0..3392]);
    try testing.expect(std.mem.allEqual(u8, got[3392..], 0));
    try testing.expectEqual(null, raw.closed());
}

test "no more are served than there are slots, whatever they say about their interest" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{});
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{ .slots = 1 });
    var raws: [2]Raw = undefined;
    for (&raws, 1..) |*raw, i| {
        const id = try s.swarm.add(false, null, net.now);
        const h: wire.Handshake = .{ .reserved = .{ .fast = true }, .hash = s.swarm.v2.?[0..20].*, .peer_id = @splat(@intCast(i)) };
        try s.swarm.receive(id, &h.encode(), net.now);
        raw.* = .{ .net = &net, .n = s, .id = id };
    }
    try raws[0].send(.interested);
    _ = try raws[0].expect(.unchoke);
    try raws[1].send(.interested);
    try testing.expectError(error.NoSuchMessage, raws[1].expect(.unchoke));
    try raws[0].send(.not_interested);
    _ = try raws[0].expect(.choke);
    try raws[1].send(.not_interested);
    try raws[1].send(.interested);
    _ = try raws[1].expect(.unchoke);
    // And what the first asks for is not for it any more.
    const b: wire.Block = .{ .piece = 0, .begin = 0, .length = 100 };
    try raws[0].send(.{ .request = b });
    _ = try raws[0].expect(.reject);
}

test "who does not read what it asked for gives its slot to one who does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{});
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{ .slots = 2 });
    var raws: [12]Raw = undefined;
    const b: wire.Block = .{ .piece = 0, .begin = 0, .length = 16384 };
    // The last one reads.
    const reader = raws.len - 1;
    for (&raws, 1..) |*raw, i| {
        const id = try s.swarm.add(false, null, net.now);
        const h: wire.Handshake = .{ .reserved = .{ .fast = true }, .hash = s.swarm.v2.?[0..20].*, .peer_id = @splat(@intCast(i)) };
        try s.swarm.receive(id, &h.encode(), net.now);
        raw.* = .{ .net = &net, .n = s, .id = id };
        try raw.send(.interested);
    }
    for (0..2) |i| _ = try raws[i].expect(.unchoke);
    var turns: usize = 0;
    var got: usize = 0;
    for (0..60) |_| {
        net.now += 1000;
        try s.swarm.tick(net.now);
        for (&raws, 0..) |*raw, i| {
            if (i != reader) {
                // One request at a time, so that none is over a limit.
                if (s.swarm.output(raw.id).len < 20_000) try raw.send(.{ .request = b });
                continue;
            }
            if (raw.expect(.unchoke)) |_| {
                turns += 1;
            } else |_| {}
            if (turns == 0) continue;
            try raw.send(.{ .request = b });
            if (raw.expect(.piece)) |_| {
                got += 1;
            } else |_| {}
        }
    }
    // It is there at the latest when the others have had their five seconds, and then stays.
    try testing.expectEqual(1, turns);
    try testing.expect(got >= 20);
}

test "a slot is lost by not reading, not by reading slowly, and comes back with reading" {
    for ([_]bool{ true, false }) |slowly| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{});
        var net: Net = .init(arena.allocator(), &t, 1);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const raw: Raw = try .init(&net, s, .{ .fast = true }, true);
        try raw.send(.interested);
        _ = try raw.expect(.unchoke);
        for (0..3) |i| try raw.send(.{ .request = .{ .piece = @intCast(i), .begin = 0, .length = 16384 } });
        var turns = [2]usize{ 0, 0 };
        for (0..25) |_| {
            net.now += 1000;
            try s.swarm.tick(net.now);
            // Too little for the end of what waits to be reached.
            if (slowly) try s.swarm.sent(raw.id, 1000, net.now);
        }
        if (slowly) {
            // The rest of the pieces, and nothing behind them.
            try testing.expectEqual(3 * (16384 + 13) - 25_000, s.swarm.output(raw.id).len);
            continue;
        }
        while (raw.n.swarm.output(raw.id).len != 0) {
            const d = (try wire.decode(s.swarm.output(raw.id), 1 << 24)).?;
            turns[0] += @intFromBool(d.message == .choke);
            turns[1] += @intFromBool(d.message == .unchoke);
            try s.swarm.sent(raw.id, d.len, net.now);
        }
        try testing.expectEqual([2]usize{ 1, 0 }, turns);
        net.now += 1000;
        try s.swarm.tick(net.now);
        _ = try raw.expect(.unchoke);
    }
}

test "a host with many connections leaves a slot to another" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{});
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{ .slots = 2 });
    var raws: [6]Raw = undefined;
    // The last one is from elsewhere.
    for (&raws, 1..) |*raw, i| {
        const id = try s.swarm.add(false, .{ .ip4 = .{ .bytes = .{ 30, 0, 0, if (i == raws.len) 2 else 1 }, .port = @intCast(i) } }, net.now);
        const h: wire.Handshake = .{ .reserved = .{ .fast = true }, .hash = s.swarm.v2.?[0..20].*, .peer_id = @splat(@intCast(i)) };
        try s.swarm.receive(id, &h.encode(), net.now);
        raw.* = .{ .net = &net, .n = s, .id = id };
        net.now += 1;
        try raw.send(.interested);
    }
    for (0..2) |i| _ = try raws[i].expect(.unchoke);
    // A slot is free, and the others of the first host have waited longer, or ask just then.
    try raws[0].send(.not_interested);
    try raws[0].send(.interested);
    _ = try raws[5].expect(.unchoke);
    for (raws[2..5]) |*raw| try testing.expectError(error.NoSuchMessage, raw.expect(.unchoke));
}

/// An info dictionary of version 2 whose hashes are made up.
fn madeUp(a: Allocator, files: usize, length: u64) !bt.Metainfo {
    var w: std.Io.Writer.Allocating = .init(a);
    try w.writer.writeAll("d9:file treed");
    for (0..files) |i| try w.writer.print("8:{d:0>8}d0:d6:lengthi{d}e11:pieces root32:{d:0>32}ee", .{ i, length, i });
    try w.writer.writeAll("e12:meta versioni2e4:name1:t12:piece lengthi16384ee");
    return bt.metainfo.parseInfo(a, w.written());
}

test "small messages are cheap with many pieces or files whose hashes are not known" {
    const Nothing = struct {
        fn read(_: *anyopaque, _: u32, _: u32, _: []u8) error{StorageFailed}!void {
            return error.StorageFailed;
        }
        fn write(_: *anyopaque, _: u32, _: []const u8) error{StorageFailed}!void {
            return error.StorageFailed;
        }
    };
    for ([_]usize{ 1, 100_000 }, [_]u64{ 1 << 35, 40_000 }) |files, length| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const m = try madeUp(arena.allocator(), files, length);
        var prng: std.Random.DefaultPrng = .init(1);
        var s: Swarm = try .init(testing.allocator, .{ .metainfo = m }, .{ .peer_id = @splat('a') }, prng.random());
        defer s.deinit();
        const have: Bits = try .initEmpty(arena.allocator(), m.piece_count);
        var nothing: u8 = 0;
        try s.start(.{ .ctx = &nothing, .readFn = Nothing.read, .writeFn = Nothing.write }, &have, 1000);
        // The first has everything. Of the others, who have the last piece alone, one is asked for
        // its hash, and the other has nothing that could be asked for.
        for (0..3) |i| {
            const id = try s.add(false, null, 1000);
            const h: wire.Handshake = .{ .reserved = .{ .fast = true }, .hash = m.v2.?[0..20].*, .peer_id = @splat(@intCast(i)) };
            try s.receive(id, &h.encode(), 1000);
            const what: wire.Message = if (i == 0) .have_all else .{ .have = m.piece_count - 1 };
            // This costs once, a few hundred times what follows.
            for ([_]wire.Message{ what, .unchoke }) |x| try s.receive(id, wire.encode(x).slice(), 1000);
            const begin = os.micros();
            const times = 1000;
            for (0..times) |_| try s.receive(id, wire.encode(.keep_alive).slice(), 1000);
            const each = (os.micros() - begin) / times;
            errdefer std.debug.print("{d} files, peer {d}: {d} us each\n", .{ files, i, each });
            // Looking at each piece or file takes many times as long in this build.
            try testing.expect(each < 2000);
        }
    }
}

test "hashes are served that prove themselves, at every layer" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .lengths = &.{ 13 * 65536 + 20_000, 65536, 40_000, 9 }, .piece_length = 65536 });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{});
    const raw: Raw = try .init(&net, s, .{ .fast = true }, true);
    try raw.send(.interested);
    _ = try raw.expect(.unchoke);
    var served: u32 = 0;
    for (s.swarm.m.?.files) |f| {
        const height = merkle.layersAbove(merkle.blockCount(f.length));
        for ([_]u32{ 0, 2 }) |base| for (1..7) |bits| {
            const length = @as(u32, 1) << @intCast(bits);
            var index: u32 = 0;
            while (index < 64) : (index += length) for (0..7) |proof| {
                const r: wire.HashRange = .{ .root = f.root.?, .base = base, .index = index, .length = length, .proof_layers = @intCast(proof) };
                try raw.send(.{ .hash_request = r });
                const possible = base + bits <= height and index < @as(u64, 1) << @intCast(height -| base) and base + proof < height and
                    (base == 0 or f.length > 65536);
                if (!possible) {
                    _ = try raw.expect(.hash_reject);
                    continue;
                }
                const h = (try raw.expect(.hashes)).hashes;
                try testing.expect(h.range.eql(&r));
                served += 1;
                // Enough layers to reach the root.
                if (base + proof + 1 == height and proof + 1 >= bits) {
                    const top = merkle.rootOfLayer(h.hashes[0 .. length * 32], base);
                    try testing.expect(merkle.proves(top, index / length, h.hashes[length * 32 ..], &f.root.?));
                }
            };
        };
    }
    try testing.expect(served > 100);
    try testing.expectEqual(null, raw.closed());
}

test "wrong hashes are not believed" {
    for (0..4) |how| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .lengths = &.{700 * 16384}, .piece_length = 16384 });
        var net: Net = .init(arena.allocator(), &t, 1);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const n = try net.add(.leech, .{ .no_layers = true });
        const ask: Raw = try .init(&net, n, .{ .fast = true }, true);
        const answer: Raw = try .init(&net, s, .{ .fast = true }, true);
        try ask.send(.have_all);
        var r = (try ask.expect(.hash_request)).hash_request;
        // Right ones, but not those that were asked for.
        if (how == 3) r.index = 512;
        try answer.send(.{ .hash_request = r });
        const good = (try answer.expect(.hashes)).hashes;
        const bytes = try arena.allocator().dupe(u8, good.hashes);
        if (how == 1) bytes[40] ^= 1;
        if (how == 2) bytes[bytes.len - 1] ^= 1;
        const h = wire.encode(.{ .hashes = .{ .range = r, .hashes = bytes } });
        try n.swarm.receive(ask.id, h.slice(), net.now);
        try n.swarm.receive(ask.id, bytes, net.now);
        if (how == 0) {
            const next = (try ask.expect(.hash_request)).hash_request;
            try testing.expectEqual(512, next.index);
            try testing.expectEqual(null, ask.closed());
        } else try testing.expectEqual(@as(bt.swarm.Reason, if (how == 3) .protocol_error else .bad_data), ask.closed());
    }
}

test "a peer that reads nothing cannot fill the memory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .lengths = &.{3_000_000} });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{});
    const b: wire.Block = .{ .piece = 0, .begin = 0, .length = 16384 };
    const m = &s.swarm.m.?;
    const hashes: wire.HashRange = .{ .root = m.files[0].root.?, .base = 1, .index = 0, .length = 64, .proof_layers = 6 };
    const floods = [_][]const wire.Message{
        &.{.{ .request = b }},
        &.{.{ .hash_request = hashes }},
        &.{.{ .extended = .{ .id = 1, .payload = "d8:msg_typei0e5:piecei0ee" } }},
        // The first is answered at the end of the bytes it came with, and here it is taken back before.
        &.{ .{ .request = b }, .{ .cancel = b } },
        &.{ .interested, .not_interested },
    };
    for (floods, 0..) |flood, i| for ([_]bool{ false, true }) |interested| {
        const raw: Raw = try .init(&net, s, .{ .fast = true, .extensions = true }, true);
        try raw.send(.{ .extended = .{ .id = 0, .payload = "d1:md11:ut_metadatai1eee" } });
        if (interested) try raw.send(.interested);
        for (0..200_000) |_| {
            var bytes: [200]u8 = undefined;
            var w: std.Io.Writer = .fixed(&bytes);
            for (flood) |x| {
                try w.writeAll(wire.encode(x).slice());
                if (x == .extended) try w.writeAll(x.extended.payload);
            }
            try s.swarm.receive(raw.id, w.buffered(), net.now);
            try testing.expect(s.swarm.output(raw.id).len < 3 << 20);
            if (raw.closed()) |why| {
                try testing.expectEqual(bt.swarm.Reason.protocol_error, why);
                break;
            }
        } else {
            std.debug.print("flood {d}\n", .{i});
            return error.NeverStopped;
        }
        try s.swarm.remove(raw.id, net.now);
    };
}

test "silence, and requests that are not answered" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    // More than one peer is asked for at a time.
    const t = try torrent(arena.allocator(), .{ .lengths = &.{1_000_000} });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const n = try net.add(.leech, .{});
    // No handshake.
    _ = try n.swarm.add(false, null, net.now);
    net.now += 21_000;
    try n.swarm.tick(net.now);
    try testing.expectEqual(bt.swarm.Reason.timeout, n.swarm.nextEvent().?.close.reason);

    const slow: Raw = try .init(&net, n, .{ .fast = true }, true);
    try slow.send(.have_all);
    try slow.send(.unchoke);
    const first = (try slow.expect(.request)).request;
    net.now += 31_000;
    try n.swarm.tick(net.now);
    // Someone else is asked for the same piece at once, though the first has not said no. One
    // block is left to the first, to see whether it comes back.
    const other = try n.swarm.add(false, null, net.now);
    const h: wire.Handshake = .{ .reserved = .{ .fast = true }, .hash = n.swarm.m.?.v2.?[0..20].*, .peer_id = @splat('o') };
    try n.swarm.receive(other, &h.encode(), net.now);
    const quick: Raw = .{ .net = &net, .n = n, .id = other };
    try quick.send(.have_all);
    try quick.send(.unchoke);
    const second = (try quick.expect(.request)).request;
    try testing.expectEqual(first.piece, second.piece);
    try testing.expectEqual(first.begin + 16384, second.begin);
    try quick.send(.{ .piece = .{ .piece = second.piece, .begin = second.begin, .data = t.data[@as(usize, second.piece) * 32768 + second.begin ..][0..second.length] } });
    while (!n.swarm.complete()) {
        const b = (try quick.expect(.request)).request;
        const data = t.data[@as(usize, b.piece) * 32768 + b.begin ..][0..b.length];
        try quick.send(.{ .piece = .{ .piece = b.piece, .begin = b.begin, .data = data } });
    }
    // What comes late is no offence.
    try slow.send(.{ .piece = .{ .piece = first.piece, .begin = first.begin, .data = t.data[@as(usize, first.piece) * 32768 + first.begin ..][0..first.length] } });
    try testing.expectEqual(null, slow.closed());
    net.now += 200_000;
    try n.swarm.tick(net.now);
    try testing.expectEqual(bt.swarm.Reason.timeout, slow.closed());
}

fn someBlock(r: std.Random, m: *const bt.Metainfo) wire.Block {
    if (r.uintLessThan(u32, 8) == 0) return .{ .piece = r.uintLessThan(u32, 40), .begin = r.int(u32), .length = 1 + r.uintLessThan(u32, 16384) };
    const piece = r.uintLessThan(u32, m.piece_count);
    const begin = r.uintLessThan(u32, 2) * 16384;
    return .{ .piece = piece, .begin = begin, .length = @max(1, @min(16384, m.pieceLength(piece) -| begin)) };
}

/// Messages that make sense, mostly, in an order that does not.
fn anyMessage(r: std.Random, m: *const bt.Metainfo, buffer: []u8) wire.Message {
    const payloads = [_][]const u8{
        "d1:md11:ut_metadatai3e6:ut_pexi4ee13:metadata_sizei1000e1:pi99e4:reqqi3ee",
        "d1:md11:ut_metadatai0eee",
        "d8:msg_typei0e5:piecei0ee",
        "d8:msg_typei1e5:piecei0e10:total_sizei1000eeabc",
        "d8:msg_typei2e5:piecei0ee",
        "d5:added6:abcdefe",
        "d6:added618:abcdefabcdefabcdefe",
    };
    r.bytes(buffer);
    return switch (r.uintLessThan(u32, 24)) {
        0 => .choke,
        1, 2 => .unchoke,
        3, 4 => .interested,
        5 => .not_interested,
        6, 7 => .{ .have = r.uintLessThan(u32, m.piece_count + @intFromBool(r.uintLessThan(u32, 50) == 0)) },
        8 => .{ .suggest = r.int(u32) },
        9 => .{ .allowed_fast = r.int(u32) },
        10...12 => .{ .request = someBlock(r, m) },
        13 => .{ .cancel = someBlock(r, m) },
        14 => .{ .port = r.int(u16) },
        15, 16 => blk: {
            const i = r.uintLessThan(usize, payloads.len);
            break :blk .{ .extended = .{ .id = if (i < 2) 0 else if (i < 5) 1 else 2, .payload = payloads[i] } };
        },
        17, 18 => .{ .hash_request = .{
            .root = m.files[r.uintLessThan(usize, m.files.len)].root orelse @splat(0),
            .base = r.uintLessThan(u32, 4),
            .index = r.uintLessThan(u32, 4) * 8,
            .length = @as(u32, 2) << r.uintLessThan(u5, 3),
            .proof_layers = r.uintLessThan(u32, 6),
        } },
        19 => .keep_alive,
        else => .{ .have = r.uintLessThan(u32, m.piece_count) },
    };
}

test "any messages in any order: nothing wrong is stored, nothing leaks, nothing is stuck" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .format = .hybrid });
    var closed: u32 = 0;
    var finished: u32 = 0;
    for (0..config.rounds) |seed| {
        errdefer std.debug.print("seed {d}\n", .{seed});
        var round: std.heap.ArenaAllocator = .init(testing.allocator);
        defer round.deinit();
        var net: Net = .init(round.allocator(), &t, seed);
        defer net.deinit();
        const r = net.prng.random();
        const n = try net.add(if (seed % 4 == 3) .magnet else .leech, .{ .no_layers = seed % 4 == 2 });
        const full = try net.t.parse(net.a);
        var raws: [3]Raw = undefined;
        for (&raws, 0..) |*raw, i| {
            const id = try n.swarm.add(false, null, net.now);
            const h: wire.Handshake = .{ .reserved = .{ .fast = i != 0, .extensions = true, .v2 = i == 2 }, .hash = if (i == 1) full.v2.?[0..20].* else full.v1.?, .peer_id = @splat(@intCast(i)) };
            try n.swarm.receive(id, &h.encode(), net.now);
            raw.* = .{ .net = &net, .n = n, .id = id };
            if (r.boolean()) try raw.send(if (i != 0) .have_all else .{ .bitfield = "\xff\xe0" });
        }
        var buffer: [64]u8 = undefined;
        for (0..300) |_| {
            const raw = &raws[r.uintLessThan(usize, 3)];
            // Its requests, answered well, badly or not at all.
            const wanted = raw.expect(.request) catch null;
            if (wanted) |w| if (r.uintLessThan(u32, 5) != 0) {
                const b = w.request;
                const at = @as(usize, b.piece) * 32768 + b.begin;
                const data = try net.a.dupe(u8, t.data[at..][0..b.length]);
                if (r.uintLessThan(u32, 10) == 0) data[r.uintLessThan(usize, data.len)] ^= 4;
                if (r.uintLessThan(u32, 10) == 0) try raw.send(.{ .reject = b }) else try raw.send(.{ .piece = .{ .piece = b.piece, .begin = b.begin, .data = data } });
            };
            var m = anyMessage(r, &full, &buffer);
            const one = wire.encode(m);
            if (r.uintLessThan(u32, 40) == 0) {
                // Not even a message.
                var bytes = one.bytes;
                bytes[r.uintLessThan(usize, one.len)] = r.int(u8);
                try n.swarm.receive(raw.id, bytes[0..one.len], net.now);
            } else try raw.send(m);
            m = .keep_alive;
            net.now += r.uintLessThan(u64, 400);
            if (r.uintLessThan(u32, 5) == 0) try n.swarm.tick(net.now);
            while (n.swarm.nextEvent()) |e| switch (e) {
                .close => |c| {
                    closed += 1;
                    try n.swarm.remove(c.peer, net.now);
                },
                else => {},
            };
        }
        // After all that an honest peer can still finish it.
        for (raws) |raw| try n.swarm.remove(raw.id, net.now);
        const s = try net.add(.seed, .{});
        n.complete = n.swarm.complete();
        try net.connect(n, s);
        try net.run(3000);
        if (!n.complete and reason(n, .upgrade) == 1) {
            try net.connect(n, s);
            try net.run(3000);
        }
        try net.expectAll();
        finished += 1;
    }
    try testing.expect(closed > config.rounds / 3 and finished == config.rounds);
}

test "without memory: an error, no leak" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{});
    var failures: u32 = 0;
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        errdefer std.debug.print("allocation {d}\n", .{fail_index});
        var round: std.heap.ArenaAllocator = .init(testing.allocator);
        defer round.deinit();
        var net: Net = .init(round.allocator(), &t, 1);
        defer net.deinit();
        const s = try net.add(.seed, .{});
        const n = try net.add(.magnet, .{});
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_index });
        n.swarm.gpa = failing.allocator();
        n.swarm.arena.child_allocator = failing.allocator();
        defer n.swarm.gpa = testing.allocator;
        const outcome = blk: {
            net.connect(n, s) catch |e| break :blk e;
            break :blk net.run(400);
        };
        if (!failing.has_induced_failure) break;
        if (outcome) |_| {} else |e| try testing.expectEqual(error.OutOfMemory, e);
        failures += 1;
    }
    // Every allocation of a whole download has failed once.
    try testing.expect(failures > 30);
}

test "messages whose length is wrong are refused, and the longest right ones are not" {
    const b16384 = [_]u8{ 0, 0, 0x40, 0 };
    const b16385 = [_]u8{ 0, 0, 0x40, 1 };
    const zero4: [4]u8 = @splat(0);
    var buffer: [80_000]u8 = @splat(0);
    const max = wire.maxMessage(10);
    for ([_]u8{ 6, 8, 16 }) |id| {
        const start = [_]u8{ 0, 0, 0, 13, id } ++ zero4 ++ zero4;
        _ = (try wire.decode(&(start ++ b16384), max)).?;
        try testing.expectError(error.ProtocolError, wire.decode(&(start ++ b16385), max));
        try testing.expectError(error.ProtocolError, wire.decode(&(start ++ zero4), max));
    }
    // Id, and the length behind it that is right, one less and one more.
    for ([_]struct { u8, u32 }{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 0 }, .{ 4, 4 }, .{ 9, 2 }, .{ 13, 4 }, .{ 14, 0 }, .{ 15, 0 }, .{ 17, 4 }, .{ 21, 48 }, .{ 23, 48 } }) |x| {
        const id, const right = x;
        for ([_]i64{ 0, -1, 1 }) |off| {
            const n = right + off;
            if (n < 0) continue;
            std.mem.writeInt(u32, buffer[0..4], @intCast(n + 1), .big);
            buffer[4] = id;
            // For the hash messages: a length of 2, everything else 0.
            buffer[5 + 32 + 11] = 2;
            const got = wire.decode(buffer[0..@intCast(n + 5)], max);
            if (off == 0) try testing.expect((try got) != null) else try testing.expectError(error.ProtocolError, got);
        }
    }
    // Two hashes and three uncles: neither less nor more.
    const r: wire.HashRange = .{ .root = @splat(1), .base = 0, .index = 0, .length = 2, .proof_layers = 3 };
    for ([_]usize{ 5 * 32, 4 * 32, 6 * 32, 5 * 32 + 1 }, 0..) |n, i| {
        const h = wire.encode(.{ .hashes = .{ .range = r, .hashes = buffer[1000..][0..n] } });
        const all = try std.mem.concat(testing.allocator, u8, &.{ h.slice(), buffer[1000..][0..n] });
        defer testing.allocator.free(all);
        if (i == 0) try testing.expectEqual(n, (try wire.decode(all, max)).?.message.hashes.hashes.len) else try testing.expectError(error.ProtocolError, wire.decode(all, max));
    }
    // A block of 16 KiB, and one byte more or none.
    for ([_]u32{ 9 + 16384, 9 + 16385, 9 }, 0..) |n, i| {
        std.mem.writeInt(u32, buffer[0..4], n, .big);
        buffer[4] = 7;
        const got = wire.decode(buffer[0 .. n + 4], max);
        if (i == 0) try testing.expectEqual(16384, (try got).?.message.piece.data.len) else try testing.expectError(error.ProtocolError, got);
    }
    // Known to be too long before it is there.
    std.mem.writeInt(u32, buffer[0..4], max, .big);
    try testing.expectEqual(null, try wire.decode(buffer[0..100], max));
    std.mem.writeInt(u32, buffer[0..4], max + 1, .big);
    try testing.expectError(error.ProtocolError, wire.decode(buffer[0..4], max));
}

test "a bad piece from two peers accuses nobody, and comes from one alone the next time" {
    for ([_]usize{ 0, 1 }) |liar| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .lengths = &.{65536}, .piece_length = 65536 });
        var net: Net = .init(arena.allocator(), &t, 1);
        defer net.deinit();
        const n = try net.add(.leech, .{});
        var two: [2]Raw = undefined;
        for (&two, 0..) |*raw, i| {
            const id = try n.swarm.add(false, null, net.now);
            const h: wire.Handshake = .{ .reserved = .{ .fast = true, .extensions = true }, .hash = n.swarm.v2.?[0..20].*, .peer_id = @splat(@intCast(i)) };
            try n.swarm.receive(id, &h.encode(), net.now);
            raw.* = .{ .net = &net, .n = n, .id = id };
            // Half of the piece's four blocks at a time.
            try raw.send(.{ .extended = .{ .id = 0, .payload = "d4:reqqi2ee" } });
            try raw.send(.have_all);
        }
        for (&two) |*raw| try raw.send(.unchoke);
        const asked = [2][]wire.Block{ try two[0].wanted(), try two[1].wanted() };
        try testing.expectEqual(2, asked[0].len);
        try testing.expectEqual(2, asked[1].len);
        const wrong: [16384]u8 = @splat(0);
        for (&two, &asked, 0..) |*raw, a, i| for (a) |b| {
            const data = if (i == liar) &wrong else t.data[b.begin..][0..b.length];
            try raw.send(.{ .piece = .{ .piece = 0, .begin = b.begin, .data = data } });
        };
        try testing.expectEqual(null, two[0].closed());
        // All of it from one, two blocks after two.
        var served: [2]u32 = .{ 0, 0 };
        for (0..8) |_| for (&two, 0..) |*raw, i| for (try raw.wanted()) |b| {
            served[i] += 1;
            const data = if (i == liar) &wrong else t.data[b.begin..][0..b.length];
            try raw.send(.{ .piece = .{ .piece = 0, .begin = b.begin, .data = data } });
            if (!n.swarm.complete()) try testing.expect(served[0] % 4 == 0 or served[1] % 4 == 0);
        };
        try testing.expect(n.swarm.complete());
        try testing.expectEqual(4, served[1 - liar]);
        // Only if it was the liar's turn first is it known.
        const why = two[0].closed();
        if (served[liar] == 0) try testing.expectEqual(null, why) else {
            try testing.expectEqual(4, served[liar]);
            try testing.expectEqual(bt.swarm.Reason.bad_data, why);
        }
    }
}

fn metadataPiece(a: Allocator, info: []const u8, total: usize, piece: usize) ![]const u8 {
    const from = piece * 16384;
    return std.fmt.allocPrint(a, "d8:msg_typei1e5:piecei{d}e10:total_sizei{d}ee{s}", .{ piece, total, info[from..@min(from + 16384, info.len)] });
}

test "metadata that is not the hash's is not believed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try torrent(a, .{});
    const other = try torrent(a, .{ .lengths = &.{ 10, 20 } });
    var net: Net = .init(a, &t, 1);
    defer net.deinit();
    const n = try net.add(.magnet, .{});
    const right = (try t.parse(a)).info;
    // Another torrent; the right one with a byte more; the right one.
    const longer = try std.mem.concat(a, u8, &.{ right, "e" });
    for ([_][]const u8{ (try other.parse(a)).info, longer, right }, 0..) |info, i| {
        const id = try n.swarm.add(false, null, net.now);
        const h: wire.Handshake = .{ .reserved = .{ .fast = true, .extensions = true }, .hash = n.swarm.v2.?[0..20].*, .peer_id = @splat(@intCast(i)) };
        try n.swarm.receive(id, &h.encode(), net.now);
        const raw: Raw = .{ .net = &net, .n = n, .id = id };
        try raw.send(.{ .extended = .{ .id = 0, .payload = try std.fmt.allocPrint(a, "d1:md11:ut_metadatai1ee13:metadata_sizei{d}ee", .{info.len}) } });
        for (0..(info.len + 16383) / 16384) |piece| try raw.send(.{ .extended = .{ .id = 1, .payload = try metadataPiece(a, info, info.len, piece) } });
        if (i == 2) {
            try testing.expect(n.swarm.nextEvent().? == .metadata);
            try testing.expectEqualStrings(right, n.swarm.m.?.info);
        } else {
            try testing.expectEqual(bt.swarm.Reason.bad_data, raw.closed());
            try testing.expect(n.swarm.m == null);
        }
    }
}

test "metadata that cannot be used is fetched once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{});
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const info = "d4:name1:xe";
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(info, &hash, .{});
    var s: Swarm = try .init(testing.allocator, .{ .hashes = .{ .v1 = null, .v2 = hash } }, .{ .peer_id = @splat('s') }, net.prng.random());
    defer s.deinit();
    const id = try s.add(false, null, 0);
    const h: wire.Handshake = .{ .reserved = .{ .extensions = true }, .hash = hash[0..20].*, .peer_id = @splat('r') };
    try s.receive(id, &h.encode(), 0);
    for ([_][]const u8{ "d1:md11:ut_metadatai1ee13:metadata_sizei11ee", "d8:msg_typei1e5:piecei0e10:total_sizei11ee" ++ info }, 0..) |payload, i| {
        const m = wire.encode(.{ .extended = .{ .id = @intCast(i), .payload = payload } });
        try s.receive(id, m.slice(), 0);
        try s.sent(id, s.output(id).len, 0);
        try s.receive(id, payload, 0);
    }
    try testing.expect(s.nextEvent().?.failed == .metadata);
    try s.tick(1000);
    try testing.expectEqualStrings("", s.output(id));
}

test "a question about version 2 is not answered with version 1" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .format = .hybrid });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const n = try net.add(.leech, .{ .no_layers = true });
    for ([_]bool{ true, false }) |v2| {
        const id = try n.swarm.add(true, null, net.now);
        const asked = try wire.Handshake.decode(n.swarm.output(id)[0..68]);
        try testing.expectEqualStrings(n.swarm.v2.?[0..20], &asked.hash);
        const h: wire.Handshake = .{ .reserved = .{}, .hash = if (v2) asked.hash else n.swarm.v1.?, .peer_id = @splat(@intFromBool(v2)) };
        try n.swarm.receive(id, &h.encode(), net.now);
        if (v2) try testing.expectEqual(null, n.swarm.nextEvent()) else try testing.expectEqual(bt.swarm.Reason.wrong_torrent, n.swarm.nextEvent().?.close.reason);
    }
}

test "what costs work is rationed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .lengths = &.{2 << 20}, .piece_length = 1 << 20 });
    var net: Net = .init(arena.allocator(), &t, 1);
    defer net.deinit();
    const s = try net.add(.seed, .{});
    const raw: Raw = try .init(&net, s, .{ .fast = true, .extensions = true }, true);
    try raw.send(.{ .extended = .{ .id = 0, .payload = "d1:md11:ut_metadatai1eee" } });
    // The metadata, one block of it, twice and no more.
    try testing.expect(s.swarm.m.?.info.len < 16384);
    _ = try raw.expect(.extended);
    for (0..4) |i| {
        try raw.send(.{ .extended = .{ .id = 1, .payload = "d8:msg_typei0e5:piecei0ee" } });
        const answer = (try raw.expect(.extended)).extended.payload;
        try testing.expect(std.mem.startsWith(u8, answer, if (i < 2) "d8:msg_typei1e" else "d8:msg_typei2e"));
    }
    // Each of these makes it read a piece of 1 MiB.
    try raw.send(.interested);
    const leaves: wire.Message = .{ .hash_request = .{ .root = s.swarm.m.?.files[0].root.?, .base = 0, .index = 0, .length = 2, .proof_layers = 6 } };
    for (0..2) |_| {
        var served: u32 = 0;
        while (served < 100) : (served += 1) {
            try raw.send(leaves);
            const out = s.swarm.output(raw.id);
            var at: usize = 0;
            const refused = while (try wire.decode(out[at..], 1 << 24)) |d| : (at += d.len) {
                if (d.message == .hash_reject) break true;
            } else false;
            try s.swarm.sent(raw.id, out.len, net.now);
            if (refused) break;
        }
        try testing.expect(served >= 60 and served <= 66);
        // The next round.
        net.now += 10_001;
        try s.swarm.tick(net.now);
    }
}

/// Peers in order of `slow`, then a good one. A slow one answers a request every 29 seconds.
const Slow = struct {
    net: Net,
    n: *Node,
    raws: [6]Raw = undefined,
    asked: [6]std.ArrayList(wire.Block) = @splat(.empty),
    count: usize = 0,

    fn join(s: *Slow, reqq: []const u8) !Raw {
        const id = try s.n.swarm.add(false, null, s.net.now);
        const h: wire.Handshake = .{ .reserved = .{ .fast = true, .extensions = true }, .hash = s.n.swarm.v2.?[0..20].*, .peer_id = @splat(@intCast(s.count + 1)) };
        try s.n.swarm.receive(id, &h.encode(), s.net.now);
        const raw: Raw = .{ .net = &s.net, .n = s.n, .id = id };
        s.raws[s.count] = raw;
        s.count += 1;
        try raw.send(.{ .extended = .{ .id = 0, .payload = reqq } });
        if (s.n.swarm.m != null) {
            try raw.send(.have_all);
            try raw.send(.unchoke);
        }
        return raw;
    }

    fn block(s: *Slow, i: usize, b: wire.Block, wrong: bool) !void {
        const zeros: [16384]u8 = @splat(0);
        const data = if (wrong) zeros[0..b.length] else s.net.t.data[b.begin..][0..b.length];
        try s.raws[i].send(.{ .piece = .{ .piece = b.piece, .begin = b.begin, .data = data } });
    }

    fn second(s: *Slow) !void {
        s.net.now += 1000;
        try s.n.swarm.tick(s.net.now);
    }
};

test "a peer that is slow with metadata does not hold it up" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try torrent(a, .{});
    const info = (try t.parse(a)).info;
    for (1..4) |slow| {
        var s: Slow = .{ .net = .init(a, &t, 1), .n = undefined };
        defer s.net.deinit();
        s.n = try s.net.add(.magnet, .{});
        for (0..slow) |_| {
            _ = try s.join("d1:md11:ut_metadatai1ee13:metadata_sizei16777216ee");
            s.net.now += 1;
        }
        const good = try s.join(try std.fmt.allocPrint(a, "d1:md11:ut_metadatai1ee13:metadata_sizei{d}ee", .{info.len}));
        const junk: [16384]u8 = @splat(0);
        var next: [6]u32 = @splat(0);
        const seconds = for (0..400) |second| {
            for (s.raws[0..slow], next[0..slow]) |*raw, *k| {
                while (raw.expect(.extended)) |m| {
                    if (m.extended.id == 1 and second != 0) k.* = 0;
                } else |_| {}
                // Ignored unless it was asked.
                if (second % 29 == 28) if (s.n.swarm.metadata) |md| if (md.peer == raw.id) {
                    try raw.send(.{ .extended = .{ .id = 1, .payload = try std.fmt.allocPrint(a, "d8:msg_typei1e5:piecei{d}e10:total_sizei16777216ee{s}", .{ k.*, &junk }) } });
                    k.* += 1;
                };
            }
            while (good.expect(.extended)) |m| {
                if (m.extended.id == 1) for (0..(info.len + 16383) / 16384) |piece| try good.send(.{ .extended = .{ .id = 1, .payload = try metadataPiece(a, info, info.len, piece) } });
            } else |_| {}
            if (s.n.swarm.m != null) break second;
            try s.second();
        } else return error.HeldUp;
        // Half a minute for each of them.
        try testing.expect(seconds <= slow * 31 + 1);
    }
}

test "a peer that is slow with a piece it is to deliver alone does not hold it up" {
    const Way = enum { slow, chokes, comes_again };
    for (std.enums.values(Way)) |way| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const t = try torrent(arena.allocator(), .{ .lengths = &.{65536}, .piece_length = 65536 });
        var s: Slow = .{ .net = .init(arena.allocator(), &t, 1), .n = undefined };
        defer s.net.deinit();
        s.n = try s.net.add(.leech, .{});
        for (0..2) |_| _ = try s.join("d4:reqqi2ee");
        const asked = [2][]wire.Block{ try s.raws[0].wanted(), try s.raws[1].wanted() };
        for (asked, 0..) |list, i| {
            try testing.expectEqual(2, list.len);
            for (list) |b| try s.block(i, b, i == 0);
        }
        var held: std.ArrayList(wire.Block) = .empty;
        var first = true;
        const seconds = for (0..400) |second| {
            const list = try s.raws[0].wanted();
            if (first) try testing.expect(list.len != 0);
            first = false;
            try held.appendSlice(arena.allocator(), list);
            switch (way) {
                .slow => if (second % 29 == 28 and held.items.len != 0) try s.block(0, held.orderedRemove(0), false),
                .chokes => if (second % 20 == 19) {
                    for (held.items) |b| try s.raws[0].send(.{ .reject = b });
                    held.clearRetainingCapacity();
                    try s.raws[0].send(.choke);
                    try s.raws[0].send(.unchoke);
                },
                .comes_again => if (second % 20 == 19) {
                    held.clearRetainingCapacity();
                    s.n.swarm.remove(s.raws[0].id, s.net.now) catch {};
                    s.count = 0;
                    _ = try s.join("d4:reqqi2ee");
                    s.count = 2;
                },
            }
            for (0..4) |_| for (try s.raws[1].wanted()) |b| try s.block(1, b, false);
            if (s.n.swarm.complete()) break second;
            try s.second();
        } else return error.HeldUp;
        try testing.expect(seconds <= 32);
    }
}

test "three peers that are slow with one block do not hold it up" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .lengths = &.{65536}, .piece_length = 65536 });
    var s: Slow = .{ .net = .init(arena.allocator(), &t, 1), .n = undefined };
    defer s.net.deinit();
    s.n = try s.net.add(.leech, .{});
    for (0..3) |i| {
        _ = try s.join("d4:reqqi8ee");
        try testing.expectEqual(4, (try s.raws[i].wanted()).len);
    }
    const good = try s.join("d4:reqqi8ee");
    try testing.expectEqual(0, (try good.wanted()).len);
    const seconds = for (0..200) |second| {
        if (second == 28) for (0..3) |i| try s.block(i, .{ .piece = 0, .begin = @intCast(i * 16384), .length = 16384 }, false);
        for (try good.wanted()) |b| try s.block(3, b, false);
        if (s.n.swarm.complete()) break second;
        try s.second();
    } else return error.HeldUp;
    try testing.expect(seconds <= 32);
}

test "a piece that failed its check is not for a peer that has just come" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const t = try torrent(arena.allocator(), .{ .lengths = &.{131072}, .piece_length = 65536 });
    var s: Slow = .{ .net = .init(arena.allocator(), &t, 1), .n = undefined };
    defer s.net.deinit();
    s.n = try s.net.add(.leech, .{});
    for (0..2) |_| _ = try s.join("d4:reqqi2ee");
    const answer = struct {
        fn answer(raw: *const Raw, data: []const u8, list: []const wire.Block) !void {
            for (list) |b| try raw.send(.{ .piece = .{ .piece = b.piece, .begin = b.begin, .data = data[@as(usize, b.piece) * 65536 + b.begin ..][0..b.length] } });
        }
    }.answer;
    const asked = [2][]wire.Block{ try s.raws[0].wanted(), try s.raws[1].wanted() };
    const spoiled = asked[0][0].piece;
    const wrong: [131072]u8 = @splat(0);
    try answer(&s.raws[0], &wrong, asked[0]);
    try answer(&s.raws[1], t.data, asked[1]);
    // They share the other piece, and have no room for this one yet.
    const first = try s.raws[0].wanted();
    const second = try s.raws[1].wanted();
    for ([_][]wire.Block{ first, second }) |list| {
        try testing.expectEqual(2, list.len);
        for (list) |b| try testing.expect(b.piece != spoiled);
    }
    try s.n.swarm.remove(s.raws[0].id, s.net.now);
    s.count = 0;
    const again = try s.join("d4:reqqi8ee");
    const got = try again.wanted();
    try testing.expect(got.len != 0);
    for (got) |b| try testing.expect(b.piece != spoiled);
    try answer(&s.raws[1], t.data, second);
    for (0..8) |_| try answer(&s.raws[1], t.data, try s.raws[1].wanted());
    try answer(&again, t.data, got);
    for (0..8) |_| try answer(&s.raws[1], t.data, try s.raws[1].wanted());
    try testing.expect(s.n.swarm.complete());
}
