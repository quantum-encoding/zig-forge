//! Scalar functions: the table of names and their code. SQLite's core functions with
//! SQLite's results; the README lists which are missing.

const std = @import("std");
const value = @import("value.zig");
const num = @import("num.zig");
const common = @import("common.zig");
const Value = value.Value;
const Allocator = std.mem.Allocator;
const Error = common.Error;

pub const Id = enum {
    abs,
    changes,
    char,
    coalesce,
    concat,
    concat_ws,
    glob,
    hex,
    iif,
    instr,
    last_insert_rowid,
    length,
    like,
    likely,
    lower,
    ltrim,
    max,
    min,
    nullif,
    octet_length,
    quote,
    random,
    randomblob,
    replace,
    round,
    rtrim,
    sign,
    substr,
    total_changes,
    trim,
    typeof,
    unhex,
    unicode,
    upper,
    zeroblob,
};

pub const Info = struct { id: Id, min: u8, max: u8 };

const any = 255;
const table = std.StaticStringMapWithEql(Info, std.ascii.eqlIgnoreCase).initComptime(.{
    .{ "abs", Info{ .id = .abs, .min = 1, .max = 1 } },
    .{ "changes", Info{ .id = .changes, .min = 0, .max = 0 } },
    .{ "char", Info{ .id = .char, .min = 0, .max = any } },
    .{ "coalesce", Info{ .id = .coalesce, .min = 2, .max = any } },
    .{ "concat", Info{ .id = .concat, .min = 1, .max = any } },
    .{ "concat_ws", Info{ .id = .concat_ws, .min = 2, .max = any } },
    .{ "glob", Info{ .id = .glob, .min = 2, .max = 2 } },
    .{ "hex", Info{ .id = .hex, .min = 1, .max = 1 } },
    .{ "if", Info{ .id = .iif, .min = 2, .max = any } },
    .{ "ifnull", Info{ .id = .coalesce, .min = 2, .max = 2 } },
    .{ "iif", Info{ .id = .iif, .min = 2, .max = any } },
    .{ "instr", Info{ .id = .instr, .min = 2, .max = 2 } },
    .{ "last_insert_rowid", Info{ .id = .last_insert_rowid, .min = 0, .max = 0 } },
    .{ "length", Info{ .id = .length, .min = 1, .max = 1 } },
    .{ "like", Info{ .id = .like, .min = 2, .max = 3 } },
    .{ "likelihood", Info{ .id = .likely, .min = 2, .max = 2 } },
    .{ "likely", Info{ .id = .likely, .min = 1, .max = 1 } },
    .{ "lower", Info{ .id = .lower, .min = 1, .max = 1 } },
    .{ "ltrim", Info{ .id = .ltrim, .min = 1, .max = 2 } },
    .{ "max", Info{ .id = .max, .min = 2, .max = any } },
    .{ "min", Info{ .id = .min, .min = 2, .max = any } },
    .{ "nullif", Info{ .id = .nullif, .min = 2, .max = 2 } },
    .{ "octet_length", Info{ .id = .octet_length, .min = 1, .max = 1 } },
    .{ "quote", Info{ .id = .quote, .min = 1, .max = 1 } },
    .{ "random", Info{ .id = .random, .min = 0, .max = 0 } },
    .{ "randomblob", Info{ .id = .randomblob, .min = 1, .max = 1 } },
    .{ "replace", Info{ .id = .replace, .min = 3, .max = 3 } },
    .{ "round", Info{ .id = .round, .min = 1, .max = 2 } },
    .{ "rtrim", Info{ .id = .rtrim, .min = 1, .max = 2 } },
    .{ "sign", Info{ .id = .sign, .min = 1, .max = 1 } },
    .{ "substr", Info{ .id = .substr, .min = 2, .max = 3 } },
    .{ "substring", Info{ .id = .substr, .min = 2, .max = 3 } },
    .{ "total_changes", Info{ .id = .total_changes, .min = 0, .max = 0 } },
    .{ "trim", Info{ .id = .trim, .min = 1, .max = 2 } },
    .{ "typeof", Info{ .id = .typeof, .min = 1, .max = 1 } },
    .{ "unhex", Info{ .id = .unhex, .min = 1, .max = 2 } },
    .{ "unicode", Info{ .id = .unicode, .min = 1, .max = 1 } },
    .{ "unlikely", Info{ .id = .likely, .min = 1, .max = 1 } },
    .{ "upper", Info{ .id = .upper, .min = 1, .max = 1 } },
    .{ "zeroblob", Info{ .id = .zeroblob, .min = 1, .max = 1 } },
});

