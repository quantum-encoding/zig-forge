//! Encoded words, RFC 2047, with the language tags of RFC 2231 section 5.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const charset = @import("charset.zig");
const codec = @import("codec.zig");

const Word = struct {
    charset: charset.Charset,
    base64: bool,
    payload: []const u8,
    /// Length of the whole word.
    len: usize,
};

/// The encoded word at the start of `s`, if there is one in a charset we know.
fn wordAt(s: []const u8) ?Word {
    if (!std.mem.startsWith(u8, s, "=?")) return null;
    var i: usize = 2;
    while (i < s.len and text.isToken(s[i])) i += 1;
    if (i + 3 >= s.len or i > 80 or s[i] != '?' or s[i + 2] != '?') return null;
    const base64 = switch (s[i + 1]) {
        'b', 'B' => true,
        'q', 'Q' => false,
        else => return null,
    };
    const name = s[2..i];
    const start = i + 3;
    i = start;
    while (i < s.len and s[i] != '?') : (i += 1) if (s[i] <= ' ' or s[i] >= 0x7f) return null;
    if (i + 1 >= s.len or s[i + 1] != '=') return null;
    const cs = charset.find(name[0 .. std.mem.indexOfScalar(u8, name, '*') orelse name.len]) orelse return null;
    return .{ .charset = cs, .base64 = base64, .payload = s[start..i], .len = i + 2 };
}

/// Unfolded header text as UTF-8. Encoded words are found anywhere in it, also where the RFC
/// asks for white space around them, because common senders leave it out. A word in a charset
/// that is not known stays as it is. The result holds no control character but the tab.
pub fn decode(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: text.List = .empty;
    // Neighbours in one charset are put together before decoding: senders cut characters in two.
    var bytes: text.List = .empty;
    var current: ?charset.Charset = null;
    var plain: usize = 0;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, "=?")) |at| {
        const w = wordAt(s[at..]) orelse {
            i = at + 2;
            continue;
        };
        const between = s[plain..at];
        const adjacent = current != null and std.mem.trim(u8, between, " \t").len == 0;
        if (current) |c| if (!adjacent or !c.eql(w.charset)) {
            try charset.append(a, &out, c, bytes.items, .replace);
            bytes.clearRetainingCapacity();
        };
        if (!adjacent) try text.appendUtf8(a, &out, between, .replace);
        current = w.charset;
        try appendPayload(a, &bytes, w);
        i = at + w.len;
        plain = i;
    }
    if (current) |c| try charset.append(a, &out, c, bytes.items, .replace);
    try text.appendUtf8(a, &out, s[plain..], .replace);
    return out.items;
}

fn appendPayload(a: Allocator, out: *text.List, w: Word) Allocator.Error!void {
    if (w.base64) return out.appendSlice(a, (try codec.decodeBase64(a, w.payload)).bytes);
    var i: usize = 0;
    while (i < w.payload.len) : (i += 1) switch (w.payload[i]) {
        '_' => try out.append(a, ' '),
        '=' => {
            const b = if (i + 2 < w.payload.len) codec.hexPair(w.payload[i + 1], w.payload[i + 2]) else null;
            try out.append(a, b orelse '=');
            if (b != null) i += 2;
        },
        else => |c| try out.append(a, c),
    };
}

