//! Reading and writing JSON text.

const std = @import("std");
const core = @import("core");
const sys = core.sys;
const val = @import("value.zig");
const Value = val.Value;
const gpa = val.gpa;

/// Containers nested deeper than this are refused, as by jq since its fix for inputs
/// that used up the stack.
pub const max_depth = 256;

pub const Error = error{Invalid};

/// Reads one value after the other from a file or a text, in constant memory apart
/// from the values.
pub const Reader = struct {
    /// Null when all input is in `buf`.
    fd: ?sys.fd_t = null,
    buf: []const u8,
    room: []u8 = &.{},
    pos: usize = 0,
    line: usize = 1,
    column: usize = 0,
    started: bool = false,
    /// What is wrong, after error.Invalid.
    problem: []const u8 = "",
    at_end: bool = false,
    /// The problem is that the input ended.
    cut: bool = false,
    /// Lines of the current file before the ones in `buf`.
    file_lines: usize = 0,
    /// Gives the next file when one has ended; a value can go on there.
    follow: ?*const fn () ?sys.fd_t = null,
    read_error: ?sys.Error = null,
    stack: std.ArrayListUnmanaged(Level) = .empty,
    token: std.ArrayListUnmanaged(u8) = .empty,
    /// RS characters separate texts, as in application/json-seq.
    seq: bool = false,
    /// Keys seen lately. Values of one kind have the same ones, which are kept once.
    keys: [64]?*val.Str = @splat(null),
    /// Give paths and leaves instead of whole values.
    streaming: bool = false,

    const Level = struct {
        value: Value,
        /// Of an object, before its value has been read.
        key: ?*val.Str = null,
        /// When streaming: the step from here to what is inside.
        step: Value = .null,
        /// Something has been read since the last separator.
        full: bool = false,
        after_comma: bool = false,
    };

    pub fn fromFile(fd: sys.fd_t) Reader {
        const room = gpa.alloc(u8, 65536) catch core.oom();
        return .{ .fd = fd, .buf = room[0..0], .room = room };
    }

    pub fn deinit(r: *Reader) void {
        gpa.free(r.room);
        for (r.stack.items) |l| {
            l.value.drop();
            l.step.drop();
            if (l.key) |k| k.drop();
        }
        for (r.keys) |k| if (k) |x| x.drop();
        r.stack.deinit(gpa);
        r.token.deinit(gpa);
    }

    pub fn refill(r: *Reader) bool {
        while (!r.at_end) {
            const n = sys.read(r.fd orelse return false, r.room) catch |e| blk: {
                r.read_error = e;
                break :blk 0;
            };
            r.file_lines += std.mem.count(u8, r.buf, "\n");
            r.buf = r.room[0..n];
            r.pos = 0;
            if (n > 0) return true;
            r.fd = if (r.follow) |next_file| next_file() else null;
            r.file_lines = 0;
            r.at_end = r.fd == null;
        }
        return false;
    }

    inline fn peek(r: *Reader) ?u8 {
        if (r.pos == r.buf.len and !r.refill()) return null;
        return r.buf[r.pos];
    }

    inline fn skip(r: *Reader) void {
        const c = r.buf[r.pos];
        r.pos += 1;
        if (c == '\n') {
            r.line += 1;
            r.column = 0;
        } else r.column += 1;
    }

    fn bad(r: *Reader, problem: []const u8) Error {
        r.problem = problem;
        return error.Invalid;
    }

    /// A problem with something that has just ended, which the reference notices once
    /// it has seen what comes after it.
    fn badToken(r: *Reader, problem: []const u8) Error {
        if (r.peek() == null) r.cut = true else r.skip();
        return r.bad(problem);
    }

    fn unfinished(r: *Reader, problem: []const u8) Error {
        r.cut = true;
        return r.bad(problem);
    }

    /// Lines of the current file up to the end of the line where the reader is.
    pub fn lineOfFile(r: *const Reader) usize {
        const end = std.mem.indexOfScalarPos(u8, r.buf, r.pos, '\n');
        return r.file_lines + std.mem.count(u8, r.buf[0..r.pos], "\n") + @intFromBool(end != null);
    }

    /// The message for `problem` and where it is.
    pub fn message(r: *Reader, a: std.mem.Allocator) []const u8 {
        return std.fmt.allocPrint(a, "{s} at {s}line {d}, column {d}", .{
            r.problem, if (r.cut) "EOF at " else "", r.line, r.column,
        }) catch core.oom();
    }

    pub fn next(r: *Reader) Error!?Value {
        if (!r.started) {
            r.started = true;
            for ("\xef\xbb\xbf") |c| if (r.peek() == c) r.skip() else break;
            // What is before the first separator is no text.
            if (r.seq) while (r.peek()) |c| if (c == 0x1e) break else r.skip();
        }
        while (true) {
            const c = r.peek() orelse {
                if (r.stack.items.len > 0) return r.unfinished("Unfinished JSON term");
                return null;
            };
            const top: ?*Level = if (r.stack.items.len > 0) &r.stack.items[r.stack.items.len - 1] else null;
            switch (c) {
                ' ', '\t', '\r', '\n' => r.skip(),
                0x1e => {
                    if (!r.seq) return r.bad("Invalid character");
                    if (top != null) return r.bad("Unfinished JSON term");
                    r.skip();
                },
                '[', '{' => {
                    r.skip();
                    if (top) |t| try r.mayStart(t);
                    if (c == '{' and top != null and top.?.value == .obj and top.?.key == null) return r.bad("Object keys must be strings");
                    if (r.stack.items.len >= max_depth) return r.bad("Exceeds depth limit for parsing");
                    if (r.streaming) if (top) |t| r.advance(t);
                    r.stack.append(gpa, .{ .value = if (c == '[') .{ .arr = val.Arr.make() } else .{ .obj = val.Obj.make() } }) catch core.oom();
                },
                ']', '}' => {
                    r.skip();
                    const t = top orelse return r.bad(if (c == ']') "Unmatched ']'" else "Unmatched '}'");
                    if (c == ']' and t.value != .arr) return r.bad("Unmatched ']'");
                    if (c == '}' and t.value != .obj) return r.bad("Unmatched '}'");
                    if (t.after_comma) return r.bad(if (c == ']') "Expected another array element" else "Expected another key-value pair");
                    if (t.key != null) return r.bad("Unmatched '}'");
                    if (r.streaming) return r.closed();
                    const v = t.value;
                    _ = r.stack.pop();
                    if (r.put(v)) |done| return done;
                },
                ',' => {
                    r.skip();
                    const t = top orelse return r.bad("Expected value before ','");
                    if (!t.full) return r.bad("Expected value before ','");
                    if (t.key != null) return r.bad("Objects must consist of key:value pairs");
                    t.full = false;
                    t.after_comma = true;
                },
                ':' => {
                    r.skip();
                    const t = top orelse return r.bad("Expected string key before ':'");
                    if (t.value != .obj or (t.key != null and !t.full)) return r.bad("':' not as part of an object");
                    if (!t.full or t.key == null) return r.bad("Expected string key before ':'");
                    t.full = false;
                },
                else => {
                    if (top) |t| if (t.full) {
                        // The reference notices this once the token has been read.
                        (try r.scalar(c)).drop();
                        return if (c == '"') r.bad("Expected separator between values") else r.badToken("Expected separator between values");
                    };
                    const v = try r.scalar(c);
                    if (top) |t| if (t.value == .obj and t.key == null) {
                        if (v != .str) {
                            v.drop();
                            return r.badToken("Object keys must be strings");
                        }
                        t.key = v.str;
                        t.full = true;
                        t.after_comma = false;
                        continue;
                    };
                    // A lone value is not given if what is next to it makes no sense.
                    if (top == null and v != .str) if (r.peek()) |x| if (std.mem.indexOfScalar(u8, ",:]}", x) != null) {
                        v.drop();
                        continue;
                    };
                    if (r.put(v)) |done| return done;
                },
            }
        }
    }

    /// Check that a value may start here.
    fn mayStart(r: *Reader, t: *Level) Error!void {
        if (t.full) return r.bad("Expected separator between values");
    }

    /// Put a finished value where it belongs. Returns what the caller is to get.
    fn put(r: *Reader, v: Value) ?Value {
        if (r.stack.items.len == 0) {
            if (!r.streaming) return v;
            return pair(&.{ .{ .arr = val.Arr.make() }, v });
        }
        const t = &r.stack.items[r.stack.items.len - 1];
        t.full = true;
        t.after_comma = false;
        if (r.streaming) {
            r.advance(t);
            return pair(&.{ r.path(), v });
        }
        switch (t.value) {
            .arr => |a| a.push(v),
            .obj => |o| {
                o.put(t.key.?, v);
                t.key = null;
            },
            else => unreachable,
        }
        return null;
    }

    fn pair(items: []const Value) Value {
        const a = val.Arr.make();
        for (items) |v| a.push(v);
        return .{ .arr = a };
    }

    /// Step to the next element while streaming.
    fn advance(_: *Reader, t: *Level) void {
        if (t.value == .obj) {
            t.step.drop();
            t.step = .{ .str = t.key.? };
            t.key = null;
        } else {
            const n = if (t.step == .null) 0 else t.step.num + 1;
            t.step = .{ .num = n };
        }
    }

    /// Where the reader is, while streaming.
    fn path(r: *Reader) Value {
        const a = val.Arr.make();
        for (r.stack.items) |t| a.push(t.step.dup());
        return .{ .arr = a };
    }

    /// The events at the end of a container while streaming.
    fn closed(r: *Reader) Value {
        const t = r.stack.pop().?;
        if (r.stack.items.len > 0) {
            const up = &r.stack.items[r.stack.items.len - 1];
            up.full = true;
            up.after_comma = false;
        }
        const p = r.path();
        if (t.step == .null) return pair(&.{ p, t.value });
        p.arr.push(t.step);
        t.value.drop();
        return pair(&.{p});
    }

    fn scalar(r: *Reader, c: u8) Error!Value {
        if (c == '"') {
            r.skip();
            if (r.stack.items.len > 0) {
                const t = &r.stack.items[r.stack.items.len - 1];
                if (t.value == .obj and t.key == null and !t.full) return .{ .str = try r.keyString() };
            }
            return .{ .str = try r.string() };
        }
        r.token.clearRetainingCapacity();
        while (r.peek()) |x| {
            switch (x) {
                ' ', '\t', '\r', '\n', '[', ']', '{', '}', ',', ':', '"', 0x1e => break,
                else => {},
            }
            r.skip();
            r.token.append(gpa, x) catch core.oom();
        }
        // The end of the input may have cut it off.
        if (r.stack.items.len > 0 and r.peek() == null) return r.unfinished("Unfinished JSON term");
        const s = r.token.items;
        const word: ?struct { []const u8, Value } = switch (s[0]) {
            't' => .{ "true", .true },
            'f' => .{ "false", .false },
            'n' => if (std.mem.eql(u8, s, "nan")) .{ "nan", .{ .num = std.math.nan(f64) } } else .{ "null", .null },
            else => null,
        };
        if (word) |w| {
            if (!std.mem.eql(u8, s, w[0])) return r.badToken("Invalid literal");
            return w[1];
        }
        if (val.parseNumber(s)) |v| return v;
        const sign = @intFromBool(s[0] == '-' or s[0] == '+');
        const rest = s[sign..];
        const minus = s[0] == '-';
        if (std.ascii.eqlIgnoreCase(rest, "nan")) return .{ .num = std.math.nan(f64) };
        if (std.ascii.eqlIgnoreCase(rest, "infinity") or std.ascii.eqlIgnoreCase(rest, "inf"))
            return .{ .num = if (minus) -std.math.inf(f64) else std.math.inf(f64) };
        return r.badToken("Invalid numeric literal");
    }

    fn keyString(r: *Reader) Error!*val.Str {
        const rest = r.buf[r.pos..];
        const n = special(rest[0..@min(rest.len, 32)]);
        if (n == rest.len or n == 32 or rest[n] != '"') return r.string();
        var h: u32 = @intCast(n);
        for (rest[0..n]) |x| {
            if (x >= 0x80) return r.string();
            h = h *% 31 +% x;
        }
        const place = &r.keys[(h ^ h >> 6) % r.keys.len];
        if (place.*) |k| if (std.mem.eql(u8, k.s(), rest[0..n])) {
            r.pos += n + 1;
            r.column += n + 1;
            k.refs += 1;
            return k;
        };
        const k = try r.string();
        if (place.*) |old| old.drop();
        k.refs += 1;
        place.* = k;
        return k;
    }

    fn string(r: *Reader) Error!*val.Str {
        // Mostly there is nothing special in it, and all of it is here.
        const whole = r.buf[r.pos..];
        const len = special(whole);
        if (len < whole.len and whole[len] == '"' and std.unicode.utf8ValidateSlice(whole[0..len])) {
            r.pos += len + 1;
            r.column += len + 1;
            return val.Str.make(whole[0..len]);
        }
        var b: std.ArrayListUnmanaged(u8) = .empty;
        errdefer b.deinit(gpa);
        var plain = true;
        // Told when the string has ended.
        var wrong: ?[]const u8 = null;
        while (true) {
            if (r.pos == r.buf.len and !r.refill()) return r.unfinished("Unfinished string");
            // Take all up to the next character with a meaning in one piece.
            const rest = r.buf[r.pos..];
            const n = special(rest);
            for (rest[0..n]) |x| plain = plain and x < 0x80;
            b.appendSlice(gpa, rest[0..n]) catch core.oom();
            r.pos += n;
            r.column += n;
            if (n == rest.len) continue;
            const c = rest[n];
            r.skip();
            if (c == '"') break;
            if (c < 0x20) {
                if (wrong == null) wrong = "Invalid string: control characters from U+0000 through U+001F must be escaped";
                continue;
            }
            const e = r.peek() orelse return r.unfinished("Unfinished string");
            r.skip();
            const x: u8 = switch (e) {
                '"', '\\', '/' => e,
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => {
                    var cp: u21 = r.hex() orelse {
                        if (wrong == null) wrong = "Invalid \\uXXXX escape";
                        continue;
                    };
                    if (cp >= 0xd800 and cp < 0xdc00) {
                        const pair_bad = "Invalid \\uXXXX\\uXXXX surrogate pair escape";
                        const low = for ("\\u") |want| {
                            if (r.peek() != want) break 0;
                            r.skip();
                        } else r.hex() orelse 0;
                        if (low < 0xdc00 or low >= 0xe000) {
                            if (wrong == null) wrong = pair_bad;
                            continue;
                        }
                        cp = 0x10000 + (@as(u21, cp - 0xd800) << 10) + (low - 0xdc00);
                    } else if (cp >= 0xdc00 and cp < 0xe000) cp = 0xfffd;
                    addChar(&b, cp);
                    continue;
                },
                else => {
                    if (wrong == null) wrong = "Invalid escape";
                    continue;
                },
            };
            b.append(gpa, x) catch core.oom();
        }
        if (wrong) |w| return r.bad(w);
        if (!plain) repair(&b);
        return val.Str.own(b);
    }

    fn hex(r: *Reader) ?u21 {
        var n: u21 = 0;
        for (0..4) |_| {
            const c = r.peek() orelse return null;
            const d = std.fmt.charToDigit(c, 16) catch return null;
            r.skip();
            n = n * 16 + d;
        }
        return n;
    }
};