pub fn find(name: []const u8) ?Info {
    return table.get(name);
}

/// Results that may differ between two calls with the same arguments.
pub fn isVolatile(id: Id) bool {
    return switch (id) {
        .random, .randomblob, .changes, .total_changes, .last_insert_rowid => true,
        else => false,
    };
}

/// What the functions need from the connection.
pub const Host = struct {
    a: Allocator,
    limits: *const common.Limits,
    diag: *common.Diag,
    random: std.Random,
    changes: i64,
    total_changes: i64,
    last_rowid: i64,

    fn room(h: *const Host, n: u64) Error!void {
        if (n > h.limits.value_length) return h.diag.fail(error.TooBig, "string or blob too big", .{});
    }

    fn textOf(h: *const Host, v: Value) Error![]const u8 {
        return (try v.asText(h.a)) orelse "";
    }
};

/// Call a function whose arguments are all evaluated. `coalesce` and `iif` never get here:
/// the evaluator runs them lazily.
pub fn call(h: *const Host, id: Id, args: []const Value, coll: value.Collation) Error!Value {
    const x: Value = if (args.len > 0) args[0] else .null;
    switch (id) {
        .coalesce, .iif => unreachable,
        .likely => return x,
        .changes => return .{ .int = h.changes },
        .total_changes => return .{ .int = h.total_changes },
        .last_insert_rowid => return .{ .int = h.last_rowid },
        .typeof => return .{ .text = x.typeName() },
        .random => return .{ .int = h.random.int(i64) },
        .randomblob => {
            const n: u64 = @intCast(@max(x.asInt(), 1));
            try h.room(n);
            const b = try h.a.alloc(u8, @intCast(n));
            h.random.bytes(b);
            return .{ .blob = b };
        },
        .zeroblob => {
            const n: u64 = @intCast(@max(x.asInt(), 0));
            try h.room(n);
            const b = try h.a.alloc(u8, @intCast(n));
            @memset(b, 0);
            return .{ .blob = b };
        },
        .abs => switch (x) {
            .null => return .null,
            .int => |i| {
                if (i == std.math.minInt(i64)) return h.diag.fail(error.Sql, "integer overflow", .{});
                return .{ .int = @intCast(@abs(i)) };
            },
            else => return .{ .real = @abs(x.asReal()) },
        },
        .sign => {
            const n: Value = switch (x) {
                .int, .real => x,
                .text => |t| switch (value.numericText(t, false)) {
                    .text => return .null,
                    else => |n| n,
                },
                else => return .null,
            };
            const r = n.asReal();
            return .{ .int = if (r < 0) -1 else if (r > 0) 1 else 0 };
        },
        .round => {
            if (x == .null) return .null;
            if (args.len == 2 and args[1] == .null) return .null;
            const places = if (args.len == 2) std.math.clamp(args[1].asInt(), 0, 30) else 0;
            return Value.fromReal(num.roundTo(x.asReal(), @intCast(places)));
        },
        .char => {
            var out: std.ArrayList(u8) = .empty;
            for (args) |v| {
                const i = v.asInt();
                const c: u21 = if (i < 0 or i > 0x10ffff) 0xfffd else @intCast(i);
                var b: [4]u8 = undefined;
                try out.appendSlice(h.a, b[0..encodeUtf8(c, &b)]);
            }
            return .{ .text = out.items };
        },
        .unicode => {
            const t = (try x.asText(h.a)) orelse return .null;
            if (t.len == 0 or t[0] == 0) return .null; // a NUL ends the text here
            var it: Utf8 = .{ .s = t };
            return .{ .int = it.next().? };
        },
        .concat, .concat_ws => {
            const ws = id == .concat_ws;
            if (ws and x == .null) return .null;
            const sep = if (ws) try h.textOf(x) else "";
            var out: std.ArrayList(u8) = .empty;
            var first = true;
            for (args[@intFromBool(ws)..]) |v| {
                const t = (try v.asText(h.a)) orelse continue;
                if (!first) try out.appendSlice(h.a, sep);
                first = false;
                try h.room(out.items.len + t.len);
                try out.appendSlice(h.a, t);
            }
            return .{ .text = out.items };
        },
        .hex => {
            const b = try h.textOf(x);
            try h.room(@as(u64, b.len) * 2);
            const out = try h.a.alloc(u8, b.len * 2);
            for (b, 0..) |c, i| out[i * 2 ..][0..2].* = std.fmt.hex(c);
            for (out) |*c| c.* = std.ascii.toUpper(c.*);
            return .{ .text = out };
        },
        .unhex => {
            const t = (try x.asText(h.a)) orelse return .null;
            const skip = if (args.len == 2) (try args[1].asText(h.a)) orelse return .null else "";
            return unhex(h, t, skip);
        },
        .quote => {
            var out: std.ArrayList(u8) = .empty;
            try appendQuoted(&out, h.a, x);
            try h.room(out.items.len);
            return .{ .text = out.items };
        },
        .length => switch (x) {
            .null => return .null,
            .blob => |b| return .{ .int = @intCast(b.len) },
            else => {
                // Characters before the first NUL, as SQLite counts them.
                const t = try h.textOf(x);
                const end = std.mem.findScalar(u8, t, 0) orelse t.len;
                return .{ .int = @intCast(countChars(t[0..end])) };
            },
        },
        .octet_length => return if (x == .null) .null else .{ .int = @intCast((try h.textOf(x)).len) },
        .lower, .upper => {
            const t = (try x.asText(h.a)) orelse return .null;
            const out = try h.a.alloc(u8, t.len);
            for (t, out) |c, *o| o.* = if (id == .lower) std.ascii.toLower(c) else std.ascii.toUpper(c);
            return .{ .text = out };
        },
        .trim, .ltrim, .rtrim => {
            const t = (try x.asText(h.a)) orelse return .null;
            const set = if (args.len == 2) (try args[1].asText(h.a)) orelse return .null else " ";
            // SQLite reads the set up to a NUL.
            return .{ .text = trimChars(t, std.mem.sliceTo(set, 0), id != .rtrim, id != .ltrim) };
        },
        .min, .max => {
            var best = x;
            for (args) |v| {
                if (v == .null) return .null;
                const o = value.order(v, best, coll);
                // Of equal values, min() takes the last and max() the first, as in SQLite.
                if (if (id == .min) o != .gt else o == .gt) best = v;
            }
            return best;
        },
        .nullif => return if (value.order(x, args[1], coll) == .eq) .null else x,
        .instr => {
            const y = args[1];
            if (x == .null or y == .null) return .null;
            const hay = try h.textOf(x);
            const needle = try h.textOf(y);
            const bytes = x == .blob and y == .blob;
            const at = find_(hay, needle) orelse return .{ .int = 0 };
            return .{ .int = @intCast(1 + if (bytes) at else countChars(hay[0..at])) };
        },
        .replace => {
            const s = (try x.asText(h.a)) orelse return .null;
            const from = (try args[1].asText(h.a)) orelse return .null;
            const to = (try args[2].asText(h.a)) orelse return .null;
            // In SQLite a pattern that begins with a NUL is an empty one.
            if (from.len == 0 or from[0] == 0) return .{ .text = s };
            var out: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (find_(s[i..], from)) |at| : (i += at + from.len) {
                try h.room(out.items.len + at + to.len);
                try out.appendSlice(h.a, s[i..][0..at]);
                try out.appendSlice(h.a, to);
            }
            try h.room(out.items.len + s.len - i);
            try out.appendSlice(h.a, s[i..]);
            return .{ .text = out.items };
        },
        .substr => return substr(h, args),
        .like, .glob => {
            const pat = (try x.asText(h.a)) orelse return .null;
            const s = (try args[1].asText(h.a)) orelse return .null;
            var esc: ?u21 = null;
            if (args.len == 3) esc = try escapeChar(h, args[2]) orelse return .null;
            return Value.fromBool(try matches(h, id == .glob, pat, s, esc));
        },
    }
}

