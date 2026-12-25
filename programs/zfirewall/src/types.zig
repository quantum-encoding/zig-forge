//! Shared vocabulary: addresses, protocols, directions, verdicts and the reasons for them.

const std = @import("std");

pub const Family = enum(u8) { v4 = 4, v6 = 6 };

/// The hook a packet is seen at, from the point of view of the host being protected.
pub const Direction = enum(u8) {
    in = 0,
    out = 1,

    pub fn other(d: Direction) Direction {
        return if (d == .in) .out else .in;
    }
};

/// An IPv4 or IPv6 address. IPv4 uses the first four bytes; the rest are zero.
pub const Addr = struct {
    family: Family,
    bytes: [16]u8,

    pub fn v4(b: [4]u8) Addr {
        var a: Addr = .{ .family = .v4, .bytes = @splat(0) };
        a.bytes[0..4].* = b;
        return a;
    }

    pub fn v6(b: [16]u8) Addr {
        return .{ .family = .v6, .bytes = b };
    }

    pub fn eql(a: Addr, b: Addr) bool {
        return a.family == b.family and a.int() == b.int();
    }

    /// The address as a number, most significant byte first, left-aligned in 128 bits.
    pub fn int(a: Addr) u128 {
        return std.mem.readInt(u128, &a.bytes, .big);
    }

    /// Loopback, and IPv4 written as IPv6 (RFC 4291 2.5.5.2): never on a link.
    fn internal(a: Addr) bool {
        return switch (a.family) {
            .v4 => a.bytes[0] == 127,
            .v6 => a.int() == 1 or a.int() >> 32 == 0xFFFF,
        };
    }

    /// Whether a packet on a link may come from here. Multicast and broadcast addresses are
    /// nobody's (RFC 1122 section 3.2.1.3, RFC 4291 section 2.7). The unspecified address is
    /// DHCP's and duplicate address detection's.
    pub fn mayBeSource(a: Addr) bool {
        const group = switch (a.family) {
            .v4 => a.bytes[0] & 0xF0 == 224 or a.int() >> 96 == 0xFFFFFFFF,
            .v6 => a.bytes[0] == 0xFF,
        };
        return !group and !a.internal();
    }

    /// Whether a packet on a link may go there. Of IPv6 multicast, scope 0 is reserved and scope
    /// 1 stays inside a host (RFC 4291 section 2.7).
    pub fn mayBeDestination(a: Addr) bool {
        if (a.family == .v6 and a.bytes[0] == 0xFF) return a.bytes[1] & 0x0F > 1;
        return a.int() != 0 and !a.internal();
    }

    pub fn bits(a: Addr) u8 {
        return if (a.family == .v4) 32 else 128;
    }

    pub fn format(a: Addr, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (a.family == .v4) {
            return w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] });
        }
        // RFC 5952: lower case, no leading zeros, the longest run of two or more zero groups
        // (the first when equal) becomes "::".
        var groups: [8]u16 = undefined;
        for (&groups, 0..) |*g, i| g.* = std.mem.readInt(u16, a.bytes[i * 2 ..][0..2], .big);
        var best: usize = 8;
        var best_len: usize = 1;
        var i: usize = 0;
        while (i < 8) {
            var j = i;
            while (j < 8 and groups[j] == 0) j += 1;
            if (j - i > best_len) {
                best = i;
                best_len = j - i;
            }
            i = @max(j, i + 1);
        }
        i = 0;
        while (i < 8) {
            if (i == best) {
                try w.writeAll("::");
                i += best_len;
                continue;
            }
            if (i != 0 and i != best + best_len) try w.writeByte(':');
            try w.print("{x}", .{groups[i]});
            i += 1;
        }
    }
};

/// `addr/len`, stored with the host bits cleared.
pub const Prefix = struct {
    addr: Addr,
    len: u8,

    /// `len` must not exceed the family's width.
    pub fn init(addr: Addr, len: u8) Prefix {
        var p: Prefix = .{ .addr = addr, .len = len };
        std.mem.writeInt(u128, &p.addr.bytes, addr.int() & mask(len), .big);
        return p;
    }

    pub fn contains(p: Prefix, a: Addr) bool {
        return p.addr.family == a.family and (a.int() & mask(p.len)) == p.addr.int();
    }

    pub fn format(p: Prefix, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try p.addr.format(w);
        if (p.len != p.addr.bits()) try w.print("/{d}", .{p.len});
    }
};

/// The top `len` bits set. Lengths above 128 behave as 128, so no shift can overflow.
pub fn mask(len: u8) u128 {
    if (len == 0) return 0;
    if (len >= 128) return std.math.maxInt(u128);
    return @as(u128, std.math.maxInt(u128)) << @intCast(128 - @as(u32, len));
}

pub const PortRange = struct {
    first: u16,
    last: u16,

    pub fn contains(r: PortRange, p: u16) bool {
        return p >= r.first and p <= r.last;
    }
};

pub const proto = struct {
    pub const icmp: u8 = 1;
    pub const tcp: u8 = 6;
    pub const udp: u8 = 17;
    pub const icmpv6: u8 = 58;

    pub fn name(p: u8) ?[]const u8 {
        return switch (p) {
            icmp => "icmp",
            tcp => "tcp",
            udp => "udp",
            icmpv6 => "icmpv6",
            else => null,
        };
    }
};

/// Interface names are compared whole; the limit is Linux's IFNAMSIZ - 1.
pub const max_iface = 15;

