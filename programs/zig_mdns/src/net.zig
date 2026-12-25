//! Sockets and interfaces for the command line tool: Linux without libc, and macOS.

const std = @import("std");
const builtin = @import("builtin");
const mdns = @import("zig_mdns");
const posix = std.posix;
const system = posix.system;
const linux = std.os.linux;
const Address = mdns.Address;
const Assigned = mdns.Assigned;

const is_linux = builtin.os.tag == .linux;

pub const Fd = i32;

const group4: [4]u8 = .{ 224, 0, 0, 251 };
const group6: [16]u8 = .{ 0xff, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xfb };

/// <linux/in.h>, <linux/in6.h>; <netinet/in.h>, <netinet6/in6.h> with __APPLE_USE_RFC_3542.
const opt = if (is_linux) struct {
    const ip: i32 = 0;
    const ip_ttl = 2;
    const ip_pktinfo = 8;
    const ip_recv_pktinfo = 8;
    const ip_recvttl = 12;
    /// The type of the control message that carries it.
    const ip_got_ttl = 2;
    const ip_multicast_ttl = 33;
    const ip_add_membership = 35;
    const ip_multicast_all = 49;
    const ipv6: i32 = 41;
    const v6_unicast_hops = 16;
    const v6_multicast_hops = 18;
    const v6_join = 20;
    const v6_only = 26;
    const v6_multicast_all = 29;
    const v6_recv_pktinfo = 49;
    const v6_pktinfo = 50;
    const v6_recv_hops = 51;
    const v6_hops = 52;
} else struct {
    const ip: i32 = 0;
    const ip_ttl = 4;
    const ip_pktinfo = 26;
    const ip_recv_pktinfo = 26;
    const ip_recvttl = 24;
    const ip_got_ttl = 24;
    const ip_multicast_ttl = 10;
    const mcast_join_group = 80;
    const ipv6: i32 = 41;
    const v6_unicast_hops = 4;
    const v6_multicast_hops = 10;
    const v6_join = 12;
    const v6_only = 27;
    const v6_recv_pktinfo = 61;
    const v6_pktinfo = 46;
    const v6_recv_hops = 37;
    const v6_hops = 47;
};

pub fn now() i64 {
    // On Linux and macOS this one goes on while the machine sleeps, so what was cached before gets old.
    var ts: posix.timespec = undefined;
    const clock: posix.clockid_t = if (is_linux) .BOOTTIME else .MONOTONIC;
    if (posix.errno(system.clock_gettime(clock, &ts)) != .SUCCESS) fatal("cannot read the clock", .{});
    return @as(i64, ts.sec) * 1000 + @divFloor(ts.nsec, 1_000_000);
}

fn fillRandom(_: *anyopaque, buf: []u8) void {
    if (!is_linux) return std.c.arc4random_buf(buf.ptr, buf.len);
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.getrandom(buf[done..].ptr, buf.len - done, 0);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => fatal("no random numbers", .{}),
        }
    }
}

var no_state: u8 = 0;
pub const random: std.Random = .{ .ptr = &no_state, .fillFn = fillRandom };

pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zmdns: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

// ---- interfaces ----

pub const max_interfaces = 16;

pub const Interface = struct {
    index: u32,
    name_buf: [16]u8,
    name_len: u8,
    loopback: bool,
    /// Up, and either able to multicast or the loopback.
    usable: bool,
    point_to_point: bool,
    addresses: [mdns.engine.max_addresses]Assigned = undefined,
    count: usize = 0,

    pub fn name(i: *const Interface) []const u8 {
        return i.name_buf[0..i.name_len];
    }

    pub fn assigned(i: *const Interface) []const Assigned {
        return i.addresses[0..i.count];
    }
};