fn find_(hay: []const u8, needle: []const u8) ?usize {
    return std.mem.find(u8, hay, needle);
}

/// The ESCAPE argument: one character, or null for NULL.
pub fn escapeChar(h: *const Host, v: Value) Error!?u21 {
    const t = (try v.asText(h.a)) orelse return null;
    if (countChars(t) != 1) return h.diag.fail(error.Sql, "ESCAPE expression must be a single character", .{});
    var it: Utf8 = .{ .s = t };
    return it.next();
}

pub fn matches(h: *const Host, glob: bool, pattern: []const u8, s: []const u8, escape: ?u21) Error!bool {
    if (pattern.len > h.limits.pattern_length) return h.diag.fail(error.TooBig, "LIKE or GLOB pattern too complex", .{});
    // Both end at a NUL byte, as they do in SQLite.
    const p = pattern[0 .. std.mem.findScalar(u8, pattern, 0) orelse pattern.len];
    const t = s[0 .. std.mem.findScalar(u8, s, 0) orelse s.len];
    return if (glob) globMatch(p, t) else likeMatch(p, t, escape);
}

fn substr(h: *const Host, args: []const Value) Error!Value {
    const x = args[0];
    if (x == .null or args[1] == .null) return .null;
    if (args.len == 3 and args[2] == .null) return .null;
    const whole = try h.textOf(x);
    const bytes = x == .blob;
    // As for length(), text ends at a NUL.
    const s = if (bytes) whole else std.mem.sliceTo(whole, 0);
    const len: i128 = @intCast(if (bytes) s.len else countChars(s));
    // i128 leaves room for every sum below.
    var p1: i128 = args[1].asInt();
    var p2: i128 = if (args.len == 3) args[2].asInt() else std.math.maxInt(i64);
    if (p1 < 0) {
        p1 += len;
        if (p1 < 0) {
            p2 = if (p2 < 0) 0 else if (args.len == 3) p2 + p1 else p2;
            p1 = 0;
        }
    } else if (p1 > 0) {
        p1 -= 1;
    } else if (p2 > 0) p2 -= 1;
    if (p2 < 0) {
        p2 = if (p2 < -p1) p1 else -p2;
        p1 -= p2;
    }
    const from: usize = @intCast(std.math.clamp(p1, 0, len));
    const to: usize = @intCast(std.math.clamp(p1 + p2, @as(i128, @intCast(from)), len));
    if (bytes) return .{ .blob = s[from..to] };
    const start = skipChars(s, 0, from);
    return .{ .text = s[start..skipChars(s, start, to - from)] };
}

