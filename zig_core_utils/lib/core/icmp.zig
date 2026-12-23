//! Echo requests and replies of ICMP and ICMPv6, for ping.
//!
//! The socket is the kind that any user may open, where the kernel hands over only
//! replies to this process; a raw socket, which needs a privilege and sees everyone's
//! packets, is tried only if there is no such kind. What arrives is untrusted either
//! way: `parse` looks at every length before it reads and at the checksum, and the
//! caller compares the random token that each request carries.

const std = @import("std");
const builtin = @import("builtin");
const core = @import("core.zig");
const sys = @import("sys.zig");
const errno = @import("errno.zig");
const L = std.os.linux;
const c = std.c;

pub const Address = struct {
    v6: bool,
    bytes: [16]u8 = @splat(0),
    /// The interface that a link-local address of IPv6 belongs to.
    scope: u32 = 0,

    pub fn eql(a: *const Address, b: *const Address) bool {
        if (a.v6 != b.v6) return false;
        return std.mem.eql(u8, a.slice(), b.slice()) and (a.scope == b.scope or a.scope == 0 or b.scope == 0);
    }
    pub fn slice(a: *const Address) []const u8 {
        return if (a.v6) &a.bytes else a.bytes[0..4];
    }
    pub fn isMulticast(a: *const Address) bool {
        return if (a.v6) a.bytes[0] == 0xff else a.bytes[0] & 0xf0 == 0xe0;
    }
    pub fn isLinkLocal(a: *const Address) bool {
        return a.v6 and a.bytes[0] == 0xfe and a.bytes[1] & 0xc0 == 0x80;
    }

    pub fn format(a: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!a.v6) return w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] });
        // RFC 5952: the longest run of zero groups, of two at least, becomes "::".
        var g: [8]u16 = undefined;
        for (&g, 0..) |*x, i| x.* = std.mem.readInt(u16, a.bytes[2 * i ..][0..2], .big);
        var best: usize = 8;
        var best_len: usize = 1;
        var i: usize = 0;
        while (i < 8) {
            var n: usize = 0;
            while (i + n < 8 and g[i + n] == 0) n += 1;
            if (n > best_len) {
                best = i;
                best_len = n;
            }
            i += n + 1;
        }
        const mapped = std.mem.eql(u16, g[0..6], &.{ 0, 0, 0, 0, 0, 0xffff });
        i = 0;
        while (i < 8) {
            if (i == best) {
                try w.writeAll("::");
                i += best_len;
                continue;
            }
            if (i > 0 and i != best + best_len) try w.writeByte(':');
            if (mapped and i == 6) return w.print("{d}.{d}.{d}.{d}", .{ a.bytes[12], a.bytes[13], a.bytes[14], a.bytes[15] });
            try w.print("{x}", .{g[i]});
            i += 1;
        }
        if (a.scope != 0) {
            var b: [16]u8 = undefined;
            if (interfaceName(a.scope, &b)) |n| try w.print("%{s}", .{n}) else try w.print("%{d}", .{a.scope});
        }
    }
};

// ── Names and addresses ─────────────────────────────────────────────────────

/// A number as inet_aton reads it: "127.1" and "0x7f.1" are addresses too.
fn parse4(s: []const u8) ?[4]u8 {
    var parts: [4]u32 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |p| {
        if (n == 4 or p.len == 0) return null;
        const hex = p.len > 2 and p[0] == '0' and (p[1] | 32) == 'x';
        const base: u8 = if (hex) 16 else if (p.len > 1 and p[0] == '0') 8 else 10;
        for (p[if (hex) 2 else 0..]) |x| if (!std.ascii.isHex(x)) return null;
        parts[n] = std.fmt.parseInt(u32, if (hex) p[2..] else p, base) catch return null;
        n += 1;
    }
    var v: u64 = 0;
    for (parts[0 .. n - 1], 0..) |p, i| {
        if (p > 255) return null;
        v |= @as(u64, p) << @intCast(24 - 8 * i);
    }
    // The last number fills all bytes that are left.
    if (@as(u64, parts[n - 1]) >= @as(u64, 1) << @intCast(8 * (5 - n))) return null;
    v |= parts[n - 1];
    var r: [4]u8 = undefined;
    std.mem.writeInt(u32, &r, @intCast(v), .big);
    return r;
}

fn parse6(s: []const u8) ?Address {
    const at = std.mem.indexOfScalar(u8, s, '%');
    const x = std.Io.net.Ip6Address.parse(s[0 .. at orelse s.len], 0) catch return null;
    var r: Address = .{ .v6 = true, .bytes = x.bytes };
    if (at) |i| r.scope = interfaceIndex(s[i + 1 ..]) orelse (std.fmt.parseInt(u32, s[i + 1 ..], 10) catch return null);
    return r;
}

