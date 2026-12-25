//! What both programs share: time, and TLS by zig_tls.

const std = @import("std");
const grpc = @import("grpc");
const tls = @import("zig_tls");

pub const clock: grpc.Clock = .{ .nowFn = nowMs };

fn nowMs(_: ?*anyopaque) u64 {
    return tls.system.clock.now();
}

pub const handshake_ms = 10_000;

/// For the handshake; `grpc.Socket` has times of its own.
pub fn setTimeout(fd: std.posix.fd_t) !void {
    const t: std.posix.timeval = .{ .sec = 10, .usec = 0 };
    for ([_]u32{ std.posix.SO.RCVTIMEO, std.posix.SO.SNDTIMEO }) |o| try std.posix.setsockopt(fd, std.posix.SOL.SOCKET, o, std.mem.asBytes(&t));
}