pub const List = struct {
    items: [max_interfaces]Interface = undefined,
    len: usize = 0,

    pub fn slice(l: *List) []Interface {
        return l.items[0..l.len];
    }

    fn at(l: *List, index: u32) ?*Interface {
        for (l.slice()) |*i| if (i.index == index) return i;
        return null;
    }

    fn add(l: *List, i: Interface) ?*Interface {
        if (l.len == l.items.len) return null;
        l.items[l.len] = i;
        l.len += 1;
        return &l.items[l.len - 1];
    }

    fn addAddress(i: *Interface, a: Assigned) void {
        if (i.count == i.addresses.len) return;
        i.addresses[i.count] = a;
        i.count += 1;
    }
};

const flag_up = 0x1;
const flag_loopback = 0x8;
const flag_point_to_point = 0x10;
const flag_multicast = if (is_linux) 0x1000 else 0x8000;

fn describe(index: u32, text: []const u8, flags: u32) Interface {
    var i: Interface = .{
        .index = index,
        .name_buf = undefined,
        .name_len = @intCast(@min(text.len, 16)),
        .loopback = flags & flag_loopback != 0,
        .usable = flags & flag_up != 0 and flags & (flag_multicast | flag_loopback) != 0,
        .point_to_point = flags & flag_point_to_point != 0,
    };
    @memcpy(i.name_buf[0..i.name_len], text[0..i.name_len]);
    return i;
}

/// The interfaces that have addresses.
pub fn interfaces(list: *List) void {
    list.len = 0;
    if (is_linux) linuxInterfaces(list) else macInterfaces(list);
}

fn linuxInterfaces(list: *List) void {
    const made = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(made) != .SUCCESS) fatal("cannot list the interfaces", .{});
    const fd: Fd = @intCast(made);
    defer close(fd);
    // struct nlmsghdr and struct ifaddrmsg: RTM_GETADDR, NLM_F_REQUEST | NLM_F_DUMP.
    var ask: [24]u8 align(4) = @splat(0);
    std.mem.writeInt(u32, ask[0..4], ask.len, .native);
    std.mem.writeInt(u16, ask[4..6], 22, .native);
    std.mem.writeInt(u16, ask[6..8], 0x301, .native);
    if (linux.errno(linux.sendto(fd, &ask, ask.len, 0, null, 0)) != .SUCCESS) fatal("cannot list the interfaces", .{});
    var buf: [32 * 1024]u8 align(4) = undefined;
    while (true) {
        const n = linux.recvfrom(fd, &buf, buf.len, 0, null, null);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => fatal("cannot list the interfaces", .{}),
        }
        var rest: []const u8 = buf[0..n];
        while (rest.len >= 16) {
            const len = std.mem.readInt(u32, rest[0..4], .native);
            const kind = std.mem.readInt(u16, rest[4..6], .native);
            if (len < 16 or len > rest.len) return;
            if (kind == 3 or kind == 2) return; // NLMSG_DONE, NLMSG_ERROR
            if (kind == 20 and len >= 24) linuxAddress(list, fd, rest[16..len]); // RTM_NEWADDR
            rest = rest[@min(rest.len, std.mem.alignForward(usize, len, 4))..];
        }
        if (n == 0) return;
    }
}