/// An address written as a number.
pub fn parseAddress(s: []const u8) ?Address {
    if (parse4(s)) |b| {
        var r: Address = .{ .v6 = false };
        r.bytes[0..4].* = b;
        return r;
    }
    return parse6(s);
}

pub const Family = enum { any, v4, v6 };

/// The addresses of a host: from /etc/hosts and the name servers, and on macOS from
/// the system's own resolver.
pub fn resolve(name: []const u8, family: Family) error{ Unknown, Unavailable }![]const Address {
    const net = std.Io.net;
    const host = net.HostName.init(name) catch return error.Unknown;
    const io = std.Io.Threaded.global_single_threaded.io();
    // An answer has at most 1024 bytes, which 128 addresses do not fit in, so the
    // queue is never full, which would wait for ever.
    const slots = core.alloc(net.HostName.LookupResult, 128);
    var queue: std.Io.Queue(net.HostName.LookupResult) = .init(slots);
    host.lookup(io, &queue, .{ .port = 0, .family = switch (family) {
        .any => null,
        .v4 => .ip4,
        .v6 => .ip6,
    } }) catch |e| return switch (e) {
        error.UnknownHostName, error.NoAddressReturned => error.Unknown,
        else => error.Unavailable,
    };
    var r: std.ArrayListUnmanaged(Address) = .empty;
    while (queue.getOneUncancelable(io)) |x| switch (x) {
        .address => |a| {
            var y: Address = .{ .v6 = a == .ip6 };
            switch (a) {
                .ip4 => |v| y.bytes[0..4].* = v.bytes,
                .ip6 => |v| {
                    y.bytes = v.bytes;
                    y.scope = v.interface.index;
                },
            }
            if ((family == .v4 and y.v6) or (family == .v6 and !y.v6)) continue;
            r.append(core.arena, y) catch core.oom();
        },
        else => {},
    } else |_| {}
    return if (r.items.len == 0) error.Unknown else r.items;
}

/// The name that /etc/hosts gives an address. Name servers are not asked: whoever
/// holds the address decides what they say.
pub fn nameOf(a: *const Address) ?[]const u8 {
    const t = core.input.readFile("/etc/hosts") catch return null;
    var lines = std.mem.splitScalar(u8, t, '\n');
    while (lines.next()) |l| {
        var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(l, '#'), " \t\r");
        const x = parseAddress(it.next() orelse continue) orelse continue;
        if (x.eql(a)) return it.next();
    }
    return null;
}

const Ifreq = extern struct { name: [16]u8 = @splat(0), index: i32 = 0, rest: [20]u8 = @splat(0) };

pub fn interfaceIndex(name: []const u8) ?u32 {
    var r: Ifreq = .{};
    if (name.len == 0 or name.len >= r.name.len) return null;
    @memcpy(r.name[0..name.len], name);
    if (!sys.is_linux) {
        const i = C.if_nametoindex(@ptrCast(&r.name));
        return if (i == 0) null else i;
    }
    const s = socket(false, .datagram_ip) catch return null;
    defer sys.close(s);
    _ = lx(L.syscall3(.ioctl, u(s), 0x8933, @intFromPtr(&r))) catch return null;
    return @intCast(r.index);
}

fn interfaceName(index: u32, b: *[16]u8) ?[]const u8 {
    if (!sys.is_linux) return std.mem.span(C.if_indextoname(index, b) orelse return null);
    var r: Ifreq = .{ .index = @bitCast(index) };
    const s = socket(false, .datagram_ip) catch return null;
    defer sys.close(s);
    _ = lx(L.syscall3(.ioctl, u(s), 0x8910, @intFromPtr(&r))) catch return null;
    b.* = r.name;
    return std.mem.sliceTo(b, 0);
}

// ── System calls ────────────────────────────────────────────────────────────

const C = struct {
    extern "c" fn if_nametoindex(name: [*:0]const u8) c_uint;
    extern "c" fn if_indextoname(index: c_uint, buf: *[16]u8) ?[*:0]const u8;
    extern "c" fn socket(domain: c_int, kind: c_int, protocol: c_int) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, value: *const anyopaque, len: c_uint) c_int;
    extern "c" fn bind(fd: c_int, a: *const Sockaddr, len: c_uint) c_int;
    extern "c" fn connect(fd: c_int, a: *const Sockaddr, len: c_uint) c_int;
    extern "c" fn getsockname(fd: c_int, a: *Sockaddr, len: *c_uint) c_int;
    extern "c" fn sendto(fd: c_int, b: [*]const u8, n: usize, flags: c_int, a: ?*const Sockaddr, len: c_uint) isize;
    extern "c" fn recvmsg(fd: c_int, m: *Msghdr, flags: c_int) isize;
};

