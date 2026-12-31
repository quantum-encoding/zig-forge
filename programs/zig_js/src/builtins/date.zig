//! Date. The clock and the local time zone come from the host; without them the clock stands
//! at the epoch and local time is UTC.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const number = @import("../number.zig");
const convert = @import("../convert.zig");
const function = @import("function.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

const day_ms = 86400000.0;
const nan = std.math.nan(f64);

pub fn days(y: f64, m: f64) f64 {
    // Days from the civil calendar, valid far beyond the Date range.
    const yy = if (m <= 1) y - 1 else y;
    const era = @floor(yy / 400);
    const yoe = yy - era * 400;
    const mp = @mod(m + 10, 12);
    const doy = @floor((153 * mp + 2) / 5);
    const doe = yoe * 365 + @floor(yoe / 4) - @floor(yoe / 100) + doy;
    return era * 146097 + doe - 719468;
}

fn makeDay(year: f64, month: f64, date: f64) f64 {
    if (!std.math.isFinite(year) or !std.math.isFinite(month) or !std.math.isFinite(date)) return nan;
    const y = @trunc(year);
    const m = @trunc(month);
    const ym = y + @floor(m / 12);
    if (@abs(ym) > 400000) return nan;
    return days(ym, @mod(m, 12)) + @trunc(date) - 1;
}

fn makeTime(h: f64, m: f64, s: f64, ms: f64) f64 {
    if (!std.math.isFinite(h) or !std.math.isFinite(m) or !std.math.isFinite(s) or !std.math.isFinite(ms)) return nan;
    return @trunc(h) * 3600000 + @trunc(m) * 60000 + @trunc(s) * 1000 + @trunc(ms);
}

fn makeDate(day: f64, time: f64) f64 {
    const t = day * day_ms + time;
    return if (std.math.isFinite(t)) t else nan;
}

pub fn timeClip(t: f64) f64 {
    if (!std.math.isFinite(t) or @abs(t) > 8.64e15) return nan;
    return @trunc(t) + 0.0;
}

pub const Fields = struct { year: f64, month: f64, day: f64, hour: f64, min: f64, sec: f64, ms: f64, weekday: f64 };

pub fn fields(t: f64) Fields {
    const d = @floor(t / day_ms);
    const r = t - d * day_ms;
    const z = d + 719468;
    const era = @floor(z / 146097);
    const doe = z - era * 146097;
    const yoe = @floor((doe - @floor(doe / 1460) + @floor(doe / 36524) - @floor(doe / 146096)) / 365);
    const doy = doe - (365 * yoe + @floor(yoe / 4) - @floor(yoe / 100));
    const mp = @floor((5 * doy + 2) / 153);
    const month = @mod(mp + 2, 12);
    return .{
        .year = yoe + era * 400 + @as(f64, if (month <= 1) 1 else 0),
        .month = month,
        .day = doy - @floor((153 * mp + 2) / 5) + 1,
        .hour = @floor(r / 3600000),
        .min = @mod(@floor(r / 60000), 60),
        .sec = @mod(@floor(r / 1000), 60),
        .ms = @mod(r, 1000),
        .weekday = @mod(d + 4, 7),
    };
}

/// Local offset from UTC in milliseconds.
pub fn offset(rt: *Runtime, t: f64, is_local: bool) f64 {
    const f = rt.host.tz_offset orelse return 0;
    const m = f(rt.host.ctx, t, is_local);
    return if (std.math.isFinite(m) and @abs(m) < 1440) @trunc(m) * 60000 else 0;
}

fn toLocal(rt: *Runtime, t: f64) f64 {
    return t + offset(rt, t, false);
}

fn toUtc(rt: *Runtime, t: f64) f64 {
    return if (std.math.isFinite(t)) t - offset(rt, t, true) else nan;
}

pub fn now(rt: *Runtime) f64 {
    return if (rt.host.now) |f| timeClip(@floor(f(rt.host.ctx))) else 0;
}

/// Year, month and optional parts, as the constructor and `Date.UTC` take them.
fn fromParts(rt: *Runtime, args: []const Value) Error!f64 {
    var p = [7]f64{ nan, 0, 1, 0, 0, 0, 0 };
    for (args[0..@min(args.len, 7)], 0..) |x, i| p[i] = try rt.toNumber(x);
    const y = @trunc(p[0]);
    if (y >= 0 and y <= 99) p[0] = 1900 + y;
    return makeDate(makeDay(p[0], p[1], p[2]), makeTime(p[3], p[4], p[5], p[6]));
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return .{ .string = try format(rt, now(rt), .full) };
    const t = if (c.args.len == 0) now(rt) else if (c.args.len == 1) blk: {
        const x = c.args[0];
        if (x == .object and x.object.data == .date) break :blk x.object.data.date;
        const p = try rt.toPrimitive(x, .default);
        if (p == .string) break :blk parseText(rt, try p.string.view(rt));
        break :blk timeClip(try rt.toNumber(p));
    } else timeClip(toUtc(rt, try fromParts(rt, c.args)));
    return .{ .object = try Object.create(rt, try function.prototypeFor(rt, nt, .date_prototype), .{ .date = t }) };
}

fn nowFn(rt: *Runtime, _: *const Call) Error!Value {
    return .{ .number = now(rt) };
}

fn parseFn(rt: *Runtime, c: *const Call) Error!Value {
    const s = try rt.toStr(c.arg(0));
    return .{ .number = parseText(rt, try s.view(rt)) };
}

fn utc(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .number = timeClip(try fromParts(rt, c.args)) };
}