/// Bytes before the next quote, backslash or control character.
fn special(s: []const u8) usize {
    const V = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= s.len) : (i += 16) {
        const v: V = s[i..][0..16].*;
        const hit = (v == @as(V, @splat('"'))) | (v == @as(V, @splat('\\'))) | (v < @as(V, @splat(0x20)));
        const mask: u16 = @bitCast(hit);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < s.len) : (i += 1) if (s[i] == '"' or s[i] == '\\' or s[i] < 0x20) break;
    return i;
}

pub fn addChar(b: *std.ArrayListUnmanaged(u8), cp: u21) void {
    var t: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &t) catch return addChar(b, 0xfffd);
    b.appendSlice(gpa, t[0..n]) catch core.oom();
}

/// Put U+FFFD in the place of what is not UTF-8.
pub fn repair(b: *std.ArrayListUnmanaged(u8)) void {
    if (std.unicode.utf8ValidateSlice(b.items)) return;
    var good: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < b.items.len) {
        if (core.text.decode(b.items[i..])) |c| {
            good.appendSlice(gpa, b.items[i..][0..c.len]) catch core.oom();
            i += c.len;
            continue;
        }
        addChar(&good, 0xfffd);
        // A character that was cut off counts once.
        const want = std.unicode.utf8ByteSequenceLength(b.items[i]) catch 1;
        i += 1;
        for (1..want) |_| if (i < b.items.len and b.items[i] & 0xc0 == 0x80) {
            i += 1;
        } else break;
    }
    b.deinit(gpa);
    b.* = good;
}