fn u(fd: sys.fd_t) usize {
    return @bitCast(@as(isize, fd));
}
fn lx(r: usize) sys.Error!usize {
    const s: isize = @bitCast(r);
    if (s < 0 and s > -4096) return errno.from(@enumFromInt(@as(u16, @intCast(-s))));
    return r;
}
fn cx(r: anytype) sys.Error!usize {
    if (r < 0) return errno.from(@enumFromInt(c._errno().*));
    return @intCast(r);
}

/// struct sockaddr_in and sockaddr_in6.
const Sockaddr = extern struct {
    family: [2]u8 = @splat(0),
    port: [2]u8 = @splat(0),
    /// The address of IPv4, or the flow label of IPv6.
    a: [4]u8 = @splat(0),
    b: [16]u8 = @splat(0),
    scope: u32 = 0,

    const inet6: u8 = if (sys.is_linux) 10 else 30;

    fn init(a: *const Address) Sockaddr {
        var r: Sockaddr = .{};
        const f: u8 = if (a.v6) inet6 else 2;
        // BSD has a byte for the length where Linux has a wider family.
        r.family = if (sys.is_linux) @bitCast(@as(u16, f)) else .{ @intCast(len(a.v6)), f };
        if (a.v6) {
            r.b = a.bytes;
            r.scope = a.scope;
        } else r.a = a.bytes[0..4].*;
        return r;
    }
    fn len(v6: bool) u32 {
        return if (v6) 28 else 16;
    }
    fn address(s: *const Sockaddr) ?Address {
        const f: u16 = if (sys.is_linux) @bitCast(s.family) else s.family[1];
        if (f == inet6) return .{ .v6 = true, .bytes = s.b, .scope = s.scope };
        if (f != 2) return null;
        var r: Address = .{ .v6 = false };
        r.bytes[0..4].* = s.a;
        return r;
    }
    fn portNumber(s: *const Sockaddr) u16 {
        return std.mem.readInt(u16, &s.port, .big);
    }
};

const Iovec = extern struct { base: [*]u8, len: usize };
const Msghdr = extern struct {
    name: *Sockaddr,
    name_len: u32,
    iov: *Iovec,
    iov_len: if (sys.is_linux) usize else c_int,
    control: [*]align(8) u8,
    control_len: if (sys.is_linux) usize else c_uint,
    flags: c_int = 0,
};

const SocketKind = enum { datagram, raw, datagram_ip };

fn socket(v6: bool, k: SocketKind) sys.Error!sys.fd_t {
    const domain: u32 = if (v6) Sockaddr.inet6 else 2;
    const kind: u32 = if (k == .raw) 3 else 2;
    const protocol: u32 = if (k == .datagram_ip) 0 else if (v6) 58 else 1;
    const fd = try if (sys.is_linux)
        lx(L.syscall3(.socket, domain, kind | 0o2000000, protocol))
    else
        cx(C.socket(@intCast(domain), @intCast(kind), @intCast(protocol)));
    return sys.aboveStandard(@intCast(fd));
}

fn connect(fd: sys.fd_t, a: *const Address, port: u16) sys.Error!void {
    var s: Sockaddr = .init(a);
    std.mem.writeInt(u16, &s.port, port, .big);
    const n = Sockaddr.len(a.v6);
    _ = try if (sys.is_linux) lx(L.syscall3(.connect, u(fd), @intFromPtr(&s), n)) else cx(C.connect(fd, &s, n));
}

fn localName(fd: sys.fd_t) sys.Error!Sockaddr {
    var s: Sockaddr = .{};
    var n: c_uint = @sizeOf(Sockaddr);
    _ = try if (sys.is_linux) lx(L.syscall3(.getsockname, u(fd), @intFromPtr(&s), @intFromPtr(&n))) else cx(C.getsockname(fd, &s, &n));
    return s;
}

fn setOption(fd: sys.fd_t, level: i32, name: i32, value: []const u8) sys.Error!void {
    _ = try if (sys.is_linux)
        lx(L.syscall5(.setsockopt, u(fd), @intCast(level), @intCast(name), @intFromPtr(value.ptr), value.len))
    else
        cx(C.setsockopt(fd, level, name, value.ptr, @intCast(value.len)));
}

// ── The socket ──────────────────────────────────────────────────────────────