pub const statics = [_]Def{
    .{ .name = "now", .f = nowFn },
    .{ .name = "parse", .f = parseFn, .len = 1 },
    .{ .name = "UTC", .f = utc, .len = 7 },
};

// Parsing ---------------------------------------------------------------------------------

const Scan = struct {
    s: []const u8,
    i: usize = 0,

    fn eat(p: *Scan, c: u8) bool {
        if (p.i >= p.s.len or p.s[p.i] != c) return false;
        p.i += 1;
        return true;
    }
    fn digits(p: *Scan, n: usize) ?f64 {
        if (p.i + n > p.s.len) return null;
        var x: f64 = 0;
        for (p.s[p.i..][0..n]) |c| {
            if (c < '0' or c > '9') return null;
            x = x * 10 + @as(f64, @floatFromInt(c - '0'));
        }
        p.i += n;
        return x;
    }
    fn done(p: *const Scan) bool {
        return p.i == p.s.len;
    }
};

fn parseText(rt: *Runtime, w: string.View) f64 {
    var buf: [128]u8 = undefined;
    if (w.len() > buf.len) return nan;
    for (0..w.len()) |i| {
        if (w.at(i) >= 0x80) return nan;
        buf[i] = @intCast(w.at(i));
    }
    const s = buf[0..w.len()];
    return parseIso(rt, s) orelse parseLoose(rt, s) orelse nan;
}

/// The Date Time String Format.
fn parseIso(rt: *Runtime, s: []const u8) ?f64 {
    var p: Scan = .{ .s = s };
    var year: f64 = undefined;
    if (p.eat('+')) {
        year = p.digits(6) orelse return null;
    } else if (p.eat('-')) {
        year = p.digits(6) orelse return null;
        if (year == 0) return nan;
        year = -year;
    } else year = p.digits(4) orelse return null;
    var month: f64 = 1;
    var day: f64 = 1;
    if (p.eat('-')) {
        month = p.digits(2) orelse return null;
        if (p.eat('-')) day = p.digits(2) orelse return null;
    }
    var time: f64 = 0;
    var local = false;
    var shift: f64 = 0;
    if (p.eat('T')) {
        const h = p.digits(2) orelse return null;
        if (!p.eat(':')) return null;
        const m = p.digits(2) orelse return null;
        var sec: f64 = 0;
        var ms: f64 = 0;
        if (p.eat(':')) {
            sec = p.digits(2) orelse return null;
            if (p.eat('.')) {
                var scale: f64 = 100;
                var n: usize = 0;
                while (p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '9') : (p.i += 1) {
                    ms += @as(f64, @floatFromInt(p.s[p.i] - '0')) * scale;
                    scale /= 10;
                    n += 1;
                }
                if (n == 0) return null;
                ms = @floor(ms + 1e-6);
            }
        }
        if (h > 24 or m > 59 or sec > 59 or (h == 24 and (m > 0 or sec > 0 or ms > 0))) return nan;
        time = makeTime(h, m, sec, ms);
        if (p.eat('Z')) {} else if (p.i < p.s.len and (p.s[p.i] == '+' or p.s[p.i] == '-')) {
            const sign: f64 = if (p.s[p.i] == '-') -1 else 1;
            p.i += 1;
            const oh = p.digits(2) orelse return null;
            if (!p.eat(':')) return null;
            const om = p.digits(2) orelse return null;
            if (oh > 23 or om > 59) return nan;
            shift = sign * (oh * 60 + om) * 60000;
        } else local = true;
    }
    if (!p.done()) return null;
    if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month - 1)) return nan;
    const t = makeDate(makeDay(year, month - 1, day), time) - shift;
    return timeClip(if (local) toUtc(rt, t) else t);
}

