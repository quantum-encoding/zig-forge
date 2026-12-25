//! The few Linux calls the tunnel needs, straight to the kernel (no libc): the TUN device, UDP
//! sockets, and rtnetlink to configure the interface. Everything here acts in the network
//! namespace the process is in.

const std = @import("std");
const linux = std.os.linux;
const wg = @import("zig_wireguard");
const wire = wg.wire;

pub const Error = error{ AccessDenied, Busy, NotFound, Exists, Unsupported, InvalidName, SystemError };

/// Retries nothing: callers that can block handle EINTR themselves.
fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .PERM, .ACCES => error.AccessDenied,
        .BUSY, .ADDRINUSE => error.Busy,
        .NOENT, .NODEV, .NXIO => error.NotFound,
        .EXIST => error.Exists,
        .AFNOSUPPORT, .OPNOTSUPP, .ADDRNOTAVAIL => error.Unsupported,
        else => error.SystemError,
    };
}

pub const Fd = struct {
    fd: i32,

    pub fn close(f: Fd) void {
        _ = linux.close(f.fd);
    }

    /// Null when there is nothing to read now.
    pub fn read(f: Fd, buf: []u8) Error!?usize {
        while (true) {
            const rc = linux.read(f.fd, buf.ptr, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => return rc,
                .INTR => continue,
                .AGAIN => return null,
                else => return @as(?usize, try check(rc)),
            }
        }
    }
};

pub fn now() Error!wg.Now {
    var mono: linux.timespec = undefined;
    var real: linux.timespec = undefined;
    // BOOTTIME also counts time asleep: a key that expired overnight must be expired.
    _ = try check(linux.clock_gettime(.BOOTTIME, &mono));
    _ = try check(linux.clock_gettime(.REALTIME, &real));
    const seconds = std.math.cast(u64, real.sec) orelse 0;
    return .{
        .mono = (std.math.cast(u64, mono.sec) orelse 0) * wire.second + (std.math.cast(u64, mono.nsec) orelse 0),
        .unix_seconds = seconds,
        .unix_nanos = std.math.cast(u32, real.nsec) orelse 0,
    };
}

pub const random: wg.Random = .{ .context = @constCast(&{}), .fillFn = fillRandom };

fn fillRandom(_: *anyopaque, buf: []u8) error{EntropyUnavailable}!void {
    var done: usize = 0;
    while (done < buf.len) {
        const rc = linux.getrandom(buf[done..].ptr, buf.len - done, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => done += rc,
            .INTR => {},
            else => return error.EntropyUnavailable,
        }
    }
}

// ---- TUN ----

pub const max_name = 15;

pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_=+.-", c) == null) return false;
    return true;
}

/// Creates the interface. It lives as long as the descriptor.
pub fn openTun(name: []const u8) Error!Fd {
    if (!validName(name)) return error.InvalidName;
    const f: Fd = .{ .fd = @intCast(try check(linux.open("/dev/net/tun", .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0))) };
    errdefer f.close();
    // struct ifreq: the name, then flags; 40 bytes on 64-bit and 32 on 32-bit.
    var req: [40]u8 align(8) = @splat(0);
    @memcpy(req[0..name.len], name);
    const iff_tun = 0x0001;
    const iff_no_pi = 0x1000;
    const iff_tun_excl = 0x8000;
    std.mem.writeInt(u16, req[16..18], iff_tun | iff_no_pi | iff_tun_excl, @import("builtin").cpu.arch.endian());
    const tunsetiff = 0x400454ca;
    _ = try check(linux.ioctl(f.fd, tunsetiff, @intFromPtr(&req)));
    return f;
}

// ---- UDP ----

pub const Family = enum { v4, v6 };

const SockAddr = extern union { in: linux.sockaddr.in, in6: linux.sockaddr.in6 };

fn toSockAddr(e: wg.Endpoint, out: *SockAddr) linux.socklen_t {
    switch (e) {
        .v4 => |v| {
            out.* = .{ .in = .{ .port = std.mem.nativeToBig(u16, v.port), .addr = @bitCast(v.addr) } };
            return @sizeOf(linux.sockaddr.in);
        },
        .v6 => |v| {
            out.* = .{ .in6 = .{ .port = std.mem.nativeToBig(u16, v.port), .flowinfo = 0, .addr = v.addr, .scope_id = v.scope } };
            return @sizeOf(linux.sockaddr.in6);
        },
    }
}

