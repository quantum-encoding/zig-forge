//! What a guest's access to a device looks like to an arm64 hypervisor: the syndrome of a
//! data abort (Arm ARM, ESR_EL2, ISS encoding for an exception from a Data Abort).

const std = @import("std");

pub const Access = struct {
    write: bool,
    len: u4,
    signed: bool,
    /// The register is used as X and not as W.
    wide: bool,
    /// 31 is the zero register.
    register: u5,

    /// Null if the processor does not say which register and size, as for a load of a pair:
    /// no driver reaches a device like that.
    pub fn decode(syndrome: u64) ?Access {
        const valid = syndrome & 1 << 24 != 0;
        const table_walk = syndrome & 1 << 7 != 0;
        if (!valid or table_walk) return null;
        return .{
            .write = syndrome & 1 << 6 != 0,
            .len = @as(u4, 1) << @as(u2, @truncate(syndrome >> 22)),
            .signed = syndrome & 1 << 21 != 0,
            .wide = syndrome & 1 << 15 != 0,
            .register = @truncate(syndrome >> 16),
        };
    }

    /// The register after a load of `bytes`, of which `len` count.
    pub fn loaded(a: Access, bytes: [8]u8) u64 {
        const unused: u6 = @intCast(64 - 8 * @as(u7, a.len));
        const v = std.mem.readInt(u64, &bytes, .little) << unused;
        const extended: u64 = if (a.signed) @bitCast(@as(i64, @bitCast(v)) >> unused) else v >> unused;
        return if (a.wide) extended else extended & 0xffff_ffff;
    }
};

test "a load fills the register as the instruction would" {
    const testing = std.testing;
    const b = [8]u8{ 0x80, 0xff, 0, 0x80, 1, 2, 3, 4 };
    const base = 1 << 24;
    const ldrb = Access.decode(base | 5 << 16).?;
    try testing.expectEqual(Access{ .write = false, .len = 1, .signed = false, .wide = false, .register = 5 }, ldrb);
    try testing.expectEqual(@as(u64, 0x80), ldrb.loaded(b));
    const ldrsb_w = Access.decode(base | 1 << 21).?;
    try testing.expectEqual(@as(u64, 0xffff_ff80), ldrsb_w.loaded(b));
    const ldrsh_x = Access.decode(base | 1 << 22 | 1 << 21 | 1 << 15).?;
    try testing.expectEqual(@as(u64, 0xffff_ffff_ffff_ff80), ldrsh_x.loaded(b));
    const ldr_w = Access.decode(base | 2 << 22).?;
    try testing.expectEqual(@as(u64, 0x8000_ff80), ldr_w.loaded(b));
    const ldr_x = Access.decode(base | 3 << 22 | 1 << 15).?;
    try testing.expectEqual(@as(u64, 0x0403_0201_8000_ff80), ldr_x.loaded(b));
    try testing.expect(Access.decode(base | 1 << 6).?.write);
    try testing.expectEqual(@as(?Access, null), Access.decode(0));
    try testing.expectEqual(@as(?Access, null), Access.decode(base | 1 << 7));
}
