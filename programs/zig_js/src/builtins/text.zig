//! String, String.prototype, string iterators, and the URI and escape globals.
const std = @import("std");
const v = @import("../value.zig");
const obj = @import("../object.zig");
const string = @import("../string.zig");
const number = @import("../number.zig");
const unicode = @import("../unicode.zig");
const function = @import("function.zig");
const object = @import("object.zig");
const Runtime = @import("../runtime.zig").Runtime;
const Object = obj.Object;
const Call = obj.Call;
const String = string.String;
const Builder = string.Builder;
const Value = v.Value;
const Error = v.Error;
const Def = function.Def;

pub fn constructor(rt: *Runtime, c: *const Call) Error!Value {
    const s = if (c.args.len == 0) rt.empty_string else if (c.new_target == null and c.args[0] == .symbol)
        try object.describe(rt, c.args[0].symbol)
    else
        try rt.toStr(c.args[0]);
    const nt = c.new_target orelse return .{ .string = s };
    return .{ .object = try Object.create(rt, try function.prototypeFor(rt, nt, .string_prototype), .{ .string = s }) };
}

/// RequireObjectCoercible(this), then ToString.
fn self(rt: *Runtime, c: *const Call) Error!*String {
    if (c.this.isNullish()) return rt.throwType("String.prototype method called on null or undefined", .{});
    const s = try rt.toStr(c.this);
    try rt.heap.root(&s.cell);
    return s;
}

fn str(s: *String) Value {
    return .{ .string = s };
}

/// 0: fromCharCode, 1: fromCodePoint.
fn fromCodes(rt: *Runtime, c: *const Call) Error!Value {
    var b: Builder = .init(rt);
    defer b.deinit();
    for (c.args) |x| {
        const n = try rt.toNumber(x);
        if (c.native().magic == 0) {
            try b.unit(@truncate(number.toUint32(n)));
        } else {
            if (!(n >= 0 and n <= 0x10ffff and n == @trunc(n))) return rt.throwRange("Invalid code point {f}", .{rt.fmtValue(x)});
            try b.codePoint(@intFromFloat(n));
        }
    }
    return str(try b.finish());
}

fn raw(rt: *Runtime, c: *const Call) Error!Value {
    const cooked = try rt.toObject(c.arg(0));
    const lit = try rt.toObject(try cooked.get(rt, rt.key(.raw)));
    const n = try rt.toLength(try lit.get(rt, rt.key(.length)));
    var b: Builder = .init(rt);
    defer b.deinit();
    const m = rt.heap.mark();
    var i: u64 = 0;
    while (i < n) : (i += 1) {
        try rt.tick(1);
        try b.string(try rt.toStr(try lit.get(rt, try @import("../convert.zig").indexKey(rt, i))));
        if (i + 1 < n and i + 1 < c.args.len) try b.string(try rt.toStr(c.args[@intCast(i + 1)]));
        rt.heap.release(m);
    }
    return str(try b.finish());
}

pub const statics = [_]Def{
    .{ .name = "fromCharCode", .f = fromCodes, .len = 1, .magic = 0 },
    .{ .name = "fromCodePoint", .f = fromCodes, .len = 1, .magic = 1 },
    .{ .name = "raw", .f = raw, .len = 1 },
};

const At = enum(u32) { at, char_at, char_code_at, code_point_at };

fn atFn(rt: *Runtime, c: *const Call) Error!Value {
    const how: At = @enumFromInt(c.native().magic);
    const s = try self(rt, c);
    var i = try rt.toInteger(c.arg(0));
    const n: f64 = @floatFromInt(s.len);
    if (how == .at and i < 0) i += n;
    if (i < 0 or i >= n) return switch (how) {
        .char_at => str(rt.empty_string),
        .char_code_at => .nan,
        else => .undefined,
    };
    const w = try s.view(rt);
    const k: usize = @intFromFloat(i);
    return switch (how) {
        .at, .char_at => str(try rt.charString(w.at(k))),
        .char_code_at => .num(w.at(k)),
        .code_point_at => .num(w.codePoint(k).cp),
    };
}