/// Cuts UTF-8 text into encoded words of at most 75 characters, never inside a character.
/// Uses only what RFC 2047 allows in a phrase, so the words fit every place.
pub const Encoder = struct {
    rest: []const u8,
    base64: bool,

    const head_len = "=?utf-8?q?".len;
    const max_payload = 75 - head_len - "?=".len;

    /// `s` must be valid UTF-8.
    pub fn init(s: []const u8) Encoder {
        var q: usize = 0;
        for (s) |c| q += cost(c);
        return .{ .rest = s, .base64 = q > (s.len + 2) / 3 * 4 };
    }

    fn cost(c: u8) usize {
        return if (std.ascii.isAlphanumeric(c) or c == ' ' or c == '-' or c == '!' or c == '*' or c == '+' or c == '/') 1 else 3;
    }

    /// The next word, in `buf`. Null after the last.
    pub fn next(e: *Encoder, buf: *[75]u8) std.Io.Writer.Error!?[]const u8 {
        if (e.rest.len == 0) return null;
        var n: usize = 0;
        var used: usize = 0;
        while (n < e.rest.len) {
            const len = @min(std.unicode.utf8ByteSequenceLength(e.rest[n]) catch 1, e.rest.len - n);
            var c: usize = 0;
            for (e.rest[n..][0..len]) |b| c += cost(b);
            if (if (e.base64) (n + len + 2) / 3 * 4 > max_payload else used + c > max_payload) break;
            used += c;
            n += len;
        }
        const now = e.rest[0..n];
        e.rest = e.rest[n..];
        var w: std.Io.Writer = .fixed(buf);
        try e.write(&w, now); // the loop above counted: it fits
        return w.buffered();
    }

    fn write(e: *const Encoder, w: *std.Io.Writer, now: []const u8) std.Io.Writer.Error!void {
        try w.writeAll(if (e.base64) "=?utf-8?b?" else "=?utf-8?q?");
        if (e.base64) try w.printBase64(now) else for (now) |c| {
            if (c == ' ') try w.writeByte('_') else if (cost(c) == 1) try w.writeByte(c) else {
                try w.writeByte('=');
                try codec.writeHex(w, c);
            }
        }
        try w.writeAll("?=");
    }
};

test "odd words" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "=?utf-8?q?a?==?utf-8?q?b?=", "ab" },
        .{ "x=?utf-8?q?a?=y", "xay" },
        .{ "=?utf-8?q?=C3?= =?utf-8?q?=A9?=", "\u{e9}" }, // cut inside a character
        .{ "=?utf-8?q?=C3?= =?iso-8859-1?q?=A9?=", "\u{FFFD}\u{a9}" },
        .{ "=?gb2312?b?ztI=?= =?utf-8?q?a?=", "=?gb2312?b?ztI=?= a" },
        .{ "=?utf-8?q?a=0D=0AFrom:_x?=", "a\u{FFFD}\u{FFFD}From: x" }, // no line end gets out
        .{ "=?iso-8859-1?q?a=9Bb?=", "a\u{FFFD}b" }, // nor a terminal's escape
        .{ "=?utf-8?q?a?", "=?utf-8?q?a?" },
        .{ "=?utf-8?q?", "=?utf-8?q?" },
        .{ "=?utf-8?x?a?=", "=?utf-8?x?a?=" },
        .{ "=?utf-8?q?a b?=", "=?utf-8?q?a b?=" },
        .{ "=?=?utf-8?q?a?=", "=?a" },
        .{ "=?utf-8?q??= x", " x" },
        .{ "=?utf-8?q?=4?=", "=4" },
        .{ "a\x00\rb\xff", "a\u{FFFD}\u{FFFD}b\u{FFFD}" },
        .{ "", "" },
    };
    for (cases) |c| try t.expectEqualStrings(c[1], try decode(arena.allocator(), c[0]));
}

test "encoded words are at most 75 long and whole" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "caf\u{e9} ", "\u{1F600}\u{4e2d}\u{e9}a?=_", "x" }) |unit| for ([_]usize{ 1, 7, 40, 200 }) |times| {
        var s: text.List = .empty;
        for (0..times) |_| try s.appendSlice(a, unit);
        var joined: text.List = .empty;
        var e: Encoder = .init(s.items);
        var buf: [75]u8 = undefined;
        while (try e.next(&buf)) |w| {
            try t.expect(std.mem.indexOf(u8, try decode(a, w), "\u{FFFD}") == null);
            try joined.appendSlice(a, w);
            try joined.append(a, ' ');
        }
        _ = joined.pop();
        try t.expectEqualStrings(s.items, try decode(a, joined.items));
    };
}
