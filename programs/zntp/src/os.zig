//! Sockets, clocks and processes: Linux (and Zigix, which has its system calls) without libc,
//! macOS for `zntp query` only. Nothing here can set the clock of a machine that is not
//! running Linux or Zigix.

const std = @import("std");
const builtin = @import("builtin");
const time = @import("time.zig");
const discipline = @import("discipline.zig");
const keeper = @import("keeper.zig");
const posix = std.posix;
const system = posix.system;
const linux = std.os.linux;
const IpAddress = std.Io.net.IpAddress;

pub const can_set_clock = builtin.os.tag == .linux;

pub const Fd = i32;

/// The clock nothing steps or slews.
pub fn raw() i64 {
    return read(.MONOTONIC_RAW);
}
pub fn wall() i64 {
    return read(.REALTIME);
}

fn read(id: posix.clockid_t) i64 {
    var ts: posix.timespec = undefined;
    if (posix.errno(system.clock_gettime(id, &ts)) != .SUCCESS) fatal("cannot read the clock", .{});
    return @as(i64, ts.sec) *| time.ns_per_s +| ts.nsec;
}

/// The smallest step the raw clock takes, seconds.
pub fn precision() f64 {
    var least: i64 = time.ns_per_s;
    const start = raw();
    var last = start;
    var changes: usize = 0;
    // A 10 ms clock needs a few ticks; a fine one is done at once.
    while (changes < 5 and last - start < 60 * std.time.ns_per_ms) {
        const now = raw();
        if (now > last) {
            least = @min(least, now - last);
            changes += 1;
            last = now;
        }
    }
    return std.math.clamp(time.toSeconds(least), 1e-9, 0.5);
}

pub fn fillRandom(_: *anyopaque, buf: []u8) void {
    if (builtin.os.tag != .linux) return std.c.arc4random_buf(buf.ptr, buf.len);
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

// ---- sockets ----

const Address = extern union {
    any: posix.sockaddr,
    in: posix.sockaddr.in,
    in6: posix.sockaddr.in6,

    fn from(a: IpAddress) struct { Address, posix.socklen_t } {
        return switch (a) {
            .ip4 => |v| .{ .{ .in = .{
                .port = std.mem.nativeToBig(u16, v.port),
                .addr = @bitCast(v.bytes),
            } }, @sizeOf(posix.sockaddr.in) },
            .ip6 => |v| .{ .{ .in6 = .{
                .port = std.mem.nativeToBig(u16, v.port),
                .flowinfo = 0,
                .addr = v.bytes,
                .scope_id = 0,
            } }, @sizeOf(posix.sockaddr.in6) },
        };
    }
};

/// A UDP socket on a random port (RFC 9109) that hears only `peer`.
pub fn connectUdp(peer: IpAddress) error{SocketFailed}!Fd {
    const family: u32 = if (peer == .ip4) posix.AF.INET else posix.AF.INET6;
    const made = system.socket(family, posix.SOCK.DGRAM, 0);
    if (posix.errno(made) != .SUCCESS) return error.SocketFailed;
    const fd: Fd = @intCast(made);
    errdefer close(fd);
    for (0..16) |_| {
        const port = random.intRangeAtMost(u16, 49152, 65535);
        const local: IpAddress = switch (peer) {
            .ip4 => .{ .ip4 = .{ .bytes = @splat(0), .port = port } },
            .ip6 => .{ .ip6 = .{ .bytes = @splat(0), .port = port } },
        };
        const a, const len = Address.from(local);
        switch (posix.errno(system.bind(fd, &a.any, len))) {
            .SUCCESS => break,
            .ADDRINUSE => {},
            else => return error.SocketFailed,
        }
    } else return error.SocketFailed;
    const a, const len = Address.from(peer);
    if (posix.errno(system.connect(fd, &a.any, len)) != .SUCCESS) return error.SocketFailed;
    return fd;
}

pub fn send(fd: Fd, bytes: []const u8) bool {
    const n = system.sendto(fd, bytes.ptr, bytes.len, 0, null, 0);
    return posix.errno(n) == .SUCCESS and n == bytes.len;
}

/// A TCP connection as `zig_tls` wants its transport, all of it within one deadline.
pub const Stream = struct {
    fd: Fd,
    /// On the raw clock.
    deadline: i64,

    pub const Error = error{ TimedOut, ConnectionFailed };

    pub fn connect(peer: IpAddress, deadline: i64) Error!Stream {
        const family: u32 = if (peer == .ip4) posix.AF.INET else posix.AF.INET6;
        const made = system.socket(family, posix.SOCK.STREAM, 0);
        if (posix.errno(made) != .SUCCESS) return error.ConnectionFailed;
        const s: Stream = .{ .fd = @intCast(made), .deadline = deadline };
        errdefer s.close();
        const flags = system.fcntl(s.fd, posix.F.GETFL, @as(usize, 0));
        if (posix.errno(flags) != .SUCCESS) return error.ConnectionFailed;
        const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });
        if (posix.errno(system.fcntl(s.fd, posix.F.SETFL, @as(usize, @intCast(flags)) | nonblock)) != .SUCCESS) return error.ConnectionFailed;
        const a, const len = Address.from(peer);
        switch (posix.errno(system.connect(s.fd, &a.any, len))) {
            .SUCCESS => return s,
            .INPROGRESS, .INTR => {},
            else => return error.ConnectionFailed,
        }
        try s.ready(posix.POLL.OUT);
        // Connected if it has a peer; otherwise the attempt failed.
        var whom: Address = undefined;
        var whom_len: posix.socklen_t = @sizeOf(Address);
        if (posix.errno(system.getpeername(s.fd, &whom.any, &whom_len)) != .SUCCESS) return error.ConnectionFailed;
        return s;
    }

    fn ready(s: Stream, events: i16) Error!void {
        while (true) {
            const left = s.deadline -| raw();
            if (left <= 0) return error.TimedOut;
            var fds = [1]posix.pollfd{.{ .fd = s.fd, .events = events, .revents = 0 }};
            wait(&fds, @intCast(@min(@divFloor(left + 999_999, 1_000_000), 60_000)));
            if (fds[0].revents != 0) return;
        }
    }

    pub fn recv(s: *Stream, buf: []u8) Error!usize {
        while (true) {
            try s.ready(posix.POLL.IN);
            const n = system.recvfrom(s.fd, buf.ptr, buf.len, 0, null, null);
            switch (posix.errno(n)) {
                .SUCCESS => return @intCast(n),
                .INTR, .AGAIN => {},
                else => return error.ConnectionFailed,
            }
        }
    }

    pub fn sendAll(s: *Stream, bytes: []const u8) Error!void {
        // Not to be killed by SIGPIPE; macOS has a socket option for that instead.
        const flags = if (@hasDecl(posix.MSG, "NOSIGNAL")) posix.MSG.NOSIGNAL else 0;
        var rest = bytes;
        while (rest.len != 0) {
            try s.ready(posix.POLL.OUT);
            const n = system.sendto(s.fd, rest.ptr, rest.len, flags, null, 0);
            switch (posix.errno(n)) {
                .SUCCESS => rest = rest[@intCast(n)..],
                .INTR, .AGAIN => {},
                else => return error.ConnectionFailed,
            }
        }
    }

    pub fn close(s: Stream) void {
        _ = system.close(s.fd);
    }
};

