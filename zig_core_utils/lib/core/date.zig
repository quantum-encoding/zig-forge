//! Free-form dates, as `date -d`, `touch -d` and `find -newermt` accept them.
//! Follows the grammar of gnulib's parse_datetime, quirks included: in
//! "12:00 +1 day" the "+1" is a zone and "day" then means one day.

const std = @import("std");
const core = @import("core.zig");
const time = core.time;
const Time = core.sys.Time;

const Tok = struct {
    kind: enum { num, word, punct, end },
    /// Letters in lower case with dots removed, for words.
    text: []const u8 = "",
    signed: bool = false,
    neg: bool = false,
    val: i64 = 0,
    digits: u8 = 0,
    /// Fraction in nanoseconds; `dec` says one was written.
    frac: u32 = 0,
    dec: bool = false,
    c: u8 = 0,
};

const Rel = struct {
    year: i64 = 0,
    month: i64 = 0,
    day: i64 = 0,
    sec: i64 = 0,
    nsec: i64 = 0,

    fn add(r: *Rel, u: Unit, n: i64, ns: i64) !void {
        const v = std.math.mul(i64, n, u.n) catch return error.Bad;
        const f = switch (u.of) {
            .year => &r.year,
            .month => &r.month,
            .day => &r.day,
            .sec => &r.sec,
        };
        f.* = std.math.add(i64, f.*, v) catch return error.Bad;
        r.nsec += ns;
    }
};

const Unit = struct { of: enum { year, month, day, sec }, n: i64 };

const units = std.StaticStringMap(Unit).initComptime(.{
    .{ "year", Unit{ .of = .year, .n = 1 } },       .{ "month", Unit{ .of = .month, .n = 1 } },
    .{ "fortnight", Unit{ .of = .day, .n = 14 } },  .{ "week", Unit{ .of = .day, .n = 7 } },
    .{ "day", Unit{ .of = .day, .n = 1 } },         .{ "hour", Unit{ .of = .sec, .n = 3600 } },
    .{ "minute", Unit{ .of = .sec, .n = 60 } },     .{ "min", Unit{ .of = .sec, .n = 60 } },
    .{ "second", Unit{ .of = .sec, .n = 1 } },      .{ "sec", Unit{ .of = .sec, .n = 1 } },
});
const ordinals = std.StaticStringMap(i64).initComptime(.{
    .{ "last", -1 },  .{ "this", 0 },    .{ "next", 1 },   .{ "first", 1 },    .{ "third", 3 },
    .{ "fourth", 4 }, .{ "fifth", 5 },   .{ "sixth", 6 },  .{ "seventh", 7 },  .{ "eighth", 8 },
    .{ "ninth", 9 },  .{ "tenth", 10 },  .{ "eleventh", 11 }, .{ "twelfth", 12 },
});
const shifts = std.StaticStringMap(i64).initComptime(.{ .{ "tomorrow", 1 }, .{ "yesterday", -1 }, .{ "today", 0 }, .{ "now", 0 } });
/// Zone names in minutes east of UTC; `true` marks daylight names.
const zones = std.StaticStringMap(i32).initComptime(.{
    .{ "gmt", 0 },    .{ "ut", 0 },     .{ "utc", 0 },    .{ "wet", 0 },    .{ "west", 60 },
    .{ "bst", 60 },   .{ "art", -180 }, .{ "brt", -180 }, .{ "brst", -120 }, .{ "nst", -210 },
    .{ "ndt", -150 }, .{ "ast", -240 }, .{ "adt", -180 }, .{ "clt", -240 }, .{ "clst", -180 },
    .{ "est", -300 }, .{ "edt", -240 }, .{ "cst", -360 }, .{ "cdt", -300 }, .{ "mst", -420 },
    .{ "mdt", -360 }, .{ "pst", -480 }, .{ "pdt", -420 }, .{ "akst", -540 }, .{ "akdt", -480 },
    .{ "hst", -600 }, .{ "hast", -600 }, .{ "hadt", -540 }, .{ "sst", -720 }, .{ "wat", 60 },
    .{ "cet", 60 },   .{ "cest", 120 }, .{ "met", 60 },   .{ "mez", 60 },   .{ "mest", 120 },
    .{ "mesz", 120 }, .{ "eet", 120 },  .{ "eest", 180 }, .{ "cat", 120 },  .{ "sast", 120 },
    .{ "eat", 180 },  .{ "msk", 180 },  .{ "msd", 240 },  .{ "ist", 330 },  .{ "sgt", 480 },
    .{ "kst", 540 },  .{ "jst", 540 },  .{ "gst", 600 },  .{ "nzst", 720 }, .{ "nzdt", 780 },
});

