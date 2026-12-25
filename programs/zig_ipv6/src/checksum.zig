//! The Internet checksum (RFC 1071) and its IPv6 pseudo-header (RFC 8200 section 8.1).

const std = @import("std");
const Address = @import("address.zig").Address;

/// A running one's complement sum. Slices may have odd lengths: the byte order carries over
/// from one `add` to the next, so splitting the data differently never changes the result.
pub const Checksum = struct {
    sum: u64 = 0,
    odd: bool = false,

    /// Start with the pseudo-header of an upper-layer packet of `len` octets.
    pub fn pseudo(src: Address, dst: Address, next_header: u8, len: u32) Checksum {
        var c: Checksum = .{};
        c.add(&src.bytes);
        c.add(&dst.bytes);
        c.sum += len >> 16;
        c.sum += len & 0xffff;
        c.sum += next_header;
        return c;
    }

    pub fn add(c: *Checksum, data: []const u8) void {
        var rest = data;
        if (rest.len == 0) return;
        if (c.odd) {
            c.sum += rest[0];
            rest = rest[1..];
            c.odd = false;
        }
        while (rest.len >= 2) : (rest = rest[2..]) c.sum += std.mem.readInt(u16, rest[0..2], .big);
        if (rest.len == 1) {
            c.sum += @as(u16, rest[0]) << 8;
            c.odd = true;
        }
    }

    /// The folded sum, before the final complement.
    pub fn folded(c: Checksum) u16 {
        var s = c.sum;
        while (s >> 16 != 0) s = (s & 0xffff) + (s >> 16);
        return @intCast(s);
    }

    /// The value for a checksum field.
    pub fn final(c: Checksum) u16 {
        return ~c.folded();
    }
};

/// The checksum of an upper-layer packet whose own checksum field is zero.
pub fn compute(src: Address, dst: Address, next_header: u8, data: []const u8) u16 {
    var c: Checksum = .pseudo(src, dst, next_header, @intCast(data.len));
    c.add(data);
    return c.final();
}

/// Whether an upper-layer packet, checksum field included, sums to what it should.
pub fn verify(src: Address, dst: Address, next_header: u8, data: []const u8) bool {
    var c: Checksum = .pseudo(src, dst, next_header, @intCast(data.len));
    c.add(data);
    return c.folded() == 0xffff;
}
