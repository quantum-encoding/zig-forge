//! The date and time strings of form controls (HTML §2.3.5) and the numbers they stand for.

const std = @import("std");

pub const Kind = enum { date, month, week, time, @"datetime-local" };

const day_ms = 86_400_000;
/// The last moment a `Date` can hold.
const last_ms = 8_640_000_000_000_000;
/// Monday of the first week of 1970.
pub const week_base = -3 * day_ms;

/// Days from 1 January 1970 to a day of the Gregorian calendar.
fn daysOf(y_in: i64, m: i64, d: i64) i64 {
    // Years begin in March here, which puts the leap day at the end.
    const y = if (m <= 2) y_in - 1 else y_in;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (m + (if (m > 2) @as(i64, -3) else 9)) + 2, 5) + d - 1;
    return era * 146_097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719_468;
}

const Day = struct { y: i64, m: i64, d: i64 };

fn dayOf(days: i64) Day {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const m = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @intFromBool(m <= 2), .m = m, .d = doy - @divFloor(153 * mp + 2, 5) + 1 };
}

/// The Monday that week 1 of a year begins with: that of the week with 4 January.
fn firstMonday(y: i64) i64 {
    const d = daysOf(y, 1, 4);
    return d - @mod(d + 3, 7);
}

const Reader = struct {
    s: []const u8,

    fn number(r: *Reader, digits: usize) ?i64 {
        if (r.s.len < digits) return null;
        for (r.s[0..digits]) |c| if (!std.ascii.isDigit(c)) return null;
        defer r.s = r.s[digits..];
        return std.fmt.parseInt(i64, r.s[0..digits], 10) catch null;
    }

    fn year(r: *Reader) ?i64 {
        var n: usize = 0;
        while (n < r.s.len and std.ascii.isDigit(r.s[n])) n += 1;
        if (n < 4 or n > 9) return null;
        const y = r.number(n) orelse return null;
        // The last year a `Date` can be in.
        return if (y > 0 and y <= 275_760) y else null;
    }

    fn mark(r: *Reader, c: u8) ?void {
        if (r.s.len == 0 or r.s[0] != c) return null;
        r.s = r.s[1..];
    }

    fn month(r: *Reader) ?Day {
        const y = r.year() orelse return null;
        r.mark('-') orelse return null;
        const m = r.number(2) orelse return null;
        return if (m >= 1 and m <= 12) .{ .y = y, .m = m, .d = 1 } else null;
    }

    fn date(r: *Reader) ?i64 {
        var d = r.month() orelse return null;
        r.mark('-') orelse return null;
        d.d = r.number(2) orelse return null;
        const next = if (d.m == 12) daysOf(d.y + 1, 1, 1) else daysOf(d.y, d.m + 1, 1);
        const days = daysOf(d.y, d.m, d.d);
        return if (d.d >= 1 and days < next) days * day_ms else null;
    }

    fn time(r: *Reader) ?i64 {
        const h = r.number(2) orelse return null;
        r.mark(':') orelse return null;
        const m = r.number(2) orelse return null;
        if (h > 23 or m > 59) return null;
        var ms = (h * 60 + m) * 60_000;
        if (r.s.len == 0) return ms;
        r.mark(':') orelse return null;
        const s = r.number(2) orelse return null;
        if (s > 59) return null;
        ms += s * 1000;
        if (r.s.len == 0) return ms;
        r.mark('.') orelse return null;
        const n = r.s.len;
        if (n < 1 or n > 3) return null;
        const part = r.number(n) orelse return null;
        return ms + part * ([_]i64{ 100, 10, 1 })[n - 1];
    }
};

/// What a valid string counts as: months since 1970 for a month, else milliseconds.
pub fn parse(k: Kind, s: []const u8) ?f64 {
    var r: Reader = .{ .s = s };
    const x: i64 = switch (k) {
        .date => r.date() orelse return null,
        .month => blk: {
            const m = r.month() orelse return null;
            if (daysOf(m.y, m.m, 1) * day_ms > last_ms) return null;
            break :blk (m.y - 1970) * 12 + m.m - 1;
        },
        .week => blk: {
            const y = r.year() orelse return null;
            r.mark('-') orelse return null;
            r.mark('W') orelse return null;
            const n = r.number(2) orelse return null;
            const from = firstMonday(y) + (n - 1) * 7;
            if (n < 1 or from >= firstMonday(y + 1)) return null;
            break :blk from * day_ms;
        },
        .time => r.time() orelse return null,
        .@"datetime-local" => blk: {
            const d = r.date() orelse return null;
            r.mark('T') orelse r.mark(' ') orelse return null;
            break :blk d + (r.time() orelse return null);
        },
    };
    if (r.s.len > 0 or x > last_ms) return null;
    return @floatFromInt(x);
}