fn linuxAddress(list: *List, fd: Fd, m: []const u8) void {
    const family = m[0];
    const prefix = m[1];
    var flags: u32 = m[2];
    const index = std.mem.readInt(u32, m[4..8], .native);
    var address: ?[]const u8 = null;
    var own: ?[]const u8 = null;
    var rest = m[8..];
    while (rest.len >= 4) {
        const len = std.mem.readInt(u16, rest[0..2], .native);
        if (len < 4 or len > rest.len) break;
        const data = rest[4..len];
        switch (std.mem.readInt(u16, rest[2..4], .native)) {
            1 => address = data, // IFA_ADDRESS
            2 => own = data, // IFA_LOCAL
            8 => if (data.len == 4) {
                flags = std.mem.readInt(u32, data[0..4], .native); // IFA_FLAGS
            },
            else => {},
        }
        rest = rest[@min(rest.len, std.mem.alignForward(usize, len, 4))..];
    }
    // IFA_F_TENTATIVE, IFA_F_DADFAILED: not ours yet, or never.
    if (flags & (0x40 | 0x08) != 0) return;
    const data = own orelse address orelse return;
    const a: Address = if (family == linux.AF.INET and data.len == 4)
        .{ .ip4 = data[0..4].* }
    else if (family == linux.AF.INET6 and data.len == 16)
        .{ .ip6 = data[0..16].* }
    else
        return;
    const i = list.at(index) orelse blk: {
        // struct ifreq: a name of 16 bytes, then a union.
        var req: [40]u8 align(8) = @splat(0);
        std.mem.writeInt(u32, req[16..20], index, .native);
        if (linux.errno(linux.ioctl(fd, linux.SIOCGIFNAME, @intFromPtr(&req))) != .SUCCESS) return;
        const text = std.mem.sliceTo(req[0..16], 0);
        if (linux.errno(linux.ioctl(fd, linux.SIOCGIFFLAGS, @intFromPtr(&req))) != .SUCCESS) return;
        break :blk list.add(describe(index, text, std.mem.readInt(u16, req[16..18], .native))) orelse return;
    };
    List.addAddress(i, .{ .address = a, .prefix = prefix });
}

/// <ifaddrs.h>
const IfAddrs = extern struct {
    next: ?*IfAddrs,
    name: [*:0]const u8,
    flags: c_uint,
    addr: ?*align(1) const std.c.sockaddr,
    netmask: ?*align(1) const std.c.sockaddr,
    dstaddr: ?*anyopaque,
    data: ?*anyopaque,
};
extern "c" fn getifaddrs(out: *?*IfAddrs) c_int;
extern "c" fn freeifaddrs(list: ?*IfAddrs) void;

fn macInterfaces(list: *List) void {
    var first: ?*IfAddrs = null;
    if (getifaddrs(&first) != 0) fatal("cannot list the interfaces", .{});
    defer freeifaddrs(first);
    var next = first;
    while (next) |x| : (next = x.next) {
        const from = x.addr orelse continue;
        const bytes: [*]const u8 = @ptrCast(from);
        var prefix: u8 = 0;
        const a: Address, const size: usize, const offset: usize = switch (from.family) {
            posix.AF.INET => .{ .{ .ip4 = bytes[4..8].* }, 4, 4 },
            posix.AF.INET6 => .{ .{ .ip6 = bytes[8..24].* }, 16, 8 },
            else => continue,
        };
        if (x.netmask) |mask| {
            const m: [*]const u8 = @ptrCast(mask);
            // sa_len may cut off trailing zero bytes.
            for (offset..@max(offset, @min(offset + size, m[0]))) |k| prefix += @popCount(m[k]);
        } else prefix = @intCast(size * 8);
        const index: u32 = @intCast(@max(0, std.c.if_nametoindex(x.name)));
        if (index == 0) continue;
        const i = list.at(index) orelse (list.add(describe(index, std.mem.span(x.name), x.flags)) orelse return);
        var assigned: Assigned = .{ .address = a, .prefix = prefix };
        // The kernel keeps the interface number inside link-local addresses.
        if (a == .ip6 and a.ip6[0] == 0xfe and a.ip6[1] & 0xc0 == 0x80) {
            assigned.address.ip6[2] = 0;
            assigned.address.ip6[3] = 0;
        }
        List.addAddress(i, assigned);
    }
}

// ---- sockets ----

const SockAddr = extern union { any: posix.sockaddr, in: posix.sockaddr.in, in6: posix.sockaddr.in6 };

fn sockAddr(a: Address, to_port: u16, scope: u32) struct { SockAddr, posix.socklen_t } {
    const p = std.mem.nativeToBig(u16, to_port);
    return switch (a) {
        .ip4 => |b| .{ .{ .in = .{ .port = p, .addr = @bitCast(b) } }, @sizeOf(posix.sockaddr.in) },
        .ip6 => |b| .{ .{ .in6 = .{ .port = p, .flowinfo = 0, .addr = b, .scope_id = scope } }, @sizeOf(posix.sockaddr.in6) },
    };
}