fn nameIn(list: []const []const u8, w: []const u8) ?u8 {
    if (w.len < 3) return null;
    for (list, 0..) |n, i| {
        if (std.ascii.eqlIgnoreCase(n, w) or (w.len == 3 and std.ascii.startsWithIgnoreCase(n, w))) return @intCast(i);
    }
    return null;
}

fn month(w: []const u8) ?u8 {
    if (std.mem.eql(u8, w, "sept")) return 9;
    return (nameIn(&time.month_names, w) orelse return null) + 1;
}

fn weekday(w: []const u8) ?u8 {
    if (std.mem.eql(u8, w, "tues")) return 2;
    if (std.mem.eql(u8, w, "wednes")) return 3;
    if (std.mem.eql(u8, w, "thur") or std.mem.eql(u8, w, "thurs")) return 4;
    return nameIn(&time.day_names, w);
}

fn unit(w: []const u8) ?Unit {
    if (units.get(w)) |x| return x;
    return if (w.len > 1 and w[w.len - 1] == 's') units.get(w[0 .. w.len - 1]) else null;
}

const Year = struct { v: i64, digits: u8 };

const P = struct {
    toks: [64]Tok = undefined,
    i: usize = 0,
    zone: time.Zone,

    year: ?Year = null,
    mon: i64 = 0,
    day: i64 = 0,
    hour: i64 = 0,
    min: i64 = 0,
    sec: i64 = 0,
    nsec: i64 = 0,
    wday: u8 = 0,
    ordinal: i64 = 0,
    /// Seconds east of UTC, once a zone was given.
    off: i64 = 0,
    dates: u8 = 0,
    days: u8 = 0,
    times: u8 = 0,
    zones_n: u8 = 0,
    rels: u8 = 0,
    rel: Rel = .{},

    fn peek(p: *P, n: usize) Tok {
        return if (p.i + n < p.toks.len) p.toks[p.i + n] else .{ .kind = .end };
    }
    fn isPunct(p: *P, n: usize, c: u8) bool {
        const t = p.peek(n);
        return t.kind == .punct and t.c == c;
    }
    fn unum(p: *P, n: usize) ?Tok {
        const t = p.peek(n);
        return if (t.kind == .num and !t.signed and !t.dec) t else null;
    }
    /// A number written with a minus sign directly before it, as in "-01".
    fn dash(p: *P, n: usize) ?Tok {
        const t = p.peek(n);
        return if (t.kind == .num and t.neg and !t.dec) t else null;
    }
    fn word(p: *P, n: usize) ?[]const u8 {
        const t = p.peek(n);
        return if (t.kind == .word) t.text else null;
    }

    fn setDate(p: *P, y: ?Year, m: i64, d: i64) void {
        p.dates += 1;
        p.year = y;
        p.mon = m;
        p.day = d;
    }

    /// Hours, or hours and minutes, east of UTC: "+2", "+0530", "+05:30".
    fn zoneOffset(p: *P) !void {
        const t = p.peek(0);
        p.i += 1;
        const a: i64 = @intCast(@abs(t.val));
        var minutes: i64 = undefined;
        if (p.isPunct(0, ':') and p.unum(1) != null) {
            if (t.digits > 2 or p.unum(1).?.val > 59) return error.Bad;
            minutes = a * 60 + p.unum(1).?.val;
            p.i += 2;
        } else minutes = if (t.digits <= 2) a * 60 else @divTrunc(a, 100) * 60 + @mod(a, 100);
        if (minutes > 24 * 60) return error.Bad;
        p.off += (if (t.neg) -minutes else minutes) * 60;
    }

    fn meridian(p: *P) !void {
        const w = p.word(0) orelse return;
        const pm = std.mem.eql(u8, w, "pm");
        if (!pm and !std.mem.eql(u8, w, "am")) return;
        p.i += 1;
        if (p.hour < 1 or p.hour > 12) return error.Bad;
        p.hour = @mod(p.hour, 12) + @as(i64, if (pm) 12 else 0);
    }

    fn item(p: *P) !void {
        const t = p.peek(0);
        switch (t.kind) {
            .end => unreachable,
            .punct => {
                if (t.c != ',') return error.Bad;
                p.i += 1;
            },
            .word => try p.wordItem(t.text),
            .num => try p.numItem(t),
        }
    }

    fn numItem(p: *P, t: Tok) !void {
        if (!t.signed and !t.dec) {
            // Time of day.
            if (p.isPunct(1, ':')) {
                const m = p.unum(2) orelse return error.Bad;
                p.times += 1;
                p.hour = t.val;
                p.min = m.val;
                p.sec = 0;
                p.nsec = 0;
                p.i += 3;
                if (p.isPunct(0, ':')) {
                    const s = p.peek(1);
                    if (s.kind != .num or s.signed) return error.Bad;
                    p.sec = s.val;
                    p.nsec = s.frac;
                    p.i += 2;
                }
                if (p.peek(0).kind == .num and p.peek(0).signed) {
                    p.zones_n += 1;
                    try p.zoneOffset();
                } else try p.meridian();
                return;
            }
            // 1/2/2020 and 2020/1/2.
            if (p.isPunct(1, '/')) {
                const b = p.unum(2) orelse return error.Bad;
                p.i += 3;
                if (p.isPunct(0, '/')) {
                    const c = p.unum(1) orelse return error.Bad;
                    p.i += 2;
                    if (t.digits >= 4) {
                        p.setDate(.{ .v = t.val, .digits = t.digits }, b.val, c.val);
                    } else p.setDate(.{ .v = c.val, .digits = c.digits }, t.val, b.val);
                } else p.setDate(null, t.val, b.val);
                return;
            }
            // 2020-01-02, with "T" allowed before the time.
            if (p.dash(1)) |m| if (p.dash(2)) |d| {
                p.i += 3;
                p.setDate(.{ .v = t.val, .digits = t.digits }, -m.val, -d.val);
                if (p.word(0)) |w| if (std.mem.eql(u8, w, "t") and p.unum(1) != null) {
                    p.i += 1;
                };
                return;
            };
            if (p.word(1)) |w| {
                if (month(w)) |m| {
                    p.i += 2;
                    if (p.dash(0)) |y| {
                        p.i += 1;
                        return p.setDate(.{ .v = -y.val, .digits = y.digits }, m, t.val);
                    }
                    if (p.unum(0)) |y| if (!p.isPunct(1, ':')) {
                        p.i += 1;
                        return p.setDate(.{ .v = y.val, .digits = y.digits }, m, t.val);
                    };
                    return p.setDate(null, m, t.val);
                }
                if (std.mem.eql(u8, w, "am") or std.mem.eql(u8, w, "pm")) {
                    p.times += 1;
                    p.hour = t.val;
                    p.min = 0;
                    p.sec = 0;
                    p.nsec = 0;
                    p.i += 1;
                    return p.meridian();
                }
                if (weekday(w)) |d| if (unit(w) == null) {
                    p.i += 2;
                    p.days += 1;
                    p.wday = d;
                    p.ordinal = t.val;
                    return;
                };
            }
        }
        if (p.word(1)) |w| if (unit(w)) |un| {
            if (t.dec and !(un.of == .sec and un.n == 1)) return error.Bad;
            p.i += 2;
            return p.relative(un, t.val, if (t.neg) -@as(i64, t.frac) else t.frac);
        };
        if (t.signed or t.dec) return error.Bad;
        // A bare number: the year after a date and time, YYYYMMDD, HHMM or HH.
        p.i += 1;
        if (p.dates > 0 and p.year == null and p.rels == 0 and (p.times > 0 or t.digits > 2)) {
            p.year = .{ .v = t.val, .digits = t.digits };
        } else if (t.digits > 4) {
            p.setDate(.{ .v = @divTrunc(t.val, 10000), .digits = t.digits - 4 }, @mod(@divTrunc(t.val, 100), 100), @mod(t.val, 100));
            if (p.word(0)) |w| if (std.mem.eql(u8, w, "t") and p.unum(1) != null) {
                p.i += 1;
            };
        } else {
            p.times += 1;
            p.hour = if (t.digits <= 2) t.val else @divTrunc(t.val, 100);
            p.min = if (t.digits <= 2) 0 else @mod(t.val, 100);
            p.sec = 0;
            p.nsec = 0;
        }
    }

    fn relative(p: *P, un: Unit, n0: i64, ns0: i64) !void {
        var n = n0;
        var ns = ns0;
        if (p.word(0)) |w| {
            if (std.mem.eql(u8, w, "ago")) {
                n = std.math.negate(n) catch return error.Bad;
                ns = -ns;
                p.i += 1;
            } else if (std.mem.eql(u8, w, "hence")) p.i += 1;
        }
        p.rels = 1;
        try p.rel.add(un, n, ns);
    }

    fn wordItem(p: *P, w: []const u8) !void {
        p.i += 1;
        if (ordinals.get(w)) |n| {
            const x = p.word(0) orelse return error.Bad;
            p.i += 1;
            if (unit(x)) |un| return p.relative(un, n, 0);
            p.wday = weekday(x) orelse return error.Bad;
            p.days += 1;
            p.ordinal = n;
            return;
        }
        if (shifts.get(w)) |n| {
            p.rels = 1;
            return p.rel.add(.{ .of = .day, .n = 1 }, n, 0);
        }
        if (month(w)) |m| {
            if (p.unum(0)) |d| {
                p.i += 1;
                if (p.isPunct(0, ',')) if (p.unum(1)) |y| if (!p.isPunct(2, ':')) {
                    p.i += 2;
                    return p.setDate(.{ .v = y.val, .digits = y.digits }, m, d.val);
                };
                return p.setDate(null, m, d.val);
            }
            if (p.dash(0)) |d| if (p.dash(1)) |y| {
                p.i += 2;
                return p.setDate(.{ .v = -y.val, .digits = y.digits }, m, -d.val);
            };
            return error.Bad;
        }
        if (weekday(w)) |d| {
            p.days += 1;
            p.wday = d;
            p.ordinal = 0;
            if (p.isPunct(0, ',')) p.i += 1;
            return;
        }
        if (unit(w)) |un| return p.relative(un, 1, 0);
        if (std.mem.eql(u8, w, "dst")) return error.Bad;
        var minutes: ?i32 = zones.get(w);
        if (minutes == null) {
            // The local zone's own abbreviations.
            for ([_]i64{ 0, 15552000 }) |k| {
                const l = p.zone.at(core.sys.now(.real).sec + k);
                if (std.ascii.eqlIgnoreCase(l.abbr, w)) minutes = @divTrunc(l.off, 60);
            }
        }
        if (minutes == null and w.len == 1) minutes = switch (w[0]) {
            'a'...'i' => (@as(i32, w[0]) - 'a' + 1) * 60,
            'k'...'m' => (@as(i32, w[0]) - 'k' + 10) * 60,
            'n'...'y' => -(@as(i32, w[0]) - 'n' + 1) * 60,
            'z' => 0,
            else => null,
        };
        p.zones_n += 1;
        p.off = @as(i64, minutes orelse return error.Bad) * 60;
        if (p.peek(0).kind == .num and p.peek(0).signed) {
            const nxt = p.word(1);
            if (nxt == null or unit(nxt.?) == null) try p.zoneOffset();
        }
        if (p.word(0)) |x| if (std.mem.eql(u8, x, "dst")) {
            p.i += 1;
            p.off += 3600;
        };
    }
};

