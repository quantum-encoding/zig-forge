//! Compiled for freestanding targets by `zig build test`, so an OS call or libc use in the core
//! fails the build. The exports use the whole host API, as a kernel would.

const ipv6 = @import("root.zig");

var host: ipv6.Host(.{}) = undefined;

export fn zig_ipv6_init(now: u64, seed: *const [32]u8, mac: *const ipv6.Mac) void {
    host.init(now, .{ .addresses = .{ .mac = mac.*, .temporary = true }, .seed = seed.* });
}

export fn zig_ipv6_receive(now: u64, ptr: [*]const u8, len: usize) bool {
    const event = host.receive(now, ptr[0..len]) orelse return false;
    switch (event) {
        .datagram => |d| host.reject(now, d, .{ .unreachable_ = .port }),
        .echo_reply, .failure => {},
    }
    return true;
}

export fn zig_ipv6_poll(now: u64) u64 {
    while (host.poll(now)) |_| {}
    return host.nextDeadline() orelse ~@as(u64, 0);
}

export fn zig_ipv6_next_frame(len: *usize) ?[*]const u8 {
    const f = host.nextFrame() orelse return null;
    len.* = f.len;
    return f.ptr;
}

export fn zig_ipv6_send_udp(now: u64, dst: *const [16]u8, ptr: [*]const u8, len: usize) bool {
    host.send(now, .{
        .dst = .{ .bytes = dst.* },
        .protocol = ipv6.packet.proto.udp,
        .checksum_at = 6,
        .fragment = true,
    }, ptr[0..len]) catch return false;
    host.ping(now, .{ .bytes = dst.* }, 1, 1, "") catch return false;
    host.join(now, .all_routers) catch return false;
    host.leave(now, .all_routers);
    return true;
}
