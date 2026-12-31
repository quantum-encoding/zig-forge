//! `Intl.NumberFormat` and `Intl.PluralRules`, in English.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const digits_of = @import("../number.zig");
const function = @import("../builtins/function.zig");
const common = @import("common.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Parts = common.Parts;

const nbsp = "\u{a0}";

/// The most digits that take part in rounding by an increment.
const max_step_digits = 36;

const Mode = enum { ceil, floor, expand, trunc, halfCeil, halfFloor, halfExpand, halfTrunc, halfEven };
const Priority = enum { auto, morePrecision, lessPrecision };
const Rounding = enum { fraction, significant, more, less };

/// How many digits are shown: SetNumberFormatDigitOptions.
pub const Digits = struct {
    min_int: u16 = 1,
    min_frac: u16 = 0,
    max_frac: u16 = 3,
    min_sig: u16 = 1,
    max_sig: u16 = 21,
    how: Rounding = .fraction,
    step: u16 = 1,
    mode: Mode = .halfExpand,
    strip: bool = false,
    /// The priority as asked for, for `resolvedOptions`.
    priority: Priority = .auto,

    fn read(rt: *Runtime, o: ?*Object, min_default: u16, max_default: u16, compact: bool) Error!Digits {
        var d: Digits = .{};
        d.min_int = try common.whole(rt, try common.option(rt, o, "minimumIntegerDigits"), "minimumIntegerDigits", 1, 21) orelse 1;
        const min_frac = try common.option(rt, o, "minimumFractionDigits");
        const max_frac = try common.option(rt, o, "maximumFractionDigits");
        const min_sig = try common.option(rt, o, "minimumSignificantDigits");
        const max_sig = try common.option(rt, o, "maximumSignificantDigits");
        d.step = try common.whole(rt, try common.option(rt, o, "roundingIncrement"), "roundingIncrement", 1, 5000) orelse 1;
        if (std.mem.indexOfScalar(u16, &.{ 1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000, 2000, 2500, 5000 }, d.step) == null) return rt.throwRange("roundingIncrement value is out of range", .{});
        d.mode = try common.choice(rt, o, "roundingMode", Mode, .halfExpand);
        d.priority = try common.choice(rt, o, "roundingPriority", Priority, .auto);
        d.strip = try common.choice(rt, o, "trailingZeroDisplay", enum { auto, stripIfInteger }, .auto) == .stripIfInteger;
        const max_or_min = if (d.step != 1) min_default else max_default;
        const has_sig = min_sig != .undefined or max_sig != .undefined;
        const has_frac = min_frac != .undefined or max_frac != .undefined;
        const need_sig = d.priority != .auto or has_sig;
        const need_frac = d.priority != .auto or !(has_sig or !has_frac and compact);
        if (need_sig and has_sig) {
            d.min_sig = try common.whole(rt, min_sig, "minimumSignificantDigits", 1, 21) orelse 1;
            d.max_sig = try common.whole(rt, max_sig, "maximumSignificantDigits", d.min_sig, 21) orelse 21;
        }
        if (need_frac) {
            d.min_frac = min_default;
            d.max_frac = max_or_min;
            if (has_frac) {
                const low = try common.whole(rt, min_frac, "minimumFractionDigits", 0, 100);
                const high = try common.whole(rt, max_frac, "maximumFractionDigits", 0, 100);
                if (low) |a| {
                    if (high) |b| if (a > b) return rt.throwRange("maximumFractionDigits value is out of range", .{});
                    d.min_frac = a;
                    d.max_frac = high orelse @max(max_or_min, a);
                } else {
                    d.max_frac = high.?;
                    d.min_frac = @min(min_default, high.?);
                }
            }
        }
        if (!need_sig and !need_frac) {
            d.min_frac = 0;
            d.max_frac = 0;
            d.min_sig = 1;
            d.max_sig = 2;
            d.how = .more;
            d.priority = .morePrecision;
        } else d.how = switch (d.priority) {
            .morePrecision => .more,
            .lessPrecision => .less,
            .auto => if (has_sig) .significant else .fraction,
        };
        if (d.step != 1) {
            if (d.how != .fraction) return rt.throwType("roundingIncrement cannot be used with significant digits or a rounding priority", .{});
            if (d.max_frac != d.min_frac) return rt.throwRange("With roundingIncrement the fraction digits must be equal", .{});
        }
        return d;
    }

    fn show(d: *const Digits, rt: *Runtime, o: *Object) Error!void {
        try common.put(rt, o, "minimumIntegerDigits", .num(d.min_int));
        if (d.how != .significant) {
            try common.put(rt, o, "minimumFractionDigits", .num(d.min_frac));
            try common.put(rt, o, "maximumFractionDigits", .num(d.max_frac));
        }
        if (d.how != .fraction) {
            try common.put(rt, o, "minimumSignificantDigits", .num(d.min_sig));
            try common.put(rt, o, "maximumSignificantDigits", .num(d.max_sig));
        }
    }

    fn showRounding(d: *const Digits, rt: *Runtime, o: *Object) Error!void {
        try common.put(rt, o, "roundingIncrement", .num(d.step));
        try common.putText(rt, o, "roundingMode", @tagName(d.mode));
        try common.putText(rt, o, "roundingPriority", @tagName(d.priority));
        try common.putText(rt, o, "trailingZeroDisplay", if (d.strip) "stripIfInteger" else "auto");
    }
};

// Decimal numbers -------------------------------------------------------------------------

/// A decimal number: 0.d1d2d3… times ten to the power of `point`. No digits: zero.
pub const Decimal = struct {
    gpa: std.mem.Allocator,
    d: std.ArrayList(u8) = .empty,
    point: i32 = 0,
    negative: bool = false,
    what: enum { finite, infinite, nan } = .finite,

    pub fn deinit(x: *Decimal) void {
        x.d.deinit(x.gpa);
    }

    pub fn fromFloat(rt: *Runtime, n: f64) Error!Decimal {
        var x: Decimal = .{ .gpa = rt.gpa, .negative = std.math.signbit(n) and n == n };
        if (n != n) x.what = .nan else if (std.math.isInf(n)) x.what = .infinite else {
            errdefer x.deinit();
            // The shortest digits that read back as this number, which is what a reader sees elsewhere.
            var buf: [160]u8 = undefined;
            try x.read(digits_of.toExponential(&buf, @abs(n), null));
        }
        return x;
    }

    /// Digits with an optional `.` and exponent.
    fn read(x: *Decimal, s: []const u8) Error!void {
        const e = std.mem.indexOfAny(u8, s, "eE") orelse s.len;
        var whole_digits: ?usize = null;
        for (s[0..e]) |c| {
            if (c == '.') whole_digits = x.d.items.len else try x.d.append(x.gpa, c);
        }
        const power: i32 = if (e < s.len) std.fmt.parseInt(i32, s[e + 1 ..], 10) catch (if (s[e + 1] == '-') -1_000_000_000 else 1_000_000_000) else 0;
        x.point = @as(i32, @intCast(whole_digits orelse x.d.items.len)) +| power;
        x.trim();
    }

    fn trim(x: *Decimal) void {
        while (x.d.items.len > 0 and x.d.items[x.d.items.len - 1] == '0') x.d.items.len -= 1;
        var n: usize = 0;
        while (n < x.d.items.len and x.d.items[n] == '0') n += 1;
        if (n > 0) {
            std.mem.copyForwards(u8, x.d.items[0 .. x.d.items.len - n], x.d.items[n..]);
            x.d.items.len -= n;
            x.point -|= @intCast(n);
        }
        if (x.d.items.len == 0) x.point = 0;
    }

    pub fn isZero(x: *const Decimal) bool {
        return x.what == .finite and x.d.items.len == 0;
    }

    fn at(x: *const Decimal, i: i64) u8 {
        return if (i >= 0 and i < x.d.items.len) x.d.items[@intCast(i)] else '0';
    }

    fn copy(x: *const Decimal) Error!Decimal {
        var y = x.*;
        y.d = .empty;
        try y.d.appendSlice(x.gpa, x.d.items);
        return y;
    }

    /// Keep the digits down to ten to the power of `-places`, in steps of `step` of them.
    fn round(x: *Decimal, places: i32, step: u16, mode: Mode) Error!void {
        if (x.what != .finite or x.d.items.len == 0) return;
        const keep: i64 = @as(i64, x.point) + places;
        if (step != 1 and keep <= max_step_digits) return x.roundStep(places, step, mode);
        if (keep >= x.d.items.len) return;
        // What is cut off, against half of the last place kept.
        const next = x.at(keep);
        const rest = keep < 0 or keep + 1 < x.d.items.len;
        const half: std.math.Order = if (keep < 0 or next < '5') .lt else if (next > '5' or rest) .gt else .eq;
        const last = if (keep > 0) x.at(keep - 1) else '0';
        const up = away(mode, x.negative, half, (last - '0') % 2 == 1);
        x.d.items.len = @intCast(@max(0, keep));
        if (!up) return x.trim();
        var i = x.d.items.len;
        while (i > 0) {
            i -= 1;
            if (x.d.items[i] != '9') {
                x.d.items[i] += 1;
                return x.trim();
            }
            x.d.items[i] = '0';
        }
        // All nines, or nothing left: a one in front.
        x.d.clearRetainingCapacity();
        try x.d.append(x.gpa, '1');
        x.point = if (keep >= 0) x.point + 1 else 1 - places;
    }

    fn roundStep(x: *Decimal, places: i32, step: u16, mode: Mode) Error!void {
        const keep: i64 = @as(i64, x.point) + places;
        var n: u128 = 0;
        var i: i64 = 0;
        while (i < keep) : (i += 1) n = n * 10 + (x.at(i) - '0');
        const rest = keep < 0 or keep < x.d.items.len;
        const over = n % step;
        if (over == 0 and !rest) return;
        const half: std.math.Order = switch (std.math.order(over * 2, step)) {
            .eq => if (rest) .gt else .eq,
            else => |o| if (o == .lt and over * 2 + 1 == step and rest) blk: {
                // An odd step has its half between two digits.
                const next = if (keep < 0) '0' else x.at(keep);
                const more = keep >= 0 and keep + 1 < x.d.items.len;
                break :blk if (next < '5') .lt else if (next > '5' or more) .gt else .eq;
            } else o,
        };
        const up = away(mode, x.negative, half, (n / step) % 2 == 1);
        n = (n / step + @intFromBool(up)) * step;
        var buf: [48]u8 = undefined;
        const s = common.print(&buf, "{d}", .{n});
        x.d.clearRetainingCapacity();
        try x.d.appendSlice(x.gpa, s);
        x.point = @as(i32, @intCast(s.len)) - places;
        x.trim();
    }
};

/// Whether rounding goes away from zero. `half`: what is cut off against half a step.
fn away(mode: Mode, negative: bool, half: std.math.Order, odd: bool) bool {
    return switch (mode) {
        .expand => true,
        .trunc => false,
        .ceil => !negative,
        .floor => negative,
        else => switch (half) {
            .lt => false,
            .gt => true,
            .eq => switch (mode) {
                .halfExpand => true,
                .halfTrunc => false,
                .halfCeil => !negative,
                .halfFloor => negative,
                .halfEven => odd,
                else => unreachable,
            },
        },
    };
}

/// Digits as they are shown: rounded, with the least number of places behind the point.
const Shown = struct {
    x: Decimal,
    places: i32,

    fn of(d: *const Digits, x: *const Decimal) Error!Shown {
        var y = try x.copy();
        errdefer y.deinit();
        if (y.what != .finite) return .{ .x = y, .places = 0 };
        // The places that so many significant digits reach.
        const lead: i32 = if (y.d.items.len == 0) 1 else y.point;
        const sig: i32 = @as(i32, d.max_sig) -| lead;
        const by_sig = switch (d.how) {
            .fraction => false,
            .significant => true,
            .more => sig > d.max_frac,
            .less => sig <= d.max_frac,
        };
        if (by_sig) {
            try y.round(sig, 1, d.mode);
            const at: i32 = if (y.d.items.len == 0) 1 else y.point;
            return shownOf(y, @max(0, @as(i32, d.min_sig) -| at), d.strip);
        }
        try y.round(d.max_frac, d.step, d.mode);
        return shownOf(y, d.min_frac, d.strip);
    }
};

fn shownOf(y: Decimal, least: i32, strip: bool) Shown {
    const have: i32 = @as(i32, @intCast(y.d.items.len)) -| y.point;
    const none = have <= 0;
    return .{ .x = y, .places = if (strip and none) 0 else @max(least, have, 0) };
}

// The formatter ---------------------------------------------------------------------------

const Style = enum { decimal, percent, currency, unit };
const Notation = enum { standard, scientific, engineering, compact };
const Grouping = enum { always, auto, min2, never };
const Sign = enum { auto, never, always, exceptZero, negative };
const Width = enum { short, narrow, long };

pub const Format = struct {
    locale: common.Locale = .@"en-US",
    tail: common.Tail = .{},
    /// Of a range: its words are those for more than one.
    many: bool = false,
    style: Style = .decimal,
    currency: [3]u8 = .{ 0, 0, 0 },
    currency_display: enum { code, symbol, narrowSymbol, name } = .symbol,
    accounting: bool = false,
    /// Places in `units`, for `per` too.
    unit: ?u8 = null,
    per: ?u8 = null,
    unit_display: Width = .short,
    notation: Notation = .standard,
    long: bool = false,
    grouping: Grouping = .auto,
    sign: Sign = .auto,
    digits: Digits = .{},

    pub fn read(rt: *Runtime, locales: Value, given: Value) Error!Format {
        var asked: common.Name = .{};
        var f: Format = .{ .locale = try common.resolveTag(rt, locales, &asked) };
        f.tail.keepNumbers(&asked);
        const o = try common.options(rt, given, .loose);
        _ = try common.choice(rt, o, "localeMatcher", enum { lookup, @"best fit" }, .@"best fit");
        try common.wellFormed(rt, o, "numberingSystem");
        f.style = try common.choice(rt, o, "style", Style, .decimal);
        var buf: [64]u8 = undefined;
        const code = try common.textOption(rt, o, "currency", &buf);
        if (code) |s| {
            if (s.len != 3 or !std.ascii.isAlphabetic(s[0]) or !std.ascii.isAlphabetic(s[1]) or !std.ascii.isAlphabetic(s[2])) return rt.throwRange("Invalid currency code : {s}", .{s});
            for (&f.currency, s) |*a, b| a.* = std.ascii.toUpper(b);
        } else if (f.style == .currency) return rt.throwType("Currency code is required with currency style.", .{});
        f.currency_display = try common.choice(rt, o, "currencyDisplay", @TypeOf(f.currency_display), .symbol);
        f.accounting = try common.choice(rt, o, "currencySign", enum { standard, accounting }, .standard) == .accounting;
        const unit = try common.textOption(rt, o, "unit", &buf);
        if (unit) |s| {
            const per = std.mem.indexOf(u8, s, "-per-");
            f.unit = unitOf(if (per) |i| s[0..i] else s) orelse return rt.throwRange("Invalid unit argument for Intl.NumberFormat() '{s}'", .{s});
            if (per) |i| f.per = unitOf(s[i + 5 ..]) orelse return rt.throwRange("Invalid unit argument for Intl.NumberFormat() '{s}'", .{s});
        } else if (f.style == .unit) return rt.throwType("Unit is required with unit style.", .{});
        f.unit_display = try common.choice(rt, o, "unitDisplay", Width, .short);
        f.notation = try common.choice(rt, o, "notation", Notation, .standard);
        const cents = if (f.style == .currency and f.notation == .standard) placesOf(&f.currency) else 0;
        f.digits = try .read(rt, o, cents, if (f.style == .currency and f.notation == .standard) cents else if (f.style == .percent) 0 else 3, f.notation == .compact);
        f.long = try common.choice(rt, o, "compactDisplay", enum { short, long }, .short) == .long;
        const g = try common.option(rt, o, "useGrouping");
        const usual: Grouping = if (f.notation == .compact) .min2 else .auto;
        f.grouping = switch (g) {
            .undefined => usual,
            .bool => |b| if (b) .always else .never,
            else => if (!rt.toBoolean(g)) .never else blk: {
                const s = try common.bytes(rt, g, &buf);
                // The strings "true" and "false" ask for nothing.
                if (std.mem.eql(u8, s, "true") or std.mem.eql(u8, s, "false")) break :blk usual;
                const x = std.meta.stringToEnum(Grouping, s) orelse .never;
                break :blk if (x == .never) return rt.throwRange("Value {s} out of range for Intl.NumberFormat options property useGrouping", .{s}) else x;
            },
        };
        f.sign = try common.choice(rt, o, "signDisplay", Sign, .auto);
        return f;
    }

    /// Append `value` to `p`.
    pub fn write(f: *const Format, p: *Parts, value: *const Decimal) Error!void {
        var x = try value.copy();
        defer x.deinit();
        if (f.style == .percent and x.d.items.len > 0) x.point +|= 2;
        var power: i32 = 0;
        if (x.what == .finite and x.d.items.len > 0) {
            power = f.powerOf(x.point - 1);
            // Rounding may lift a number to the next name: 999,999 is 1M.
            var y = try x.copy();
            y.point -= power;
            var s = Shown.of(&f.digits, &y) catch |e| {
                y.deinit();
                return e;
            };
            y.deinit();
            defer s.x.deinit();
            if (s.x.d.items.len > 0) {
                const again = f.powerOf(s.x.point - 1 + power);
                if (again > power) power = again;
            }
            x.point -= power;
        }
        var s = try Shown.of(&f.digits, &x);
        defer s.x.deinit();
        const zero = s.x.isZero();
        const minus = s.x.negative and switch (f.sign) {
            .never => false,
            .auto, .always => true,
            .exceptZero, .negative => !zero,
        };
        const plus = !s.x.negative and switch (f.sign) {
            .always => true,
            .exceptZero => !zero and s.x.what != .nan,
            else => false,
        } or s.x.what == .nan and f.sign == .always;
        const brackets = minus and f.accounting and f.style == .currency and f.currency_display != .name;
        if (brackets) try p.add("literal", "(");
        if (minus and !brackets) try p.add("minusSign", "-");
        if (plus) try p.add("plusSign", "+");
        // One of it, for the words behind: exactly "1", without places.
        const one = !f.many and s.x.what == .finite and power == 0 and s.places == 0 and s.x.d.items.len == 1 and s.x.d.items[0] == '1' and s.x.point == 1;
        const name = if (f.style == .currency) f.symbol() else "";
        if (f.style == .currency and f.currency_display != .name) {
            try p.add("currency", name);
            // A name in letters keeps away from the digits.
            const end = name[name.len - 1];
            if (std.ascii.isAlphabetic(end) or end == '.' or std.mem.endsWith(u8, name, "ł") or std.mem.endsWith(u8, name, "č")) try p.add("literal", nbsp);
        }
        const unit_ahead = f.style == .unit and f.per == null and f.unit_display != .long and units[f.unit.?].ahead;
        if (unit_ahead) try p.add("unit", units[f.unit.?].short[0]);
        switch (s.x.what) {
            .nan => try p.add("nan", "NaN"),
            .infinite => try p.add("infinity", "∞"),
            .finite => {
                try f.number(p, &s);
                try f.exponent(p, power);
            },
        }
        switch (f.style) {
            .decimal => {},
            .percent => try p.add("percentSign", "%"),
            .currency => if (f.currency_display == .name) {
                try p.add("literal", " ");
                try p.add("currency", nameOf(&f.currency, one) orelse &f.currency);
            },
            .unit => if (!unit_ahead) try f.unitBehind(p, one),
        }
        if (brackets) try p.add("literal", ")");
    }

    /// What ten is raised to in front of a number whose first digit stands for ten to the `e`.
    fn powerOf(f: *const Format, e: i32) i32 {
        return switch (f.notation) {
            .standard => 0,
            .scientific => e,
            .engineering => @divFloor(e, 3) * 3,
            .compact => if (e < 3) 0 else @min(12, @divFloor(e, 3) * 3),
        };
    }

    fn number(f: *const Format, p: *Parts, s: *const Shown) Error!void {
        const x = &s.x;
        const n: i64 = @max(x.point, f.digits.min_int, @intFromBool(x.point <= 0));
        try p.rt.tick(@intCast(@divFloor(n + s.places, 8) + 1));
        const least: i64 = if (f.grouping == .min2) 5 else 4;
        const grouped = f.grouping != .never and n >= least and (f.notation == .standard or f.notation == .compact);
        var i: i64 = n;
        while (i > 0) : (i -= 1) {
            try p.write(&.{x.at(x.point - i)});
            if (grouped and i > 1 and @mod(i - 1, 3) == 0) {
                try p.end("integer");
                try p.add("group", ",");
            }
        }
        try p.end("integer");
        if (s.places == 0) return;
        try p.add("decimal", ".");
        i = 0;
        while (i < s.places) : (i += 1) try p.write(&.{x.at(@as(i64, x.point) + i)});
        try p.end("fraction");
    }

    fn exponent(f: *const Format, p: *Parts, power: i32) Error!void {
        switch (f.notation) {
            .standard => {},
            .compact => if (power > 0) {
                const i: usize = @intCast(@divExact(power, 3) - 1);
                if (f.long and f.style != .currency) {
                    try p.add("literal", " ");
                    try p.add("compact", ([_][]const u8{ "thousand", "million", "billion", "trillion" })[i]);
                } else if (f.locale == .@"en-GB") {
                    try p.add("compact", ([_][]const u8{ "k", "m", "bn", "tn" })[i]);
                } else try p.add("compact", ([_][]const u8{ "K", "M", "B", "T" })[i]);
            },
            .scientific, .engineering => {
                try p.add("exponentSeparator", "E");
                if (power < 0) try p.add("exponentMinusSign", "-");
                var buf: [16]u8 = undefined;
                try p.add("exponentInteger", common.print(&buf, "{d}", .{@abs(power)}));
            },
        }
    }

    fn unitBehind(f: *const Format, p: *Parts, one: bool) Error!void {
        const u = &units[f.unit.?];
        const i: usize = @intFromBool(!one);
        const s = switch (f.unit_display) {
            .long => u.long[i],
            .short => u.short[i],
            .narrow => u.narrow orelse u.short[i],
        };
        const close = u.close or f.unit_display == .narrow;
        if (f.per) |q| {
            const w = &units[q];
            if (f.unit_display == .long) {
                try p.add("literal", " ");
                try p.write(s);
                try p.write(" per ");
                try p.write(w.long[0]);
                return p.end("unit");
            }
            // Speed and use of fuel have short names of their own.
            const own = for (pairs) |x| {
                if (std.mem.eql(u8, x[0], u.name) and std.mem.eql(u8, x[1], w.name)) break x[2];
            } else null;
            if (!close or own != null and f.unit_display == .short) try p.add("literal", " ");
            if (own) |x| return p.add("unit", x);
            try p.write(s);
            try p.write("/");
            try p.write(w.narrow orelse w.short[0]);
            return p.end("unit");
        }
        if (f.unit_display == .long or !close) try p.add("literal", " ");
        try p.add("unit", s);
    }

    fn symbol(f: *const Format) []const u8 {
        if (f.currency_display == .code or f.currency_display == .name) return &f.currency;
        const c = currencyOf(&f.currency) orelse return &f.currency;
        if (f.currency_display == .narrowSymbol) return if (c.narrow.len > 0) c.narrow else c.symbol;
        if (f.locale == .@"en-GB" and std.mem.eql(u8, c.code, "USD")) return "US$";
        return c.symbol;
    }
};

// Currencies ------------------------------------------------------------------------------

const Currency = struct { code: []const u8, symbol: []const u8, narrow: []const u8 = "", one: []const u8, many: []const u8 };

/// Those with a sign or a name of their own in English; others go by their code.
const currencies = [_]Currency{
    .{ .code = "USD", .symbol = "$", .one = "US dollar", .many = "US dollars" },
    .{ .code = "EUR", .symbol = "€", .one = "euro", .many = "euros" },
    .{ .code = "GBP", .symbol = "£", .one = "British pound", .many = "British pounds" },
    .{ .code = "JPY", .symbol = "¥", .one = "Japanese yen", .many = "Japanese yen" },
    .{ .code = "CNY", .symbol = "CN¥", .narrow = "¥", .one = "Chinese yuan", .many = "Chinese yuan" },
    .{ .code = "INR", .symbol = "₹", .one = "Indian rupee", .many = "Indian rupees" },
    .{ .code = "KRW", .symbol = "₩", .one = "South Korean won", .many = "South Korean won" },
    .{ .code = "CAD", .symbol = "CA$", .narrow = "$", .one = "Canadian dollar", .many = "Canadian dollars" },
    .{ .code = "AUD", .symbol = "A$", .narrow = "$", .one = "Australian dollar", .many = "Australian dollars" },
    .{ .code = "NZD", .symbol = "NZ$", .narrow = "$", .one = "New Zealand dollar", .many = "New Zealand dollars" },
    .{ .code = "MXN", .symbol = "MX$", .narrow = "$", .one = "Mexican peso", .many = "Mexican pesos" },
    .{ .code = "BRL", .symbol = "R$", .one = "Brazilian real", .many = "Brazilian reals" },
    .{ .code = "HKD", .symbol = "HK$", .narrow = "$", .one = "Hong Kong dollar", .many = "Hong Kong dollars" },
    .{ .code = "TWD", .symbol = "NT$", .narrow = "$", .one = "New Taiwan dollar", .many = "New Taiwan dollars" },
    .{ .code = "ILS", .symbol = "₪", .one = "Israeli new shekel", .many = "Israeli new shekels" },
    .{ .code = "VND", .symbol = "₫", .one = "Vietnamese dong", .many = "Vietnamese dong" },
    .{ .code = "PHP", .symbol = "₱", .one = "Philippine peso", .many = "Philippine pesos" },
    .{ .code = "CHF", .symbol = "CHF", .narrow = "Fr.", .one = "Swiss franc", .many = "Swiss francs" },
    .{ .code = "SEK", .symbol = "SEK", .narrow = "kr", .one = "Swedish krona", .many = "Swedish kronor" },
    .{ .code = "NOK", .symbol = "NOK", .narrow = "kr", .one = "Norwegian krone", .many = "Norwegian kroner" },
    .{ .code = "DKK", .symbol = "DKK", .narrow = "kr", .one = "Danish krone", .many = "Danish kroner" },
    .{ .code = "ISK", .symbol = "ISK", .narrow = "kr", .one = "Icelandic króna", .many = "Icelandic krónur" },
    .{ .code = "PLN", .symbol = "PLN", .narrow = "zł", .one = "Polish zloty", .many = "Polish zlotys" },
    .{ .code = "CZK", .symbol = "CZK", .narrow = "Kč", .one = "Czech koruna", .many = "Czech korunas" },
    .{ .code = "HUF", .symbol = "HUF", .narrow = "Ft", .one = "Hungarian forint", .many = "Hungarian forints" },
    .{ .code = "RON", .symbol = "RON", .narrow = "lei", .one = "Romanian leu", .many = "Romanian lei" },
    .{ .code = "TRY", .symbol = "TRY", .narrow = "₺", .one = "Turkish lira", .many = "Turkish Lira" },
    .{ .code = "UAH", .symbol = "UAH", .narrow = "₴", .one = "Ukrainian hryvnia", .many = "Ukrainian hryvnias" },
    .{ .code = "RUB", .symbol = "RUB", .narrow = "₽", .one = "Russian ruble", .many = "Russian rubles" },
    .{ .code = "ZAR", .symbol = "ZAR", .narrow = "R", .one = "South African rand", .many = "South African rand" },
    .{ .code = "SGD", .symbol = "SGD", .narrow = "$", .one = "Singapore dollar", .many = "Singapore dollars" },
    .{ .code = "THB", .symbol = "THB", .narrow = "฿", .one = "Thai baht", .many = "Thai baht" },
    .{ .code = "IDR", .symbol = "IDR", .narrow = "Rp", .one = "Indonesian rupiah", .many = "Indonesian rupiahs" },
    .{ .code = "MYR", .symbol = "MYR", .narrow = "RM", .one = "Malaysian ringgit", .many = "Malaysian ringgits" },
    .{ .code = "AED", .symbol = "AED", .one = "United Arab Emirates dirham", .many = "UAE dirhams" },
    .{ .code = "SAR", .symbol = "SAR", .one = "Saudi riyal", .many = "Saudi riyals" },
    .{ .code = "NGN", .symbol = "NGN", .narrow = "₦", .one = "Nigerian naira", .many = "Nigerian nairas" },
    .{ .code = "ARS", .symbol = "ARS", .narrow = "$", .one = "Argentine peso", .many = "Argentine pesos" },
    .{ .code = "CLP", .symbol = "CLP", .narrow = "$", .one = "Chilean peso", .many = "Chilean pesos" },
    .{ .code = "COP", .symbol = "COP", .narrow = "$", .one = "Colombian peso", .many = "Colombian pesos" },
};

pub fn currencyOf(code: []const u8) ?*const Currency {
    for (&currencies) |*c| if (std.mem.eql(u8, c.code, code)) return c;
    return null;
}

pub fn nameOf(code: []const u8, one: bool) ?[]const u8 {
    const c = currencyOf(code) orelse return null;
    return if (one) c.one else c.many;
}

/// CLDR: the digits of its minor unit that are in use.
fn placesOf(code: *const [3]u8) u16 {
    for ([_][]const u8{ "AFN", "ALL", "BIF", "CLP", "COP", "DJF", "GNF", "HUF", "IDR", "IQD", "IRR", "ISK", "JPY", "KMF", "KPW", "KRW", "LAK", "LBP", "MGA", "MMK", "PYG", "RWF", "SLL", "SOS", "SYP", "UGX", "UYI", "VND", "VUV", "XAF", "XOF", "XPF", "YER" }) |x| if (std.mem.eql(u8, x, code)) return 0;
    for ([_][]const u8{ "BHD", "JOD", "KWD", "LYD", "OMR", "TND" }) |x| if (std.mem.eql(u8, x, code)) return 3;
    for ([_][]const u8{ "CLF", "UYW" }) |x| if (std.mem.eql(u8, x, code)) return 4;
    return 2;
}

// Units -----------------------------------------------------------------------------------

/// Names for one and for more. `close`: no space before the short name.
const Unit = struct { name: []const u8, long: [2][]const u8, short: [2][]const u8, narrow: ?[]const u8 = null, close: bool = false, ahead: bool = false };

/// The units ECMA-402 sanctions.
const units = [_]Unit{
    .{ .name = "acre", .long = .{ "acre", "acres" }, .short = .{ "ac", "ac" } },
    .{ .name = "bit", .long = .{ "bit", "bits" }, .short = .{ "bit", "bit" } },
    .{ .name = "byte", .long = .{ "byte", "bytes" }, .short = .{ "byte", "byte" }, .narrow = "B" },
    .{ .name = "celsius", .long = .{ "degree Celsius", "degrees Celsius" }, .short = .{ "°C", "°C" }, .close = true },
    .{ .name = "centimeter", .long = .{ "centimeter", "centimeters" }, .short = .{ "cm", "cm" } },
    .{ .name = "day", .long = .{ "day", "days" }, .short = .{ "day", "days" }, .narrow = "d" },
    .{ .name = "degree", .long = .{ "degree", "degrees" }, .short = .{ "deg", "deg" }, .narrow = "°" },
    .{ .name = "fahrenheit", .long = .{ "degree Fahrenheit", "degrees Fahrenheit" }, .short = .{ "°F", "°F" }, .narrow = "°", .close = true },
    .{ .name = "fluid-ounce", .long = .{ "fluid ounce", "fluid ounces" }, .short = .{ "fl oz", "fl oz" }, .narrow = "fl oz" },
    .{ .name = "foot", .long = .{ "foot", "feet" }, .short = .{ "ft", "ft" }, .narrow = "′" },
    .{ .name = "gallon", .long = .{ "gallon", "gallons" }, .short = .{ "gal", "gal" } },
    .{ .name = "gigabit", .long = .{ "gigabit", "gigabits" }, .short = .{ "Gb", "Gb" } },
    .{ .name = "gigabyte", .long = .{ "gigabyte", "gigabytes" }, .short = .{ "GB", "GB" } },
    .{ .name = "gram", .long = .{ "gram", "grams" }, .short = .{ "g", "g" } },
    .{ .name = "hectare", .long = .{ "hectare", "hectares" }, .short = .{ "ha", "ha" } },
    .{ .name = "hour", .long = .{ "hour", "hours" }, .short = .{ "hr", "hr" }, .narrow = "h" },
    .{ .name = "inch", .long = .{ "inch", "inches" }, .short = .{ "in", "in" }, .narrow = "″" },
    .{ .name = "kilobit", .long = .{ "kilobit", "kilobits" }, .short = .{ "kb", "kb" } },
    .{ .name = "kilobyte", .long = .{ "kilobyte", "kilobytes" }, .short = .{ "kB", "kB" } },
    .{ .name = "kilogram", .long = .{ "kilogram", "kilograms" }, .short = .{ "kg", "kg" } },
    .{ .name = "kilometer", .long = .{ "kilometer", "kilometers" }, .short = .{ "km", "km" } },
    .{ .name = "liter", .long = .{ "liter", "liters" }, .short = .{ "L", "L" } },
    .{ .name = "megabit", .long = .{ "megabit", "megabits" }, .short = .{ "Mb", "Mb" } },
    .{ .name = "megabyte", .long = .{ "megabyte", "megabytes" }, .short = .{ "MB", "MB" } },
    .{ .name = "meter", .long = .{ "meter", "meters" }, .short = .{ "m", "m" } },
    .{ .name = "microsecond", .long = .{ "microsecond", "microseconds" }, .short = .{ "μs", "μs" } },
    .{ .name = "mile", .long = .{ "mile", "miles" }, .short = .{ "mi", "mi" } },
    .{ .name = "mile-scandinavian", .long = .{ "mile-scandinavian", "miles-scandinavian" }, .short = .{ "smi", "smi" } },
    .{ .name = "milliliter", .long = .{ "milliliter", "milliliters" }, .short = .{ "mL", "mL" } },
    .{ .name = "millimeter", .long = .{ "millimeter", "millimeters" }, .short = .{ "mm", "mm" } },
    .{ .name = "millisecond", .long = .{ "millisecond", "milliseconds" }, .short = .{ "ms", "ms" } },
    .{ .name = "minute", .long = .{ "minute", "minutes" }, .short = .{ "min", "min" }, .narrow = "m" },
    .{ .name = "month", .long = .{ "month", "months" }, .short = .{ "mth", "mths" }, .narrow = "m" },
    .{ .name = "nanosecond", .long = .{ "nanosecond", "nanoseconds" }, .short = .{ "ns", "ns" } },
    .{ .name = "ounce", .long = .{ "ounce", "ounces" }, .short = .{ "oz", "oz" } },
    .{ .name = "percent", .long = .{ "percent", "percent" }, .short = .{ "%", "%" }, .close = true },
    .{ .name = "petabyte", .long = .{ "petabyte", "petabytes" }, .short = .{ "PB", "PB" } },
    .{ .name = "pound", .long = .{ "pound", "pounds" }, .short = .{ "lb", "lb" }, .narrow = "#" },
    .{ .name = "second", .long = .{ "second", "seconds" }, .short = .{ "sec", "sec" }, .narrow = "s" },
    .{ .name = "stone", .long = .{ "stone", "stones" }, .short = .{ "st", "st" } },
    .{ .name = "terabit", .long = .{ "terabit", "terabits" }, .short = .{ "Tb", "Tb" } },
    .{ .name = "terabyte", .long = .{ "terabyte", "terabytes" }, .short = .{ "TB", "TB" } },
    .{ .name = "week", .long = .{ "week", "weeks" }, .short = .{ "wk", "wks" }, .narrow = "w" },
    .{ .name = "yard", .long = .{ "yard", "yards" }, .short = .{ "yd", "yd" } },
    .{ .name = "year", .long = .{ "year", "years" }, .short = .{ "yr", "yrs" }, .narrow = "y" },
};

const pairs = [_][3][]const u8{
    .{ "mile", "hour", "mph" },
    .{ "mile", "gallon", "mpg" },
};

fn unitOf(s: []const u8) ?u8 {
    for (&units, 0..) |*u, i| if (std.mem.eql(u8, u.name, s)) return @intCast(i);
    return null;
}

pub fn unitNames() []const []const u8 {
    const names = comptime blk: {
        var out: [units.len][]const u8 = undefined;
        for (units, 0..) |u, i| out[i] = u.name;
        const done = out;
        break :blk done;
    };
    return &names;
}

pub fn currencyCodes() []const []const u8 {
    const codes = comptime blk: {
        var out: [currencies.len][]const u8 = undefined;
        for (currencies, 0..) |c, i| out[i] = c.code;
        @setEvalBranchQuota(100_000);
        std.mem.sort([]const u8, &out, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        const done = out;
        break :blk done;
    };
    return &codes;
}

// For scripts -----------------------------------------------------------------------------

/// ToIntlMathematicalValue: strings keep all their digits.
pub fn valueOf(rt: *Runtime, given: Value) Error!Decimal {
    const x = try rt.toPrimitive(given, .number);
    try rt.rootValue(x);
    if (x == .bigint) {
        const s = try rt.toStr(x);
        var out: Decimal = .{ .gpa = rt.gpa };
        errdefer out.deinit();
        const w = try s.view(rt);
        try rt.tick(w.len() / 4);
        out.negative = w.at(0) == '-';
        for (@intFromBool(out.negative)..w.len()) |i| try out.d.append(rt.gpa, @intCast(w.at(i)));
        out.point = @intCast(out.d.items.len);
        out.trim();
        return out;
    }
    if (x == .string) exact: {
        const w = digits_of.trim(try x.string.view(rt));
        if (w.len() > 4096) break :exact;
        var out: Decimal = .{ .gpa = rt.gpa };
        errdefer out.deinit();
        var buf: [4096]u8 = undefined;
        var some = false;
        var at: enum { whole, places, power } = .whole;
        for (0..w.len()) |i| {
            const c: u8 = if (w.at(i) < 0x80) @intCast(w.at(i)) else 0;
            const was: u8 = if (i > 0) buf[i - 1] else 0;
            switch (c) {
                '0'...'9' => some = true,
                '+', '-' => if (i > 0 and was != 'e' and was != 'E') break :exact,
                '.' => if (at != .whole) break :exact else {
                    at = .places;
                },
                'e', 'E' => if (at == .power or !some) break :exact else {
                    at = .power;
                    some = false;
                },
                else => break :exact,
            }
            buf[i] = c;
        }
        if (!some) break :exact;
        const from: usize = @intFromBool(buf[0] == '-' or buf[0] == '+');
        out.negative = buf[0] == '-';
        try out.read(buf[from..w.len()]);
        // Beyond what a number can be, as for a number.
        const n = try rt.toNumber(x);
        if (std.math.isInf(n)) {
            out.d.clearRetainingCapacity();
            out.what = .infinite;
        } else if (n == 0) {
            out.d.clearRetainingCapacity();
            out.point = 0;
        }
        return out;
    }
    return .fromFloat(rt, try rt.toNumber(x));
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    return common.create(rt, c.new_target orelse c.func, .intl_number_format_prototype, .{ .number = try .read(rt, c.arg(0), c.arg(1)) });
}

/// `format`: a function that keeps its formatter, made once.
pub fn formatGetter(rt: *Runtime, c: *const Call) Error!Value {
    _ = try common.self(rt, c.this, .number, "NumberFormat");
    return common.bound(rt, c.this.object, formatBound, 1);
}

fn formatBound(rt: *Runtime, c: *const Call) Error!Value {
    return text(rt, &c.native().slots[0].object.data.intl.data.number, c.arg(0));
}

fn text(rt: *Runtime, f: *const Format, given: Value) Error!Value {
    var x = try valueOf(rt, given);
    defer x.deinit();
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    try f.write(&p, &x);
    return p.string_();
}

fn formatToParts(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .number, "NumberFormat");
    var x = try valueOf(rt, c.arg(0));
    defer x.deinit();
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    try f.write(&p, &x);
    return p.array(null);
}

/// Magic 1: as parts.
/// Where the pieces of a written number begin (`from`) and end (`to`), and where its unit starts.
const Affixes = struct {
    from: usize,
    to: usize,
    unit: usize,

    fn of(f: *const Format, p: *const Parts) Affixes {
        const list = p.list.items;
        var a: Affixes = .{ .from = list.len, .to = 0, .unit = list.len };
        for (list, 0..) |x, i| {
            const digits = for ([_][]const u8{ "integer", "group", "decimal", "fraction", "nan", "infinity", "exponentSeparator", "exponentMinusSign", "exponentInteger" }) |k| {
                if (std.mem.eql(u8, k, x.kind)) break true;
            } else false;
            if (digits) {
                a.from = @min(a.from, i);
                a.to = i + 1;
            }
        }
        const behind = switch (f.style) {
            .decimal => false,
            .currency => f.currency_display == .name,
            .percent => f.notation == .compact,
            .unit => !std.mem.eql(u8, units[f.unit.?].name, "percent") and !(units[f.unit.?].ahead and f.unit_display != .long),
        };
        if (behind and a.to < list.len) {
            a.unit = list.len - 1;
            if (a.unit > a.to and std.mem.eql(u8, list[a.unit - 1].kind, "literal")) a.unit -= 1;
        }
        return a;
    }
};

fn formatRange(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .number, "NumberFormat");
    if (c.arg(0) == .undefined or c.arg(1) == .undefined) return rt.throwType("start or end is undefined", .{});
    var x = try valueOf(rt, c.arg(0));
    defer x.deinit();
    var y = try valueOf(rt, c.arg(1));
    defer y.deinit();
    if (x.what == .nan or y.what == .nan) return rt.throwRange("Invalid number range", .{});
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    var q: Parts = .{ .rt = rt };
    defer q.deinit();
    var g = f.*;
    g.many = true;
    try g.write(&q, &y);
    try g.write(&p, &x);
    if (std.mem.eql(u8, p.text.items, q.text.items)) {
        p.text.clearRetainingCapacity();
        p.list.clearRetainingCapacity();
        q.text.clearRetainingCapacity();
        q.list.clearRetainingCapacity();
        try f.write(&q, &x);
        try p.add("approximatelySign", "~");
        try p.appendAll(&q);
        for (p.list.items) |*s| s.extra = "shared";
    } else {
        const left: Affixes = .of(f, &p);
        const right: Affixes = .of(f, &q);
        // As ICU has it: a sign, a currency and the like are said once if they are the same in
        // both and longer than one character; a unit behind the number always.
        const once = std.mem.eql(u8, p.slice(0, left.from), q.slice(0, right.from)) and
            std.mem.eql(u8, p.slice(left.to, left.unit), q.slice(right.to, right.unit)) and
            (std.unicode.utf8CountCodepoints(p.slice(0, left.from)) catch 0) + (std.unicode.utf8CountCodepoints(p.slice(left.to, left.unit)) catch 0) > 1;
        const twice = !once and (left.from > 0 or left.to < left.unit or right.from > 0 or right.to < right.unit);
        const wide = twice or f.notation == .scientific or f.notation == .engineering;
        var out: Parts = .{ .rt = rt };
        defer out.deinit();
        try out.appendSome(&p, 0, left.from, if (once) "shared" else "startRange");
        try out.appendSome(&p, left.from, if (once) left.to else left.unit, "startRange");
        try out.write(if (wide) " – " else "–");
        try out.end("literal");
        out.list.items[out.list.items.len - 1].extra = "shared";
        try out.appendSome(&q, if (once) right.from else 0, right.to, "endRange");
        try out.appendSome(&q, right.to, right.unit, if (once) "shared" else "endRange");
        try out.appendSome(&q, right.unit, q.list.items.len, "shared");
        std.mem.swap(Parts, &p, &out);
    }
    return if (c.native().magic == 1) p.array("source") else p.string_();
}