fn lex(p: *P, s: []const u8) !void {
    var n: usize = 0;
    var i: usize = 0;
    while (true) {
        while (i < s.len and (s[i] == ' ' or (s[i] >= 9 and s[i] <= 13))) i += 1;
        if (n == p.toks.len) return error.Bad;
        if (i >= s.len) {
            p.toks[n] = .{ .kind = .end };
            return;
        }
        const c = s[i];
        if (c == '(') {
            var depth: usize = 0;
            while (i < s.len) : (i += 1) {
                if (s[i] == '(') depth += 1;
                if (s[i] == ')') depth -= 1;
                if (depth == 0) break;
            }
            if (i >= s.len) return error.Bad;
            i += 1;
            continue;
        }
        var t: Tok = .{ .kind = .num };
        if (c == '-' or c == '+') {
            t.signed = true;
            t.neg = c == '-';
            i += 1;
            while (i < s.len and s[i] == ' ') i += 1;
            // A sign without a number is only punctuation.
            if (i >= s.len or !std.ascii.isDigit(s[i])) continue;
        }
        if (std.ascii.isDigit(s[i])) {
            while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                t.val = std.math.mul(i64, t.val, 10) catch return error.Bad;
                t.val = std.math.add(i64, t.val, s[i] - '0') catch return error.Bad;
                t.digits +|= 1;
            }
            if (i + 1 < s.len and (s[i] == '.' or s[i] == ',') and std.ascii.isDigit(s[i + 1])) {
                t.dec = true;
                i += 1;
                var scale: u32 = 100000000;
                while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
                    t.frac += (s[i] - '0') * scale;
                    scale /= 10;
                }
            }
            if (t.neg) t.val = -t.val;
        } else if (std.ascii.isAlphabetic(c)) {
            t.kind = .word;
            const b = core.alloc(u8, s.len - i);
            var k: usize = 0;
            while (i < s.len and (std.ascii.isAlphabetic(s[i]) or s[i] == '.')) : (i += 1) if (s[i] != '.') {
                b[k] = std.ascii.toLower(s[i]);
                k += 1;
            };
            t.text = b[0..k];
        } else {
            t.kind = .punct;
            t.c = c;
            i += 1;
        }
        p.toks[n] = t;
        n += 1;
    }
}

