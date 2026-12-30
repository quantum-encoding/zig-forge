//! `Intl.RelativeTimeFormat`, `ListFormat`, `Segmenter`, `DisplayNames` and `Locale`.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const unicode = @import("../unicode.zig");
const function = @import("../builtins/function.zig");
const common = @import("common.zig");
const numbers = @import("number.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const Parts = common.Parts;
const View = string.View;

const Width = enum { long, short, narrow };

/// The constructor called with `new`, or an error that says so.
fn newTarget(rt: *Runtime, c: *const Call, name: []const u8) Error!*Object {
    return c.new_target orelse rt.throwType("Constructor Intl.{s} requires 'new'", .{name});
}

fn matcher(rt: *Runtime, o: ?*Object) Error!void {
    _ = try common.choice(rt, o, "localeMatcher", enum { lookup, @"best fit" }, .@"best fit");
}

// Relative time ---------------------------------------------------------------------------

const Unit = enum { second, minute, hour, day, week, month, quarter, year };

pub const Relative = struct {
    locale: common.Locale,
    style: Width = .long,
    auto: bool = false,

    fn write(f: *const Relative, p: *Parts, x: *const numbers.Decimal, n: f64, unit: Unit) Error!void {
        if (f.auto) if (wordFor(f, n, unit)) |s| return p.add("literal", s);
        const past = x.negative;
        const forms = f.names(unit);
        const how: numbers.Format = .{ .locale = f.locale, .sign = .never };
        if (!past) try p.add("literal", "in ");
        const from = p.list.items.len;
        try how.write(p, x);
        for (p.list.items[from..]) |*e| e.extra = @tagName(unit);
        const rules: numbers.Plural = .{ .locale = f.locale, .ordinal = false, .digits = .{} };
        const one = try rules.select(x) == .one;
        if (f.style != .narrow or forms[0].len > 3) try p.write(" ");
        try p.write(forms[@intFromBool(!one)]);
        if (past) try p.write(" ago");
        try p.end("literal");
    }

    fn names(f: *const Relative, unit: Unit) [2][]const u8 {
        const dot = f.locale != .@"en-GB";
        return switch (f.style) {
            .long => switch (unit) {
                inline else => |u| .{ @tagName(u), @tagName(u) ++ "s" },
            },
            .short => switch (unit) {
                .second => if (dot) .{ "sec.", "sec." } else .{ "sec", "sec" },
                .minute => if (dot) .{ "min.", "min." } else .{ "min", "min" },
                .hour => if (dot) .{ "hr.", "hr." } else .{ "hr", "hr" },
                .day => .{ "day", "days" },
                .week => if (dot) .{ "wk.", "wk." } else .{ "wk", "wk" },
                .month => if (dot) .{ "mo.", "mo." } else .{ "mo", "mo" },
                .quarter => if (dot) .{ "qtr.", "qtrs." } else .{ "qtr", "qtrs" },
                .year => if (dot) .{ "yr.", "yr." } else .{ "yr", "yr" },
            },
            .narrow => switch (unit) {
                .second => .{ "s", "s" },
                .minute => .{ "min", "min" },
                .hour => .{ "h", "h" },
                .day => .{ "d", "d" },
                .week => .{ "w", "w" },
                .month => .{ "mo", "mo" },
                .quarter => .{ "q", "q" },
                .year => .{ "y", "y" },
            },
        };
    }

    fn wordFor(f: *const Relative, n: f64, unit: Unit) ?[]const u8 {
        if (n != 0 and n != 1 and n != -1) return null;
        const i: usize = if (n == 0) 1 else if (n < 0) 0 else 2;
        const short = f.style != .long;
        return switch (unit) {
            .second => if (n == 0) "now" else null,
            .minute => if (n == 0) "this minute" else null,
            .hour => if (n == 0) "this hour" else null,
            .day => ([_][]const u8{ "yesterday", "today", "tomorrow" })[i],
            .week => if (short) ([_][]const u8{ "last wk.", "this wk.", "next wk." })[i] else ([_][]const u8{ "last week", "this week", "next week" })[i],
            .month => if (short) ([_][]const u8{ "last mo.", "this mo.", "next mo." })[i] else ([_][]const u8{ "last month", "this month", "next month" })[i],
            .quarter => if (short) ([_][]const u8{ "last qtr.", "this qtr.", "next qtr." })[i] else ([_][]const u8{ "last quarter", "this quarter", "next quarter" })[i],
            .year => if (short) ([_][]const u8{ "last yr.", "this yr.", "next yr." })[i] else ([_][]const u8{ "last year", "this year", "next year" })[i],
        };
    }
};

pub fn relativeConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = try newTarget(rt, c, "RelativeTimeFormat");
    var f: Relative = .{ .locale = try common.resolve(rt, c.arg(0)) };
    const o = try common.options(rt, c.arg(1), .loose);
    try matcher(rt, o);
    try common.wellFormed(rt, o, "numberingSystem");
    f.style = try common.choice(rt, o, "style", Width, .long);
    f.auto = try common.choice(rt, o, "numeric", enum { always, auto }, .always) == .auto;
    return common.create(rt, nt, .intl_relative_time_format_prototype, .{ .relative = f });
}

/// Magic 1: as parts.
fn relativeFormat(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .relative, "RelativeTimeFormat");
    const n = try rt.toNumber(c.arg(0));
    var buf: [16]u8 = undefined;
    const s = try common.bytes(rt, c.arg(1), &buf);
    const unit = std.meta.stringToEnum(Unit, if (std.mem.endsWith(u8, s, "s")) s[0 .. s.len - 1] else s) orelse
        return rt.throwRange("Invalid unit argument for format() '{s}'", .{s});
    if (!std.math.isFinite(n)) return rt.throwRange("Invalid number: {f}", .{rt.fmtValue(.{ .number = n })});
    var x: numbers.Decimal = try .fromFloat(rt, n);
    defer x.deinit();
    var p: Parts = .{ .rt = rt };
    defer p.deinit();
    try f.write(&p, &x, n, unit);
    return if (c.native().magic == 1) p.array("unit") else p.string_();
}

