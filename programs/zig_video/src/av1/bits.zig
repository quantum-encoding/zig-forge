//! MSB-first bit reader for the uncompressed parts of an AV1 bitstream (AV1 spec section 4.10
//! descriptors f, su, ns, le, leb128 and uvlc). Reading past the end is an error, never a panic.

const std = @import("std");

pub const Error = error{ EndOfData, InvalidBitstream };

pub const BitReader = struct {
    data: []const u8,
    /// Position of the next bit, counted from the start of `data`.
    pos: usize = 0,

    pub fn init(data: []const u8) BitReader {
        return .{ .data = data };
    }

    pub fn bitsLeft(self: *const BitReader) usize {
        return self.data.len * 8 - self.pos;
    }

    pub fn bit(self: *BitReader) Error!u1 {
        const byte = self.pos >> 3;
        if (byte >= self.data.len) return error.EndOfData;
        const shift: u3 = @intCast(7 - (self.pos & 7));
        self.pos += 1;
        return @truncate(self.data[byte] >> shift);
    }

    pub fn flag(self: *BitReader) Error!bool {
        return (try self.bit()) != 0;
    }

    /// f(n) for n in 0..32.
    pub fn f(self: *BitReader, n: u6) Error!u32 {
        std.debug.assert(n <= 32);
        if (n > self.bitsLeft()) return error.EndOfData;
        var x: u64 = 0;
        var left: usize = n;
        while (left > 0) {
            const avail = 8 - (self.pos & 7);
            const take = @min(avail, left);
            const byte: u64 = self.data[self.pos >> 3];
            const chunk = (byte >> @intCast(avail - take)) & ((@as(u64, 1) << @intCast(take)) - 1);
            x = (x << @intCast(take)) | chunk;
            self.pos += take;
            left -= take;
        }
        return @intCast(x);
    }

    /// f(n) into a chosen integer type wide enough for n bits.
    pub fn int(self: *BitReader, comptime T: type, n: u6) Error!T {
        std.debug.assert(n <= @bitSizeOf(T));
        return @intCast(try self.f(n));
    }

    /// su(n): n-bit two's complement.
    pub fn su(self: *BitReader, n: u6) Error!i32 {
        std.debug.assert(n >= 1 and n <= 31);
        const v: i32 = @intCast(try self.f(n));
        const sign = @as(i32, 1) << @intCast(n - 1);
        return if (v & sign != 0) v - 2 * sign else v;
    }

    /// ns(n): non-symmetric unsigned value in 0..n-1.
    pub fn ns(self: *BitReader, n: u32) Error!u32 {
        if (n == 0) return error.InvalidBitstream;
        const w: u6 = @intCast(32 - @clz(n));
        const m: u64 = (@as(u64, 1) << w) - n;
        const v = try self.f(w - 1);
        if (v < m) return v;
        const extra = try self.f(1);
        return @intCast((@as(u64, v) << 1) - m + extra);
    }

    pub fn uvlc(self: *BitReader) Error!u32 {
        var zeros: u32 = 0;
        while (try self.bit() == 0) zeros += 1;
        if (zeros >= 32) return std.math.maxInt(u32);
        const v: u64 = try self.f(@intCast(zeros));
        return @intCast(v + (@as(u64, 1) << @intCast(zeros)) - 1);
    }

    pub fn leb128(self: *BitReader) Error!u32 {
        if (self.pos & 7 != 0) return error.InvalidBitstream;
        const r = try readLeb128(self.data[self.pos >> 3 ..]);
        self.pos += @as(usize, r.len) * 8;
        return r.value;
    }

    /// byte_alignment(): the skipped bits must be zero.
    pub fn byteAlign(self: *BitReader) Error!void {
        while (self.pos & 7 != 0) if (try self.bit() != 0) return error.InvalidBitstream;
    }

    /// trailing_bits(): a one, then zeros to the end of the data.
    pub fn trailingBits(self: *BitReader) Error!void {
        if (try self.bit() != 1) return error.InvalidBitstream;
        try self.byteAlign();
        if (!std.mem.allEqual(u8, self.data[self.pos >> 3 ..], 0)) return error.InvalidBitstream;
        self.pos = self.data.len * 8;
    }
};

pub const Leb128 = struct { value: u32, len: u8 };

/// leb128(): at most 8 bytes, and the value must fit 32 bits (a conformance requirement).
pub fn readLeb128(data: []const u8) Error!Leb128 {
    var value: u64 = 0;
    for (0..8) |i| {
        if (i >= data.len) return error.EndOfData;
        value |= @as(u64, data[i] & 0x7f) << @intCast(i * 7);
        if (data[i] & 0x80 == 0) {
            if (value > std.math.maxInt(u32)) return error.InvalidBitstream;
            return .{ .value = @intCast(value), .len = @intCast(i + 1) };
        }
    }
    return error.InvalidBitstream;
}
