//! uTP between two ends over a simulated path, and packets made by hand from BEP 29's diagrams.
//! tools/interop.py runs it against libtorrent.

const std = @import("std");
const bt = @import("zig_bittorrent");
const utp = bt.utp;
const Address = bt.address.Address;
const testing = std.testing;
const Allocator = std.mem.Allocator;

const here: [2]Address = .{ .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 1 }, .port = 1 } }, .{ .ip4 = .{ .bytes = .{ 10, 0, 0, 2 }, .port = 2 } } };

/// Two ends and what is between them.
const Path = struct {
    a: Allocator,
    prng: std.Random.DefaultPrng,
    ends: [2]utp.Mux,
    now: u64 = 5_000_000,
    flying: std.ArrayList(Datagram) = .empty,
    free_at: [2]u64 = @splat(0),
    how: How,
    worst_wait: u64 = 0,
    sent: usize = 0,
    /// Every how many-th sending finds the system's buffer full.
    refuse: bool = false,

    const How = struct {
        delay: u64 = 10_000,
        jitter: u64 = 0,
        /// Of 1000.
        loss: u32 = 0,
        twice: u32 = 0,
        /// Bytes in a second, and microseconds that may wait in the queue.
        rate: u64 = 100_000_000,
        queue: u64 = 1_000_000,
        /// Clocks of the two ends differ, and go round.
        skew: u64 = 0xffff_f000,
    };
    const Datagram = struct { to: usize, at: u64, bytes: []u8 };

    fn init(a: Allocator, seed: u64, how: How) !*Path {
        const p = try a.create(Path);
        p.* = .{ .a = a, .prng = .init(seed), .ends = undefined, .how = how };
        for (&p.ends) |*e| e.* = .{ .gpa = testing.allocator, .random = p.prng.random(), .max_sockets = 8 };
        return p;
    }
    fn deinit(p: *Path) void {
        for (&p.ends) |*e| e.deinit();
    }
    fn clock(p: *const Path, end: usize) u64 {
        return p.now + end * p.how.skew;
    }

    const Out = struct { path: *Path, from: usize };

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) bool {
        const o: *Out = @ptrCast(@alignCast(ctx));
        const p = o.path;
        const r = p.prng.random();
        if (p.refuse and r.uintLessThan(u32, 5) == 0) return false;
        std.debug.assert(bt.address.eql(to, here[1 - o.from]));
        std.debug.assert(bytes.len <= utp.max_packet);
        p.sent += 1;
        const start = @max(p.now, p.free_at[o.from]);
        if (start - p.now > p.how.queue) return true;
        p.worst_wait = @max(p.worst_wait, start - p.now);
        p.free_at[o.from] = start + bytes.len * 1_000_000 / p.how.rate;
        if (r.uintLessThan(u32, 1000) < p.how.loss) return true;
        for (0..@as(usize, 1) + @intFromBool(r.uintLessThan(u32, 1000) < p.how.twice)) |_| {
            const at = p.free_at[o.from] + p.how.delay + r.uintAtMost(u64, p.how.jitter);
            p.flying.append(p.a, .{ .to = 1 - o.from, .at = at, .bytes = p.a.dupe(u8, bytes) catch return true }) catch return true;
        }
        return true;
    }

    /// To the next thing that happens.
    fn step(p: *Path) !void {
        for (0..2) |i| {
            var out: Out = .{ .path = p, .from = i };
            _ = try p.ends[i].flush(.{ .ctx = &out, .sendFn = send }, p.clock(i));
            p.ends[i].sweep();
        }
        var next = p.now + 1_000_000;
        if (p.refuse) next = p.now + 1000;
        for (p.flying.items) |d| next = @min(next, d.at);
        for (0..2) |i| if (p.ends[i].deadline()) |d| {
            next = @min(next, @max(d - i * p.how.skew, p.now + 1));
        };
        p.now = @max(p.now, next);
        var k: usize = 0;
        while (k < p.flying.items.len) {
            if (p.flying.items[k].at > p.now) {
                k += 1;
                continue;
            }
            const d = p.flying.orderedRemove(k);
            _ = try p.ends[d.to].receive(here[1 - d.to], d.bytes, p.clock(d.to));
            p.a.free(d.bytes);
        }
    }

    fn pair(p: *Path) ![2]*utp.Socket {
        const c = try p.ends[0].connect(here[1], p.clock(0));
        while (c.state != .connected) {
            if (c.state == .closed) return error.NotConnected;
            try p.step();
        }
        // The other end knows it by the first packet.
        try testing.expectEqual(1, try c.send(testing.allocator, "!"));
        while (true) {
            if (p.ends[1].accepted()) |s| {
                try testing.expectEqualStrings("!", s.in.items);
                s.in.clearRetainingCapacity();
                return .{ c, s };
            }
            try p.step();
        }
    }
};

