//! IPv6 addresses: classification (RFC 4291), text form in and out (RFC 4291 section 2.2,
//! RFC 5952), prefixes, and the identifiers derived from a link-layer address.

const std = @import("std");

/// An Ethernet (EUI-48) link-layer address.
pub const Mac = [6]u8;

/// The longest text `Address.format` writes: six groups and an embedded IPv4 address would be
/// 45 octets; RFC 5952 output never exceeds 39.
pub const max_text = 45;

pub const ParseError = error{InvalidAddress};

/// Multicast scope values (RFC 4291 section 2.7); unicast addresses map onto them as RFC 6724
/// section 3.1 says.
pub const Scope = enum(u4) {
    reserved0 = 0,
    interface_local = 1,
    link_local = 2,
    realm_local = 3,
    admin_local = 4,
    site_local = 5,
    organization_local = 8,
    global = 14,
    _,
};

pub const Address = extern struct {
    bytes: [16]u8,

    pub const unspecified: Address = .{ .bytes = @splat(0) };
    pub const loopback: Address = fromGroups(.{ 0, 0, 0, 0, 0, 0, 0, 1 });
    pub const all_nodes: Address = fromGroups(.{ 0xff02, 0, 0, 0, 0, 0, 0, 1 });
    pub const all_routers: Address = fromGroups(.{ 0xff02, 0, 0, 0, 0, 0, 0, 2 });
    /// ff02::16, where MLDv2 reports go (RFC 9777 section 5.2.15).
    pub const all_mldv2_routers: Address = fromGroups(.{ 0xff02, 0, 0, 0, 0, 0, 0, 0x16 });

    pub fn fromGroups(groups: [8]u16) Address {
        var a: Address = undefined;
        for (groups, 0..) |g, i| {
            a.bytes[i * 2] = @intCast(g >> 8);
            a.bytes[i * 2 + 1] = @truncate(g);
        }
        return a;
    }

    pub fn group(a: Address, i: u3) u16 {
        const at = @as(usize, i) * 2;
        return @as(u16, a.bytes[at]) << 8 | a.bytes[at + 1];
    }

    pub fn eql(a: Address, b: Address) bool {
        return @as(u128, @bitCast(a.bytes)) == @as(u128, @bitCast(b.bytes));
    }

    pub fn isUnspecified(a: Address) bool {
        return a.eql(unspecified);
    }

    pub fn isLoopback(a: Address) bool {
        return a.eql(loopback);
    }

    pub fn isMulticast(a: Address) bool {
        return a.bytes[0] == 0xff;
    }

    /// fe80::/10.
    pub fn isLinkLocal(a: Address) bool {
        return a.bytes[0] == 0xfe and a.bytes[1] & 0xc0 == 0x80;
    }

    /// fec0::/10, deprecated by RFC 3879 but still ranked by RFC 6724.
    pub fn isSiteLocal(a: Address) bool {
        return a.bytes[0] == 0xfe and a.bytes[1] & 0xc0 == 0xc0;
    }

    /// fc00::/7 (RFC 4193).
    pub fn isUniqueLocal(a: Address) bool {
        return a.bytes[0] & 0xfe == 0xfc;
    }

    /// ::ffff:0:0/96.
    pub fn isV4Mapped(a: Address) bool {
        return std.mem.eql(u8, a.bytes[0..12], &.{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff });
    }

    pub fn fromV4(v4: [4]u8) Address {
        var a: Address = unspecified;
        a.bytes[10] = 0xff;
        a.bytes[11] = 0xff;
        a.bytes[12..16].* = v4;
        return a;
    }

    /// Whether a solicited-node multicast address, ff02::1:ff00:0/104 (RFC 4291 2.7.1).
    pub fn isSolicitedNode(a: Address) bool {
        return std.mem.eql(u8, a.bytes[0..13], solicited_node_prefix[0..13]);
    }

    /// The solicited-node multicast address of a unicast address (RFC 4291 section 2.7.1).
    pub fn solicitedNode(a: Address) Address {
        var out: Address = .{ .bytes = solicited_node_prefix };
        out.bytes[13..16].* = a.bytes[13..16].*;
        return out;
    }

    const solicited_node_prefix = [16]u8{ 0xff, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0xff, 0, 0, 0 };

    /// The Ethernet group a multicast address is sent to, 33:33:xx:xx:xx:xx (RFC 2464 section 7).
    pub fn multicastMac(a: Address) Mac {
        return .{ 0x33, 0x33, a.bytes[12], a.bytes[13], a.bytes[14], a.bytes[15] };
    }

    /// The scope RFC 6724 compares by (sections 3.1 to 3.4), IPv4-mapped addresses included.
    pub fn scope(a: Address) Scope {
        if (a.isMulticast()) return @enumFromInt(@as(u4, @truncate(a.bytes[1])));
        if (a.isLinkLocal() or a.isLoopback()) return .link_local;
        if (a.isSiteLocal()) return .site_local;
        if (a.isV4Mapped() and
            (a.bytes[12] == 127 or (a.bytes[12] == 169 and a.bytes[13] == 254))) return .link_local;
        return .global;
    }

    /// Leading bits `a` and `b` share.
    pub fn commonPrefixLen(a: Address, b: Address) u8 {
        for (a.bytes, b.bytes, 0..) |x, y, i| {
            if (x != y) return @intCast(i * 8 + @clz(x ^ y));
        }
        return 128;
    }

    /// `a` with every bit past `len` cleared. A length over 128 is taken as 128.
    pub fn masked(a: Address, len: u8) Address {
        var out = a;
        for (&out.bytes, 0..) |*b, i| {
            const start = i * 8;
            if (start >= len) {
                b.* = 0;
            } else if (len - start < 8) {
                const keep: u3 = @intCast(len - start);
                b.* &= ~(@as(u8, 0xff) >> keep);
            }
        }
        return out;
    }

    /// The low 64 bits.
    pub fn interfaceId(a: Address) [8]u8 {
        return a.bytes[8..16].*;
    }

    /// The first 64 bits of `a` followed by `iid`.
    pub fn withInterfaceId(a: Address, iid: [8]u8) Address {
        var out = a;
        out.bytes[8..16].* = iid;
        return out;
    }

    /// Read an address in any form RFC 4291 section 2.2 allows. Strict: no zone, no
    /// surrounding space, no leading zeros in an embedded IPv4 address, and "::" stands for at
    /// least one group.
    pub fn parse(text: []const u8) ParseError!Address {
        if (text.len < 2 or text.len > max_text) return error.InvalidAddress;
        var groups: [8]u16 = @splat(0);
        var n: usize = 0; // groups read so far
        var gap: ?usize = null; // index the "::" stands at
        var i: usize = 0;

        if (text[0] == ':') {
            if (text[1] != ':') return error.InvalidAddress;
            gap = 0;
            i = 2;
        }
        while (i < text.len) {
            if (n == 8) return error.InvalidAddress;
            const start = i;
            var value: u16 = 0;
            while (i < text.len and i - start < 4) : (i += 1) {
                value = value << 4 | (hexDigit(text[i]) orelse break);
            }
            if (i == start) return error.InvalidAddress;
            if (i < text.len and text[i] == '.') {
                // An IPv4 tail: it must be last, and takes two groups.
                if (n > 6) return error.InvalidAddress;
                const v4 = try parseV4(text[start..]);
                groups[n] = @as(u16, v4[0]) << 8 | v4[1];
                groups[n + 1] = @as(u16, v4[2]) << 8 | v4[3];
                n += 2;
                i = text.len;
                break;
            }
            groups[n] = value;
            n += 1;
            if (i == text.len) break;
            if (text[i] != ':') return error.InvalidAddress;
            i += 1;
            if (i == text.len) return error.InvalidAddress; // a single trailing ':'
            if (text[i] == ':') {
                if (gap != null) return error.InvalidAddress;
                gap = n;
                i += 1;
            }
        }
        if (gap) |at| {
            if (n > 7) return error.InvalidAddress;
            const tail = n - at;
            std.mem.copyBackwards(u16, groups[8 - tail ..], groups[at..n]);
            @memset(groups[at .. 8 - tail], 0);
        } else if (n != 8) return error.InvalidAddress;
        return fromGroups(groups);
    }

    /// Write the canonical text (RFC 5952): lower case, no leading zeros, the first longest run
    /// of two or more zero groups as "::", IPv4-mapped addresses with a dotted tail.
    pub fn format(a: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (a.isV4Mapped()) return w.print("::ffff:{d}.{d}.{d}.{d}", .{
            a.bytes[12], a.bytes[13], a.bytes[14], a.bytes[15],
        });
        var best_start: usize = 8;
        var best_len: usize = 1; // a single zero group is not shortened (section 4.2.2)
        var run_start: usize = 0;
        var run_len: usize = 0;
        for (0..8) |i| {
            if (a.group(@intCast(i)) != 0) {
                run_len = 0;
                continue;
            }
            if (run_len == 0) run_start = i;
            run_len += 1;
            if (run_len > best_len) {
                best_start = run_start;
                best_len = run_len;
            }
        }
        var i: usize = 0;
        while (i < 8) {
            if (i == best_start) {
                try w.writeAll("::");
                i += best_len;
                continue;
            }
            if (i != 0 and i != best_start + best_len) try w.writeByte(':');
            try w.print("{x}", .{a.group(@intCast(i))});
            i += 1;
        }
    }

    /// `format` into a buffer.
    pub fn toText(a: Address, buf: *[max_text]u8) []const u8 {
        var w: std.Io.Writer = .fixed(buf);
        a.format(&w) catch {}; // max_text covers every address
        return w.buffered();
    }
};

