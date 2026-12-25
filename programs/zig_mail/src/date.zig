//! Dates: RFC 5322 section 3.3 with the obsolete forms of section 4.3.

const std = @import("std");
const text = @import("text.zig");
const Lexer = @import("header.zig").Lexer;

pub const Error = error{BadDate};

pub const Date = struct {
    /// Seconds since 1970-01-01T00:00:00Z.
    unix: i64,
    /// East of UTC. The zone "-0000" and unknown names read as 0.
    offset_minutes: i16 = 0,

    /// `Thu, 13 Feb 1969 23:32:54 -0330`. Asserts that the year, in the zone, is from 1900 to 9999.
    pub fn format(d: Date, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const local = d.unix + @as(i64, d.offset_minutes) * 60;
        const days = @divFloor(local, 86400);
        const s: u32 = @intCast(@mod(local, 86400));
        const c = civil(days);
        std.debug.assert(c.year >= 1900 and c.year <= 9999);
        const off = @abs(d.offset_minutes);
        try w.print("{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} {c}{d:0>2}{d:0>2}", .{
            day_names[@intCast(@mod(days + 4, 7))], c.day,
            month_names[c.month - 1],               @as(u32, @intCast(c.year)),
            s / 3600,                               s / 60 % 60,
            s % 60,                                 @as(u8, if (d.offset_minutes < 0) '-' else '+'),
            off / 60,                               off % 60,
        });
    }

    /// Whether `format` can write it.
    pub fn writable(d: Date) bool {
        return d.unix >= -2208902400 and d.unix <= 253402214400 and @abs(d.offset_minutes) < 24 * 60; // a day's margin at both ends
    }
};

const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// An unfolded or folded field value. A day of the week is read and not compared with the date.
pub fn parse(value: []const u8) Error!Date {
    return parseIn(value) catch error.BadDate;
}

fn parseIn(value: []const u8) error{Syntax}!Date {
    var buf: [512]u8 = undefined;
    if (value.len > buf.len) return error.Syntax;
    // Folds are white space here, so they need not be taken out.
    for (value, 0..) |c, i| buf[i] = if (c == '\r' or c == '\n') ' ' else c;
    var l: Lexer = .{ .s = buf[0..value.len] };
    try l.skip();
    if (l.peek()) |c| if (std.ascii.isAlphabetic(c)) {
        _ = try index(&day_names, try l.run(std.ascii.isAlphabetic));
        try l.skip();
        if (!l.take(',')) return error.Syntax;
        try l.skip();
    };
    const day = (try number(&l, 1, 2)).value;
    try l.skip();
    const month: u8 = @intCast(1 + try index(&month_names, try l.run(std.ascii.isAlphabetic)));
    try l.skip();
    const y = try number(&l, 2, 4);
    const year: u32 = switch (y.digits) {
        2 => if (y.value < 50) 2000 + y.value else 1900 + y.value,
        3 => 1900 + y.value,
        else => y.value,
    };
    if (year < 1900 or day == 0 or day > monthDays(year, month)) return error.Syntax;
    try l.skip();
    const hour = (try number(&l, 1, 2)).value;
    try l.skip();
    if (!l.take(':')) return error.Syntax;
    try l.skip();
    const minute = (try number(&l, 2, 2)).value;
    try l.skip();
    var second: u32 = 0;
    if (l.take(':')) {
        try l.skip();
        second = (try number(&l, 2, 2)).value;
        try l.skip();
    }
    if (hour > 23 or minute > 59 or second > 60) return error.Syntax;
    const offset = try zone(&l);
    try l.skip();
    if (l.peek() != null) return error.Syntax;
    const local = daysFrom(year, month, day) * 86400 + hour * 3600 + minute * 60 + second;
    return .{ .unix = local - @as(i64, offset) * 60, .offset_minutes = offset };
}

