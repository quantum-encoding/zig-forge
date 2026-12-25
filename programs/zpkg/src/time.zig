//! TUF date-times ("1985-10-21T01:21:00Z") and seconds since 1970.

const std = @import("std");

/// Null unless `s` has exactly the form the specification gives and names a real instant.
/// Fractions of a second, offsets and leap seconds are not that form.
pub fn parse(s: []const u8) ?i64 {
    if (s.len != 20) return null;
    const pattern = "0000-00-00T00:00:00Z";
    for (s, pattern) |c, p| {
        if (p == '0') {
            if (!std.ascii.isDigit(c)) return null;
        } else if (c != p) return null;
    }
    const year = num(s[0..4]);
    const month = num(s[5..7]);
    const day = num(s[8..10]);
    const hour = num(s[11..13]);
    const minute = num(s[14..16]);
    const second = num(s[17..19]);
    if (year < 1970 or month < 1 or month > 12 or hour > 23 or minute > 59 or second > 59) return null;
    if (day < 1 or day > daysIn(year, month)) return null;
    return daysFromCivil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
}

pub fn format(t: i64) [20]u8 {
    const secs: u64 = @intCast(std.math.clamp(t, 0, 253402300799)); // year 9999
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    var out: [20]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,                     md.month.numeric(),            @as(u32, md.day_index) + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    }) catch unreachable;
    return out;
}

fn num(s: []const u8) i64 {
    var n: i64 = 0;
    for (s) |c| n = n * 10 + (c - '0');
    return n;
}

fn leap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

fn daysIn(y: i64, m: i64) i64 {
    return switch (m) {
        2 => if (leap(y)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

fn daysFromCivil(y: i64, m: i64, d: i64) i64 {
    var days: i64 = 365 * (y - 1970) + @divFloor(y - 1969, 4) - @divFloor(y - 1901, 100) + @divFloor(y - 1601, 400);
    var i: i64 = 1;
    while (i < m) : (i += 1) days += daysIn(y, i);
    return days + d - 1;
}