/// "@seconds[.fraction]", alone apart from spaces.
fn epoch(s: []const u8) ?Time {
    var i: usize = 1;
    const neg = i < s.len and s[i] == '-';
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    const b = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == b) return null;
    var sec = std.fmt.parseInt(i64, s[b..i], 10) catch return null;
    if (neg) sec = -sec;
    var ns: u32 = 0;
    if (i < s.len and (s[i] == '.' or s[i] == ',')) {
        i += 1;
        const f = i;
        var scale: u32 = 100000000;
        while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
            ns += (s[i] - '0') * scale;
            scale /= 10;
        }
        if (i == f) return null;
    }
    if (i != s.len) return null;
    if (neg and ns > 0) {
        sec = std.math.sub(i64, sec, 1) catch return null;
        ns = 1000000000 - ns;
    }
    return .{ .sec = sec, .nsec = ns };
}

/// The moment `text` names, relative to `now` in `zone`; null when it is not a date.
/// A leading TZ="..." replaces the zone.
pub fn parse(text: []const u8, now: Time, zone0: time.Zone) ?Time {
    var s = std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
    var zone = zone0;
    if (std.mem.startsWith(u8, s, "TZ=\"")) {
        const e = std.mem.indexOfScalarPos(u8, s, 4, '"') orelse return null;
        zone = .named(core.dupe(s[4..e]));
        s = std.mem.trimStart(u8, s[e + 1 ..], " \t\n");
    }
    if (s.len > 0 and s[0] == '@') return epoch(s);
    var p: P = .{ .zone = zone };
    return run(&p, s, now) catch null;
}

