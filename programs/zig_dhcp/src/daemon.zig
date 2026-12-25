//! The loops of the client and the server on Linux.

const std = @import("std");
const linux = std.os.linux;
const dhcp = @import("zig_dhcp");
const sys = @import("linux.zig");
const config = @import("config.zig");
const main = @import("main.zig");
const daemon6 = @import("daemon6.zig");
const ip4 = dhcp.ip4;
const Address = ip4.Address;
const Lease = dhcp.client.Lease;
const refuse = main.refuse;

pub fn say(comptime fmt: []const u8, args: anytype) void {
    std.debug.print(fmt ++ "\n", args);
}
pub fn must(comptime what: []const u8, v: anytype) @typeInfo(@TypeOf(v)).error_union.payload {
    return v catch |e| {
        if (e == error.SystemError) refuse(what ++ ": {t}", .{sys.last_error});
        refuse(what ++ ": {t}", .{e});
    };
}
pub fn warn(comptime what: []const u8, v: sys.Error!void) void {
    v catch say("zdhcp: " ++ what ++ ": {t}", .{sys.last_error});
}

/// Milliseconds for poll(2) until `deadline`.
pub fn waitTime(now: u64, deadline: u64) i32 {
    if (deadline == dhcp.client.never) return -1;
    return @intCast(@min(deadline -| now, 60_000));
}
pub fn wait(fds: []linux.pollfd, ms: i32) void {
    for (fds) |*f| f.revents = 0;
    if (linux.errno(linux.poll(fds.ptr, @intCast(fds.len), ms)) != .SUCCESS) for (fds) |*f| {
        f.revents = 0;
    };
}

// ---- client ----

