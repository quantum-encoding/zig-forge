//! What Linux and macOS do differently with sockets, in one place.

const std = @import("std");

/// Someone who has gone must not end the program. Where the flag is missing `refuseSignal` does it.
pub const no_signal: u32 = if (@hasDecl(std.c.MSG, "NOSIGNAL")) std.c.MSG.NOSIGNAL else 0;

pub fn refuseSignal(fd: std.c.fd_t) void {
    if (!@hasDecl(std.c.SO, "NOSIGPIPE")) return;
    const on: c_int = 1;
    _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, std.mem.asBytes(&on), @sizeOf(c_int));
}

/// MSG_DONTWAIT is not enough: macOS heeds it for receiving only.
pub fn setNonblocking(fd: std.c.fd_t) error{SocketFailed}!void {
    const nonblock: c_uint = @bitCast(std.c.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, std.c.F.SETFL, nonblock) < 0) return error.SocketFailed;
}