/// Settings by the numbers of Linux and of macOS; 0 is one that it does not have.
pub const Setting = enum {
    debug,
    broadcast,
    send_buffer,
    receive_buffer,
    mark,
    class,
    ttl,
    multicast_ttl,
    multicast_loop,
    discover,

    fn numbers(s: Setting, v6: bool) [2]i32 {
        const lin = sys.is_linux;
        const socket_level: i32 = if (lin) 1 else 0xffff;
        const level: i32 = if (v6) 41 else 0;
        return switch (s) {
            .debug => .{ socket_level, 1 },
            .broadcast => .{ socket_level, if (lin) 6 else 0x20 },
            .send_buffer => .{ socket_level, if (lin) 7 else 0x1001 },
            .receive_buffer => .{ socket_level, if (lin) 8 else 0x1002 },
            .mark => .{ socket_level, if (lin) 36 else 0 },
            .class => .{ level, if (v6) (if (lin) 67 else 36) else if (lin) 1 else 3 },
            .ttl => .{ level, if (v6) (if (lin) 16 else 4) else if (lin) 2 else 4 },
            .multicast_ttl => .{ level, if (v6) (if (lin) 18 else 10) else if (lin) 33 else 10 },
            .multicast_loop => .{ level, if (v6) (if (lin) 19 else 11) else if (lin) 34 else 11 },
            .discover => .{ level, if (v6) (if (lin) 23 else 62) else if (lin) 10 else 28 },
        };
    }
};

pub const Received = struct {
    bytes: []const u8,
    from: ?Address,
    /// From the control data, where the packet comes without its header.
    ttl: ?u8 = null,
    fault: ?Fault = null,
    /// Bytes did not fit the buffer.
    cut: bool = false,
};

/// An error that the kernel reports for a packet that was sent.
pub const Fault = struct { number: u32, local: bool, kind: u8, code: u8, info: u32, by: ?Address };

pub const Socket = struct {
    fd: sys.fd_t,
    v6: bool,
    raw: bool,
    /// The number in requests that tells whose they are.
    ident: u16,

    /// Open the kind for any user, else a raw one.
    pub fn open(v6: bool) sys.Error!Socket {
        if (socket(v6, .datagram)) |fd| {
            return .{ .fd = fd, .v6 = v6, .raw = false, .ident = 0 };
        } else |e| {
            const fd = socket(v6, .raw) catch |e2| return if (e == error.EACCES) e else e2;
            var s: Socket = .{ .fd = fd, .v6 = v6, .raw = true, .ident = 0 };
            s.filter();
            return s;
        }
    }

    /// Have the kernel drop what is not a reply, to be woken less. Errors still come,
    /// by the error queue.
    fn filter(s: *Socket) void {
        if (!sys.is_linux) return;
        // Set bits are dropped.
        if (s.v6) {
            var f: [8]u32 = @splat(0xffffffff);
            f[129 / 32] = ~(@as(u32, 1) << (129 % 32));
            setOption(s.fd, 58, 1, std.mem.asBytes(&f)) catch {};
        } else setOption(s.fd, 255, 1, std.mem.asBytes(&~@as(u32, 1))) catch {};
    }

    /// Take the source address, or any if null, and the number for requests.
    pub fn bind(s: *Socket, source: ?*const Address, ident: ?u16) sys.Error!void {
        var number: [2]u8 = undefined;
        try sys.random(&number);
        const wanted = ident orelse std.mem.readInt(u16, &number, .big) | 1;
        const any: Address = .{ .v6 = s.v6 };
        var a: Sockaddr = .init(source orelse &any);
        // The kernel picks a number for a datagram socket if none is asked for.
        if (!s.raw and sys.is_linux) std.mem.writeInt(u16, &a.port, ident orelse 0, .big);
        s.ident = wanted;
        const n = Sockaddr.len(s.v6);
        if (source != null or (!s.raw and sys.is_linux)) {
            _ = try if (sys.is_linux) lx(L.syscall3(.bind, u(s.fd), @intFromPtr(&a), n)) else cx(C.bind(s.fd, &a, n));
        }
        if (!s.raw and sys.is_linux) s.ident = (try localName(s.fd)).portNumber();
    }

    pub fn connectTo(s: *Socket, a: *const Address) sys.Error!void {
        return connect(s.fd, a, 0);
    }

    pub fn set(s: *Socket, what: Setting, value: i32) sys.Error!void {
        const n = what.numbers(s.v6);
        if (n[1] == 0) return error.EOPNOTSUPP;
        // Linux has four ways to treat the size of the path, macOS only a flag not to split.
        const v = if (what == .discover and !sys.is_linux) @intFromBool(value >= 2) else value;
        return setOption(s.fd, n[0], n[1], std.mem.asBytes(&v));
    }

    pub fn setInterface(s: *Socket, name: []const u8) sys.Error!void {
        return useInterface(s.fd, s.v6, name);
    }

    /// Ask for the hop count of packets, and for errors as a queue of their own.
    pub fn wantDetails(s: *Socket) void {
        const on = std.mem.asBytes(&@as(i32, 1));
        const level: i32 = if (s.v6) 41 else 0;
        if (sys.is_linux) {
            setOption(s.fd, level, if (s.v6) 51 else 12, on) catch {};
            setOption(s.fd, level, if (s.v6) 25 else 11, on) catch {};
        } else if (s.v6) setOption(s.fd, level, 37, on) catch {};
    }

    pub fn send(s: *Socket, packet: []const u8, to: *const Address) sys.Error!void {
        const a: Sockaddr = .init(to);
        const n = Sockaddr.len(s.v6);
        _ = try if (sys.is_linux)
            lx(L.syscall6(.sendto, u(s.fd), @intFromPtr(packet.ptr), packet.len, 0, @intFromPtr(&a), n))
        else
            cx(C.sendto(s.fd, packet.ptr, packet.len, 0, &a, n));
    }

    /// Wait until something can be read, for so many nanoseconds.
    pub fn wait(s: *Socket, ns: u64) void {
        if (sys.is_linux) {
            var p: [1]L.pollfd = .{.{ .fd = s.fd, .events = 1, .revents = 0 }};
            const t: [2]i64 = .{ @intCast(ns / 1000000000), @intCast(ns % 1000000000) };
            _ = L.syscall5(.ppoll, @intFromPtr(&p), 1, @intFromPtr(&t), 0, 8);
        } else {
            var p: [1]c.pollfd = .{.{ .fd = s.fd, .events = 1, .revents = 0 }};
            // Rounded up, so that a short wait does not become a busy loop.
            _ = c.poll(&p, 1, @intCast(@min((ns + 999999) / 1000000, 1000000)));
        }
    }

    /// The next packet, or null if there is none. With `errors` one of the error queue.
    pub fn receive(s: *Socket, buf: []u8, errors: bool) sys.Error!?Received {
        var from: Sockaddr = .{};
        var iov: Iovec = .{ .base = buf.ptr, .len = buf.len };
        var control: [512]u8 align(8) = undefined;
        var m: Msghdr = .{ .name = &from, .name_len = @sizeOf(Sockaddr), .iov = &iov, .iov_len = 1, .control = &control, .control_len = control.len };
        const dont_wait: u32 = if (sys.is_linux) 0x40 else 0x80;
        const n = (if (sys.is_linux)
            lx(L.syscall3(.recvmsg, u(s.fd), @intFromPtr(&m), dont_wait | @as(u32, if (errors) 0x2000 else 0)))
        else if (errors)
            return null
        else
            cx(C.recvmsg(s.fd, &m, @intCast(dont_wait)))) catch |e| return if (e == error.EAGAIN or e == error.EINTR) null else e;
        var r: Received = .{ .bytes = buf[0..@min(n, buf.len)], .from = from.address() };
        r.cut = m.flags & @as(c_int, if (sys.is_linux) 0x20 else 0x10) != 0;
        details(&r, control[0..@min(@as(usize, @intCast(m.control_len)), control.len)], s.v6);
        return r;
    }
};