/// Parse a text that holds one value. On failure the message is in `why`.
pub fn parse(text: []const u8, why: *[]const u8) Error!Value {
    var r: Reader = .{ .buf = text };
    defer r.deinit();
    const first = r.next() catch |e| {
        why.* = r.message(core.arena);
        return e;
    };
    const v = first orelse {
        why.* = "Expected JSON value";
        return error.Invalid;
    };
    const second = r.next() catch |e| {
        v.drop();
        why.* = r.message(core.arena);
        return e;
    };
    if (second) |x| {
        x.drop();
        v.drop();
        why.* = "Unexpected extra JSON values";
        return error.Invalid;
    }
    return v;
}

// ── Writing ─────────────────────────────────────────────────────────────────

pub const Colors = struct {
    null: []const u8 = "\x1b[0;90m",
    false: []const u8 = "\x1b[0;39m",
    true: []const u8 = "\x1b[0;39m",
    number: []const u8 = "\x1b[0;39m",
    string: []const u8 = "\x1b[0;32m",
    array: []const u8 = "\x1b[1;39m",
    object: []const u8 = "\x1b[1;39m",
    key: []const u8 = "\x1b[1;34m",
};

pub const Style = struct {
    /// Spaces per level, or 0 for one line.
    indent: usize = 0,
    tab: bool = false,
    ascii: bool = false,
    sort: bool = false,
    colors: ?*const Colors = null,
};