fn resolvedOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .number, "NumberFormat");
    const o = try rt.newObject();
    try common.putLocale(rt, o, f.locale, &f.tail);
    try common.putText(rt, o, "numberingSystem", "latn");
    try common.putText(rt, o, "style", @tagName(f.style));
    if (f.style == .currency) {
        try common.putText(rt, o, "currency", &f.currency);
        try common.putText(rt, o, "currencyDisplay", @tagName(f.currency_display));
        try common.putText(rt, o, "currencySign", if (f.accounting) "accounting" else "standard");
    }
    if (f.style == .unit) {
        var buf: [64]u8 = undefined;
        const u = units[f.unit.?].name;
        try common.putText(rt, o, "unit", if (f.per) |q| common.print(&buf, "{s}-per-{s}", .{ u, units[q].name }) else u);
        try common.putText(rt, o, "unitDisplay", @tagName(f.unit_display));
    }
    try f.digits.show(rt, o);
    if (f.grouping == .never) try common.put(rt, o, "useGrouping", .{ .bool = false }) else try common.putText(rt, o, "useGrouping", @tagName(f.grouping));
    try common.putText(rt, o, "notation", @tagName(f.notation));
    if (f.notation == .compact) try common.putText(rt, o, "compactDisplay", if (f.long) "long" else "short");
    try common.putText(rt, o, "signDisplay", @tagName(f.sign));
    try f.digits.showRounding(rt, o);
    return .{ .object = o };
}

