//! A DHCPv6 client and server joined by function calls.

const std = @import("std");
const dhcp = @import("zig_dhcp");
const ipv6 = @import("zig_ipv6");
const world = @import("world.zig");
const v6 = dhcp.v6;
const message = v6.message;
const Address = ipv6.Address;
const gpa = std.testing.allocator;

pub const mac: ipv6.Mac = .{ 2, 0, 0, 0, 0, 1 };
pub const server_duid = [_]u8{ 0, 3, 0, 1, 2, 0, 0, 0, 0, 0xaa };
pub const client_address: Address = .fromGroups(.{ 0xfe80, 0, 0, 0, 0, 0xff, 0xfe00, 1 });
pub var prng: std.Random.DefaultCsprng = .init(@splat(11));

pub fn a(comptime s: []const u8) Address {
    return comptime Address.parse(s) catch unreachable;
}
pub fn p(comptime s: []const u8) ipv6.Prefix {
    return comptime ipv6.Prefix.parse(s) catch unreachable;
}

pub const base: v6.server.Subnet = .{
    .net = p("2001:db8:1::/64"),
    .link = 0,
    .ranges = &.{.{ .first = a("2001:db8:1::1000"), .last = a("2001:db8:1::ffff:ffff:ffff") }},
    .delegations = &.{.{ .from = p("2001:db8:8000::/40"), .len = 56 }},
    .lease = 3600,
    .dns = &.{ a("2001:db8::53"), a("fd00::53") },
    .search = &.{ "example.net", "example.org" },
};

pub fn startServer(d: *world.Disk, subnets: []const v6.server.Subnet, now: u64) !v6.Server {
    const copy = try gpa.dupe(u8, d.file.items);
    defer gpa.free(copy);
    var r: world.Records = .{ .bytes = copy };
    return v6.Server.init(gpa, .{ .subnets = subnets, .duid = &server_duid, .seed = @splat(7), .now = now, .storage = d.storage() }, &r);
}

pub const Wire = struct {
    /// Milliseconds.
    now: u64 = 1_000_000,
    client: v6.Client,
    server: ?*v6.Server,
    sent: std.ArrayList(message.Type) = .empty,
    /// The last message the client sent.
    last: [message.max_len]u8 = undefined,
    last_len: usize = 0,
    held: ?v6.client.Lease = null,
    lost: ?dhcp.client.Lost = null,
    settings: ?v6.client.Settings = null,
    renewals: usize = 0,

    pub fn deinit(w: *Wire) void {
        w.sent.deinit(gpa);
    }
    pub fn drain(w: *Wire) !void {
        var buf: [message.max_len]u8 = undefined;
        while (w.client.poll(w.now, &buf)) |o| switch (o) {
            .event => |e| switch (e) {
                .bound => |l| w.held = l.*,
                .renewed => |l| {
                    w.held = l.*;
                    w.renewals += 1;
                },
                .lost => |l| {
                    w.held = null;
                    w.lost = l.why;
                },
                .settings => |s| w.settings = s.*,
            },
            .send => |m| {
                try w.sent.append(gpa, (try message.Message.parse(m)).type);
                @memcpy(w.last[0..m.len], m);
                w.last_len = m.len;
                const s = w.server orelse continue;
                var out: [message.max_len]u8 = undefined;
                const r = s.receive(w.now / 1000, .{ .link = 0, .src = client_address, .multicast = true, .payload = m }, &out) orelse continue;
                try std.testing.expectEqual(message.client_port, r.port);
                w.client.receive(w.now, r.payload);
            },
        };
    }
    /// Until `end`, or for ever short of it.
    pub fn run(w: *Wire, end: u64) !void {
        while (true) {
            try w.drain();
            const next = w.client.nextDeadline();
            if (next > end) break;
            // Time never stands still: a deadline that is not in the future is a loop.
            try std.testing.expect(next > w.now);
            w.now = next;
        }
        w.now = end;
    }
    pub fn count(w: *const Wire, t: message.Type) usize {
        var n: usize = 0;
        for (w.sent.items) |x| n += @intFromBool(x == t);
        return n;
    }
    pub fn message_(w: *const Wire) !message.Message {
        return .parse(w.last[0..w.last_len]);
    }
};

pub const Setup = struct {
    disk: world.Disk = .{},
    server: v6.Server = undefined,
    subnets: [1]v6.server.Subnet = undefined,
    wire: Wire = undefined,

    pub fn init(s: *Setup, o: v6.client.Options, subnet: v6.server.Subnet) !void {
        s.subnets = .{subnet};
        s.server = try startServer(&s.disk, &s.subnets, 1000);
        s.wire = .{ .client = try .init(o, prng.random()), .server = &s.server };
        s.wire.client.start(s.wire.now);
    }
    pub fn deinit(s: *Setup) void {
        s.wire.deinit();
        s.server.deinit(gpa);
        s.disk.deinit();
    }
};
