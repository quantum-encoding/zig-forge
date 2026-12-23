//! Numbers with size suffixes, read and written the way GNU tools do.

const std = @import("std");

pub const ParseError = error{ Invalid, Overflow, Suffix };

fn power(base: u64, n: u32) ?u128 {
    var r: u128 = 1;
    for (0..n) |_| r *= base;
    return r;
}

/// The multiplier for "K", "KB", "KiB", "M", ... or null when unknown.
/// K, M, ... and KiB are powers of 1024; KB, MB, ... are powers of 1000.
pub fn multiplier(suffix: []const u8) ?u128 {
    if (suffix.len == 0) return 1;
    const n: u32 = switch (suffix[0]) {
        'k', 'K' => 1,
        'M', 'm' => 2,
        'G', 'g' => 3,
        'T', 't' => 4,
        'P' => 5,
        'E' => 6,
        'Z' => 7,
        'Y' => 8,
        'R' => 9,
        'Q' => 10,
        else => return null,
    };
    if (suffix.len == 1 or std.mem.eql(u8, suffix[1..], "iB")) return power(1024, n);
    if (std.mem.eql(u8, suffix[1..], "B")) return power(1000, n);
    return null;
}

/// Decimal digits followed by an optional suffix. `extra` handles suffixes special
/// to one tool ("b" for 512 and so on) and is tried first.
pub fn parse(s: []const u8, extra: []const struct { []const u8, u64 }) ParseError!u64 {
    var i: usize = 0;
    var v: u128 = 0;
    var over = false;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        v = v * 10 + (s[i] - '0');
        if (v > std.math.maxInt(u64)) {
            over = true;
            v = std.math.maxInt(u64);
        }
    }
    const suffix = s[i..];
    var m: ?u128 = null;
    for (extra) |x| {
        if (std.mem.eql(u8, x[0], suffix)) m = x[1];
    }
    if (m == null) m = multiplier(suffix);
    if (i == 0) {
        // A bare suffix means one unit, as in "head -c K".
        if (suffix.len == 0 or m == null) return error.Invalid;
        v = 1;
    }
    const mul = m orelse return error.Suffix;
    if (over) return error.Overflow;
    const r = std.math.mul(u128, v, mul) catch return error.Overflow;
    return std.math.cast(u64, r) orelse error.Overflow;
}

pub const Round = enum { ceil, floor };

/// `n` bytes with one unit letter, as `ls -h` prints: "999", "1.5K", "12M".
/// Below ten units one decimal is shown. Rounds up unless told otherwise.
pub fn human(buf: []u8, n: u128, si: bool) []const u8 {
    const base: u128 = if (si) 1000 else 1024;
    if (n < base) return std.fmt.bufPrint(buf, "{d}", .{n}) catch unreachable;
    var e: usize = 0;
    var div: u128 = 1;
    while (n / div >= base) {
        div *= base;
        e += 1;
    }
    const letters = if (si) " kMGTPEZYRQ" else " KMGTPEZYRQ";
    var tenths = std.math.divCeil(u128, n * 10, div) catch unreachable;
    if (tenths < 100) return std.fmt.bufPrint(buf, "{d}.{d}{c}", .{ tenths / 10, tenths % 10, letters[e] }) catch unreachable;
    tenths = std.math.divCeil(u128, n, div) catch unreachable;
    if (tenths >= base and e + 1 < letters.len) return std.fmt.bufPrint(buf, "1.0{c}", .{letters[e + 1]}) catch unreachable;
    return std.fmt.bufPrint(buf, "{d}{c}", .{ tenths, letters[e] }) catch unreachable;
}

test "suffixes" {
    const b = [_]struct { []const u8, u64 }{.{ "b", 512 }};
    try std.testing.expectEqual(5, try parse("5", &.{}));
    try std.testing.expectEqual(5120, try parse("5K", &.{}));
    try std.testing.expectEqual(5000, try parse("5kB", &.{}));
    try std.testing.expectEqual(5 << 20, try parse("5MiB", &.{}));
    try std.testing.expectEqual(1024, try parse("2b", &b));
    try std.testing.expectEqual(1024, try parse("K", &.{}));
    try std.testing.expectError(error.Suffix, parse("5x", &.{}));
    try std.testing.expectError(error.Invalid, parse("", &.{}));
    try std.testing.expectError(error.Invalid, parse("x", &.{}));
    try std.testing.expectError(error.Overflow, parse("99999999999999999999", &.{}));
    try std.testing.expectError(error.Overflow, parse("16E", &.{}));
}

test "human sizes match GNU ls -h" {
    var b: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1023", human(&b, 1023, false));
    try std.testing.expectEqualStrings("1.0K", human(&b, 1024, false));
    try std.testing.expectEqualStrings("1.1K", human(&b, 1025, false));
    try std.testing.expectEqualStrings("11K", human(&b, 10241, false));
    try std.testing.expectEqualStrings("1.0M", human(&b, 1048575, false));
    try std.testing.expectEqualStrings("5.0k", human(&b, 5000, true));
}
