//! Quoting of names in messages and listings, as gnulib's quotearg does it in the
//! C locale and, for bytes that form valid UTF-8, in a UTF-8 locale.

const std = @import("std");

pub const Style = enum {
    /// The bytes as they are.
    literal,
    /// Shell quoting, only when needed; control bytes stay raw.
    shell,
    shell_always,
    /// Shell quoting with $'...' for bytes that cannot be shown, only when needed.
    shell_escape,
    shell_escape_always,
    /// C string in double quotes.
    c,
    /// C escapes without quotes; spaces are escaped too.
    escape,
    /// 'name' with C escapes: gnulib's quote() in the C locale.
    locale,
};

pub const Opt = struct {
    utf8: bool = false,
    /// Show unprintable bytes as '?', as `ls -q` does.
    hide: bool = false,
    /// Treat ':' as special, for names that are followed by one.
    colon: bool = false,
};

/// Length of the printable UTF-8 character at `s[0]`, or 0.
fn printable(s: []const u8, utf8: bool) usize {
    const c = s[0];
    if (c < 0x80) return if (c >= 0x20 and c != 0x7f) 1 else 0;
    if (!utf8) return 0;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 0;
    if (n > s.len) return 0;
    const cp = std.unicode.utf8Decode(s[0..n]) catch return 0;
    return if (cp < 0xa0) 0 else n;
}

fn special(c: u8, i: usize, len: usize) bool {
    return switch (c) {
        ' ', '!', '"', '$', '&', '(', ')', '*', ';', '<', '=', '>', '[', '\\', '^', '`', '|', '?', '\'', '\t', '\n', '\r', 0x0b, 0x0c => true,
        '#', '~' => i == 0,
        '{', '}' => len == 1,
        else => false,
    };
}

/// Whether the shell styles must quote this name.
pub fn needsQuotes(s: []const u8, escape: bool, opt: Opt) bool {
    const utf8 = opt.utf8;
    if (s.len == 0) return true;
    if (opt.colon and std.mem.indexOfScalar(u8, s, ':') != null) return true;
    var i: usize = 0;
    while (i < s.len) {
        const n = printable(s[i..], utf8);
        if (n == 0 and escape) return true;
        if (special(s[i], i, s.len)) return true;
        i += @max(n, 1);
    }
    return false;
}

fn cEscape(c: u8) ?u8 {
    return switch (c) {
        7 => 'a',
        8 => 'b',
        9 => 't',
        10 => 'n',
        11 => 'v',
        12 => 'f',
        13 => 'r',
        else => null,
    };
}

