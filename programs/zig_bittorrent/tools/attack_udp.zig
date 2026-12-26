//! Strangers at the UDP port.
//!
//!     attack-udp dht|utp SECONDS SEED
//!
//! dht: hosts that ask, answer, announce and lie, against a ledger of what went to and came from
//! each address. One that has not answered a question sent to it gets no more octets than came from
//! it, and nothing is stored for a host without a token given to that same host in the last 20 minutes.
//!
//! utp: an honest pair over a line that loses, doubles and reorders, while strangers who know the
//! format, and their own connections' numbers, send anything. What arrives is what was sent, and
//! memory stays below a bound.

const std = @import("std");
const bt = @import("zig_bittorrent");
const Counter = @import("counter.zig").Counter;
const Address = bt.address.Address;
const Dht = bt.dht.Dht;

fn seconds() u64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @intCast(ts.sec);
}

const Grant = struct { token: [8]u8, at: u64 };

const Host = struct {
    address: Address,
    in: usize = 0,
    out: usize = 0,
    proved: bool = false,
    id: [20]u8,
    /// Questions it was sent and has not answered.
    asked: [4][4]u8 = undefined,
    asked_len: usize = 0,
    grants: std.ArrayList(Grant) = .empty,
};

const Ledger = struct {
    a: std.mem.Allocator,
    hosts: []Host,
    now: u64 = 1000,
    strangers: usize = 0,
    answers: usize = 0,

    fn at(l: *Ledger, to: Address) ?*Host {
        for (l.hosts) |*h| if (bt.address.eql(h.address, to)) return h;
        return null;
    }
    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) bool {
        const l: *Ledger = @ptrCast(@alignCast(ctx));
        const h = l.at(to) orelse {
            l.strangers += 1;
            return true;
        };
        l.answers += 1;
        h.out += bytes.len;
        if (!h.proved and h.out > h.in) std.debug.panic("{d} octets to one who sent {d} and answered nothing: {f}", .{ h.out, h.in, std.ascii.hexEscape(bytes, .lower) });
        if (std.mem.indexOf(u8, bytes, "5:token8:")) |i| h.grants.append(l.a, .{ .token = bytes[i + 9 ..][0..8].*, .at = l.now }) catch @panic("memory");
        if (std.mem.endsWith(u8, bytes, "1:y1:qe")) if (std.mem.lastIndexOf(u8, bytes, "1:t4:")) |i| {
            h.asked[h.asked_len % 4] = bytes[i + 5 ..][0..4].*;
            h.asked_len += 1;
        };
        return true;
    }
};

fn kept(d: *Dht) usize {
    var n: usize = 0;
    var it = d.torrents.valueIterator();
    while (it.next()) |x| n += x.peers.items.len;
    return n;
}

var questions: usize = 0;
var announced: usize = 0;
var refused: usize = 0;