fn concat(rt: *Runtime, c: *const Call) Error!Value {
    var s = try self(rt, c);
    for (c.args) |x| s = try string.concat(rt, s, try rt.toStr(x));
    return str(s);
}

fn clampIndex(rt: *Runtime, x: Value, n: usize, default: usize) Error!usize {
    if (x == .undefined) return default;
    return @intFromFloat(std.math.clamp(try rt.toInteger(x), 0, @as(f64, @floatFromInt(n))));
}

const Search = enum(u32) { includes, starts, ends };

/// Whether `x` counts as a regular expression (IsRegExp).
pub fn isRegExp(rt: *Runtime, x: Value) Error!bool {
    if (x != .object) return false;
    const m = try x.object.get(rt, rt.sym(.match));
    if (m != .undefined) return rt.toBoolean(m);
    return x.object.data == .regexp;
}

fn search(rt: *Runtime, c: *const Call) Error!Value {
    const how: Search = @enumFromInt(c.native().magic);
    const s = try self(rt, c);
    if (try isRegExp(rt, c.arg(0))) return rt.throwType("First argument must not be a regular expression", .{});
    const t = try rt.toStr(c.arg(0));
    const p = try clampIndex(rt, c.arg(1), s.len, if (how == .ends) s.len else 0);
    const a = try s.view(rt);
    const b = try t.view(rt);
    if (how != .includes) try rt.tick(b.len() / 16);
    return .{ .bool = switch (how) {
        .includes => try string.find(rt, a, b, p) != null,
        .starts => b.len() <= a.len() - p and a.slice(p, p + b.len()).eql(b),
        .ends => b.len() <= p and a.slice(p - b.len(), p).eql(b),
    } };
}

fn indexOf(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const t = try rt.toStr(c.arg(0));
    const p = try clampIndex(rt, c.arg(1), s.len, 0);
    const i = try string.find(rt, try s.view(rt), try t.view(rt), p) orelse return .num(-1);
    return .num(i);
}

fn lastIndexOf(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const t = try rt.toStr(c.arg(0));
    const n = try rt.toNumber(c.arg(1));
    if (t.len > s.len) return .num(-1);
    const max = s.len - t.len;
    var i: usize = if (n != n) max else @intFromFloat(std.math.clamp(@trunc(n), 0, @as(f64, @floatFromInt(max))));
    const a = try s.view(rt);
    const b = try t.view(rt);
    while (true) : (i -= 1) {
        const k = a.matching(i, b);
        try rt.tick(1 + k / 2);
        if (k == b.len()) return .num(i);
        if (i == 0) return .num(-1);
    }
}

fn localeCompare(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const t = try rt.toStr(c.arg(0));
    try rt.heap.root(&s.cell);
    try rt.heap.root(&t.cell);
    return @import("../intl/collate.zig").localeCompare(rt, s, t, c.arg(1), c.arg(2));
}

fn normalized(rt: *Runtime, s: *String, form: unicode.Form) Error!*String {
    const w = try s.view(rt);
    if (w == .latin1 and form == .nfc) return s;
    try rt.tick(@as(u64, s.len) * 4);
    var cps: std.ArrayList(u21) = .empty;
    defer cps.deinit(rt.gpa);
    var i: usize = 0;
    while (i < w.len()) {
        const p = w.codePoint(i);
        try cps.append(rt.gpa, p.cp);
        i += p.len;
    }
    var out = try unicode.normalize(rt.gpa, cps.items, form);
    defer out.deinit(rt.gpa);
    var b: Builder = .init(rt);
    defer b.deinit();
    for (out.items) |x| try b.codePoint(x);
    return b.finish();
}

fn normalize(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    if (c.arg(0) == .undefined) return str(try normalized(rt, s, .nfc));
    const f = try (try rt.toStr(c.arg(0))).view(rt);
    inline for (.{ .{ "NFC", unicode.Form.nfc }, .{ "NFD", unicode.Form.nfd }, .{ "NFKC", unicode.Form.nfkc }, .{ "NFKD", unicode.Form.nfkd } }) |x|
        if (f.eqlAscii(x[0])) return str(try normalized(rt, s, x[1]));
    return rt.throwRange("The normalization form should be one of NFC, NFD, NFKC, NFKD.", .{});
}