/// `size` bytes both ways; how many microseconds it took.
fn transfer(p: *Path, size: usize, back: usize) !u64 {
    const s = try p.pair();
    const begun = p.now;
    var sent: [2]usize = @splat(0);
    var got: [2]usize = @splat(0);
    const sizes = [2]usize{ size, back };
    const data = try p.a.alloc(u8, @max(size, back));
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(data);
    var guard: usize = 0;
    while (got[1] < size or got[0] < back) {
        guard += 1;
        if (guard > 3_000_000) return error.Stuck;
        for (0..2) |i| {
            try testing.expect(s[i].state == .connected);
            sent[i] += try s[i].send(testing.allocator, data[sent[i]..sizes[i]]);
            const in = s[i].in.items;
            try testing.expectEqualSlices(u8, data[got[i]..][0..in.len], in);
            got[i] += in.len;
            s[i].in.clearRetainingCapacity();
        }
        try p.step();
        for (0..2) |i| {
            const in = s[i].in.items;
            try testing.expectEqualSlices(u8, data[got[i]..][0..in.len], in);
            got[i] += in.len;
            s[i].in.clearRetainingCapacity();
        }
    }
    const took = p.now - begun;
    // The end arrives as well, and nothing is left on either side.
    p.ends[0].release(s[0], p.clock(0));
    while (!s[1].ended and s[1].state == .connected) try p.step();
    try testing.expect(s[1].ended);
    p.ends[1].release(s[1], p.clock(1));
    for (0..200) |_| try p.step();
    try testing.expectEqual(0, p.ends[0].sockets.items.len + p.ends[1].sockets.items.len);
    return took;
}

test "a clean path is used" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try Path.init(arena.allocator(), 1, .{ .rate = 10_000_000 });
    defer p.deinit();
    // One second at best.
    const took = try transfer(p, 10_000_000, 0);
    try testing.expect(took < 2_000_000);
}

test "a slow path's queue is not filled" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try Path.init(arena.allocator(), 2, .{ .rate = 1_000_000, .queue = 2_000_000, .delay = 20_000 });
    defer p.deinit();
    const took = try transfer(p, 20_000_000, 0);
    // The target is 100 ms (BEP 29); the start may go over it a little.
    try testing.expect(p.worst_wait < 200_000);
    try testing.expect(took < 24_000_000);
}

test "loss, reordering, duplicates and a full system: everything arrives once and in order" {
    for (0..12) |seed| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const p = try Path.init(arena.allocator(), 100 + seed, .{ .loss = 30, .twice = 50, .jitter = if (seed % 2 == 0) 20_000 else 0 });
        defer p.deinit();
        p.refuse = seed % 3 == 0;
        _ = transfer(p, 300_000, 200_000) catch |e| {
            std.debug.print("seed {d}\n", .{seed});
            return e;
        };
    }
}

fn packet(kind: u8, id: u16, seq: u16, ack: u16, payload: []const u8, out: []u8) []const u8 {
    // BEP 29's header, byte by byte.
    const head = [20]u8{ kind << 4 | 1, 0, @truncate(id >> 8), @truncate(id), 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, @truncate(seq >> 8), @truncate(seq), @truncate(ack >> 8), @truncate(ack) };
    @memcpy(out[0..20], &head);
    @memcpy(out[20..][0..payload.len], payload);
    return out[0 .. 20 + payload.len];
}