fn run(p: *P, s: []const u8, now: Time) !?Time {
    const t0 = p.zone.tm(now);
    p.mon = t0.month;
    p.day = t0.day;
    p.hour = t0.hour;
    p.min = t0.min;
    p.sec = t0.sec;
    p.nsec = now.nsec;
    try lex(p, s);
    while (p.peek(0).kind != .end) try p.item();
    if (p.dates > 1 or p.days > 1 or p.times > 1 or p.zones_n > 1) return null;

    var year = t0.year;
    if (p.year) |y| {
        year = y.v;
        if (y.digits <= 2) year += if (y.v < 69) 2000 else 1900;
    }
    if (year < -100000000 or year > 100000000) return null;
    if (p.times == 0 and (p.rels == 0 or p.dates > 0 or p.days > 0)) {
        p.hour = 0;
        p.min = 0;
        p.sec = 0;
        p.nsec = 0;
    }
    if (p.mon < 1 or p.mon > 12 or p.day < 1 or p.day > time.daysInMonth(year, @intCast(p.mon))) return null;
    if (p.hour < 0 or p.hour > 23 or p.min < 0 or p.min > 59 or p.sec < 0 or p.sec > 59) return null;

    const tod = p.hour * 3600 + p.min * 60 + p.sec;
    var days = time.daysFromCivil(year, @intCast(p.mon), p.day);
    const fixed = p.zones_n > 0;
    if (!fixed and p.zone.toUnix(days * 86400 + tod) == null) return null;
    if (p.days > 0 and p.dates == 0) {
        const wd = @mod(days + 4, 7);
        const ahead = @mod(@as(i64, p.wday) - wd, 7);
        const weeks = p.ordinal - @as(i64, if (p.ordinal > 0 and wd != p.wday) 1 else 0);
        days = try std.math.add(i64, days + ahead, try std.math.mul(i64, weeks, 7));
    }
    if (p.rel.year != 0 or p.rel.month != 0 or p.rel.day != 0) {
        // GNU keeps these in 32 bits and calls anything larger invalid.
        for ([_]i64{ p.rel.year, p.rel.month, p.rel.day }) |v| if (std.math.cast(i32, v) == null) return null;
        // Month arithmetic may overflow the day, which then runs into the next month.
        const d = time.civilFromDays(days);
        const m0 = try std.math.add(i64, try std.math.add(i64, try std.math.mul(i64, try std.math.add(i64, d.year, p.rel.year), 12), d.month - 1), p.rel.month);
        const y = @divFloor(m0, 12);
        if (y < -100000000 or y > 100000000) return null;
        days = time.daysFromCivil(y, @intCast(@mod(m0, 12) + 1), d.day);
        days = try std.math.add(i64, days, p.rel.day);
    }
    const wall = try std.math.add(i64, try std.math.mul(i64, days, 86400), tod);
    var t = if (fixed) wall - p.off else p.zone.toUnix(wall) orelse wall - p.zone.at(wall -| 86400).off;
    t = try std.math.add(i64, t, p.rel.sec);
    const ns = p.nsec + p.rel.nsec;
    return .{ .sec = try std.math.add(i64, t, @divFloor(ns, 1000000000)), .nsec = @intCast(@mod(ns, 1000000000)) };
}

