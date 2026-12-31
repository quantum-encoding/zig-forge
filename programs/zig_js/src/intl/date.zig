//! `Intl.DateTimeFormat`, in English and with the Gregorian calendar.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const date = @import("../builtins/date.zig");
const function = @import("../builtins/function.zig");
const common = @import("common.zig");
const Zone = @import("zone.zig").Zone;
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Parts = common.Parts;

const Digits = enum { @"2-digit", numeric };
const Text = enum { narrow, short, long };
const Month = enum { @"2-digit", numeric, narrow, short, long };
const Style = enum { full, long, medium, short };
const Cycle = enum { h11, h12, h23, h24 };
const ZoneName = enum { short, long, shortOffset, longOffset, shortGeneric, longGeneric };

pub const Need = enum { date, time, any };
pub const Default = enum { date, time, all };

const months = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const weekdays = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

pub const Format = struct {
    locale: common.Locale = .@"en-US",
    tail: common.Tail = .{},
    zone: Zone = .local,
    weekday: ?Text = null,
    era: ?Text = null,
    year: ?Digits = null,
    month: ?Month = null,
    day: ?Digits = null,
    period: ?Text = null,
    hour: ?Digits = null,
    minute: ?Digits = null,
    second: ?Digits = null,
    fraction: ?u16 = null,
    zone_name: ?ZoneName = null,
    /// One end of a range, which leaves to the other what both have in common.
    in_range: bool = false,
    /// Hours of two digits where the locale has them, whatever is asked of the minutes.
    padded: bool = false,
    cycle: Cycle = .h12,
    date_style: ?Style = null,
    time_style: ?Style = null,

    pub fn read(rt: *Runtime, locales: Value, given: Value, need: Need, default: Default) Error!Format {
        var asked: common.Name = .{};
        var f: Format = .{ .locale = try common.resolveTag(rt, locales, &asked) };
        const o = try common.options(rt, given, .loose);
        _ = try common.choice(rt, o, "localeMatcher", enum { lookup, @"best fit" }, .@"best fit");
        try common.wellFormed(rt, o, "calendar");
        try common.wellFormed(rt, o, "numberingSystem");
        const hour12 = try common.flag(rt, o, "hour12");
        const option = try common.maybe(rt, o, "hourCycle", Cycle);
        const keyword = if (hour12 == null) std.meta.stringToEnum(Cycle, asked.keyword("hc") orelse "") else null;
        const cycle = option orelse keyword;
        if (asked.keyword("ca")) |s| if (std.mem.eql(u8, s, "gregory")) f.tail.keep("ca", s);
        if (keyword) |x| if (cycle == x) f.tail.keep("hc", @tagName(x));
        f.tail.keepNumbers(&asked);
        const zone = try common.option(rt, o, "timeZone");
        if (zone != .undefined) {
            var buf: [64]u8 = undefined;
            const s = try common.bytes(rt, zone, &buf);
            f.zone = Zone.find(s) orelse return rt.throwRange("Invalid time zone specified: {s}", .{s});
        }
        f.weekday = try common.maybe(rt, o, "weekday", Text);
        f.era = try common.maybe(rt, o, "era", Text);
        f.year = try common.maybe(rt, o, "year", Digits);
        f.month = try common.maybe(rt, o, "month", Month);
        f.day = try common.maybe(rt, o, "day", Digits);
        f.period = try common.maybe(rt, o, "dayPeriod", Text);
        f.hour = try common.maybe(rt, o, "hour", Digits);
        f.minute = try common.maybe(rt, o, "minute", Digits);
        f.second = try common.maybe(rt, o, "second", Digits);
        f.fraction = try common.whole(rt, try common.option(rt, o, "fractionalSecondDigits"), "fractionalSecondDigits", 1, 3);
        f.zone_name = try common.maybe(rt, o, "timeZoneName", ZoneName);
        const some_date = f.weekday != null or f.year != null or f.month != null or f.day != null;
        const some_time = f.period != null or f.hour != null or f.minute != null or f.second != null or f.fraction != null;
        _ = try common.choice(rt, o, "formatMatcher", enum { basic, @"best fit" }, .@"best fit");
        f.date_style = try common.maybe(rt, o, "dateStyle", Style);
        f.time_style = try common.maybe(rt, o, "timeStyle", Style);
        const usual: Cycle = if (f.locale == .@"en-GB") .h23 else .h12;
        f.cycle = if (hour12) |b| (if (b) .h12 else .h23) else cycle orelse usual;
        if (f.date_style != null or f.time_style != null) {
            if (some_date or some_time or f.era != null or f.zone_name != null) return rt.throwType("Can't set an option for a part of a date when dateStyle or timeStyle is used", .{});
            if (need == .date and f.time_style != null) return rt.throwType("Invalid option : timeStyle", .{});
            if (need == .time and f.date_style != null) return rt.throwType("Invalid option : dateStyle", .{});
            f.expand();
            return f;
        }
        if (need != .time and some_date or need != .date and some_time) return f;
        if (default != .time) {
            f.year = .numeric;
            f.month = .numeric;
            f.day = .numeric;
        }
        if (default != .date) {
            f.hour = .numeric;
            f.minute = .numeric;
            f.second = .numeric;
        }
        return f;
    }

    /// The parts that `dateStyle` and `timeStyle` stand for.
    fn expand(f: *Format) void {
        if (f.date_style) |s| {
            f.year = if (s == .short and f.locale != .@"en-GB") .@"2-digit" else .numeric;
            f.day = .numeric;
            f.month = switch (s) {
                .full, .long => .long,
                .medium => .short,
                .short => .numeric,
            };
            if (s == .full) f.weekday = .long;
        }
        if (f.time_style) |s| {
            f.hour = .numeric;
            f.minute = .numeric;
            if (s != .short) f.second = .numeric;
            if (s == .full) f.zone_name = .long;
            if (s == .long) f.zone_name = .short;
        }
    }

    fn hasDate(f: *const Format) bool {
        return f.weekday != null or f.era != null or f.year != null or f.month != null or f.day != null;
    }

    fn hasTime(f: *const Format) bool {
        return f.period != null or f.hour != null or f.minute != null or f.second != null or f.fraction != null;
    }

    fn textMonth(f: *const Format) bool {
        return switch (f.month orelse return false) {
            .narrow, .short, .long => true,
            else => false,
        };
    }

    const At = struct { t: f64, x: date.Fields, offset: f64, summer: bool };

    fn at(f: *const Format, rt: *Runtime, t: f64) At {
        const o, const summer = f.zone.at(rt, t);
        return .{ .t = t, .x = date.fields(t + o), .offset = o, .summer = summer };
    }

    pub fn write(f: *const Format, p: *Parts, t: f64) Error!void {
        const a = f.at(p.rt, t);
        if (f.hasDate()) try f.writeDate(p, &a);
        if (f.hasTime()) {
            if (f.hasDate()) try p.add("literal", f.joint());
            try f.writeTime(p, &a, true);
        }
        if (f.zone_name) |z| {
            if (p.list.items.len > 0) try p.add("literal", if (f.hasTime()) " " else ", ");
            try f.writeZone(p, &a, z);
        }
    }

    /// Between a date and a time.
    fn joint(f: *const Format) []const u8 {
        if (f.month == .long and f.day != null) return " at ";
        if (f.month == null and f.year == null and f.day == null) return if (f.locale == .@"en-GB" and f.minute == null) ", " else " ";
        return ", ";
    }

    fn writeDate(f: *const Format, p: *Parts, a: *const At) Error!void {
        const x = &a.x;
        const british = f.locale == .@"en-GB";
        const words = f.textMonth();
        // Americans put a weekday behind a day that stands without its month.
        const behind = f.weekday != null and f.month == null and f.day != null and !british;
        if (behind) {
            try number(p, "day", x.day, f.day == .@"2-digit");
            try p.add("literal", " ");
        }
        if (f.weekday) |w| {
            try name(p, "weekday", weekdays[@intFromFloat(x.weekday)], w, 3);
            if (!behind and (f.month != null or f.day != null or f.year != null)) {
                const plain = british and f.day != null and f.year == null and !f.in_range;
                try p.add("literal", if (plain) " " else ", ");
            }
        }
        // Years before 1 count back from it.
        const before = x.year < 1;
        const year = if (before) 1 - x.year else x.year;
        const padded = british and f.month != null and !words and f.year != null or british and !words and f.month != null and f.day != null;
        const first: u8 = if (british) 'd' else 'm';
        for ([_]u8{ first, if (british) 'm' else 'd' }) |part| {
            const other = if (part == 'd') f.month != null else f.day != null;
            if (part != first and other and (if (part == 'd') f.day != null else f.month != null)) try p.add("literal", if (words) " " else "/");
            if (part == 'd') {
                if (f.day) |d| if (!behind) try number(p, "day", x.day, d == .@"2-digit" or padded);
            } else if (f.month) |m| switch (m) {
                .numeric, .@"2-digit" => try number(p, "month", x.month + 1, m == .@"2-digit" or padded),
                else => {
                    const i: usize = @intFromFloat(x.month);
                    try name(p, "month", months[i], @as(Text, switch (m) {
                        .narrow => .narrow,
                        .short => .short,
                        else => .long,
                    }), if (british and i == 8) 4 else 3);
                },
            };
        }
        if (f.year) |y| {
            const short = y == .@"2-digit" and f.era == null and (words or f.month == null);
            if (f.month != null or f.day != null) {
                try p.add("literal", if (f.month == null) " " else if (!words) "/" else if (!british and f.day != null) (if (short) ", ’" else ", ") else if (short) " ’" else " ");
            } else if (short) {
                if (f.weekday != null) try p.write(", ");
                try p.add("literal", "’");
            } else if (f.weekday != null) try p.add("literal", ", ");
            if (y == .@"2-digit") try number(p, "year", @mod(year, 100), true) else try number(p, "year", year, false);
        }
        if (f.era) |e| {
            if (f.year != null or f.month != null or f.day != null or f.weekday != null) try p.add("literal", " ");
            try p.add("era", switch (e) {
                .narrow => if (before) "B" else "A",
                .short => if (before) "BC" else "AD",
                .long => if (before) "Before Christ" else "Anno Domini",
            });
        }
    }

    /// `half`: whether to say which half of the day it is.
    fn writeTime(f: *const Format, p: *Parts, a: *const At, half: bool) Error!void {
        const x = &a.x;
        const twelve = f.cycle == .h11 or f.cycle == .h12;
        if (f.hour) |h| {
            const n: f64 = switch (f.cycle) {
                .h23 => x.hour,
                .h24 => if (x.hour == 0) 24 else x.hour,
                .h11 => @mod(x.hour, 12),
                .h12 => if (@mod(x.hour, 12) == 0) 12 else @mod(x.hour, 12),
            };
            // What asks for two digits of the minute alone gets one of the hour in Britain.
            const bare = f.locale == .@"en-GB" and !f.padded and f.minute == .@"2-digit" and f.second != .numeric and f.zone_name == null and (f.weekday == null or f.day != null or f.month != null or f.year != null);
            try number(p, "hour", n, h == .@"2-digit" or !twelve and !bare);
        }
        if (f.minute) |m| {
            if (f.hour != null) try p.add("literal", ":");
            try number(p, "minute", x.min, m == .@"2-digit" and f.second != null or f.hour != null or f.second != null);
        }
        if (f.second) |s| {
            if (f.minute != null or f.hour != null) try p.add("literal", ":");
            try number(p, "second", x.sec, s == .@"2-digit" and f.fraction != null or f.minute != null or f.hour != null);
        }
        if (f.fraction) |n| {
            if (f.second != null or f.minute != null or f.hour != null) try p.add("literal", ".");
            var buf: [8]u8 = undefined;
            const s = common.print(&buf, "{d:0>3}", .{@as(u32, @intFromFloat(x.ms))});
            try p.add("fractionalSecond", s[0..n]);
        }
        if (half and f.hour != null and twelve or f.period != null and f.hour == null) {
            if (p.list.items.len > 0 and (f.hour != null or f.minute != null or f.second != null)) try p.add("literal", " ");
            try p.add("dayPeriod", f.halfOf(x));
        }
    }

    fn halfOf(f: *const Format, x: *const date.Fields) []const u8 {
        if (f.period) |w| {
            if (x.hour == 12 and (f.minute == null or x.min == 0) and (f.second == null or x.sec == 0)) return if (w == .narrow) "n" else "noon";
            if (x.hour < 12) return "in the morning";
            if (x.hour < 18) return "in the afternoon";
            return if (x.hour < 21) "in the evening" else "at night";
        }
        if (f.locale == .@"en-GB") return if (x.hour < 12) "am" else "pm";
        return if (x.hour < 12) "AM" else "PM";
    }

    fn writeZone(f: *const Format, p: *Parts, a: *const At, how: ZoneName) Error!void {
        if (how == .short or how == .long or how == .shortGeneric or how == .longGeneric) {
            if (f.zone.abbreviation(p.rt, a.summer)) |s| if (zoneName(s, a.offset, f.locale)) |n| {
                // Greenwich Mean Time is the name of those that keep it all year: in the British
                // winter it is known by its abbreviation at most.
                var room: [64]u8 = undefined;
                const zone = f.zone.name(p.rt, &room);
                const london = std.mem.eql(u8, zone, "Europe/London");
                const winter = std.mem.eql(u8, s, "GMT") and (london or std.mem.eql(u8, zone, "Europe/Dublin"));
                if (how == .short and (if (winter) london and f.locale == .@"en-GB" else n.short)) return p.add("timeZoneName", s);
                if (how == .long and !winter) return p.add("timeZoneName", n.long);
            };
        }
        const m: i32 = @intFromFloat(a.offset / 60000);
        const full = how == .long or how == .longOffset or how == .longGeneric;
        var buf: [16]u8 = undefined;
        const sign: u8 = if (m < 0) '-' else '+';
        const hour = @abs(m) / 60;
        const minute = @abs(m) % 60;
        try p.add("timeZoneName", if (full)
            common.print(&buf, "GMT{c}{d:0>2}:{d:0>2}", .{ sign, hour, minute })
        else if (minute == 0)
            common.print(&buf, "GMT{c}{d}", .{ sign, hour })
        else
            common.print(&buf, "GMT{c}{d}:{d:0>2}", .{ sign, hour, minute }));
    }

    // Ranges ------------------------------------------------------------------------------

    fn writeRange(f: *const Format, p: *Parts, from: f64, to: f64) Error!void {
        const a = f.at(p.rt, from);
        const b = f.at(p.rt, to);
        const same_year = a.x.year == b.x.year;
        const same_month = same_year and a.x.month == b.x.month;
        const same_day = same_month and a.x.day == b.x.day;
        const start = p.list.items.len;
        if (same_day and f.hasTime() and f.hasDate()) {
            // One date, two times.
            try f.writeDate(p, &a);
            try p.add("literal", f.joint());
            mark(p, start, "shared");
        }
        if (same_day and f.hasTime()) {
            const half = f.hour != null and (f.cycle == .h11 or f.cycle == .h12) and std.mem.eql(u8, f.halfOf(&a.x), f.halfOf(&b.x));
            var n = p.list.items.len;
            var only = f.*;
            only.padded = true;
            try only.writeTime(p, &a, !half);
            mark(p, n, "startRange");
            n = p.list.items.len;
            try dash(p, if (f.locale == .@"en-GB") "–" else thin_dash);
            mark(p, n, "shared");
            n = p.list.items.len;
            if (half) only.period = null;
            try only.writeTime(p, &b, !half);
            mark(p, n, "endRange");
            n = p.list.items.len;
            if (half) {
                try p.add("literal", " ");
                try p.add("dayPeriod", f.halfOf(&b.x));
            }
            if (f.zone_name) |z| {
                try p.add("literal", " ");
                try f.writeZone(p, &b, z);
            }
            mark(p, n, "shared");
            return;
        }
        var left = f.*;
        if (f.hasTime()) {
            left.padded = true;
            // Times of two days say nothing without their dates.
            if (!f.hasDate()) {
                left.year = .numeric;
                left.month = .numeric;
                left.day = .numeric;
            }
        }
        var right = left;
        const british = f.locale == .@"en-GB";
        if (f.textMonth() and !f.hasTime() and f.zone_name == null and f.era == null and same_year) {
            // What both have in common is said once: the year last, the month where it comes first or last.
            left.year = null;
            left.in_range = f.year != null;
            if (same_month and f.weekday == null) if (british) {
                left.month = null;
            } else {
                right.month = null;
            };
        }
        if (right.month == null and f.month != null and right.year != null) {
            try left.write(p, from);
            mark(p, start, "shared");
            mark(p, start + 2, "startRange");
            var n = p.list.items.len;
            try dash(p, thin_dash);
            mark(p, n, "shared");
            n = p.list.items.len;
            try number(p, "day", b.x.day, f.day == .@"2-digit");
            mark(p, n, "endRange");
            n = p.list.items.len;
            try p.add("literal", ", ");
            try number(p, "year", if (right.year == .@"2-digit") @mod(b.x.year, 100) else b.x.year, right.year == .@"2-digit");
            mark(p, n, "shared");
            return;
        }
        try left.write(p, from);
        mark(p, start, "startRange");
        if (right.month == null and f.month != null) {
            mark(p, start, "shared");
            mark(p, start + 2, "startRange");
        }
        var n = p.list.items.len;
        try dash(p, thin_dash);
        mark(p, n, "shared");
        n = p.list.items.len;
        // Pieces of the second date must not melt into the dash.
        var q: Parts = .{ .rt = p.rt };
        defer q.deinit();
        try right.write(&q, to);
        try p.appendAll(&q);
        mark(p, n, "endRange");
        // What stands behind the second date alone belongs to both.
        if (left.month == null and f.month != null) mark(p, n + 1, "shared");
        if (left.in_range) mark(p, p.list.items.len - 2, "shared");
    }
};