const reset = "\x1b[0m";

pub fn write(w: *std.Io.Writer, v: Value, o: Style) std.Io.Writer.Error!void {
    return writeAt(w, v, o, 0);
}

fn writeAt(w: *std.Io.Writer, v: Value, o: Style, depth: usize) std.Io.Writer.Error!void {
    // Programs can nest deeper than any input.
    if (depth > max_depth) return w.writeAll("<skipped: too deep>");
    const color = if (o.colors) |c| switch (v) {
        .null => c.null,
        .false => c.false,
        .true => c.true,
        .num, .lit => c.number,
        .str => c.string,
        .arr => c.array,
        .obj => c.object,
    } else "";
    try w.writeAll(color);
    switch (v) {
        .null => try w.writeAll("null"),
        .false => try w.writeAll("false"),
        .true => try w.writeAll("true"),
        .num => |x| {
            var b: [40]u8 = undefined;
            try w.writeAll(val.formatNumber(&b, x));
        },
        .lit => |x| try w.writeAll(x.text),
        .str => |x| try writeString(w, x.s(), o.ascii),
        .arr => |a| {
            try w.writeByte('[');
            for (a.items.items, 0..) |x, i| {
                if (i > 0) {
                    try w.writeAll(color);
                    try w.writeByte(',');
                }
                try newLine(w, o, depth + 1);
                try writeAt(w, x, o, depth + 1);
            }
            if (a.items.items.len > 0) {
                try w.writeAll(color);
                try newLine(w, o, depth);
                try w.writeAll(color);
            }
            try w.writeByte(']');
        },
        .obj => |x| {
            try w.writeByte('{');
            var first = true;
            if (o.sort) {
                const keys = x.sorted();
                defer gpa.free(keys);
                for (keys) |k| try member(w, k, x.getStr(k).?, o, depth, &first, color);
            } else for (x.entries.items) |e| if (e.key) |k| try member(w, k, e.value, o, depth, &first, color);
            if (!first) {
                try w.writeAll(color);
                try newLine(w, o, depth);
                try w.writeAll(color);
            }
            try w.writeByte('}');
        },
    }
    if (o.colors != null) try w.writeAll(reset);
}

