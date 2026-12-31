//! `Intl.Collator`: an order of text that readers of English expect. Words are compared by
//! their letters, then by accents, then by capitals. Letters come in the order of their
//! scripts' code points; the Unicode collation tables are not there.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const unicode = @import("../unicode.zig");
const function = @import("../builtins/function.zig");
const common = @import("common.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;
const View = string.View;

pub const Collator = struct {
    locale: common.Locale = .@"en-US",
    tail: common.Tail = .{},
    sorting: bool = true,
    sensitivity: enum { base, accent, case, variant } = .variant,
    ignore_punctuation: bool = false,
    numeric: bool = false,
    case_first: enum { upper, lower, false } = .false,

    pub fn compare(f: *const Collator, rt: *Runtime, a: View, b: View) Error!std.math.Order {
        // Both are read whole for their class; the letters after that, up to the shorter one's end.
        try rt.tick((a.len() + b.len()) / 8 + 1);
        var wide_a: std.ArrayList(u21) = .empty;
        defer wide_a.deinit(rt.gpa);
        var wide_b: std.ArrayList(u21) = .empty;
        defer wide_b.deinit(rt.gpa);
        const plain = isAscii(a) and isAscii(b);
        // Equal ASCII decides nothing. A run of digits has to be read from its start.
        const same = if (plain and !f.numeric and a == .latin1 and b == .latin1)
            std.mem.findDiff(u8, a.latin1, b.latin1) orelse a.len()
        else
            0;
        if (plain) {
            try rt.tick((@min(a.len(), b.len()) - same) * 4);
        } else {
            try rt.tick((a.len() + b.len()) * 8);
            wide_a = try decomposed(rt, a);
            wide_b = try decomposed(rt, b);
        }
        var x: Source = .{ .f = f, .text = if (plain) .{ .view = a } else .{ .points = wide_a.items }, .i = same };
        var y: Source = .{ .f = f, .text = if (plain) .{ .view = b } else .{ .points = wide_b.items }, .i = same };
        var accents: std.math.Order = .eq;
        var cases: std.math.Order = .eq;
        while (true) {
            const p = x.next();
            const q = y.next();
            if (f.numeric and p.digit() and q.digit()) {
                const o = numbers(&x, &y, p, q);
                if (o != .eq) return o;
                continue;
            }
            if (p.letter != q.letter) return std.math.order(p.letter, q.letter);
            if (accents == .eq) accents = std.math.order(p.marks, q.marks);
            if (cases == .eq) cases = std.math.order(p.upper, q.upper);
            if (p.letter == 0) break;
        }
        const by_accent = f.sensitivity == .accent or f.sensitivity == .variant;
        const by_case = f.sensitivity == .case or f.sensitivity == .variant;
        if (by_accent and accents != .eq) return accents;
        if (by_case and cases != .eq) return if (f.case_first == .upper) cases.invert() else cases;
        return .eq;
    }
};

/// Two runs of digits, compared as numbers.
fn numbers(x: *Source, y: *Source, first_x: Element, first_y: Element) std.math.Order {
    var p = first_x;
    var q = first_y;
    while (p.letter == digit_0) p = x.next();
    while (q.letter == digit_0) q = y.next();
    var o: std.math.Order = .eq;
    while (p.digit() and q.digit()) {
        if (o == .eq) o = std.math.order(p.letter, q.letter);
        p = x.next();
        q = y.next();
    }
    // The longer run is the greater number.
    if (p.digit()) return .gt;
    if (q.digit()) return .lt;
    x.held = p;
    y.held = q;
    return o;
}

/// `letter` 0: the end.
const Element = struct {
    letter: u32 = 0,
    marks: u64 = 0,
    upper: u2 = 0,

    fn digit(e: Element) bool {
        return e.letter >= digit_0 and e.letter < digit_0 + 10;
    }
};

/// The order of ASCII signs before digits and letters, as in the root collation of CLDR.
const signs = "\t\n\x0b\x0c\r _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$";
const digit_0 = 0x100;
const letter_a = 0x200;
/// Behind Latin letters; signs beyond ASCII stand before the digits.
const others = 0x1000;

const Source = struct {
    f: *const Collator,
    text: union(enum) { view: View, points: []const u21 },
    i: usize = 0,
    /// The second letter of a pair such as æ.
    pending: ?Element = null,
    held: ?Element = null,

    fn peek(s: *const Source) ?u21 {
        return switch (s.text) {
            .view => |w| if (s.i < w.len()) @intCast(w.at(s.i)) else null,
            .points => |p| if (s.i < p.len) p[s.i] else null,
        };
    }

    fn next(s: *Source) Element {
        if (s.held) |e| {
            s.held = null;
            return e;
        }
        if (s.pending) |e| {
            s.pending = null;
            return e;
        }
        while (s.peek()) |c| {
            s.i += 1;
            var e = s.element(c) orelse continue;
            while (s.peek()) |m| : (s.i += 1) {
                if (m < 0x300 or !unicode.inCategory("Nonspacing_Mark", m)) break;
                e.marks = e.marks *% 0x400 +% (m & 0x3ff) +% 1;
            }
            return e;
        }
        return .{};
    }

    /// Null: it does not count.
    fn element(s: *Source, c: u21) ?Element {
        if (c < 0x80) {
            const b: u8 = @intCast(c);
            if (std.ascii.isDigit(b)) return .{ .letter = digit_0 + @as(u32, b - '0') };
            if (std.ascii.isAlphabetic(b)) return .{ .letter = letter_a + @as(u32, (b | 0x20) - 'a'), .upper = @intFromBool(b < 'a') };
            const i = std.mem.indexOfScalar(u8, signs, b) orelse return null;
            // In the root collation spaces and punctuation, up to "%", can be left out; "`" to "$" cannot.
            if (s.f.ignore_punctuation and i < std.mem.indexOfScalar(u8, signs, '`').?) return null;
            return .{ .letter = 1 + @as(u32, @intCast(i)) };
        }
        const pair: ?struct { u8, u8, bool } = switch (c) {
            'ß' => .{ 's', 's', false },
            0x1e9e => .{ 's', 's', true },
            'æ' => .{ 'a', 'e', false },
            'Æ' => .{ 'a', 'e', true },
            'œ' => .{ 'o', 'e', false },
            'Œ' => .{ 'o', 'e', true },
            'ø' => .{ 'o', 0, false },
            'Ø' => .{ 'o', 0, true },
            'ł' => .{ 'l', 0, false },
            'Ł' => .{ 'l', 0, true },
            'đ' => .{ 'd', 0, false },
            'Đ' => .{ 'd', 0, true },
            'ı' => .{ 'i', 0, false },
            else => null,
        };
        if (pair) |p| {
            if (p[1] != 0) s.pending = .{ .letter = letter_a + @as(u32, p[1] - 'a'), .marks = 1, .upper = @intFromBool(p[2]) };
            return .{ .letter = letter_a + @as(u32, p[0] - 'a'), .marks = 1, .upper = @intFromBool(p[2]) };
        }
        if (unicode.inSet("Default_Ignorable_Code_Point", c)) return null;
        const small = unicode.toLower(c);
        if (small != c) return .{ .letter = others + @as(u32, small), .upper = 1 };
        if (c >= 0x370 and unicode.inSet("Alphabetic", c)) return .{ .letter = others + @as(u32, c) };
        if (unicode.isSpace(c)) return s.element(' ');
        if (s.f.ignore_punctuation and unicode.inCategory("Punctuation", c)) return null;
        if (c < 0x100) return .{ .letter = 0x40 + @as(u32, c - 0x80) };
        return .{ .letter = others + @as(u32, c) };
    }
};

fn isAscii(w: View) bool {
    switch (w) {
        .latin1 => |s| for (s) |c| if (c >= 0x80) return false,
        .wide => |s| for (s) |c| if (c >= 0x80) return false,
    }
    return true;
}

fn decomposed(rt: *Runtime, w: View) Error!std.ArrayList(u21) {
    var in: std.ArrayList(u21) = .empty;
    defer in.deinit(rt.gpa);
    try in.ensureTotalCapacity(rt.gpa, w.len());
    var i: usize = 0;
    while (i < w.len()) {
        const c = w.codePoint(i);
        i += c.len;
        try in.append(rt.gpa, c.cp);
    }
    return unicode.normalize(rt.gpa, in.items, .nfd);
}

// For scripts -----------------------------------------------------------------------------

fn read(rt: *Runtime, locales: Value, given: Value) Error!Collator {
    var asked: common.Name = .{};
    var f: Collator = .{ .locale = try common.resolveTag(rt, locales, &asked) };
    const o = try common.options(rt, given, .loose);
    const Usage = enum { sort, search };
    f.sorting = try common.choice(rt, o, "usage", Usage, .sort) == .sort;
    _ = try common.choice(rt, o, "localeMatcher", enum { lookup, @"best fit" }, .@"best fit");
    try common.wellFormed(rt, o, "collation");
    const kn: ?bool = if (asked.keyword("kn")) |s| (if (s.len == 0) true else if (std.mem.eql(u8, s, "false")) false else null) else null;
    const kf = std.meta.stringToEnum(@TypeOf(f.case_first), asked.keyword("kf") orelse "");
    f.numeric = try common.flag(rt, o, "numeric") orelse kn orelse false;
    f.case_first = try common.maybe(rt, o, "caseFirst", @TypeOf(f.case_first)) orelse kf orelse .false;
    if (kf) |x| if (x == f.case_first) f.tail.keep("kf", @tagName(x));
    if (kn) |x| if (x == f.numeric) f.tail.keep("kn", if (x) "" else "false");
    f.sensitivity = try common.choice(rt, o, "sensitivity", @TypeOf(f.sensitivity), .variant);
    f.ignore_punctuation = try common.flag(rt, o, "ignorePunctuation") orelse false;
    return f;
}

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    return common.create(rt, c.new_target orelse c.func, .intl_collator_prototype, .{ .collator = try read(rt, c.arg(0), c.arg(1)) });
}