fn relativeOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .relative, "RelativeTimeFormat");
    const o = try rt.newObject();
    try common.putText(rt, o, "locale", f.locale.text());
    try common.putText(rt, o, "style", @tagName(f.style));
    try common.putText(rt, o, "numeric", if (f.auto) "auto" else "always");
    try common.putText(rt, o, "numberingSystem", "latn");
    return .{ .object = o };
}

pub const relative_methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = relativeOptions },
    .{ .name = "format", .f = relativeFormat, .len = 2 },
    .{ .name = "formatToParts", .f = relativeFormat, .len = 2, .magic = 1 },
};

// Lists -----------------------------------------------------------------------------------

pub const List = struct {
    locale: common.Locale,
    kind: enum { conjunction, disjunction, unit } = .conjunction,
    style: Width = .long,

    /// What stands between places `i` and `i + 1` of `n`.
    fn between(f: *const List, i: usize, n: usize) []const u8 {
        const word: []const u8 = switch (f.kind) {
            .conjunction => if (f.style == .long or f.locale == .@"en-GB") "and" else if (f.style == .short) "&" else "",
            .disjunction => "or",
            .unit => return if (f.style == .narrow) " " else ", ",
        };
        if (i + 2 < n or word.len == 0) return ", ";
        const comma = n > 2 and f.locale != .@"en-GB";
        if (word[0] == 'a') return if (comma) ", and " else " and ";
        if (word[0] == '&') return if (comma) ", & " else " & ";
        return if (comma) ", or " else " or ";
    }
};

pub fn listConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = try newTarget(rt, c, "ListFormat");
    var f: List = .{ .locale = try common.resolve(rt, c.arg(0)) };
    const o = try common.options(rt, c.arg(1), .strict);
    try matcher(rt, o);
    f.kind = try common.choice(rt, o, "type", @TypeOf(f.kind), .conjunction);
    f.style = try common.choice(rt, o, "style", Width, .long);
    return common.create(rt, nt, .intl_list_format_prototype, .{ .list = f });
}

/// Magic 1: as parts.
fn listFormat(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .list, "ListFormat");
    var items = try common.strings(rt, c.arg(0));
    defer items.deinit(rt.gpa);
    if (c.native().magic == 1) {
        const out = try rt.newArray(&.{});
        for (items.items, 0..) |x, i| {
            const m = rt.heap.mark();
            defer rt.heap.release(m);
            try rt.tick(2);
            try part(rt, out, "element", x);
            if (i + 1 < items.items.len) try part(rt, out, "literal", .{ .string = try string.fromLatin1(rt, f.between(i, items.items.len)) });
        }
        return .{ .object = out };
    }
    var b: string.Builder = .init(rt);
    defer b.deinit();
    for (items.items, 0..) |x, i| {
        try b.string(x.string);
        if (i + 1 < items.items.len) try b.latin1(f.between(i, items.items.len));
    }
    return .{ .string = try b.finish() };
}

fn part(rt: *Runtime, out: *Object, kind: []const u8, x: Value) Error!void {
    const o = try rt.newObject();
    try common.putText(rt, o, "type", kind);
    try common.put(rt, o, "value", x);
    try out.createData(rt, .{ .index = out.array_len }, .{ .object = o });
}

fn listOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .list, "ListFormat");
    const o = try rt.newObject();
    try common.putText(rt, o, "locale", f.locale.text());
    try common.putText(rt, o, "type", @tagName(f.kind));
    try common.putText(rt, o, "style", @tagName(f.style));
    return .{ .object = o };
}

pub const list_methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = listOptions },
    .{ .name = "format", .f = listFormat, .len = 1 },
    .{ .name = "formatToParts", .f = listFormat, .len = 1, .magic = 1 },
};

// Segments --------------------------------------------------------------------------------

pub const Segmenter = struct {
    locale: common.Locale,
    by: By = .grapheme,

    pub const By = enum { grapheme, word, sentence };
};

pub fn segmenterConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = try newTarget(rt, c, "Segmenter");
    var f: Segmenter = .{ .locale = try common.resolve(rt, c.arg(0)) };
    const o = try common.options(rt, c.arg(1), .strict);
    try matcher(rt, o);
    f.by = try common.choice(rt, o, "granularity", Segmenter.By, .grapheme);
    return common.create(rt, nt, .intl_segmenter_prototype, .{ .segmenter = f });
}

fn segment(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .segmenter, "Segmenter");
    const s = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    return .{ .object = try Object.create(rt, rt.realm.get(.intl_segments_prototype), .{ .segments = .{ .string = s, .by = f.by } }) };
}

fn segmenterOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .segmenter, "Segmenter");
    const o = try rt.newObject();
    try common.putText(rt, o, "locale", f.locale.text());
    try common.putText(rt, o, "granularity", @tagName(f.by));
    return .{ .object = o };
}

pub const segmenter_methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = segmenterOptions },
    .{ .name = "segment", .f = segment, .len = 1 },
};

fn segmentsOf(rt: *Runtime, x: Value, iterator: bool) Error!*@FieldType(obj.Data, "segments") {
    if (x == .object and x.object.data == .segments and x.object.data.segments.iterator == iterator) return &x.object.data.segments;
    return rt.throwType("Method called on incompatible receiver {f}", .{rt.fmtValue(x)});
}

fn containing(rt: *Runtime, c: *const Call) Error!Value {
    const d = try segmentsOf(rt, c.this, false);
    const n = try rt.toInteger(c.arg(0));
    if (n < 0 or n >= @as(f64, @floatFromInt(d.string.len))) return .undefined;
    const i: usize = @intFromFloat(n);
    const w = try d.string.view(rt);
    var from: usize = 0;
    while (true) {
        const to = next(w, from, d.by);
        try rt.tick(to - from);
        if (i < to) return entry(rt, d.string, w, from, to, d.by);
        from = to;
    }
}

fn segmentsIterator(rt: *Runtime, c: *const Call) Error!Value {
    const d = try segmentsOf(rt, c.this, false);
    return .{ .object = try Object.create(rt, rt.realm.get(.intl_segment_iterator_prototype), .{ .segments = .{ .string = d.string, .by = d.by, .iterator = true } }) };
}

fn segmentsNext(rt: *Runtime, c: *const Call) Error!Value {
    const d = try segmentsOf(rt, c.this, true);
    if (d.at >= d.string.len) return rt.iterResult(.undefined, true);
    const w = try d.string.view(rt);
    const from: usize = d.at;
    const to = next(w, from, d.by);
    try rt.tick(to - from);
    d.at = @intCast(to);
    const x = try entry(rt, d.string, w, from, to, d.by);
    return rt.iterResult(x, false);
}