/// POSIX digit forms. `year_first` reads touch's [[CC]YY]MMDDhhmm[.ss], otherwise
/// date's MMDDhhmm[[CC]YY][.ss]. Null when it is not such a stamp.
pub fn parseDigits(s: []const u8, year_first: bool, now: Time, zone: time.Zone) ?Time {
    var body = s;
    var sec: i64 = 0;
    if (std.mem.indexOfScalar(u8, s, '.')) |k| {
        body = s[0..k];
        if (s.len != k + 3) return null;
        sec = pair(s[k + 1 ..]) orelse return null;
        if (sec > 60) return null;
    }
    if (body.len < 8 or body.len > 12 or body.len % 2 != 0) return null;
    var f: [6]i64 = undefined;
    for (0..body.len / 2) |i| f[i] = pair(body[i * 2 ..]) orelse return null;
    const extra = body.len / 2 - 4;
    const y = if (year_first) f[0..extra] else f[4..][0..extra];
    const d = if (year_first) f[extra..][0..4] else f[0..4];
    const year = switch (extra) {
        0 => zone.tm(now).year,
        1 => y[0] + @as(i64, if (y[0] < 69) 2000 else 1900),
        else => y[0] * 100 + y[1],
    };
    if (d[0] < 1 or d[0] > 12 or d[1] < 1 or d[1] > time.daysInMonth(year, @intCast(d[0])) or d[2] > 23 or d[3] > 59) return null;
    const wall = time.daysFromCivil(year, @intCast(d[0]), d[1]) * 86400 + d[2] * 3600 + d[3] * 60;
    return .{ .sec = (zone.toUnix(wall) orelse return null) + sec };
}

fn pair(s: []const u8) ?i64 {
    if (s.len < 2 or !std.ascii.isDigit(s[0]) or !std.ascii.isDigit(s[1])) return null;
    return @as(i64, s[0] - '0') * 10 + (s[1] - '0');
}

test "digit stamps" {
    const now: Time = .{ .sec = 1700000000 };
    try std.testing.expectEqual(1577934240, parseDigits("202001020304", true, now, .utc).?.sec);
    try std.testing.expectEqual(1577934245, parseDigits("2001020304.05", true, now, .utc).?.sec);
    try std.testing.expectEqual(1577934240, parseDigits("010203042020", false, now, .utc).?.sec);
    try std.testing.expectEqual(null, parseDigits("13320000", true, now, .utc));
    try std.testing.expectEqual(null, parseDigits("1", true, now, .utc));
}