pub const Iface = struct {
    bytes: [16]u8 = @splat(0),

    pub fn init(name: []const u8) ?Iface {
        if (name.len == 0 or name.len > max_iface) return null;
        for (name) |c| if (c <= ' ' or c >= 0x7F or c == '"' or c == '/') return null;
        var i: Iface = .{};
        @memcpy(i.bytes[0..name.len], name);
        return i;
    }

    pub fn slice(i: *const Iface) []const u8 {
        return std.mem.sliceTo(&i.bytes, 0);
    }

    pub fn isAny(i: Iface) bool {
        return i.bytes[0] == 0;
    }

    pub fn eql(a: Iface, b: Iface) bool {
        return @as(u128, @bitCast(a.bytes)) == @as(u128, @bitCast(b.bytes));
    }
};

pub const Verdict = enum(u8) { drop = 0, accept = 1 };

/// How connection tracking sees a packet.
pub const State = enum(u8) {
    /// Would start a connection.
    new,
    /// Belongs to a tracked connection.
    established,
    /// An ICMP error about a tracked connection.
    related,
    /// Never tracked: neighbour discovery and multicast listener messages.
    untracked,
    /// Fits no connection and cannot start one.
    invalid,
};

/// Why a packet got its verdict. Every path through the filter ends in exactly one of these.
pub const Reason = enum(u8) {
    // accepted
    rule,
    default_policy,
    connection,
    related_error,
    skipped_interface,
    fragment_of_accepted,
    // dropped before the rules: the packet itself
    not_ip,
    truncated,
    bad_ip_header,
    bad_ip_checksum,
    bad_ip_option,
    source_route,
    bad_extension_header,
    bad_l4_header,
    bad_l4_checksum,
    bad_tcp_flags,
    same_endpoints,
    bad_address,
    // dropped before the rules: fragments
    fragment_bad,
    fragment_header_split,
    fragment_without_first,
    fragment_overlap,
    fragment_table_full,
    // dropped by connection tracking
    no_connection,
    wrong_direction,
    tcp_window,
    tcp_state,
    icmp_unexpected,
    icmp_error_unmatched,
    connection_table_full,
    // no rule set was ever loaded
    not_configured,

    pub fn text(r: Reason) []const u8 {
        return switch (r) {
            .rule => "a rule matched",
            .default_policy => "no rule matched, so the default applied",
            .connection => "it belongs to a tracked connection",
            .related_error => "it is an ICMP error about a tracked connection",
            .skipped_interface => "the rules say 'skip on' this interface",
            .fragment_of_accepted => "it continues a datagram whose first fragment was accepted",
            .not_ip => "it is not IPv4 or IPv6",
            .truncated => "it is shorter than its headers say",
            .bad_ip_header => "its IP header is malformed",
            .bad_ip_checksum => "its IPv4 header checksum is wrong",
            .bad_ip_option => "its IPv4 options are malformed",
            .source_route => "it asks for source routing",
            .bad_extension_header => "its IPv6 extension headers are malformed, misplaced or too many",
            .bad_l4_header => "its TCP, UDP or ICMP header is cut short or malformed",
            .bad_l4_checksum => "its TCP, UDP or ICMP checksum is wrong",
            .bad_tcp_flags => "its TCP flags are a combination no real connection uses",
            .same_endpoints => "its source and destination are the same endpoint",
            .bad_address => "its source or destination cannot be on any link",
            .fragment_bad => "its fragment offset or length is impossible",
            .fragment_header_split => "its first fragment does not hold the whole TCP, UDP or ICMP header",
            .fragment_without_first => "no first fragment of its datagram has been seen",
            .fragment_overlap => "fragments of its datagram overlap",
            .fragment_table_full => "too many datagrams are being reassembled",
            .no_connection => "it needs a connection and none is tracked",
            .wrong_direction => "its connection runs the other way through this interface",
            .tcp_window => "its sequence or acknowledgement number is outside the connection's window",
            .tcp_state => "the TCP connection is not in a state where this segment is possible",
            .icmp_unexpected => "it is an ICMP message nobody asked for",
            .icmp_error_unmatched => "it is an ICMP error about no tracked connection",
            .connection_table_full => "the connection table is full of established connections",
            .not_configured => "no rule set is loaded",
        };
    }
};

/// Big-endian reads. Callers check the length first; these assert it.
pub inline fn be16(b: []const u8, at: usize) u16 {
    return std.mem.readInt(u16, b[at..][0..2], .big);
}

pub inline fn be32(b: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, b[at..][0..4], .big);
}

test "address text follows RFC 5952 section 4" {
    const cases = [_]struct { [16]u8, []const u8 }{
        .{ .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 1 }, "2001:db8::2:1" },
        // 4.2.2: one zero group is not shortened.
        .{ .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 1, 0, 1, 0, 1, 0, 1, 0, 1 }, "2001:db8:0:1:1:1:1:1" },
        // 4.2.3: the longest run, and the first of two equal ones.
        .{ .{ 0x20, 0x01, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1 }, "2001:0:0:1::1" },
        .{ .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1 }, "2001:db8::1:0:0:1" },
        .{ @splat(0), "::" },
        .{ .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, "::1" },
        .{ .{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, "fe80::" },
    };
    for (cases) |c| {
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&buf, "{f}", .{Addr.v6(c[0])}));
    }
}

test "prefix lengths 0 and full width" {
    const any = Prefix.init(.v4(.{ 1, 2, 3, 4 }), 0);
    try std.testing.expect(any.contains(.v4(.{ 255, 0, 0, 1 })));
    try std.testing.expect(!any.contains(.v6(@splat(0))));
    const host = Prefix.init(.v4(.{ 1, 2, 3, 4 }), 32);
    try std.testing.expect(host.contains(.v4(.{ 1, 2, 3, 4 })));
    try std.testing.expect(!host.contains(.v4(.{ 1, 2, 3, 5 })));
}