pub fn close(fd: Fd) void {
    _ = system.close(fd);
}

const Received = struct {
    packet: mdns.Packet,
    interface: u32,
};

pub const Sockets = struct {
    four: ?Fd,
    six: ?Fd,
    /// Another program is bound to the port as well.
    shared: bool,

    pub fn open(want4: bool, want6: bool) Sockets {
        var s: Sockets = .{ .four = null, .six = null, .shared = false };
        // Whether one can have the port alone (RFC 6762 section 15.1).
        for ([_]bool{ want4, want6 }, [_]Address{ .{ .ip4 = @splat(0) }, .{ .ip6 = @splat(0) } }) |want, any| {
            if (!want) continue;
            const fd = make(any) orelse continue;
            defer close(fd);
            const a, const len = sockAddr(any, mdns.port, 0);
            if (posix.errno(system.bind(fd, &a.any, len)) == .ADDRINUSE) s.shared = true;
        }
        if (want4) s.four = open4();
        if (want6) s.six = open6();
        return s;
    }

    fn make(family: Address) ?Fd {
        const made = system.socket(if (family == .ip4) posix.AF.INET else posix.AF.INET6, posix.SOCK.DGRAM, 0);
        if (posix.errno(made) != .SUCCESS) return null;
        const fd: Fd = @intCast(made);
        _ = system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
        if (family == .ip6) _ = set(fd, opt.ipv6, opt.v6_only, 1);
        return fd;
    }

    fn set(fd: Fd, level: i32, option: u32, value: c_int) bool {
        return posix.errno(system.setsockopt(fd, level, option, std.mem.asBytes(&value).ptr, @sizeOf(c_int))) == .SUCCESS;
    }

    fn bindShared(fd: Fd, any: Address) bool {
        if (!set(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, 1)) return false;
        if (!is_linux and !set(fd, posix.SOL.SOCKET, posix.SO.REUSEPORT, 1)) return false;
        const a, const len = sockAddr(any, mdns.port, 0);
        return posix.errno(system.bind(fd, &a.any, len)) == .SUCCESS;
    }

    fn open4() ?Fd {
        const fd = make(.{ .ip4 = @splat(0) }) orelse return null;
        // Without the destination and the interface of a packet its origin cannot be checked.
        if (set(fd, opt.ip, opt.ip_recv_pktinfo, 1) and set(fd, opt.ip, opt.ip_recvttl, 1) and
            set(fd, opt.ip, opt.ip_ttl, 255) and set(fd, opt.ip, opt.ip_multicast_ttl, 255) and
            bindShared(fd, .{ .ip4 = @splat(0) }))
        {
            if (is_linux) _ = set(fd, opt.ip, opt.ip_multicast_all, 0);
            return fd;
        }
        close(fd);
        return null;
    }

    fn open6() ?Fd {
        const fd = make(.{ .ip6 = @splat(0) }) orelse return null;
        if (set(fd, opt.ipv6, opt.v6_recv_pktinfo, 1) and set(fd, opt.ipv6, opt.v6_recv_hops, 1) and
            set(fd, opt.ipv6, opt.v6_unicast_hops, 255) and set(fd, opt.ipv6, opt.v6_multicast_hops, 255) and
            bindShared(fd, .{ .ip6 = @splat(0) }))
        {
            if (is_linux) _ = set(fd, opt.ipv6, opt.v6_multicast_all, 0);
            return fd;
        }
        close(fd);
        return null;
    }

    /// Whether the groups could be joined on this interface, for either family.
    pub fn join(s: *const Sockets, index: u32) bool {
        var joined = false;
        if (s.four) |fd| {
            const e = posix.errno(if (is_linux) r: {
                // struct ip_mreqn
                const m: extern struct { group: [4]u8, address: [4]u8, index: c_int } = .{ .group = group4, .address = @splat(0), .index = @intCast(index) };
                break :r system.setsockopt(fd, opt.ip, opt.ip_add_membership, std.mem.asBytes(&m).ptr, @sizeOf(@TypeOf(m)));
            } else r: {
                // struct group_req. IP_ADD_MEMBERSHIP takes no interface number here: it would
                // join on the interface of the default route, whatever the number says.
                var m: [132]u8 align(4) = @splat(0);
                std.mem.writeInt(u32, m[0..4], index, .native);
                const a, const len = sockAddr(.{ .ip4 = group4 }, 0, 0);
                @memcpy(m[4..][0..len], std.mem.asBytes(&a)[0..len]);
                break :r system.setsockopt(fd, opt.ip, opt.mcast_join_group, &m, m.len);
            });
            joined = joined or e == .SUCCESS or e == .ADDRINUSE;
        }
        if (s.six) |fd| {
            const m: extern struct { group: [16]u8, index: c_uint } = .{ .group = group6, .index = index };
            const e = posix.errno(system.setsockopt(fd, opt.ipv6, opt.v6_join, std.mem.asBytes(&m).ptr, @sizeOf(@TypeOf(m))));
            joined = joined or e == .SUCCESS or e == .ADDRINUSE;
        }
        return joined;
    }

    pub fn send(s: *const Sockets, out: mdns.Outgoing, index: u32) void {
        if (out.to) |to| {
            const fd = (if (to.address == .ip4) s.four else s.six) orelse return;
            sendOne(fd, to.address, to.port, index, out.bytes);
            return;
        }
        if (s.four) |fd| sendOne(fd, .{ .ip4 = group4 }, mdns.port, index, out.bytes);
        if (s.six) |fd| sendOne(fd, .{ .ip6 = group6 }, mdns.port, index, out.bytes);
    }

    /// The next packet that is there already, or null.
    pub fn receive(s: *const Sockets, buf: []u8) ?Received {
        for ([_]?Fd{ s.four, s.six }) |maybe| {
            const fd = maybe orelse continue;
            while (true) switch (receiveOne(fd, buf)) {
                .none => break,
                .useless => continue,
                .packet => |p| return p,
            };
        }
        return null;
    }

    /// Until something can be read or the time is over.
    pub fn wait(s: *const Sockets, milliseconds: i64) void {
        var fds: [2]posix.pollfd = undefined;
        var n: usize = 0;
        for ([_]?Fd{ s.four, s.six }) |maybe| if (maybe) |fd| {
            fds[n] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
            n += 1;
        };
        _ = system.poll(&fds, @intCast(n), @intCast(std.math.clamp(milliseconds, 0, 60_000)));
    }
};

