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