fn unhex(h: *const Host, text: []const u8, skip: []const u8) Error!Value {
    // SQLite reads up to a NUL.
    const t = std.mem.sliceTo(text, 0);
    const out = try h.a.alloc(u8, t.len / 2);
    var n: usize = 0;
    var it: Utf8 = .{ .s = t };
    while (it.at < t.len) {
        if (std.ascii.isHex(t[it.at])) {
            if (it.at + 1 >= t.len or !std.ascii.isHex(t[it.at + 1])) return .null;
            out[n] = std.fmt.parseInt(u8, t[it.at..][0..2], 16) catch return .null;
            n += 1;
            it.at += 2;
        } else if (!contains(skip, it.next().?)) return .null;
    }
    return .{ .blob = out[0..n] };
}

fn contains(set: []const u8, c: u21) bool {
    var it: Utf8 = .{ .s = set };
    while (it.next()) |x| if (x == c) return true;
    return false;
}

fn trimChars(t: []const u8, set: []const u8, left: bool, right: bool) []const u8 {
    var s = t;
    if (left) while (s.len > 0) {
        var it: Utf8 = .{ .s = s };
        if (!contains(set, it.next().?)) break;
        s = s[it.at..];
    };
    if (right) while (s.len > 0) {
        var from = s.len - 1;
        while (from > 0 and s[from] & 0xc0 == 0x80) from -= 1;
        var it: Utf8 = .{ .s = s[from..] };
        if (!contains(set, it.next().?)) break;
        s = s[0..from];
    };
    return s;
}

