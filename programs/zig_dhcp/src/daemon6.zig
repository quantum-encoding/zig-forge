//! The loops of the DHCPv6 client and server on Linux.

const std = @import("std");
const linux = std.os.linux;
const dhcp = @import("zig_dhcp");
const sys = @import("linux.zig");
const main = @import("main.zig");
const daemon = @import("daemon.zig");
const v6 = dhcp.v6;
const message = v6.message;
const Address = v6.Address;
const Lease = v6.client.Lease;
const never = v6.client.never;
const say = daemon.say;
const must = daemon.must;
const warn = daemon.warn;
const refuse = main.refuse;

// ---- client ----

const Run = struct {
    a: std.mem.Allocator,
    o: main.Client6Options,
    interface: sys.Interface,
    netlink: sys.Netlink,
    resolv: ?sys.File,
    client: v6.Client,
    udp: ?sys.Udp6 = null,
    /// As configured on the interface.
    current: Lease = .{},
    now: u64,
    /// The interface has a link-local address that can be sent from.
    ready: bool = false,
    /// For `--once`: configured, and no other host has the address.
    done: bool = false,

    fn bound(r: *Run, l: *const Lease, event: [:0]const u8) void {
        for (l.items.slice()) |*i| {
            say("{s} {f}/{d} for {d} s", .{ event, i.address, i.len, left(i.valid_until, r.now) });
            if (r.o.configure and i.kind == .address)
                warn("cannot set the address", r.netlink.setAddress6(r.interface.index, i.address, left(i.preferred_until, r.now), left(i.valid_until, r.now)));
        }
        r.unconfigure(l);
        r.current = l.*;
        r.write(&l.settings);
        r.script(event, l, &l.settings);
        r.done = !r.o.configure or for (l.items.slice()) |*i| {
            if (i.kind == .address) break false;
        } else true;
    }

    fn lost(r: *Run, l: *const Lease, why: dhcp.client.Lost) void {
        say("lost: {t}", .{why});
        r.script("lost", l, &l.settings);
        r.unconfigure(null);
        r.current = .{};
    }

    /// Take away what is not in `new`.
    fn unconfigure(r: *Run, new: ?*const Lease) void {
        if (!r.o.configure) return;
        next: for (r.current.items.slice()) |*i| {
            if (i.kind != .address) continue;
            if (new) |n| for (n.items.slice()) |*k| if (k.kind == .address and k.address.eql(i.address)) continue :next;
            // Gone already when the kernel found a duplicate.
            r.netlink.removeAddress6(r.interface.index, i.address) catch {};
        }
    }

    /// Seconds until then, for the kernel.
    fn left(t: u64, now: u64) u32 {
        if (t == never) return std.math.maxInt(u32);
        return @intCast(@min((t -| now) / 1000, std.math.maxInt(u32) - 1));
    }

    fn write(r: *Run, s: *const v6.client.Settings) void {
        const f = if (r.resolv) |*f| f else return;
        if (s.dns.len == 0) return;
        var buf: [dhcp.resolv.max_len]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        if (dhcp.resolv.write(s, r.interface.name(), &w)) |_| warn("cannot write the name servers", f.replace(w.buffered())) else |_| {}
    }

    fn script(r: *Run, event: [:0]const u8, l: ?*const Lease, s: *const v6.client.Settings) void {
        const program = r.o.script orelse return;
        var arena: std.heap.ArenaAllocator = .init(r.a);
        defer arena.deinit();
        r.runScript(arena.allocator(), program, event, l, s) catch |e| say("zdhcp: {s}: {t}", .{ program, e });
    }
    fn runScript(r: *Run, a: std.mem.Allocator, program: []const u8, event: [:0]const u8, l: ?*const Lease, s: *const v6.client.Settings) !void {
        const path = try std.fmt.allocPrintSentinel(a, "{s}", .{program}, 0);
        var env: std.ArrayList(?[*:0]const u8) = .empty;
        const put = struct {
            fn put(to: *std.ArrayList(?[*:0]const u8), al: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
                try to.append(al, (try std.fmt.allocPrintSentinel(al, fmt, args, 0)).ptr);
            }
        }.put;
        try put(&env, a, "PATH=/usr/sbin:/usr/bin:/sbin:/bin", .{});
        try put(&env, a, "ZDHCP_INTERFACE={s}", .{r.interface.name()});
        if (l) |x| {
            for ([_]message.Kind{ .address, .prefix }, [_][]const u8{ "ADDRESSES", "PREFIXES" }) |k, name| {
                var w: std.Io.Writer.Allocating = .init(a);
                for (x.items.slice()) |*i| if (i.kind == k)
                    try w.writer.print("{s}{f}/{d},{d},{d}", .{ if (w.written().len == 0) "" else " ", i.address, i.len, left(i.preferred_until, r.now), left(i.valid_until, r.now) });
                try put(&env, a, "ZDHCP_{s}={s}", .{ name, w.written() });
            }
            try put(&env, a, "ZDHCP_SERVER={x}", .{x.server.slice()});
        }
        try put(&env, a, "ZDHCP_DNS={s}", .{try daemon.joined(a, s.dns.slice())});
        try put(&env, a, "ZDHCP_SEARCH={s}", .{try daemon.joined(a, s.search.slice())});
        const argv = [_:null]?[*:0]const u8{ path.ptr, event.ptr };
        try sys.run(path, &argv, try env.toOwnedSliceSentinel(a, null));
    }

    fn address(r: *Run, e: sys.Netlink.Address6Event) void {
        if (e.index != r.interface.index) return;
        if (e.address.isLinkLocal()) {
            r.ready = r.ready or e.usable;
        } else for (r.current.items.slice()) |*i| if (i.kind == .address and i.address.eql(e.address)) {
            if (e.usable) r.done = true;
            if (!e.duplicate) return;
            say("conflict: {f} is in use", .{e.address});
            r.client.conflict(r.now, e.address);
            return;
        };
    }

    /// Do what the client says.
    fn act(r: *Run) void {
        var buf: [message.max_len]u8 = undefined;
        while (r.client.poll(r.now, &buf)) |out| switch (out) {
            // What cannot be sent is lost, as on a wire; it is sent again in time.
            .send => |m| if (r.udp) |u| u.send(message.servers, message.server_port, m) catch {},
            .event => |e| switch (e) {
                .bound => |l| r.bound(l, "bound"),
                .renewed => |l| r.bound(l, "renewed"),
                .lost => |l| r.lost(l.lease, l.why),
                .settings => |s| {
                    say("settings: {d} name servers", .{s.dns.len});
                    r.write(s);
                    r.script("settings", null, s);
                    r.done = true;
                },
            },
        };
    }
};