/// A non-blocking UDP socket on `port` (0: the kernel picks) of every local address.
pub fn openUdp(family: Family, port: u16, fwmark: u32) Error!Fd {
    const af: u32 = switch (family) {
        .v4 => linux.AF.INET,
        .v6 => linux.AF.INET6,
    };
    const f: Fd = .{ .fd = @intCast(try check(linux.socket(af, linux.SOCK.DGRAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0))) };
    errdefer f.close();
    if (family == .v6) try setOption(f, linux.IPPROTO.IPV6, linux.IPV6.V6ONLY, 1);
    if (fwmark != 0) try setOption(f, linux.SOL.SOCKET, linux.SO.MARK, fwmark);
    // Room for a burst while one packet is being decrypted. The kernel caps it as it likes.
    setOption(f, linux.SOL.SOCKET, linux.SO.RCVBUF, 4 << 20) catch {};
    setOption(f, linux.SOL.SOCKET, linux.SO.SNDBUF, 4 << 20) catch {};
    var addr: SockAddr = undefined;
    const len = toSockAddr(switch (family) {
        .v4 => .{ .v4 = .{ .addr = @splat(0), .port = port } },
        .v6 => .{ .v6 = .{ .addr = @splat(0), .port = port } },
    }, &addr);
    _ = try check(linux.bind(f.fd, @ptrCast(&addr), len));
    return f;
}

fn setOption(f: Fd, level: i32, option: u32, value: u32) Error!void {
    _ = try check(linux.setsockopt(f.fd, level, option, std.mem.asBytes(&value), @sizeOf(u32)));
}

pub fn localPort(f: Fd) Error!u16 {
    var addr: SockAddr = undefined;
    var len: linux.socklen_t = @sizeOf(SockAddr);
    _ = try check(linux.getsockname(f.fd, @ptrCast(&addr), &len));
    // The port is at the same offset in both.
    return std.mem.bigToNative(u16, addr.in.port);
}

pub const Datagram = struct { from: wg.Endpoint, bytes: []const u8 };

pub fn receive(f: Fd, buf: []u8) Error!?Datagram {
    var addr: SockAddr = undefined;
    while (true) {
        var len: linux.socklen_t = @sizeOf(SockAddr);
        const rc = linux.recvfrom(f.fd, buf.ptr, buf.len, 0, @ptrCast(&addr), &len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            // The last send's ICMP error, reported here; the next call reads on.
            .INTR, .CONNREFUSED, .HOSTUNREACH, .NETUNREACH => continue,
            .AGAIN => return null,
            else => return if (check(rc)) |_| null else |e| e,
        }
        const from: wg.Endpoint = switch (addr.in.family) {
            linux.AF.INET => .{ .v4 = .{ .addr = @bitCast(addr.in.addr), .port = std.mem.bigToNative(u16, addr.in.port) } },
            linux.AF.INET6 => .{ .v6 = .{ .addr = addr.in6.addr, .port = std.mem.bigToNative(u16, addr.in6.port), .scope = addr.in6.scope_id } },
            else => continue,
        };
        return .{ .from = from, .bytes = buf[0..rc] };
    }
}

/// UDP may lose a datagram at any time, so a send that fails is a lost datagram: false.
pub fn transmit(f: Fd, to: wg.Endpoint, bytes: []const u8) bool {
    var addr: SockAddr = undefined;
    const len = toSockAddr(to, &addr);
    while (true) {
        const rc = linux.sendto(f.fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, @ptrCast(&addr), len);
        switch (linux.errno(rc)) {
            .SUCCESS => return true,
            .INTR => continue,
            else => return false,
        }
    }
}

// ---- rtnetlink (rtnetlink(7)) ----

