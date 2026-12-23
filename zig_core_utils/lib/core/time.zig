//! Calendar arithmetic, time zones and strftime, without libc.
//!
//! Zones come from TZ or /etc/localtime: a TZif file (RFC 8536) under TZDIR or
//! /usr/share/zoneinfo, or a POSIX rule such as "EST5EDT,M3.2.0,M11.1.0".
//! Leap-second ("right/") zones are read as if they had no leap seconds.

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");
const input = @import("input.zig");

pub const Date = struct { year: i64, month: u8, day: u8 };

/// Days from 1970-01-01 in the proleptic Gregorian calendar.
pub fn daysFromCivil(y0: i64, m: u8, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = @mod(@as(i64, m) + 9, 12);
    const doy = @divTrunc(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divTrunc(yoe, 4) - @divTrunc(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

pub fn civilFromDays(z0: i64) Date {
    const zz = z0 + 719468;
    const era = @divFloor(zz, 146097);
    const doe = zz - era * 146097;
    const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36524) - @divTrunc(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
    const mp = @divTrunc(5 * doy + 2, 153);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = yoe + era * 400 + @as(i64, if (m <= 2) 1 else 0),
        .month = m,
        .day = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1),
    };
}

pub fn isLeap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

pub fn daysInMonth(y: i64, m: u8) u8 {
    return switch (m) {
        2 => if (isLeap(y)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// A moment broken into calendar fields in some zone.
pub const Tm = struct {
    year: i64,
    month: u8,
    day: u8,
    hour: u8,
    min: u8,
    sec: u8,
    nsec: u32,
    /// Sunday is 0.
    wday: u8,
    /// January 1st is 0.
    yday: u16,
    /// Seconds east of UTC.
    off: i32,
    dst: bool,
    abbr: []const u8,
    /// The moment itself, in seconds since 1970 UTC.
    unix: i64,
};

pub const Local = struct { off: i32, dst: bool, abbr: []const u8 };

/// One end of a POSIX daylight rule.
const Rule = struct {
    kind: enum { julian, zero, week } = .week,
    a: u16 = 0,
    week: u8 = 0,
    day: u8 = 0,
    time: i32 = 7200,

    /// Seconds from the start of the year, in local time before the change.
    fn at(r: Rule, year: i64) i64 {
        const jan1 = daysFromCivil(year, 1, 1);
        const d: i64 = switch (r.kind) {
            .julian => @as(i64, r.a) - 1 + @as(i64, if (isLeap(year) and r.a >= 60) 1 else 0),
            .zero => r.a,
            .week => blk: {
                const first = daysFromCivil(year, @intCast(r.a), 1);
                const w = @mod(first + 4, 7);
                var day = @mod(@as(i64, r.day) - w, 7) + (@as(i64, r.week) - 1) * 7;
                const len = daysInMonth(year, @intCast(r.a));
                while (day >= len) day -= 7;
                break :blk first + day - jan1;
            },
        };
        return d * 86400 + r.time;
    }
};

const Posix = struct {
    std_abbr: []const u8,
    std_off: i32,
    dst_abbr: []const u8 = "",
    dst_off: i32 = 0,
    from: Rule = .{},
    to: Rule = .{},

    fn at(p: Posix, t: i64) Local {
        const s: Local = .{ .off = p.std_off, .dst = false, .abbr = p.std_abbr };
        if (p.dst_abbr.len == 0) return s;
        const year = civilFromDays(@divFloor(t +| p.std_off, 86400)).year;
        const jan1 = daysFromCivil(year, 1, 1) * 86400;
        const a = jan1 + p.from.at(year) - p.std_off;
        const b = jan1 + p.to.at(year) - p.dst_off;
        const in = if (a < b) t >= a and t < b else t >= a or t < b;
        return if (in) .{ .off = p.dst_off, .dst = true, .abbr = p.dst_abbr } else s;
    }
};

const PosixParser = struct {
    s: []const u8,
    i: usize = 0,

    fn name(p: *PosixParser) ?[]const u8 {
        if (p.i < p.s.len and p.s[p.i] == '<') {
            const e = std.mem.indexOfScalarPos(u8, p.s, p.i, '>') orelse return null;
            defer p.i = e + 1;
            return if (e - p.i > 3) p.s[p.i + 1 .. e] else null;
        }
        const b = p.i;
        while (p.i < p.s.len and std.ascii.isAlphabetic(p.s[p.i])) p.i += 1;
        return if (p.i - b >= 3) p.s[b..p.i] else null;
    }

    fn num(p: *PosixParser, max: u32) ?u32 {
        const b = p.i;
        var v: u32 = 0;
        while (p.i < p.s.len and std.ascii.isDigit(p.s[p.i])) : (p.i += 1) {
            v = v * 10 + (p.s[p.i] - '0');
            if (v > max) return null;
        }
        return if (p.i > b) v else null;
    }

    fn eat(p: *PosixParser, c: u8) bool {
        if (p.i < p.s.len and p.s[p.i] == c) {
            p.i += 1;
            return true;
        }
        return false;
    }

    fn hms(p: *PosixParser) ?i32 {
        const neg = p.eat('-');
        if (!neg) _ = p.eat('+');
        var v: i32 = @intCast((p.num(167) orelse return null) * 3600);
        if (p.eat(':')) v += @intCast((p.num(59) orelse return null) * 60);
        if (p.eat(':')) v += @intCast(p.num(59) orelse return null);
        return if (neg) -v else v;
    }

    fn rule(p: *PosixParser) ?Rule {
        var r: Rule = .{};
        if (!p.eat(',')) return null;
        if (p.eat('J')) {
            r.kind = .julian;
            r.a = @intCast(p.num(365) orelse return null);
            if (r.a == 0) return null;
        } else if (p.eat('M')) {
            r.a = @intCast(p.num(12) orelse return null);
            if (r.a == 0 or !p.eat('.')) return null;
            r.week = @intCast(p.num(5) orelse return null);
            if (r.week == 0 or !p.eat('.')) return null;
            r.day = @intCast(p.num(6) orelse return null);
        } else {
            r.kind = .zero;
            r.a = @intCast(p.num(365) orelse return null);
        }
        if (p.eat('/')) r.time = p.hms() orelse return null;
        return r;
    }

    fn parse(s: []const u8) ?Posix {
        var p: PosixParser = .{ .s = s };
        var r: Posix = .{ .std_abbr = p.name() orelse return null, .std_off = 0 };
        r.std_off = -(p.hms() orelse return null);
        if (p.i == s.len) return r;
        r.dst_abbr = p.name() orelse return null;
        r.dst_off = r.std_off + 3600;
        if (p.i < s.len and s[p.i] != ',') r.dst_off = -(p.hms() orelse return null);
        if (p.i == s.len) {
            r.from = .{ .a = 3, .week = 2, .day = 0 };
            r.to = .{ .a = 11, .week = 1, .day = 0 };
            return r;
        }
        r.from = p.rule() orelse return null;
        r.to = p.rule() orelse return null;
        return if (p.i == s.len) r else null;
    }
};

pub const Zone = struct {
    /// Slices of the TZif file, read in place.
    times: []const u8 = "",
    index: []const u8 = "",
    types: []const u8 = "",
    abbrs: []const u8 = "",
    rule: ?Posix = null,

    pub const utc: Zone = .{ .rule = .{ .std_abbr = "UTC", .std_off = 0 } };

    /// The zone TZ names, or the system's when TZ is unset.
    pub fn local() Zone {
        return named(core.getenv("TZ"));
    }

    /// The zone for a TZ value; null means the variable is unset.
    pub fn named(tz: ?[]const u8) Zone {
        const v0 = tz orelse return fromFile("/etc/localtime") orelse utc;
        const v = if (v0.len > 0 and v0[0] == ':') v0[1..] else v0;
        if (v.len == 0) return utc;
        if (fromName(v)) |z| return z;
        if (PosixParser.parse(v)) |p| return .{ .rule = p };
        // glibc keeps the leading letters of a bad value as the name, at UTC.
        var p: PosixParser = .{ .s = v };
        return .{ .rule = .{ .std_abbr = p.name() orelse "UTC", .std_off = 0 } };
    }

    fn fromName(v: []const u8) ?Zone {
        if (v[0] == '/') return fromFile(v);
        // A relative name must stay inside the zone directory.
        var it = std.mem.splitScalar(u8, v, '/');
        while (it.next()) |c| if (std.mem.eql(u8, c, "..")) return null;
        const dir = core.getenv("TZDIR") orelse "/usr/share/zoneinfo";
        return fromFile(core.join(dir, v));
    }

    fn fromFile(path: []const u8) ?Zone {
        const st = sys.stat(path) catch return null;
        if (!st.isReg() or st.size > 1 << 20) return null;
        return parse(input.readFile(path) catch return null);
    }

    fn be32(b: []const u8) u32 {
        return std.mem.readInt(u32, b[0..4], .big);
    }

    /// Read a TZif file held in `b`, which the zone then refers to.
    pub fn parse(b: []const u8) ?Zone {
        if (b.len < 44 or !std.mem.eql(u8, b[0..4], "TZif")) return null;
        var base: usize = 0;
        var tsize: usize = 4;
        if (b[4] >= '2') {
            base = 44 + blockLen(b[0..44], 4);
            tsize = 8;
            if (b.len < base + 44 or !std.mem.eql(u8, b[base..][0..4], "TZif")) return null;
        }
        const h = b[base..][0..44];
        const nt = be32(h[32..]);
        const ntype = be32(h[36..]);
        const nch = be32(h[40..]);
        const end = base + 44 + blockLen(h, tsize);
        if (ntype == 0 or ntype > 256 or end > b.len) return null;
        var p = base + 44;
        var z: Zone = .{};
        if (tsize == 8) {
            z.times = b[p..][0 .. nt * 8];
        } else {
            // Widen the 32-bit times of a version 1 file.
            const w = core.alloc(u8, nt * 8);
            for (0..nt) |i| {
                const t: i64 = @as(i32, @bitCast(be32(b[p + i * 4 ..])));
                std.mem.writeInt(i64, w[i * 8 ..][0..8], t, .big);
            }
            z.times = w;
        }
        p += nt * tsize;
        z.index = b[p..][0..nt];
        p += nt;
        z.types = b[p..][0 .. ntype * 6];
        p += ntype * 6;
        z.abbrs = b[p..][0..nch];
        for (z.index) |i| if (i >= ntype) return null;
        for (0..ntype) |i| if (z.types[i * 6 + 5] >= nch) return null;
        if (tsize == 8 and end < b.len and b[end] == '\n') {
            const e = std.mem.indexOfScalarPos(u8, b, end + 1, '\n') orelse return z;
            z.rule = PosixParser.parse(b[end + 1 .. e]);
        }
        return z;
    }

    fn blockLen(h: *const [44]u8, tsize: usize) usize {
        const isut: usize = be32(h[20..]);
        const isstd: usize = be32(h[24..]);
        const leap: usize = be32(h[28..]);
        const n: usize = be32(h[32..]);
        const t: usize = be32(h[36..]);
        const c: usize = be32(h[40..]);
        return n * (tsize + 1) + t * 6 + c + leap * (tsize + 4) + isstd + isut;
    }

    fn typeInfo(z: Zone, i: usize) Local {
        const e = z.types[i * 6 ..][0..6];
        return .{
            .off = @bitCast(be32(e)),
            .dst = e[4] != 0,
            .abbr = std.mem.sliceTo(z.abbrs[e[5]..], 0),
        };
    }

    /// Offset and name in force at a moment.
    pub fn at(z: Zone, t: i64) Local {
        const n = z.index.len;
        if (n == 0 or t < std.mem.readInt(i64, z.times[0..8], .big)) {
            if (z.types.len == 0) return z.rule.?.at(t);
            if (n == 0) if (z.rule) |r| return r.at(t);
            // Before the first change: the first type that is not daylight time.
            for (0..z.types.len / 6) |i| if (z.types[i * 6 + 4] == 0) return z.typeInfo(i);
            return z.typeInfo(0);
        }
        var lo: usize = 0;
        var hi: usize = n;
        while (hi - lo > 1) {
            const mid = (lo + hi) / 2;
            if (std.mem.readInt(i64, z.times[mid * 8 ..][0..8], .big) <= t) lo = mid else hi = mid;
        }
        if (lo == n - 1) if (z.rule) |r| return r.at(t);
        return z.typeInfo(z.index[lo]);
    }

    pub fn tm(z: Zone, t: sys.Time) Tm {
        const l = z.at(t.sec);
        const s = t.sec +| l.off;
        const days = @divFloor(s, 86400);
        const rem: u32 = @intCast(@mod(s, 86400));
        const d = civilFromDays(days);
        return .{
            .year = d.year,
            .month = d.month,
            .day = d.day,
            .hour = @intCast(rem / 3600),
            .min = @intCast(rem / 60 % 60),
            .sec = @intCast(rem % 60),
            .nsec = t.nsec,
            .wday = @intCast(@mod(days + 4, 7)),
            .yday = @intCast(days - daysFromCivil(d.year, 1, 1)),
            .off = l.off,
            .dst = l.dst,
            .abbr = l.abbr,
            .unix = t.sec,
        };
    }

    /// The moment a local wall-clock reading (seconds since 1970 as if UTC) denotes.
    /// A reading that occurs twice gives the first; one skipped by a change is null.
    pub fn toUnix(z: Zone, wall: i64) ?i64 {
        const a = z.at(wall -| 86400).off;
        const b = z.at(wall +| 86400).off;
        for ([_]i32{ @max(a, b), @min(a, b), z.at(wall).off }) |off| {
            const t = wall -| off;
            if (z.at(t).off == off) return t;
        }
        return null;
    }
};

/// Whether the year of this moment fits 32 bits, the most GNU tools handle.
pub fn inRange(t: i64) bool {
    return t >= -67768040609740800 and t <= 67768036191676799;
}

/// "1.5", "2m", "1e3h", "inf": a duration as sleep and timeout take it, rounded up
/// to a nanosecond. Too large to represent, or infinite, gives the largest time.
pub fn parseDuration(s: []const u8) ?sys.Time {
    if (s.len == 0 or s[0] == '-') return null;
    var t = s;
    const mul: f64 = switch (s[s.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        'd' => if (std.ascii.startsWithIgnoreCase(s, "0x")) 0 else 86400,
        else => 0,
    };
    if (mul != 0) t = s[0 .. s.len - 1];
    if (t.len == 0 or std.mem.indexOfScalar(u8, t, '_') != null) return null;
    const v = (std.fmt.parseFloat(f64, t) catch return null) * (if (mul == 0) 1 else mul);
    if (std.math.isNan(v) or v < 0) return null;
    if (v >= 9.2e18) return .{ .sec = std.math.maxInt(i64), .nsec = 0 };
    const whole = @floor(v);
    var r: sys.Time = .{ .sec = @intFromFloat(whole), .nsec = 0 };
    const ns: u32 = @intFromFloat(@ceil((v - whole) * 1e9));
    if (ns >= 1000000000) r.sec += 1 else r.nsec = ns;
    return r;
}

pub const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };
pub const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };

/// ISO 8601 week number and the year it belongs to.
fn isoWeek(t: Tm) struct { year: i64, week: u8 } {
    const wd: i32 = if (t.wday == 0) 7 else t.wday;
    // The day of the year counts from 1 in this formula.
    const w = @divFloor(@as(i32, t.yday) + 1 - wd + 10, 7);
    if (w < 1) return .{ .year = t.year - 1, .week = weeksIn(t.year - 1) };
    if (w > weeksIn(t.year)) return .{ .year = t.year + 1, .week = 1 };
    return .{ .year = t.year, .week = @intCast(w) };
}

fn weeksIn(y: i64) u8 {
    const jan1 = @mod(daysFromCivil(y, 1, 1) + 4, 7);
    return if (jan1 == 4 or (jan1 == 3 and isLeap(y))) 53 else 52;
}

const Pad = enum { default, none, space, zero, plus };

/// Write `t` as GNU `date +fmt` does in the C locale, including the flags - _ 0 ^ #
/// and +, widths, and %N. `o` needs `byte` and `write`.
pub fn strftime(o: anytype, fmt: []const u8, t: Tm) void {
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%') {
            const e = std.mem.indexOfScalarPos(u8, fmt, i, '%') orelse fmt.len;
            o.write(fmt[i..e]);
            i = e;
            continue;
        }
        const begin = i;
        i += 1;
        var pad: Pad = .default;
        var upper = false;
        var swap = false;
        while (i < fmt.len) : (i += 1) switch (fmt[i]) {
            '-' => pad = .none,
            '_' => pad = .space,
            '0' => pad = .zero,
            '+' => pad = .plus,
            '^' => upper = true,
            '#' => swap = true,
            else => break,
        };
        var width: ?usize = null;
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1)
            width = @min((width orelse 0) * 10 + (fmt[i] - '0'), 4096);
        if (i < fmt.len and (fmt[i] == 'E' or fmt[i] == 'O')) i += 1;
        var colons: usize = 0;
        while (i < fmt.len and fmt[i] == ':') : (i += 1) colons += 1;
        if (i >= fmt.len) return o.write(fmt[begin..]);
        const c = fmt[i];
        i += 1;
        if (colons > 0 and (c != 'z' or colons > 3)) {
            o.write(fmt[begin..i]);
            continue;
        }
        var f: Field = .{ .pad = pad, .width = width, .upper = upper, .swap = swap };
        switch (c) {
            '%' => f.text(o, "%"),
            'n' => f.text(o, "\n"),
            't' => f.text(o, "\t"),
            'a' => f.name(o, day_names[t.wday][0..3]),
            'A' => f.name(o, day_names[t.wday]),
            'b', 'h' => f.name(o, month_names[t.month - 1][0..3]),
            'B' => f.name(o, month_names[t.month - 1]),
            'c' => f.sub(o, "%a %b %e %H:%M:%S %Y", t),
            'C' => f.year(o, @divFloor(t.year, 100), 2),
            'd' => f.num(o, t.day, 2, '0'),
            'D' => f.sub(o, "%m/%d/%y", t),
            'e' => f.num(o, t.day, 2, ' '),
            'F' => if (width == null and pad == .default) {
                f.year(o, t.year, 4);
                strftime(o, "-%m-%d", t);
            } else {
                var y = f;
                y.width = if (width) |w| w -| 6 else null;
                if (y.pad == .default) y.pad = .plus;
                y.year(o, t.year, 4);
                strftime(o, "-%m-%d", t);
            },
            'g' => f.num(o, @mod(isoWeek(t).year, 100), 2, '0'),
            'G' => f.year(o, isoWeek(t).year, 4),
            'H' => f.num(o, t.hour, 2, '0'),
            'I' => f.num(o, hour12(t.hour), 2, '0'),
            'j' => f.num(o, @as(i64, t.yday) + 1, 3, '0'),
            'k' => f.num(o, t.hour, 2, ' '),
            'l' => f.num(o, hour12(t.hour), 2, ' '),
            'm' => f.num(o, t.month, 2, '0'),
            'M' => f.num(o, t.min, 2, '0'),
            'N' => f.nanos(o, t.nsec),
            'p' => f.text(o, if (swap) (if (t.hour < 12) "am" else "pm") else if (t.hour < 12) "AM" else "PM"),
            'P' => f.text(o, if (t.hour < 12) "am" else "pm"),
            'q' => f.num(o, (t.month - 1) / 3 + 1, 1, '0'),
            'r' => f.sub(o, "%I:%M:%S %p", t),
            'R' => f.sub(o, "%H:%M", t),
            's' => f.num(o, t.unix, 1, '0'),
            'S' => f.num(o, t.sec, 2, '0'),
            'T', 'X' => f.sub(o, "%H:%M:%S", t),
            'x' => f.sub(o, "%m/%d/%y", t),
            'u' => f.num(o, if (t.wday == 0) 7 else t.wday, 1, '0'),
            'U' => f.num(o, @divFloor(@as(i64, t.yday) - t.wday + 7, 7), 2, '0'),
            'V' => f.num(o, isoWeek(t).week, 2, '0'),
            'w' => f.num(o, t.wday, 1, '0'),
            'W' => f.num(o, @divFloor(@as(i64, t.yday) - @mod(@as(i64, t.wday) + 6, 7) + 7, 7), 2, '0'),
            'y' => f.num(o, @mod(t.year, 100), 2, '0'),
            'Y' => f.year(o, t.year, 4),
            'z' => f.zone(o, t.off, colons),
            'Z' => f.text(o, if (swap) lower(t.abbr) else t.abbr),
            else => o.write(fmt[begin..i]),
        }
    }
}

