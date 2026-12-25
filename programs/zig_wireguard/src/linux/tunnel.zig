//! One WireGuard interface on Linux: moves packets between a TUN device, two UDP sockets and a
//! `Device`, on one thread.

const std = @import("std");
const linux = std.os.linux;
const wg = @import("zig_wireguard");
const sys = @import("sys.zig");
const config = wg.config;

pub const default_mtu = 1420;
/// Packets taken from one source before the others get a turn.
const batch = 64;

pub const Tunnel = struct {
    tun: sys.Fd,
    v4: sys.Fd,
    /// Null on a system without IPv6.
    v6: ?sys.Fd,
    signals: sys.Fd,
    device: wg.Device,
    port: u16,
    lost_sends: u64 = 0,
    in: [65535]u8 = undefined,
    out: [65535 + wg.wire.data_max_overhead]u8 = undefined,

    /// Creates and configures the interface. On error nothing is left behind: the interface
    /// goes when its descriptor is closed, and takes its addresses and routes with it.
    pub fn init(t: *Tunnel, gpa: std.mem.Allocator, name: []const u8, c: *const config.Config) !void {
        const mtu = c.mtu orelse default_mtu;
        if (c.table == .auto) for (c.peers) |p| for (p.allowed_ips) |a| {
            // wg-quick needs policy routing for this. Refuse before touching anything.
            if (a.cidr == 0) return error.DefaultRouteNeedsTableOff;
        };
        const now = try sys.now();
        t.device = try .init(gpa, .{
            .private_key = c.private_key,
            .random = sys.random,
            .mtu = mtu,
            .max_peers = config.max_peers,
            .max_allowed_ips = config.max_prefixes,
        });
        errdefer t.device.deinit();
        for (c.peers) |p| {
            const id = try t.device.addPeer(now, .{
                .public_key = p.public_key,
                .preshared_key = p.preshared_key,
                .endpoint = p.endpoint,
                .persistent_keepalive = p.persistent_keepalive,
            });
            for (p.allowed_ips) |a| try t.device.addAllowedIp(id, a);
        }

        t.signals = try sys.openSignals();
        errdefer t.signals.close();
        try t.openSockets(c);
        errdefer {
            t.v4.close();
            if (t.v6) |f| f.close();
        }
        t.tun = try sys.openTun(name);
        errdefer t.tun.close();
        try t.configure(name, c, mtu);
        t.lost_sends = 0;
    }

    fn openSockets(t: *Tunnel, c: *const config.Config) !void {
        // With no port asked for, the one the kernel gives IPv4 may be taken for IPv6.
        var tries: usize = if (c.listen_port == 0) 8 else 1;
        while (true) {
            tries -= 1;
            t.v4 = try sys.openUdp(.v4, c.listen_port, c.fwmark);
            errdefer t.v4.close();
            t.port = try sys.localPort(t.v4);
            t.v6 = sys.openUdp(.v6, t.port, c.fwmark) catch |e| switch (e) {
                error.Unsupported => null,
                error.Busy => {
                    if (tries == 0) return e;
                    t.v4.close();
                    continue;
                },
                else => return e,
            };
            return;
        }
    }

    fn configure(t: *Tunnel, name: []const u8, c: *const config.Config, mtu: u16) !void {
        _ = t;
        var nl = try sys.Netlink.open();
        defer nl.close();
        const link = try sys.Netlink.index(name);
        try nl.up(link, mtu);
        for (c.addresses) |a| try nl.addAddress(link, a);
        if (c.table == .off) return;
        for (c.peers) |p| for (p.allowed_ips) |a| {
            // One that an address of the interface already covers exactly is not an error.
            nl.addRoute(link, masked(a)) catch |e| if (e != error.Exists) return e;
        };
    }

    /// The kernel refuses a route whose host bits are not zero.
    fn masked(p: wg.Prefix) wg.Prefix {
        var out = p;
        switch (out.ip) {
            inline else => |*a| for (a, 0..) |*b, i| {
                const keep = p.cidr -| @min(i * 8, 255);
                if (keep < 8) b.* &= ~(@as(u8, 0xff) >> @intCast(keep));
            },
        }
        return out;
    }

    pub fn deinit(t: *Tunnel) void {
        t.tun.close();
        t.v4.close();
        if (t.v6) |f| f.close();
        t.signals.close();
        t.device.deinit();
        std.crypto.secureZero(u8, &t.in);
        std.crypto.secureZero(u8, &t.out);
    }

    /// Until SIGINT or SIGTERM. `on_status` is called on SIGUSR1.
    pub fn run(t: *Tunnel, on_status: *const fn (*Tunnel) void) !void {
        while (true) {
            var now = try sys.now();
            if (t.device.nextDeadline()) |d| if (d <= now.mono) try t.device.tick(now);
            try t.drain(now);

            const readable = linux.POLL.IN;
            var fds = [_]linux.pollfd{
                .{ .fd = t.signals.fd, .events = readable, .revents = 0 },
                .{ .fd = t.tun.fd, .events = readable, .revents = 0 },
                .{ .fd = t.v4.fd, .events = readable, .revents = 0 },
                // A negative descriptor is skipped.
                .{ .fd = if (t.v6) |f| f.fd else -1, .events = readable, .revents = 0 },
            };
            const rc = linux.poll(&fds, fds.len, t.timeout(now.mono));
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.SystemError,
            }
            now = try sys.now();
            if (fds[0].revents != 0) while (try sys.readSignal(t.signals)) |s| switch (s) {
                .stop => return,
                .status => on_status(t),
            };
            // Someone else deleted the interface.
            if (fds[1].revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) return error.InterfaceGone;
            if (fds[2].revents != 0) try t.fromNetwork(now, t.v4);
            if (fds[3].revents != 0) try t.fromNetwork(now, t.v6.?);
            if (fds[1].revents != 0) try t.fromTun(now);
        }
    }

    fn timeout(t: *const Tunnel, mono: u64) i32 {
        const d = t.device.nextDeadline() orelse return -1;
        // Rounded up, so the deadline has passed when poll returns.
        const ms = (d -| mono) / std.time.ns_per_ms + 1;
        return @intCast(@min(ms, 3_600_000));
    }

    fn transmit(t: *Tunnel, x: wg.device.Transmit) void {
        const f = switch (x.to) {
            .v4 => t.v4,
            .v6 => t.v6 orelse {
                t.lost_sends += 1;
                return;
            },
        };
        if (!sys.transmit(f, x.to, x.bytes)) t.lost_sends += 1;
    }

    fn drain(t: *Tunnel, now: wg.Now) !void {
        while (try t.device.pollTransmit(now, &t.out)) |x| t.transmit(x);
    }

    fn fromNetwork(t: *Tunnel, now: wg.Now, f: sys.Fd) !void {
        for (0..batch) |_| {
            const d = (try sys.receive(f, &t.in)) orelse break;
            const got = t.device.receive(now, d.from, d.bytes, &t.out) catch |e| switch (e) {
                // Out of memory loses this datagram, not the tunnel.
                error.OutOfMemory => continue,
                else => return e,
            };
            switch (got) {
                .packet => |p| {
                    // A full TUN queue loses the packet, as a full link would.
                    _ = linux.write(t.tun.fd, p.bytes.ptr, p.bytes.len);
                },
                .none, .dropped => {},
            }
            try t.drain(now);
        }
    }

    fn fromTun(t: *Tunnel, now: wg.Now) !void {
        for (0..batch) |_| {
            const n = (try t.tun.read(&t.in)) orelse break;
            const sent = t.device.send(now, t.in[0..n], &t.out) catch |e| switch (e) {
                error.OutOfMemory => continue,
                else => return e,
            };
            switch (sent) {
                .transmit => |x| t.transmit(x),
                .queued, .dropped => {},
            }
        }
        try t.drain(now);
    }
};