/// Write `s` to `o`, which needs `byte` and `write`, in the given style.
pub fn put(o: anytype, s: []const u8, style: Style, opt: Opt) void {
    switch (style) {
        .literal => raw(o, s, opt),
        .shell, .shell_always => {
            if (style == .shell and !needsQuotes(s, false, opt)) return raw(o, s, opt);
            // One apostrophe and nothing special to double quotes: "it's".
            if (std.mem.indexOfScalar(u8, s, '\'') != null and std.mem.indexOfAny(u8, s, "\"$`\\!") == null) {
                o.byte('"');
                raw(o, s, opt);
                o.byte('"');
                return;
            }
            o.byte('\'');
            var rest = s;
            while (std.mem.indexOfScalar(u8, rest, '\'')) |i| {
                raw(o, rest[0..i], opt);
                o.write("'\\''");
                rest = rest[i + 1 ..];
            }
            raw(o, rest, opt);
            o.byte('\'');
        },
        .shell_escape, .shell_escape_always => {
            if (style == .shell_escape and !needsQuotes(s, true, opt)) return o.write(s);
            var plain = true;
            var i: usize = 0;
            while (i < s.len) {
                const n = printable(s[i..], opt.utf8);
                if (n == 0) plain = false;
                i += @max(n, 1);
            }
            if (plain and std.mem.indexOfScalar(u8, s, '\'') != null and std.mem.indexOfAny(u8, s, "\"$`\\!") == null) {
                o.byte('"');
                o.write(s);
                o.byte('"');
                return;
            }
            o.byte('\'');
            var dollar = false;
            i = 0;
            while (i < s.len) {
                const n = printable(s[i..], opt.utf8);
                if (n == 0) {
                    if (!dollar) o.write("'$'");
                    dollar = true;
                    if (cEscape(s[i])) |e| {
                        o.byte('\\');
                        o.byte(e);
                    } else octal(o, s[i]);
                    i += 1;
                    continue;
                }
                if (dollar) o.write("''");
                dollar = false;
                if (s[i] == '\'') o.write("'\\''") else o.write(s[i..][0..n]);
                i += n;
            }
            o.byte('\'');
        },
        .c, .escape, .locale => {
            const q: u8 = if (style == .c) '"' else '\'';
            if (style != .escape) o.byte(q);
            var i: usize = 0;
            while (i < s.len) {
                const n = printable(s[i..], opt.utf8);
                if (n == 0) {
                    if (cEscape(s[i])) |e| {
                        o.byte('\\');
                        o.byte(e);
                    } else octal(o, s[i]);
                    i += 1;
                    continue;
                }
                if (s[i] == '\\' or (style != .escape and s[i] == q) or (style == .escape and s[i] == ' ') or (opt.colon and s[i] == ':')) o.byte('\\');
                o.write(s[i..][0..n]);
                i += n;
            }
            if (style != .escape) o.byte(q);
        },
    }
}

fn octal(o: anytype, c: u8) void {
    o.byte('\\');
    o.byte('0' + (c >> 6));
    o.byte('0' + (c >> 3 & 7));
    o.byte('0' + (c & 7));
}

fn raw(o: anytype, s: []const u8, opt: Opt) void {
    if (!opt.hide) return o.write(s);
    var i: usize = 0;
    while (i < s.len) {
        const n = printable(s[i..], opt.utf8);
        if (n == 0) o.byte('?') else o.write(s[i..][0..n]);
        i += @max(n, 1);
    }
}

/// Collects quoted text in a fixed buffer; longer text is cut.
pub const Buf = struct {
    data: [1024]u8 = undefined,
    len: usize = 0,

    pub fn byte(b: *Buf, c: u8) void {
        if (b.len < b.data.len) {
            b.data[b.len] = c;
            b.len += 1;
        }
    }
    pub fn write(b: *Buf, s: []const u8) void {
        for (s) |c| b.byte(c);
    }
    pub fn text(b: *const Buf) []const u8 {
        return b.data[0..b.len];
    }
};

test "styles match GNU ls --quoting-style in the C locale" {
    const T = struct {
        fn eq(want: []const u8, s: []const u8, st: Style, o: Opt) !void {
            var b: Buf = .{};
            put(&b, s, st, o);
            try std.testing.expectEqualStrings(want, b.text());
        }
    };
    // Expected text is what GNU ls 9.7 prints for these names.
    try T.eq("abc", "abc", .shell_escape, .{});
    try T.eq("'a b'", "a b", .shell_escape, .{});
    try T.eq("\"it's\"", "it's", .shell_escape, .{});
    try T.eq("'new'$'\\n''line'", "new\nline", .shell_escape, .{});
    try T.eq("'esc'$'\\033''[31m'", "esc\x1b[31m", .shell_escape, .{});
    try T.eq("'a'\\''b$'", "a'b$", .shell_escape, .{});
    try T.eq("'bad'$'\\377'", "bad\xff", .shell_escape, .{ .utf8 = true });
    try T.eq("h\xc3\xa9", "h\xc3\xa9", .shell_escape, .{ .utf8 = true });
    try T.eq("a\\ b\\n", "a b\n", .escape, .{});
    try T.eq("\"a\\\"b\"", "a\"b", .c, .{});
    try T.eq("'a\\'b'", "a'b", .locale, .{});
    try T.eq("a?b", "a\nb", .literal, .{ .hide = true });
    try T.eq("''", "", .shell_escape, .{});
}