fn zone(l: *Lexer) error{Syntax}!i16 {
    const c = l.peek() orelse return 0; // no zone at all is common in old mail
    if (c == '+' or c == '-') {
        l.i += 1;
        const n = (try number(l, 4, 4)).value;
        if (n % 100 > 59 or n / 100 > 23) return error.Syntax;
        const m: i16 = @intCast(n / 100 * 60 + n % 100);
        return if (c == '-') -m else m;
    }
    const name = try l.run(std.ascii.isAlphabetic);
    // Section 4.3: the American names; everything else says nothing.
    const known = [_]struct { []const u8, i16 }{
        .{ "EDT", -4 }, .{ "EST", -5 }, .{ "CDT", -5 }, .{ "CST", -6 },
        .{ "MDT", -6 }, .{ "MST", -7 }, .{ "PDT", -7 }, .{ "PST", -8 },
    };
    for (known) |k| if (std.ascii.eqlIgnoreCase(name, k[0])) return k[1] * 60;
    return 0;
}

fn index(names: []const []const u8, word: []const u8) error{Syntax}!usize {
    for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, word)) return i;
    return error.Syntax;
}

fn number(l: *Lexer, min: usize, max: usize) error{Syntax}!struct { value: u32, digits: usize } {
    const s = try l.run(std.ascii.isDigit);
    if (s.len < min or s.len > max) return error.Syntax;
    var v: u32 = 0;
    for (s) |c| v = v * 10 + (c - '0');
    return .{ .value = v, .digits = s.len };
}

fn monthDays(year: u32, month: u8) u32 {
    return switch (month) {
        2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1970-01-01, by eras of 400 years that begin on a 1 March.
fn daysFrom(year: u32, month: u8, day: u32) i64 {
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * @as(i64, if (month > 2) month - 3 else month + 9) + 2, 5) + day - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

fn civil(days: i64) struct { year: i64, month: u8, day: u8 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = yoe + era * 400 + @intFromBool(month <= 2),
        .month = month,
        .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1),
    };
}

test "dates" {
    const t = std.testing;
    // Unix times from GNU date 9.1, `date -d ... +%s`.
    const cases = [_]struct { []const u8, i64, i16 }{
        .{ "Fri, 21 Nov 1997 09:55:06 -0600", 880127706, -360 },
        .{ "Thu, 13 Feb 1969 23:32:54 -0330", -27723426, -210 },
        .{ "Thu,\r\n  13\r\n Feb\r\n 1969\r\n 23:32\r\n -0330 (Newfoundland Time)", -27723480, -210 },
        .{ "21 Nov 97 09:55:06 GMT", 880106106, 0 },
        .{ "Fri, 21 Nov 1997 09(comment):   55  :  06 -0600", 880127706, -360 },
        .{ "29 Feb 2000 00:00:00 +0000", 951782400, 0 },
        .{ "1 Jan 100 00:00 PST", 946713600, -480 },
        .{ "31 Dec 9999 23:59:59 +0000", 253402300799, 0 },
        .{ "1 Jan 49 00:00:00 +0000", 2493072000, 0 },
        .{ "1 Jan 50 00:00:00 +0000", -631152000, 0 },
    };
    for (cases) |c| {
        const d = try parse(c[0]);
        try t.expectEqual(c[1], d.unix);
        try t.expectEqual(c[2], d.offset_minutes);
    }
    for ([_][]const u8{
        "",                         "Fri",                     "Xyz, 1 Jan 2000 00:00:00 +0000", "32 Jan 2000 00:00:00 +0000",
        "29 Feb 1900 00:00 +0000",  "0 Jan 2000 00:00 +0000",  "1 Jan 2000 24:00 +0000",         "1 Jan 2000 00:60 +0000",
        "1 Jan 2000 00:00 +0060",   "1 Jan 2000 00:00 +00000", "1 Jan 12000 00:00 +0000",        "1 Jan 1899 00:00 +0000",
        "1 Jan 2000 00:00 +0000 x", "1 Jan 2000 (00:00 +0000", "1 Jan 2000 0:0 +0000",           "1 Jan 2000",
    }) |bad| try t.expectError(error.BadDate, parse(bad));

    var prng = std.Random.DefaultPrng.init(2);
    for (0..2000) |_| {
        const d: Date = .{
            .unix = prng.random().intRangeAtMost(i64, -2208902400, 253402214400),
            .offset_minutes = prng.random().intRangeAtMost(i16, -1439, 1439),
        };
        try t.expect(d.writable());
        var buf: [40]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try d.format(&w);
        try t.expectEqual(d, try parse(w.buffered()));
    }
}