const Catch = struct {
    a: Allocator,
    list: std.ArrayList([]u8) = .empty,
    fn sink(c: *Catch) utp.Sink {
        return .{ .ctx = c, .sendFn = put };
    }
    fn put(ctx: *anyopaque, _: Address, b: []const u8) bool {
        const c: *Catch = @ptrCast(@alignCast(ctx));
        c.list.append(c.a, c.a.dupe(u8, b) catch return false) catch return false;
        return true;
    }
};

fn field(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

test "the packets of BEP 29" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(9);
    var m: utp.Mux = .{ .gpa = testing.allocator, .random = prng.random(), .max_sockets = 8 };
    defer m.deinit();
    var out: Catch = .{ .a = arena.allocator() };
    var b: [2000]u8 = undefined;

    // From someone else: SYN with 700 is answered to 700, and 701 is what comes next.
    try testing.expect(try m.receive(here[1], packet(4, 700, 1, 0, "", &b), 1000));
    try testing.expect(m.accepted() == null);
    _ = try m.flush(out.sink(), 1001);
    try testing.expectEqual(1, out.list.items.len);
    const answer = out.list.items[0];
    try testing.expectEqual(20, answer.len);
    try testing.expectEqual(0x21, answer[0]);
    try testing.expectEqual(700, field(answer, 2));
    try testing.expectEqual(1, field(answer, 18));
    // The difference of the clocks.
    try testing.expectEqual(999, std.mem.readInt(u32, answer[8..12], .big));
    const seq = field(answer, 16);
    // The same SYN again: the same answer, not a second connection.
    try testing.expect(try m.receive(here[1], packet(4, 700, 1, 0, "", &b), 1002));
    _ = try m.flush(out.sink(), 1003);
    try testing.expectEqual(1, m.sockets.items.len);
    try testing.expectEqual(2, out.list.items.len);
    try testing.expectEqual(seq, field(out.list.items[1], 16));

    // Not from there, another number, an acknowledgement of nothing.
    try testing.expect(!try m.receive(here[0], packet(0, 701, 2, seq -% 1, "x", &b), 1004));
    try testing.expect(!try m.receive(here[1], packet(0, 702, 2, seq -% 1, "x", &b), 1004));
    _ = try m.receive(here[1], packet(0, 701, 2, seq +% 5, "x", &b), 1004);
    _ = try m.receive(here[1], packet(0, 701, 2, seq -% 2, "x", &b), 1004);
    try testing.expect(m.accepted() == null);

    // Number 2 and then 4, 5 and 12: the mask begins with 4.
    _ = try m.receive(here[1], packet(0, 701, 2, seq -% 1, "two", &b), 1005);
    const s = m.accepted().?;
    for ([_]u16{ 4, 5, 12 }) |n| _ = try m.receive(here[1], packet(0, 701, n, seq -% 1, "xy", &b), 1006);
    out.list.clearRetainingCapacity();
    _ = try m.flush(out.sink(), 1007);
    const sack = out.list.items[0];
    try testing.expectEqual(1, sack[1]);
    try testing.expectEqual(2, field(sack, 18));
    try testing.expectEqualSlices(u8, &.{ 0, 4, 0b0000_0011, 0b0000_0001, 0, 0 }, sack[20..]);
    try testing.expectEqualStrings("two", s.in.items);
    // 3 fills the gap; an unknown extension is skipped.
    var c: [100]u8 = undefined;
    const three = packet(0, 701, 3, seq -% 1, "\x00\x03abcthree", &c);
    c[1] = 77;
    _ = try m.receive(here[1], three, 1008);
    try testing.expectEqualStrings("twothreexyxy", s.in.items);

    // Data goes out with 700, from the number that was announced.
    _ = try s.send(testing.allocator, "hello");
    out.list.clearRetainingCapacity();
    _ = try m.flush(out.sink(), 1009);
    try testing.expectEqual(0x01, out.list.items[0][0]);
    try testing.expectEqual(700, field(out.list.items[0], 2));
    try testing.expectEqual(seq, field(out.list.items[0], 16));
    try testing.expectEqualStrings("hello", out.list.items[0][20..]);
    try testing.expect(!s.idle());
    _ = try m.receive(here[1], packet(2, 701, 6, seq, "", &b), 1010);
    try testing.expect(s.idle());
    // It acknowledges what was never sent, so it is not from there.
    _ = try m.receive(here[1], packet(0, 701, 6, seq +% 100, "evil", &b), 1010);
    try testing.expectEqualStrings("twothreexyxy", s.in.items);
    // 12 is there, so 8 cannot be the end. It is 14, and what claims to be behind it is not taken,
    // now or later.
    s.in.clearRetainingCapacity();
    _ = try m.receive(here[1], packet(1, 701, 8, seq, "", &b), 1010);
    try testing.expectEqual(null, s.fin_at);
    _ = try m.receive(here[1], packet(1, 701, 14, seq, "", &b), 1010);
    _ = try m.receive(here[1], packet(0, 701, 15, seq, "more", &b), 1010);
    for (6..12) |n| _ = try m.receive(here[1], packet(0, 701, @intCast(n), seq, ".", &b), 1010);
    try testing.expect(!s.ended);
    _ = try m.receive(here[1], packet(0, 701, 13, seq, "last", &b), 1010);
    try testing.expectEqualStrings("......xylast", s.in.items);
    try testing.expect(s.ended);
    // A reset with an acknowledgement that cannot be, or is old, is not from there.
    _ = try m.receive(here[1], packet(3, 701, 6, seq +% 100, "", &b), 1011);
    _ = try m.receive(here[1], packet(3, 701, 6, seq -% 5, "", &b), 1011);
    try testing.expect(s.state == .connected);
    _ = try m.receive(here[1], packet(3, 701, 6, seq, "", &b), 1011);
    try testing.expect(s.state == .closed);
    m.release(s, 1012);
    m.sweep();
    try testing.expectEqual(0, m.sockets.items.len);
}