fn pad(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const n = try rt.toLength(c.arg(0));
    if (n <= s.len) return str(s);
    const f = if (c.arg(1) == .undefined) try rt.charString(' ') else try rt.toStr(c.arg(1));
    if (f.len == 0) return str(s);
    if (n > string.max_len) return rt.throwRange("Invalid string length", .{});
    var b: Builder = .init(rt);
    defer b.deinit();
    if (c.native().magic == 1) try b.string(s);
    const w = try f.view(rt);
    var left: usize = @intCast(n - s.len);
    while (left > 0) {
        const k = @min(left, w.len());
        try b.view(w.slice(0, k));
        try rt.tick(1);
        left -= k;
    }
    if (c.native().magic == 0) try b.string(s);
    return str(try b.finish());
}

fn repeat(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const n = try rt.toInteger(c.arg(0));
    if (n < 0 or std.math.isInf(n)) return rt.throwRange("Invalid count value: {f}", .{rt.fmtValue(c.arg(0))});
    if (s.len == 0 or n == 0) return str(rt.empty_string);
    if (n * @as(f64, @floatFromInt(s.len)) > string.max_len) return rt.throwRange("Invalid string length", .{});
    var b: Builder = .init(rt);
    defer b.deinit();
    const w = try s.view(rt);
    for (0..@intFromFloat(n)) |_| {
        try b.view(w);
        try rt.tick(1);
    }
    return str(try b.finish());
}

/// Captures as strings or undefined.
pub const Captured = struct {
    items: []const Value,

    pub fn count(c: Captured) usize {
        return c.items.len;
    }
    pub fn get(c: Captured, rt: *Runtime, k: usize) Error!?string.View {
        return if (c.items[k] == .undefined) null else try c.items[k].string.view(rt);
    }
};

/// GetSubstitution. Capture 0 is unused; `groups` is undefined or an object.
pub fn substitute(rt: *Runtime, b: *Builder, matched: string.View, s: string.View, position: usize, captures: anytype, groups: Value, template: string.View) Error!void {
    var i: usize = 0;
    const n = template.len();
    try rt.tick(n / 4);
    while (i < n) {
        const ch = template.at(i);
        if (ch != '$' or i + 1 >= n) {
            try b.unit(ch);
            i += 1;
            continue;
        }
        const d = template.at(i + 1);
        switch (d) {
            '$' => {
                try b.unit('$');
                i += 2;
            },
            '&' => {
                try b.view(matched);
                i += 2;
            },
            '`' => {
                try b.view(s.slice(0, position));
                i += 2;
            },
            '\'' => {
                try b.view(s.slice(@min(position + matched.len(), s.len()), s.len()));
                i += 2;
            },
            '0'...'9' => {
                var k: usize = d - '0';
                var used: usize = 2;
                if (i + 2 < n and template.at(i + 2) >= '0' and template.at(i + 2) <= '9') {
                    const two = k * 10 + (template.at(i + 2) - '0');
                    if (two >= 1 and two < captures.count()) {
                        k = two;
                        used = 3;
                    }
                }
                if (k >= 1 and k < captures.count()) {
                    if (try captures.get(rt, k)) |x| try b.view(x);
                    i += used;
                } else {
                    try b.unit('$');
                    i += 1;
                }
            },
            '<' => {
                const end = if (groups == .undefined) null else try string.find(rt, template, .{ .latin1 = ">" }, i);
                if (end) |e| {
                    const name = try string.fromView(rt, template.slice(i + 2, e));
                    const x = try groups.object.get(rt, try rt.toKeyString(name));
                    if (x != .undefined) try b.string(try rt.toStr(x));
                    i = e + 1;
                } else {
                    try b.unit('$');
                    i += 1;
                }
            },
            else => {
                try b.unit('$');
                i += 1;
            },
        }
    }
}