/// Read control messages: a length, a level and a type before each.
fn details(r: *Received, control: []align(8) const u8, v6: bool) void {
    const e = builtin.cpu.arch.endian();
    const word = if (sys.is_linux) 8 else 4;
    const head = word + 8;
    var i: usize = 0;
    while (i + head <= control.len) {
        const len: usize = if (sys.is_linux) std.math.cast(usize, std.mem.readInt(u64, control[i..][0..8], e)) orelse return else std.mem.readInt(u32, control[i..][0..4], e);
        if (len < head or len > control.len - i) return;
        const level = std.mem.readInt(i32, control[i + word ..][0..4], e);
        const kind = std.mem.readInt(i32, control[i + word + 4 ..][0..4], e);
        const data = control[i + head .. i + len];
        const ttl_kind: i32 = if (v6) (if (sys.is_linux) 52 else 47) else 2;
        const fault_kind: i32 = if (v6) 25 else 11;
        if (level == @as(i32, if (v6) 41 else 0)) {
            if (kind == ttl_kind and data.len >= 4) {
                r.ttl = std.math.cast(u8, std.mem.readInt(i32, data[0..4], e));
            } else if (sys.is_linux and kind == fault_kind and data.len >= 16) {
                // struct sock_extended_err, and after it who sent the error.
                var f: Fault = .{ .number = std.mem.readInt(u32, data[0..4], e), .local = data[4] != 2 and data[4] != 3, .kind = data[5], .code = data[6], .info = std.mem.readInt(u32, data[8..12], e), .by = null };
                var a: Sockaddr = .{};
                const rest = data[16..];
                const k = @min(rest.len, @sizeOf(Sockaddr));
                @memcpy(std.mem.asBytes(&a)[0..k], rest[0..k]);
                if (!f.local) f.by = a.address();
                r.fault = f;
            }
        }
        i += std.mem.alignForward(usize, len, word);
    }
}

fn useInterface(fd: sys.fd_t, v6: bool, name: []const u8) sys.Error!void {
    if (sys.is_linux) {
        if (name.len >= 16) return error.ENODEV;
        return setOption(fd, 1, 25, name);
    }
    const i = interfaceIndex(name) orelse return error.ENXIO;
    return setOption(fd, if (v6) 41 else 0, if (v6) 125 else 25, std.mem.asBytes(&i));
}

