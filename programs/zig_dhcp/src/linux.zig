//! What the program needs from Linux, without libc: packet sockets, rtnetlink, files that
//! survive a power cut, and running a script.

const std = @import("std");
const linux = std.os.linux;
const dhcp = @import("zig_dhcp");
const ip4 = dhcp.ip4;
const journal = dhcp.journal;
const Address = ip4.Address;
const Address6 = dhcp.v6.Address;

pub const Fd = i32;
pub const Error = error{SystemError};

/// The last failed call, for messages.
pub var last_error: linux.E = .SUCCESS;

pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last_error = e;
    return error.SystemError;
}

pub fn close(fd: Fd) void {
    _ = linux.close(fd);
}

// ---- clocks, randomness ----

/// Milliseconds. Counts time asleep, so a lease that ran out overnight has run out.
pub fn boottime() u64 {
    return read(.BOOTTIME);
}
/// Milliseconds since 1970; 0 for a clock before that.
pub fn walltime() u64 {
    return read(.REALTIME);
}
fn read(id: linux.clockid_t) u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(id, &ts)) != .SUCCESS or ts.sec < 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub fn fillRandom(buf: []u8) Error!void {
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.getrandom(buf[done..].ptr, buf.len - done, 0);
        if (linux.errno(n) == .INTR) continue;
        done += try check(n);
    }
}

// ---- interfaces ----

pub const Interface = struct {
    index: u32,
    mac: ip4.Mac,
    name_buf: [16]u8,
    name_len: u8,

    pub fn name(i: *const Interface) []const u8 {
        return i.name_buf[0..i.name_len];
    }

    pub fn open(n: []const u8) !Interface {
        var i: Interface = .{ .index = undefined, .mac = undefined, .name_buf = @splat(0), .name_len = undefined };
        if (n.len == 0 or n.len > 15) return error.NoSuchInterface;
        @memcpy(i.name_buf[0..n.len], n);
        i.name_len = @intCast(n.len);
        var r = try i.ask(linux.SIOCGIFINDEX);
        i.index = std.mem.readInt(u32, r[16..20], .native);
        r = try i.ask(linux.SIOCGIFHWADDR);
        // ARPHRD_ETHER
        if (std.mem.readInt(u16, r[16..18], .native) != 1) return error.NotEthernet;
        i.mac = r[18..24].*;
        return i;
    }
    /// A struct ifreq: the name, then the answer.
    fn ask(i: *const Interface, what: u32) Error![40]u8 {
        var r: [40]u8 = @splat(0);
        r[0..16].* = i.name_buf;
        const fd: Fd = @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0)));
        defer close(fd);
        _ = try check(linux.ioctl(fd, what, @intFromPtr(&r)));
        return r;
    }
    /// Up, and with a carrier.
    pub fn running(i: *const Interface) bool {
        const r = i.ask(linux.SIOCGIFFLAGS) catch return false;
        return std.mem.readInt(u16, r[16..18], .native) & 0x41 == 0x41;
    }
};

// ---- packets ----

const Op = extern struct { code: u16, jt: u8 = 0, jf: u8 = 0, k: u32 };
const Program = extern struct { len: u16, filter: [*]const Op };

/// Lets through ARP (when asked for) and whole IPv4 UDP datagrams to `port`.
fn filterFor(port: u16, arp: bool) [11]Op {
    return .{
        .{ .code = 0x28, .k = 12 }, // ldh [12]
        .{ .code = 0x15, .k = 0x0806, .jt = if (arp) 9 else 8, .jf = 0 },
        .{ .code = 0x15, .k = 0x0800, .jt = 0, .jf = 7 },
        .{ .code = 0x30, .k = 23 }, // ldb [23]
        .{ .code = 0x15, .k = 17, .jt = 0, .jf = 5 },
        .{ .code = 0x28, .k = 20 }, // ldh [20]
        .{ .code = 0x45, .k = 0x3fff, .jt = 3, .jf = 0 },
        .{ .code = 0xb1, .k = 14 }, // ldxb 4*([14]&0xf)
        .{ .code = 0x48, .k = 16 }, // ldh [x+16]
        .{ .code = 0x15, .k = port, .jt = 1, .jf = 0 },
        .{ .code = 0x06, .k = 0 }, // drop
    };
}