pub fn client(a: std.mem.Allocator, name: []const u8, o: main.Client6Options) !void {
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    must("random numbers", sys.fillRandom(&seed));
    var prng: std.Random.DefaultCsprng = .init(seed);
    const signals = must("signals", sys.openSignals());
    const interface = must("interface", sys.Interface.open(name));
    var changes = must("netlink", sys.Netlink.open(sys.Netlink.link_changes | sys.Netlink.address6_changes));
    const servers: []const []const u8 = if (o.server) |s| try a.dupe([]const u8, &.{s}) else &.{};
    const began = sys.boottime();
    var r: Run = .{
        .a = a,
        .o = o,
        .interface = interface,
        .netlink = must("netlink", sys.Netlink.open(0)),
        .resolv = if (o.resolv) |p| try .init(a, p, 0o644) else null,
        .client = v6.Client.init(.{
            .mac = interface.mac,
            .duid = o.duid,
            .address = o.address,
            .prefix = o.prefix,
            .rapid_commit = o.rapid_commit,
            .anonymous = o.anonymous,
            .servers = servers,
        }, prng.random()) catch refuse("not an identifier or prefix length", .{}),
        .now = began,
    };
    if (o.configure) must("cannot bring the interface up", r.netlink.setUp(interface.index));
    r.udp = must("UDP port 546", sys.Udp6.open(&interface, message.client_port, &.{}));

    const end = if (o.timeout) |t| (if (o.once) began + @as(u64, t) * 1000 else never) else never;
    var fds = [_]linux.pollfd{
        .{ .fd = r.udp.?.fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = signals, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = changes.fd, .events = linux.POLL.IN, .revents = 0 },
    };
    var up = false;
    var check = true;
    while (true) {
        r.now = sys.boottime();
        if (check) {
            // The link-local address goes and comes with the link.
            r.ready = false;
            must("addresses", r.netlink.listAddresses(&r, Run.address));
            const running = r.ready and interface.running();
            if (running and !up) r.client.start(r.now);
            up = running;
            check = false;
        }
        r.act();
        if (r.done and o.once) return;
        r.now = sys.boottime();
        if (r.now >= end) refuse("no lease", .{});
        daemon.wait(&fds, daemon.waitTime(r.now, @min(r.client.nextDeadline(), end)));
        r.now = sys.boottime();
        if (fds[2].revents != 0 and changes.drainAddresses(&r, Run.address)) check = true;
        if (fds[1].revents != 0) {
            if (!o.release) return;
            r.client.release(r.now);
            // Until the server has answered, or for two seconds.
            const last = r.now + 2000;
            while (true) {
                r.act();
                if (r.client.state == .idle or r.now >= last) return;
                daemon.wait(fds[0..1], daemon.waitTime(r.now, @min(r.client.nextDeadline(), last)));
                r.now = sys.boottime();
                if (fds[0].revents != 0) receive(&r);
            }
        }
        if (fds[0].revents != 0) receive(&r);
    }
}

fn receive(r: *Run) void {
    var buf: [2048]u8 = undefined;
    for (0..64) |_| {
        const got = r.udp.?.receive(&buf) orelse return;
        // Answers go to the link-local address that asked, so nobody off the link can send one.
        if (!got.dst.isLinkLocal()) continue;
        r.client.receive(r.now, got.bytes);
        if (r.client.nextDeadline() <= r.now) return;
    }
}

// ---- server ----

pub const Link = struct { interface: sys.Interface, udp: sys.Udp6 };

pub fn open(a: std.mem.Allocator, names: []const []const u8) ![]Link {
    const links = try a.alloc(Link, names.len);
    for (links, names) |*l, name| {
        l.interface = must("interface", sys.Interface.open(name));
        // Relay agents may send to all servers of the site.
        l.udp = must("UDP port 547", sys.Udp6.open(&l.interface, message.server_port, &.{ message.servers, message.site_servers }));
    }
    return links;
}

pub fn serve(s: *v6.Server, l: *const Link, link: u32, wall: u64, notes: *daemon.Notes) void {
    for (0..64) |_| {
        var buf: [2048]u8 = undefined;
        const got = l.udp.receive(&buf) orelse return;
        const now = (wall + sys.boottime()) / 1000;
        var out: [message.max_len]u8 = undefined;
        const reply = s.receive(now, .{ .link = link, .src = got.src, .multicast = got.dst.isMulticast(), .payload = got.bytes }, &out);
        if (notes.due(s.note, now)) say("{t}: {f}", .{ s.note, got.src });
        if (reply) |r| l.udp.send(got.src, r.port, r.payload) catch {};
    }
}
