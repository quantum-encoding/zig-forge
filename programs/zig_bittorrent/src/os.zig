//! Sockets, clock and randomness: Linux (and Zigix, which has its system calls) without libc, and
//! macOS. Everything is non-blocking and on one thread.

const std = @import("std");
const builtin = @import("builtin");
const bt = @import("zig_bittorrent");
const Address = bt.address.Address;
const posix = std.posix;
const system = posix.system;
const linux = std.os.linux;

pub const Fd = i32;
pub const Error = error{ SocketFailed, AddressInUse, ConnectionFailed };

/// Milliseconds on a clock that nobody sets.
pub fn now() u64 {
    return micros() / 1000;
}

pub fn micros() u64 {
    var ts: posix.timespec = undefined;
    if (posix.errno(system.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) @panic("no clock");
    return @as(u64, @intCast(ts.sec)) * 1_000_000 + @as(u64, @intCast(ts.nsec)) / 1000;
}

fn fillRandom(_: *anyopaque, buf: []u8) void {
    if (builtin.os.tag != .linux) return std.c.arc4random_buf(buf.ptr, buf.len);
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.getrandom(buf[done..].ptr, buf.len - done, 0);
        switch (linux.errno(n)) {
            .SUCCESS => done += n,
            .INTR => {},
            else => @panic("no random numbers"),
        }
    }
}
var no_state: u8 = 0;
pub const random: std.Random = .{ .ptr = &no_state, .fillFn = fillRandom };

const Sockaddr = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,

    fn from(a: Address) struct { Sockaddr, posix.socklen_t } {
        return switch (a) {
            .ip4 => |v| .{ .{ .in = .{ .port = std.mem.nativeToBig(u16, v.port), .addr = @bitCast(v.bytes) } }, @sizeOf(posix.sockaddr.in) },
            .ip6 => |v| .{ .{ .in6 = .{ .port = std.mem.nativeToBig(u16, v.port), .flowinfo = 0, .addr = v.bytes, .scope_id = 0 } }, @sizeOf(posix.sockaddr.in6) },
        };
    }

    fn address(s: *const Sockaddr) ?Address {
        return switch (s.any.family) {
            posix.AF.INET => .{ .ip4 = .{ .bytes = @bitCast(s.in.addr), .port = std.mem.bigToNative(u16, s.in.port) } },
            posix.AF.INET6 => bt.address.unmap(.{ .ip6 = .{ .bytes = s.in6.addr, .port = std.mem.bigToNative(u16, s.in6.port) } }),
            else => null,
        };
    }
};

fn make(a: Address, kind: u32) Error!Fd {
    const r = system.socket(if (a == .ip4) posix.AF.INET else posix.AF.INET6, kind, 0);
    if (posix.errno(r) != .SUCCESS) return error.SocketFailed;
    const fd: Fd = @intCast(r);
    errdefer close(fd);
    try unblock(fd);
    return fd;
}

fn unblock(fd: Fd) Error!void {
    const flags = system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    if (posix.errno(flags) != .SUCCESS) return error.SocketFailed;
    const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
    if (posix.errno(system.fcntl(fd, posix.F.SETFL, @as(usize, @intCast(flags)) | nonblock)) != .SUCCESS) return error.SocketFailed;
    // Not for programs that are started later.
    _ = system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
}

fn set(fd: Fd, level: i32, option: u32, value: c_int) void {
    posix.setsockopt(fd, level, option, std.mem.asBytes(&value)) catch {};
}

fn tune(fd: Fd) void {
    set(fd, posix.IPPROTO.TCP, posix.TCP.NODELAY, 1);
    if (@hasDecl(posix.SO, "NOSIGPIPE")) set(fd, posix.SOL.SOCKET, posix.SO.NOSIGPIPE, 1);
}

pub fn listen(a: Address) Error!Fd {
    const fd = try make(a, posix.SOCK.STREAM);
    errdefer close(fd);
    set(fd, posix.SOL.SOCKET, posix.SO.REUSEADDR, 1);
    try bind(fd, a);
    if (posix.errno(system.listen(fd, 64)) != .SUCCESS) return error.SocketFailed;
    return fd;
}

fn bind(fd: Fd, a: Address) Error!void {
    if (a == .ip6) set(fd, posix.IPPROTO.IPV6, if (builtin.os.tag == .linux) linux.IPV6.V6ONLY else 27, 1);
    const s, const len = Sockaddr.from(a);
    switch (posix.errno(system.bind(fd, &s.any, len))) {
        .SUCCESS => {},
        .ADDRINUSE => return error.AddressInUse,
        else => return error.SocketFailed,
    }
}