/// Ethernet frames of one interface.
pub const PacketSocket = struct {
    fd: Fd,
    index: u32,

    pub fn open(i: *const Interface, port: u16, arp: bool) Error!PacketSocket {
        // Protocol 0: nothing is received before the filter is in place and the socket bound.
        const fd: Fd = @intCast(try check(linux.socket(linux.AF.PACKET, linux.SOCK.RAW | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
        errdefer close(fd);
        const program = filterFor(port, arp) ++ [1]Op{.{ .code = 0x06, .k = 0xffff }};
        const p: Program = .{ .len = program.len, .filter = &program };
        try option(fd, linux.SOL.SOCKET, linux.SO.ATTACH_FILTER, std.mem.asBytes(&p));
        try option(fd, linux.SOL.PACKET, linux.PACKET.AUXDATA, std.mem.asBytes(&@as(i32, 1)));
        const a: linux.sockaddr.ll = .{ .protocol = std.mem.nativeToBig(u16, 3), .ifindex = @intCast(i.index), .hatype = 0, .pkttype = 0, .halen = 0, .addr = @splat(0) };
        _ = try check(linux.bind(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.ll)));
        return .{ .fd = fd, .index = i.index };
    }

    pub const Received = struct { bytes: []const u8, checksum: dhcp.frame.Checksum };

    /// Null when there is nothing more. Frames for others, sent by this host, or of a VLAN come
    /// back empty.
    pub fn receive(s: PacketSocket, buf: []u8) ?Received {
        var from: linux.sockaddr.ll = undefined;
        var iov = [1]std.posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
        var control: [64]u8 align(8) = undefined;
        var m: linux.msghdr = .{ .name = @ptrCast(&from), .namelen = @sizeOf(linux.sockaddr.ll), .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const n = linux.recvmsg(s.fd, &m, linux.MSG.TRUNC);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => return .{ .bytes = "", .checksum = .verify },
            // Nothing there, or the interface went down: the link watch deals with that.
            else => return null,
        }
        if (n > buf.len or from.pkttype > linux.PACKET.MULTICAST) return .{ .bytes = "", .checksum = .verify };
        var checksum: dhcp.frame.Checksum = .verify;
        // struct cmsghdr, then struct tpacket_auxdata, whose first field is the status.
        if (m.controllen >= 20 and std.mem.readInt(i32, control[12..16], .native) == linux.PACKET.AUXDATA) {
            const status = std.mem.readInt(u32, control[16..20], .native);
            if (status & 0x10 != 0) return .{ .bytes = "", .checksum = .verify };
            if (status & 0x08 != 0) checksum = .trusted;
        }
        return .{ .bytes = buf[0..n], .checksum = checksum };
    }

    pub fn send(s: PacketSocket, frame: []const u8) Error!void {
        const a: linux.sockaddr.ll = .{ .protocol = 0, .ifindex = @intCast(s.index), .hatype = 0, .pkttype = 0, .halen = 6, .addr = frame[0..6].* ++ .{ 0, 0 } };
        _ = try check(linux.sendto(s.fd, frame.ptr, frame.len, 0, @ptrCast(&a), @sizeOf(linux.sockaddr.ll)));
    }
};

fn option(fd: Fd, level: i32, name: u32, value: []const u8) Error!void {
    _ = try check(linux.setsockopt(fd, level, name, value.ptr, @intCast(value.len)));
}

/// A UDP socket on `port` of one interface. What arrives is thrown away: the packet socket reads
/// it. Without this one, the kernel would answer with Port Unreachable.
pub fn openUdp(i: *const Interface, port: u16) Error!Fd {
    const fd: Fd = @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
    errdefer close(fd);
    const drop = [1]Op{.{ .code = 0x06, .k = 0 }};
    const p: Program = .{ .len = 1, .filter = &drop };
    try option(fd, linux.SOL.SOCKET, linux.SO.ATTACH_FILTER, std.mem.asBytes(&p));
    try option(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&@as(i32, 1)));
    try option(fd, linux.SOL.SOCKET, linux.SO.BINDTODEVICE, i.name());
    const a: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = 0 };
    _ = try check(linux.bind(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.in)));
    return fd;
}