const ClientRun = struct {
    a: std.mem.Allocator,
    o: main.ClientOptions,
    interface: sys.Interface,
    netlink: sys.Netlink,
    resolv: ?sys.File,
    state: ?sys.File,
    /// As configured on the interface.
    current: ?Lease = null,

    fn bound(r: *ClientRun, l: *const Lease, now: u64) void {
        say("bound {f}/{d} from {f} for {d} s", .{ l.address, l.len, l.server, l.seconds });
        if (r.o.configure) {
            // First what is new, then away with what is no longer there.
            r.configure(l, now);
            if (r.current) |*old| r.unconfigure(old, l);
            if (l.mtu) |m| if (m >= 1280) warn("cannot set the MTU", r.netlink.setMtu(r.interface.index, m));
        }
        r.current = l.*;
        if (r.resolv) |*f| if (l.dns.len != 0) {
            var buf: [dhcp.resolv.max_len]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            if (dhcp.resolv.write(l, r.interface.name(), &w)) |_| warn("cannot write the name servers", f.replace(w.buffered())) else |_| {}
        };
        if (r.state) |*f| {
            var buf: [20]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            if (w.print("{f}\n", .{l.address})) |_| warn("cannot write the state file", f.replace(w.buffered())) else |_| {}
        }
        r.script("bound", l);
    }

    fn renewed(r: *ClientRun, l: *const Lease, now: u64) void {
        say("renewed {f} for {d} s", .{ l.address, l.seconds });
        if (r.o.configure) warn("cannot set the address", r.netlink.setAddress(r.interface.index, .{ .base = .of(0, 0, 0, 0), .len = l.len }, l.address, left(l, now)));
        r.current = l.*;
        r.script("renewed", l);
    }

    fn lost(r: *ClientRun, l: *const Lease, why: dhcp.client.Lost) void {
        say("lost {f}: {t}", .{ l.address, why });
        r.script("lost", l);
        if (r.o.configure) if (r.current) |*c| {
            r.unconfigure(c, null);
        };
        r.current = null;
    }

    /// Seconds until the lease ends, for the kernel.
    fn left(l: *const Lease, now: u64) u32 {
        if (l.expires_at == dhcp.client.never) return std.math.maxInt(u32);
        return @intCast(@max(1, @min((l.expires_at -| now) / 1000, std.math.maxInt(u32) - 1)));
    }

    fn configure(r: *ClientRun, l: *const Lease, now: u64) void {
        const net: ip4.Net = .of(l.address, l.len);
        warn("cannot set the address", r.netlink.setAddress(r.interface.index, net, l.address, left(l, now)));
        var routes: Routes = .init(l, r.interface.index, r.o.metric);
        while (routes.next()) |route| warn("cannot add a route", r.netlink.setRoute(route));
    }

    fn unconfigure(r: *ClientRun, old: *const Lease, new: ?*const Lease) void {
        // What is not there any more needs no removing, so failures say nothing.
        var routes: Routes = .init(old, r.interface.index, r.o.metric);
        next: while (routes.next()) |route| {
            if (new) |n| {
                var kept: Routes = .init(n, r.interface.index, r.o.metric);
                while (kept.next()) |k| if (std.meta.eql(k, route)) continue :next;
            }
            r.netlink.removeRoute(route) catch {};
        }
        if (new) |n| if (n.address.eql(old.address) and n.len == old.len) return;
        r.netlink.removeAddress(r.interface.index, old.len, old.address) catch {};
    }

    /// The program gets its settings in the environment, never in a command line; every value was
    /// checked by the client core.
    fn script(r: *ClientRun, event: [:0]const u8, l: *const Lease) void {
        const program = r.o.script orelse return;
        var arena: std.heap.ArenaAllocator = .init(r.a);
        defer arena.deinit();
        r.runScript(arena.allocator(), program, event, l) catch |e| say("zdhcp: {s}: {t}", .{ program, e });
    }
    fn runScript(r: *ClientRun, a: std.mem.Allocator, program: []const u8, event: [:0]const u8, l: *const Lease) !void {
        const path = try std.fmt.allocPrintSentinel(a, "{s}", .{program}, 0);
        var env: std.ArrayList(?[*:0]const u8) = .empty;
        const put = struct {
            fn put(to: *std.ArrayList(?[*:0]const u8), al: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
                try to.append(al, (try std.fmt.allocPrintSentinel(al, fmt, args, 0)).ptr);
            }
        }.put;
        try put(&env, a, "PATH=/usr/sbin:/usr/bin:/sbin:/bin", .{});
        try put(&env, a, "ZDHCP_INTERFACE={s}", .{r.interface.name()});
        try put(&env, a, "ZDHCP_ADDRESS={f}", .{l.address});
        try put(&env, a, "ZDHCP_PREFIX={d}", .{l.len});
        try put(&env, a, "ZDHCP_SERVER={f}", .{l.server});
        try put(&env, a, "ZDHCP_LEASE={d}", .{l.seconds});
        try put(&env, a, "ZDHCP_ROUTERS={s}", .{try joined(a, l.routers.slice())});
        try put(&env, a, "ZDHCP_DNS={s}", .{try joined(a, l.dns.slice())});
        try put(&env, a, "ZDHCP_NTP={s}", .{try joined(a, l.ntp.slice())});
        try put(&env, a, "ZDHCP_SEARCH={s}", .{try joined(a, l.search.slice())});
        var routes: std.Io.Writer.Allocating = .init(a);
        for (l.routes.slice(), 0..) |x, i| try routes.writer.print("{s}{f},{f}", .{ if (i == 0) "" else " ", x.to, x.via });
        try put(&env, a, "ZDHCP_ROUTES={s}", .{routes.written()});
        if (l.domain) |*d| try put(&env, a, "ZDHCP_DOMAIN={s}", .{d.slice()});
        if (l.host_name) |*n| try put(&env, a, "ZDHCP_HOSTNAME={s}", .{n.slice()});
        if (l.mtu) |m| try put(&env, a, "ZDHCP_MTU={d}", .{m});
        const argv = [_:null]?[*:0]const u8{ path.ptr, event.ptr };
        try sys.run(path, &argv, try env.toOwnedSliceSentinel(a, null));
    }
};

pub fn joined(a: std.mem.Allocator, items: anytype) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    for (items, 0..) |x, i| try w.writer.print("{s}{f}", .{ if (i == 0) "" else " ", x });
    return w.written();
}