fn daysInMonth(y: f64, m: f64) f64 {
    return days(y + @floor((m + 1) / 12), @mod(m + 1, 12)) - days(y, m);
}

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };

/// The formats toString and toUTCString write, with some slack: words and numbers in any
/// order a person would write a date.
fn parseLoose(rt: *Runtime, s: []const u8) ?f64 {
    var month: ?f64 = null;
    var nums: [3]f64 = undefined;
    var n: usize = 0;
    var time: f64 = 0;
    var shift: ?f64 = null;
    var neg = false;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (std.ascii.isAlphabetic(c)) {
            const a = i;
            while (i < s.len and std.ascii.isAlphabetic(s[i])) i += 1;
            const word = s[a..i];
            if (std.ascii.eqlIgnoreCase(word, "GMT") or std.ascii.eqlIgnoreCase(word, "UTC") or std.ascii.eqlIgnoreCase(word, "Z")) {
                shift = shift orelse 0;
                continue;
            }
            if (word.len < 3) return null;
            for (month_names, 0..) |m, k| if (std.ascii.eqlIgnoreCase(m, word[0..3])) {
                month = @floatFromInt(k);
                break;
            } else for (day_names) |d| {
                if (std.ascii.eqlIgnoreCase(d, word[0..3])) break;
            } else if (k + 1 == month_names.len) return null;
        } else if (c >= '0' and c <= '9') {
            var x: f64 = 0;
            const a = i;
            while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) x = x * 10 + @as(f64, @floatFromInt(s[i] - '0'));
            if (i < s.len and s[i] == ':') {
                var p: Scan = .{ .s = s, .i = i + 1 };
                const m = p.digits(2) orelse return null;
                const sec = if (p.eat(':')) p.digits(2) orelse return null else 0;
                if (x > 24 or m > 59 or sec > 59) return null;
                time = makeTime(x, m, sec, 0);
                i = p.i;
                continue;
            }
            if (n == 3) return null;
            nums[n] = if (neg and i - a >= 4) -x else x;
            n += 1;
            neg = false;
            if (i < s.len and s[i] == '/') i += 1;
        } else if ((c == '+' or c == '-') and shift != null) {
            var p: Scan = .{ .s = s, .i = i + 1 };
            const h = p.digits(2) orelse return null;
            _ = p.eat(':');
            const m = p.digits(2) orelse return null;
            shift = (h * 60 + m) * 60000 * @as(f64, if (c == '-') -1 else 1);
            i = p.i;
        } else if (c == '(') {
            while (i < s.len and s[i] != ')') i += 1;
            i += 1;
        } else {
            if (c != ' ' and c != ',' and c != '-') return null;
            neg = c == '-' and i > 0 and s[i - 1] == ' ';
            i += 1;
        }
    }
    var y: f64 = undefined;
    var d: f64 = undefined;
    if (month) |_| {
        if (n != 2) return null;
        d = nums[0];
        y = nums[1];
    } else {
        // month/day/year
        if (n != 3) return null;
        month = nums[0] - 1;
        d = nums[1];
        y = nums[2];
        if (month.? < 0 or month.? > 11) return null;
    }
    if (d < 1 or d > 31) return null;
    if (y >= 0 and y < 50) y += 2000 else if (y >= 50 and y < 100) y += 1900;
    const t = makeDate(makeDay(y, month.?, d), time);
    return timeClip(if (shift) |x| t - x else toUtc(rt, t));
}

// Formatting ------------------------------------------------------------------------------

const Style = enum(u32) { full, date, time, utc, iso };

fn writeYear(b: *string.Builder, y: f64) Error!void {
    if (y < 0) try b.unit('-');
    try b.print("{d:0>4}", .{@as(u64, @intFromFloat(@abs(y)))});
}

fn int(x: f64) u64 {
    return @intFromFloat(x);
}