pub const Netlink = struct {
    f: Fd,
    sequence: u32 = 0,

    const native = @import("builtin").cpu.arch.endian();
    const request = 0x1;
    const ack = 0x4;
    const excl = 0x200;
    const create = 0x400;

    pub fn open() Error!Netlink {
        return .{ .f = .{ .fd = @intCast(try check(linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE))) } };
    }

    pub fn close(n: *Netlink) void {
        n.f.close();
    }

    const Message = struct {
        buf: [256]u8 align(4) = @splat(0),
        len: usize = 16,

        fn int(m: *Message, comptime T: type, v: T) void {
            std.mem.writeInt(T, m.buf[m.len..][0..@sizeOf(T)], v, native);
            m.len += @sizeOf(T);
        }

        fn attribute(m: *Message, kind: u16, data: []const u8) void {
            m.int(u16, @intCast(4 + data.len));
            m.int(u16, kind);
            @memcpy(m.buf[m.len..][0..data.len], data);
            m.len = std.mem.alignForward(usize, m.len + data.len, 4);
        }
    };

    /// Sends one request and waits for the kernel's verdict on it.
    fn call(n: *Netlink, m: *Message, kind: u16, flags: u16) Error!void {
        n.sequence += 1;
        std.mem.writeInt(u32, m.buf[0..4], @intCast(m.len), native);
        std.mem.writeInt(u16, m.buf[4..6], kind, native);
        std.mem.writeInt(u16, m.buf[6..8], request | ack | flags, native);
        std.mem.writeInt(u32, m.buf[8..12], n.sequence, native);
        _ = try check(linux.sendto(n.f.fd, &m.buf, m.len, 0, null, 0));
        var reply: [4096]u8 = undefined;
        while (true) {
            const len = (try n.f.read(&reply)) orelse continue;
            // NLMSG_ERROR: the header, then 0 or a negated errno.
            if (len < 20 or std.mem.readInt(u32, reply[8..12], native) != n.sequence) continue;
            if (std.mem.readInt(u16, reply[4..6], native) != 2) continue;
            const code = std.mem.readInt(i32, reply[16..20], native);
            _ = try check(@bitCast(@as(isize, code)));
            return;
        }
    }

    fn family(ip: wg.Ip) u8 {
        return switch (ip) {
            .v4 => linux.AF.INET,
            .v6 => linux.AF.INET6,
        };
    }

    fn ipBytes(ip: *const wg.Ip) []const u8 {
        return switch (ip.*) {
            .v4 => |*a| a,
            .v6 => |*a| a,
        };
    }

    pub fn index(name: []const u8) Error!u32 {
        if (!validName(name)) return error.InvalidName;
        const f: Fd = .{ .fd = @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0))) };
        defer f.close();
        var req: [40]u8 align(8) = @splat(0);
        @memcpy(req[0..name.len], name);
        const siocgifindex = 0x8933;
        _ = try check(linux.ioctl(f.fd, siocgifindex, @intFromPtr(&req)));
        return std.mem.readInt(u32, req[16..20], native);
    }

    /// RTM_NEWLINK with IFLA_MTU and IFF_UP.
    pub fn up(n: *Netlink, link: u32, mtu: u32) Error!void {
        var m: Message = .{};
        m.int(u32, 0); // family, padding, type
        m.int(u32, link);
        m.int(u32, 1); // IFF_UP
        m.int(u32, 1); // the only flag that changes
        m.attribute(4, std.mem.asBytes(&mtu));
        try n.call(&m, 16, 0);
    }

    /// RTM_NEWADDR.
    pub fn addAddress(n: *Netlink, link: u32, a: wg.Prefix) Error!void {
        var m: Message = .{};
        m.int(u8, family(a.ip));
        m.int(u8, a.cidr);
        // No duplicate address detection: there is no neighbour on a tunnel to ask.
        m.int(u8, if (a.ip == .v6) 0x02 else 0);
        m.int(u8, 0);
        m.int(u32, link);
        m.attribute(2, ipBytes(&a.ip)); // IFA_LOCAL
        m.attribute(1, ipBytes(&a.ip)); // IFA_ADDRESS
        try n.call(&m, 20, create | excl);
    }

    /// RTM_NEWROUTE to `a` through the interface, in the main table.
    pub fn addRoute(n: *Netlink, link: u32, a: wg.Prefix) Error!void {
        var m: Message = .{};
        m.int(u8, family(a.ip));
        m.int(u8, a.cidr);
        m.int(u8, 0);
        m.int(u8, 0);
        m.int(u8, 254); // RT_TABLE_MAIN
        m.int(u8, 3); // RTPROT_BOOT
        m.int(u8, if (a.ip == .v4) 253 else 0); // RT_SCOPE_LINK, or universe
        m.int(u8, 1); // RTN_UNICAST
        m.int(u32, 0);
        m.attribute(1, ipBytes(&a.ip)); // RTA_DST
        m.attribute(4, std.mem.asBytes(&link)); // RTA_OIF
        try n.call(&m, 24, create | excl);
    }
};

// ---- signals ----

/// SIGINT, SIGTERM and SIGUSR1 as a readable descriptor.
pub fn openSignals() Error!Fd {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .INT);
    linux.sigaddset(&set, .TERM);
    linux.sigaddset(&set, .USR1);
    _ = try check(linux.sigprocmask(linux.SIG.BLOCK, &set, null));
    return .{ .fd = @intCast(try check(linux.signalfd(-1, &set, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC))) };
}

pub const Signal = enum { stop, status };

pub fn readSignal(f: Fd) Error!?Signal {
    var info: linux.signalfd_siginfo = undefined;
    const n = (try f.read(std.mem.asBytes(&info))) orelse return null;
    if (n < @sizeOf(linux.signalfd_siginfo)) return null;
    return if (info.signo == @backingInt(linux.SIG.USR1)) .status else .stop;
}
