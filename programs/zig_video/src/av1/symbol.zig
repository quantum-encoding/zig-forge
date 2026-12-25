//! The arithmetic decoder of AV1 spec section 8.2.
//!
//! The specification shifts one symbol's bits at a time into a 15-bit SymbolValue. This keeps the
//! same value in the top 16 bits of a 64-bit window that is refilled bytewise: the stream's bits
//! are stored inverted, and past the end of the data the window is filled with ones, which is the
//! specification's zero padding. The decoder never fails: running out of data yields padding, and
//! `overrun` reports it.

const std = @import("std");

pub const SymbolDecoder = struct {
    data: []const u8,
    pos: usize,
    /// SymbolValue in bits 48..63, not yet consumed bits below.
    dif: u64,
    /// SymbolRange.
    rng: u32,
    /// Number of valid bits below bit 48; negative while a refill is due.
    extra: i32,
    /// Bits taken from the stream so far, for the check in `overrun`.
    consumed: u64,
    update_cdf: bool,

    pub fn init(data: []const u8, disable_cdf_update: bool) SymbolDecoder {
        var self: SymbolDecoder = .{
            .data = data,
            .pos = 0,
            .dif = 0,
            .rng = 1 << 15,
            .extra = -15,
            .consumed = 15,
            .update_cdf = !disable_cdf_update,
        };
        self.refill();
        return self;
    }

    fn refill(self: *SymbolDecoder) void {
        var shift: i32 = 40 - self.extra;
        while (shift >= 0) : (shift -= 8) {
            const byte: u64 = if (self.pos < self.data.len) ~self.data[self.pos] else 0xff;
            self.pos += 1;
            self.dif |= byte << @intCast(shift);
            self.extra += 8;
        }
    }

    inline fn renormalize(self: *SymbolDecoder, dif: u64, rng: u32) void {
        // rng is in 1..65535, so its 16-bit leading zero count is the shift to bit 15.
        const n: u5 = @intCast(@clz(@as(u16, @intCast(rng))));
        self.rng = rng << n;
        self.dif = dif << n;
        self.extra -= n;
        self.consumed += n;
        if (self.extra < 0) self.refill();
    }

    /// Whether more bits were used than the conformance requirement on exit_symbol( ) allows
    /// (SymbolMaxBits >= -14).
    pub fn overrun(self: *const SymbolDecoder) bool {
        return self.consumed > @as(u64, self.data.len) * 8 + 14;
    }

    /// read_symbol( cdf ) with adaptation. `cdf` points at an array of N + 1 entries.
    pub inline fn symbol(self: *SymbolDecoder, cdf: anytype) u8 {
        const n = @typeInfo(@typeInfo(@TypeOf(cdf)).pointer.child).array.len - 1;
        return self.symbolN(cdf, n);
    }

    pub inline fn flag(self: *SymbolDecoder, cdf: *[3]u16) bool {
        return self.symbol(cdf) != 0;
    }

    fn symbolN(self: *SymbolDecoder, cdf: [*]u16, comptime n: comptime_int) u8 {
        const value: u32 = @intCast(self.dif >> 48);
        const r = self.rng >> 8;
        var cur: u32 = self.rng;
        var prev: u32 = undefined;
        var s: u32 = 0;
        while (true) {
            prev = cur;
            const f = (32768 - @as(u32, cdf[s])) >> 6;
            cur = ((r * f) >> 1) + 4 * (n - 1 - s);
            if (value >= cur) break;
            s += 1;
            // The last entry is 32768, which makes `cur` zero, so the loop always ends there.
            if (s == n) unreachable;
        }
        self.renormalize(self.dif - (@as(u64, cur) << 48), prev - cur);
        if (self.update_cdf) adapt(cdf, n, s);
        return @intCast(s);
    }

    inline fn adapt(cdf: [*]u16, comptime n: comptime_int, s: u32) void {
        const count = cdf[n];
        const base: u32 = if (n >= 4) 5 else 4; // 3 + Min( FloorLog2( N ), 2 ), N >= 2
        const rate: u4 = @intCast(base + @as(u32, @intFromBool(count > 15)) + @intFromBool(count > 31));
        for (0..n - 1) |i| {
            if (i < s) {
                cdf[i] -= cdf[i] >> rate;
            } else {
                cdf[i] += (32768 - cdf[i]) >> rate;
            }
        }
        cdf[n] = count + @intFromBool(count < 32);
    }

    /// read_symbol on a two-entry CDF built on the fly: P(0) = cdf0 / 32768, no adaptation.
    pub fn boolWith(self: *SymbolDecoder, cdf0: u32) bool {
        const f = (32768 - cdf0) >> 6;
        const cur = (((self.rng >> 8) * f) >> 1) + 4;
        if (self.dif >> 48 >= cur) {
            self.renormalize(self.dif - (@as(u64, cur) << 48), self.rng - cur);
            return false;
        }
        self.renormalize(self.dif, cur);
        return true;
    }

    /// read_bool( ).
    pub fn boolean(self: *SymbolDecoder) u1 {
        return @intFromBool(self.boolWith(1 << 14));
    }

    /// L(n).
    pub fn literal(self: *SymbolDecoder, n: u32) u32 {
        var x: u32 = 0;
        for (0..n) |_| x = x << 1 | self.boolean();
        return x;
    }

    /// NS(n): value in 0..n-1.
    pub fn nonSymmetric(self: *SymbolDecoder, n: u32) u32 {
        std.debug.assert(n > 0);
        const w: u5 = @intCast(32 - @clz(n));
        const m = (@as(u32, 1) << w) - n;
        const v = self.literal(w - 1);
        if (v < m) return v;
        return (v << 1) - m + self.boolean();
    }

    /// decode_signed_subexp_with_ref_bool( low, high, k, r ).
    pub fn signedSubexpWithRef(self: *SymbolDecoder, low: i32, high: i32, k: u5, r: i32) i32 {
        const mx = high - low;
        const ref = r - low;
        const v: i32 = @intCast(self.subexp(@intCast(mx), k));
        const x = if ((ref << 1) <= mx) inverseRecenter(ref, v) else mx - 1 - inverseRecenter(mx - 1 - ref, v);
        return x + low;
    }

    fn subexp(self: *SymbolDecoder, num_syms: u32, k: u5) u32 {
        var i: u5 = 0;
        var mk: u32 = 0;
        while (true) {
            const b2 = if (i > 0) k + i - 1 else k;
            const a = @as(u32, 1) << b2;
            if (num_syms <= mk + 3 * a) return self.nonSymmetric(num_syms - mk) + mk;
            if (self.boolean() == 0) return self.literal(b2) + mk;
            i += 1;
            mk += a;
        }
    }

    fn inverseRecenter(r: i32, v: i32) i32 {
        if (v > 2 * r) return v;
        return if (v & 1 != 0) r - ((v + 1) >> 1) else r + (v >> 1);
    }
};