fn entry(rt: *Runtime, s: *string.String, w: View, from: usize, to: usize, by: Segmenter.By) Error!Value {
    const word = by == .word and isWord(w.codePoint(from).cp);
    const o = try rt.newObject();
    try common.put(rt, o, "segment", .{ .string = try string.substring(rt, s, from, to) });
    try common.put(rt, o, "index", .num(from));
    try common.put(rt, o, "input", .{ .string = s });
    if (by == .word) try common.put(rt, o, "isWordLike", .{ .bool = word });
    return .{ .object = o };
}

pub const segments_methods = [_]function.Def{
    .{ .name = "containing", .f = containing, .len = 1 },
    .{ .name = "@@iterator", .f = segmentsIterator },
};
pub const segment_iterator_methods = [_]function.Def{.{ .name = "next", .f = segmentsNext }};

fn next(w: View, from: usize, by: Segmenter.By) usize {
    return switch (by) {
        .grapheme => cluster(w, from),
        .word => wordEnd(w, from),
        .sentence => sentenceEnd(w, from),
    };
}

/// UAX #29, extended grapheme clusters. Prepended marks and conjuncts of Indic scripts are not
/// joined to what follows them.
fn cluster(w: View, from: usize) usize {
    const n = w.len();
    var c = w.codePoint(from);
    var i = from + c.len;
    if (c.cp == '\r') return if (i < n and w.at(i) == '\n') i + 1 else i;
    if (isControl(c.cp)) return i;
    var flags: usize = @intFromBool(isFlag(c.cp));
    const pictograph = isPictograph(c.cp);
    while (i < n) {
        const d = w.codePoint(i);
        const joins = extends(d.cp) or
            (c.cp == 0x200d and pictograph and isPictograph(d.cp)) or
            (isFlag(c.cp) and isFlag(d.cp) and flags % 2 == 1) or
            hangul(c.cp, d.cp);
        if (!joins) break;
        flags += @intFromBool(isFlag(d.cp));
        i += d.len;
        c = d;
    }
    return i;
}

fn isControl(c: u21) bool {
    return c < 0x20 or c >= 0x7f and c < 0xa0 or c == 0xad or c == 0x200b or c == 0x2028 or c == 0x2029 or c == 0xfeff;
}

fn isFlag(c: u21) bool {
    return c >= 0x1f1e6 and c <= 0x1f1ff;
}

fn isPictograph(c: u21) bool {
    return c == 0xa9 or c == 0xae or c >= 0x203c and unicode.inSet("Extended_Pictographic", c);
}

/// Extend, SpacingMark and ZWJ.
fn extends(c: u21) bool {
    if (c < 0x300) return false;
    if (c == 0x200d or c == 0x200c or c >= 0x1f3fb and c <= 0x1f3ff) return true;
    return unicode.inSet("Grapheme_Extend", c) or unicode.inCategory("Spacing_Mark", c);
}

fn hangul(a: u21, b: u21) bool {
    const Kind = enum { l, v, t, lv, lvt, none };
    const kind = struct {
        fn of(c: u21) Kind {
            return switch (c) {
                0x1100...0x115f, 0xa960...0xa97c => .l,
                0x1160...0x11a7, 0xd7b0...0xd7c6 => .v,
                0x11a8...0x11ff, 0xd7cb...0xd7fb => .t,
                0xac00...0xd7a3 => if ((c - 0xac00) % 28 == 0) .lv else .lvt,
                else => .none,
            };
        }
    }.of;
    return switch (kind(a)) {
        .l => switch (kind(b)) {
            .l, .v, .lv, .lvt => true,
            else => false,
        },
        .lv, .v => kind(b) == .v or kind(b) == .t,
        .lvt, .t => kind(b) == .t,
        .none => false,
    };
}

fn isWord(c: u21) bool {
    if (c < 0x80) return std.ascii.isAlphanumeric(@intCast(c)) or c == '_';
    return isIdeograph(c) or unicode.inSet("Alphabetic", c) or unicode.inCategory("Decimal_Number", c);
}

/// Scripts written without spaces, of which each letter is a segment of its own here.
fn isIdeograph(c: u21) bool {
    return c >= 0x3041 and c <= 0x3096 or c >= 0x3400 and c <= 0x9fff or c >= 0xf900 and c <= 0xfaff or c >= 0x20000 and c <= 0x3ffff;
}

/// UAX #29, words, without dictionaries.
fn wordEnd(w: View, from: usize) usize {
    const n = w.len();
    const c = w.codePoint(from);
    var i = cluster(w, from);
    if (c.cp == '\r' or c.cp == '\n') return i;
    if (c.cp == ' ') {
        while (i < n and w.at(i) == ' ') i += 1;
        return i;
    }
    if (!isWord(c.cp) or isIdeograph(c.cp)) return i;
    var last = c.cp;
    while (i < n) {
        const d = w.codePoint(i);
        if (isWord(d.cp) and !isIdeograph(d.cp)) {
            last = d.cp;
            i = cluster(w, i);
            continue;
        }
        // One sign between two letters, or between two digits, holds a word together.
        const after = i + d.len;
        if (after >= n) break;
        const e = w.codePoint(after).cp;
        const digits = isDigit(last) and isDigit(e);
        const holds = switch (d.cp) {
            '\'', '.', 0x2019, 0x2018, 0x2024 => digits or !isDigit(last) and last != '_' and isWord(e) and !isDigit(e) and !isIdeograph(e) and e != '_',
            ',', ';' => digits,
            0xb7, 0x2027 => !digits and isWord(e) and !isIdeograph(e),
            else => false,
        };
        if (!holds) break;
        i = after;
    }
    return i;
}

fn isDigit(c: u21) bool {
    return c >= '0' and c <= '9';
}