const thin_dash = "\u{2009}–\u{2009}";

fn dash(p: *Parts, s: []const u8) Error!void {
    try p.write(s);
    try p.end("literal");
}

fn mark(p: *Parts, from: usize, source: []const u8) void {
    for (p.list.items[from..]) |*x| x.extra = source;
}

fn name(p: *Parts, kind: []const u8, s: []const u8, how: Text, short: usize) Error!void {
    try p.add(kind, switch (how) {
        .narrow => s[0..1],
        .short => s[0..@min(short, s.len)],
        .long => s,
    });
}

fn number(p: *Parts, kind: []const u8, x: f64, two: bool) Error!void {
    var buf: [16]u8 = undefined;
    const n: u32 = @intFromFloat(x);
    try p.add(kind, if (two) common.print(&buf, "{d:0>2}", .{n}) else common.print(&buf, "{d}", .{n}));
}

/// The names of zones that English has, by the database's abbreviation and the offset in hours.
const Named = struct { abbr: []const u8, hours: f64, long: []const u8, us: bool = false };
const zone_names = [_]Named{
    .{ .abbr = "UTC", .hours = 0, .long = "Coordinated Universal Time", .us = true },
    .{ .abbr = "EST", .hours = -5, .long = "Eastern Standard Time", .us = true },
    .{ .abbr = "EDT", .hours = -4, .long = "Eastern Daylight Time", .us = true },
    .{ .abbr = "CST", .hours = -6, .long = "Central Standard Time", .us = true },
    .{ .abbr = "CDT", .hours = -5, .long = "Central Daylight Time", .us = true },
    .{ .abbr = "MST", .hours = -7, .long = "Mountain Standard Time", .us = true },
    .{ .abbr = "MDT", .hours = -6, .long = "Mountain Daylight Time", .us = true },
    .{ .abbr = "PST", .hours = -8, .long = "Pacific Standard Time", .us = true },
    .{ .abbr = "PDT", .hours = -7, .long = "Pacific Daylight Time", .us = true },
    .{ .abbr = "AKST", .hours = -9, .long = "Alaska Standard Time", .us = true },
    .{ .abbr = "AKDT", .hours = -8, .long = "Alaska Daylight Time", .us = true },
    .{ .abbr = "HST", .hours = -10, .long = "Hawaii-Aleutian Standard Time", .us = true },
    .{ .abbr = "AST", .hours = -4, .long = "Atlantic Standard Time" },
    .{ .abbr = "ADT", .hours = -3, .long = "Atlantic Daylight Time" },
    .{ .abbr = "GMT", .hours = 0, .long = "Greenwich Mean Time" },
    .{ .abbr = "BST", .hours = 1, .long = "British Summer Time" },
    .{ .abbr = "IST", .hours = 1, .long = "Irish Standard Time" },
    .{ .abbr = "WET", .hours = 0, .long = "Western European Standard Time" },
    .{ .abbr = "WEST", .hours = 1, .long = "Western European Summer Time" },
    .{ .abbr = "CET", .hours = 1, .long = "Central European Standard Time" },
    .{ .abbr = "CEST", .hours = 2, .long = "Central European Summer Time" },
    .{ .abbr = "EET", .hours = 2, .long = "Eastern European Standard Time" },
    .{ .abbr = "EEST", .hours = 3, .long = "Eastern European Summer Time" },
    .{ .abbr = "MSK", .hours = 3, .long = "Moscow Standard Time" },
    .{ .abbr = "SAST", .hours = 2, .long = "South Africa Standard Time" },
    .{ .abbr = "IST", .hours = 5.5, .long = "India Standard Time" },
    .{ .abbr = "JST", .hours = 9, .long = "Japan Standard Time" },
    .{ .abbr = "KST", .hours = 9, .long = "Korean Standard Time" },
    .{ .abbr = "CST", .hours = 8, .long = "China Standard Time" },
    .{ .abbr = "HKT", .hours = 8, .long = "Hong Kong Standard Time" },
    .{ .abbr = "AWST", .hours = 8, .long = "Australian Western Standard Time" },
    .{ .abbr = "ACST", .hours = 9.5, .long = "Australian Central Standard Time" },
    .{ .abbr = "ACDT", .hours = 10.5, .long = "Australian Central Daylight Time" },
    .{ .abbr = "AEST", .hours = 10, .long = "Australian Eastern Standard Time" },
    .{ .abbr = "AEDT", .hours = 11, .long = "Australian Eastern Daylight Time" },
    .{ .abbr = "NZST", .hours = 12, .long = "New Zealand Standard Time" },
    .{ .abbr = "NZDT", .hours = 13, .long = "New Zealand Daylight Time" },
};

