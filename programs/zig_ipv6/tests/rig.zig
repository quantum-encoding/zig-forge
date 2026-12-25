//! A host under test with its clock and a record of what it sends.

const std = @import("std");
const ipv6 = @import("zig_ipv6");
const vectors = @import("vectors.zig");

const t = std.testing;
const packet = ipv6.packet;

pub const host_mac: ipv6.Mac = .{ 2, 0, 0, 0, 0, 1 };
pub const router_mac: ipv6.Mac = .{ 2, 0, 0, 0, 0, 0xfe };
pub const other_mac: ipv6.Mac = .{ 2, 0, 0, 0, 0, 0x77 };
pub const host_ll = vectors.ip("fe80::ff:fe00:1");
pub const router_ll = vectors.ip("fe80::fe");

pub const Host = ipv6.Host(.{});

pub const Sent = struct {
    at: u64,
    frame: []const u8,

    pub fn ip(s: Sent) packet.Packet {
        return packet.Packet.parse(s.frame[14..]) catch @panic("the host sent something that is not IPv6");
    }

    /// The ICMPv6 type, or 0.
    pub fn icmp(s: Sent) u8 {
        const p = s.ip();
        const u = switch (packet.walk(p, .{})) {
            .upper => |u| u,
            else => return 0,
        };
        return if (u.protocol == packet.proto.icmpv6) p.bytes[u.offset] else 0;
    }

    /// The target of a solicitation or advertisement.
    pub fn target(s: Sent) ipv6.Address {
        return .{ .bytes = s.frame[14 + 40 + 8 ..][0..16].* };
    }
};

pub const Rig = struct {
    arena: std.heap.ArenaAllocator,
    h: *Host,
    now: u64 = 0,
    sent: std.ArrayList(Sent) = .empty,
    /// The last event.
    event: ?ipv6.host.Event = null,

    pub const Options = struct {
        seed: u8 = 1,
        dad_transmits: u8 = 1,
        temporary: bool = false,
        identifier: ipv6.addrconf.Identifier = .eui64,
        /// Run until detection and router solicitation are over, and forget what was sent.
        settled: bool = true,
        now: u64 = 0,
    };

    pub fn init(o: Options) !Rig {
        var r: Rig = .{ .arena = .init(t.allocator), .h = undefined, .now = o.now };
        r.h = try r.arena.allocator().create(Host);
        r.h.init(o.now, .{
            .seed = @splat(o.seed),
            .addresses = .{
                .mac = host_mac,
                .dad_transmits = o.dad_transmits,
                .temporary = o.temporary,
                .identifier = o.identifier,
            },
        });
        if (o.settled) {
            try r.run(20_000);
            r.sent = .empty;
        }
        return r;
    }

    pub fn deinit(r: *Rig) void {
        r.arena.deinit();
    }

    fn drain(r: *Rig) !void {
        const a = r.arena.allocator();
        while (r.h.nextFrame()) |f| try r.sent.append(a, .{ .at = r.now, .frame = try a.dupe(u8, f) });
    }

    /// Do what is due now.
    pub fn settle(r: *Rig) !void {
        try r.drain();
        while (r.h.poll(r.now)) |e| {
            r.event = e;
            try r.drain();
        }
        try r.drain();
        // Nothing may be left that is due already, or the caller would spin.
        if (r.h.nextDeadline()) |at| try t.expect(at > r.now);
    }

    /// Let `ms` pass, waking up exactly when the host asks.
    pub fn run(r: *Rig, ms: u64) !void {
        const end = r.now + ms;
        while (true) {
            try r.settle();
            const next = r.h.nextDeadline() orelse end;
            if (next > end) break;
            r.now = next;
        }
        r.now = end;
    }

    pub fn receive(r: *Rig, frame: []const u8) !void {
        r.event = null;
        if (r.h.receive(r.now, frame)) |e| r.event = e;
        try r.settle();
    }

    /// Receive one of scapy's messages.
    pub fn message(r: *Rig, name: []const u8) !void {
        var buf: [2048]u8 = undefined;
        try r.receive(vectors.message(name, &buf));
    }

    /// The only frame sent since the last call.
    pub fn one(r: *Rig) !Sent {
        try t.expectEqual(1, r.sent.items.len);
        return r.sent.pop().?;
    }

    pub fn none(r: *Rig) !void {
        try t.expectEqual(0, r.sent.items.len);
    }

    pub fn forget(r: *Rig) void {
        r.sent = .empty;
    }

    pub fn expectSent(r: *Rig, name: []const u8) !void {
        var buf: [2048]u8 = undefined;
        errdefer std.debug.print("expected: {s}\n", .{name});
        try t.expectEqualSlices(u8, vectors.message(name, &buf), (try r.one()).frame);
    }

    /// Make a neighbor known, and confirmed for good.
    pub fn neighbor(r: *Rig, addr: ipv6.Address, mac: ipv6.Mac) void {
        r.h.neighbors.reachable_ms = std.math.maxInt(u32);
        _ = r.h.neighbors.learn(r.now, addr, mac);
        r.h.neighbors.confirm(r.now, addr);
    }

    pub fn udp(r: *Rig, dst: ipv6.Address) ipv6.host.SendError!void {
        return r.h.send(r.now, .{ .dst = dst, .protocol = 17, .checksum_at = 6 }, &.{ 0, 9, 0, 9, 0, 8, 0, 0 });
    }

    /// Whether a packet to `dst` goes out at once, and to which link-layer address.
    pub fn hop(r: *Rig, dst: ipv6.Address) !?ipv6.Mac {
        r.forget();
        try r.udp(dst);
        try r.drain();
        defer r.forget();
        for (r.sent.items) |s| if (s.ip().header.dst.eql(dst) and s.icmp() == 0) return s.frame[0..6].*;
        return null;
    }
};