fn hexDigit(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

fn parseV4(text: []const u8) ParseError![4]u8 {
    var out: [4]u8 = undefined;
    var i: usize = 0;
    for (&out, 0..) |*octet, k| {
        if (k != 0) {
            if (i == text.len or text[i] != '.') return error.InvalidAddress;
            i += 1;
        }
        const start = i;
        var v: u16 = 0;
        while (i < text.len and i - start < 3 and std.ascii.isDigit(text[i])) : (i += 1) {
            v = v * 10 + (text[i] - '0');
        }
        if (i == start or v > 255) return error.InvalidAddress;
        if (i - start > 1 and text[start] == '0') return error.InvalidAddress;
        octet.* = @intCast(v);
    }
    if (i != text.len) return error.InvalidAddress;
    return out;
}

/// An address prefix: "2001:db8::/32".
pub const Prefix = struct {
    addr: Address,
    len: u8,

    pub const link_local: Prefix = .{ .addr = .fromGroups(.{ 0xfe80, 0, 0, 0, 0, 0, 0, 0 }), .len = 10 };

    /// The prefix covering `addr`: host bits cleared, length capped at 128.
    pub fn of(addr: Address, len: u8) Prefix {
        const l = @min(len, 128);
        return .{ .addr = addr.masked(l), .len = l };
    }

    /// Read "address/length". Host bits must be zero.
    pub fn parse(text: []const u8) ParseError!Prefix {
        const slash = std.mem.findScalar(u8, text, '/') orelse return error.InvalidAddress;
        const addr = try Address.parse(text[0..slash]);
        const digits = text[slash + 1 ..];
        if (digits.len == 0 or digits.len > 3) return error.InvalidAddress;
        if (digits.len > 1 and digits[0] == '0') return error.InvalidAddress;
        var len: u16 = 0;
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidAddress;
            len = len * 10 + (c - '0');
        }
        if (len > 128) return error.InvalidAddress;
        const p: Prefix = .{ .addr = addr, .len = @intCast(len) };
        if (!addr.masked(p.len).eql(addr)) return error.InvalidAddress;
        return p;
    }

    pub fn contains(p: Prefix, a: Address) bool {
        return p.addr.commonPrefixLen(a) >= p.len;
    }

    pub fn eql(a: Prefix, b: Prefix) bool {
        return a.len == b.len and a.addr.eql(b.addr);
    }

    pub fn format(p: Prefix, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try p.addr.format(w);
        try w.print("/{d}", .{p.len});
    }
};

/// The modified EUI-64 interface identifier of an Ethernet address (RFC 4291 appendix A,
/// RFC 2464 section 4): ff:fe in the middle, the universal/local bit inverted.
pub fn eui64(mac: Mac) [8]u8 {
    return .{ mac[0] ^ 0x02, mac[1], mac[2], 0xff, 0xfe, mac[3], mac[4], mac[5] };
}

/// Interface identifiers no address may be given (the IANA registry RFC 5453 set up): the
/// subnet-router anycast address, the IANA Ethernet block, and the reserved subnet anycast range.
pub fn isReservedInterfaceId(iid: [8]u8) bool {
    const v = std.mem.readInt(u64, &iid, .big);
    return v == 0 or
        (v >= 0x0200_5eff_fe00_0000 and v <= 0x0200_5eff_feff_ffff) or
        (v >= 0xfdff_ffff_ffff_ff80 and v <= 0xfdff_ffff_ffff_ffff);
}