test "three that came later: sent again at once, and only what is missing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var prng: std.Random.DefaultPrng = .init(9);
    var m: utp.Mux = .{ .gpa = testing.allocator, .random = prng.random(), .max_sockets = 8 };
    defer m.deinit();
    var out: Catch = .{ .a = arena.allocator() };
    var b: [2000]u8 = undefined;
    const s = try m.connect(here[1], 0);
    _ = try m.flush(out.sink(), 0);
    try testing.expectEqual(0x41, out.list.items[0][0]);
    const id = field(out.list.items[0], 2);
    try testing.expectEqual(1, field(out.list.items[0], 16));
    _ = try m.receive(here[1], packet(2, id, 50, 1, "", &b), 1000);
    try testing.expect(s.state == .connected);
    s.window = 20 * utp.max_packet;
    const data: [8 * 1180]u8 = @splat('d');
    _ = try s.send(testing.allocator, &data);
    out.list.clearRetainingCapacity();
    _ = try m.flush(out.sink(), 2000);
    try testing.expectEqual(8, out.list.items.len);
    for (out.list.items, 2..) |x, n| {
        try testing.expectEqual(n, field(x, 16));
        try testing.expectEqual(id +% 1, field(x, 2));
        try testing.expectEqual(49, field(x, 18));
    }
    // 2 arrived; 3 is missing; 4 and 5 arrived: too early to tell.
    const Sack = struct {
        fn make(i: u16, mask: u8, buffer: []u8) []const u8 {
            const p = packet(2, i, 50, 2, &.{ 0, 4, mask, 0, 0, 0 }, buffer);
            buffer[1] = 1;
            return p;
        }
    };
    out.list.clearRetainingCapacity();
    _ = try m.receive(here[1], Sack.make(id, 0b011, &b), 50_000);
    _ = try m.flush(out.sink(), 50_000);
    try testing.expectEqual(0, out.list.items.len);
    const window = s.window;
    _ = try m.receive(here[1], Sack.make(id, 0b111, &b), 50_001);
    _ = try m.flush(out.sink(), 50_001);
    try testing.expectEqual(1, out.list.items.len);
    try testing.expectEqual(3, field(out.list.items[0], 16));
    try testing.expect(s.window <= window / 2 + 3000);
    // One byte long, as libtorrent sends it. Not again for the same news.
    _ = Sack.make(id, 0b1111, &b);
    b[21] = 1;
    _ = try m.receive(here[1], b[0..23], 50_002);
    try testing.expectEqual(null, s.out[7].bytes);
    _ = try m.flush(out.sink(), 50_002);
    try testing.expectEqual(1, out.list.items.len);
    // Which of the two arrived? The time says nothing.
    const rtt = s.rtt;
    _ = try m.receive(here[1], packet(2, id, 50, 7, "", &b), 90_000_000);
    try testing.expectEqual(rtt, s.rtt);
    m.release(s, 90_000_001);
}