fn replace(rt: *Runtime, c: *const Call) Error!Value {
    const all = c.native().magic == 1;
    if (c.this.isNullish()) return rt.throwType("String.prototype.replace called on null or undefined", .{});
    const pat = c.arg(0);
    if (pat == .object) {
        if (all and try isRegExp(rt, pat)) {
            const f = try pat.object.get(rt, rt.key(.flags));
            if (f.isNullish()) return rt.throwType("flags is null or undefined", .{});
            if (try string.find(rt, try (try rt.toStr(f)).view(rt), .{ .latin1 = "g" }, 0) == null)
                return rt.throwType("replaceAll must be called with a global RegExp", .{});
        }
        if (try pat.object.getMethod(rt, rt.sym(.replace))) |f|
            return rt.call(.{ .object = f }, pat, &.{ c.this, c.arg(1) });
    }
    const s = try rt.toStr(c.this);
    try rt.heap.root(&s.cell);
    const t = try rt.toStr(pat);
    var with = c.arg(1);
    if (!with.isCallable()) with = str(try rt.toStr(with));
    try rt.rootValue(with);
    const w = try s.view(rt);
    const needle = try t.view(rt);
    var b: Builder = .init(rt);
    defer b.deinit();
    var last: usize = 0;
    var from: usize = 0;
    const m = rt.heap.mark();
    while (try string.find(rt, w, needle, from)) |p| {
        try rt.tick(1);
        try b.view(w.slice(last, p));
        if (with == .string) {
            try substitute(rt, &b, needle, w, p, Captured{ .items = &.{.undefined} }, .undefined, try with.string.view(rt));
        } else try b.string(try rt.toStr(try rt.call(with, .undefined, &.{ str(t), .num(p), str(s) })));
        last = p + needle.len();
        from = last + @intFromBool(needle.len() == 0);
        rt.heap.release(m);
        if (!all or from > w.len()) break;
    }
    try b.view(w.slice(last, w.len()));
    return str(try b.finish());
}

/// `match`, `matchAll` and `search`: delegate to the pattern's method or a new RegExp.
fn matcher(rt: *Runtime, c: *const Call) Error!Value {
    const which = c.native().magic;
    if (c.this.isNullish()) return rt.throwType("String.prototype method called on null or undefined", .{});
    const k = rt.sym(switch (which) {
        0 => .match,
        1 => .matchAll,
        else => .search,
    });
    const pat = c.arg(0);
    if (pat == .object) {
        if (which == 1 and try isRegExp(rt, pat)) {
            const f = try pat.object.get(rt, rt.key(.flags));
            if (f.isNullish() or try string.find(rt, try (try rt.toStr(f)).view(rt), .{ .latin1 = "g" }, 0) == null)
                return rt.throwType("String.prototype.matchAll called with a non-global RegExp argument", .{});
        }
        if (try pat.object.getMethod(rt, k)) |f| return rt.call(.{ .object = f }, pat, &.{c.this});
    }
    const s = try rt.toStr(c.this);
    try rt.heap.root(&s.cell);
    const flags = if (which == 1) try rt.charString('g') else rt.empty_string;
    const source = if (pat == .undefined) rt.empty_string else try rt.toStr(pat);
    const re = try @import("regexp.zig").compileNew(rt, rt.realm.get(.regexp_prototype), source, flags);
    return rt.invoke(.{ .object = re }, k, &.{str(s)});
}

/// slice, substring, substr.
fn part(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const n: f64 = @floatFromInt(s.len);
    var a = try rt.toInteger(c.arg(0));
    var b = if (c.arg(1) == .undefined) n else try rt.toInteger(c.arg(1));
    switch (c.native().magic) {
        0 => {
            a = if (a < 0) @max(n + a, 0) else @min(a, n);
            b = if (b < 0) @max(n + b, 0) else @min(b, n);
        },
        1 => {
            a = std.math.clamp(a, 0, n);
            b = std.math.clamp(b, 0, n);
            if (a > b) std.mem.swap(f64, &a, &b);
        },
        else => {
            a = if (a < 0) @max(n + a, 0) else @min(a, n);
            b = @min(a + std.math.clamp(b, 0, n), n);
        },
    }
    if (a >= b) return str(rt.empty_string);
    return str(try string.substring(rt, s, @intFromFloat(a), @intFromFloat(b)));
}

