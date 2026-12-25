//! RFC 3339 times, as renewal information has them, and Retry-After.

const std = @import("std");

fn digits(s: []const u8) ?u32 {
    var v: u32 = 0;
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return null;
        v = v * 10 + (c - '0');
    }
    return v;
}

/// Seconds since 1970, without the fraction. Null for anything RFC 3339 section 5.6 does not
/// allow.
pub fn parseRfc3339(s: []const u8) ?i64 {
    if (s.len < 20 or s.len > 64) return null;
    if (s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't') or s[13] != ':' or s[16] != ':') return null;
    const year = digits(s[0..4]) orelse return null;
    const month = digits(s[5..7]) orelse return null;
    const day = digits(s[8..10]) orelse return null;
    const hour = digits(s[11..13]) orelse return null;
    const minute = digits(s[14..16]) orelse return null;
    const second = digits(s[17..19]) orelse return null;
    const leap = year % 4 == 0 and (year % 100 != 0 or year % 400 == 0);
    const lengths = [12]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    if (month < 1 or month > 12 or day < 1 or day > lengths[month - 1]) return null;
    if (hour > 23 or minute > 59 or second > 60) return null; // 60: a leap second
    var rest = s[19..];
    if (rest[0] == '.') {
        var n: usize = 1;
        while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
        if (n == 1 or n == rest.len) return null;
        rest = rest[n..];
    }
    var offset: i64 = 0;
    if (rest.len == 6 and (rest[0] == '+' or rest[0] == '-') and rest[3] == ':') {
        const h = digits(rest[1..3]) orelse return null;
        const m = digits(rest[4..6]) orelse return null;
        if (h > 23 or m > 59) return null;
        offset = @as(i64, h * 3600 + m * 60) * @as(i64, if (rest[0] == '-') -1 else 1);
    } else if (rest.len != 1 or (rest[0] != 'Z' and rest[0] != 'z')) return null;
    return daysTo(year, month, day) * 86400 + hour * 3600 + minute * 60 + second - offset;
}

/// Days from 1970-01-01 to a day of the Gregorian calendar.
fn daysTo(year: u32, month: u32, day: u32) i64 {
    // Counting years from March puts the leap day last.
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const m: i64 = @mod(@as(i64, month) + 9, 12);
    return 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) + @divFloor(153 * m + 2, 5) + day - 1 - 719468;
}

/// Seconds to wait by a Retry-After field received at `now` (RFC 9110 section 10.2.3): a number,
/// or a date in the one form senders may use (section 5.6.7). Null for anything else.
pub fn parseRetryAfter(value: []const u8, now: i64) ?u64 {
    const s = std.mem.trim(u8, value, " \t");
    if (s.len == 0) return null;
    if (std.ascii.isDigit(s[0])) {
        for (s) |c| if (!std.ascii.isDigit(c)) return null;
        return std.fmt.parseInt(u64, s, 10) catch std.math.maxInt(u64);
    }
    // Sun, 06 Nov 1994 08:49:37 GMT
    if (s.len != 29 or !std.mem.eql(u8, s[3..5], ", ") or s[7] != ' ' or s[11] != ' ' or s[16] != ' ' or
        s[19] != ':' or s[22] != ':' or !std.mem.eql(u8, s[25..], " GMT")) return null;
    const names = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const month = for (0..12) |i| {
        if (std.mem.eql(u8, names[i * 3 ..][0..3], s[8..11])) break @as(u32, @intCast(i)) + 1;
    } else return null;
    const day = digits(s[5..7]) orelse return null;
    const year = digits(s[12..16]) orelse return null;
    const hour = digits(s[17..19]) orelse return null;
    const minute = digits(s[20..22]) orelse return null;
    const second = digits(s[23..25]) orelse return null;
    if (day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    const at = daysTo(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
    return if (at <= now) 0 else std.math.cast(u64, at -| now);
}

test parseRfc3339 {
    // RFC 3339 section 5.8's examples, seconds from Python.
    try std.testing.expectEqual(482196050, parseRfc3339("1985-04-12T23:20:50.52Z"));
    try std.testing.expectEqual(851042397, parseRfc3339("1996-12-19T16:39:57-08:00"));
    try std.testing.expectEqual(662688000, parseRfc3339("1990-12-31T23:59:60Z"));
    try std.testing.expectEqual(-1041337173, parseRfc3339("1937-01-01T12:00:27.87+00:20"));
    try std.testing.expectEqual(1709208000, parseRfc3339("2024-02-29T12:00:00z"));
    for ([_][]const u8{
        "",                          "2023-02-29T12:00:00Z",      "2024-13-01T00:00:00Z",  "2024-01-01 00:00:00Z",
        "2024-01-01T24:00:00Z",      "2024-01-01T00:00:00",       "2024-01-01T00:00:00.Z", "2024-01-01T00:00:00.5",
        "2024-01-01T00:00:00+0100x", "2024-01-01T00:00:00+24:00", "2024-00-01T00:00:00Z",  "2024-01-01T00:00:00ZZ",
        "+024-01-01T00:00:00Z",
    }) |s| try std.testing.expectEqual(null, parseRfc3339(s));
}

test parseRetryAfter {
    try std.testing.expectEqual(120, parseRetryAfter("120", 0)); // RFC 9110's examples
    try std.testing.expectEqual(60, parseRetryAfter("Fri, 31 Dec 1999 23:59:59 GMT", 946684799 - 60));
    try std.testing.expectEqual(0, parseRetryAfter("Sun, 06 Nov 1994 08:49:37 GMT", 784111777));
    try std.testing.expectEqual(1, parseRetryAfter(" Sun, 06 Nov 1994 08:49:37 GMT ", 784111776));
    try std.testing.expectEqual(std.math.maxInt(u64), parseRetryAfter("99999999999999999999999", 0));
    for ([_][]const u8{ "", "-1", "1.5", "1 s", "soon", "Sun, 06 Nov 1994 08:49:37 UTC", "Sun, 06 Nvo 1994 08:49:37 GMT", "Sun, 00 Nov 1994 08:49:37 GMT" }) |v|
        try std.testing.expectEqual(null, parseRetryAfter(v, 0));
}