test "nobody answers" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try Path.init(arena.allocator(), 3, .{});
    defer p.deinit();
    const s = try p.pair();
    while (!s[0].idle()) try p.step();
    p.how.loss = 1000;
    _ = try s[0].send(testing.allocator, "anyone?");
    const begun = p.now;
    const before = p.sent;
    while (s[0].state == .connected) try p.step();
    // Seven times, twice as long each time.
    try testing.expect(p.sent - before <= 8);
    try testing.expect(p.now - begun > 30_000_000 and p.now - begun < 120_000_000);
    const c = try p.ends[0].connect(here[1], p.clock(0));
    while (c.state == .connecting) try p.step();
    try testing.expect(c.state == .closed);
}

test "a full receiver is waited for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = try Path.init(arena.allocator(), 4, .{});
    defer p.deinit();
    const s = try p.pair();
    const data = try arena.allocator().alloc(u8, 4 << 20);
    @memset(data, 'q');
    var sent: usize = 0;
    const until = p.now + 200_000_000;
    while (p.now < until) {
        sent += try s[0].send(testing.allocator, data[sent..]);
        try p.step();
        try testing.expect(s[1].in.items.len <= 1023 * 1180);
    }
    try testing.expect(s[0].state == .connected);
    try testing.expect(s[1].in.items.len > 1000 * 1180);
    var got: usize = 0;
    while (got < data.len) {
        got += s[1].in.items.len;
        s[1].in.clearRetainingCapacity();
        sent += try s[0].send(testing.allocator, data[sent..]);
        try p.step();
    }
}

test "strangers cannot take all the places, nor all the memory" {
    var prng: std.Random.DefaultPrng = .init(9);
    var m: utp.Mux = .{ .gpa = testing.allocator, .random = prng.random(), .max_sockets = 100 };
    defer m.deinit();
    var b: [2000]u8 = undefined;
    for (0..1000) |i| _ = try m.receive(.{ .ip4 = .{ .bytes = .{ 40, 0, @intCast(i / 250), @intCast(i % 250) }, .port = 9 } }, packet(4, @intCast(i * 2), 1, 0, "", &b), 0);
    try testing.expectEqual(25, m.sockets.items.len);
    // Ten seconds later they are forgotten.
    var fixed: std.heap.ArenaAllocator = .init(testing.allocator);
    defer fixed.deinit();
    var out: Catch = .{ .a = fixed.allocator() };
    _ = try m.flush(out.sink(), 1);
    // One small answer for each.
    try testing.expectEqual(25, out.list.items.len);
    _ = try m.flush(out.sink(), 10_000_001);
    m.sweep();
    try testing.expectEqual(0, m.sockets.items.len);

    // Everything but the next one, from many.
    const payload: [1180]u8 = @splat('m');
    for (0..60) |i| {
        const id: u16 = @intCast(i * 2);
        _ = try m.receive(here[1], packet(4, id, 1, 0, "", &b), 0);
        const s = m.sockets.items[m.sockets.items.len - 1];
        _ = try m.receive(here[1], packet(2, id + 1, 2, s.oldest -% 1, "", &b), 0);
        try testing.expectEqual(s, m.accepted().?);
        for (3..1100) |n| _ = try m.receive(here[1], packet(0, id + 1, @intCast(n), s.oldest -% 1, &payload, &b), 0);
    }
    var held: usize = 0;
    for (m.sockets.items) |s| held += s.ahead_bytes;
    try testing.expect(held > 30 << 20 and held <= utp.max_held_in_all);
}

