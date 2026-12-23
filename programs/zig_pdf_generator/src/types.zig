const std = @import("std");
const crypto_receipt = @import("crypto_receipt.zig");

pub const CryptoPaymentBlock = struct {
    network: []const u8 = "",
    to_address: []const u8 = "",
    from_address: []const u8 = "",
    amount: []const u8 = "",
    currency: []const u8 = "",

    pub fn deinit(self: *CryptoPaymentBlock, allocator: std.mem.Allocator) void {
        if (self.network.len > 0) allocator.free(self.network);
        if (self.to_address.len > 0) allocator.free(self.to_address);
        if (self.from_address.len > 0) allocator.free(self.from_address);
        if (self.amount.len > 0) allocator.free(self.amount);
        if (self.currency.len > 0) allocator.free(self.currency);
        self.* = .{};
    }

    pub fn getNetwork(self: CryptoPaymentBlock) crypto_receipt.Network {
        if (self.network.len == 0) return .custom;
        var buf: [128]u8 = undefined;
        if (self.network.len > buf.len) return .custom;
        const lower = std.ascii.lowerString(&buf, self.network);
        if (std.mem.indexOf(u8, lower, "bitcoin") != null or std.mem.indexOf(u8, lower, "btc") != null) {
            if (std.mem.indexOf(u8, lower, "cash") != null or std.mem.indexOf(u8, lower, "bch") != null) {
                return .bitcoin_cash;
            }
            return .bitcoin;
        }
        if (std.mem.indexOf(u8, lower, "ethereum") != null or std.mem.indexOf(u8, lower, "eth") != null) return .ethereum;
        if (std.mem.indexOf(u8, lower, "polygon") != null or std.mem.indexOf(u8, lower, "matic") != null) return .polygon;
        if (std.mem.indexOf(u8, lower, "litecoin") != null or std.mem.indexOf(u8, lower, "ltc") != null) return .litecoin;
        if (std.mem.indexOf(u8, lower, "solana") != null or std.mem.indexOf(u8, lower, "sol") != null) return .solana;
        if (std.mem.indexOf(u8, lower, "tron") != null or std.mem.indexOf(u8, lower, "trx") != null) return .tron;
        if (std.mem.indexOf(u8, lower, "dogecoin") != null or std.mem.indexOf(u8, lower, "doge") != null) return .dogecoin;
        if (std.mem.indexOf(u8, lower, "cardano") != null or std.mem.indexOf(u8, lower, "ada") != null) return .cardano;
        if (std.mem.indexOf(u8, lower, "ripple") != null or std.mem.indexOf(u8, lower, "xrp") != null) return .xrp;
        if (std.mem.indexOf(u8, lower, "binance") != null or std.mem.indexOf(u8, lower, "bnb") != null) return .bnb;
        if (std.mem.indexOf(u8, lower, "tether") != null or std.mem.indexOf(u8, lower, "usdt") != null) return .usdt;
        if (std.mem.indexOf(u8, lower, "usdc") != null) return .usdc;
        if (std.mem.indexOf(u8, lower, "lightning") != null) return .lightning;
        return crypto_receipt.Network.fromString(lower);
    }
};

/// `v` with at least `min` decimals, and with every further decimal it was
/// given: a nominal value of 0.001 prints "0.001" where two fixed decimals
/// would print "0.00".
pub fn exactDecimals(buf: []u8, v: f64, comptime min: comptime_int) ![]const u8 {
    const scale = comptime std.math.pow(f64, 10, min);
    const scaled = v * scale;
    if (@abs(scaled - @round(scaled)) <= 1e-7 * @max(1, @abs(scaled))) {
        return std.fmt.bufPrint(buf, std.fmt.comptimePrint("{{d:.{d}}}", .{min}), .{v});
    }
    return std.fmt.bufPrint(buf, "{d}", .{v});
}

test "exactDecimals keeps the decimals an amount was given" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{
        .{ 0.29, "0.29" },     .{ 0.01, "0.01" },   .{ 1, "1.00" },     .{ 0.001, "0.001" },
        .{ 0.0005, "0.0005" }, .{ 0.125, "0.125" }, .{ 2.5, "2.50" },   .{ 0, "0.00" },
        .{ 1234.56, "1234.56" }, .{ 0.07, "0.07" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], try exactDecimals(&buf, c[0], 2));
    try std.testing.expectEqualStrings("0.5000", try exactDecimals(&buf, 0.5, 4));
    try std.testing.expectEqualStrings("0.00005", try exactDecimals(&buf, 0.00005, 4));
}

/// An amount of ETH, POL or BNB as whole wei (18 decimal places), for the
/// `value` of an EIP-681 payment URI. The digits are moved, never computed
/// with, so the wallet is asked for exactly the amount written. Null when
/// `amount` is not a plain decimal number, or is finer than one wei: such a
/// URI goes out without an amount and the payer enters it.
pub fn weiDigits(buf: *[128]u8, amount: []const u8) ?[]const u8 {
    const text = std.mem.trim(u8, amount, " \t");
    const dot = std.mem.indexOfScalar(u8, text, '.');
    const whole = if (dot) |d| text[0..d] else text;
    const frac = std.mem.trimEnd(u8, if (dot) |d| text[d + 1 ..] else "", "0");
    if (whole.len + frac.len == 0 and (dot == null or text.len < 2)) return null;
    for (whole) |c| if (!std.ascii.isDigit(c)) return null;
    for (frac) |c| if (!std.ascii.isDigit(c)) return null;
    if (frac.len > 18 or whole.len > buf.len - 18) return null;
    @memcpy(buf[0..whole.len], whole);
    @memcpy(buf[whole.len..][0..frac.len], frac);
    @memset(buf[whole.len + frac.len ..][0 .. 18 - frac.len], '0');
    const digits = std.mem.trimStart(u8, buf[0 .. whole.len + 18], "0");
    return if (digits.len == 0) "0" else digits;
}

test "weiDigits is exact where a double is not, and refuses what is not a number" {
    // Expected values are the decimal point moved 18 places right.
    var buf: [128]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "1", "1000000000000000000" },
        .{ "0.1", "100000000000000000" },
        .{ "1.23", "1230000000000000000" },
        .{ "18.5", "18500000000000000000" }, // past a u64
        .{ "123456789.000000000000000001", "123456789000000000000000001" },
        .{ ".5", "500000000000000000" },
        .{ "007.10", "7100000000000000000" },
        .{ "0", "0" },
        .{ "0.00", "0" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[1], weiDigits(&buf, c[0]).?);
    for ([_][]const u8{ "", ".", "1,000", "0.5 ETH", "-1", "1e3", "nan", "0.0000000000000000001" }) |bad| {
        try std.testing.expectEqual(@as(?[]const u8, null), weiDigits(&buf, bad));
    }
}
