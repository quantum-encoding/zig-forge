//! Everything zig_tui asks of the operating system, in one place.
//!
//! - Linux (glibc, musl or no libc at all, which is how Zigix runs it): raw syscalls through
//!   `std.os.linux`, so a static `x86_64-linux-none` / `aarch64-linux-none` binary needs
//!   nothing from a C library.
//! - macOS: libSystem through `std.c`.
//!
//! Reads never rely on O_NONBLOCK (Zigix does not honour it on pipes or terminals): callers
//! `poll` first and read only a descriptor that poll reported readable.

const std = @import("std");
const builtin = @import("builtin");

const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const c = std.c;

pub const Fd = i32;
pub const stdin_fd: Fd = 0;
pub const stdout_fd: Fd = 1;

pub const Error = error{ Io, Unsupported };

pub const PollFd = if (is_linux) linux.pollfd else c.pollfd;
pub const POLLIN: i16 = 0x001;
pub const POLLERR: i16 = 0x008;
pub const POLLHUP: i16 = 0x010;
pub const POLLNVAL: i16 = 0x020;

pub const Termios = if (is_linux) linux.termios else c.termios;

pub const WinSize = struct { cols: u16, rows: u16 };

fn linuxErr(rc: usize) ?linux.E {
    const e = linux.errno(rc);
    return if (e == .SUCCESS) null else e;
}

/// Read what is there; 0 means end of input. Only call on a descriptor `poll` reported readable.
pub fn read(fd: Fd, buf: []u8) Error!usize {
    while (true) {
        if (is_linux) {
            const rc = linux.read(fd, buf.ptr, buf.len);
            if (linuxErr(rc)) |e| {
                if (e == .INTR) continue;
                return error.Io;
            }
            return rc;
        } else {
            const rc = c.read(fd, buf.ptr, buf.len);
            if (rc < 0) {
                if (c._errno().* == @intFromEnum(c.E.INTR)) continue;
                return error.Io;
            }
            return @intCast(rc);
        }
    }
}

/// Write every byte, retrying short writes and interruptions.
pub fn writeAll(fd: Fd, bytes: []const u8) Error!void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rest = bytes[off..];
        if (is_linux) {
            const rc = linux.write(fd, rest.ptr, rest.len);
            if (linuxErr(rc)) |e| {
                if (e == .INTR) continue;
                if (e == .AGAIN) {
                    waitWritable(fd);
                    continue;
                }
                return error.Io;
            }
            if (rc == 0) return error.Io;
            off += rc;
        } else {
            const rc = c.write(fd, rest.ptr, rest.len);
            if (rc < 0) {
                const e = c._errno().*;
                if (e == @intFromEnum(c.E.INTR)) continue;
                if (e == @intFromEnum(c.E.AGAIN)) {
                    waitWritable(fd);
                    continue;
                }
                return error.Io;
            }
            if (rc == 0) return error.Io;
            off += @intCast(rc);
        }
    }
}

fn waitWritable(fd: Fd) void {
    var fds = [1]PollFd{.{ .fd = fd, .events = 0x004, .revents = 0 }};
    _ = poll(&fds, 100) catch {};
}

/// Wait up to `timeout_ms` (-1: forever) for any descriptor to be ready. An interrupted
/// wait (a signal) returns 0, as a timeout would; callers re-check their state either way.
pub fn poll(fds: []PollFd, timeout_ms: i32) Error!usize {
    if (is_linux) {
        const rc = linux.poll(fds.ptr, @intCast(fds.len), timeout_ms);
        if (linuxErr(rc)) |e| {
            if (e == .INTR) return 0;
            return error.Io;
        }
        return rc;
    } else {
        const rc = c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
        if (rc < 0) {
            if (c._errno().* == @intFromEnum(c.E.INTR)) return 0;
            return error.Io;
        }
        return @intCast(rc);
    }
}

/// A pipe: [0] read end, [1] write end. Used to wake a `poll` from a signal handler or
/// another thread.
pub fn pipe() Error![2]Fd {
    var fds: [2]Fd = undefined;
    if (is_linux) {
        if (linuxErr(linux.pipe2(&fds, .{ .CLOEXEC = true }))) |_| return error.Io;
    } else {
        if (c.pipe(&fds) != 0) return error.Io;
    }
    return fds;
}

pub fn close(fd: Fd) void {
    if (is_linux) {
        _ = linux.close(fd);
    } else {
        _ = c.close(fd);
    }
}

pub fn getTermios(fd: Fd) Error!Termios {
    var t: Termios = undefined;
    if (is_linux) {
        if (linuxErr(linux.ioctl(fd, linux.T.CGETS, @intFromPtr(&t)))) |_| return error.Unsupported;
    } else {
        if (c.tcgetattr(fd, &t) != 0) return error.Unsupported;
    }
    return t;
}

pub fn setTermios(fd: Fd, t: Termios) Error!void {
    if (is_linux) {
        // TCSETS is TCSANOW.
        if (linuxErr(linux.ioctl(fd, linux.T.CSETS, @intFromPtr(&t)))) |_| return error.Io;
    } else {
        if (c.tcsetattr(fd, .NOW, &t) != 0) return error.Io;
    }
}