/// `short`: whether readers of the locale know the abbreviation. Americans know their own,
/// Britons those of Europe.
fn zoneName(abbr: []const u8, offset: f64, locale: common.Locale) ?struct { long: []const u8, short: bool } {
    for (&zone_names) |*z| if (z.hours * 3600000 == offset and std.mem.eql(u8, z.abbr, abbr)) {
        const european = z.hours >= 0 and z.hours <= 3 and !std.mem.eql(u8, abbr, "SAST") and !std.mem.eql(u8, abbr, "IST") and !std.mem.eql(u8, abbr, "MSK");
        const short = if (locale == .@"en-GB") european else z.us or std.mem.eql(u8, abbr, "GMT");
        return .{ .long = z.long, .short = short };
    };
    return null;
}

// For scripts -----------------------------------------------------------------------------

/// The moment a script gave, or the time it is.
fn momentOf(rt: *Runtime, x: Value) Error!f64 {
    if (x == .undefined) return date.now(rt);
    return check(rt, if (x == .object and x.object.data == .date) x.object.data.date else try rt.toNumber(x));
}

fn check(rt: *Runtime, x: f64) Error!f64 {
    const t = date.timeClip(x);
    return if (t != t) rt.throwRange("Invalid time value", .{}) else t;
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    return common.create(rt, c.new_target orelse c.func, .intl_date_time_format_prototype, .{ .date = try .read(rt, c.arg(0), c.arg(1), .any, .date) });
}

