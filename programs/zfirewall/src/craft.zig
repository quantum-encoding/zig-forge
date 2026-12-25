//! Builds the packet that `zfw explain ... tcp A:P B:P` talks about.

const std = @import("std");
const t = @import("types.zig");
const packet = @import("packet.zig");

pub const Spec = struct {
    protocol: u8,
    src: t.Addr,
    dst: t.Addr,
    sport: u16 = 0,
    dport: u16 = 0,
    flags: packet.Flags = .{ .syn = true },
    icmp_type: u8 = 8,
};

/// A minimal valid packet. Transport checksums are left zero: judge it with checksums off.
pub fn build(s: Spec, buf: *[80]u8) []const u8 {
    @memset(buf, 0);
    const at: usize = if (s.src.family == .v4) 20 else 40;
    const body: usize = switch (s.protocol) {
        t.proto.tcp => 20,
        else => 8,
    };
    const total = at + body;
    if (s.src.family == .v4) {
        buf[0] = 0x45;
        std.mem.writeInt(u16, buf[2..4], @intCast(total), .big);
        buf[8] = 64;
        buf[9] = s.protocol;
        buf[12..16].* = s.src.bytes[0..4].*;
        buf[16..20].* = s.dst.bytes[0..4].*;
        std.mem.writeInt(u16, buf[10..12], ~packet.sum(buf[0..20], 0), .big);
    } else {
        buf[0] = 0x60;
        std.mem.writeInt(u16, buf[4..6], @intCast(body), .big);
        buf[6] = s.protocol;
        buf[7] = 255; // what neighbour discovery needs; nothing else looks at it
        buf[8..24].* = s.src.bytes;
        buf[24..40].* = s.dst.bytes;
    }
    const b = buf[at..];
    switch (s.protocol) {
        t.proto.tcp, t.proto.udp => {
            std.mem.writeInt(u16, b[0..2], s.sport, .big);
            std.mem.writeInt(u16, b[2..4], s.dport, .big);
            if (s.protocol == t.proto.tcp) {
                b[12] = 0x50;
                b[13] = @bitCast(s.flags);
                std.mem.writeInt(u16, b[14..16], 65535, .big);
            } else {
                std.mem.writeInt(u16, b[4..6], 8, .big);
                b[7] = 1; // over IPv6 a UDP checksum may not be zero
            }
        },
        t.proto.icmp, t.proto.icmpv6 => b[0] = s.icmp_type,
        else => {},
    }
    return buf[0..total];
}
