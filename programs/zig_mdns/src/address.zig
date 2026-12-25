const std = @import("std");

pub const Address = union(enum) {
    ip4: [4]u8,
    ip6: [16]u8,

    pub fn slice(a: *const Address) []const u8 {
        return switch (a.*) {
            inline else => |*b| b,
        };
    }

    pub fn eql(a: Address, b: Address) bool {
        return std.meta.eql(a, b);
    }

    pub fn format(a: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (a) {
            .ip4 => |b| try w.print("{d}.{d}.{d}.{d}", .{ b[0], b[1], b[2], b[3] }),
            .ip6 => |b| {
                // RFC 5952: the longest run of zero groups, if longer than one, becomes "::".
                var groups: [8]u16 = undefined;
                for (&groups, 0..) |*g, i| g.* = std.mem.readInt(u16, b[2 * i ..][0..2], .big);
                var from: usize = 8;
                var len: usize = 1;
                var i: usize = 0;
                while (i < 8) : (i += 1) {
                    var n: usize = 0;
                    while (i + n < 8 and groups[i + n] == 0) n += 1;
                    if (n > len) {
                        from = i;
                        len = n;
                    }
                    i += n;
                }
                i = 0;
                while (i < 8) {
                    if (i == from) {
                        try w.writeAll("::");
                        i += len;
                        continue;
                    }
                    if (i != 0 and i != from + len) try w.writeByte(':');
                    try w.print("{x}", .{groups[i]});
                    i += 1;
                }
            },
        }
    }
};

/// An address of this machine on a link, with the length of its on-link prefix.
pub const Assigned = struct {
    address: Address,
    prefix: u8,

    /// Whether `other` is on the same subnet (RFC 6762 section 11).
    pub fn covers(a: Assigned, other: Address) bool {
        if (std.meta.activeTag(a.address) != std.meta.activeTag(other)) return false;
        const mine = a.address.slice();
        const theirs = other.slice();
        const bits = @min(a.prefix, mine.len * 8);
        const whole = bits / 8;
        if (!std.mem.eql(u8, mine[0..whole], theirs[0..whole])) return false;
        if (bits % 8 == 0) return true;
        const mask = ~(@as(u8, 0xff) >> @intCast(bits % 8));
        return (mine[whole] ^ theirs[whole]) & mask == 0;
    }

    /// The last address of an IPv4 subnet, which means everybody on it.
    pub fn isBroadcast(a: Assigned, other: Address) bool {
        if (a.address != .ip4 or other != .ip4 or a.prefix >= 31) return false;
        const host = @as(u32, 0xffff_ffff) >> @intCast(a.prefix);
        return a.covers(other) and std.mem.readInt(u32, &other.ip4, .big) & host == host;
    }
};
