//! Randomness, a clock and a blocking socket from the operating system. Linux goes straight to
//! the kernel; other systems go through their C library, which is their system interface.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Entropy = @import("handshake.zig").Entropy;
const Clock = @import("handshake.zig").Clock;

const is_linux = builtin.os.tag == .linux;

pub const entropy: Entropy = .{ .fillFn = fillRandom };
/// Monotonic, so tickets outlive neither the process's keys nor a reboot.
pub const clock: Clock = .{ .nowFn = nowMs };

fn fillRandom(_: ?*anyopaque, out: []u8) void {
    if (!is_linux) return std.c.arc4random_buf(out.ptr, out.len);
    var rest = out;
    while (rest.len != 0) {
        const rc = linux.getrandom(rest.ptr, rest.len, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            // Without randomness every key would be guessable: stopping is the only safe answer.
            else => @panic("getrandom failed"),
        }
    }
}

fn nowMs(_: ?*anyopaque) u64 {
    if (is_linux) {
        var ts: linux.timespec = undefined;
        if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) @panic("clock_gettime failed");
        return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
    }
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) @panic("clock_gettime failed");
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// A connected stream socket, for `Stream`. Set SO_RCVTIMEO and SO_SNDTIMEO on it for
/// `error.Timeout`. Does not own the descriptor.
pub const Socket = struct {
    fd: std.posix.fd_t,

    pub const Error = error{ Timeout, SocketFailed };

    pub fn recv(s: *Socket, buf: []u8) Error!usize {
        while (true) {
            const rc = if (is_linux)
                linux.recvfrom(s.fd, buf.ptr, buf.len, 0, null, null)
            else
                std.c.recv(s.fd, buf.ptr, buf.len, 0);
            switch (std.posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => {},
                .AGAIN => return error.Timeout,
                else => return error.SocketFailed,
            }
        }
    }

    pub fn sendAll(s: *Socket, bytes: []const u8) Error!void {
        var rest = bytes;
        while (rest.len != 0) {
            // MSG_NOSIGNAL: a client that hangs up must not kill the server with SIGPIPE. Apple
            // systems spell it SO_NOSIGPIPE, which the owner of the socket sets.
            const rc = if (is_linux)
                linux.sendto(s.fd, rest.ptr, rest.len, linux.MSG.NOSIGNAL, null, 0)
            else
                std.c.send(s.fd, rest.ptr, rest.len, 0);
            switch (std.posix.errno(rc)) {
                .SUCCESS => rest = rest[@intCast(rc)..],
                .INTR => {},
                .AGAIN => return error.Timeout,
                else => return error.SocketFailed,
            }
        }
    }
};
