//! What the constructors of `Intl` (ECMA-402) share: locales, options and lists of parts.
//! The data is English. A locale that is asked for and not there resolves to en-US, as the
//! standard has it for locales an implementation lacks.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const function = @import("../builtins/function.zig");
const setup = @import("../builtins/setup.zig");
const vm = @import("../vm.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Realm = @import("../realm.zig").Realm;
const Object = obj.Object;
const String = string.String;
const Call = obj.Call;
const Value = v.Value;
const Error = v.Error;

pub const Locale = enum {
    @"en-US",
    en,
    @"en-GB",
    pub fn text(l: Locale) []const u8 {
        return @tagName(l);
    }
};

/// The state of an object an `Intl` constructor made. None of them refers to the heap.
pub const Data = union(enum) {
    number: @import("number.zig").Format,
    plural: @import("number.zig").Plural,
    date: @import("date.zig").Format,
    relative: @import("words.zig").Relative,
    list: @import("words.zig").List,
    collator: @import("collate.zig").Collator,
    segmenter: @import("words.zig").Segmenter,
    names: @import("words.zig").Names,
    locale: @import("words.zig").Tag,
};

pub const Box = struct { data: Data, bound: ?*Object = null };

pub fn create(rt: *Runtime, nt: *Object, slot: Realm.Slot, d: Data) Error!Value {
    const proto = try function.prototypeFor(rt, nt, slot);
    try rt.heap.root(&proto.cell);
    const p = try rt.gpa.create(Box);
    errdefer rt.gpa.destroy(p);
    p.* = .{ .data = d };
    return .{ .object = try Object.create(rt, proto, .{ .intl = p }) };
}

/// The state of `this`, which must come from the constructor called `name`.
pub fn self(rt: *Runtime, x: Value, comptime which: std.meta.Tag(Data), name: []const u8) Error!*@FieldType(Data, @tagName(which)) {
    if (x == .object and x.object.data == .intl and x.object.data.intl.data == which) return &@field(x.object.data.intl.data, @tagName(which));
    return rt.throwType("Method of Intl.{s} called on incompatible receiver {f}", .{ name, rt.fmtValue(x) });
}

pub fn put(rt: *Runtime, o: *Object, name: []const u8, x: Value) Error!void {
    try o.createData(rt, try setup.keyOf(rt, name), x);
}

pub fn putText(rt: *Runtime, o: *Object, name: []const u8, s: []const u8) Error!void {
    try put(rt, o, name, .{ .string = try string.fromUtf8(rt, s) });
}

/// The function that a getter such as `format` gives, made once for each object.
pub fn bound(rt: *Runtime, o: *Object, f: obj.NativeFn, len: u32) Error!Value {
    const box = o.data.intl;
    if (box.bound == null) box.bound = try function.newNative(rt, f, "", len, 0, &.{.{ .object = o }});
    return .{ .object = box.bound.? };
}

// Locales ---------------------------------------------------------------------------------

/// A language tag: letters, digits and `-`, in its canonical case. Longer ones are refused.
pub const Name = struct {
    buf: [96]u8 = undefined,
    len: usize = 0,
    /// More came than there is room for.
    over: bool = false,

    pub fn text(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }

    const add = addPart;

    /// The tag without what follows a singleton such as `-u-`.
    pub fn base(n: *const Name) []const u8 {
        const s = n.text();
        var i: usize = 0;
        while (i + 2 < s.len) : (i += 1) if (s[i] == '-' and s[i + 2] == '-') return s[0..i];
        return s;
    }

    /// The value of a keyword of the `-u-` extension; "" for a keyword alone.
    pub fn keyword(n: *const Name, key: *const [2]u8) ?[]const u8 {
        const s = n.text();
        const at = std.mem.indexOf(u8, s[n.base().len..], "-u-") orelse return null;
        var i = n.base().len + at + 3;
        var found: ?[2]usize = null;
        while (i < s.len) {
            const end = std.mem.indexOfScalarPos(u8, s, i, '-') orelse s.len;
            const x = s[i..end];
            if (x.len == 1) break;
            if (x.len == 2) {
                if (found) |f| return s[f[0]..@max(f[0], f[1])];
                if (std.mem.eql(u8, x, key)) found = .{ @min(end + 1, s.len), end };
            } else if (found) |*f| f[1] = end;
            i = end + 1;
        }
        const f = found orelse return null;
        return s[f[0]..@max(f[0], f[1])];
    }
};

/// The text in `buf`, cut where `buf` ends.
pub fn print(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.print(fmt, args) catch return w.buffered();
    return w.buffered();
}

fn all(s: []const u8, comptime f: fn (u8) bool) bool {
    for (s) |c| if (!f(c)) return false;
    return true;
}

pub fn isVariant(s: []const u8) bool {
    return all(s, std.ascii.isAlphanumeric) and (s.len >= 5 and s.len <= 8 or s.len == 4 and std.ascii.isDigit(s[0]));
}

/// Of what is read as a tag: things said twice may be in it.
const longest = 512;

/// UTS 35, `unicode_locale_id`, with the case of each part made canonical. Null: not one.
pub fn parseTag(s: []const u8) ?Name {
    var n: Name = .{};
    if (s.len == 0 or s.len > longest) return null;
    var it = std.mem.splitScalar(u8, s, '-');
    const lang = it.next().?;
    if (!all(lang, std.ascii.isAlphabetic) or lang.len < 2 or lang.len == 4 or lang.len > 8) return null;
    n.add(lang, .lower);
    var rest = it.next();
    if (rest) |x| if (x.len == 4 and all(x, std.ascii.isAlphabetic)) {
        n.add(x, .title);
        rest = it.next();
    };
    if (rest) |x| if (x.len == 2 and all(x, std.ascii.isAlphabetic) or x.len == 3 and all(x, std.ascii.isDigit)) {
        n.add(x, .upper);
        rest = it.next();
    };
    var list: [longest / 2][]const u8 = undefined;
    var some_variants: usize = 0;
    while (rest) |x| : (rest = it.next()) {
        if (!isVariant(x)) break;
        for (list[0..some_variants]) |y| if (std.ascii.eqlIgnoreCase(x, y)) return null;
        list[some_variants] = x;
        some_variants += 1;
    }
    std.mem.sortUnstable([]const u8, list[0..some_variants], {}, before);
    for (list[0..some_variants]) |x| n.add(x, .lower);
    // Extensions: each singleton once, and something after it; `-x-` takes all the rest.
    var singles: [36]bool = @splat(false);
    while (rest) |x| {
        if (x.len != 1 or !std.ascii.isAlphanumeric(x[0])) return null;
        const c = std.ascii.toLower(x[0]);
        const i: usize = if (std.ascii.isDigit(c)) c - '0' else c - 'a' + 10;
        if (singles[i]) return null;
        singles[i] = true;
        n.add(x, .lower);
        var some = false;
        rest = it.next();
        if (c == 'u') {
            var len: usize = 0;
            while (rest) |y| : (rest = it.next()) {
                if (y.len == 1) break;
                if (y.len == 0 or y.len > 8 or !all(y, std.ascii.isAlphanumeric)) return null;
                list[len] = y;
                len += 1;
            }
            if (len == 0 or !addKeywords(&n, list[0..len])) return null;
            continue;
        }
        while (rest) |y| : (rest = it.next()) {
            if (y.len == 0 or y.len > 8 or !all(y, std.ascii.isAlphanumeric)) return null;
            if (y.len == 1 and c != 'x') break;
            n.add(y, .lower);
            some = true;
        }
        if (!some) return null;
    }
    return if (n.over) null else n;
}

fn before(_: void, a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

/// The `-u-` extension: attributes, then keywords, each in order and the first of its name only.
/// A value of "true" goes without saying.
fn addKeywords(n: *Name, list: [][]const u8) bool {
    var at: usize = 0;
    while (at < list.len and list[at].len > 2) at += 1;
    std.mem.sortUnstable([]const u8, list[0..at], {}, before);
    for (list[0..at], 0..) |x, i| if (i == 0 or !std.ascii.eqlIgnoreCase(x, list[i - 1])) n.add(x, .lower);
    var keys: [longest / 3 + 1]usize = undefined;
    var len: usize = 0;
    for (list[at..], at..) |x, i| if (x.len == 2) {
        if (!std.ascii.isAlphabetic(x[1])) return false;
        for (keys[0..len]) |k| {
            if (std.ascii.eqlIgnoreCase(list[k], x)) break;
        } else {
            keys[len] = i;
            len += 1;
        }
    };
    std.mem.sortUnstable(usize, keys[0..len], list, struct {
        fn f(l: [][]const u8, a: usize, b: usize) bool {
            return before({}, l[a], l[b]);
        }
    }.f);
    for (keys[0..len]) |k| {
        n.add(list[k], .lower);
        var end = k + 1;
        while (end < list.len and list[end].len > 2) end += 1;
        if (end == k + 2) {
            if (std.ascii.eqlIgnoreCase(list[k + 1], "true")) continue;
            const yes = for ([_][]const u8{ "kb", "kc", "kh", "kk", "kn" }) |x| {
                if (std.ascii.eqlIgnoreCase(x, list[k])) break true;
            } else false;
            if (yes and std.ascii.eqlIgnoreCase(list[k + 1], "yes")) continue;
        }
        for (list[k + 1 .. end]) |x| n.add(x, .lower);
    }
    return true;
}

const Case = enum { lower, title, upper };

fn addPart(n: *Name, s: []const u8, how: Case) void {
    if (n.len + s.len + 1 > n.buf.len) n.over = true;
    if (n.over) return;
    if (n.len > 0) {
        n.buf[n.len] = '-';
        n.len += 1;
    }
    for (s, 0..) |c, i| {
        const up = how == .upper or how == .title and i == 0;
        n.buf[n.len] = if (up) std.ascii.toUpper(c) else std.ascii.toLower(c);
        n.len += 1;
    }
}

/// A tag given by a script, as a string or an `Intl.Locale`.
pub fn tagOf(rt: *Runtime, x: Value) Error!Name {
    if (x == .object and x.object.data == .intl and x.object.data.intl.data == .locale) return x.object.data.intl.data.locale.name;
    if (x != .string and x != .object) return rt.throwType("Incorrect locale information provided", .{});
    const s = try rt.toStr(x);
    const w = try s.view(rt);
    var buf: [96]u8 = undefined;
    if (w.len() <= buf.len) {
        for (0..w.len()) |i| buf[i] = if (w.at(i) < 0x80) @intCast(w.at(i)) else '?';
        if (parseTag(buf[0..w.len()])) |n| return n;
    }
    return rt.throwRange("Incorrect locale information provided", .{});
}

/// CanonicalizeLocaleList, one tag at a time to `f`.
pub fn eachTag(rt: *Runtime, x: Value, ctx: anytype, comptime f: fn (@TypeOf(ctx), Name) Error!void) Error!void {
    if (x == .undefined) return;
    if (x == .string or x == .object and x.object.data == .intl and x.object.data.intl.data == .locale) return f(ctx, try tagOf(rt, x));
    const o = try rt.toObject(x);
    try rt.heap.root(&o.cell);
    const n = try rt.toLength(try o.get(rt, rt.key(.length)));
    for (0..@intCast(n)) |i| {
        try rt.tick(1);
        const k = try @import("../convert.zig").indexKey(rt, i);
        if (!try o.has(rt, k)) continue;
        const e = try o.get(rt, k);
        const m = rt.heap.mark();
        defer rt.heap.release(m);
        try rt.rootValue(e);
        try f(ctx, try tagOf(rt, e));
    }
}

/// The locale there is data for that `n` asks for, by leaving out parts from its end.
pub fn supported(n: *const Name) ?Locale {
    var s = n.base();
    while (true) {
        if (std.meta.stringToEnum(Locale, s)) |l| return l;
        s = s[0 .. std.mem.lastIndexOfScalar(u8, s, '-') orelse return null];
    }
}

pub fn resolve(rt: *Runtime, x: Value) Error!Locale {
    var asked: Name = .{};
    return resolveTag(rt, x, &asked);
}

/// `asked` gets the tag that led to the locale, for its keywords.
pub fn resolveTag(rt: *Runtime, x: Value, asked: *Name) Error!Locale {
    const At = struct { found: ?Locale = null, asked: *Name };
    var at: At = .{ .asked = asked };
    try eachTag(rt, x, &at, struct {
        fn f(a: *At, n: Name) Error!void {
            if (a.found != null) return;
            a.found = supported(&n) orelse return;
            a.asked.* = n;
        }
    }.f);
    return at.found orelse .@"en-US";
}

/// The keywords of the tag that were followed, which the resolved locale names again. They are
/// kept in the order of their names.
pub const Tail = struct {
    buf: [40]u8 = undefined,
    len: usize = 0,

    pub fn keep(t: *Tail, key: *const [2]u8, value: []const u8) void {
        const s = print(t.buf[t.len..], "-{s}{s}{s}", .{ key, if (value.len > 0) "-" else "", value });
        t.len += s.len;
    }

    /// There is one numbering system.
    pub fn keepNumbers(t: *Tail, asked: *const Name) void {
        if (asked.keyword("nu")) |s| if (std.mem.eql(u8, s, "latn")) t.keep("nu", s);
    }
};

pub fn putLocale(rt: *Runtime, o: *Object, l: Locale, t: *const Tail) Error!void {
    var buf: [64]u8 = undefined;
    const s = print(&buf, "{s}{s}{s}", .{ l.text(), if (t.len > 0) "-u" else "", t.buf[0..t.len] });
    return putText(rt, o, "locale", s);
}

/// `getCanonicalLocales` (magic 0) and the `supportedLocalesOf` of every constructor (magic 1).
pub fn locales(rt: *Runtime, c: *const Call) Error!Value {
    const Out = struct { rt: *Runtime, list: *Object, only: bool };
    const out: Out = .{ .rt = rt, .list = try rt.newArray(&.{}), .only = c.native().magic == 1 };
    try eachTag(rt, c.arg(0), out, struct {
        fn f(o: Out, n: Name) Error!void {
            if (o.only and supported(&n) == null) return;
            const s = try string.fromLatin1(o.rt, n.text());
            for (o.list.elements.items) |x| if (try string.eql(o.rt, x.string, s)) return;
            try o.list.createData(o.rt, .{ .index = o.list.array_len }, .{ .string = s });
        }
    }.f);
    if (out.only) {
        const o = try options(rt, c.arg(1), .loose);
        _ = try choice(rt, o, "localeMatcher", enum { lookup, @"best fit" }, .@"best fit");
    }
    return .{ .object = out.list };
}

// Options ---------------------------------------------------------------------------------

/// Undefined gives null. `strict`, GetOptionsObject, takes objects only; `loose`,
/// CoerceOptionsToObject, all but null.
pub fn options(rt: *Runtime, x: Value, how: enum { strict, loose }) Error!?*Object {
    if (x == .undefined) return null;
    if (how == .strict and x != .object) return rt.throwType("options is not an object", .{});
    const o = try rt.toObject(x);
    try rt.heap.root(&o.cell);
    return o;
}

/// The value of an option, rooted.
pub fn option(rt: *Runtime, o: ?*Object, name: []const u8) Error!Value {
    const x = try (o orelse return .undefined).get(rt, try setup.keyOf(rt, name));
    try rt.rootValue(x);
    return x;
}

/// An option as bytes in `buf`, or null when it is not given. What does not fit is no name of
/// anything: it comes back as "?".
pub fn textOption(rt: *Runtime, o: ?*Object, name: []const u8, buf: []u8) Error!?[]const u8 {
    const x = try option(rt, o, name);
    if (x == .undefined) return null;
    return try bytes(rt, x, buf);
}

pub fn bytes(rt: *Runtime, x: Value, buf: []u8) Error![]const u8 {
    const s = try rt.toStr(x);
    const w = try s.view(rt);
    if (w.len() > buf.len) return "?";
    for (0..w.len()) |i| buf[i] = if (w.at(i) < 0x80) @intCast(w.at(i)) else return "?";
    return buf[0..w.len()];
}

pub fn choice(rt: *Runtime, o: ?*Object, name: []const u8, comptime E: type, default: E) Error!E {
    return try maybe(rt, o, name, E) orelse default;
}

pub fn maybe(rt: *Runtime, o: ?*Object, name: []const u8, comptime E: type) Error!?E {
    var buf: [40]u8 = undefined;
    const s = try textOption(rt, o, name, &buf) orelse return null;
    return std.meta.stringToEnum(E, s) orelse rt.throwRange("Value {s} out of range for Intl options property {s}", .{ s, name });
}

pub fn flag(rt: *Runtime, o: ?*Object, name: []const u8) Error!?bool {
    const x = try option(rt, o, name);
    return if (x == .undefined) null else rt.toBoolean(x);
}

pub fn whole(rt: *Runtime, x: Value, name: []const u8, low: u16, high: u16) Error!?u16 {
    if (x == .undefined) return null;
    const n = try rt.toNumber(x);
    if (!(n >= @as(f64, @floatFromInt(low)) and n <= @as(f64, @floatFromInt(high)))) return rt.throwRange("{s} value is out of range", .{name});
    return @intFromFloat(@floor(n));
}

/// `numberingSystem` and `calendar`: well formed, and then the only one there is.
pub fn wellFormed(rt: *Runtime, o: ?*Object, name: []const u8) Error!void {
    var buf: [64]u8 = undefined;
    const s = try textOption(rt, o, name, &buf) orelse return;
    var it = std.mem.splitScalar(u8, s, '-');
    while (it.next()) |x| if (x.len < 3 or x.len > 8 or !all(x, std.ascii.isAlphanumeric)) return rt.throwRange("Invalid {s} : {s}", .{ name, s });
}

// Parts -----------------------------------------------------------------------------------

/// A text in UTF-8 made of pieces, each with the type that `formatToParts` gives it.
pub const Parts = struct {
    rt: *Runtime,
    text: std.ArrayList(u8) = .empty,
    list: std.ArrayList(Part) = .empty,

    const Part = struct { kind: []const u8, end: usize, extra: ?[]const u8 = null };

    pub fn deinit(p: *Parts) void {
        p.text.deinit(p.rt.gpa);
        p.list.deinit(p.rt.gpa);
    }

    /// Bytes for the piece that `end` will finish.
    pub fn write(p: *Parts, s: []const u8) Error!void {
        try p.text.appendSlice(p.rt.gpa, s);
    }

    pub fn end(p: *Parts, kind: []const u8) Error!void {
        const from = if (p.list.items.len == 0) 0 else p.list.items[p.list.items.len - 1].end;
        if (p.text.items.len > from) try p.list.append(p.rt.gpa, .{ .kind = kind, .end = p.text.items.len });
    }

    pub fn add(p: *Parts, kind: []const u8, s: []const u8) Error!void {
        // Two literals in a row are one.
        if (std.mem.eql(u8, kind, "literal") and p.list.items.len > 0) {
            const last = &p.list.items[p.list.items.len - 1];
            if (std.mem.eql(u8, last.kind, "literal")) {
                try p.write(s);
                last.end = p.text.items.len;
                return;
            }
        }
        try p.write(s);
        try p.end(kind);
    }

    /// The pieces of `q` behind those here.
    pub fn appendAll(p: *Parts, q: *const Parts) Error!void {
        const from = p.text.items.len;
        try p.write(q.text.items);
        for (q.list.items) |x| try p.list.append(p.rt.gpa, .{ .kind = x.kind, .end = from + x.end, .extra = x.extra });
    }

    /// The pieces from `from` to `to` of `q`, all with one third property.
    pub fn appendSome(p: *Parts, q: *const Parts, from: usize, to: usize, extra: []const u8) Error!void {
        for (from..to) |i| {
            try p.write(q.slice(i, i + 1));
            try p.list.append(p.rt.gpa, .{ .kind = q.list.items[i].kind, .end = p.text.items.len, .extra = extra });
        }
    }

    /// The text of the pieces from `from` to `to`.
    pub fn slice(p: *const Parts, from: usize, to: usize) []const u8 {
        const list = p.list.items;
        return p.text.items[if (from == 0) 0 else list[from - 1].end..if (to == 0) 0 else list[to - 1].end];
    }

    pub fn string_(p: *Parts) Error!Value {
        try p.rt.tick(p.text.items.len / 4);
        return .{ .string = try string.fromUtf8(p.rt, p.text.items) };
    }

    /// The array of `formatToParts`. `extra` is the name of a third property.
    pub fn array(p: *Parts, extra: ?[]const u8) Error!Value {
        const rt = p.rt;
        const out = try rt.newArray(&.{});
        var from: usize = 0;
        for (p.list.items) |x| {
            const m = rt.heap.mark();
            defer rt.heap.release(m);
            try rt.tick(1);
            const o = try rt.newObject();
            try putText(rt, o, "type", x.kind);
            try putText(rt, o, "value", p.text.items[from..x.end]);
            if (extra) |name| if (x.extra) |s| try putText(rt, o, name, s);
            try out.createData(rt, .{ .index = out.array_len }, .{ .object = o });
            from = x.end;
        }
        return .{ .object = out };
    }
};

/// All strings of an iterable, rooted: StringListFromIterable.
pub fn strings(rt: *Runtime, x: Value) Error!std.ArrayList(Value) {
    var list: std.ArrayList(Value) = .empty;
    errdefer list.deinit(rt.gpa);
    if (x == .undefined) return list;
    var it = try vm.Iterator.init(rt, x);
    while (try it.next(rt)) |e| {
        try rt.tick(1);
        if (e != .string) {
            const t = rt.throwType("Iterable yielded {f} which is not a string", .{rt.fmtValue(e)});
            return it.fail(rt, t);
        }
        try rt.rootValue(e);
        try list.append(rt.gpa, e);
    }
    return list;
}
