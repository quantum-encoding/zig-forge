const std = @import("std");
const dhcp = @import("zig_dhcp");
const world = @import("world.zig");
const options = @import("options");
const message = dhcp.message;
const frame = dhcp.frame;
const testing = std.testing;
const subnet = @import("sim_test.zig").subnet;

const codes = [_]u8{ 0, 1, 3, 6, 12, 15, 26, 28, 42, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 82, 119, 121, 255 };

/// Mostly well-formed: random options with lengths and values near those that matter.
fn invent(random: std.Random, xid: u32, mac: dhcp.ip4.Mac, op: u8, buf: *[message.max_len]u8) []u8 {
    random.bytes(buf[0..240]);
    buf[0..4].* = .{ op, 1, 6, 0 };
    std.mem.writeInt(u32, buf[4..8], xid, .big);
    buf[28..34].* = mac;
    for ([_]usize{ 12, 16, 20, 24 }) |at| buf[at..][0..4].* = if (random.boolean()) @splat(0) else .{ 192, 0, 2, 95 + random.uintLessThan(u8, 20) };
    buf[236..240].* = .{ 99, 130, 83, 99 };
    var at: usize = 240;
    if (random.uintLessThan(u8, 10) != 0) {
        buf[240..243].* = .{ 53, 1, random.intRangeAtMost(u8, 1, 8) };
        buf[243..249].* = .{ 54, 4, 192, 0, 2, 1 };
        buf[249..255].* = .{ 51, 4, 0, 0, random.int(u8), random.int(u8) };
        at = 255;
    }
    for (0..random.uintLessThan(usize, 12)) |_| {
        const n: usize = switch (random.uintLessThan(u8, 4)) {
            0 => 4,
            1 => random.uintLessThan(usize, 10),
            2 => random.uintLessThan(usize, 256),
            else => random.uintLessThan(usize, 3),
        };
        if (at + 2 + n > buf.len) break;
        buf[at] = codes[random.uintLessThan(usize, codes.len)];
        buf[at + 1] = @intCast(n);
        switch (random.uintLessThan(u8, 3)) {
            0 => random.bytes(buf[at + 2 ..][0..n]),
            1 => for (buf[at + 2 ..][0..n]) |*b| {
                b.* = ([_]u8{ 0, 1, 3, 'a', '.', 0xc0, 32, 192, 2, 255 })[random.uintLessThan(usize, 10)];
            },
            else => for (buf[at + 2 ..][0..n], 0..) |*b, i| {
                b.* = ([_]u8{ 192, 0, 2, 100 })[i % 4];
            },
        }
        at += 2 + n;
    }
    // Sometimes damage, sometimes a cut.
    if (random.uintLessThan(u8, 4) == 0) for (0..random.uintLessThan(usize, 4)) |_| {
        buf[random.uintLessThan(usize, at)] = random.int(u8);
    };
    return buf[0..if (random.uintLessThan(u8, 8) == 0) random.uintAtMost(usize, at) else at];
}

/// The octets at the very end of a page, with an unreadable page behind them.
pub const Edge = struct {
    memory: []align(std.heap.page_size_min) u8,
    const page = std.heap.page_size_max;

    pub fn init() !Edge {
        const m = try std.posix.mmap(null, 3 * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        // PROT_NONE. Raw, as std has no portable wrapper.
        if (std.posix.errno(std.posix.system.mprotect(@ptrCast(@alignCast(m.ptr + 2 * page)), page, .{})) != .SUCCESS) return error.NoGuard;
        return .{ .memory = m };
    }
    pub fn deinit(e: Edge) void {
        std.posix.munmap(e.memory);
    }
    pub fn place(e: Edge, bytes: []const u8) []u8 {
        const to = e.memory[2 * page - bytes.len ..][0..bytes.len];
        @memcpy(to, bytes);
        return to;
    }
};

test "fuzz: a server under invented messages keeps its table and its promises" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed);
    const random = prng.random();
    const edge: Edge = try .init();
    defer edge.deinit();
    var disk: world.Disk = .{};
    defer disk.deinit();
    var s = try world.startServer(&disk, &.{subnet}, 0);
    defer s.deinit(testing.allocator);
    var now: u64 = 0;
    var answers: usize = 0;
    for (0..60_000 * options.fuzz) |_| {
        now += random.uintLessThan(u64, 30);
        var buf: [message.max_len]u8 = undefined;
        const mac: dhcp.ip4.Mac = .{ 2, 0, 0, 0, 0, random.uintLessThan(u8, 30) };
        const in = edge.place(invent(random, 1, mac, 1, &buf));
        var out: [message.max_len]u8 = undefined;
        if (s.receive(now, .{ .link = 0, .mac = if (random.boolean()) mac else null, .src = .zero, .payload = in }, &out)) |r| {
            answers += 1;
            const m = try message.Message.parse(r.payload);
            try testing.expect(r.payload.len >= 300 and r.payload.len <= message.max_len);
            if (m.type == .offer or m.type == .ack) if (!m.header.yiaddr.isZero()) try testing.expect(dhcp.server.mapped(m.header.yiaddr)[15] >= 100);
        }
    }
    try testing.expect(answers > 1000);
    // The counts agree with the table, and no client has two entries.
    var taken: u32 = 0;
    for (s.table.used(), 0..) |*e, i| {
        if (e.state == .leased or e.state == .declined) taken += 1;
        for (s.table.used()[0..i]) |*o| {
            try testing.expect(!std.mem.eql(u8, &e.address, &o.address));
            if (!e.owned(dhcp.table.no_key)) try testing.expect(!e.owned(o.key));
        }
    }
    try testing.expectEqual(taken, s.table.pools[0].taken);
    try testing.expect(s.table.len <= 10);
}