fn member(w: *std.Io.Writer, k: *val.Str, v: Value, o: Style, depth: usize, first: *bool, color: []const u8) std.Io.Writer.Error!void {
    if (!first.*) {
        try w.writeAll(color);
        try w.writeByte(',');
    }
    first.* = false;
    try newLine(w, o, depth + 1);
    if (o.colors) |c| {
        try w.writeAll(reset);
        try w.writeAll(c.key);
    }
    try writeString(w, k.s(), o.ascii);
    if (o.colors != null) {
        try w.writeAll(reset);
        try w.writeAll(color);
    }
    try w.writeByte(':');
    if (o.indent > 0 or o.tab) try w.writeByte(' ');
    if (o.colors != null) try w.writeAll(reset);
    try writeAt(w, v, o, depth + 1);
}

fn newLine(w: *std.Io.Writer, o: Style, depth: usize) !void {
    if (o.tab) {
        try w.writeByte('\n');
        try w.splatByteAll('\t', depth);
    } else if (o.indent > 0) {
        try w.writeByte('\n');
        try w.splatByteAll(' ', depth * o.indent);
    }
}

fn plainLen(s: []const u8) usize {
    const V = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= s.len) : (i += 16) {
        const v: V = s[i..][0..16].*;
        const hit = (v == @as(V, @splat('"'))) | (v == @as(V, @splat('\\'))) | (v < @as(V, @splat(0x20))) | (v >= @as(V, @splat(0x7f)));
        const mask: u16 = @bitCast(hit);
        if (mask != 0) return i + @ctz(mask);
    }
    while (i < s.len and s[i] >= 0x20 and s[i] < 0x7f and s[i] != '"' and s[i] != '\\') i += 1;
    return i;
}

