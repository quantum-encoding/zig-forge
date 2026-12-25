//! Root of the freestanding compile check: calls the cores from exported functions.

const std = @import("std");
const dhcp = @import("root.zig");

var prng: std.Random.DefaultCsprng = .init(@splat(0));
var client: dhcp.Client = undefined;
var out: [dhcp.frame.max_frame]u8 = undefined;

export fn dhcp_client_start(now: u64) bool {
    client = dhcp.Client.init(.{ .mac = .{ 2, 0, 0, 0, 0, 1 } }, prng.random()) catch return false;
    client.start(now, null);
    return true;
}
export fn dhcp_client_step(now: u64, bytes: [*]const u8, len: usize) u64 {
    client.receive(now, bytes[0..len], .verify);
    while (client.poll(now, &out)) |o| switch (o) {
        .send => |f| std.mem.doNotOptimizeAway(f.ptr),
        .event => {},
    };
    return client.nextDeadline();
}
export fn dhcp_client_release() void {
    client.release();
}

const None = struct {
    pub fn next(_: *None) error{ReadFailed}!?*const [dhcp.journal.record_len]u8 {
        return null;
    }
};
export fn dhcp_server_step(memory: [*]u8, size: usize, storage: *const dhcp.journal.Storage, now: u64, bytes: [*]const u8, len: usize) usize {
    var fixed: std.heap.FixedBufferAllocator = .init(memory[0..size]);
    var none: None = .{};
    const subnets = [_]dhcp.server.Subnet{.{ .net = .of(.of(10, 0, 0, 0), 24), .server = .of(10, 0, 0, 1), .link = 0 }};
    var s = dhcp.Server.init(fixed.allocator(), .{ .subnets = &subnets, .seed = @splat(1), .now = now, .storage = storage.* }, &none) catch return 0;
    const r = s.receive(now, .{ .link = 0, .src = .zero, .payload = bytes[0..len] }, out[0..dhcp.message.max_len]) orelse return 0;
    return r.payload.len;
}
