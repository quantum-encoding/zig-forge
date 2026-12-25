//! Compiled for freestanding targets by `zig build test`, so an OS call or libc use in the core
//! fails the build. Exports reach every public entry point that takes bytes from the wire.

const ipv6 = @import("root.zig");

var reassembler: ipv6.reassembly.Reassembler(.{}) = .{};

export fn zig_ipv6_receive(ptr: [*]const u8, len: usize, now: u64) bool {
    const p = ipv6.packet.Packet.parse(ptr[0..len]) catch return false;
    switch (ipv6.packet.walk(p, .{})) {
        .fragment => |f| return reassembler.add(now, p, f, .{}, false) == .complete,
        .upper => return true,
        else => return false,
    }
}