pub fn writeString(w: *std.Io.Writer, s: []const u8, ascii: bool) std.Io.Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const n = plainLen(s[i..]);
        try w.writeAll(s[i..][0..n]);
        i += n;
        if (i == s.len) break;
        const c = s[i];
        if (c >= 0x80) {
            const x = core.text.decode(s[i..]) orelse core.text.Char{ .cp = 0xfffd, .len = 1 };
            if (!ascii) {
                try w.writeAll(s[i..][0..x.len]);
            } else if (x.cp < 0x10000) {
                try w.print("\\u{x:0>4}", .{x.cp});
            } else try w.print("\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + ((x.cp - 0x10000) >> 10), 0xdc00 + ((x.cp - 0x10000) & 0x3ff) });
            i += x.len;
            continue;
        }
        i += 1;
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            8 => try w.writeAll("\\b"),
            '\t' => try w.writeAll("\\t"),
            '\n' => try w.writeAll("\\n"),
            12 => try w.writeAll("\\f"),
            '\r' => try w.writeAll("\\r"),
            else => try w.print("\\u{x:0>4}", .{c}),
        }
    }
    try w.writeByte('"');
}

/// The JSON text of a value, in memory of `gpa`.
pub fn toText(v: Value, o: Style) std.ArrayListUnmanaged(u8) {
    var w: std.Io.Writer.Allocating = .init(gpa);
    write(&w.writer, v, o) catch core.oom();
    return w.toArrayList();
}

/// The start of a value's text, for a message.
pub fn brief(v: Value, comptime room: usize) []const u8 {
    var t = toText(v, .{});
    defer t.deinit(gpa);
    if (t.items.len < room) return core.dupe(t.items);
    var n: usize = room - 4;
    // Not through the middle of a character.
    while (n > 0 and t.items[n] & 0xc0 == 0x80) n -= 1;
    return std.fmt.allocPrint(core.arena, "{s}...", .{t.items[0..n]}) catch core.oom();
}