/// UAX #29, sentences.
fn sentenceEnd(w: View, from: usize) usize {
    const n = w.len();
    var i = from;
    while (i < n) {
        const c = w.codePoint(i);
        i += c.len;
        switch (c.cp) {
            '\r' => return if (i < n and w.at(i) == '\n') i + 1 else i,
            '\n', 0x85, 0x2028, 0x2029 => return i,
            '.', '!', '?', 0x2026, 0x3002, 0xff01, 0xff1f => {
                var dot = c.cp == '.' or c.cp == 0x2026;
                while (i < n) : (i += 1) switch (w.at(i)) {
                    '.' => {},
                    '!', '?' => dot = false,
                    else => break,
                };
                while (i < n) : (i += 1) switch (w.at(i)) {
                    '"', '\'', ')', ']', '}', 0x201d, 0x2019, 0xbb => {},
                    else => break,
                };
                const gap = i;
                while (i < n and w.at(i) != '\r' and w.at(i) != '\n' and unicode.isSpace(w.at(i))) i += 1;
                if (i >= n) return n;
                if (w.at(i) == '\r' or w.at(i) == '\n') continue;
                if (!dot) return i;
                // After a full stop: "3.5", "e.g. this" and "U.S.A" go on.
                const d = w.codePoint(i).cp;
                if (i == gap or unicode.inSet("Lowercase", d) or d == ',' or d == ';' or d == ':') continue;
                return i;
            },
            else => {},
        }
    }
    return n;
}

// Names -----------------------------------------------------------------------------------

pub const Names = struct {
    locale: common.Locale,
    style: Width = .long,
    kind: Kind,
    /// Whether a code without a name gives itself.
    code: bool = true,
    standard: bool = false,

    const Kind = enum { language, region, script, currency, calendar, dateTimeField };
};

pub fn namesConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = try newTarget(rt, c, "DisplayNames");
    const locale = try common.resolve(rt, c.arg(0));
    if (c.arg(1) == .undefined) return rt.throwType("Required option \"type\" must not be undefined", .{});
    const o = try common.options(rt, c.arg(1), .strict);
    try matcher(rt, o);
    const style = try common.choice(rt, o, "style", Width, .long);
    const kind = try common.maybe(rt, o, "type", Names.Kind) orelse return rt.throwType("Required option \"type\" must not be undefined", .{});
    const code = try common.choice(rt, o, "fallback", enum { code, none }, .code) == .code;
    const standard = try common.choice(rt, o, "languageDisplay", enum { dialect, standard }, .dialect) == .standard;
    return common.create(rt, nt, .intl_display_names_prototype, .{ .names = .{ .locale = locale, .style = style, .kind = kind, .code = code, .standard = standard } });
}

const Pair = struct { []const u8, []const u8 };

const languages = [_]Pair{
    .{ "af", "Afrikaans" },   .{ "am", "Amharic" },    .{ "ar", "Arabic" },     .{ "az", "Azerbaijani" }, .{ "be", "Belarusian" },
    .{ "bg", "Bulgarian" },   .{ "bn", "Bangla" },     .{ "bs", "Bosnian" },    .{ "ca", "Catalan" },     .{ "cs", "Czech" },
    .{ "cy", "Welsh" },       .{ "da", "Danish" },     .{ "de", "German" },     .{ "el", "Greek" },       .{ "en", "English" },
    .{ "eo", "Esperanto" },   .{ "es", "Spanish" },    .{ "et", "Estonian" },   .{ "eu", "Basque" },      .{ "fa", "Persian" },
    .{ "fi", "Finnish" },     .{ "fil", "Filipino" },  .{ "fr", "French" },     .{ "ga", "Irish" },       .{ "gl", "Galician" },
    .{ "gu", "Gujarati" },    .{ "he", "Hebrew" },     .{ "hi", "Hindi" },      .{ "hr", "Croatian" },    .{ "hu", "Hungarian" },
    .{ "hy", "Armenian" },    .{ "id", "Indonesian" }, .{ "is", "Icelandic" },  .{ "it", "Italian" },     .{ "ja", "Japanese" },
    .{ "ka", "Georgian" },    .{ "kk", "Kazakh" },     .{ "km", "Khmer" },      .{ "kn", "Kannada" },     .{ "ko", "Korean" },
    .{ "la", "Latin" },       .{ "lb", "Luxembourgish" }, .{ "lt", "Lithuanian" }, .{ "lv", "Latvian" },  .{ "mk", "Macedonian" },
    .{ "ml", "Malayalam" },   .{ "mn", "Mongolian" },  .{ "mr", "Marathi" },    .{ "ms", "Malay" },       .{ "mt", "Maltese" },
    .{ "nb", "Norwegian Bokmål" }, .{ "ne", "Nepali" }, .{ "nl", "Dutch" },     .{ "nn", "Norwegian Nynorsk" }, .{ "no", "Norwegian" },
    .{ "pa", "Punjabi" },     .{ "pl", "Polish" },     .{ "pt", "Portuguese" }, .{ "ro", "Romanian" },    .{ "ru", "Russian" },
    .{ "sk", "Slovak" },      .{ "sl", "Slovenian" },  .{ "sq", "Albanian" },   .{ "sr", "Serbian" },     .{ "sv", "Swedish" },
    .{ "sw", "Swahili" },     .{ "ta", "Tamil" },      .{ "te", "Telugu" },     .{ "th", "Thai" },        .{ "tr", "Turkish" },
    .{ "uk", "Ukrainian" },   .{ "ur", "Urdu" },       .{ "uz", "Uzbek" },      .{ "vi", "Vietnamese" },  .{ "yi", "Yiddish" },
    .{ "zh", "Chinese" },     .{ "zu", "Zulu" },
};

const dialects = [_]Pair{
    .{ "en-US", "American English" },    .{ "en-GB", "British English" },     .{ "en-AU", "Australian English" }, .{ "en-CA", "Canadian English" },
    .{ "fr-CA", "Canadian French" },     .{ "fr-CH", "Swiss French" },        .{ "de-AT", "Austrian German" },    .{ "de-CH", "Swiss High German" },
    .{ "es-419", "Latin American Spanish" }, .{ "es-ES", "European Spanish" }, .{ "es-MX", "Mexican Spanish" },  .{ "pt-BR", "Brazilian Portuguese" },
    .{ "pt-PT", "European Portuguese" }, .{ "nl-BE", "Flemish" },             .{ "zh-Hans", "Simplified Chinese" }, .{ "zh-Hant", "Traditional Chinese" },
};