fn split(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this.isNullish()) return rt.throwType("String.prototype.split called on null or undefined", .{});
    const sep = c.arg(0);
    if (sep == .object) if (try sep.object.getMethod(rt, rt.sym(.split))) |f|
        return rt.call(.{ .object = f }, sep, &.{ c.this, c.arg(1) });
    const s = try rt.toStr(c.this);
    try rt.heap.root(&s.cell);
    const limit = if (c.arg(1) == .undefined) 0xffffffff else try rt.toUint32(c.arg(1));
    const t = try rt.toStr(sep);
    const out = try rt.newArray(&.{});
    if (limit == 0) return .{ .object = out };
    if (sep == .undefined) {
        try @import("array.zig").append(rt, out, str(s));
        return .{ .object = out };
    }
    const w = try s.view(rt);
    const needle = try t.view(rt);
    const m = rt.heap.mark();
    if (needle.len() == 0) {
        for (0..@min(w.len(), limit)) |i| {
            try @import("array.zig").append(rt, out, str(try rt.charString(w.at(i))));
            rt.heap.release(m);
            try rt.tick(1);
        }
        return .{ .object = out };
    }
    var last: usize = 0;
    while (try string.find(rt, w, needle, last)) |p| {
        try @import("array.zig").append(rt, out, str(try string.fromView(rt, w.slice(last, p))));
        rt.heap.release(m);
        if (out.array_len >= limit) return .{ .object = out };
        last = p + needle.len();
    }
    try @import("array.zig").append(rt, out, str(try string.fromView(rt, w.slice(last, w.len()))));
    return .{ .object = out };
}

fn changeCase(rt: *Runtime, c: *const Call) Error!Value {
    const upper = c.native().magic & 1 == 1;
    const s = try self(rt, c);
    // Turkish and Azeri tell an i with a dot from one without in capitals too.
    const dotted = c.native().magic >= 2 and try dottedLocale(rt, s, c.arg(0));
    try rt.tick(s.len);
    const w = try s.view(rt);
    var b: Builder = .init(rt);
    defer b.deinit();
    var i: usize = 0;
    while (i < w.len()) {
        const p = w.codePoint(i);
        if (dotted and (p.cp == 'i' or p.cp == 'I' or p.cp == 0x130) and upper == (p.cp == 'i')) {
            const dot = p.cp == 'I' and i + 1 < w.len() and w.codePoint(i + 1).cp == 0x307;
            try b.codePoint(if (upper) 0x130 else if (p.cp == 'I' and !dot) 0x131 else 'i');
            if (dot) i += 1;
        } else if (!upper and p.cp == 0x3a3) {
            try b.unit(if (finalSigma(w, i)) 0x3c2 else 0x3c3);
        } else {
            var out: [3]u21 = undefined;
            const n = if (upper) unicode.upperFull(p.cp, &out) else unicode.lowerFull(p.cp, &out);
            for (out[0..n]) |x| try b.codePoint(x);
        }
        i += p.len;
    }
    return str(try b.finish());
}

/// Whether the first of `locales` is Turkish or Azeri. Throws for what is no list of locales.
fn dottedLocale(rt: *Runtime, s: *string.String, locales: Value) Error!bool {
    const common = @import("../intl/common.zig");
    try rt.heap.root(&s.cell);
    var first: ?bool = null;
    try common.eachTag(rt, locales, &first, struct {
        fn f(at: *?bool, n: common.Name) Error!void {
            const lang = n.text()[0 .. std.mem.indexOfScalar(u8, n.text(), '-') orelse n.len];
            if (at.* == null) at.* = std.mem.eql(u8, lang, "tr") or std.mem.eql(u8, lang, "az");
        }
    }.f);
    return first orelse false;
}

/// Final_Sigma: a cased letter before, none after, ignoring case-ignorable characters.
fn finalSigma(w: string.View, i: usize) bool {
    var j = i;
    const before = while (j > 0) {
        j -= 1;
        if (j > 0 and w.at(j) >= 0xdc00 and w.at(j) < 0xe000 and w.codePoint(j - 1).len == 2) j -= 1;
        const p = w.codePoint(j).cp;
        if (unicode.isCaseIgnorable(p)) continue;
        break unicode.isCased(p);
    } else false;
    if (!before) return false;
    j = i + 1;
    while (j < w.len()) {
        const p = w.codePoint(j);
        j += p.len;
        if (unicode.isCaseIgnorable(p.cp)) continue;
        return !unicode.isCased(p.cp);
    }
    return true;
}

