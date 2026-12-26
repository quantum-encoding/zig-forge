//! What a program needs from the operating system to drive the core: randomness, a clock,
//! reading and writing descriptors. Linux goes straight to the kernel, without a libc; other
//! systems go through their C library.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Entropy = @import("entropy.zig").Entropy;

const is_linux = builtin.os.tag == .linux;
pub const fd_t = std.posix.fd_t;

pub const entropy: Entropy = .{ .fillFn = fillRandom };

fn fillRandom(_: ?*anyopaque, out: []u8) void {
    if (!is_linux) return std.c.arc4random_buf(out.ptr, out.len);
    var rest = out;
    while (rest.len != 0) {
        const rc = linux.getrandom(rest.ptr, rest.len, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            // Without randomness every key could be guessed: stopping is the only safe answer.
            else => @panic("getrandom failed"),
        }
    }
}

/// Monotonic.
pub fn milliseconds() u64 {
    if (is_linux) {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) @panic("clock_gettime failed");
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) @panic("clock_gettime failed");
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

pub const IoError = error{ WouldBlock, IoFailed };

/// 0 is the end of the stream.
pub fn read(fd: fd_t, buf: []u8) IoError!usize {
    while (true) {
        const rc = if (is_linux) linux.read(fd, buf.ptr, buf.len) else std.c.read(fd, buf.ptr, buf.len);
        switch (if (is_linux) linux.errno(rc) else std.c.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {},
            .AGAIN => return error.WouldBlock,
            // The other side of a pseudo-terminal is gone.
            .IO => return 0,
            else => return error.IoFailed,
        }
    }
}

pub fn write(fd: fd_t, bytes: []const u8) IoError!usize {
    while (true) {
        const rc = if (is_linux) linux.write(fd, bytes.ptr, bytes.len) else std.c.write(fd, bytes.ptr, bytes.len);
        switch (if (is_linux) linux.errno(rc) else std.c.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {},
            .AGAIN => return error.WouldBlock,
            else => return error.IoFailed,
        }
    }
}

/// For a descriptor that blocks, or that is waited for here.
pub fn writeAll(fd: fd_t, bytes: []const u8) error{IoFailed}!void {
    var rest = bytes;
    while (rest.len != 0) {
        const n = write(fd, rest) catch |e| switch (e) {
            error.WouldBlock => {
                var p = [1]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                _ = std.posix.poll(&p, -1) catch return error.IoFailed;
                continue;
            },
            error.IoFailed => return error.IoFailed,
        };
        rest = rest[n..];
    }
}

/// Sends what fits at once. The descriptor itself may be blocking.
pub fn sendNow(fd: fd_t, bytes: []const u8) IoError!usize {
    const flags = std.posix.MSG.DONTWAIT;
    while (true) {
        const rc = if (is_linux) linux.sendto(fd, bytes.ptr, bytes.len, flags, null, 0) else std.c.send(fd, bytes.ptr, bytes.len, flags);
        switch (if (is_linux) linux.errno(rc) else std.c.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => {},
            .AGAIN => return error.WouldBlock,
            else => return error.IoFailed,
        }
    }
}

pub const Poll = struct {
    list: [8]std.posix.pollfd = undefined,
    len: usize = 0,

    /// The place of this descriptor in `list`.
    pub fn add(p: *Poll, fd: fd_t, in: bool, out: bool) usize {
        const POLL = std.posix.POLL;
        p.list[p.len] = .{ .fd = fd, .events = (if (in) @as(i16, POLL.IN) else 0) | (if (out) @as(i16, POLL.OUT) else 0), .revents = 0 };
        p.len += 1;
        return p.len - 1;
    }

    /// Returns too when a signal comes or the time is up; -1 is no limit.
    pub fn wait(p: *Poll, timeout_ms: i32) error{IoFailed}!void {
        const rc = std.posix.system.poll(&p.list, @intCast(p.len), timeout_ms);
        switch (std.posix.errno(rc)) {
            .SUCCESS, .INTR, .AGAIN => {},
            else => return error.IoFailed,
        }
    }

    /// Something can be read, if only the end.
    pub fn readable(p: *const Poll, i: usize) bool {
        const POLL = std.posix.POLL;
        return p.list[i].revents & (POLL.IN | POLL.HUP | POLL.ERR | POLL.NVAL) != 0;
    }

    pub fn writable(p: *const Poll, i: usize) bool {
        const POLL = std.posix.POLL;
        return p.list[i].revents & (POLL.OUT | POLL.HUP | POLL.ERR | POLL.NVAL) != 0;
    }
};

pub fn terminalSize(fd: fd_t) ?std.posix.winsize {
    var size: std.posix.winsize = undefined;
    const request = if (is_linux) linux.T.IOCGWINSZ else std.c.T.IOCGWINSZ;
    const rc = std.posix.system.ioctl(fd, request, if (is_linux) @intFromPtr(&size) else &size);
    if (std.posix.errno(rc) != .SUCCESS or size.col == 0 or size.row == 0) return null;
    return size;
}

pub fn isTerminal(fd: fd_t) bool {
    _ = std.posix.tcgetattr(fd) catch return false;
    return true;
}

pub const FileStat = struct { mode: u32, size: u64, user: u32, group: u32, links: u64, accessed: i64, modified: i64 };

/// Of the file at `path`, from the directory `dir`; of `dir` itself if `path` is empty.
pub fn stat(dir: fd_t, path: [:0]const u8, follow: bool) error{ FileNotFound, AccessDenied, IoFailed }!FileStat {
    const AT = std.posix.AT;
    if (is_linux) {
        var s: linux.Statx = undefined;
        const flags: u32 = if (path.len == 0) AT.EMPTY_PATH else if (follow) 0 else AT.SYMLINK_NOFOLLOW;
        try statError(linux.errno(linux.statx(dir, path, flags, linux.STATX.BASIC_STATS, &s)));
        return .{ .mode = s.mode, .size = s.size, .user = s.uid, .group = s.gid, .links = s.nlink, .accessed = s.atime.sec, .modified = s.mtime.sec };
    }
    var s: std.c.Stat = undefined;
    const rc = if (path.len == 0) std.c.fstat(dir, &s) else std.c.fstatat(dir, path, &s, if (follow) 0 else AT.SYMLINK_NOFOLLOW);
    try statError(std.c.errno(rc));
    return .{ .mode = s.mode, .size = @intCast(s.size), .user = s.uid, .group = s.gid, .links = s.nlink, .accessed = s.atime().sec, .modified = s.mtime().sec };
}

/// std.Io.Dir.setFileOwner is not implemented in Zig 0.17: it panics.
pub fn setOwner(dir: fd_t, path: [:0]const u8, user: u32, group: u32, follow: bool) error{ FileNotFound, AccessDenied, IoFailed }!void {
    const flags: u32 = if (follow) 0 else std.posix.AT.SYMLINK_NOFOLLOW;
    try statError(if (is_linux) linux.errno(linux.fchownat(dir, path, user, group, flags)) else std.c.errno(std.c.fchownat(dir, path, user, group, flags)));
}

fn statError(e: std.posix.E) error{ FileNotFound, AccessDenied, IoFailed }!void {
    return switch (e) {
        .SUCCESS => {},
        .NOENT, .NOTDIR => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        else => error.IoFailed,
    };
}