fn format(rt: *Runtime, t: f64, style: Style) Error!*string.String {
    if (t != t) return string.fromLatin1(rt, "Invalid Date");
    var b: string.Builder = .init(rt);
    defer b.deinit();
    const local = style != .utc and style != .iso;
    const f = fields(if (local) toLocal(rt, t) else t);
    if (style == .iso) {
        if (f.year >= 0 and f.year <= 9999) try writeYear(&b, f.year) else {
            try b.unit(if (f.year < 0) '-' else '+');
            try b.print("{d:0>6}", .{int(@abs(f.year))});
        }
        try b.print("-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ int(f.month) + 1, int(f.day), int(f.hour), int(f.min), int(f.sec), int(f.ms) });
        return b.finish();
    }
    const dn = day_names[@intFromFloat(f.weekday)];
    const mn = month_names[@intFromFloat(f.month)];
    if (style == .utc) {
        try b.print("{s}, {d:0>2} {s} ", .{ dn, int(f.day), mn });
        try writeYear(&b, f.year);
        try b.unit(' ');
    } else if (style != .time) {
        try b.print("{s} {s} {d:0>2} ", .{ dn, mn, int(f.day) });
        try writeYear(&b, f.year);
        if (style == .date) return b.finish();
        try b.unit(' ');
    }
    try b.print("{d:0>2}:{d:0>2}:{d:0>2} GMT", .{ int(f.hour), int(f.min), int(f.sec) });
    if (style == .utc) return b.finish();
    const o = offset(rt, t, false) / 60000;
    try b.print("{c}{d:0>2}{d:0>2}", .{ @as(u8, if (o < 0) '-' else '+'), int(@floor(@abs(o) / 60)), int(@mod(@abs(o), 60)) });
    return b.finish();
}

// Methods ---------------------------------------------------------------------------------

fn self(rt: *Runtime, c: *const Call) Error!*Object {
    if (c.this == .object and c.this.object.data == .date) return c.this.object;
    return rt.throwType("this is not a Date object.", .{});
}

const Part = enum(u32) { year, month, date, day, hours, minutes, seconds, ms, legacy_year };

/// Magic: part << 1 | utc.
fn get(rt: *Runtime, c: *const Call) Error!Value {
    const t = (try self(rt, c)).data.date;
    if (t != t) return .nan;
    const f = fields(if (c.native().magic & 1 != 0) t else toLocal(rt, t));
    return .{ .number = switch (@as(Part, @enumFromInt(c.native().magic >> 1))) {
        .year => f.year,
        .month => f.month,
        .date => f.day,
        .day => f.weekday,
        .hours => f.hour,
        .minutes => f.min,
        .seconds => f.sec,
        .ms => f.ms,
        .legacy_year => f.year - 1900,
    } };
}

fn set(rt: *Runtime, c: *const Call) Error!Value {
    const o = try self(rt, c);
    const is_utc = c.native().magic & 1 != 0;
    const p: Part = @enumFromInt(c.native().magic >> 1);
    var t = o.data.date;
    // Arguments are converted even when the date is invalid.
    var a: [4]?f64 = @splat(null);
    const max: usize = switch (p) {
        .year => 3,
        .month => 2,
        .hours => 4,
        .minutes => 3,
        .seconds => 2,
        else => 1,
    };
    for (0..max) |i| if (i == 0 or i < c.args.len) {
        a[i] = try rt.toNumber(c.arg(i));
    };
    if (t != t) {
        if (p != .year and p != .legacy_year) return .nan;
        t = 0;
    } else if (!is_utc) t = toLocal(rt, t);
    var f = fields(t);
    switch (p) {
        .year => {
            f.year = a[0].?;
            f.month = a[1] orelse f.month;
            f.day = a[2] orelse f.day;
        },
        .legacy_year => {
            const y = @trunc(a[0].?);
            f.year = if (y >= 0 and y <= 99) y + 1900 else a[0].?;
        },
        .month => {
            f.month = a[0].?;
            f.day = a[1] orelse f.day;
        },
        .date => f.day = a[0].?,
        .hours => {
            f.hour = a[0].?;
            f.min = a[1] orelse f.min;
            f.sec = a[2] orelse f.sec;
            f.ms = a[3] orelse f.ms;
        },
        .minutes => {
            f.min = a[0].?;
            f.sec = a[1] orelse f.sec;
            f.ms = a[2] orelse f.ms;
        },
        .seconds => {
            f.sec = a[0].?;
            f.ms = a[1] orelse f.ms;
        },
        .ms => f.ms = a[0].?,
        .day => unreachable,
    }
    const r = makeDate(makeDay(f.year, f.month, f.day), makeTime(f.hour, f.min, f.sec, f.ms));
    o.data = .{ .date = timeClip(if (is_utc) r else toUtc(rt, r)) };
    return .{ .number = o.data.date };
}

fn getTime(rt: *Runtime, c: *const Call) Error!Value {
    return .{ .number = (try self(rt, c)).data.date };
}

fn setTime(rt: *Runtime, c: *const Call) Error!Value {
    const o = try self(rt, c);
    const t = timeClip(try rt.toNumber(c.arg(0)));
    o.data = .{ .date = t };
    return .{ .number = t };
}

fn timezone(rt: *Runtime, c: *const Call) Error!Value {
    const t = (try self(rt, c)).data.date;
    if (t != t) return .nan;
    return .{ .number = 0 - offset(rt, t, false) / 60000 };
}

/// Magic: which parts are asked for.
fn toLocale(rt: *Runtime, c: *const Call) Error!Value {
    const intl = @import("../intl/date.zig");
    const which: intl.Need = @enumFromInt(c.native().magic);
    return intl.toLocaleString(rt, (try self(rt, c)).data.date, c.arg(0), c.arg(1), which, switch (which) {
        .date => .date,
        .time => .time,
        .any => .all,
    });
}

fn print(rt: *Runtime, c: *const Call) Error!Value {
    const style: Style = @enumFromInt(c.native().magic);
    const t = (try self(rt, c)).data.date;
    if (style == .iso and t != t) return rt.throwRange("Invalid time value", .{});
    return .{ .string = try format(rt, t, style) };
}

fn toJson(rt: *Runtime, c: *const Call) Error!Value {
    const o = try rt.toObject(c.this);
    const p = try rt.toPrimitive(.{ .object = o }, .number);
    if (p == .number and !std.math.isFinite(p.number)) return .null;
    return rt.invoke(.{ .object = o }, rt.key(.toISOString), &.{});
}

pub fn toPrimitive(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object) return rt.throwType("Date.prototype[Symbol.toPrimitive] called on non-object", .{});
    const h = c.arg(0);
    const w = if (h == .string) try h.string.view(rt) else return rt.throwType("Invalid hint: {f}", .{rt.fmtValue(h)});
    const is_string = w.eqlAscii("string") or w.eqlAscii("default");
    if (!is_string and !w.eqlAscii("number")) return rt.throwType("Invalid hint: {f}", .{rt.fmtValue(h)});
    const order: [2]v.Key = if (is_string) .{ rt.key(.toString), rt.key(.valueOf) } else .{ rt.key(.valueOf), rt.key(.toString) };
    for (order) |k| {
        const f = try c.this.object.get(rt, k);
        if (!f.isCallable()) continue;
        const r = try rt.call(f, c.this, &.{});
        if (r != .object) return r;
    }
    return rt.throwType("Cannot convert object to primitive value", .{});
}

