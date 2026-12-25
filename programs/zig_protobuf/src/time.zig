//! Timestamp and Duration as JSON has them: RFC 3339 and "1.5s".

const std = @import("std");

pub const Parts = struct { seconds: i64, nanos: i32 };

/// 0001-01-01T00:00:00Z and 9999-12-31T23:59:59Z.
const first_second = -62135596800;
const last_second = 253402300799;
const max_duration = 315576000000;

const day = 86400;

/// Proleptic Gregorian, days from 1970-01-01; after Howard Hinnant's "days_from_civil".
fn daysFromCivil(year: i64, month: i64, d: i64) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divTrunc(153 * (month + @as(i64, if (month > 2) -3 else 9)) + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

fn civilFromDays(days: i64) struct { year: u32, month: u32, day: u32 } {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const month = if (mp < 10) mp + 3 else mp - 9;
    return .{
        .year = @intCast(yoe + era * 400 + @intFromBool(month <= 2)),
        .month = @intCast(month),
        .day = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1),
    };
}

fn printNanos(w: *std.Io.Writer, nanos: u32) std.Io.Writer.Error!void {
    if (nanos == 0) return;
    if (nanos % 1_000_000 == 0) return w.print(".{d:0>3}", .{nanos / 1_000_000});
    if (nanos % 1_000 == 0) return w.print(".{d:0>6}", .{nanos / 1_000});
    return w.print(".{d:0>9}", .{nanos});
}

/// Null when it is out of range.
pub fn printTimestamp(buf: *[40]u8, seconds: i64, nanos: i32) ?[]const u8 {
    if (seconds < first_second or seconds > last_second or nanos < 0 or nanos > 999_999_999) return null;
    const c = civilFromDays(@divFloor(seconds, day));
    const s: u32 = @intCast(@mod(seconds, day));
    var w: std.Io.Writer = .fixed(buf);
    w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{ c.year, c.month, c.day, s / 3600, s / 60 % 60, s % 60 }) catch return null;
    printNanos(&w, @intCast(nanos)) catch return null;
    w.writeByte('Z') catch return null;
    return w.buffered();
}

pub fn printDuration(buf: *[40]u8, seconds: i64, nanos: i32) ?[]const u8 {
    if (seconds < -max_duration or seconds > max_duration or nanos < -999_999_999 or nanos > 999_999_999) return null;
    if ((seconds > 0 and nanos < 0) or (seconds < 0 and nanos > 0)) return null;
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s}{d}", .{ if (seconds < 0 or nanos < 0) "-" else "", @abs(seconds) }) catch return null;
    printNanos(&w, @abs(nanos)) catch return null;
    w.writeByte('s') catch return null;
    return w.buffered();
}

/// Up to nine digits after a point; `at` is moved past them.
fn fraction(s: []const u8, at: *usize) ?i32 {
    if (at.* >= s.len or s[at.*] != '.') return 0;
    at.* += 1;
    var n: i32 = 0;
    var count: usize = 0;
    while (at.* < s.len and std.ascii.isDigit(s[at.*])) : (at.* += 1) {
        if (count == 9) return null;
        n = n * 10 + (s[at.*] - '0');
        count += 1;
    }
    if (count == 0) return null;
    while (count < 9) : (count += 1) n *= 10;
    return n;
}

fn two(s: []const u8, at: usize, max: i64) ?i64 {
    if (!std.ascii.isDigit(s[at]) or !std.ascii.isDigit(s[at + 1])) return null;
    const v = @as(i64, s[at] - '0') * 10 + (s[at + 1] - '0');
    return if (v > max) null else v;
}

pub fn parseTimestamp(s: []const u8) ?Parts {
    // 2006-01-02T15:04:05 and a zone.
    if (s.len < 20 or s[4] != '-' or s[7] != '-' or s[10] != 'T' or s[13] != ':' or s[16] != ':') return null;
    const year = (two(s, 0, 99) orelse return null) * 100 + (two(s, 2, 99) orelse return null);
    const month = two(s, 5, 12) orelse return null;
    if (year == 0 or month == 0) return null;
    const leap = @mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0);
    const days: i64 = switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
    const d = two(s, 8, days) orelse return null;
    if (d == 0) return null;
    const hour = two(s, 11, 23) orelse return null;
    const minute = two(s, 14, 59) orelse return null;
    const second = two(s, 17, 59) orelse return null;
    var at: usize = 19;
    const nanos = fraction(s, &at) orelse return null;
    var seconds = daysFromCivil(year, month, d) * day + hour * 3600 + minute * 60 + second;
    const zone = s[at..];
    if (zone.len == 6 and (zone[0] == '+' or zone[0] == '-') and zone[3] == ':') {
        const offset = (two(zone, 1, 23) orelse return null) * 3600 + (two(zone, 4, 59) orelse return null) * 60;
        seconds += if (zone[0] == '+') -offset else offset;
    } else if (!std.mem.eql(u8, zone, "Z")) return null;
    if (seconds < first_second or seconds > last_second) return null;
    return .{ .seconds = seconds, .nanos = nanos };
}

pub fn parseDuration(s: []const u8) ?Parts {
    var at: usize = 0;
    const negative = s.len > 0 and s[0] == '-';
    if (negative) at = 1;
    const start = at;
    var seconds: i64 = 0;
    while (at < s.len and std.ascii.isDigit(s[at])) : (at += 1) {
        seconds = seconds * 10 + (s[at] - '0');
        if (seconds > max_duration) return null;
    }
    if (at == start) return null;
    const nanos = fraction(s, &at) orelse return null;
    if (!std.mem.eql(u8, s[at..], "s")) return null;
    return if (negative) .{ .seconds = -seconds, .nanos = -nanos } else .{ .seconds = seconds, .nanos = nanos };
}