/// Null when nothing was there or the peer's host refused the packet.
pub fn receive(fd: Fd, buf: []u8) ?[]u8 {
    const n = system.recvfrom(fd, buf.ptr, buf.len, posix.MSG.DONTWAIT, null, null);
    if (posix.errno(n) != .SUCCESS) return null;
    return buf[0..@intCast(n)];
}

pub fn close(fd: Fd) void {
    _ = system.close(fd);
}

pub fn wait(fds: []posix.pollfd, timeout_ms: i32) void {
    for (fds) |*f| f.revents = 0;
    const n = system.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    switch (posix.errno(n)) {
        .SUCCESS => {},
        .INTR, .AGAIN => for (fds) |*f| {
            f.revents = 0;
        },
        else => fatal("poll failed", .{}),
    }
}

pub fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("zntp: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

// ---- setting the clock (Linux and Zigix) ----

/// struct timex of <linux/timex.h> on 64-bit Linux.
pub const Timex = extern struct {
    modes: u32 = 0,
    offset: i64 = 0,
    freq: i64 = 0,
    maxerror: i64 = 0,
    esterror: i64 = 0,
    status: i32 = 0,
    constant: i64 = 0,
    precision: i64 = 0,
    tolerance: i64 = 0,
    time: [2]i64 = @splat(0),
    tick: i64 = 0,
    /// Pulse-per-second statistics, TAI offset and padding.
    rest: [14]i64 = @splat(0),

    comptime {
        std.debug.assert(@sizeOf(Timex) == 208 and @offsetOf(Timex, "tick") == 88 and @offsetOf(Timex, "status") == 40);
    }

    const FREQUENCY = 0x2;
    const MAXERROR = 0x4;
    const ESTERROR = 0x8;
    const STATUS = 0x10;
    const OFFSET_SINGLESHOT = 0x8001;
};

fn adjtimex(t: *Timex) keeper.ClockError!void {
    const r = linux.syscall1(.adjtimex, @intFromPtr(t));
    return switch (linux.errno(r)) {
        .SUCCESS => {},
        .NOSYS => error.Unsupported,
        else => error.Failed,
    };
}

pub fn canSlew() bool {
    if (!can_set_clock) return false;
    var t: Timex = .{};
    adjtimex(&t) catch return false;
    return true;
}

pub const SystemClock = struct {
    drift_file: ?[*:0]const u8,
    drift_temporary: [*:0]const u8,

    pub fn raw(_: SystemClock) i64 {
        return @import("os.zig").raw();
    }
    pub fn wall(_: SystemClock) i64 {
        return @import("os.zig").wall();
    }

    pub fn set(c: SystemClock, unix_minus_raw: i64) keeper.ClockError!void {
        if (!can_set_clock) return error.Unsupported;
        const target = unix_minus_raw +| c.raw();
        const ts: linux.timespec = .{
            .sec = @intCast(@divFloor(target, time.ns_per_s)),
            .nsec = @intCast(@mod(target, time.ns_per_s)),
        };
        if (linux.errno(linux.clock_settime(.REALTIME, &ts)) != .SUCCESS) return error.Failed;
        c.markSynchronized();
    }

    pub fn slew(c: SystemClock, delta: i64) keeper.ClockError!void {
        if (!can_set_clock) return error.Unsupported;
        var t: Timex = .{ .modes = Timex.OFFSET_SINGLESHOT, .offset = @divTrunc(delta, 1000) };
        try adjtimex(&t);
        c.markSynchronized();
    }

    pub fn setFrequency(_: SystemClock, ppb: i64) keeper.ClockError!void {
        if (!can_set_clock) return error.Unsupported;
        var t: Timex = .{ .modes = Timex.FREQUENCY, .freq = @divTrunc(ppb * 65536, 1000) };
        try adjtimex(&t);
    }

    /// Linux copies the time to the hardware clock only while it is marked synchronized.
    fn markSynchronized(_: SystemClock) void {
        var t: Timex = .{ .modes = Timex.STATUS | Timex.MAXERROR | Timex.ESTERROR };
        adjtimex(&t) catch {};
    }

    pub fn saveDrift(c: SystemClock, ppb: i64) keeper.ClockError!void {
        if (!can_set_clock) return error.Unsupported;
        const path = c.drift_file orelse return;
        var buf: [32]u8 = undefined;
        const text = discipline.formatDrift(&buf, ppb) catch return error.Failed;
        const opened = linux.open(c.drift_temporary, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(opened) != .SUCCESS) return error.Failed;
        const fd: Fd = @intCast(opened);
        const written = linux.write(fd, text.ptr, text.len);
        const synced = linux.fsync(fd);
        close(fd);
        if (linux.errno(written) != .SUCCESS or written != text.len or linux.errno(synced) != .SUCCESS) return error.Failed;
        if (linux.errno(linux.rename(c.drift_temporary, path)) != .SUCCESS) return error.Failed;
    }
};

// ---- the two processes ----

pub const Pipes = struct { in: Fd, out: Fd };

pub const Side = union(enum) {
    /// The network process: its ends of the pipes.
    network: Pipes,
    keeper: struct { pipes: Pipes, child: i32 },
};

pub fn split() Side {
    var ask: [2]Fd = undefined;
    var answer: [2]Fd = undefined;
    if (linux.errno(linux.pipe2(&ask, .{ .CLOEXEC = true })) != .SUCCESS) fatal("cannot make a pipe", .{});
    if (linux.errno(linux.pipe2(&answer, .{ .CLOEXEC = true })) != .SUCCESS) fatal("cannot make a pipe", .{});
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) fatal("cannot fork", .{});
    if (pid == 0) {
        close(ask[0]);
        close(answer[1]);
        return .{ .network = .{ .in = answer[0], .out = ask[1] } };
    }
    close(ask[1]);
    close(answer[0]);
    return .{ .keeper = .{ .pipes = .{ .in = ask[0], .out = answer[1] }, .child = @intCast(pid) } };
}