fn magicOf(p: Part, is_utc: bool) u32 {
    return @intFromEnum(p) << 1 | @intFromBool(is_utc);
}

pub const methods = blk: {
    const parts = .{
        .{ "FullYear", Part.year, 3 }, .{ "Month", Part.month, 2 },     .{ "Date", Part.date, 1 },            .{ "Day", Part.day, 0 },
        .{ "Hours", Part.hours, 4 },   .{ "Minutes", Part.minutes, 3 }, .{ "Seconds", Part.seconds, 2 }, .{ "Milliseconds", Part.ms, 1 },
    };
    var t: [64]Def = undefined;
    var n = 0;
    for (parts) |p| for (.{ false, true }) |u| {
        const infix = if (u) "UTC" else "";
        t[n] = .{ .name = "get" ++ infix ++ p[0], .f = get, .magic = magicOf(p[1], u) };
        n += 1;
        if (p[2] > 0) {
            t[n] = .{ .name = "set" ++ infix ++ p[0], .f = set, .len = p[2], .magic = magicOf(p[1], u) };
            n += 1;
        }
    };
    const rest = [_]Def{
        .{ .name = "getTime", .f = getTime },
        .{ .name = "getTimezoneOffset", .f = timezone },
        .{ .name = "getYear", .f = get, .magic = magicOf(.legacy_year, false) },
        .{ .name = "setTime", .f = setTime, .len = 1 },
        .{ .name = "setYear", .f = set, .len = 1, .magic = magicOf(.legacy_year, false) },
        .{ .name = "toDateString", .f = print, .magic = @intFromEnum(Style.date) },
        .{ .name = "toISOString", .f = print, .magic = @intFromEnum(Style.iso) },
        .{ .name = "toJSON", .f = toJson, .len = 1 },
        .{ .name = "toLocaleDateString", .f = toLocale, .magic = 0 },
        .{ .name = "toLocaleString", .f = toLocale, .magic = 2 },
        .{ .name = "toLocaleTimeString", .f = toLocale, .magic = 1 },
        .{ .name = "toString", .f = print, .magic = @intFromEnum(Style.full) },
        .{ .name = "toTimeString", .f = print, .magic = @intFromEnum(Style.time) },
        .{ .name = "toUTCString", .f = print, .magic = @intFromEnum(Style.utc) },
        .{ .name = "valueOf", .f = getTime },
    };
    for (rest) |d| {
        t[n] = d;
        n += 1;
    }
    const out = t[0..n].*;
    break :blk out;
};