const Align = if (is_linux) usize else u32;
const header_size = std.mem.alignForward(usize, @sizeOf(Align) + 8, @sizeOf(Align));

fn sendOne(fd: Fd, to: Address, to_port: u16, index: u32, bytes: []const u8) void {
    var a, const len = sockAddr(to, to_port, if (to == .ip6 and (to.ip6[0] == 0xff or to.ip6[0] == 0xfe)) index else 0);
    // One control message that names the interface: struct in_pktinfo or in6_pktinfo.
    var control: [64]u8 align(8) = @splat(0);
    const size: usize = if (to == .ip4) 12 else 20;
    std.mem.writeInt(Align, control[0..@sizeOf(Align)], @intCast(header_size + size), .native);
    std.mem.writeInt(i32, control[@sizeOf(Align)..][0..4], if (to == .ip4) opt.ip else opt.ipv6, .native);
    std.mem.writeInt(i32, control[@sizeOf(Align) + 4 ..][0..4], if (to == .ip4) opt.ip_pktinfo else opt.v6_pktinfo, .native);
    std.mem.writeInt(u32, control[header_size + @as(usize, if (to == .ip4) 0 else 16) ..][0..4], index, .native);
    const iov = [1]posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    const m: posix.msghdr_const = .{
        .name = &a.any,
        .namelen = len,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = @intCast(std.mem.alignForward(usize, header_size + size, @sizeOf(Align))),
        .flags = 0,
    };
    // A packet that cannot be sent is a lost packet; the protocol repeats what matters.
    _ = system.sendmsg(fd, &m, 0);
}