const scripts = [_]Pair{
    .{ "Arab", "Arabic" },   .{ "Armn", "Armenian" }, .{ "Beng", "Bangla" },   .{ "Cyrl", "Cyrillic" }, .{ "Deva", "Devanagari" },
    .{ "Ethi", "Ethiopic" }, .{ "Geor", "Georgian" }, .{ "Grek", "Greek" },    .{ "Hang", "Hangul" },   .{ "Hans", "Simplified Han" },
    .{ "Hant", "Traditional Han" }, .{ "Hebr", "Hebrew" }, .{ "Hira", "Hiragana" }, .{ "Jpan", "Japanese" }, .{ "Kana", "Katakana" },
    .{ "Khmr", "Khmer" },    .{ "Kore", "Korean" },   .{ "Latn", "Latin" },    .{ "Taml", "Tamil" },    .{ "Telu", "Telugu" },
    .{ "Thai", "Thai" },
};

const regions = [_]Pair{
    .{ "001", "world" },          .{ "150", "Europe" },          .{ "419", "Latin America" },
    .{ "AD", "Andorra" },         .{ "AE", "United Arab Emirates" }, .{ "AF", "Afghanistan" }, .{ "AL", "Albania" },
    .{ "AM", "Armenia" },         .{ "AO", "Angola" },           .{ "AQ", "Antarctica" },    .{ "AR", "Argentina" },
    .{ "AT", "Austria" },         .{ "AU", "Australia" },        .{ "AZ", "Azerbaijan" },    .{ "BA", "Bosnia & Herzegovina" },
    .{ "BD", "Bangladesh" },      .{ "BE", "Belgium" },          .{ "BG", "Bulgaria" },      .{ "BH", "Bahrain" },
    .{ "BO", "Bolivia" },         .{ "BR", "Brazil" },           .{ "BY", "Belarus" },       .{ "CA", "Canada" },
    .{ "CD", "Congo - Kinshasa" }, .{ "CG", "Congo - Brazzaville" }, .{ "CH", "Switzerland" }, .{ "CI", "Côte d’Ivoire" },
    .{ "CL", "Chile" },           .{ "CM", "Cameroon" },         .{ "CN", "China" },         .{ "CO", "Colombia" },
    .{ "CR", "Costa Rica" },      .{ "CU", "Cuba" },             .{ "CY", "Cyprus" },        .{ "CZ", "Czechia" },
    .{ "DE", "Germany" },         .{ "DK", "Denmark" },          .{ "DO", "Dominican Republic" }, .{ "DZ", "Algeria" },
    .{ "EC", "Ecuador" },         .{ "EE", "Estonia" },          .{ "EG", "Egypt" },         .{ "ES", "Spain" },
    .{ "ET", "Ethiopia" },        .{ "EU", "European Union" },   .{ "FI", "Finland" },       .{ "FR", "France" },
    .{ "GB", "United Kingdom" },  .{ "GE", "Georgia" },          .{ "GH", "Ghana" },         .{ "GR", "Greece" },
    .{ "GT", "Guatemala" },       .{ "HK", "Hong Kong SAR China" }, .{ "HN", "Honduras" },   .{ "HR", "Croatia" },
    .{ "HU", "Hungary" },         .{ "ID", "Indonesia" },        .{ "IE", "Ireland" },       .{ "IL", "Israel" },
    .{ "IN", "India" },           .{ "IQ", "Iraq" },             .{ "IR", "Iran" },          .{ "IS", "Iceland" },
    .{ "IT", "Italy" },           .{ "JM", "Jamaica" },          .{ "JO", "Jordan" },        .{ "JP", "Japan" },
    .{ "KE", "Kenya" },           .{ "KH", "Cambodia" },         .{ "KP", "North Korea" },   .{ "KR", "South Korea" },
    .{ "KW", "Kuwait" },          .{ "KZ", "Kazakhstan" },       .{ "LB", "Lebanon" },       .{ "LI", "Liechtenstein" },
    .{ "LK", "Sri Lanka" },       .{ "LT", "Lithuania" },        .{ "LU", "Luxembourg" },    .{ "LV", "Latvia" },
    .{ "LY", "Libya" },           .{ "MA", "Morocco" },          .{ "MC", "Monaco" },        .{ "MD", "Moldova" },
    .{ "ME", "Montenegro" },      .{ "MK", "North Macedonia" },  .{ "MM", "Myanmar (Burma)" }, .{ "MN", "Mongolia" },
    .{ "MO", "Macao SAR China" }, .{ "MT", "Malta" },            .{ "MX", "Mexico" },        .{ "MY", "Malaysia" },
    .{ "NG", "Nigeria" },         .{ "NI", "Nicaragua" },        .{ "NL", "Netherlands" },   .{ "NO", "Norway" },
    .{ "NP", "Nepal" },           .{ "NZ", "New Zealand" },      .{ "OM", "Oman" },          .{ "PA", "Panama" },
    .{ "PE", "Peru" },            .{ "PH", "Philippines" },      .{ "PK", "Pakistan" },      .{ "PL", "Poland" },
    .{ "PR", "Puerto Rico" },     .{ "PS", "Palestinian Territories" }, .{ "PT", "Portugal" }, .{ "PY", "Paraguay" },
    .{ "QA", "Qatar" },           .{ "RO", "Romania" },          .{ "RS", "Serbia" },        .{ "RU", "Russia" },
    .{ "SA", "Saudi Arabia" },    .{ "SD", "Sudan" },            .{ "SE", "Sweden" },        .{ "SG", "Singapore" },
    .{ "SI", "Slovenia" },        .{ "SK", "Slovakia" },         .{ "SM", "San Marino" },    .{ "SN", "Senegal" },
    .{ "SV", "El Salvador" },     .{ "SY", "Syria" },            .{ "TH", "Thailand" },      .{ "TN", "Tunisia" },
    .{ "TR", "Türkiye" },         .{ "TW", "Taiwan" },           .{ "TZ", "Tanzania" },      .{ "UA", "Ukraine" },
    .{ "UG", "Uganda" },          .{ "UN", "United Nations" },   .{ "US", "United States" }, .{ "UY", "Uruguay" },
    .{ "UZ", "Uzbekistan" },      .{ "VA", "Vatican City" },     .{ "VE", "Venezuela" },     .{ "VN", "Vietnam" },
    .{ "YE", "Yemen" },           .{ "ZA", "South Africa" },     .{ "ZM", "Zambia" },        .{ "ZW", "Zimbabwe" },
};

