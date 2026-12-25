//! Get one item from a DHT, or store one (BEP 44): a node that only asks, for as long as it takes.

const std = @import("std");
const bt = @import("zig_bittorrent");
const os = @import("os.zig");
const dht = bt.dht;
const Address = bt.address.Address;

pub const What = union(enum) {
    get: struct { target: dht.Id, salt: []const u8 },
    put: *const dht.Item,
};

pub const Found = struct {
    /// In the arena.
    item: ?dht.Item,
    answered: usize,
    stored: usize,
};

const Port = struct {
    fd: os.Fd,
    dht: dht.Dht,

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) bool {
        const p: *Port = @ptrCast(@alignCast(ctx));
        return os.sendTo(p.fd, to, bytes);
    }
};

pub fn run(gpa: std.mem.Allocator, arena: std.mem.Allocator, nodes: []const Address, local: bool, what: What, patience: u64) !Found {
    var secret: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    os.random.bytes(&secret);
    var random: std.Random.DefaultCsprng = .init(secret);
    // The nodes named first decide between IPv4 and IPv6.
    const ip6 = nodes[0] == .ip6;
    const any: Address = if (ip6) .{ .ip6 = .{ .bytes = @splat(0), .port = 0 } } else .{ .ip4 = .{ .bytes = @splat(0), .port = 0 } };
    const begun = os.now();
    const fd = try os.datagrams(any);
    var p: Port = .{ .fd = fd, .dht = .init(gpa, null, .{ .ip6 = ip6, .read_only = true, .local = local }, random.random(), begun) };
    defer {
        p.dht.deinit();
        os.close(p.fd);
    }
    for (nodes) |a| try p.dht.addStart(a);
    const sink: dht.Sink = .{ .ctx = &p, .sendFn = Port.send };
    var search: ?u32 = null;
    var ticked_at: u64 = 0;
    var ready_at: ?u64 = null;
    var buffer: [2048]u8 = undefined;
    while (true) {
        const now = os.now();
        if (os.stopping()) return error.Stopped;
        if (now - begun > patience) return error.NobodyAnswers;
        // A search begins when a few nodes are known, or when it seems that there are no more.
        if (ready_at == null and p.dht.nodeCount() != 0) ready_at = now + 1000;
        if (search == null) if (ready_at) |t| if (now >= t) {
            search = switch (what) {
                .get => |g| try p.dht.getItem(g.target, g.salt),
                .put => |i| try p.dht.putItem(i),
            };
            ticked_at = 0;
        };
        if (now - ticked_at >= 500) {
            ticked_at = now;
            try p.dht.tick(sink, now);
        }
        while (p.dht.nextEvent()) |e| switch (e) {
            .peer => {},
            .done => |d| {
                if (d.search != search) continue;
                var item = p.dht.found(d.search);
                if (item) |*i| {
                    i.value = try arena.dupe(u8, i.value);
                    i.salt = try arena.dupe(u8, i.salt);
                }
                return .{ .item = item, .answered = d.answered, .stored = d.stored };
            },
        };
        var polls = [1]os.Poll{.{ .fd = p.fd, .events = os.readable, .revents = 0 }};
        os.wait(&polls, 100);
        for (0..256) |_| {
            const bytes, const from = os.receiveFrom(p.fd, &buffer) orelse break;
            try p.dht.receive(from, bytes, sink, os.now());
        }
    }
}
