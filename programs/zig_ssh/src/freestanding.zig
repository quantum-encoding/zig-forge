//! Makes the compiler generate the whole core for a target without an operating system.

const std = @import("std");
const ssh = @import("zig_ssh");

export fn zig_ssh_transport(t: *ssh.Transport, gpa: *const std.mem.Allocator, config: *const ssh.transport.Config, server: bool) u32 {
    t.* = ssh.Transport.init(gpa.*, if (server) .server else .client, config.*) catch return 1;
    defer t.deinit();
    t.received(t.recvBuffer().len);
    while (t.next() catch return 2) |event| switch (event) {
        .host_key => t.acceptHostKey() catch return 3,
        .ready => t.setAuthenticated(),
        .message => |m| t.send(m) catch return 4,
        .disconnect => return 5,
    };
    t.rekey() catch return 6;
    t.sent(t.pendingOutput().len);
    t.disconnect(.by_application, "");
    return 0;
}

pub fn panic(_: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    while (true) {}
}