const fields = [_]Pair{
    .{ "era", "era" },       .{ "year", "year" },     .{ "quarter", "quarter" }, .{ "month", "month" },         .{ "weekOfYear", "week" },
    .{ "weekday", "day of the week" }, .{ "day", "day" }, .{ "dayPeriod", "AM/PM" }, .{ "hour", "hour" }, .{ "minute", "minute" },
    .{ "second", "second" }, .{ "timeZoneName", "time zone" },
};

fn find(table: []const Pair, s: []const u8) ?[]const u8 {
    for (table) |x| if (std.mem.eql(u8, x[0], s)) return x[1];
    return null;
}

fn nameOf(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .names, "DisplayNames");
    var buf: [96]u8 = undefined;
    const s = try common.bytes(rt, c.arg(0), &buf);
    var out: [96]u8 = undefined;
    var code: []const u8 = s;
    const found: ?[]const u8 = switch (f.kind) {
        .language => {
            const n = common.parseTag(s) orelse return badCode(rt, s);
            if (n.base().len != n.len) return badCode(rt, s);
            return language(rt, f, &n);
        },
        .region => blk: {
            const two = s.len == 2 and std.ascii.isAlphabetic(s[0]) and std.ascii.isAlphabetic(s[1]);
            const digits = s.len == 3 and std.ascii.isDigit(s[0]) and std.ascii.isDigit(s[1]) and std.ascii.isDigit(s[2]);
            if (!two and !digits) return badCode(rt, s);
            code = std.ascii.upperString(&out, s);
            if (f.style != .long) {
                if (std.mem.eql(u8, code, "US") or std.mem.eql(u8, code, "UN")) break :blk code;
                if (std.mem.eql(u8, code, "GB")) break :blk "UK";
                if (std.mem.eql(u8, code, "HK")) break :blk "Hong Kong";
                if (std.mem.eql(u8, code, "MO")) break :blk "Macao";
            }
            break :blk find(&regions, code);
        },
        .script => blk: {
            if (s.len != 4) return badCode(rt, s);
            for (s) |x| if (!std.ascii.isAlphabetic(x)) return badCode(rt, s);
            _ = std.ascii.lowerString(&out, s);
            out[0] = std.ascii.toUpper(out[0]);
            code = out[0..4];
            break :blk find(&scripts, code);
        },
        .currency => blk: {
            if (s.len != 3) return badCode(rt, s);
            for (s) |x| if (!std.ascii.isAlphabetic(x)) return badCode(rt, s);
            code = std.ascii.upperString(&out, s);
            const x = numbers.currencyOf(code) orelse break :blk null;
            break :blk switch (f.style) {
                .long => title(&buf, x.one),
                .short => x.symbol,
                .narrow => if (x.narrow.len > 0) x.narrow else x.symbol,
            };
        },
        .calendar => blk: {
            var it = std.mem.splitScalar(u8, s, '-');
            while (it.next()) |x| {
                if (x.len < 3 or x.len > 8) return badCode(rt, s);
                for (x) |y| if (!std.ascii.isAlphanumeric(y)) return badCode(rt, s);
            }
            code = std.ascii.lowerString(&out, s);
            break :blk if (std.mem.eql(u8, code, "gregory")) "Gregorian Calendar" else if (std.mem.eql(u8, code, "iso8601")) "Gregorian Calendar (Year First)" else null;
        },
        .dateTimeField => find(&fields, s) orelse return badCode(rt, s),
    };
    if (found == null and !f.code) return .undefined;
    return .{ .string = try string.fromUtf8(rt, found orelse code) };
}

fn badCode(rt: *Runtime, s: []const u8) Error {
    return rt.throwRange("Invalid argument to Intl.DisplayNames.prototype.of: {s}", .{s});
}

/// "Japanese yen" stands alone as "Japanese Yen".
fn title(buf: *[96]u8, s: []const u8) []const u8 {
    for (s, 0..) |c, i| buf[i] = if (i == 0 or s[i - 1] == ' ') std.ascii.toUpper(c) else c;
    return buf[0..s.len];
}

fn language(rt: *Runtime, f: *const Names, n: *const common.Name) Error!Value {
    const s = n.text();
    var b: string.Builder = .init(rt);
    defer b.deinit();
    var used: usize = 0;
    const name = blk: {
        if (!f.standard) {
            // The longest beginning with a name of its own.
            var end = s.len;
            while (true) {
                if (find(&dialects, s[0..end])) |x| {
                    used = end;
                    break :blk x;
                }
                end = std.mem.lastIndexOfScalar(u8, s[0..end], '-') orelse break;
            }
        }
        used = std.mem.indexOfScalar(u8, s, '-') orelse s.len;
        break :blk find(&languages, s[0..used]) orelse if (f.code) return .{ .string = try string.fromLatin1(rt, s) } else return .undefined;
    };
    try b.string(try string.fromUtf8(rt, name));
    if (used < s.len) {
        try b.latin1(" (");
        var it = std.mem.splitScalar(u8, s[used + 1 ..], '-');
        var first = true;
        while (it.next()) |x| {
            if (!first) try b.latin1(", ");
            first = false;
            const y = (if (x.len == 4 and std.ascii.isAlphabetic(x[0])) find(&scripts, x) else find(&regions, x)) orelse x;
            try b.string(try string.fromUtf8(rt, y));
        }
        try b.latin1(")");
    }
    return .{ .string = try b.finish() };
}

fn namesOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .names, "DisplayNames");
    const o = try rt.newObject();
    try common.putText(rt, o, "locale", f.locale.text());
    try common.putText(rt, o, "style", @tagName(f.style));
    try common.putText(rt, o, "type", @tagName(f.kind));
    try common.putText(rt, o, "fallback", if (f.code) "code" else "none");
    if (f.kind == .language) try common.putText(rt, o, "languageDisplay", if (f.standard) "standard" else "dialect");
    return .{ .object = o };
}

pub const names_methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = namesOptions },
    .{ .name = "of", .f = nameOf, .len = 1 },
};

// Locale ----------------------------------------------------------------------------------