fn receiveOne(fd: Fd, buf: []u8) union(enum) { none, useless, packet: Received } {
    var from: SockAddr = undefined;
    var control: [256]u8 align(8) = undefined;
    var iov = [1]posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
    var m: posix.msghdr = .{
        .name = &from.any,
        .namelen = @sizeOf(SockAddr),
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const n = system.recvmsg(fd, &m, posix.MSG.DONTWAIT);
    switch (posix.errno(n)) {
        .SUCCESS => {},
        .INTR, .CONNREFUSED => return .useless,
        else => return .none,
    }
    if (@as(u32, @bitCast(m.flags)) & @as(u32, posix.MSG.TRUNC | posix.MSG.CTRUNC) != 0) return .useless;
    var r: Received = .{ .interface = 0, .packet = .{
        .source = undefined,
        .source_port = 0,
        .multicast = false,
        .hops = null,
        .bytes = buf[0..@intCast(n)],
    } };
    switch (from.any.family) {
        posix.AF.INET => {
            r.packet.source = .{ .ip4 = @bitCast(from.in.addr) };
            r.packet.source_port = std.mem.bigToNative(u16, from.in.port);
        },
        posix.AF.INET6 => {
            r.packet.source = .{ .ip6 = from.in6.addr };
            r.packet.source_port = std.mem.bigToNative(u16, from.in6.port);
        },
        else => return .useless,
    }
    var destination: ?Address = null;
    var rest: []const u8 = control[0..@min(control.len, @as(usize, @intCast(m.controllen)))];
    while (rest.len >= header_size) {
        const len = std.mem.readInt(Align, rest[0..@sizeOf(Align)], .native);
        if (len < header_size or len > rest.len) break;
        const level = std.mem.readInt(i32, rest[@sizeOf(Align)..][0..4], .native);
        const kind = std.mem.readInt(i32, rest[@sizeOf(Align) + 4 ..][0..4], .native);
        const data = rest[header_size..@intCast(len)];
        if (level == opt.ip and kind == opt.ip_pktinfo and data.len >= 12) {
            r.interface = std.mem.readInt(u32, data[0..4], .native);
            destination = .{ .ip4 = data[8..12].* };
        } else if (level == opt.ipv6 and kind == opt.v6_pktinfo and data.len >= 20) {
            destination = .{ .ip6 = data[0..16].* };
            r.interface = std.mem.readInt(u32, data[16..20], .native);
        } else if (level == opt.ip and kind == opt.ip_got_ttl and data.len >= 1) {
            r.packet.hops = if (data.len >= 4) @truncate(std.mem.readInt(u32, data[0..4], .native)) else data[0];
        } else if (level == opt.ipv6 and kind == opt.v6_hops and data.len >= 4) {
            r.packet.hops = @truncate(std.mem.readInt(u32, data[0..4], .native));
        }
        rest = rest[@min(rest.len, std.mem.alignForward(usize, @intCast(len), @sizeOf(Align)))..];
    }
    switch (destination orelse return .useless) {
        .ip4 => |b| {
            r.packet.multicast = std.mem.eql(u8, &b, &group4);
            if (!r.packet.multicast and b[0] >= 224) return .useless;
        },
        .ip6 => |b| {
            r.packet.multicast = std.mem.eql(u8, &b, &group6);
            if (!r.packet.multicast and b[0] == 0xff) return .useless;
        },
    }
    return .{ .packet = r };
}