fn text(rt: *Runtime, f: *const Format, t: f64) Error!Value {
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    try f.write(&p, t);
    return p.string_();
}

fn formatGetter(rt: *Runtime, c: *const Call) Error!Value {
    _ = try common.self(rt, c.this, .date, "DateTimeFormat");
    return common.bound(rt, c.this.object, formatBound, 1);
}

fn formatBound(rt: *Runtime, c: *const Call) Error!Value {
    const t = try momentOf(rt, c.arg(0));
    return text(rt, &c.native().slots[0].object.data.intl.data.date, t);
}

fn formatToParts(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .date, "DateTimeFormat");
    const t = try momentOf(rt, c.arg(0));
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    try f.write(&p, t);
    return p.array(null);
}

/// Magic 1: as parts.
fn formatRange(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .date, "DateTimeFormat");
    if (c.arg(0) == .undefined or c.arg(1) == .undefined) return rt.throwType("startDate or endDate cannot be undefined", .{});
    const a = try rt.toNumber(c.arg(0));
    const b = try rt.toNumber(c.arg(1));
    const from = try check(rt, a);
    const to = try check(rt, b);
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    var q: Parts = .{ .rt = rt };
    defer q.deinit();
    try f.write(&p, from);
    try f.write(&q, to);
    if (std.mem.eql(u8, p.text.items, q.text.items)) {
        mark(&p, 0, "shared");
    } else {
        p.text.clearRetainingCapacity();
        p.list.clearRetainingCapacity();
        try f.writeRange(&p, from, to);
    }
    return if (c.native().magic == 1) p.array("source") else p.string_();
}

