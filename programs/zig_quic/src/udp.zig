//! A UDP socket for Linux and macOS, for programs that have an operating system under them.
//! Linux goes straight to the kernel, macOS through its C library.
const std = @import("std");
const builtin = @import("builtin");
const Address = @import("connection.zig").Address;
const linux = std.os.linux;
const posix = std.posix;

const is_linux = builtin.os.tag == .linux;
const sys = if (is_linux) linux else std.c;
const v4_prefix = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };

/// Any address, any port, IPv6 and IPv4.
pub const any: Address = .{ .ip = @splat(0), .port = 0 };

/// An address from text such as "127.0.0.1" or "::1".
pub fn parseAddress(text: []const u8, port: u16) ?Address {
    if (std.Io.net.Ip4Address.parse(text, port)) |a| {
        return .{ .ip = v4_prefix ++ a.bytes, .port = port };
    } else |_| {}
    const a = std.Io.net.Ip6Address.parse(text, port) catch return null;
    return .{ .ip = a.bytes, .port = port };
}

fn isV4(a: Address) bool {
    return std.mem.startsWith(u8, &a.ip, &v4_prefix);
}

/// Microseconds on the monotonic clock, as `Connection` wants them.
pub fn now() u64 {
    var ts: sys.timespec = undefined;
    if (posix.errno(sys.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) @panic("no monotonic clock");
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

const SockAddr = extern union {
    any: sys.sockaddr,
    in: sys.sockaddr.in,
    in6: sys.sockaddr.in6,
};

pub const Socket = struct {
    fd: posix.fd_t,
    v4: bool,

    pub const OpenError = error{ SocketFailed, AddressInUse };

    /// Bind to `local`. An IPv4 address makes an IPv4 socket; anything else an IPv6 one that
    /// takes IPv4 too.
    pub fn open(local: Address) OpenError!Socket {
        const v4 = isV4(local);
        const rc = sys.socket(if (v4) sys.AF.INET else sys.AF.INET6, sys.SOCK.DGRAM, 0);
        if (posix.errno(rc) != .SUCCESS) return error.SocketFailed;
        const s: Socket = .{ .fd = @intCast(rc), .v4 = v4 };
        errdefer s.close();
        if (!v4) {
            const off: c_int = 0;
            const ipv6_only: u32 = if (is_linux) 26 else 27;
            if (posix.errno(sys.setsockopt(s.fd, 41, ipv6_only, std.mem.asBytes(&off), @sizeOf(c_int))) != .SUCCESS) return error.SocketFailed;
        }
        // Room for bursts; the kernel may give less, which is fine.
        const room: c_int = 4 << 20;
        _ = sys.setsockopt(s.fd, sys.SOL.SOCKET, sys.SO.RCVBUF, std.mem.asBytes(&room), @sizeOf(c_int));
        _ = sys.setsockopt(s.fd, sys.SOL.SOCKET, sys.SO.SNDBUF, std.mem.asBytes(&room), @sizeOf(c_int));
        var len: posix.socklen_t = undefined;
        const a = s.toSys(local, &len);
        switch (posix.errno(sys.bind(s.fd, &a.any, len))) {
            .SUCCESS => return s,
            .ADDRINUSE => return error.AddressInUse,
            else => return error.SocketFailed,
        }
    }

    pub fn close(s: Socket) void {
        _ = sys.close(s.fd);
    }

    /// The port the kernel gave us, when bound to port 0.
    pub fn localPort(s: Socket) error{SocketFailed}!u16 {
        var a: SockAddr = undefined;
        var len: posix.socklen_t = @sizeOf(SockAddr);
        if (posix.errno(sys.getsockname(s.fd, &a.any, &len)) != .SUCCESS) return error.SocketFailed;
        return std.mem.bigToNative(u16, if (s.v4) a.in.port else a.in6.port);
    }

    fn toSys(s: Socket, a: Address, len: *posix.socklen_t) SockAddr {
        const port = std.mem.nativeToBig(u16, a.port);
        if (s.v4) {
            len.* = @sizeOf(sys.sockaddr.in);
            return .{ .in = .{ .port = port, .addr = @bitCast(a.ip[12..16].*) } };
        }
        len.* = @sizeOf(sys.sockaddr.in6);
        return .{ .in6 = .{ .port = port, .flowinfo = 0, .addr = a.ip, .scope_id = 0 } };
    }

    /// Send one datagram. Failure is a lost datagram, which QUIC recovers from.
    pub fn send(s: Socket, to: Address, bytes: []const u8) void {
        var len: posix.socklen_t = undefined;
        const a = s.toSys(to, &len);
        while (posix.errno(sys.sendto(s.fd, bytes.ptr, bytes.len, 0, &a.any, len)) == .INTR) {}
    }

    pub const Received = struct { from: Address, bytes: []u8 };

    /// The next datagram already waiting, or null.
    pub fn receive(s: Socket, buf: []u8) ?Received {
        while (true) {
            var a: SockAddr = undefined;
            var len: posix.socklen_t = @sizeOf(SockAddr);
            const rc = sys.recvfrom(s.fd, buf.ptr, buf.len, sys.MSG.DONTWAIT, &a.any, &len);
            switch (posix.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                // An ICMP error for an earlier datagram: not about this one (section 14.2.1).
                .CONNREFUSED => continue,
                else => return null,
            }
            const from: Address = if (s.v4)
                .{ .ip = v4_prefix ++ @as([4]u8, @bitCast(a.in.addr)), .port = std.mem.bigToNative(u16, a.in.port) }
            else
                .{ .ip = a.in6.addr, .port = std.mem.bigToNative(u16, a.in6.port) };
            return .{ .from = from, .bytes = buf[0..@intCast(rc)] };
        }
    }

    /// Sleep until a datagram arrives or `until` (as from `now`; null: for ever).
    pub fn wait(s: Socket, until: ?u64) void {
        const timeout: i32 = if (until) |t| blk: {
            const left = t -| now();
            // Rounded up, or the last millisecond would be spent spinning.
            break :blk std.math.lossyCast(i32, (left + 999) / 1000);
        } else -1;
        var fds = [_]sys.pollfd{.{ .fd = s.fd, .events = sys.POLL.IN, .revents = 0 }};
        _ = sys.poll(&fds, 1, timeout);
    }
};