/// The routes of a lease, each after what it needs.
const Routes = struct {
    l: *const Lease,
    index: u32,
    metric: u32,
    net: ip4.Net,
    at: usize = 0,
    gateway_done: bool = false,

    fn init(l: *const Lease, index: u32, metric: u32) Routes {
        return .{ .l = l, .index = index, .metric = metric, .net = .of(l.address, l.len) };
    }
    fn next(r: *Routes) ?sys.Netlink.Route {
        const to: ip4.Net, const via: Address = if (r.l.routes.len != 0) blk: {
            if (r.at == r.l.routes.len) return null;
            const x = r.l.routes.slice()[r.at];
            break :blk .{ x.to, x.via };
        } else blk: {
            // The first router only: a host has one default route per interface.
            if (r.at == @min(1, r.l.routers.len)) return null;
            break :blk .{ .of(.zero, 0), r.l.routers.slice()[0] };
        };
        // A gateway outside the subnet (a /32 lease, as clouds give) is on the link all the same.
        if (!r.gateway_done and !via.isZero() and !r.net.contains(via)) {
            r.gateway_done = true;
            return .{ .index = r.index, .to = .of(via, 32), .src = r.l.address, .metric = r.metric };
        }
        r.gateway_done = false;
        r.at += 1;
        return .{ .index = r.index, .to = to, .via = via, .src = r.l.address, .metric = r.metric };
    }
};

pub fn client(a: std.mem.Allocator, name: []const u8, o: main.ClientOptions) !void {
    const interface = must("interface", sys.Interface.open(name));
    var seed: [std.Random.DefaultCsprng.secret_seed_length]u8 = undefined;
    must("random numbers", sys.fillRandom(&seed));
    var prng: std.Random.DefaultCsprng = .init(seed);
    const signals = must("signals", sys.openSignals());
    var links = must("netlink", sys.Netlink.open(sys.Netlink.link_changes));
    var r: ClientRun = .{
        .a = a,
        .o = o,
        .interface = interface,
        .netlink = must("netlink", sys.Netlink.open(0)),
        .resolv = if (o.resolv) |p| try .init(a, p, 0o644) else null,
        .state = if (o.state) |p| try .init(a, p, 0o600) else null,
    };
    if (o.configure) must("cannot bring the interface up", r.netlink.setUp(interface.index));
    const packets = must("packet socket", sys.PacketSocket.open(&interface, 68, true));
    _ = must("UDP port 68", sys.openUdp(&interface, 68));

    const servers: []const Address = if (o.server) |s| try a.dupe(Address, &.{s}) else &.{};
    var c = dhcp.Client.init(.{
        .mac = interface.mac,
        .host_name = o.host_name,
        .anonymous = o.anonymous,
        .static_routes = o.static_routes,
        .probes = if (o.probe) 3 else 0,
        .servers = servers,
    }, prng.random()) catch refuse("not a host name: {s}", .{o.host_name orelse ""});

    var previous: ?Address = if (o.state) |p| readState(p) else null;
    if (o.anonymous) previous = null;
    const began = sys.boottime();
    const end = if (o.timeout) |t| (if (o.once) began + @as(u64, t) * 1000 else dhcp.client.never) else dhcp.client.never;
    var up = false;
    var fds = [_]linux.pollfd{
        .{ .fd = packets.fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = signals, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = links.fd, .events = linux.POLL.IN, .revents = 0 },
    };
    var check_link = true;
    while (true) {
        var now = sys.boottime();
        if (check_link) {
            const running = interface.running();
            if (running and !up) {
                c.start(now, if (r.current) |*l| l.address else previous);
            }
            up = running;
            check_link = false;
        }
        if (try act(&r, &c, now, packets) and o.once) return;
        now = sys.boottime();
        if (now >= end) refuse("no lease", .{});
        wait(&fds, waitTime(now, @min(c.nextDeadline(), end)));
        now = sys.boottime();
        if (fds[2].revents != 0 and links.drain()) check_link = true;
        if (fds[1].revents != 0) {
            if (o.release) {
                c.release();
                _ = try act(&r, &c, now, packets);
            }
            return;
        }
        if (fds[0].revents != 0) {
            var buf: [2048]u8 = undefined;
            // Answers come one at a time, so that a flood does not hold up the timers.
            for (0..64) |_| {
                const got = packets.receive(&buf) orelse break;
                c.receive(now, got.bytes, got.checksum);
                if (c.nextDeadline() <= now) break;
            }
        }
    }
}

