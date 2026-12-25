//! The filters that an xz block may have before LZMA2: Delta, and those that make the
//! targets of branches in machine code relative again ("The .xz File Format" 5.3.2-3).

const std = @import("std");

pub const Kind = enum(u8) { delta = 3, x86 = 4, powerpc = 5, ia64 = 6, arm = 7, thumb = 8, sparc = 9, arm64 = 10, riscv = 11 };

/// What a filter keeps back at most: a bundle of IA-64 less one byte.
pub const rest_max = 15;

pub const Filter = struct {
    kind: Kind,
    /// Of Delta.
    distance: usize = 1,
    last: [256]u8 = @splat(0),
    at: u8 = 0,
    /// Where the next byte is in the code.
    pos: u32 = 0,
    // What x86 keeps of the bytes before.
    mask: u32 = 0,
    before: u32 = 0 -% @as(u32, 5),
    /// Bytes that wait for more: an instruction may go on.
    buf: [512]u8 = undefined,
    len: usize = 0,

    /// How positions have to be aligned.
    pub fn alignment(k: Kind) u32 {
        return switch (k) {
            .delta, .x86 => 1,
            .thumb, .riscv => 2,
            .ia64 => 16,
            else => 4,
        };
    }

    /// Take all of `in` and return what is ready, valid until the next call. There is
    /// always room for `buf.len - rest_max` bytes. With `end` nothing more comes, and the
    /// rest is given out as it is.
    pub fn push(f: *Filter, in: []const u8, end: bool, out: *[512]u8) []u8 {
        @memcpy(f.buf[f.len..][0..in.len], in);
        f.len += in.len;
        var done = f.run(f.buf[0..f.len]);
        f.pos +%= @intCast(done);
        if (end) done = f.len;
        @memcpy(out[0..done], f.buf[0..done]);
        std.mem.copyForwards(u8, f.buf[0 .. f.len - done], f.buf[done..f.len]);
        f.len -= done;
        return out[0..done];
    }

    /// Returns how many bytes are ready.
    fn run(f: *Filter, b: []u8) usize {
        switch (f.kind) {
            .delta => {
                for (b) |*x| {
                    x.* +%= f.last[f.at -% @as(u8, @intCast(f.distance - 1)) -% 1];
                    f.last[f.at] = x.*;
                    f.at +%= 1;
                }
                return b.len;
            },
            .x86 => return f.x86(b),
            .powerpc => {
                var i: usize = 0;
                while (i + 4 <= b.len) : (i += 4) {
                    const v = std.mem.readInt(u32, b[i..][0..4], .big);
                    if (v & 0xfc000003 != 0x48000001) continue;
                    const to = (v & 0x03fffffc) -% f.now(i);
                    std.mem.writeInt(u32, b[i..][0..4], 0x48000001 | (to & 0x03fffffc), .big);
                }
                return i;
            },
            .arm => {
                var i: usize = 0;
                while (i + 4 <= b.len) : (i += 4) {
                    if (b[i + 3] != 0xeb) continue;
                    const v: u32 = std.mem.readInt(u24, b[i..][0..3], .little);
                    const to = (v << 2) -% (f.now(i) +% 8);
                    std.mem.writeInt(u24, b[i..][0..3], @truncate(to >> 2), .little);
                }
                return i;
            },
            .thumb => {
                var i: usize = 0;
                while (i + 4 <= b.len) : (i += 2) {
                    if (b[i + 1] & 0xf8 != 0xf0 or b[i + 3] & 0xf8 != 0xf8) continue;
                    const v = @as(u32, b[i + 1] & 7) << 19 | @as(u32, b[i]) << 11 | @as(u32, b[i + 3] & 7) << 8 | b[i + 2];
                    const to = ((v << 1) -% (f.now(i) +% 4)) >> 1;
                    b[i + 1] = 0xf0 | @as(u8, @intCast(to >> 19 & 7));
                    b[i] = @truncate(to >> 11);
                    b[i + 3] = 0xf8 | @as(u8, @intCast(to >> 8 & 7));
                    b[i + 2] = @truncate(to);
                    i += 2;
                }
                return i;
            },
            .sparc => {
                var i: usize = 0;
                while (i + 4 <= b.len) : (i += 4) {
                    const v = std.mem.readInt(u32, b[i..][0..4], .big);
                    if (v >> 22 != 0x100 and v >> 22 != 0x1ff) continue;
                    const to = ((v << 2) -% f.now(i)) >> 2;
                    const x = ((0 -% (to >> 22 & 1)) << 22 & 0x3fffffff) | (to & 0x3fffff) | 0x40000000;
                    std.mem.writeInt(u32, b[i..][0..4], x, .big);
                }
                return i;
            },
            .arm64 => {
                var i: usize = 0;
                while (i + 4 <= b.len) : (i += 4) {
                    const v = std.mem.readInt(u32, b[i..][0..4], .little);
                    const pc = f.now(i);
                    if (v >> 26 == 0x25) {
                        // BL
                        const x = 0x94000000 | ((v -% (pc >> 2)) & 0x03ffffff);
                        std.mem.writeInt(u32, b[i..][0..4], x, .little);
                    } else if (v & 0x9f000000 == 0x90000000) {
                        // ADRP, if the address is within 512 MiB.
                        const from = (v >> 29 & 3) | (v >> 3 & 0x001ffffc);
                        if ((from +% 0x00020000) & 0x001c0000 != 0) continue;
                        const to = from -% (pc >> 12);
                        const x = (v & 0x9000001f) | (to & 3) << 29 | (to & 0x0003fffc) << 3 | ((0 -% (to & 0x00020000)) & 0x00e00000);
                        std.mem.writeInt(u32, b[i..][0..4], x, .little);
                    }
                }
                return i;
            },
            .ia64 => {
                // Bundles of three instructions of 41 bits, after 5 bits that tell which
                // of them are branches.
                const branches = [32]u3{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 6, 6, 0, 0, 7, 7, 4, 4, 0, 0, 4, 4, 0, 0 };
                var i: usize = 0;
                while (i + 16 <= b.len) : (i += 16) {
                    for (0..3) |slot| {
                        if (branches[b[i] & 31] >> @intCast(slot) & 1 == 0) continue;
                        const bit = 5 + 41 * slot;
                        const at = b[i + bit / 8 ..][0..6];
                        const shift: u6 = @intCast(bit % 8);
                        const v: u64 = std.mem.readInt(u48, at, .little);
                        const x = v >> shift;
                        if (x >> 37 & 15 != 5 or x >> 9 & 7 != 0) continue;
                        const from: u32 = @intCast((x >> 13 & 0xfffff) | (x >> 36 & 1) << 20);
                        const to = ((from << 4) -% f.now(i)) >> 4;
                        const y = x & ~(@as(u64, 0x8fffff) << 13) | @as(u64, to & 0xfffff) << 13 | @as(u64, to & 0x100000) << 16;
                        const low = (@as(u64, 1) << shift) - 1;
                        std.mem.writeInt(u48, at, @truncate(v & low | y << shift), .little);
                    }
                }
                return i;
            },
            .riscv => return f.riscv(b),
        }
    }

    /// JAL, and AUIPC with the instruction after it. Such a pair was written as the
    /// address and then the rest; what looked like that before was changed as well.
    fn riscv(f: *const Filter, b: []u8) usize {
        var i: usize = 0;
        while (i + 8 <= b.len) : (i += 2) {
            const v = std.mem.readInt(u32, b[i..][0..4], .little);
            if (v & 0xff == 0xef) {
                if (v >> 8 & 0x0d != 0) continue;
                const from = (v >> 8 & 0xf0) << 13 | (v >> 16 & 0xff) << 9 | (v >> 24) << 1;
                const to = from -% f.now(i);
                b[i + 1] = @truncate(v >> 8 & 0x0f | (to >> 8 & 0xf0));
                b[i + 2] = @truncate((to >> 16 & 0x0f) | (to >> 7 & 0x10) | (to << 4 & 0xe0));
                b[i + 3] = @truncate((to >> 4 & 0x7f) | (to >> 13 & 0x80));
                i += 2;
            } else if (v & 0x7f == 0x17) {
                var first: u32 = undefined;
                var second: u32 = undefined;
                if (v & 0xe80 != 0) {
                    const w = std.mem.readInt(u32, b[i + 4 ..][0..4], .little);
                    if (((v << 8) ^ (w -% 3)) & 0xf8003 != 0) {
                        i += 4;
                        continue;
                    }
                    first = 0x17 | 2 << 7 | w << 12;
                    second = (v & 0xfffff000) + (w >> 20);
                } else {
                    const register = v >> 27;
                    if ((v -% 0x3117) << 18 >= register & 0x1d) {
                        i += 2;
                        continue;
                    }
                    const to = std.mem.readInt(u32, b[i + 4 ..][0..4], .big) -% f.now(i);
                    first = 0x17 | register << 7 | ((to +% 0x800) & 0xfffff000);
                    second = v >> 12 | to << 20;
                }
                std.mem.writeInt(u32, b[i..][0..4], first, .little);
                std.mem.writeInt(u32, b[i + 4 ..][0..4], second, .little);
                i += 6;
            }
        }
        return i;
    }

    inline fn now(f: *const Filter, i: usize) u32 {
        return f.pos +% @as(u32, @intCast(i));
    }

    /// The operands of CALL and JMP. An opcode among the last bytes, which might have
    /// been an operand itself, makes it less likely that this is one.
    fn x86(f: *Filter, b: []u8) usize {
        const numbers = [5]u5{ 0, 1, 2, 2, 3 };
        if (b.len < 5) return 0;
        // `before` is the distance back to the last opcode, from the start of `b`.
        var mask = f.mask;
        var last: u32 = f.before;
        var i: usize = 0;
        const limit = b.len - 5;
        while (i <= limit) {
            if (b[i] & 0xfe != 0xe8) {
                i += 1;
                continue;
            }
            const here = f.now(i);
            const gap = here -% last;
            last = here;
            if (gap > 5) {
                mask = 0;
            } else for (0..gap) |_| {
                mask &= 0x77;
                mask <<= 1;
            }
            const top = b[i + 4];
            if ((top == 0 or top == 0xff) and mask >> 1 <= 4 and mask >> 1 != 3) {
                var from = std.mem.readInt(u32, b[i + 1 ..][0..4], .little);
                var to: u32 = undefined;
                while (true) {
                    to = from -% (here +% 5);
                    if (mask == 0) break;
                    const k = numbers[mask >> 1];
                    const x: u8 = @truncate(to >> (24 - k * 8));
                    if (x != 0 and x != 0xff) break;
                    from = to ^ ((@as(u32, 1) << @intCast(@as(u6, 32) - k * 8)) -% 1);
                }
                b[i + 4] = @truncate(~((to >> 24 & 1) -% 1));
                std.mem.writeInt(u24, b[i + 1 ..][0..3], @truncate(to), .little);
                i += 5;
                mask = 0;
            } else {
                i += 1;
                mask |= 1;
                if (top == 0 or top == 0xff) mask |= 0x10;
            }
        }
        f.mask = mask;
        f.before = last;
        return i;
    }
};