fn result(o: std.math.Order) Value {
    return .num(@as(i32, switch (o) {
        .lt => -1,
        .eq => 0,
        .gt => 1,
    }));
}

fn compareGetter(rt: *Runtime, c: *const Call) Error!Value {
    _ = try common.self(rt, c.this, .collator, "Collator");
    return common.bound(rt, c.this.object, compareBound, 2);
}

fn compareBound(rt: *Runtime, c: *const Call) Error!Value {
    const a = try rt.toStr(c.arg(0));
    try rt.heap.root(&a.cell);
    const b = try rt.toStr(c.arg(1));
    const f = &c.native().slots[0].object.data.intl.data.collator;
    const w = try a.view(rt);
    return result(try f.compare(rt, w, try b.view(rt)));
}

fn resolvedOptions(rt: *Runtime, c: *const Call) Error!Value {
    const f = try common.self(rt, c.this, .collator, "Collator");
    const o = try rt.newObject();
    try common.putLocale(rt, o, f.locale, &f.tail);
    try common.putText(rt, o, "usage", if (f.sorting) "sort" else "search");
    try common.putText(rt, o, "sensitivity", @tagName(f.sensitivity));
    try common.put(rt, o, "ignorePunctuation", .{ .bool = f.ignore_punctuation });
    try common.putText(rt, o, "collation", "default");
    try common.put(rt, o, "numeric", .{ .bool = f.numeric });
    try common.putText(rt, o, "caseFirst", @tagName(f.case_first));
    return .{ .object = o };
}

pub const methods = [_]function.Def{
    .{ .name = "resolvedOptions", .f = resolvedOptions },
    .{ .name = "compare", .f = compareGetter, .kind = .getter },
};

/// `localeCompare`. Both strings are rooted.
pub fn localeCompare(rt: *Runtime, a: *string.String, b: *string.String, locales: Value, options: Value) Error!Value {
    const f: Collator = if (locales == .undefined and options == .undefined) .{} else try read(rt, locales, options);
    const w = try a.view(rt);
    return result(try f.compare(rt, w, try b.view(rt)));
}