fn trim(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    const w = try s.view(rt);
    var a: usize = 0;
    var b = w.len();
    if (c.native().magic & 1 != 0) while (a < b and unicode.isSpace(w.at(a))) {
        a += 1;
    };
    if (c.native().magic & 2 != 0) while (b > a and unicode.isSpace(w.at(b - 1))) {
        b -= 1;
    };
    try rt.tick((a + w.len() - b) / 4);
    return str(try string.substring(rt, s, a, b));
}

fn wellFormed(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    try rt.tick(s.len / 2);
    const w = try s.view(rt);
    var b: Builder = .init(rt);
    defer b.deinit();
    var ok = true;
    var i: usize = 0;
    while (i < w.len()) {
        const p = w.codePoint(i);
        const lone = p.cp >= 0xd800 and p.cp < 0xe000;
        if (lone) ok = false;
        if (c.native().magic == 1) try b.codePoint(if (lone) 0xfffd else p.cp);
        i += p.len;
    }
    return if (c.native().magic == 0) .{ .bool = ok } else str(try b.finish());
}

fn valueOf(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this == .string) return c.this;
    if (c.this == .object and c.this.object.data == .string) return str(c.this.object.data.string);
    return rt.throwType("String.prototype.valueOf requires that 'this' be a String", .{});
}

/// Annex B HTML methods. The magic indexes `html_tags`.
const html_tags = [_][2][]const u8{ .{ "a", "name" }, .{ "big", "" }, .{ "blink", "" }, .{ "b", "" }, .{ "tt", "" }, .{ "font", "color" }, .{ "font", "size" }, .{ "i", "" }, .{ "a", "href" }, .{ "small", "" }, .{ "strike", "" }, .{ "sub", "" }, .{ "sup", "" } };

fn html(rt: *Runtime, c: *const Call) Error!Value {
    const t = html_tags[c.native().magic];
    const s = try self(rt, c);
    var b: Builder = .init(rt);
    defer b.deinit();
    try b.unit('<');
    try b.latin1(t[0]);
    if (t[1].len > 0) {
        try b.unit(' ');
        try b.latin1(t[1]);
        try b.latin1("=\"");
        const w = try (try rt.toStr(c.arg(0))).view(rt);
        for (0..w.len()) |i| if (w.at(i) == '"') try b.latin1("&quot;") else try b.unit(w.at(i));
        try b.unit('"');
    }
    try b.unit('>');
    try b.string(s);
    try b.latin1("</");
    try b.latin1(t[0]);
    try b.unit('>');
    return str(try b.finish());
}

fn iterator(rt: *Runtime, c: *const Call) Error!Value {
    const s = try self(rt, c);
    return .{ .object = try Object.create(rt, rt.realm.get(.string_iterator_prototype), .{ .string_iter = .{ .string = s } }) };
}

pub fn iteratorNext(rt: *Runtime, c: *const Call) Error!Value {
    if (c.this != .object or c.this.object.data != .string_iter) return rt.throwType("next method called on incompatible receiver {f}", .{rt.fmtValue(c.this)});
    const it = &c.this.object.data.string_iter;
    const w = try it.string.view(rt);
    if (it.pos >= w.len()) return rt.iterResult(.undefined, true);
    const n = w.codePoint(it.pos).len;
    const s = try string.fromView(rt, w.slice(it.pos, it.pos + n));
    it.pos += n;
    return rt.iterResult(str(s), false);
}