/// Do what the client says; true when it got an address.
fn act(r: *ClientRun, c: *dhcp.Client, now: u64, packets: sys.PacketSocket) !bool {
    var buf: [dhcp.frame.max_frame]u8 = undefined;
    var bound = false;
    while (c.poll(now, &buf)) |out| switch (out) {
        // A frame that cannot be sent is lost, as on a wire; it is sent again in time.
        .send => |f| packets.send(f) catch {},
        .event => |e| switch (e) {
            .bound => |l| {
                r.bound(l, now);
                bound = true;
            },
            .renewed => |l| r.renewed(l, now),
            .lost => |l| r.lost(l.lease, l.why),
            .conflict => |x| say("conflict: {f} is in use by {s}", .{ x.address, ip4.macText(x.mac) }),
        },
    };
    return bound;
}

fn readState(path: []const u8) ?Address {
    var name: [4096:0]u8 = undefined;
    if (path.len >= name.len) return null;
    @memcpy(name[0..path.len], path);
    name[path.len] = 0;
    const fd: i32 = @intCast(sys.check(linux.open(&name, .{ .CLOEXEC = true }, 0)) catch return null);
    defer sys.close(fd);
    var buf: [20]u8 = undefined;
    const n = sys.check(linux.read(fd, &buf, buf.len)) catch return null;
    return Address.parse(std.mem.trimEnd(u8, buf[0..n], "\n")) catch null;
}

// ---- server ----

/// Reads the lease file a record at a time.
const Records = struct {
    fd: i32,
    buf: [64 * dhcp.journal.record_len]u8 = undefined,
    len: usize = 0,
    at: usize = 0,

    pub fn next(r: *Records) sys.Error!?*const [dhcp.journal.record_len]u8 {
        if (r.fd < 0) return null;
        if (r.at == r.len) {
            r.len = 0;
            r.at = 0;
            while (r.len < r.buf.len) {
                const rc = linux.read(r.fd, r.buf[r.len..].ptr, r.buf.len - r.len);
                if (linux.errno(rc) == .INTR) continue;
                const n = try sys.check(rc);
                if (n == 0) break;
                r.len += n;
            }
            r.len -= r.len % dhcp.journal.record_len;
            if (r.len == 0) return null;
        }
        defer r.at += dhcp.journal.record_len;
        return r.buf[r.at..][0..dhcp.journal.record_len];
    }
};

/// A server with its lease file open. `S` is the DHCPv4 or the DHCPv6 one, `options` what it
/// needs beside the time, the seed and the storage.
pub fn start(comptime S: type, a: std.mem.Allocator, path: []const u8, wall: u64, options: anytype) !*S {
    const store = try a.create(sys.Store);
    store.* = must("lease file", sys.Store.open(a, path));
    const opened = linux.open(store.file.path, .{ .NOFOLLOW = true, .CLOEXEC = true }, 0);
    var records: Records = .{ .fd = if (linux.errno(opened) == .NOENT) -1 else @intCast(must("lease file", sys.check(opened))) };
    var o: S.Options = undefined;
    inline for (comptime std.meta.fieldNames(@TypeOf(options))) |f| @field(o, f) = @field(options, f);
    must("random numbers", sys.fillRandom(&o.seed));
    o.now = (wall + sys.boottime()) / 1000;
    o.storage = store.storage();
    const s = try a.create(S);
    s.* = must("cannot start", S.init(a, o, &records));
    if (records.fd >= 0) sys.close(records.fd);
    return s;
}

/// Not more than one line a second of each kind that matters.
pub const Notes = struct {
    last: [2]u64 = .{ 0, 0 },

    /// Whether to tell of it.
    pub fn due(n: *Notes, note: dhcp.server.Note, now: u64) bool {
        const kind: usize = switch (note) {
            .storage_failed => 0,
            .pool_full, .conflict => 1,
            else => return false,
        };
        defer n.last[kind] = now;
        return n.last[kind] != now;
    }
};