pub const Tag = struct {
    name: common.Name,

    const Part = enum(u32) { language, script, region, base };

    fn part(t: *const Tag, which: Part) ?[]const u8 {
        const s = t.name.base();
        if (which == .base) return s;
        var it = std.mem.splitScalar(u8, s, '-');
        const lang = it.next().?;
        if (which == .language) return lang;
        var x = it.next() orelse return null;
        if (x.len == 4 and std.ascii.isAlphabetic(x[0])) {
            if (which == .script) return x;
            x = it.next() orelse return null;
        } else if (which == .script) return null;
        return if (x.len == 2 or x.len == 3 and std.ascii.isDigit(x[0])) x else null;
    }

    /// The value of a keyword of the `-u-` extension; "" for a keyword alone.
    fn keyword(t: *const Tag, key: *const [2]u8) ?[]const u8 {
        const s = t.name.text();
        const at = std.mem.indexOf(u8, s[t.name.base().len..], "-u-") orelse return null;
        var i = t.name.base().len + at + 3;
        var found: ?[2]usize = null;
        while (i < s.len) {
            const end = std.mem.indexOfScalarPos(u8, s, i, '-') orelse s.len;
            const x = s[i..end];
            if (x.len == 1) break;
            if (x.len == 2) {
                if (found) |f| return s[f[0]..f[1]];
                if (std.mem.eql(u8, x, key)) found = .{ @min(end + 1, s.len), end };
            } else if (found) |*f| f[1] = end;
            i = end + 1;
        }
        const f = found orelse return null;
        return if (f[1] < f[0]) "" else s[f[0]..f[1]];
    }
};

const Keyword = struct { option: []const u8, key: *const [2]u8 };
/// In the order the constructor reads them.
const keywords = [_]Keyword{
    .{ .option = "calendar", .key = "ca" },
    .{ .option = "collation", .key = "co" },
    .{ .option = "firstDayOfWeek", .key = "fw" },
    .{ .option = "hourCycle", .key = "hc" },
    .{ .option = "caseFirst", .key = "kf" },
    .{ .option = "numeric", .key = "kn" },
    .{ .option = "numberingSystem", .key = "nu" },
};

pub fn localeConstructor(rt: *Runtime, c: *const Call) Error!Value {
    const nt = try newTarget(rt, c, "Locale");
    if (c.arg(0) != .string and c.arg(0) != .object) return rt.throwType("First argument to Intl.Locale constructor can't be empty or missing", .{});
    const given: Tag = .{ .name = try common.tagOf(rt, c.arg(0)) };
    const o = try common.options(rt, c.arg(1), .loose);
    var bufs: [4][16]u8 = undefined;
    const lang = try common.textOption(rt, o, "language", &bufs[0]);
    if (lang) |s| if (common.parseTag(s) == null or std.mem.indexOfScalar(u8, s, '-') != null) return rt.throwRange("Incorrect locale information provided", .{});
    const script = try common.textOption(rt, o, "script", &bufs[1]);
    if (script) |s| if (s.len != 4 or !letters(s)) return rt.throwRange("Incorrect locale information provided", .{});
    const region = try common.textOption(rt, o, "region", &bufs[2]);
    if (region) |s| if (!(s.len == 2 and letters(s) or s.len == 3 and std.ascii.isDigit(s[0]) and std.ascii.isDigit(s[1]) and std.ascii.isDigit(s[2]))) return rt.throwRange("Incorrect locale information provided", .{});

    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    build(rt, &given, o, &w, lang, script, region) catch |e| switch (e) {
        error.WriteFailed => return rt.throwRange("Incorrect locale information provided", .{}),
        else => |x| return x,
    };
    const n = common.parseTag(w.buffered()) orelse return rt.throwRange("Incorrect locale information provided", .{});
    return common.create(rt, nt, .intl_locale_prototype, .{ .locale = .{ .name = n } });
}