pub const Route = struct { source: Address, target: Address };

/// Find out how packets to an address leave, without sending any.
pub fn route(to: *const Address, interface: ?[]const u8, broadcast: bool, class: ?i32) sys.Error!Route {
    const fd = try socket(to.v6, .datagram_ip);
    defer sys.close(fd);
    if (interface) |n| try useInterface(fd, to.v6, n);
    var s: Socket = .{ .fd = fd, .v6 = to.v6, .raw = false, .ident = 0 };
    if (broadcast) try s.set(.broadcast, 1);
    if (class) |x| s.set(.class, x) catch {};
    try connect(fd, to, 1025);
    const source = (try localName(fd)).address() orelse return error.EAFNOSUPPORT;
    var target = to.*;
    // The address of all zeros stands for this host.
    if (std.mem.allEqual(u8, to.slice(), 0)) target = source;
    return .{ .source = source, .target = target };
}

// ── Packets ─────────────────────────────────────────────────────────────────

pub const header_len = 8;

/// RFC 1071: the ones' complement of the ones' complement sum. 0 for a whole message
/// that has the right one inside.
pub fn checksum(b: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < b.len) : (i += 2) {
        sum += std.mem.readInt(u16, b[i..][0..2], .big);
        sum = (sum & 0xffff) + (sum >> 16);
    }
    if (i < b.len) sum += @as(u32, b[i]) << 8;
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return ~@as(u16, @intCast(sum));
}

/// Write the header of a request in front of its data.
pub fn request(packet: []u8, v6: bool, ident: u16, seq: u16) void {
    packet[0] = if (v6) 128 else 8;
    packet[1] = 0;
    std.mem.writeInt(u16, packet[2..4], 0, .big);
    std.mem.writeInt(u16, packet[4..6], ident, .big);
    std.mem.writeInt(u16, packet[6..8], seq, .big);
    // That of ICMPv6 covers the addresses too, and the kernel fills it in.
    if (!v6) std.mem.writeInt(u16, packet[2..4], checksum(packet), .big);
}

pub const Message = union(enum) {
    /// `intact` is whether its checksum is right.
    reply: struct { ident: u16, seq: u16, data: []const u8, ttl: ?u8, intact: bool },
    /// An error about a request; `to` is where that went.
    fault: struct { kind: u8, code: u8, info: u32, ident: u16, seq: u16, to: Address },
    /// Anything else, and what is damaged.
    other,
};

/// Take apart what a socket received; `header` says that the one of IPv4 comes first.
pub fn parse(packet: []const u8, v6: bool, header: bool) Message {
    var b = packet;
    var ttl: ?u8 = null;
    if (header) {
        if (v6) return .other;
        const h = ip4(b) orelse return .other;
        if (h.fragment) return .other;
        ttl = b[8];
        b = b[h.len..];
    }
    if (b.len < header_len) return .other;
    // The kernel has looked at that of ICMPv6.
    const intact = v6 or checksum(b) == 0;
    const ident = std.mem.readInt(u16, b[4..6], .big);
    const seq = std.mem.readInt(u16, b[6..8], .big);
    if (b[0] == @as(u8, if (v6) 129 else 0)) {
        if (b[1] != 0) return .other;
        return .{ .reply = .{ .ident = ident, .seq = seq, .data = b[header_len..], .ttl = ttl, .intact = intact } };
    }
    if (!intact) return .other;
    switch (b[0]) {
        1, 2 => if (!v6) return .other,
        3, 4 => {},
        5, 11, 12 => if (v6) return .other,
        else => return .other,
    }
    // Behind the header an error quotes the start of the packet that caused it.
    const q = b[header_len..];
    const e = quoted(q, v6) orelse return .other;
    return .{ .fault = .{ .kind = b[0], .code = b[1], .info = std.mem.readInt(u32, b[4..8], .big), .ident = e.ident, .seq = e.seq, .to = e.to } };
}

fn ip4(b: []const u8) ?struct { len: usize, fragment: bool } {
    if (b.len < 20 or b[0] >> 4 != 4) return null;
    const len = @as(usize, b[0] & 15) * 4;
    if (len < 20 or len > b.len or b[9] != 1) return null;
    // macOS changes the order of the bytes in the offset; no reply is a fragment by then.
    return .{ .len = len, .fragment = sys.is_linux and std.mem.readInt(u16, b[6..8], .big) & 0x3fff != 0 };
}

