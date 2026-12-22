// Copyright (c) 2026 QUANTUM ENCODING LTD
//
// Licensed under the MIT License. See LICENSE file for details.

//! HTTP-date (RFC 9110 §5.6.7) and Retry-After (§10.2.3).

const std = @import("std");

const day_names = [_][]const u8{ "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" };
const day_names_long = [_][]const u8{ "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Seconds since the Unix epoch, or null when `text` is none of the three
/// forms a recipient must accept: IMF-fixdate, rfc850-date, asctime-date.
/// `now` resolves the two-digit year of an rfc850-date.
pub fn parse(text: []const u8, now: i64) ?i64 {
    if (text.len == 29 and std.mem.eql(u8, text[3..5], ", ")) {
        // Sun, 06 Nov 1994 08:49:37 GMT
        if (indexOf(&day_names, text[0..3]) == null) return null;
        if (text[7] != ' ' or text[11] != ' ' or text[16] != ' ' or !std.mem.eql(u8, text[25..], " GMT")) return null;
        return epoch(digits(text[12..16]), indexOf(&month_names, text[8..11]), digits(text[5..7]), text[17..25]);
    }
    if (std.mem.indexOf(u8, text, ", ")) |comma| {
        // Sunday, 06-Nov-94 08:49:37 GMT
        if (indexOf(&day_names_long, text[0..comma]) == null) return null;
        const rest = text[comma + 2 ..];
        if (rest.len != 22 or rest[2] != '-' or rest[6] != '-' or rest[9] != ' ' or !std.mem.eql(u8, rest[18..], " GMT")) return null;
        const yy = digits(rest[7..9]) orelse return null;
        const this_year = yearOf(now);
        // §5.6.7: a year that appears to be more than 50 years in the future
        // is the most recent past year with the same last two digits.
        var year = this_year - @mod(this_year, 100) + yy;
        if (year > this_year + 50) year -= 100;
        return epoch(year, indexOf(&month_names, rest[3..6]), digits(rest[0..2]), rest[10..18]);
    }
    if (text.len == 24) {
        // Sun Nov  6 08:49:37 1994
        if (indexOf(&day_names, text[0..3]) == null) return null;
        if (text[3] != ' ' or text[7] != ' ' or text[10] != ' ' or text[19] != ' ') return null;
        const day = digits(if (text[8] == ' ') text[9..10] else text[8..10]);
        return epoch(digits(text[20..24]), indexOf(&month_names, text[4..7]), day, text[11..19]);
    }
    return null;
}

/// Milliseconds to wait per a Retry-After value received at `now` (epoch
/// seconds): `delay-seconds` or an HTTP-date. A date in the past is 0; a
/// value of neither form is null.
pub fn parseRetryAfter(value: []const u8, now: i64) ?u64 {
    const text = std.mem.trim(u8, value, " \t");
    if (text.len == 0) return null;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else {
        const seconds = std.fmt.parseInt(u64, text, 10) catch return std.math.maxInt(u64);
        return seconds *| 1000;
    }
    const at = parse(text, now) orelse return null;
    return if (at <= now) 0 else @as(u64, @intCast(at - now)) * 1000;
}

fn indexOf(names: []const []const u8, name: []const u8) ?i64 {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
    return null;
}

fn digits(text: []const u8) ?i64 {
    var n: i64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

fn epoch(year_: ?i64, month0_: ?i64, day_: ?i64, time: []const u8) ?i64 {
    const year = year_ orelse return null;
    const month0 = month0_ orelse return null;
    const day = day_ orelse return null;
    if (time[2] != ':' or time[5] != ':') return null;
    const hour = digits(time[0..2]) orelse return null;
    const minute = digits(time[3..5]) orelse return null;
    const second = digits(time[6..8]) orelse return null;
    // second = 60 is a leap second in the §5.6.7 grammar.
    if (day < 1 or day > daysInMonth(year, month0) or hour > 23 or minute > 59 or second > 60) return null;
    return daysFromCivil(year, month0 + 1, day) * 86_400 + hour * 3600 + minute * 60 + second;
}

fn isLeap(year: i64) bool {
    return @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
}

fn daysInMonth(year: i64, month0: i64) i64 {
    const lengths = [_]i64{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
    return if (month0 == 1 and isLeap(year)) 29 else lengths[@intCast(month0)];
}

/// Days from 1970-01-01 in the proleptic Gregorian calendar.
fn daysFromCivil(year: i64, month: i64, day: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146_097 + doe - 719_468;
}

fn yearOf(seconds: i64) i64 {
    const days = @divFloor(seconds, 86_400);
    // The mean Gregorian year lands within a day of the boundary; correct it.
    var year = 1970 + @divFloor(days * 400, 146_097);
    if (daysFromCivil(year, 1, 1) > days) year -= 1;
    if (daysFromCivil(year + 1, 1, 1) <= days) year += 1;
    return year;
}

// ---------------------------------------------------------------------------
// Tests. Epoch values from BSD `date -u -j -f`, not from this file.
// ---------------------------------------------------------------------------

test "RFC 9110 §5.6.7: the three example dates name the same instant" {
    const now: i64 = 1_700_000_000;
    try std.testing.expectEqual(@as(?i64, 784_111_777), parse("Sun, 06 Nov 1994 08:49:37 GMT", now));
    try std.testing.expectEqual(@as(?i64, 784_111_777), parse("Sunday, 06-Nov-94 08:49:37 GMT", now));
    try std.testing.expectEqual(@as(?i64, 784_111_777), parse("Sun Nov  6 08:49:37 1994", now));
}

test "RFC 9110 §5.6.7: an rfc850 year over 50 years ahead is in the past century" {
    // From 2023, "72" is 2072 (49 ahead) and "74" is 1974 (2074 is 51 ahead).
    const now: i64 = 1_700_000_000;
    try std.testing.expectEqual(@as(?i64, 3_250_281_600), parse("Friday, 30-Dec-72 00:00:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, 126_230_400), parse("Tuesday, 01-Jan-74 00:00:00 GMT", now));
}

test "HTTP-date: calendar edges" {
    const now: i64 = 1_700_000_000;
    try std.testing.expectEqual(@as(?i64, 951_782_400), parse("Tue, 29 Feb 2000 00:00:00 GMT", now));
    try std.testing.expectEqual(@as(?i64, 946_684_799), parse("Fri, 31 Dec 1999 23:59:59 GMT", now));
    try std.testing.expectEqual(@as(?i64, 0), parse("Thu, 01 Jan 1970 00:00:00 GMT", now));
}

test "HTTP-date: anything else is refused" {
    const bad = [_][]const u8{
        "",                              "Sun, 06 Nov 1994 08:49:37 UTC", "Sun, 31 Feb 1994 08:49:37 GMT",
        "Sun, 06 nov 1994 08:49:37 GMT", "Sun, 06 Nov 1994 24:49:37 GMT", "Xxx, 06 Nov 1994 08:49:37 GMT",
        "Sun, 6 Nov 1994 08:49:37 GMT",  "Sunday, 06-Nov-1994 08:49:37 GMT", "Sun Nov 6 08:49:37 1994",
        "Sun, 29 Feb 1900 08:49:37 GMT", "1994-11-06T08:49:37Z",          "Sun, +6 Nov 1994 08:49:37 GMT",
    };
    for (bad) |text| try std.testing.expectEqual(@as(?i64, null), parse(text, 0));
}

test "RFC 9110 §10.2.3: both Retry-After examples" {
    try std.testing.expectEqual(@as(?u64, 120_000), parseRetryAfter("120", 0));
    try std.testing.expectEqual(@as(?u64, 60_000), parseRetryAfter("Fri, 31 Dec 1999 23:59:59 GMT", 946_684_739));
    try std.testing.expectEqual(@as(?u64, 0), parseRetryAfter("Fri, 31 Dec 1999 23:59:59 GMT", 1_700_000_000));
}

test "Retry-After: hostile values neither overflow nor parse as something else" {
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseRetryAfter("99999999999999999999999999", 0));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseRetryAfter("18446744073709551615", 0));
    for ([_][]const u8{ "", "-1", "1.5", "+3", "soon", "12 34", "0x10" }) |text|
        try std.testing.expectEqual(@as(?u64, null), parseRetryAfter(text, 0));
}