/// The settings of cfmakeraw(3): bytes arrive one by one, unechoed and untranslated, and
/// Ctrl+C / Ctrl+Z reach the program as bytes. VMIN 1 / VTIME 0: a read waits for a byte,
/// which is why callers poll first.
pub fn makeRaw(orig: Termios) Termios {
    var raw = orig;
    raw.iflag.IGNBRK = false;
    raw.iflag.BRKINT = false;
    raw.iflag.PARMRK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.lflag.ECHO = false;
    raw.lflag.ECHONL = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cflag.CSIZE = .CS8;
    raw.cflag.PARENB = false;
    if (is_linux) {
        raw.cc[@intFromEnum(linux.V.MIN)] = 1;
        raw.cc[@intFromEnum(linux.V.TIME)] = 0;
    } else {
        raw.cc[@intFromEnum(c.V.MIN)] = 1;
        raw.cc[@intFromEnum(c.V.TIME)] = 0;
    }
    return raw;
}

/// The terminal's size from TIOCGWINSZ, or null where the descriptor or the kernel cannot say.
pub fn windowSize(fd: Fd) ?WinSize {
    var ws: std.posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
    if (is_linux) {
        if (linuxErr(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws))) != null) return null;
    } else {
        if (c.ioctl(fd, c.T.IOCGWINSZ, &ws) != 0) return null;
    }
    if (ws.col == 0 or ws.row == 0) return null;
    return .{ .cols = ws.col, .rows = ws.row };
}

/// Milliseconds on a monotonic clock (elapsed time only; never a date).
pub fn monotonicMs() u64 {
    if (is_linux) {
        var ts: linux.timespec = undefined;
        if (linuxErr(linux.clock_gettime(.MONOTONIC, &ts)) != null) return 0;
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    } else {
        var ts: c.timespec = undefined;
        if (c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    }
}

/// Sleep without a libc (used only by tools; the event loop sleeps in poll).
pub fn sleepMs(ms: u32) void {
    var none: [0]PollFd = .{};
    _ = poll(&none, @intCast(ms)) catch {};
}

var signal_fd: Fd = -1;

const Sig = if (is_linux) linux.SIG else c.SIG;

fn onSignal(sig: Sig) callconv(.c) void {
    const fd = @atomicLoad(Fd, &signal_fd, .monotonic);
    if (fd < 0) return;
    const b = [1]u8{if (sig == .WINCH) 'W' else 'Q'};
    if (is_linux) {
        _ = linux.write(fd, &b, 1);
    } else {
        _ = c.write(fd, &b, 1);
    }
}

fn install(sig: Sig) bool {
    if (is_linux) {
        var act: linux.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = linux.sigemptyset(),
            .flags = linux.SA.RESTART,
        };
        return linuxErr(linux.sigaction(sig, &act, null)) == null;
    } else {
        var act: c.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = 0,
            .flags = c.SA.RESTART,
        };
        return c.sigaction(sig, &act, null) == 0;
    }
}

/// Route SIGWINCH to a 'W' on `wake_fd`, and SIGTERM / SIGHUP to a 'Q', so a resize or a
/// request to stop wakes the poll loop and the terminal is restored on the way out.
/// Returns false where SIGWINCH cannot be installed; callers re-measure on a timer in any
/// case, since on some systems (Zigix) a signal never reaches a waiting poll.
pub fn installWinch(wake_fd: Fd) bool {
    @atomicStore(Fd, &signal_fd, wake_fd, .monotonic);
    _ = install(.TERM);
    _ = install(.HUP);
    return install(.WINCH);
}

pub fn uninstallWinch() void {
    @atomicStore(Fd, &signal_fd, -1, .monotonic);
}

/// Read a whole file (at most `max` bytes) without std.fs, so the same code runs on every
/// target and Zig version.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8, max: usize) ![]u8 {
    var zpath: [4096]u8 = undefined;
    if (path.len >= zpath.len) return error.NameTooLong;
    @memcpy(zpath[0..path.len], path);
    zpath[path.len] = 0;
    const fd: Fd = blk: {
        if (is_linux) {
            const rc = linux.openat(linux.AT.FDCWD, @ptrCast(&zpath), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (linuxErr(rc) != null) return error.FileNotFound;
            break :blk @intCast(rc);
        } else {
            const rc = c.open(@ptrCast(&zpath), .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (rc < 0) return error.FileNotFound;
            break :blk rc;
        }
    };
    defer close(fd);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = try read(fd, &buf);
        if (n == 0) break;
        if (out.items.len + n > max) return error.FileTooBig;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

/// Raw-mode guard for the controlling terminal: restores the original settings on `restore`.
pub const RawMode = struct {
    fd: Fd,
    orig: ?Termios = null,

    pub fn enter(fd: Fd) RawMode {
        var self = RawMode{ .fd = fd };
        const orig = getTermios(fd) catch return self;
        setTermios(fd, makeRaw(orig)) catch return self;
        self.orig = orig;
        return self;
    }

    pub fn active(self: *const RawMode) bool {
        return self.orig != null;
    }

    pub fn restore(self: *RawMode) void {
        if (self.orig) |o| setTermios(self.fd, o) catch {};
        self.orig = null;
    }
};

test "pipe wakes poll and reads back what was written" {
    const p = try pipe();
    defer close(p[0]);
    defer close(p[1]);
    var fds = [1]PollFd{.{ .fd = p[0], .events = POLLIN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try poll(&fds, 0));
    try writeAll(p[1], "W");
    try std.testing.expectEqual(@as(usize, 1), try poll(&fds, 0));
    var buf: [8]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try read(p[0], &buf));
    try std.testing.expectEqual(@as(u8, 'W'), buf[0]);
}

test "monotonic clock does not go backwards" {
    const a = monotonicMs();
    const b = monotonicMs();
    try std.testing.expect(b >= a);
}