pub const methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = resolvedOptions },
    .{ .name = "formatToParts", .f = formatToParts, .len = 1 },
    .{ .name = "format", .f = formatGetter, .kind = .getter },
    .{ .name = "formatRange", .f = formatRange, .len = 2 },
    .{ .name = "formatRangeToParts", .f = formatRange, .len = 2, .magic = 1 },
};

/// `toLocaleString` of numbers and BigInts.
pub fn toLocaleString(rt: *Runtime, x: Value, locales: Value, options: Value) Error!Value {
    const f: Format = try .read(rt, locales, options);
    return text(rt, &f, x);
}

// Plurals ---------------------------------------------------------------------------------

pub const Plural = struct {
    locale: common.Locale,
    ordinal: bool,
    notation: Notation = .standard,
    long: bool = false,
    digits: Digits,

    const Word = enum { few, one, two, other };

    pub fn select(f: *const Plural, x: *const Decimal) Error!Word {
        if (x.what != .finite) return .other;
        var s = try Shown.of(&f.digits, x);
        defer s.x.deinit();
        const y = &s.x;
        if (!f.ordinal) return if (s.places == 0 and y.d.items.len == 1 and y.d.items[0] == '1' and y.point == 1) .one else .other;
        if (y.d.items.len > @max(0, y.point)) return .other;
        const last = y.at(@as(i64, y.point) - 1);
        if (y.at(@as(i64, y.point) - 2) == '1') return .other;
        return switch (last) {
            '1' => .one,
            '2' => .two,
            '3' => .few,
            else => .other,
        };
    }
};