fn lower(s: []const u8) []const u8 {
    const b = core.alloc(u8, s.len);
    return std.ascii.lowerString(b, s);
}

fn hour12(h: u8) u8 {
    return if (h % 12 == 0) 12 else h % 12;
}

const Field = struct {
    pad: Pad,
    width: ?usize,
    upper: bool,
    swap: bool,

    fn fill(f: Field, o: anytype, len: usize, default: u8) void {
        const w = f.width orelse return;
        const ch: u8 = switch (f.pad) {
            .none => return,
            .zero, .plus => '0',
            .space => ' ',
            .default => default,
        };
        if (w > len) for (0..w - len) |_| o.byte(ch);
    }

    fn text(f: Field, o: anytype, s: []const u8) void {
        f.fill(o, s.len, ' ');
        if (f.upper) {
            for (s) |c| o.byte(std.ascii.toUpper(c));
        } else o.write(s);
    }

    /// Day and month names: '#' means upper case here.
    fn name(f: Field, o: anytype, s: []const u8) void {
        var g = f;
        g.upper = f.upper or f.swap;
        g.text(o, s);
    }

    fn sub(f: Field, o: anytype, fmt: []const u8, t: Tm) void {
        var b: @import("quote.zig").Buf = .{};
        strftime(&b, fmt, t);
        f.text(o, b.text());
    }

    fn num(f: Field, o: anytype, v: i64, digits: usize, default: u8) void {
        var b: [32]u8 = undefined;
        const s = std.fmt.bufPrint(&b, "{d}", .{@abs(v)}) catch unreachable;
        const ch: ?u8 = switch (f.pad) {
            .none => null,
            .space => ' ',
            .zero, .plus => '0',
            .default => default,
        };
        const w = f.width orelse digits;
        const neg = v < 0;
        const len = s.len + @as(usize, if (neg) 1 else 0);
        if (ch) |x| {
            if (x == '0' and neg) o.byte('-');
            if (w > len) for (0..w - len) |_| o.byte(x);
            if (x != '0' and neg) o.byte('-');
        } else if (neg) o.byte('-');
        o.write(s);
    }

    /// Years and centuries: "+" marks one that needs more digits than usual.
    fn year(f: Field, o: anytype, v: i64, digits: usize) void {
        const limit: i64 = if (digits == 2) 99 else 9999;
        if (f.pad == .plus and v >= 0 and (v > limit or (f.width orelse 0) > digits)) {
            o.byte('+');
            var g = f;
            if (g.width) |w| g.width = w - 1;
            return g.num(o, v, digits, '0');
        }
        f.num(o, v, digits, '0');
    }

    fn nanos(f: Field, o: anytype, ns: u32) void {
        var b: [9]u8 = undefined;
        _ = std.fmt.bufPrint(&b, "{d:0>9}", .{ns}) catch unreachable;
        const w = f.width orelse 9;
        var n = @min(w, 9);
        if (f.pad == .none or f.pad == .space) {
            // Trailing zeros go, or become spaces.
            while (n > 1 and b[n - 1] == '0') n -= 1;
        }
        o.write(b[0..n]);
        if (f.pad == .none) return;
        if (w > n) for (0..w - n) |_| o.byte(if (f.pad == .space) ' ' else '0');
    }

    fn zone(f: Field, o: anytype, off: i32, colons: usize) void {
        const a: u32 = @abs(off);
        const h = a / 3600;
        const m = a / 60 % 60;
        const s = a % 60;
        var b: [16]u8 = undefined;
        const digits = switch (colons) {
            0 => std.fmt.bufPrint(&b, "{d:0>2}{d:0>2}", .{ h, m }),
            1 => std.fmt.bufPrint(&b, "{d:0>2}:{d:0>2}", .{ h, m }),
            2 => std.fmt.bufPrint(&b, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, s }),
            else => if (s != 0)
                std.fmt.bufPrint(&b, "{d:0>2}:{d:0>2}:{d:0>2}", .{ h, m, s })
            else if (m != 0)
                std.fmt.bufPrint(&b, "{d:0>2}:{d:0>2}", .{ h, m })
            else
                std.fmt.bufPrint(&b, "{d:0>2}", .{h}),
        } catch unreachable;
        var d: []const u8 = digits;
        if (f.pad == .none or f.pad == .space) while (d.len > 1 and d[0] == '0' and d[1] != ':') {
            d = d[1..];
        };
        const want = (f.width orelse if (f.pad == .space) digits.len + 1 else 0) -| (d.len + 1);
        if (f.pad == .space) for (0..want) |_| o.byte(' ');
        o.byte(if (off < 0) '-' else '+');
        if (f.pad != .space and f.pad != .none) for (0..want) |_| o.byte('0');
        o.write(d);
    }
};