test "fuzz: a client under invented answers never takes a setting that was not checked" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 1);
    const random = prng.random();
    const edge: Edge = try .init();
    defer edge.deinit();
    var csprng: std.Random.DefaultCsprng = .init(@splat(1));
    var bound: usize = 0;
    for (0..3000 * options.fuzz) |_| {
        var c: dhcp.Client = try .init(.{ .mac = .{ 2, 0, 0, 0, 0, 1 }, .anonymous = random.boolean() }, csprng.random());
        var now: u64 = random.uintLessThan(u64, 1 << 40);
        c.start(now, if (random.boolean()) .of(192, 0, 2, 100) else null);
        var out: [frame.max_frame]u8 = undefined;
        for (0..40) |_| {
            while (c.poll(now, &out)) |o| switch (o) {
                .send => |f| try testing.expect(frame.parse(f, .verify) != null),
                .event => |e| switch (e) {
                    .bound, .renewed => |l| {
                        bound += 1;
                        try testing.expect(l.address.isHost() and l.len >= 8 and l.seconds >= 60);
                        try testing.expect(l.renew_at < l.rebind_at and l.rebind_at < l.expires_at or l.expires_at == dhcp.client.never);
                        for (l.dns.slice()) |a| try testing.expect(a.isHost());
                        for (l.routers.slice()) |a| try testing.expect(a.isHost());
                        if (l.domain) |*d| try testing.expect(dhcp.text.valid(d.slice()));
                        if (l.host_name) |*d| try testing.expect(dhcp.text.valid(d.slice()));
                        for (l.search.slice()) |*d| try testing.expect(dhcp.text.valid(d.slice()));
                        var text: [dhcp.resolv.max_len]u8 = undefined;
                        var w: std.Io.Writer = .fixed(&text);
                        try dhcp.resolv.write(l, "eth0", &w);
                    },
                    else => {},
                },
            };
            // Time goes on to the next deadline, or an answer comes.
            if (random.uintLessThan(u8, 3) == 0) {
                now = @max(now, @min(c.nextDeadline(), now + 1 << 32));
                continue;
            }
            const payload = invent(random, c.xid, c.options.mac, 2, out[frame.headers..]);
            if (payload.len >= 243 and random.uintLessThan(u8, 4) != 0) {
                // What the client waits for.
                payload[16..20].* = .{ 192, 0, 2, 100 };
                payload[242] = switch (c.state) {
                    .selecting => 2,
                    else => if (random.uintLessThan(u8, 5) == 0) 6 else 5,
                };
            }
            const f = edge.place(frame.wrapUdp(&out, .{ .src_mac = @splat(4), .dst_mac = c.options.mac, .src = subnet.server, .dst = .broadcast, .src_port = 67, .dst_port = 68, .payload = payload }));
            if (random.uintLessThan(u8, 10) == 0) f[random.uintLessThan(usize, f.len)] = random.int(u8);
            c.receive(now, f, if (random.boolean()) .verify else .trusted);
        }
    }
    try testing.expect(bound > 100);
}

test "fuzz: frames of random octets and every cut of a good one" {
    var prng: std.Random.DefaultPrng = .init(options.fuzz_seed +% 2);
    const edge: Edge = try .init();
    defer edge.deinit();
    var buf: [frame.max_frame]u8 = undefined;
    for (0..20_000 * options.fuzz) |_| {
        const n = prng.random().uintAtMost(usize, 120);
        prng.random().bytes(buf[0..n]);
        if (n > 24) {
            buf[12..15].* = .{ 8, if (prng.random().boolean()) 0 else 6, 0x45 };
            buf[23] = 17;
        }
        _ = frame.parse(edge.place(buf[0..n]), .trusted);
    }
    @memset(buf[42..142], 7);
    const good = frame.wrapUdp(&buf, .{ .src_mac = @splat(4), .dst_mac = @splat(2), .src = subnet.server, .dst = .broadcast, .src_port = 67, .dst_port = 68, .payload = buf[42..142] });
    try testing.expect(frame.parse(good, .verify) != null);
    for (0..good.len) |n| try testing.expect(frame.parse(edge.place(good[0..n]), .trusted) == null);
    for (14..good.len) |i| {
        const f = edge.place(good);
        f[i] ^= 0x10;
        try testing.expect(frame.parse(f, .verify) == null);
    }
}