fn resolvedOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .date, "DateTimeFormat");
    const o = try rt.newObject();
    try common.putLocale(rt, o, f.locale, &f.tail);
    try common.putText(rt, o, "calendar", "gregory");
    try common.putText(rt, o, "numberingSystem", "latn");
    var buf: [64]u8 = undefined;
    try common.putText(rt, o, "timeZone", f.zone.name(rt, &buf));
    if (f.hour != null) {
        try common.putText(rt, o, "hourCycle", @tagName(f.cycle));
        try common.put(rt, o, "hour12", .{ .bool = f.cycle == .h11 or f.cycle == .h12 });
    }
    if (f.date_style == null and f.time_style == null) {
        inline for (.{ .{ "weekday", "weekday" }, .{ "era", "era" }, .{ "year", "year" }, .{ "month", "month" }, .{ "day", "day" }, .{ "dayPeriod", "period" } }) |x|
            if (@field(f, x[1])) |y| try common.putText(rt, o, x[0], @tagName(y));
        // As they are shown: beside an hour both take two digits.
        if (f.hour) |h| try common.putText(rt, o, "hour", if (f.cycle == .h23 or f.cycle == .h24) "2-digit" else @tagName(h));
        if (f.minute) |m| try common.putText(rt, o, "minute", if (f.hour != null or f.second != null) "2-digit" else @tagName(m));
        if (f.second) |s| try common.putText(rt, o, "second", if (f.hour != null or f.minute != null) "2-digit" else @tagName(s));
        if (f.fraction) |n| try common.put(rt, o, "fractionalSecondDigits", .num(n));
        if (f.zone_name) |z| try common.putText(rt, o, "timeZoneName", @tagName(z));
    }
    if (f.date_style) |s| try common.putText(rt, o, "dateStyle", @tagName(s));
    if (f.time_style) |s| try common.putText(rt, o, "timeStyle", @tagName(s));
    return .{ .object = o };
}

pub const methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = resolvedOptions },
    .{ .name = "formatToParts", .f = formatToParts, .len = 1 },
    .{ .name = "format", .f = formatGetter, .kind = .getter },
    .{ .name = "formatRange", .f = formatRange, .len = 2 },
    .{ .name = "formatRangeToParts", .f = formatRange, .len = 2, .magic = 1 },
};

/// `toLocaleString`, `toLocaleDateString` and `toLocaleTimeString` of dates.
pub fn toLocaleString(rt: *Runtime, t: f64, locales: Value, options: Value, need: Need, default: Default) Error!Value {
    if (t != t) return .{ .string = try rt.intern(.{ .latin1 = "Invalid Date" }) };
    const f: Format = try .read(rt, locales, options, need, default);
    return text(rt, &f, t);
}