fn dhtRound(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const ip6 = r.uintLessThan(u8, 3) == 0;
    var hosts: [24]Host = undefined;
    for (&hosts, 0..) |*h, i| {
        // Some share a host, with other ports.
        var x: Address = if (ip6) .{ .ip6 = .{ .bytes = undefined, .port = r.intRangeAtMost(u16, 1, 9) } } else .{ .ip4 = .{ .bytes = .{ 30, r.uintLessThan(u8, 3), 1, r.uintLessThan(u8, 9) }, .port = r.intRangeAtMost(u16, 1, 9) } };
        if (ip6) {
            x.ip6.bytes = @splat(0);
            x.ip6.bytes[0..2].* = .{ 0x26, 0 };
            x.ip6.bytes[7] = r.uintLessThan(u8, 9);
        }
        h.* = .{ .address = x, .id = if (r.boolean()) bt.dht.idFor(x, r) else @splat(@intCast(i)) };
    }
    var ledger: Ledger = .{ .a = a, .hosts = &hosts };
    const sink: bt.dht.Sink = .{ .ctx = &ledger, .sendFn = Ledger.send };
    var counter: Counter = .{ .under = gpa };
    var d: Dht = .init(counter.allocator(), null, .{ .ip6 = ip6, .max_torrents = 20, .max_peers = 20, .max_items = 20, .enforce = r.boolean() }, r, ledger.now);
    defer d.deinit();
    var buffer: [1500]u8 = undefined;
    for (0..3000) |_| {
        const h = ledger.at(hosts[r.uintLessThan(usize, hosts.len)].address).?;
        var w: std.Io.Writer = .fixed(&buffer);
        var hash: [20]u8 = @splat(r.uintLessThan(u8, 6));
        hash[0] = r.uintLessThan(u8, 4);
        const pad = if (r.uintLessThan(u8, 3) == 0) r.uintLessThan(usize, 900) else 0;
        const before = kept(&d);
        var right = true;
        switch (r.uintLessThan(u8, 10)) {
            0, 1, 2, 3 => {
                const name = ([_][]const u8{ "ping", "find_node", "get_peers", "get" })[r.uintLessThan(usize, 4)];
                try w.print("d1:ad2:id20:{s}9:info_hash20:{s}", .{ h.id, hash });
                if (pad != 0) {
                    try w.print("3:pad{d}:", .{pad});
                    try w.splatByteAll('x', pad);
                }
                try w.print("6:target20:{s}e1:q{d}:{s}", .{ hash, name.len, name });
                if (r.uintLessThan(u8, 5) == 0) try w.writeAll("2:roi1e");
                const n = r.uintLessThan(usize, 12);
                try w.print("1:t{d}:", .{n});
                try w.splatByteAll('t', n);
                try w.writeAll("1:y1:qe");
                questions += 1;
            },
            4, 5, 6 => {
                // A token of its own, of another, of long ago, or none that ever was.
                const from = if (r.uintLessThan(u8, 3) != 0) h else &hosts[r.uintLessThan(usize, hosts.len)];
                var token: [8]u8 = undefined;
                r.bytes(&token);
                if (from.grants.items.len != 0) token = from.grants.items[r.uintLessThan(usize, from.grants.items.len)].token;
                right = false;
                for (&hosts) |*x| if (bt.address.eql(bt.address.withPort(x.address, 0), bt.address.withPort(h.address, 0))) for (x.grants.items) |g| {
                    if (std.mem.eql(u8, &g.token, &token) and ledger.now - g.at <= 20 * 60 * 1000 + 20_000) right = true;
                };
                try w.print("d1:ad2:id20:{s}12:implied_porti{d}e9:info_hash20:{s}4:porti{d}e5:token8:{s}e1:q13:announce_peer1:t2:aa1:y1:qe", .{ h.id, r.uintLessThan(u8, 2), hash, r.int(u16), token });
            },
            7, 8 => {
                if (h.asked_len == 0) continue;
                var t = h.asked[r.uintLessThan(usize, @min(h.asked_len, 4))];
                if (r.uintLessThan(u8, 3) == 0) {
                    r.bytes(&t);
                } else {
                    // Only what is right, and in time, counts as an answer; more is not held against it.
                    h.proved = true;
                }
                try w.print("d1:rd2:id20:{s}e1:t4:{s}1:y1:re", .{ h.id, t });
            },
            else => {
                r.bytes(buffer[0..200]);
                w.end = r.uintLessThan(usize, 200);
                if (w.end > 0) buffer[0] = 'd';
            },
        }
        h.in += w.end;
        try d.receive(h.address, w.buffered(), sink, ledger.now);
        const after = kept(&d);
        if (!right) {
            if (after > before) @panic("stored without a token");
            refused += 1;
        } else if (after > before) announced += 1;
        if (counter.held > 2 << 20) @panic("too much memory");
        while (d.nextEvent()) |_| {}
        if (r.uintLessThan(u8, 8) == 0) {
            const until = ledger.now + if (r.uintLessThan(u8, 50) == 0) r.uintLessThan(u64, 15 * 60 * 1000) else r.uintLessThan(u64, 1000);
            // Its own questions, to nodes it knows, are not answers to anybody.
            for (&hosts) |*x| if (!x.proved) {
                x.in += 1 << 40;
            };
            while (ledger.now < until) {
                ledger.now = @min(until, ledger.now + 10_000);
                try d.tick(sink, ledger.now);
            }
            for (&hosts) |*x| if (!x.proved) {
                x.in -= 1 << 40;
                if (x.out > x.in) x.in = x.out;
            };
        }
    }
}

const Air = struct {
    const Datagram = struct { to: u8, from: Address, bytes: []u8 };
    gpa: std.mem.Allocator,
    r: std.Random,
    list: std.ArrayList(Datagram) = .empty,
    /// Who sends.
    me: Address = undefined,

    fn send(ctx: *anyopaque, to: Address, bytes: []const u8) bool {
        const x: *Air = @ptrCast(@alignCast(ctx));
        const copies: usize = switch (x.r.uintLessThan(u8, 12)) {
            0 => 0,
            1 => 2,
            else => 1,
        };
        for (0..copies) |_| x.list.append(x.gpa, .{ .to = to.ip4.bytes[3], .from = x.me, .bytes = x.gpa.dupe(u8, bytes) catch @panic("memory") }) catch @panic("memory");
        return true;
    }
};

fn place(i: u8) Address {
    return .{ .ip4 = .{ .bytes = .{ 30, 0, 0, i }, .port = 7 } };
}

var moved: usize = 0;
var worst: usize = 0;
var again: usize = 0;
var broken: usize = 0;