/// An SQL literal that evaluates to `v`.
pub fn appendQuoted(out: *std.ArrayList(u8), a: Allocator, v: Value) Error!void {
    switch (v) {
        .null => try out.appendSlice(a, "NULL"),
        .int => |i| {
            var b: [24]u8 = undefined;
            try out.appendSlice(a, value.formatInt(&b, i));
        },
        .real => |r| {
            var b: [num.real_buf_len]u8 = undefined;
            try out.appendSlice(a, num.formatRealLiteral(&b, r));
        },
        .text => |t| {
            try out.append(a, '\'');
            for (t) |c| {
                if (c == 0) break;
                if (c == '\'') try out.append(a, '\'');
                try out.append(a, c);
            }
            try out.append(a, '\'');
        },
        .blob => |b| {
            try out.appendSlice(a, "X'");
            for (b) |c| for (std.fmt.hex(c)) |d| try out.append(a, std.ascii.toUpper(d));
            try out.append(a, '\'');
        },
    }
}

// ---- characters -----------------------------------------------------------------------

/// Characters of possibly invalid UTF-8, never failing: a stray byte reads as U+FFFD or as
/// SQLite's decoder would, and always advances.
pub const Utf8 = struct {
    s: []const u8,
    at: usize = 0,

    pub fn next(it: *Utf8) ?u21 {
        if (it.at >= it.s.len) return null;
        const b = it.s[it.at];
        it.at += 1;
        if (b < 0xc0) return b;
        var c: u32 = if (b < 0xe0) b & 0x1f else if (b < 0xf0) b & 0x0f else b & 0x07;
        while (it.at < it.s.len and it.s[it.at] & 0xc0 == 0x80) : (it.at += 1) c = (c << 6 | (it.s[it.at] & 0x3f)) & 0x3ffffff;
        if (c < 0x80 or c > 0x10ffff or (c >= 0xd800 and c < 0xe000) or (c & 0xfffffe) == 0xfffe) return 0xfffd;
        return @intCast(c);
    }
};

fn encodeUtf8(c: u21, b: *[4]u8) usize {
    if (c < 0x80) {
        b[0] = @intCast(c);
        return 1;
    }
    const n: usize = if (c < 0x800) 2 else if (c < 0x10000) 3 else 4;
    var v = c;
    var i = n;
    while (i > 1) {
        i -= 1;
        b[i] = 0x80 | @as(u8, @intCast(v & 0x3f));
        v >>= 6;
    }
    b[0] = @as(u8, @intCast(v)) | (@as(u8, 0xf0) << @intCast(4 - n));
    return n;
}

fn skipChars(s: []const u8, from: usize, n: usize) usize {
    var i = from;
    for (0..n) |_| {
        if (i >= s.len) break;
        const lead = s[i] >= 0xc0;
        i += 1;
        if (lead) while (i < s.len and s[i] & 0xc0 == 0x80) {
            i += 1;
        };
    }
    return i;
}

fn countChars(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) i = skipChars(s, i, 1);
    return n;
}