test "any packets in any order" {
    var prng: std.Random.DefaultPrng = .init(@import("config").rounds);
    const r = prng.random();
    for (0..@import("config").rounds) |_| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var out: Catch = .{ .a = arena.allocator() };
        var m: utp.Mux = .{ .gpa = testing.allocator, .random = r, .max_sockets = 6 };
        defer m.deinit();
        var now: u64 = r.int(u32);
        const mine = try m.connect(here[1], now);
        var b: [1300]u8 = undefined;
        for (0..200) |_| {
            now += r.uintLessThan(u64, 1) + (if (r.uintLessThan(u8, 10) == 0) r.uintLessThan(u64, 3_000_000) else 0);
            r.bytes(&b);
            var length = 20 + r.uintLessThan(usize, 60);
            if (r.uintLessThan(u8, 20) == 0) length = r.uintLessThan(usize, 20);
            b[0] = r.uintAtMost(u8, 5) << 4 | 1;
            b[1] = if (r.uintLessThan(u8, 3) == 0) 1 else 0;
            if (b[1] == 1) {
                b[20] = 0;
                b[21] = r.uintLessThan(u8, 10) * 4;
            }
            const x = m.sockets.items[r.uintLessThan(usize, m.sockets.items.len)];
            const near = struct {
                fn f(q: std.Random, n: u16) u16 {
                    return n -% 3 +% q.uintLessThan(u16, if (q.boolean()) 6 else 1100);
                }
            }.f;
            std.mem.writeInt(u16, b[2..4], if (b[0] >> 4 == 4) r.uintLessThan(u16, 4) else x.receive_id, .big);
            std.mem.writeInt(u16, b[16..18], near(r, x.ack), .big);
            std.mem.writeInt(u16, b[18..20], near(r, x.next_seq), .big);
            _ = try m.receive(x.to, b[0..length], now);
            if (r.boolean()) _ = try x.send(testing.allocator, b[0..r.uintLessThan(usize, 1300)]);
            if (r.uintLessThan(u8, 30) == 0 and x != mine and !x.inbound) m.release(x, now);
            _ = m.accepted();
            _ = try m.flush(out.sink(), now);
            m.sweep();
            for (m.sockets.items) |s| {
                // What is counted is what is there.
                var flight: usize = 0;
                var seq = s.oldest;
                while (seq != s.next_seq) : (seq +%= 1) {
                    const e = &s.out[seq % s.out.len];
                    if (e.bytes) |y| if (!e.lost) {
                        flight += y.len;
                    };
                }
                try testing.expectEqual(flight, s.in_flight);
                var ahead: usize = 0;
                for (s.ahead) |y| if (y) |z| {
                    ahead += z.len;
                };
                try testing.expectEqual(ahead, s.ahead_bytes);
            }
        }
    }
}

test "strangers who only begin do not keep others out" {
    var prng: std.Random.DefaultPrng = .init(4);
    var m: utp.Mux = .{ .gpa = testing.allocator, .random = prng.random(), .max_sockets = 64 };
    defer m.deinit();
    var b: [100]u8 = undefined;
    // One host has two of the sixteen places, and the first who came is not put out by it.
    for (0..40) |i| try testing.expectEqual(i < 2, try m.receive(.{ .ip4 = .{ .bytes = .{ 30, 0, 0, 1 }, .port = @intCast(i + 1) } }, packet(4, 700, 1, 0, "", &b), 1000 + i));
    try testing.expectEqual(2, m.sockets.items.len);
    // Many hosts, as many as somebody cares to make up: the oldest goes.
    for (0..200) |i| try testing.expect(try m.receive(.{ .ip4 = .{ .bytes = .{ 31, 0, 0, @intCast(i) }, .port = 9 } }, packet(4, 700, 1, 0, "", &b), 2000 + i));
    try testing.expectEqual(16, m.sockets.items.len);
    const me: Address = .{ .ip4 = .{ .bytes = .{ 32, 0, 0, 1 }, .port = 9 } };
    try testing.expect(try m.receive(me, packet(4, 700, 1, 0, "", &b), 3000));
    const seq = m.sockets.items[m.sockets.items.len - 1].next_seq;
    for (0..15) |i| try testing.expect(try m.receive(.{ .ip4 = .{ .bytes = .{ 33, 0, 0, @intCast(i) }, .port = 9 } }, packet(4, 700, 1, 0, "", &b), 3001 + i));
    try testing.expect(try m.receive(me, packet(0, 701, 2, seq -% 1, "x", &b), 3100));
    try testing.expect(m.accepted() != null);
}