fn utpRound(gpa: std.mem.Allocator, seed: u64) !void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    var air: Air = .{ .gpa = gpa, .r = r };
    defer {
        for (air.list.items) |x| gpa.free(x.bytes);
        air.list.deinit(gpa);
    }
    var counter: Counter = .{ .under = gpa };
    var muxes: [2]bt.utp.Mux = undefined;
    for (&muxes) |*m| m.* = .{ .gpa = counter.allocator(), .random = r, .max_sockets = 40 };
    defer for (&muxes) |*m| m.deinit();
    var now: u64 = 5_000_000;
    var given_up: usize = 0;
    var from = try muxes[0].connect(place(1), now);
    var into: ?*bt.utp.Socket = null;
    const total = 1 + r.uintLessThan(usize, 300_000);
    const data = try gpa.alloc(u8, total);
    defer gpa.free(data);
    r.bytes(data);
    var given: usize = 0;
    var got: usize = 0;
    // What the muxes sent to strangers 2 to 9 last: number and place in the order.
    var known: [10]?[20]u8 = @splat(null);
    var others: std.ArrayList(*bt.utp.Socket) = .empty;
    defer others.deinit(gpa);
    var step: usize = 0;
    while (got < total) : (step += 1) {
        if (from.state == .closed) {
            // Each packet of the beginning may be lost, but not again and again.
            // Seven losses one after the other end a connection too, once in 100,000 rounds.
            if (into != null and from.timeouts > 6) {
                broken += 1;
                return;
            }
            if (into != null or given_up == 5) std.debug.panic("closed at step {d}, {d} of {d}, honest one there: {}, {d} timeouts", .{ step, got, total, into != null, from.timeouts });
            given_up += 1;
            again += 1;
            muxes[0].release(from, now);
            from = try muxes[0].connect(place(1), now);
            given = 0;
        }
        if (step > 200_000) std.debug.panic("it never arrives: {d} of {d}, {t}", .{ got, total, from.state });
        given += try from.send(muxes[0].gpa, data[given..]);
        for (&muxes, 0..) |*m, i| {
            air.me = place(@intCast(i));
            _ = try m.flush(.{ .ctx = &air, .sendFn = Air.send }, now);
            m.sweep();
        }
        for (0..r.uintLessThan(usize, 30)) |_| {
            if (air.list.items.len == 0) break;
            const x = air.list.orderedRemove(if (r.uintLessThan(u8, 8) == 0) r.uintLessThan(usize, @min(air.list.items.len, 20)) else 0);
            defer gpa.free(x.bytes);
            if (x.to < 2) {
                _ = try muxes[x.to].receive(x.from, x.bytes, now);
            } else if (x.bytes.len >= 20) known[x.to] = x.bytes[0..20].*;
        }
        // Strangers.
        for (0..r.uintLessThan(usize, 4)) |_| {
            const who = r.intRangeLessThan(u8, 2, 10);
            var b: [1400]u8 = undefined;
            r.bytes(&b);
            const length = if (r.boolean()) 20 + r.uintLessThan(usize, 40) else r.uintLessThan(usize, b.len);
            b[0] = r.uintLessThan(u8, 5) << 4 | 1;
            b[1] = if (r.uintLessThan(u8, 3) == 0) r.uintLessThan(u8, 3) else 0;
            if (known[who]) |k| if (r.uintLessThan(u8, 8) != 0) {
                // On its own connection, near the place where it is.
                const id = std.mem.readInt(u16, k[2..4], .big);
                std.mem.writeInt(u16, b[2..4], id +% 1, .big);
                std.mem.writeInt(u16, b[16..18], std.mem.readInt(u16, k[18..20], .big) +% r.uintLessThan(u16, 4), .big);
                std.mem.writeInt(u16, b[18..20], std.mem.readInt(u16, k[16..18], .big) -% r.uintLessThan(u16, 3), .big);
            };
            _ = try muxes[1].receive(place(who), b[0..length], now);
        }
        while (muxes[1].accepted()) |s| {
            if (s.to.ip4.bytes[3] == 0) into = s else try others.append(gpa, s);
        }
        while (others.items.len > 6) muxes[1].release(others.orderedRemove(0), now);
        if (into) |s| {
            const n = s.in.items.len;
            if (n > total - got or !std.mem.eql(u8, s.in.items, data[got..][0..n])) @panic("something else arrives");
            got += n;
            s.in.clearRetainingCapacity();
            if (s.state == .closed or s.ended) if (got < total) @panic("closed by strangers");
        }
        worst = @max(worst, counter.held);
        if (counter.held > 48 << 20) @panic("too much memory");
        now += r.uintLessThan(u64, 40_000);
    }
    moved += total;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const end = seconds() + try std.fmt.parseInt(u64, args[2], 10);
    const base = try std.fmt.parseInt(u64, args[3], 10) << 32;
    const dht = std.mem.eql(u8, args[1], "dht");
    var n: u64 = 0;
    while (seconds() < end) : (n += 1) {
        errdefer std.debug.print("round {d}\n", .{n});
        if (dht) try dhtRound(init.gpa, base + n) else try utpRound(init.gpa, base + n);
    }
    if (dht) {
        std.debug.print("{d} rounds: {d} questions, {d} announcements kept, {d} without a right token refused\n", .{ n, questions, announced, refused });
    } else std.debug.print("{d} rounds: {d} MiB arrived, {d} KiB held at most, {d} times connected again, {d} broken by loss\n", .{ n, moved >> 20, worst >> 10, again, broken });
}