fn lowerChar(c: u21) u21 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

/// LIKE without recursion: on a mismatch, let the last % take one more character. That is
/// enough because a later % never needs an earlier one to give characters back.
fn likeMatch(pattern: []const u8, s: []const u8, escape: ?u21) bool {
    var p: Utf8 = .{ .s = pattern };
    var t: Utf8 = .{ .s = s };
    var retry_p: ?usize = null;
    var retry_t: usize = 0;
    while (true) {
        const at_end = t.at >= s.len;
        var ok = false;
        const before = t.at;
        if (p.next()) |pc| {
            if (escape != null and pc == escape.?) {
                // The escaped character stands for itself; a trailing escape matches nothing.
                const lit = p.next() orelse return false;
                ok = if (t.next()) |c| lowerChar(c) == lowerChar(lit) else false;
            } else if (pc == '%') {
                retry_p = p.at;
                retry_t = before;
                continue;
            } else if (t.next()) |c| {
                ok = pc == '_' or lowerChar(c) == lowerChar(pc);
            }
        } else if (at_end) return true;
        if (ok) continue;
        const back = retry_p orelse return false;
        if (retry_t >= s.len) return false;
        retry_t = skipChars(s, retry_t, 1);
        p.at = back;
        t.at = retry_t;
    }
}

fn globMatch(pattern: []const u8, s: []const u8) bool {
    var p: Utf8 = .{ .s = pattern };
    var t: Utf8 = .{ .s = s };
    var retry_p: ?usize = null;
    var retry_t: usize = 0;
    while (true) {
        const at_end = t.at >= s.len;
        var ok = false;
        const before = t.at;
        if (p.next()) |pc| {
            if (pc == '*') {
                retry_p = p.at;
                retry_t = before;
                continue;
            }
            if (t.next()) |c| ok = switch (pc) {
                '?' => true,
                '[' => inSet(&p, c) orelse return false,
                else => c == pc,
            };
        } else if (at_end) return true;
        if (ok) continue;
        const back = retry_p orelse return false;
        if (retry_t >= s.len) return false;
        retry_t = skipChars(s, retry_t, 1);
        p.at = back;
        t.at = retry_t;
    }
}

/// `p` stands after "[": consume the set and tell whether `c` is in it; null if it never ends.
fn inSet(p: *Utf8, c: u21) ?bool {
    var seen = false;
    var invert = false;
    var prior: ?u21 = null;
    var x = p.next() orelse return null;
    if (x == '^') {
        invert = true;
        x = p.next() orelse return null;
    }
    if (x == ']') {
        if (c == ']') seen = true;
        x = p.next() orelse return null;
    }
    while (x != ']') {
        const range = x == '-' and prior != null and p.at < p.s.len and p.s[p.at] != ']';
        if (range) {
            x = p.next().?;
            if (c >= prior.? and c <= x) seen = true;
            prior = null;
        } else {
            if (c == x) seen = true;
            prior = x;
        }
        x = p.next() orelse return null;
    }
    return seen != invert;
}

test "patterns" {
    const T = std.testing;
    try T.expect(likeMatch("a%c_", "ABxxcCd", null));
    try T.expect(!likeMatch("a%c_", "abc", null));
    try T.expect(likeMatch("%\\%%", "10% off", '\\'));
    try T.expect(!likeMatch("%\\%%", "10 off", '\\'));
    try T.expect(likeMatch("%", "", null) and !likeMatch("_", "", null) and likeMatch("", "", null));
    try T.expect(globMatch("*[a-c]?[^x]", "zzbqy") and !globMatch("*[a-c]?[^x]", "zzbqx"));
    try T.expect(globMatch("[]]", "]") and !globMatch("[a", "a") and !globMatch("A", "a"));
    // Quadratic at worst, not exponential.
    const many: [2000]u8 = @splat('a');
    try T.expect(!likeMatch("%a%a%a%a%a%a%a%a%a%a%a%a%a%a%a%a%b", &many, null));
}