pub fn sendUdp(fd: Fd, to: Address, port: u16, payload: []const u8) Error!void {
    const a: linux.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(to.bytes) };
    _ = try check(linux.sendto(fd, payload.ptr, payload.len, 0, @ptrCast(&a), @sizeOf(linux.sockaddr.in)));
}

/// A UDP socket over IPv6 on `port` of one interface.
pub const Udp6 = struct {
    fd: Fd,
    index: u32,

    /// Hears multicast to `groups` too.
    pub fn open(i: *const Interface, port: u16, groups: []const Address6) Error!Udp6 {
        const ipv6 = linux.IPPROTO.IPV6;
        const fd: Fd = @intCast(try check(linux.socket(linux.AF.INET6, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0)));
        errdefer close(fd);
        const on = std.mem.asBytes(&@as(i32, 1));
        try option(fd, linux.SOL.SOCKET, linux.SO.BINDTODEVICE, i.name());
        try option(fd, ipv6, 26, on); // IPV6_V6ONLY
        try option(fd, ipv6, 49, on); // IPV6_RECVPKTINFO
        try option(fd, ipv6, 17, std.mem.asBytes(&i.index)); // IPV6_MULTICAST_IF
        const a = sockaddr(.unspecified, 0, port);
        _ = try check(linux.bind(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.in6)));
        // struct ipv6_mreq
        for (groups) |g| try option(fd, ipv6, 20, &(g.bytes ++ std.mem.toBytes(i.index)));
        return .{ .fd = fd, .index = i.index };
    }
    fn sockaddr(a: Address6, index: u32, port: u16) linux.sockaddr.in6 {
        return .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = a.bytes, .scope_id = if (a.isLinkLocal() or a.isMulticast()) index else 0 };
    }

    pub const Received = struct { bytes: []const u8, src: Address6, dst: Address6 };

    /// Null when there is nothing more. What did not fit comes back empty.
    pub fn receive(s: Udp6, buf: []u8) ?Received {
        var from: linux.sockaddr.in6 = undefined;
        var iov = [1]std.posix.iovec{.{ .base = buf.ptr, .len = buf.len }};
        var control: [64]u8 align(8) = undefined;
        var m: linux.msghdr = .{ .name = @ptrCast(&from), .namelen = @sizeOf(linux.sockaddr.in6), .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
        const n = linux.recvmsg(s.fd, &m, linux.MSG.TRUNC);
        const nothing: Received = .{ .bytes = "", .src = .unspecified, .dst = .unspecified };
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => return nothing,
            else => return null,
        }
        // struct cmsghdr with IPV6_PKTINFO, then struct in6_pktinfo.
        if (n > buf.len or m.controllen < 36 or std.mem.readInt(i32, control[12..16], .native) != 50) return nothing;
        return .{ .bytes = buf[0..n], .src = .{ .bytes = from.addr }, .dst = .{ .bytes = control[16..32].* } };
    }

    pub fn send(s: Udp6, to: Address6, port: u16, payload: []const u8) Error!void {
        const a = sockaddr(to, s.index, port);
        _ = try check(linux.sendto(s.fd, payload.ptr, payload.len, 0, @ptrCast(&a), @sizeOf(linux.sockaddr.in6)));
    }
};

// ---- rtnetlink ----

