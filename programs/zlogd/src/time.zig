//! UTC times as text: RFC 3339 as RFC 5424 narrows it, and the forms people type.
const std = @import("std");

pub const ns_per_s = std.time.ns_per_s;

/// Days since 1970-01-01 of a proleptic Gregorian date.
fn daysFromCivil(year: i64, month: u32, day: u32) i64 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, month) + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub const Civil = struct { year: i64, month: u32, day: u32, hour: u32, minute: u32, second: u32, ns: u32 };

pub fn civil(realtime: i64) Civil {
    const secs = @divFloor(realtime, ns_per_s);
    const days = @divFloor(secs, 86400);
    const sod: u32 = @intCast(secs - days * 86400);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month: u32 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = yoe + era * 400 + @intFromBool(month <= 2),
        .month = month,
        .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1),
        .hour = sod / 3600,
        .minute = sod / 60 % 60,
        .second = sod % 60,
        .ns = @intCast(@mod(realtime, ns_per_s)),
    };
}

pub const Precision = enum { seconds, micros, nanos };

/// `2003-10-11T22:14:15.003000Z`. An i64 of nanoseconds only reaches the years 1677 to 2262, so
/// the length is fixed.
pub fn format(buf: *[30]u8, realtime: i64, precision: Precision) []const u8 {
    const c = civil(realtime);
    buf[0..20].* = "0000-00-00T00:00:00Z".*;
    digits(buf[0..4], @intCast(c.year));
    digits(buf[5..7], c.month);
    digits(buf[8..10], c.day);
    digits(buf[11..13], c.hour);
    digits(buf[14..16], c.minute);
    digits(buf[17..19], c.second);
    const end: usize = switch (precision) {
        .seconds => return buf[0..20],
        .micros => 26,
        .nanos => 29,
    };
    buf[19] = '.';
    digits(buf[20..end], if (precision == .micros) c.ns / 1000 else c.ns);
    buf[end] = 'Z';
    return buf[0 .. end + 1];
}

/// `n` in decimal, filling `out` from the right with zeros in front.
fn digits(out: []u8, n: u32) void {
    var rest = n;
    var i = out.len;
    while (i > 0) {
        i -= 1;
        out[i] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
    }
}

pub const Error = error{InvalidTime};

const Cursor = struct {
    s: []const u8,
    fn digits(c: *Cursor, comptime n: usize) Error!u32 {
        if (c.s.len < n) return error.InvalidTime;
        var v: u32 = 0;
        for (c.s[0..n]) |d| {
            if (d < '0' or d > '9') return error.InvalidTime;
            v = v * 10 + (d - '0');
        }
        c.s = c.s[n..];
        return v;
    }
    fn eat(c: *Cursor, ch: u8) Error!void {
        if (c.s.len == 0 or c.s[0] != ch) return error.InvalidTime;
        c.s = c.s[1..];
    }
    fn date(c: *Cursor) Error!i64 {
        const y = try c.digits(4);
        try c.eat('-');
        const m = try c.digits(2);
        try c.eat('-');
        const d = try c.digits(2);
        if (m < 1 or m > 12 or d < 1) return error.InvalidTime;
        const leap = y % 4 == 0 and (y % 100 != 0 or y % 400 == 0);
        const lengths = [12]u8{ 31, if (leap) 29 else 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
        if (d > lengths[m - 1]) return error.InvalidTime;
        return daysFromCivil(y, m, d);
    }
    fn hourMinute(c: *Cursor) Error!i64 {
        const h = try c.digits(2);
        try c.eat(':');
        const m = try c.digits(2);
        if (h > 23 or m > 59) return error.InvalidTime;
        return h * 3600 + m * 60;
    }
    fn seconds(c: *Cursor) Error!i64 {
        try c.eat(':');
        const s = try c.digits(2);
        if (s > 59) return error.InvalidTime; // RFC 5424: leap seconds MUST NOT be used
        return s;
    }
    /// 1 to 6 digits after a dot, if there is one.
    fn fraction(c: *Cursor) Error!i64 {
        if (c.s.len == 0 or c.s[0] != '.') return 0;
        c.s = c.s[1..];
        var scale: i64 = 100_000_000;
        var ns: i64 = 0;
        var n: usize = 0;
        while (c.s.len > 0 and c.s[0] >= '0' and c.s[0] <= '9') : (n += 1) {
            if (n == 6) return error.InvalidTime;
            ns += (c.s[0] - '0') * scale;
            scale = @divExact(scale, 10);
            c.s = c.s[1..];
        }
        if (n == 0) return error.InvalidTime;
        return ns;
    }
    /// `Z` or `+hh:mm`; seconds east of UTC.
    fn offset(c: *Cursor) Error!i64 {
        if (c.s.len == 0) return error.InvalidTime;
        const sign: i64 = switch (c.s[0]) {
            'Z' => {
                c.s = c.s[1..];
                return 0;
            },
            '+' => 1,
            '-' => -1,
            else => return error.InvalidTime,
        };
        c.s = c.s[1..];
        return sign * try c.hourMinute();
    }
};

fn combine(secs: i64, ns: i64) Error!i64 {
    const whole = std.math.mul(i64, secs, ns_per_s) catch return error.InvalidTime;
    return std.math.add(i64, whole, ns) catch return error.InvalidTime;
}

/// A TIMESTAMP of RFC 5424 §6.2.3, all of `s`.
pub fn parse5424(s: []const u8) Error!i64 {
    var c: Cursor = .{ .s = s };
    var secs = try c.date() * 86400;
    try c.eat('T');
    secs += try c.hourMinute();
    secs += try c.seconds();
    const ns = try c.fraction();
    secs -= try c.offset();
    if (c.s.len != 0) return error.InvalidTime;
    return combine(secs, ns);
}

/// What `zlog --since` takes: an RFC 5424 timestamp; `YYYY-MM-DD` with an optional ` hh:mm` or
/// ` hh:mm:ss`, in UTC; `now`; or an age such as `90s`, `15m`, `2h`, `3d`.
pub fn parseUser(s: []const u8, now: i64) Error!i64 {
    if (std.mem.eql(u8, s, "now")) return now;
    if (s.len >= 2 and s.len <= 10) if (std.mem.findScalar(u8, "smhd", s[s.len - 1])) |unit| {
        for (s[0 .. s.len - 1]) |ch| if (ch < '0' or ch > '9') return error.InvalidTime;
        const n = std.fmt.parseInt(i64, s[0 .. s.len - 1], 10) catch return error.InvalidTime;
        const secs = n * ([_]i64{ 1, 60, 3600, 86400 })[unit];
        const ns = std.math.mul(i64, secs, ns_per_s) catch return error.InvalidTime;
        return std.math.sub(i64, now, ns) catch return error.InvalidTime;
    };
    if (parse5424(s)) |t| return t else |_| {}
    var c: Cursor = .{ .s = s };
    var secs = try c.date() * 86400;
    if (c.s.len > 0) {
        try c.eat(' ');
        secs += try c.hourMinute();
        if (c.s.len > 0) secs += try c.seconds();
    }
    if (c.s.len != 0) return error.InvalidTime;
    return combine(secs, 0);
}