fn quoted(q: []const u8, v6: bool) ?struct { ident: u16, seq: u16, to: Address } {
    var to: Address = .{ .v6 = v6 };
    var inner: []const u8 = undefined;
    if (v6) {
        if (q.len < 48 or q[0] >> 4 != 6 or q[6] != 58) return null;
        to.bytes = q[24..40].*;
        inner = q[40..];
    } else {
        const h = ip4(q) orelse return null;
        to.bytes[0..4].* = q[16..20].*;
        inner = q[h.len..];
    }
    const r = echoOf(inner, v6) orelse return null;
    return .{ .ident = r[0], .seq = r[1], .to = to };
}

/// Number and sequence of an echo request.
pub fn echoOf(b: []const u8, v6: bool) ?[2]u16 {
    if (b.len < header_len or b[0] != @as(u8, if (v6) 128 else 8) or b[1] != 0) return null;
    return .{ std.mem.readInt(u16, b[4..6], .big), std.mem.readInt(u16, b[6..8], .big) };
}

/// What an error means, in the words of iputils.
pub fn describe(b: []u8, v6: bool, kind: u8, code: u8, info: u32) []const u8 {
    if (v6) switch (kind) {
        1 => return switch (code) {
            0 => "Destination unreachable: No route",
            1 => "Destination unreachable: Administratively prohibited",
            2 => "Destination unreachable: Beyond scope of source address",
            3 => "Destination unreachable: Address unreachable",
            4 => "Destination unreachable: Port unreachable",
            5 => "Destination unreachable: Source address failed ingress/egress policy",
            6 => "Destination unreachable: Reject route to destination",
            else => std.fmt.bufPrint(b, "Destination unreachable: Unknown code {d}", .{code}) catch unreachable,
        },
        2 => return std.fmt.bufPrint(b, "Packet too big: mtu={d}", .{info}) catch unreachable,
        3 => return switch (code) {
            0 => "Time exceeded: Hop limit",
            1 => "Time exceeded: Defragmentation failure",
            else => std.fmt.bufPrint(b, "Time exceeded: code {d}", .{code}) catch unreachable,
        },
        4 => return switch (code) {
            0 => std.fmt.bufPrint(b, "Parameter problem: Wrong header field at {d}", .{info}),
            1 => std.fmt.bufPrint(b, "Parameter problem: Unknown header at {d}", .{info}),
            2 => std.fmt.bufPrint(b, "Parameter problem: Unknown option at {d}", .{info}),
            else => std.fmt.bufPrint(b, "Parameter problem: code {d} at {d}", .{ code, info }),
        } catch unreachable,
        else => {},
    } else switch (kind) {
        3 => return switch (code) {
            0 => "Destination Net Unreachable",
            1 => "Destination Host Unreachable",
            2 => "Destination Protocol Unreachable",
            3 => "Destination Port Unreachable",
            4 => std.fmt.bufPrint(b, "Frag needed and DF set (mtu = {d})", .{info & 0xffff}) catch unreachable,
            5 => "Source Route Failed",
            6 => "Destination Net Unknown",
            7 => "Destination Host Unknown",
            8 => "Source Host Isolated",
            9 => "Destination Net Prohibited",
            10 => "Destination Host Prohibited",
            11 => "Destination Net Unreachable for Type of Service",
            12 => "Destination Host Unreachable for Type of Service",
            13 => "Packet filtered",
            14 => "Precedence Violation",
            15 => "Precedence Cutoff",
            else => std.fmt.bufPrint(b, "Dest Unreachable, Bad Code: {d}", .{code}) catch unreachable,
        },
        4 => return "Source Quench",
        5 => return "Redirect",
        11 => return switch (code) {
            0 => "Time to live exceeded",
            1 => "Frag reassembly time exceeded",
            else => std.fmt.bufPrint(b, "Time exceeded, Bad Code: {d}", .{code}) catch unreachable,
        },
        12 => return std.fmt.bufPrint(b, "Parameter problem: pointer = {d}", .{info >> 24}) catch unreachable,
        else => {},
    }
    return std.fmt.bufPrint(b, "Bad ICMP type: {d}", .{kind}) catch unreachable;
}

// ── Tests ───────────────────────────────────────────────────────────────────

test "checksum of the example in RFC 1071" {
    // Section 3: the sum of these is ddf2.
    try std.testing.expectEqual(~@as(u16, 0xddf2), checksum(&.{ 0x00, 0x01, 0xf2, 0x03, 0xf4, 0xf5, 0xf6, 0xf7 }));
    // An odd byte counts as the high one of a pair.
    try std.testing.expectEqual(~@as(u16, 0x0200), checksum(&.{ 0x01, 0x00, 0x01 }));
}