pub const Netlink = struct {
    fd: Fd,
    seq: u32 = 0,

    /// Groups for `open`.
    pub const link_changes = 1;
    pub const address6_changes = 0x100;

    pub fn open(groups: u32) Error!Netlink {
        const nonblock: u32 = if (groups != 0) linux.SOCK.NONBLOCK else 0;
        const fd: Fd = @intCast(try check(linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC | nonblock, 0)));
        errdefer close(fd);
        const a: linux.sockaddr.nl = .{ .pid = 0, .groups = groups };
        _ = try check(linux.bind(fd, @ptrCast(&a), @sizeOf(linux.sockaddr.nl)));
        return .{ .fd = fd };
    }

    /// Read away what is waiting; true when there was something.
    pub fn drain(n: *Netlink) bool {
        var buf: [8192]u8 = undefined;
        var some = false;
        while (true) switch (linux.errno(linux.read(n.fd, &buf, buf.len))) {
            // Messages were lost: something happened.
            .SUCCESS, .NOBUFS => some = true,
            .INTR => {},
            else => return some,
        };
    }

    pub const Address6Event = struct {
        index: u32,
        address: Address6,
        /// Checked for duplicates, or being used while that goes on.
        usable: bool,
        /// Taken away because another host has it.
        duplicate: bool,
    };

    /// Calls `f(context, event)` for every IPv6 address in what is waiting. Returns whether
    /// there was anything.
    pub fn drainAddresses(n: *Netlink, context: anytype, comptime f: fn (@TypeOf(context), Address6Event) void) bool {
        var buf: [16384]u8 align(4) = undefined;
        var some = false;
        while (true) {
            const rc = linux.read(n.fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    some = true;
                    _ = addresses(buf[0..rc], context, f);
                },
                .NOBUFS => some = true,
                .INTR => {},
                else => return some,
            }
        }
    }

    /// The same for every IPv6 address there is.
    pub fn listAddresses(n: *Netlink, context: anytype, comptime f: fn (@TypeOf(context), Address6Event) void) Error!void {
        n.seq += 1;
        var q: [24]u8 align(4) = @splat(0);
        std.mem.writeInt(u32, q[0..4], q.len, .native);
        std.mem.writeInt(u16, q[4..6], 22, .native); // RTM_GETADDR
        std.mem.writeInt(u16, q[6..8], 0x301, .native); // NLM_F_REQUEST | NLM_F_DUMP
        std.mem.writeInt(u32, q[8..12], n.seq, .native);
        q[16] = linux.AF.INET6;
        const to: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
        _ = try check(linux.sendto(n.fd, &q, q.len, 0, @ptrCast(&to), @sizeOf(linux.sockaddr.nl)));
        var buf: [16384]u8 align(4) = undefined;
        while (true) {
            const rc = linux.read(n.fd, &buf, buf.len);
            if (linux.errno(rc) == .INTR) continue;
            const len = try check(rc);
            if (len < 16 or addresses(buf[0..len], context, f)) return;
        }
    }

    /// True at the end of a dump.
    fn addresses(all: []const u8, context: anytype, comptime f: fn (@TypeOf(context), Address6Event) void) bool {
        var rest = all;
        while (rest.len >= 16) {
            const len = std.mem.readInt(u32, rest[0..4], .native);
            const kind = std.mem.readInt(u16, rest[4..6], .native);
            if (len < 16 or len > rest.len) return true;
            // NLMSG_ERROR, NLMSG_DONE
            if (kind == 2 or kind == 3) return true;
            const m = rest[16..len];
            rest = rest[@min(rest.len, std.mem.alignForward(usize, len, 4))..];
            // RTM_NEWADDR, RTM_DELADDR; struct ifaddrmsg, then attributes.
            if ((kind != 20 and kind != 21) or m.len < 8 or m[0] != linux.AF.INET6) continue;
            var flags: u32 = m[2];
            var address: ?Address6 = null;
            var at = m[8..];
            while (at.len >= 4) {
                const n = std.mem.readInt(u16, at[0..2], .native);
                if (n < 4 or n > at.len) break;
                const v = at[4..n];
                switch (std.mem.readInt(u16, at[2..4], .native)) {
                    1 => if (v.len == 16) {
                        address = .{ .bytes = v[0..16].* };
                    },
                    8 => if (v.len == 4) {
                        flags = std.mem.readInt(u32, v[0..4], .native);
                    },
                    else => {},
                }
                at = at[@min(at.len, std.mem.alignForward(usize, n, 4))..];
            }
            // IFA_F_DADFAILED 8, IFA_F_TENTATIVE 0x40, IFA_F_OPTIMISTIC 4
            f(context, .{
                .index = std.mem.readInt(u32, m[4..8], .native),
                .address = address orelse continue,
                .usable = kind == 20 and flags & 8 == 0 and (flags & 0x40 == 0 or flags & 4 != 0),
                .duplicate = flags & 8 != 0,
            });
        }
        return false;
    }

    const Message = struct {
        buf: [256]u8 align(4) = @splat(0),
        len: usize = 16,

        fn bytes(m: *Message, b: []const u8) void {
            @memcpy(m.buf[m.len..][0..b.len], b);
            m.len += std.mem.alignForward(usize, b.len, 4);
        }
        fn attribute(m: *Message, kind: u16, b: []const u8) void {
            std.mem.writeInt(u16, m.buf[m.len..][0..2], @intCast(4 + b.len), .native);
            std.mem.writeInt(u16, m.buf[m.len + 2 ..][0..2], kind, .native);
            m.len += 4;
            m.bytes(b);
        }
    };

    /// Send one request and wait for its answer.
    fn ask(n: *Netlink, m: *Message, kind: u16, flags: u16) Error!void {
        n.seq += 1;
        std.mem.writeInt(u32, m.buf[0..4], @intCast(m.len), .native);
        std.mem.writeInt(u16, m.buf[4..6], kind, .native);
        // NLM_F_REQUEST | NLM_F_ACK
        std.mem.writeInt(u16, m.buf[6..8], flags | 5, .native);
        std.mem.writeInt(u32, m.buf[8..12], n.seq, .native);
        const to: linux.sockaddr.nl = .{ .pid = 0, .groups = 0 };
        _ = try check(linux.sendto(n.fd, &m.buf, m.len, 0, @ptrCast(&to), @sizeOf(linux.sockaddr.nl)));
        var buf: [4096]u8 align(4) = undefined;
        while (true) {
            const rc = linux.read(n.fd, &buf, buf.len);
            if (linux.errno(rc) == .INTR) continue;
            const len = try check(rc);
            // NLMSG_ERROR for this request; 0 is success.
            if (len < 20 or std.mem.readInt(u16, buf[4..6], .native) != 2 or std.mem.readInt(u32, buf[8..12], .native) != n.seq) continue;
            const e = std.mem.readInt(i32, buf[16..20], .native);
            if (e == 0) return;
            last_error = @enumFromInt(@as(u16, @intCast(std.math.clamp(-e, 1, 4095))));
            return error.SystemError;
        }
    }

    const create_or_replace = 0x400 | 0x100;

    /// Add an address, or give it a new lifetime in seconds.
    pub fn setAddress(n: *Netlink, index: u32, net: ip4.Net, a: Address, seconds: u32) Error!void {
        var m: Message = .{};
        m.bytes(&(.{ linux.AF.INET, net.len, 0, 0 } ++ std.mem.toBytes(index)));
        m.attribute(1, &a.bytes);
        m.attribute(2, &a.bytes);
        if (net.len < 31) m.attribute(4, &net.last().bytes);
        // struct ifa_cacheinfo: preferred, valid. The kernel drops the address if this program
        // is not there to do it.
        m.attribute(6, std.mem.sliceAsBytes(&[4]u32{ seconds, seconds, 0, 0 }));
        try n.ask(&m, 20, create_or_replace);
    }
    pub fn removeAddress(n: *Netlink, index: u32, len: u6, a: Address) Error!void {
        var m: Message = .{};
        m.bytes(&(.{ linux.AF.INET, len, 0, 0 } ++ std.mem.toBytes(index)));
        m.attribute(2, &a.bytes);
        try n.ask(&m, 21, 0);
    }

    /// Add an address of its own, which says nothing about its neighbours, or give it new
    /// lifetimes in seconds.
    pub fn setAddress6(n: *Netlink, index: u32, a: Address6, preferred: u32, valid: u32) Error!void {
        var m: Message = .{};
        m.bytes(&(.{ linux.AF.INET6, 128, 0, 0 } ++ std.mem.toBytes(index)));
        m.attribute(1, &a.bytes);
        m.attribute(6, std.mem.sliceAsBytes(&[4]u32{ preferred, valid, 0, 0 }));
        try n.ask(&m, 20, create_or_replace);
    }
    pub fn removeAddress6(n: *Netlink, index: u32, a: Address6) Error!void {
        var m: Message = .{};
        m.bytes(&(.{ linux.AF.INET6, 128, 0, 0 } ++ std.mem.toBytes(index)));
        m.attribute(1, &a.bytes);
        try n.ask(&m, 21, 0);
    }

    pub const Route = struct { index: u32, to: ip4.Net, via: Address = .zero, src: Address, metric: u32 };

    pub fn setRoute(n: *Netlink, r: Route) Error!void {
        try n.route(r, 24, create_or_replace);
    }
    pub fn removeRoute(n: *Netlink, r: Route) Error!void {
        try n.route(r, 25, 0);
    }
    fn route(n: *Netlink, r: Route, kind: u16, flags: u16) Error!void {
        var m: Message = .{};
        // Table main, protocol dhcp, scope link or universe, unicast.
        const scope: u8 = if (r.via.isZero()) 253 else 0;
        m.bytes(&.{ linux.AF.INET, r.to.len, 0, 0, 254, 16, scope, 1, 0, 0, 0, 0 });
        if (r.to.len != 0) m.attribute(1, &r.to.base.bytes);
        if (!r.via.isZero()) m.attribute(5, &r.via.bytes);
        m.attribute(4, &std.mem.toBytes(r.index));
        m.attribute(6, &std.mem.toBytes(r.metric));
        m.attribute(7, &r.src.bytes);
        try n.ask(&m, kind, flags);
    }

    pub fn setMtu(n: *Netlink, index: u32, mtu: u32) Error!void {
        var m: Message = .{};
        m.bytes(&(.{ 0, 0, 0, 0 } ++ std.mem.toBytes(index) ++ @as([8]u8, @splat(0))));
        m.attribute(4, &std.mem.toBytes(mtu));
        try n.ask(&m, 16, 0);
    }
    pub fn setUp(n: *Netlink, index: u32) Error!void {
        var m: Message = .{};
        m.bytes(&(.{ 0, 0, 0, 0 } ++ std.mem.toBytes(index) ++ std.mem.toBytes(@as(u32, 1)) ++ std.mem.toBytes(@as(u32, 1))));
        try n.ask(&m, 16, 0);
    }
};