pub const methods = [_]Def{
    .{ .name = "at", .f = atFn, .len = 1, .magic = @intFromEnum(At.at) },
    .{ .name = "charAt", .f = atFn, .len = 1, .magic = @intFromEnum(At.char_at) },
    .{ .name = "charCodeAt", .f = atFn, .len = 1, .magic = @intFromEnum(At.char_code_at) },
    .{ .name = "codePointAt", .f = atFn, .len = 1, .magic = @intFromEnum(At.code_point_at) },
    .{ .name = "concat", .f = concat, .len = 1 },
    .{ .name = "endsWith", .f = search, .len = 1, .magic = @intFromEnum(Search.ends) },
    .{ .name = "includes", .f = search, .len = 1, .magic = @intFromEnum(Search.includes) },
    .{ .name = "indexOf", .f = indexOf, .len = 1 },
    .{ .name = "isWellFormed", .f = wellFormed, .magic = 0 },
    .{ .name = "lastIndexOf", .f = lastIndexOf, .len = 1 },
    .{ .name = "localeCompare", .f = localeCompare, .len = 1 },
    .{ .name = "match", .f = matcher, .len = 1, .magic = 0 },
    .{ .name = "matchAll", .f = matcher, .len = 1, .magic = 1 },
    .{ .name = "normalize", .f = normalize },
    .{ .name = "padEnd", .f = pad, .len = 1, .magic = 1 },
    .{ .name = "padStart", .f = pad, .len = 1, .magic = 0 },
    .{ .name = "repeat", .f = repeat, .len = 1 },
    .{ .name = "replace", .f = replace, .len = 2, .magic = 0 },
    .{ .name = "replaceAll", .f = replace, .len = 2, .magic = 1 },
    .{ .name = "search", .f = matcher, .len = 1, .magic = 2 },
    .{ .name = "slice", .f = part, .len = 2, .magic = 0 },
    .{ .name = "split", .f = split, .len = 2 },
    .{ .name = "startsWith", .f = search, .len = 1, .magic = @intFromEnum(Search.starts) },
    .{ .name = "substr", .f = part, .len = 2, .magic = 2 },
    .{ .name = "substring", .f = part, .len = 2, .magic = 1 },
    .{ .name = "toLocaleLowerCase", .f = changeCase, .magic = 2 },
    .{ .name = "toLocaleUpperCase", .f = changeCase, .magic = 3 },
    .{ .name = "toLowerCase", .f = changeCase, .magic = 0 },
    .{ .name = "toString", .f = valueOf },
    .{ .name = "toUpperCase", .f = changeCase, .magic = 1 },
    .{ .name = "toWellFormed", .f = wellFormed, .magic = 1 },
    .{ .name = "trim", .f = trim, .magic = 3 },
    .{ .name = "trimEnd", .f = trim, .magic = 2 },
    .{ .name = "trimStart", .f = trim, .magic = 1 },
    .{ .name = "valueOf", .f = valueOf },
    .{ .name = "@@iterator", .f = iterator },
    .{ .name = "anchor", .f = html, .len = 1, .magic = 0 },
    .{ .name = "big", .f = html, .magic = 1 },
    .{ .name = "blink", .f = html, .magic = 2 },
    .{ .name = "bold", .f = html, .magic = 3 },
    .{ .name = "fixed", .f = html, .magic = 4 },
    .{ .name = "fontcolor", .f = html, .len = 1, .magic = 5 },
    .{ .name = "fontsize", .f = html, .len = 1, .magic = 6 },
    .{ .name = "italics", .f = html, .magic = 7 },
    .{ .name = "link", .f = html, .len = 1, .magic = 8 },
    .{ .name = "small", .f = html, .magic = 9 },
    .{ .name = "strike", .f = html, .magic = 10 },
    .{ .name = "sub", .f = html, .magic = 11 },
    .{ .name = "sup", .f = html, .magic = 12 },
};

// URI coding ------------------------------------------------------------------------------

const unreserved = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()";
const reserved = ";/?:@&=+$,#";

fn uriError(rt: *Runtime) Error {
    const e = try rt.newError(.uri_error_prototype, try rt.intern(.{ .latin1 = "URI malformed" }));
    return rt.throwValue(.{ .object = e });
}

fn hexByte(b: *Builder, x: u8) Error!void {
    try b.print("%{X:0>2}", .{x});
}