pub fn localAddress(fd: Fd) ?Address {
    var s: Sockaddr = undefined;
    var len: posix.socklen_t = @sizeOf(Sockaddr);
    if (posix.errno(system.getsockname(fd, &s.any, &len)) != .SUCCESS) return null;
    return s.address();
}

/// Begins to connect; `connected` tells what became of it once the socket can be written.
pub fn connect(a: Address) Error!Fd {
    const fd = try make(a, posix.SOCK.STREAM);
    errdefer close(fd);
    tune(fd);
    const s, const len = Sockaddr.from(a);
    switch (posix.errno(system.connect(fd, &s.any, len))) {
        .SUCCESS, .INPROGRESS, .INTR => return fd,
        else => return error.ConnectionFailed,
    }
}

pub fn connected(fd: Fd) bool {
    var s: Sockaddr = undefined;
    var len: posix.socklen_t = @sizeOf(Sockaddr);
    return posix.errno(system.getpeername(fd, &s.any, &len)) == .SUCCESS;
}

/// Null when nobody is waiting.
pub fn accept(listener: Fd) ?struct { Fd, Address } {
    var s: Sockaddr = undefined;
    var len: posix.socklen_t = @sizeOf(Sockaddr);
    const r = system.accept(listener, &s.any, &len);
    if (posix.errno(r) != .SUCCESS) return null;
    const fd: Fd = @intCast(r);
    const a = s.address() orelse {
        close(fd);
        return null;
    };
    unblock(fd) catch {
        close(fd);
        return null;
    };
    tune(fd);
    return .{ fd, a };
}

pub const Result = union(enum) { done: usize, wait, closed };

pub fn receive(fd: Fd, buf: []u8) Result {
    while (true) {
        const n = system.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        switch (posix.errno(n)) {
            .SUCCESS => return if (n == 0) .closed else .{ .done = @intCast(n) },
            .INTR => {},
            .AGAIN => return .wait,
            else => return .closed,
        }
    }
}

pub fn send(fd: Fd, bytes: []const u8) Result {
    const flags = if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
    while (true) {
        const n = system.sendto(fd, bytes.ptr, bytes.len, flags, null, 0);
        switch (posix.errno(n)) {
            .SUCCESS => return .{ .done = @intCast(n) },
            .INTR => {},
            .AGAIN => return .wait,
            else => return .closed,
        }
    }
}

/// A socket for datagrams.
pub fn datagrams(a: Address) Error!Fd {
    const fd = try make(a, posix.SOCK.DGRAM);
    errdefer close(fd);
    for ([_]u32{ posix.SO.RCVBUF, posix.SO.SNDBUF }) |o| set(fd, posix.SOL.SOCKET, o, 2 << 20);
    try bind(fd, a);
    return fd;
}

/// Null when none is waiting. What is longer than `buf` is cut off.
pub fn receiveFrom(fd: Fd, buf: []u8) ?struct { []u8, Address } {
    // Some systems report here that an earlier datagram did not arrive.
    for (0..16) |_| {
        var s: Sockaddr = undefined;
        var len: posix.socklen_t = @sizeOf(Sockaddr);
        const n = system.recvfrom(fd, buf.ptr, buf.len, 0, &s.any, &len);
        switch (posix.errno(n)) {
            .SUCCESS => return .{ buf[0..@intCast(n)], s.address() orelse continue },
            .AGAIN => return null,
            else => {},
        }
    }
    return null;
}

/// False when the system has no room for it now. Any other failure is a lost datagram.
pub fn sendTo(fd: Fd, a: Address, bytes: []const u8) bool {
    const s, const len = Sockaddr.from(a);
    while (true) switch (posix.errno(system.sendto(fd, bytes.ptr, bytes.len, 0, &s.any, len))) {
        .INTR => {},
        .AGAIN, .NOBUFS => return false,
        else => return true,
    };
}

pub fn close(fd: Fd) void {
    _ = system.close(fd);
}

pub const Poll = posix.pollfd;
pub const readable = posix.POLL.IN;
pub const writable = posix.POLL.OUT;

pub fn wait(fds: []Poll, timeout_ms: u32) void {
    for (fds) |*f| f.revents = 0;
    const n = system.poll(fds.ptr, @intCast(fds.len), @intCast(@min(timeout_ms, 60_000)));
    // Interrupted: a signal, which `stopping` tells about.
    if (posix.errno(n) != .SUCCESS) for (fds) |*f| {
        f.revents = 0;
    };
}

var stop_asked: std.atomic.Value(bool) = .init(false);

fn onSignal(_: posix.SIG) callconv(.c) void {
    stop_asked.store(true, .monotonic);
}

/// Ctrl-C and SIGTERM ask for an orderly end.
pub fn catchSignals() void {
    const act: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);
}
pub fn stopping() bool {
    return stop_asked.load(.monotonic);
}