/// The moment a month begins.
pub fn startOf(months: f64) f64 {
    const n: i64 = @trunc(months);
    return @floatFromInt(daysOf(1970 + @divFloor(n, 12), @mod(n, 12) + 1, 1) * day_ms);
}

pub fn monthOf(ms: f64) f64 {
    const n: i64 = @trunc(@floor(ms / day_ms));
    const d = dayOf(n);
    return @floatFromInt((d.y - 1970) * 12 + d.m - 1);
}

/// The string for a number, the shortest there is. Null when no string of the kind can say it.
pub fn write(buf: *[40]u8, k: Kind, x: f64) ?[]const u8 {
    if (!std.math.isFinite(x) or @abs(x) > last_ms) return null;
    if (k == .month and @abs(x) > 12 * 300_000) return null;
    const n: i64 = @trunc(@floor(x));
    const days = if (k == .month) daysOf(1970 + @divFloor(n, 12), @mod(n, 12) + 1, 1) else if (k == .time) 0 else @divFloor(n, day_ms);
    const d = dayOf(days);
    if (d.y < 1) return null;
    var w: std.Io.Writer = .fixed(buf);
    put(&w, k, d, days, n) catch return null;
    return w.buffered();
}

fn put(w: *std.Io.Writer, k: Kind, d: Day, days: i64, n: i64) std.Io.Writer.Error!void {
    const two = struct {
        fn of(x: i64) u64 {
            return @intCast(x);
        }
    }.of;
    switch (k) {
        .week => {
            // A week belongs to the year its Thursday is in.
            const y = dayOf(days - @mod(days + 3, 7) + 3).y;
            return w.print("{d:0>4}-W{d:0>2}", .{ two(y), two(@divFloor(days - firstMonday(y), 7) + 1) });
        },
        .month => return w.print("{d:0>4}-{d:0>2}", .{ two(d.y), two(d.m) }),
        .date, .@"datetime-local" => try w.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ two(d.y), two(d.m), two(d.d) }),
        .time => {},
    }
    if (k == .date) return;
    if (k == .@"datetime-local") try w.writeByte('T');
    const ms = @mod(n, day_ms);
    try w.print("{d:0>2}:{d:0>2}", .{ two(@divFloor(ms, 3_600_000)), two(@mod(@divFloor(ms, 60_000), 60)) });
    const s = @mod(@divFloor(ms, 1000), 60);
    const part = @mod(ms, 1000);
    if (s == 0 and part == 0) return;
    try w.print(":{d:0>2}", .{two(s)});
    if (part == 0) return;
    if (@mod(part, 100) == 0) return w.print(".{d}", .{two(@divFloor(part, 100))});
    if (@mod(part, 10) == 0) return w.print(".{d:0>2}", .{two(@divFloor(part, 10))});
    return w.print(".{d:0>3}", .{two(part)});
}

test "days, months, weeks and times as numbers and back" {
    // The numbers are those of CPython's `datetime` and `date.isocalendar`.
    const cases = .{
        .{ Kind.date, "1970-01-01", 0 },                          .{ Kind.date, "2019-12-10", 1_575_936_000_000 },
        .{ Kind.date, "2016-02-29", 1_456_704_000_000 },          .{ Kind.date, "0001-01-01", -62_135_596_800_000 },
        .{ Kind.month, "2019-12", 599 },                          .{ Kind.week, "1970-W01", -259_200_000 },
        .{ Kind.week, "2018-W52", 1_545_609_600_000 },            .{ Kind.week, "2020-W53", 1_609_113_600_000 },
        .{ Kind.time, "23:59:59.5", 86_399_500 },                 .{ Kind.time, "00:00", 0 },
        .{ Kind.@"datetime-local", "2019-12-10T00:00:01.05", 1_575_936_001_050 },
    };
    inline for (cases) |c| {
        var buf: [40]u8 = undefined;
        try std.testing.expectEqual(@as(?f64, c[2]), parse(c[0], c[1]));
        try std.testing.expectEqualStrings(c[1], write(&buf, c[0], c[2]).?);
    }
    for ([_][]const u8{ "2019-02-29", "2019-13-01", "219-01-01", "0000-01-01", "2019-1-01", "2019-01-00", "2019-01-01 ", "275760-09-14", "" }) |s| try std.testing.expectEqual(null, parse(.date, s));
    for ([_][]const u8{ "2019-W53", "2019-W00", "2019-w01" }) |s| try std.testing.expectEqual(null, parse(.week, s));
    for ([_][]const u8{ "24:00", "00:60", "00:00:60", "00:00:00.", "00:00:00.1234" }) |s| try std.testing.expectEqual(null, parse(.time, s));
}
