//! IPv4 addresses and networks.

const std = @import("std");

pub const Mac = [6]u8;
pub const broadcast_mac: Mac = @splat(0xff);

pub const Address = extern struct {
    bytes: [4]u8,

    pub const zero: Address = .{ .bytes = .{ 0, 0, 0, 0 } };
    pub const broadcast: Address = .{ .bytes = .{ 255, 255, 255, 255 } };

    pub fn of(a: u8, b: u8, c: u8, d: u8) Address {
        return .{ .bytes = .{ a, b, c, d } };
    }
    pub fn fromInt(v: u32) Address {
        var a: Address = undefined;
        std.mem.writeInt(u32, &a.bytes, v, .big);
        return a;
    }
    pub fn int(a: Address) u32 {
        return std.mem.readInt(u32, &a.bytes, .big);
    }
    pub fn eql(a: Address, b: Address) bool {
        return a.int() == b.int();
    }
    pub fn isZero(a: Address) bool {
        return a.int() == 0;
    }

    /// An address a host can have on a network: not in 0/8, 127/8, 224/4 or 240/4.
    pub fn isHost(a: Address) bool {
        return a.bytes[0] != 0 and a.bytes[0] != 127 and a.bytes[0] < 224;
    }

    /// Dotted decimal, four numbers without leading zeros.
    pub fn parse(text: []const u8) error{InvalidAddress}!Address {
        var out: Address = undefined;
        var parts = std.mem.splitScalar(u8, text, '.');
        for (&out.bytes) |*b| {
            const p = parts.next() orelse return error.InvalidAddress;
            if (p.len == 0 or p.len > 3 or (p.len > 1 and p[0] == '0')) return error.InvalidAddress;
            for (p) |c| if (!std.ascii.isDigit(c)) return error.InvalidAddress;
            b.* = std.fmt.parseInt(u8, p, 10) catch return error.InvalidAddress;
        }
        if (parts.next() != null) return error.InvalidAddress;
        return out;
    }

    pub fn format(a: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] });
    }
};

pub const Net = struct {
    base: Address,
    len: u6,

    pub fn of(a: Address, len: u6) Net {
        std.debug.assert(len <= 32);
        return .{ .base = .fromInt(a.int() & maskInt(len)), .len = len };
    }
    /// "192.0.2.0/24"; bits after the prefix must be zero.
    pub fn parse(text: []const u8) error{InvalidAddress}!Net {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidAddress;
        const a = try Address.parse(text[0..slash]);
        const digits = text[slash + 1 ..];
        if (digits.len == 0 or digits.len > 2) return error.InvalidAddress;
        for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidAddress;
        const len = std.fmt.parseInt(u6, digits, 10) catch return error.InvalidAddress;
        if (len > 32) return error.InvalidAddress;
        const n: Net = .of(a, len);
        if (!n.base.eql(a)) return error.InvalidAddress;
        return n;
    }
    pub fn contains(n: Net, a: Address) bool {
        return a.int() & maskInt(n.len) == n.base.int();
    }
    pub fn mask(n: Net) Address {
        return .fromInt(maskInt(n.len));
    }
    pub fn last(n: Net) Address {
        return .fromInt(n.base.int() | ~maskInt(n.len));
    }
    /// Whether `a` can be a host here: inside, and not the network's own or broadcast address.
    pub fn hasHost(n: Net, a: Address) bool {
        if (!n.contains(a)) return false;
        return n.len >= 31 or (!a.eql(n.base) and !a.eql(n.last()));
    }
    pub fn format(n: Net, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{f}/{d}", .{ n.base, n.len });
    }
};

pub fn maskInt(len: u6) u32 {
    return if (len == 0) 0 else @as(u32, 0xffff_ffff) << @intCast(32 - len);
}

/// The prefix length of a netmask, null when its ones are not all in front.
pub fn maskLen(mask: Address) ?u6 {
    const ones = @clz(~mask.int());
    return if (maskInt(@intCast(ones)) == mask.int()) @intCast(ones) else null;
}

pub fn parseMac(text: []const u8) error{InvalidAddress}!Mac {
    var out: Mac = undefined;
    if (text.len != 17) return error.InvalidAddress;
    for (&out, 0..) |*b, i| {
        if (i != 5 and text[i * 3 + 2] != ':') return error.InvalidAddress;
        const hi = std.fmt.charToDigit(text[i * 3], 16) catch return error.InvalidAddress;
        const lo = std.fmt.charToDigit(text[i * 3 + 1], 16) catch return error.InvalidAddress;
        b.* = hi << 4 | lo;
    }
    return out;
}

/// "02:00:5e:00:53:01"
pub fn macText(mac: Mac) [17]u8 {
    var out: [17]u8 = @splat(':');
    const digits = "0123456789abcdef";
    for (mac, 0..) |b, i| {
        out[i * 3] = digits[b >> 4];
        out[i * 3 + 1] = digits[b & 15];
    }
    return out;
}