pub fn pluralConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = c.new_target orelse return rt.throwType("Constructor Intl.PluralRules requires 'new'", .{});
    var f: Plural = .{ .locale = try common.resolve(rt, c.arg(0)), .ordinal = false, .digits = .{} };
    const o = try common.options(rt, c.arg(1), .loose);
    _ = try common.choice(rt, o, "localeMatcher", enum { lookup, @"best fit" }, .@"best fit");
    f.ordinal = try common.choice(rt, o, "type", enum { cardinal, ordinal }, .cardinal) == .ordinal;
    f.notation = try common.choice(rt, o, "notation", Notation, .standard);
    f.long = try common.choice(rt, o, "compactDisplay", enum { short, long }, .short) == .long;
    f.digits = try .read(rt, o, 0, 3, f.notation == .compact);
    return common.create(rt, nt, .intl_plural_rules_prototype, .{ .plural = f });
}

fn select(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .plural, "PluralRules");
    var x = try valueOf(rt, c.arg(0));
    defer x.deinit();
    return .{ .string = try rt.intern(.{ .latin1 = @tagName(try f.select(&x)) }) };
}

fn selectRange(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .plural, "PluralRules");
    if (c.arg(0) == .undefined or c.arg(1) == .undefined) return rt.throwType("start or end is undefined", .{});
    var x = try valueOf(rt, c.arg(0));
    defer x.deinit();
    var y = try valueOf(rt, c.arg(1));
    defer y.deinit();
    if (x.what == .nan or y.what == .nan) return rt.throwRange("Invalid number range", .{});
    const same = x.what == y.what and x.negative == y.negative and x.point == y.point and std.mem.eql(u8, x.d.items, y.d.items);
    // English goes by the end of a range, and never says "one" of more than one number.
    return .{ .string = try rt.intern(.{ .latin1 = @tagName(if (f.ordinal or same) try f.select(&y) else .other) }) };
}

fn pluralOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .plural, "PluralRules");
    const o = try rt.newObject();
    try common.putText(rt, o, "locale", f.locale.text());
    try common.putText(rt, o, "type", if (f.ordinal) "ordinal" else "cardinal");
    try common.putText(rt, o, "notation", @tagName(f.notation));
    if (f.notation == .compact) try common.putText(rt, o, "compactDisplay", if (f.long) "long" else "short");
    try f.digits.show(rt, o);
    const list = try rt.newArray(&.{});
    for (@as([]const Plural.Word, if (f.ordinal) &.{ .one, .two, .few, .other } else &.{ .one, .other })) |w| {
        try list.createData(rt, .{ .index = list.array_len }, .{ .string = try rt.intern(.{ .latin1 = @tagName(w) }) });
    }
    try common.put(rt, o, "pluralCategories", .{ .object = list });
    try f.digits.showRounding(rt, o);
    return .{ .object = o };
}

pub const plural_methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = pluralOptions },
    .{ .name = "select", .f = select, .len = 1 },
    .{ .name = "selectRange", .f = selectRange, .len = 2 },
};