// ---- files ----

fn writeAll(fd: Fd, bytes: []const u8) Error!void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = linux.write(fd, rest.ptr, rest.len);
        if (linux.errno(n) == .INTR) continue;
        rest = rest[try check(n)..];
    }
}

/// A file that is replaced whole or not at all. `path` and `path`.new are in one directory.
pub const File = struct {
    path: [:0]const u8,
    new: [:0]const u8,
    dir: [:0]const u8,
    mode: u32,

    pub fn init(a: std.mem.Allocator, path: []const u8, mode: u32) !File {
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        return .{
            .path = try std.fmt.allocPrintSentinel(a, "{s}", .{path}, 0),
            .new = try std.fmt.allocPrintSentinel(a, "{s}.new", .{path}, 0),
            .dir = try std.fmt.allocPrintSentinel(a, "{s}", .{if (slash) |s| (if (s == 0) "/" else path[0..s]) else "."}, 0),
            .mode = mode,
        };
    }
    fn create(f: *const File) Error!Fd {
        // Whatever is there, a link perhaps, is not written through.
        _ = linux.unlink(f.new);
        return @intCast(try check(linux.open(f.new, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, f.mode)));
    }
    /// Make what was written durable, then the name.
    fn finish(f: *const File, fd: Fd) Error!void {
        _ = try check(linux.fsync(fd));
        _ = try check(linux.rename(f.new, f.path));
        const d: Fd = @intCast(try check(linux.open(f.dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0)));
        defer close(d);
        _ = try check(linux.fsync(d));
    }
    pub fn replace(f: *const File, bytes: []const u8) Error!void {
        const fd = try f.create();
        defer close(fd);
        try writeAll(fd, bytes);
        try f.finish(fd);
    }
};