const Link = struct { interface: sys.Interface, packets: sys.PacketSocket, udp: sys.Fd };

pub fn server(a: std.mem.Allocator, c: config.Config) !void {
    const links = try a.alloc(Link, c.interfaces.len);
    const links6 = try daemon6.open(a, c.interfaces6);
    const fds = try a.alloc(linux.pollfd, links.len + links6.len + 1);
    const signals = &fds[links.len + links6.len];
    signals.* = .{ .fd = must("signals", sys.openSignals()), .events = linux.POLL.IN, .revents = 0 };
    for (links, c.interfaces, fds[0..links.len]) |*l, name, *f| {
        l.interface = must("interface", sys.Interface.open(name));
        l.packets = must("packet socket", sys.PacketSocket.open(&l.interface, 67, false));
        l.udp = must("UDP port 67", sys.openUdp(&l.interface, 67));
        f.* = .{ .fd = l.packets.fd, .events = linux.POLL.IN, .revents = 0 };
    }
    for (links6, fds[links.len..][0..links6.len]) |*l, *f| f.* = .{ .fd = l.udp.fd, .events = linux.POLL.IN, .revents = 0 };
    if (c.user) |id| must("cannot give up root", sys.dropRoot(id));

    // The wall clock's time at start, then a clock that nothing sets.
    const wall = sys.walltime() -| sys.boottime();
    const s4 = if (links.len != 0) try start(dhcp.Server, a, c.lease_file, wall, .{ .subnets = c.subnets }) else null;
    const s6 = if (links6.len != 0) try start(dhcp.v6.Server, a, c.lease_file6, wall, .{
        .subnets = c.subnets6,
        .duid = c.duid orelse try a.dupe(u8, &dhcp.v6.message.duidOf(links6[0].interface.mac)),
    }) else null;
    say("serving {d} subnets, {d} bindings", .{ c.subnets.len + c.subnets6.len, (if (s4) |s| s.table.len else 0) + if (s6) |s| s.table.len else 0 });

    var notes: Notes = .{};
    var notes6: Notes = .{};
    while (true) {
        wait(fds, -1);
        if (signals.revents != 0) return;
        for (links, 0..) |*l, i| if (fds[i].revents != 0) serve(s4.?, l, @intCast(i), wall, &notes);
        for (links6, 0..) |*l, i| if (fds[links.len + i].revents != 0) daemon6.serve(s6.?, l, @intCast(i), wall, &notes6);
    }
}

fn serve(s: *dhcp.Server, l: *const Link, link: u32, wall: u64, notes: *Notes) void {
    for (0..64) |_| {
        var buf: [2048]u8 = undefined;
        const got = l.packets.receive(&buf) orelse break;
        const f = dhcp.frame.parse(got.bytes, got.checksum) orelse continue;
        if (f != .udp) continue;
        const now = (wall + sys.boottime()) / 1000;
        var frame: [dhcp.frame.max_frame]u8 = undefined;
        const reply = s.receive(now, .{ .link = link, .mac = f.udp.src_mac, .src = f.udp.src, .payload = f.udp.payload }, frame[dhcp.frame.headers..][0..dhcp.message.max_len]);
        if (notes.due(s.note, now)) say("{t}: {s}", .{ s.note, ip4.macText(f.udp.src_mac) });
        if (reply) |r| send(l, &frame, &r) catch {};
    }
}

fn send(l: *const Link, frame: *[dhcp.frame.max_frame]u8, r: *const dhcp.server.Reply) sys.Error!void {
    const to: struct { ip4.Mac, Address } = switch (r.to) {
        .client => |a| return sys.sendUdp(l.udp, a, 68, r.payload),
        .relay => |a| return sys.sendUdp(l.udp, a, 67, r.payload),
        .broadcast => .{ ip4.broadcast_mac, .broadcast },
        .direct => |d| .{ d.mac, d.address },
    };
    try l.packets.send(dhcp.frame.wrapUdp(frame, .{
        .src_mac = l.interface.mac,
        .dst_mac = to[0],
        .src = r.subnet.server,
        .dst = to[1],
        .src_port = 67,
        .dst_port = 68,
        .payload = r.payload,
    }));
}
