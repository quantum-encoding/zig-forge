//! AES-XTS (IEEE Std 1619, NIST SP 800-38E) over std.crypto's AES, and the LUKS "plain64"
//! sector numbering. Data units are whole AES blocks: disk sectors always are, so ciphertext
//! stealing is deliberately absent and other lengths are refused.
//!
//! XTS hides content. It does not authenticate it: whoever can write the ciphertext can change
//! it undetected, and can put back an old copy of any 16-byte block. See the README.
const std = @import("std");
const aes = std.crypto.core.aes;

pub const block_size = 16;
/// SP 800-38E: at most 2^20 blocks in one data unit.
pub const max_unit = (1 << 20) * block_size;

fn mulAlpha(t: u128) u128 {
    // Multiply by x in GF(2^128); the reduction is a mask, not a branch on key-derived data.
    return (t << 1) ^ ((t >> 127) * 0x87);
}

pub fn Xts(comptime Aes: type) type {
    const half = Aes.key_bits / 8;
    const Enc = @TypeOf(Aes.initEnc(@as([half]u8, @splat(0))));
    const Dec = @TypeOf(Aes.initDec(@as([half]u8, @splat(0))));
    const wide = 8;

    return struct {
        enc: Enc,
        dec: Dec,
        tweak: Enc,

        const Self = @This();
        pub const key_length = 2 * half;

        pub fn init(key: *const [key_length]u8) Self {
            return .{
                .enc = Aes.initEnc(key[0..half].*),
                .dec = Aes.initDec(key[0..half].*),
                .tweak = Aes.initEnc(key[half..].*),
            };
        }

        /// `tweak` is the data unit number as 16 little-endian bytes. `dst` and `src` are the
        /// same length, a non-zero multiple of 16, and either identical or disjoint.
        pub fn crypt(
            self: *const Self,
            comptime encrypting: bool,
            tweak: *const [block_size]u8,
            dst: []u8,
            src: []const u8,
        ) error{InvalidLength}!void {
            if (src.len == 0 or src.len % block_size != 0 or src.len > max_unit or dst.len != src.len)
                return error.InvalidLength;

            var first: [block_size]u8 = undefined;
            self.tweak.encrypt(&first, tweak);
            var t = std.mem.readInt(u128, &first, .little);

            var i: usize = 0;
            while (src.len - i >= wide * block_size) : (i += wide * block_size) {
                var mask: [wide * block_size]u8 = undefined;
                for (0..wide) |j| {
                    std.mem.writeInt(u128, mask[j * block_size ..][0..block_size], t, .little);
                    t = mulAlpha(t);
                }
                const V = @Vector(wide * block_size, u8);
                const m: V = mask;
                var buf: [wide * block_size]u8 = @as(V, src[i..][0 .. wide * block_size].*) ^ m;
                if (encrypting) self.enc.encryptWide(wide, &buf, &buf) else self.dec.decryptWide(wide, &buf, &buf);
                dst[i..][0 .. wide * block_size].* = @as(V, buf) ^ m;
            }
            while (i < src.len) : (i += block_size) {
                var buf: [block_size]u8 = undefined;
                std.mem.writeInt(u128, &buf, std.mem.readInt(u128, src[i..][0..block_size], .little) ^ t, .little);
                if (encrypting) self.enc.encrypt(&buf, &buf) else self.dec.decrypt(&buf, &buf);
                std.mem.writeInt(u128, dst[i..][0..block_size], std.mem.readInt(u128, &buf, .little) ^ t, .little);
                t = mulAlpha(t);
            }
        }
    };
}

/// The one cipher this library reads and writes, "aes-xts-plain64", with a 256-bit (AES-128) or
/// 512-bit (AES-256) key.
pub const SectorCipher = struct {
    impl: union(enum) { aes128: Xts(aes.Aes128), aes256: Xts(aes.Aes256) },

    pub const name = "aes-xts-plain64";

    pub fn init(key: []const u8) error{UnsupportedKeySize}!SectorCipher {
        return switch (key.len) {
            32 => .{ .impl = .{ .aes128 = .init(key[0..32]) } },
            64 => .{ .impl = .{ .aes256 = .init(key[0..64]) } },
            else => error.UnsupportedKeySize,
        };
    }

    pub fn wipe(c: *SectorCipher) void {
        std.crypto.secureZero(u8, std.mem.asBytes(c));
    }

    pub const Error = error{InvalidLength};

    /// Encrypt or decrypt whole sectors. `iv` is the plain64 number of the first sector and
    /// counts 512-byte units whatever the sector size, as dm-crypt does, so a 4096-byte sector
    /// advances it by 8. It wraps at 2^64, also as dm-crypt does.
    pub fn sectors(
        c: *const SectorCipher,
        comptime encrypting: bool,
        sector_size: u32,
        iv: u64,
        dst: []u8,
        src: []const u8,
    ) Error!void {
        if (sector_size < 512 or sector_size > 4096 or !std.math.isPowerOfTwo(sector_size)) return error.InvalidLength;
        if (src.len % sector_size != 0 or dst.len != src.len) return error.InvalidLength;
        var n = iv;
        var i: usize = 0;
        while (i < src.len) : (i += sector_size) {
            var tweak: [block_size]u8 = @splat(0);
            std.mem.writeInt(u64, tweak[0..8], n, .little);
            switch (c.impl) {
                inline else => |*x| try x.crypt(encrypting, &tweak, dst[i..][0..sector_size], src[i..][0..sector_size]),
            }
            n +%= sector_size / 512;
        }
    }
};
