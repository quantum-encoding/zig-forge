//! The little that is needed of sockets, clocks and chance, on Linux and macOS.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const Address = struct {
    ip: [4]u8,
    port: u16,

    /// "10.0.0.1:7000". Names are not looked up.
    pub fn parse(text: []const u8) error{InvalidAddress}!Address {
        const colon = std.mem.indexOfScalar(u8, text, ':') orelse return error.InvalidAddress;
        var a: Address = .{ .ip = undefined, .port = try number(u16, text[colon + 1 ..]) };
        var it = std.mem.splitScalar(u8, text[0..colon], '.');
        for (&a.ip) |*b| b.* = try number(u8, it.next() orelse return error.InvalidAddress);
        if (it.next() != null) return error.InvalidAddress;
        return a;
    }

    fn number(comptime T: type, text: []const u8) error{InvalidAddress}!T {
        for (text) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidAddress;
        // "010" is 8 to some.
        if (text.len > 1 and text[0] == '0') return error.InvalidAddress;
        return std.fmt.parseInt(T, text, 10) catch error.InvalidAddress;
    }

    pub fn isLoopback(a: Address) bool {
        return a.ip[0] == 127;
    }

    fn sockaddr(a: Address) c.sockaddr.in {
        return .{ .port = std.mem.nativeToBig(u16, a.port), .addr = @bitCast(a.ip) };
    }

    pub fn format(a: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}.{d}:{d}", .{ a.ip[0], a.ip[1], a.ip[2], a.ip[3], a.port });
    }
};

const no_signal: u32 = if (builtin.os.tag == .linux) c.MSG.NOSIGNAL else 0;

fn prepare(fd: c.fd_t) bool {
    const flags = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
    if (flags < 0) return false;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, flags | nonblock) < 0) return false;
    _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, &one, @sizeOf(c_int));
    if (comptime builtin.os.tag.isDarwin()) _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    return true;
}

pub fn listen(a: Address) !struct { c.fd_t, Address } {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return error.NoSocket;
    errdefer _ = c.close(fd);
    const one: c_int = 1;
    _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, &one, @sizeOf(c_int));
    var s = a.sockaddr();
    if (c.bind(fd, @ptrCast(&s), @sizeOf(@TypeOf(s))) != 0) return error.AddressNotAvailable;
    if (c.listen(fd, 128) != 0 or !prepare(fd)) return error.AddressNotAvailable;
    var len: c.socklen_t = @sizeOf(@TypeOf(s));
    if (c.getsockname(fd, @ptrCast(&s), &len) != 0) return error.AddressNotAvailable;
    return .{ fd, .{ .ip = a.ip, .port = std.mem.bigToNative(u16, s.port) } };
}

/// Null: nobody calls. `NoRoom`: somebody may, but the system has nothing left to take them with.
pub fn accept(listener: c.fd_t) error{NoRoom}!?c.fd_t {
    const fd = c.accept(listener, null, null);
    if (fd < 0) return switch (c.errno(fd)) {
        .AGAIN, .INTR, .CONNABORTED => null,
        else => error.NoRoom,
    };
    if (prepare(fd)) return fd;
    _ = c.close(fd);
    return null;
}

pub fn fileLimit() u64 {
    var limit: c.rlimit = undefined;
    return if (c.getrlimit(.NOFILE, &limit) == 0) limit.cur else 256;
}

/// Bytes written that the other side has not acknowledged. TCP repeats them, for many minutes, ever more seldom.
pub fn unacknowledged(fd: c.fd_t) usize {
    var n: c_int = 0;
    if (comptime builtin.os.tag == .linux) {
        const SIOCOUTQ = 0x5411;
        if (std.os.linux.errno(std.os.linux.ioctl(fd, SIOCOUTQ, @intFromPtr(&n))) != .SUCCESS) return 0;
    } else if (comptime builtin.os.tag.isDarwin()) {
        const SO_NWRITE = 0x1024;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL.SOCKET, SO_NWRITE, &n, &len) != 0) return 0;
    }
    return @intCast(@max(n, 0));
}

/// So many files may be open, if the system lets this process have them.
pub fn allowFiles(count: u32) void {
    var limit: c.rlimit = undefined;
    if (c.getrlimit(.NOFILE, &limit) != 0 or limit.cur >= count) return;
    limit.cur = @min(count, limit.max);
    _ = c.setrlimit(.NOFILE, &limit);
}

/// Begun, not done: see `connected`.
pub fn connect(a: Address) ?c.fd_t {
    const fd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    if (fd < 0) return null;
    if (prepare(fd)) {
        const s = a.sockaddr();
        const r = c.connect(fd, @ptrCast(&s), @sizeOf(@TypeOf(s)));
        if (r == 0 or c.errno(r) == .INPROGRESS) return fd;
    }
    _ = c.close(fd);
    return null;
}

/// Once it can be written to: whether the connection came to be.
pub fn connected(fd: c.fd_t) bool {
    var err: c_int = 0;
    var len: c.socklen_t = @sizeOf(c_int);
    return c.getsockopt(fd, c.SOL.SOCKET, c.SO.ERROR, &err, &len) == 0 and err == 0;
}

/// Null: nothing now.
pub fn read(fd: c.fd_t, into: []u8) error{Closed}!?usize {
    const n = c.recv(fd, into.ptr, into.len, 0);
    if (n > 0) return @intCast(n);
    if (n == 0) return error.Closed;
    return switch (c.errno(n)) {
        .AGAIN, .INTR => null,
        else => error.Closed,
    };
}

pub fn write(fd: c.fd_t, bytes: []const u8) error{Closed}!?usize {
    const n = c.send(fd, bytes.ptr, bytes.len, no_signal);
    if (n >= 0) return @intCast(n);
    return switch (c.errno(n)) {
        .AGAIN, .INTR => null,
        else => error.Closed,
    };
}

/// Waits until it can be read from or written to.
pub fn wait(fd: c.fd_t, writing: bool, ms: u64) bool {
    var p = [1]c.pollfd{.{ .fd = fd, .events = if (writing) c.POLL.OUT else c.POLL.IN, .revents = 0 }};
    return c.poll(&p, 1, @intCast(@min(ms, 1 << 30))) > 0;
}

pub fn pause(ms: u64) void {
    var none: [1]c.pollfd = undefined;
    _ = c.poll(&none, 0, @intCast(@min(ms, 1 << 30)));
}

pub fn monotonicMs() u64 {
    return clock(.MONOTONIC);
}

pub fn wallMs() u64 {
    return clock(.REALTIME);
}

fn clock(which: c.clockid_t) u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(which, &ts) != 0 or ts.sec < 0) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// From the system. Without it there are no secrets, so there is no way on either.
pub fn random(comptime n: usize) [n]u8 {
    var b: [n]u8 = undefined;
    if (comptime builtin.os.tag == .linux) {
        var done: usize = 0;
        while (done < n) {
            const r = std.os.linux.getrandom(b[done..].ptr, n - done, 0);
            switch (std.os.linux.errno(r)) {
                .SUCCESS => done += r,
                .INTR => {},
                else => @panic("the system gives no random numbers"),
            }
        }
    } else c.arc4random_buf(&b, n);
    return b;
}