test "addresses as RFC 5952 and inet_aton write them" {
    // From RFC 5952, sections 4 and 5, and inet(3).
    const cases = [_][2][]const u8{
        .{ "2001:0db8:0:0:1:0:0:1", "2001:db8::1:0:0:1" }, .{ "2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1" },
        .{ "2001:0:0:1:0:0:0:1", "2001:0:0:1::1" },        .{ "2001:DB8::ABCD", "2001:db8::abcd" },
        .{ "::", "::" },                                   .{ "::1", "::1" },
        .{ "1::", "1::" },                                 .{ "::ffff:192.0.2.1", "::ffff:192.0.2.1" },
        .{ "127.1", "127.0.0.1" },                         .{ "0x7f.0.0.1", "127.0.0.1" },
        .{ "010.0.0.1", "8.0.0.1" },                       .{ "2130706433", "127.0.0.1" },
        .{ "10.1.258", "10.1.1.2" },
    };
    var b: [64]u8 = undefined;
    for (cases) |x| try std.testing.expectEqualStrings(x[1], try std.fmt.bufPrint(&b, "{f}", .{parseAddress(x[0]).?}));
    for ([_][]const u8{ "", ".", "1.", "256.1.1.1", "1.2.3.4.5", "1.2.3.256", "4294967296", "08.1.1.1", "a.b", ":::", "1:2", "-1", "+1.1" }) |s| {
        try std.testing.expectEqual(null, parseAddress(s));
    }
}

/// Received on a raw socket after "ping -c1 -s4 -e 4660 -p 61" of iputils: the reply
/// of 127.0.0.1, and Linux's error about 10.0.2.99, where nobody is.
const reply_packet = [_]u8{ 0x45, 0x00, 0x00, 0x20, 0xa5, 0xf4, 0x00, 0x00, 0x40, 0x01, 0xd6, 0xe6, 0x7f, 0x00, 0x00, 0x01, 0x7f, 0x00, 0x00, 0x01, 0x00, 0x00, 0x2b, 0x08, 0x12, 0x34, 0x00, 0x01, 0x61, 0x61, 0x61, 0x61 };
const error_packet = [_]u8{ 0x45, 0xc0, 0x00, 0x3c, 0x26, 0x8c, 0x00, 0x00, 0x40, 0x01, 0x3b, 0x58, 0x0a, 0x00, 0x02, 0x0f, 0x0a, 0x00, 0x02, 0x0f, 0x03, 0x01, 0xfc, 0xfe, 0x00, 0x00, 0x00, 0x00, 0x45, 0x00, 0x00, 0x20, 0xf4, 0xa1, 0x40, 0x00, 0x40, 0x01, 0x2d, 0xca, 0x0a, 0x00, 0x02, 0x0f, 0x0a, 0x00, 0x02, 0x63, 0x08, 0x00, 0x23, 0x08, 0x12, 0x34, 0x00, 0x01, 0x61, 0x61, 0x61, 0x61 };

fn isOther(packet: []const u8) bool {
    return parse(packet, false, true) == .other;
}

test "a reply, and what is refused" {
    const m = parse(&reply_packet, false, true).reply;
    try std.testing.expectEqual(4660, m.ident);
    try std.testing.expectEqual(1, m.seq);
    try std.testing.expectEqual(64, m.ttl.?);
    try std.testing.expectEqualStrings("aaaa", m.data);
    // Every shorter one, and every one with a bit changed in the message.
    for (0..reply_packet.len) |n| {
        const y = parse(reply_packet[0..n], false, true);
        try std.testing.expect(y == .other or !y.reply.intact);
    }
    for (20 * 8..reply_packet.len * 8) |i| {
        var x = reply_packet;
        x[i / 8] ^= @as(u8, 1) << @intCast(i % 8);
        const y = parse(&x, false, true);
        try std.testing.expect(y == .other or !y.reply.intact);
    }
}

test "an error about a request" {
    const f = parse(&error_packet, false, true).fault;
    var b: [100]u8 = undefined;
    try std.testing.expectEqualStrings("Destination Host Unreachable", describe(&b, false, f.kind, f.code, f.info));
    try std.testing.expectEqual(4660, f.ident);
    try std.testing.expectEqual(1, f.seq);
    try std.testing.expectEqualSlices(u8, &.{ 10, 0, 2, 99 }, f.to.slice());
    for (0..error_packet.len) |n| try std.testing.expect(isOther(error_packet[0..n]));
}

test "any bytes at all" {
    var prng: std.Random.DefaultPrng = .init(792);
    const r = prng.random();
    var b: [128]u8 align(8) = undefined;
    var t: [128]u8 = undefined;
    for (0..20000) |_| {
        r.bytes(&b);
        const n = r.uintAtMost(usize, b.len);
        // Likely enough to get past the first checks.
        if (r.boolean()) b[0] = 0x45;
        if (r.boolean()) b[9] = 1;
        _ = parse(b[0..n], r.boolean(), r.boolean());
        var x: Received = .{ .bytes = b[0..0], .from = null };
        if (r.boolean()) @memset(b[1..8], 0);
        details(&x, b[0..n], r.boolean());
        _ = describe(&t, r.boolean(), b[0], b[1], r.int(u32));
    }
}