fn letters(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

fn build(rt: *Runtime, given: *const Tag, o: ?*Object, w: *std.Io.Writer, lang: ?[]const u8, script: ?[]const u8, region: ?[]const u8) (Error || error{WriteFailed})!void {
    const base = given.name.base();
    try w.writeAll(lang orelse given.part(.language).?);
    if (script orelse given.part(.script)) |s| try w.print("-{s}", .{s});
    if (region orelse given.part(.region)) |s| try w.print("-{s}", .{s});
    // Variants come after what was replaced.
    var at = given.part(.language).?.len;
    if (given.part(.script)) |s| at += s.len + 1;
    if (given.part(.region)) |s| at += s.len + 1;
    try w.writeAll(base[at..]);

    const rest = given.name.text()[base.len..];
    const ext = std.mem.indexOf(u8, rest, "-u-");
    var end: usize = rest.len;
    if (ext) |i| {
        // To the next singleton.
        var j = i + 3;
        end = rest.len;
        while (j + 1 < rest.len) : (j += 1) if (rest[j] == '-' and j + 2 < rest.len and rest[j + 2] == '-') {
            end = j;
            break;
        };
    }
    var private = std.mem.indexOf(u8, rest, "-x-") orelse rest.len;
    if (ext == null) end = private else private = @max(private, end);
    try w.writeAll(rest[0 .. ext orelse private]);
    var some = false;
    for (keywords) |k| {
        var kb: [40]u8 = undefined;
        const x = try common.textOption(rt, o, k.option, &kb);
        var value: ?[]const u8 = given.keyword(k.key);
        if (x) |s| {
            if (k.key[0] == 'k' and k.key[1] == 'n') {
                // A boolean; `textOption` has already read it.
                value = if (std.mem.eql(u8, s, "false") or s.len == 0 or std.mem.eql(u8, s, "0") or std.mem.eql(u8, s, "null") or std.mem.eql(u8, s, "NaN")) "false" else "";
            } else if (k.key[0] == 'h') {
                _ = std.meta.stringToEnum(enum { h11, h12, h23, h24 }, s) orelse return rt.throwRange("Value {s} out of range for Intl.Locale options property {s}", .{ s, k.option });
                value = s;
            } else if (std.mem.eql(u8, k.key, "kf")) {
                _ = std.meta.stringToEnum(enum { upper, lower, false }, s) orelse return rt.throwRange("Value {s} out of range for Intl.Locale options property {s}", .{ s, k.option });
                value = s;
            } else {
                var it = std.mem.splitScalar(u8, s, '-');
                while (it.next()) |y| {
                    if (y.len < 3 or y.len > 8) return rt.throwRange("Value {s} out of range for Intl.Locale options property {s}", .{ s, k.option });
                    for (y) |z| if (!std.ascii.isAlphanumeric(z)) return rt.throwRange("Value {s} out of range for Intl.Locale options property {s}", .{ s, k.option });
                }
                value = s;
            }
        }
        const s = value orelse continue;
        if (!some) try w.writeAll("-u");
        some = true;
        try w.print("-{s}", .{k.key});
        if (s.len > 0 and !std.mem.eql(u8, s, "true")) try w.print("-{s}", .{s});
    }
    if (ext != null) try w.writeAll(rest[end..]) else try w.writeAll(rest[private..]);
}

/// Magic: a `Tag.Part`.
fn localePart(rt: *Runtime, c: *const Call) Error!Value {
    const t = try common.self(rt, c.this, .locale, "Locale");
    return .{ .string = try string.fromLatin1(rt, t.part(@enumFromInt(c.native().magic)) orelse return .undefined) };
}

/// Magic: a place in `keywords`.
fn localeKeyword(rt: *Runtime, c: *const Call) Error!Value {
    const t = try common.self(rt, c.this, .locale, "Locale");
    const k = keywords[c.native().magic];
    const x = t.keyword(k.key);
    if (std.mem.eql(u8, k.key, "kn")) return .{ .bool = if (x) |s| s.len == 0 or std.mem.eql(u8, s, "true") else false };
    return .{ .string = try string.fromLatin1(rt, x orelse return .undefined) };
}

fn localeString(rt: *Runtime, c: *const Call) Error!Value {
    const t = try common.self(rt, c.this, .locale, "Locale");
    return .{ .string = try string.fromLatin1(rt, t.name.text()) };
}

/// Likely subtags of common languages: enough to write a tag out in full, or to shorten it.
const likely = [_][3][]const u8{
    .{ "ar", "Arab", "EG" }, .{ "bg", "Cyrl", "BG" }, .{ "bn", "Beng", "BD" }, .{ "cs", "Latn", "CZ" }, .{ "da", "Latn", "DK" },
    .{ "de", "Latn", "DE" }, .{ "el", "Grek", "GR" }, .{ "en", "Latn", "US" }, .{ "es", "Latn", "ES" }, .{ "et", "Latn", "EE" },
    .{ "fa", "Arab", "IR" }, .{ "fi", "Latn", "FI" }, .{ "fr", "Latn", "FR" }, .{ "he", "Hebr", "IL" }, .{ "hi", "Deva", "IN" },
    .{ "hr", "Latn", "HR" }, .{ "hu", "Latn", "HU" }, .{ "id", "Latn", "ID" }, .{ "it", "Latn", "IT" }, .{ "ja", "Jpan", "JP" },
    .{ "ko", "Kore", "KR" }, .{ "lt", "Latn", "LT" }, .{ "lv", "Latn", "LV" }, .{ "nl", "Latn", "NL" }, .{ "no", "Latn", "NO" },
    .{ "pl", "Latn", "PL" }, .{ "pt", "Latn", "BR" }, .{ "ro", "Latn", "RO" }, .{ "ru", "Cyrl", "RU" }, .{ "sk", "Latn", "SK" },
    .{ "sl", "Latn", "SI" }, .{ "sr", "Cyrl", "RS" }, .{ "sv", "Latn", "SE" }, .{ "th", "Thai", "TH" }, .{ "tr", "Latn", "TR" },
    .{ "uk", "Cyrl", "UA" }, .{ "vi", "Latn", "VN" }, .{ "zh", "Hans", "CN" },
};

/// `maximize` (magic 0) and `minimize` (1).
fn localeLikely(rt: *Runtime, c: *const Call) Error!Value {
    const t = try common.self(rt, c.this, .locale, "Locale");
    var n = t.name;
    const lang = t.part(.language).?;
    var script = t.part(.script);
    var region = t.part(.region);
    for (likely) |x| if (std.mem.eql(u8, x[0], lang)) {
        // Chinese is written in the traditional way in these places.
        const traditional = std.mem.eql(u8, lang, "zh") and if (region) |r| std.mem.eql(u8, r, "TW") or std.mem.eql(u8, r, "HK") or std.mem.eql(u8, r, "MO") else if (script) |s| std.mem.eql(u8, s, "Hant") else false;
        const s: []const u8 = if (traditional) "Hant" else x[1];
        const r: []const u8 = if (traditional) "TW" else x[2];
        if (c.native().magic == 0) {
            script = script orelse s;
            region = region orelse r;
        } else {
            const usual_script = script == null or std.mem.eql(u8, script.?, s);
            const usual_region = region == null or std.mem.eql(u8, region.?, r);
            if (traditional) {
                // "zh" alone means the simplified script; the place says it shorter.
                region = region orelse r;
                if (usual_script) script = null;
            } else {
                if (usual_script) script = null;
                if (usual_region and script == null) region = null;
            }
        }
        var buf: [128]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        const all = t.name.text();
        var at = lang.len;
        if (t.part(.script)) |y| at += y.len + 1;
        if (t.part(.region)) |y| at += y.len + 1;
        w.writeAll(lang) catch unreachable;
        if (script) |y| w.print("-{s}", .{y}) catch unreachable;
        if (region) |y| w.print("-{s}", .{y}) catch unreachable;
        w.writeAll(all[at..]) catch break;
        n = common.parseTag(w.buffered()) orelse break;
        break;
    };
    return common.create(rt, rt.realm.get(.intl_locale), .intl_locale_prototype, .{ .locale = .{ .name = n } });
}

pub const locale_methods = blk: {
    var out: [7 + keywords.len]function.Def = undefined;
    for ([_][]const u8{ "language", "script", "region", "baseName" }, 0..) |n, i| out[i] = .{ .name = n, .f = localePart, .kind = .getter, .magic = i };
    out[4] = .{ .name = "toString", .f = localeString };
    out[5] = .{ .name = "maximize", .f = localeLikely, .magic = 0 };
    out[6] = .{ .name = "minimize", .f = localeLikely, .magic = 1 };
    for (keywords, 0..) |k, i| out[7 + i] = .{ .name = k.option, .f = localeKeyword, .kind = .getter, .magic = i };
    const done = out;
    break :blk done;
};