/// The journal's file. One server at a time: the lock is held on a file beside it.
pub const Store = struct {
    file: File,
    fd: Fd = -1,
    lock: Fd,
    next_fd: Fd = -1,
    buf: [64 * journal.record_len]u8 = undefined,
    len: usize = 0,

    pub fn open(a: std.mem.Allocator, path: []const u8) !Store {
        const lock_path = try std.fmt.allocPrintSentinel(a, "{s}.lock", .{path}, 0);
        const lock: Fd = @intCast(try check(linux.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600)));
        errdefer close(lock);
        // LOCK_EX | LOCK_NB
        if (linux.errno(linux.flock(lock, 6)) != .SUCCESS) return error.InUse;
        return .{ .file = try .init(a, path, 0o600), .lock = lock };
    }
    pub fn storage(s: *Store) journal.Storage {
        return .{ .ctx = s, .vtable = &.{ .append = append, .begin = begin, .add = add, .commit = commit } };
    }
    fn of(ctx: *anyopaque) *Store {
        return @ptrCast(@alignCast(ctx));
    }
    fn append(ctx: *anyopaque, bytes: []const u8) journal.Error!void {
        const s = of(ctx);
        writeAll(s.fd, bytes) catch return error.StorageFailed;
        _ = check(linux.fdatasync(s.fd)) catch return error.StorageFailed;
    }
    fn begin(ctx: *anyopaque) journal.Error!void {
        const s = of(ctx);
        if (s.next_fd >= 0) close(s.next_fd);
        s.next_fd = -1;
        s.len = 0;
        s.next_fd = s.file.create() catch return error.StorageFailed;
    }
    fn add(ctx: *anyopaque, bytes: []const u8) journal.Error!void {
        const s = of(ctx);
        if (s.len + bytes.len > s.buf.len) try s.flush();
        @memcpy(s.buf[s.len..][0..bytes.len], bytes);
        s.len += bytes.len;
    }
    fn flush(s: *Store) journal.Error!void {
        writeAll(s.next_fd, s.buf[0..s.len]) catch return error.StorageFailed;
        s.len = 0;
    }
    fn commit(ctx: *anyopaque) journal.Error!void {
        const s = of(ctx);
        try s.flush();
        s.file.finish(s.next_fd) catch return error.StorageFailed;
        if (s.fd >= 0) close(s.fd);
        s.fd = s.next_fd;
        s.next_fd = -1;
    }
};