/// Give up root for good, or end the program.
pub fn dropPrivileges(id: u32) void {
    const none = [0]linux.gid_t{};
    // Not on every kernel; the ids below are what counts.
    _ = linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    if (linux.errno(linux.setgroups(0, &none)) != .SUCCESS or
        linux.errno(linux.setresgid(id, id, id)) != .SUCCESS or
        linux.errno(linux.setresuid(id, id, id)) != .SUCCESS) fatal("cannot give up root", .{});
    // It must not be possible to come back.
    if (linux.errno(linux.setresuid(0, 0, 0)) == .SUCCESS or linux.geteuid() != id) fatal("root was not given up", .{});
}

pub fn isRoot() bool {
    return can_set_clock and linux.geteuid() == 0;
}

pub fn readAll(fd: Fd, buf: []u8) bool {
    var done: usize = 0;
    while (done < buf.len) {
        const n = linux.read(fd, buf[done..].ptr, buf.len - done);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) return false else {
                done += n;
            },
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

/// Messages are far below PIPE_BUF, so a write is whole or fails.
pub fn writeAll(fd: Fd, bytes: []const u8) bool {
    const n = linux.write(fd, bytes.ptr, bytes.len);
    return linux.errno(n) == .SUCCESS and n == bytes.len;
}

/// The exit code of the network process.
pub fn reap(child: i32) u8 {
    var status: i32 = 0;
    while (true) {
        switch (linux.errno(linux.syscall4(.wait4, @intCast(child), @intFromPtr(&status), 0, 0))) {
            .SUCCESS => break,
            .INTR => {},
            else => return 1,
        }
    }
    const s: u32 = @bitCast(status);
    return if (s & 0x7f == 0) @truncate(s >> 8) else 1;
}