/// 0: encodeURIComponent, 1: encodeURI.
fn encode(rt: *Runtime, c: *const Call) Error!Value {
    const s = try rt.toStr(c.arg(0));
    const w = try s.view(rt);
    var b: Builder = .init(rt);
    defer b.deinit();
    var i: usize = 0;
    while (i < w.len()) {
        try rt.tick(1);
        const p = w.codePoint(i);
        i += p.len;
        if (p.cp < 0x80) {
            const ch: u8 = @intCast(p.cp);
            const keep = std.mem.indexOfScalar(u8, unreserved, ch) != null or
                (c.native().magic == 1 and std.mem.indexOfScalar(u8, reserved, ch) != null);
            if (keep) try b.unit(ch) else try hexByte(&b, ch);
            continue;
        }
        if (p.cp >= 0xd800 and p.cp < 0xe000) return uriError(rt);
        var buf: [4]u8 = undefined;
        for (string.encodeUtf8(p.cp, &buf)) |x| try hexByte(&b, x);
    }
    return str(try b.finish());
}

fn percent(w: string.View, i: usize) ?u8 {
    if (i + 3 > w.len() or w.at(i) != '%') return null;
    const a = @import("../lexer.zig").hexDigit(w.at(i + 1)) orelse return null;
    const b = @import("../lexer.zig").hexDigit(w.at(i + 2)) orelse return null;
    return a * 16 + b;
}

fn decode(rt: *Runtime, c: *const Call) Error!Value {
    const s = try rt.toStr(c.arg(0));
    const w = try s.view(rt);
    var b: Builder = .init(rt);
    defer b.deinit();
    var i: usize = 0;
    while (i < w.len()) {
        try rt.tick(1);
        if (w.at(i) != '%') {
            try b.unit(w.at(i));
            i += 1;
            continue;
        }
        const start = i;
        const first = percent(w, i) orelse return uriError(rt);
        i += 3;
        if (first < 0x80) {
            if (c.native().magic == 1 and std.mem.indexOfScalar(u8, reserved, first) != null) {
                try b.view(w.slice(start, i));
            } else try b.unit(first);
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(first) catch return uriError(rt);
        var buf: [4]u8 = undefined;
        buf[0] = first;
        for (1..n) |k| {
            buf[k] = percent(w, i) orelse return uriError(rt);
            i += 3;
        }
        try b.codePoint(std.unicode.utf8Decode(buf[0..n]) catch return uriError(rt));
    }
    return str(try b.finish());
}

fn escape(rt: *Runtime, c: *const Call) Error!Value {
    const w = try (try rt.toStr(c.arg(0))).view(rt);
    try rt.tick(w.len());
    var b: Builder = .init(rt);
    defer b.deinit();
    for (0..w.len()) |i| {
        const x = w.at(i);
        if (x < 0x80 and (std.ascii.isAlphanumeric(@intCast(x)) or std.mem.indexOfScalar(u8, "@*_+-./", @intCast(x)) != null)) {
            try b.unit(x);
        } else if (x < 256) try hexByte(&b, @intCast(x)) else try b.print("%u{X:0>4}", .{x});
    }
    return str(try b.finish());
}

fn unescape(rt: *Runtime, c: *const Call) Error!Value {
    const w = try (try rt.toStr(c.arg(0))).view(rt);
    try rt.tick(w.len());
    var b: Builder = .init(rt);
    defer b.deinit();
    var i: usize = 0;
    outer: while (i < w.len()) {
        if (w.at(i) == '%') {
            if (i + 6 <= w.len() and w.at(i + 1) == 'u') {
                var x: u16 = 0;
                for (i + 2..i + 6) |k| {
                    x = x *% 16 +% (@import("../lexer.zig").hexDigit(w.at(k)) orelse {
                        try b.unit('%');
                        i += 1;
                        continue :outer;
                    });
                }
                try b.unit(x);
                i += 6;
                continue;
            }
            if (percent(w, i)) |x| {
                try b.unit(x);
                i += 3;
                continue;
            }
        }
        try b.unit(w.at(i));
        i += 1;
    }
    return str(try b.finish());
}

pub const globals = [_]Def{
    .{ .name = "decodeURI", .f = decode, .len = 1, .magic = 1 },
    .{ .name = "decodeURIComponent", .f = decode, .len = 1, .magic = 0 },
    .{ .name = "encodeURI", .f = encode, .len = 1, .magic = 1 },
    .{ .name = "encodeURIComponent", .f = encode, .len = 1, .magic = 0 },
    .{ .name = "escape", .f = escape, .len = 1 },
    .{ .name = "unescape", .f = unescape, .len = 1 },
};