// ---- processes ----

/// Signals as something to poll. Null when one of INT, TERM and HUP is not pending.
pub fn openSignals() Error!Fd {
    var set = linux.sigemptyset();
    for ([_]linux.SIG{ .INT, .TERM, .HUP }) |s| linux.sigaddset(&set, s);
    _ = try check(linux.sigprocmask(linux.SIG.BLOCK, &set, null));
    return @intCast(try check(linux.signalfd(-1, &set, 0x80000)));
}

/// Run a program to its end, half a minute at most. No shell is involved.
pub fn run(path: [:0]const u8, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) Error!void {
    const pid = try check(linux.fork());
    if (pid == 0) {
        // Signals are blocked here, and would stay so in the program.
        const none = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
        _ = linux.execve(path, argv, env);
        linux.exit(127);
    }
    const child: i32 = @intCast(pid);
    const start = boottime();
    var status: i32 = 0;
    while (true) {
        // WNOHANG
        const rc = linux.waitpid(child, &status, 1);
        if (linux.errno(rc) != .INTR and try check(rc) != 0) break;
        if (boottime() -| start > 30_000) {
            _ = linux.kill(child, .KILL);
            _ = linux.waitpid(child, &status, 0);
            break;
        }
        const pause: linux.timespec = .{ .sec = 0, .nsec = 10_000_000 };
        _ = linux.nanosleep(&pause, null);
    }
    if (status != 0) {
        last_error = .CHILD;
        return error.SystemError;
    }
}

/// Give up root for good.
pub fn dropRoot(id: u32) Error!void {
    const none = [0]linux.gid_t{};
    _ = try check(linux.setgroups(0, &none));
    _ = try check(linux.setresgid(id, id, id));
    _ = try check(linux.setresuid(id, id, id));
}
