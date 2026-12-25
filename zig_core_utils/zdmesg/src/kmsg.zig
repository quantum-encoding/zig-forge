//! The records of the kernel's log, in the three forms they come in: as read from
//! /dev/kmsg, as syslog(2) gives them, and as programs kept them in files. After
//! Documentation/ABI/testing/dev-kmsg of Linux. Needs no operating system.
//!
//! Any program may write to the log, and a file may hold anything, so nothing here
//! trusts a number or a length, and text is escaped before it is shown.

const std = @import("std");
const Writer = std.Io.Writer;

pub const levels = [8][]const u8{ "emerg", "alert", "crit", "err", "warn", "notice", "info", "debug" };
pub const facilities = [24][]const u8{
    "kern",   "user",   "mail",   "daemon", "auth",   "syslog", "lpr",    "news",
    "uucp",   "cron",   "authpriv", "ftp",  "res0",   "res1",   "res2",   "res3",
    "local0", "local1", "local2", "local3", "local4", "local5", "local6", "local7",
};

pub const Priority = struct {
    facility: u8,
    level: u3,

    pub fn number(p: Priority) u32 {
        return @as(u32, p.facility) << 3 | p.level;
    }
    /// Null when there is no such facility.
    pub fn from(n: u64) ?Priority {
        return if (n >= facilities.len * 8) null else .{ .facility = @intCast(n >> 3), .level = @intCast(n & 7) };
    }
};

pub const Record = struct {
    priority: ?Priority = null,
    /// Microseconds since the system started.
    time: u64 = 0,
    /// The thread or processor that wrote it, where the kernel keeps that.
    caller: ?[]const u8 = null,
    /// The message. In records of /dev/kmsg some bytes are written as \x5c, and `coded`
    /// is set.
    text: []const u8,
    coded: bool = false,
    /// The whole of it, for raw output of the syslog form.
    raw: []const u8 = "",
};

fn digits(s: []const u8) usize {
    for (s, 0..) |c, i| if (!std.ascii.isDigit(c)) return i;
    return s.len;
}

/// "level,sequence,microseconds,flags[,more];text" and lines of properties, which each
/// start with a space.
pub fn parseKmsg(b: []const u8) ?Record {
    const semi = std.mem.indexOfScalar(u8, b, ';') orelse return null;
    var r: Record = .{ .text = std.mem.sliceTo(b[semi + 1 ..], '\n'), .coded = true, .raw = b };
    var it = std.mem.splitScalar(u8, b[0..semi], ',');
    const pri = std.fmt.parseInt(u64, it.next().?, 10) catch return null;
    _ = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    r.time = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    r.priority = .from(pri);
    while (it.next()) |f| {
        if (std.mem.startsWith(u8, f, "caller=")) r.caller = f["caller=".len..];
    }
    return r;
}

/// Records of a file in the form of /dev/kmsg. Between them is a NUL, as util-linux
/// wants it, or just the end of a line, as `cat /dev/kmsg` leaves it.
pub const KmsgFile = struct {
    rest: []const u8,

    pub fn next(f: *KmsgFile) ?Record {
        while (f.rest.len > 0) {
            var end: usize = 0;
            while (end < f.rest.len) : (end += 1) {
                if (f.rest[end] == 0) break;
                if (f.rest[end] == '\n' and end + 1 < f.rest.len and f.rest[end + 1] != ' ' and f.rest[end + 1] != 0) break;
            }
            const b = f.rest[0..end];
            f.rest = f.rest[@min(end + 1, f.rest.len)..];
            if (parseKmsg(b)) |r| return r;
        }
        return null;
    }
};

/// Records in the form of syslog(2): "<6>[    1.234567] text". A line without the
/// number in front goes with the one before it, unless it is the first.
pub const Syslog = struct {
    rest: []const u8,

    pub fn next(f: *Syslog) ?Record {
        if (f.rest.len == 0) return null;
        const whole = f.rest;
        var end = std.mem.indexOfScalar(u8, whole, '\n') orelse whole.len;
        while (end + 1 < whole.len and prefix(whole[end + 1 ..]) == null)
            end = std.mem.indexOfScalarPos(u8, whole, end + 1, '\n') orelse whole.len;
        f.rest = whole[@min(end + 1, whole.len)..];
        var r: Record = .{ .text = whole[0..end], .raw = whole[0..end] };
        if (prefix(r.text)) |p| {
            r.priority = .from(p.number);
            r.text = r.text[p.len..];
        }
        if (stamp(r.text)) |s| {
            r.time = s.time;
            r.text = r.text[s.len..];
            if (r.text.len > 0 and r.text[0] == '[') if (std.mem.indexOfScalar(u8, r.text, ']')) |k| {
                // "[    T1]" or "[    C0]"
                const c = std.mem.trimStart(u8, r.text[1..k], " ");
                if (c.len > 1 and (c[0] == 'T' or c[0] == 'C') and digits(c[1..]) == c.len - 1) {
                    r.caller = c;
                    r.text = std.mem.trimStart(u8, r.text[k + 1 ..], " ");
                }
            };
        }
        return r;
    }

    fn prefix(s: []const u8) ?struct { number: u64, len: usize } {
        if (s.len < 3 or s[0] != '<') return null;
        const n = digits(s[1..]);
        if (n == 0 or n > 9 or 1 + n >= s.len or s[1 + n] != '>') return null;
        return .{ .number = std.fmt.parseInt(u64, s[1..][0..n], 10) catch return null, .len = n + 2 };
    }

    fn stamp(s: []const u8) ?struct { time: u64, len: usize } {
        if (s.len == 0 or s[0] != '[') return null;
        var i: usize = 1;
        while (i < s.len and s[i] == ' ') i += 1;
        const n = digits(s[i..]);
        if (n == 0 or n > 12) return null;
        const sec = std.fmt.parseInt(u64, s[i..][0..n], 10) catch return null;
        i += n;
        if (i == s.len or s[i] != '.') return null;
        i += 1;
        if (digits(s[i..]) != 6) return null;
        const usec = std.fmt.parseInt(u64, s[i..][0..6], 10) catch return null;
        i += 6;
        if (i == s.len or s[i] != ']') return null;
        i += 1;
        if (i < s.len and s[i] == ' ') i += 1;
        return .{ .time = sec * 1000000 + usec, .len = i };
    }
};

/// Undo the kernel's \xHH. Writes at most `s.len` bytes to `out`.
pub fn decode(out: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '\\' and i + 4 <= s.len and s[i + 1] == 'x') if (std.fmt.charToDigit(s[i + 2], 16)) |h| {
            if (std.fmt.charToDigit(s[i + 3], 16)) |l| {
                out[n] = h << 4 | l;
                i += 4;
                continue;
            } else |_| {}
        } else |_| {};
        out[n] = s[i];
        i += 1;
    }
    return out[0..n];
}

/// Length of the printable character at the start of `s`, 0 if there is none.
pub fn printable(s: []const u8, utf8: bool) usize {
    const c = s[0];
    if (c < 0x80) return if (c >= 0x20 and c != 0x7f or c == '\t' or c == '\n') 1 else 0;
    if (!utf8) return 0;
    const n = std.unicode.utf8ByteSequenceLength(c) catch return 0;
    if (n > s.len) return 0;
    const cp = std.unicode.utf8Decode(s[0..n]) catch return 0;
    // The second set of control characters, and those that turn text around.
    if (cp < 0xa0 or cp >= 0x202a and cp <= 0x202e or cp >= 0x2066 and cp <= 0x2069) return 0;
    return n;
}

/// Text that cannot act on the terminal. Lines after the first are indented.
pub fn writeText(w: *Writer, s: []const u8, utf8: bool, indent: usize) Writer.Error!void {
    var i: usize = 0;
    while (i < s.len) {
        const n = printable(s[i..], utf8);
        if (n == 0) {
            try w.print("\\x{x:0>2}", .{s[i]});
            i += 1;
            continue;
        }
        try w.writeAll(s[i..][0..n]);
        if (s[i] == '\n') try w.splatByteAll(' ', indent);
        i += n;
    }
}

/// A set of facilities or levels, from a list such as "err,warn". Null with the bad
/// word in `bad`.
pub fn parseList(comptime names: []const []const u8, s: []const u8, bad: *[]const u8) ?u32 {
    var set: u32 = 0;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |word| {
        bad.* = word;
        // For levels, "+" stands for all that are more, or less, urgent.
        const ordered = names.len == levels.len;
        const up = ordered and std.mem.startsWith(u8, word, "+");
        const down = ordered and std.mem.endsWith(u8, word, "+") and !up;
        const k = find(names, word[@intFromBool(up) .. word.len - @intFromBool(down)]) orelse return null;
        const all: u32 = (@as(u32, 1) << @intCast(names.len)) - 1;
        const one = @as(u32, 1) << @intCast(k);
        // "err+" is err and what is worse, "+err" is err and what is less.
        set |= if (down) one | (one - 1) else if (up) all & ~(one - 1) else one;
    }
    return set;
}

pub fn find(names: []const []const u8, word: []const u8) ?usize {
    for (names, 0..) |n, i| if (std.ascii.eqlIgnoreCase(n, word)) return i;
    if (word.len == 0 or word.len > 2 or digits(word) != word.len) return null;
    const v = std.fmt.parseInt(usize, word, 10) catch return null;
    return if (v < names.len) v else null;
}

const t = std.testing;

test "records of /dev/kmsg" {
    // The examples of Documentation/ABI/testing/dev-kmsg.
    const r = parseKmsg("7,160,424069,-;pci_root PNP0A03:00: host bridge window [io  0x0000-0x0cf7] (ignored)\n SUBSYSTEM=acpi\n DEVICE=+acpi:PNP0A03:00").?;
    try t.expectEqual(Priority{ .facility = 0, .level = 7 }, r.priority.?);
    try t.expectEqual(424069, r.time);
    try t.expectEqualStrings("pci_root PNP0A03:00: host bridge window [io  0x0000-0x0cf7] (ignored)", r.text);
    const u = parseKmsg("30,340,5690716,-,caller=T77;udevd[80]: starting version 181").?;
    try t.expectEqualStrings("daemon", facilities[u.priority.?.facility]);
    try t.expectEqualStrings("T77", u.caller.?);
    for ([_][]const u8{ "", ";", "6", "6,1;x", "6,1,;x", "a,1,2,-;x", "6,1,99999999999999999999999,-;x", "-1,1,1,-;x" }) |s| try t.expect(parseKmsg(s) == null);
    try t.expectEqual(null, parseKmsg("999,1,1,-;x").?.priority);
    var f: KmsgFile = .{ .rest = "6,339,5140900,-;NET: Registered protocol family 10\n30,340,5690716,-;udevd[80]: starting version 181\n A=b\x00junk\n6,341,1,-;x" };
    try t.expectEqual(5140900, f.next().?.time);
    try t.expectEqualStrings("udevd[80]: starting version 181", f.next().?.text);
    try t.expectEqualStrings("x", f.next().?.text);
    try t.expect(f.next() == null);
}

test "records of syslog(2)" {
    var f: Syslog = .{ .rest = "<6>[    1.234567] a\n<3>[   10.000001][   T12] b\nmore\n<13>c\n[ 2.000000] d" };
    const a = f.next().?;
    try t.expectEqual(1234567, a.time);
    try t.expectEqualStrings("a", a.text);
    const b = f.next().?;
    try t.expectEqualStrings("b\nmore", b.text);
    try t.expectEqualStrings("T12", b.caller.?);
    // The last line has no number, so it belongs to this one.
    const c = f.next().?;
    try t.expectEqual(1, c.priority.?.facility);
    try t.expectEqualStrings("c\n[ 2.000000] d", c.text);
    try t.expect(f.next() == null);
}

test "lists of levels" {
    var bad: []const u8 = "";
    try t.expectEqual(0b11000, parseList(&levels, "err,warn", &bad).?);
    try t.expectEqual(0b1111, parseList(&levels, "err+", &bad).?);
    try t.expectEqual(0b11111000, parseList(&levels, "+err", &bad).?);
    try t.expectEqual(1 << 3 | 1, parseList(&facilities, "daemon,kern", &bad).?);
    try t.expect(parseList(&levels, "err,what", &bad) == null);
    try t.expectEqualStrings("what", bad);
    try t.expect(parseList(&levels, "", &bad) == null);
    try t.expect(parseList(&levels, "+", &bad) == null);
    try t.expect(parseList(&levels, "8", &bad) == null);
}

test "text cannot act on the terminal" {
    var b: [128]u8 = undefined;
    var w: Writer = .fixed(&b);
    try writeText(&w, "a\x1b[31m\tb\n\xff\u{e9}\u{9b}\u{202e}\x7f", true, 2);
    try t.expectEqualStrings("a\\x1b[31m\tb\n  \\xff\u{e9}\\xc2\\x9b\\xe2\\x80\\xae\\x7f", w.buffered());
    try t.expectEqualStrings("a\x1b\\x5\\", decode(&b, "a\\x1b\\x5\\x5c"));
}

test "fuzz" {
    const F = struct {
        fn one(_: void, s: *t.Smith) !void {
            var b: [512]u8 = undefined;
            const x = b[0..s.slice(&b)];
            var out: [512]u8 = undefined;
            var k: KmsgFile = .{ .rest = x };
            while (k.next()) |r| _ = decode(&out, r.text);
            var l: Syslog = .{ .rest = x };
            while (l.next()) |r| {
                var none: Writer.Discarding = .init(&.{});
                try writeText(&none.writer, r.text, true, 3);
            }
        }
    };
    try t.fuzz({}, F.one, .{ .corpus = &.{ "<6>[    1.234567] a\n", "6,1,2,-;a\n B=c\x00" } });
    var prng: std.Random.DefaultPrng = .init(1);
    const alphabet = "<>[]., ;0123456789\n\x00\\xT-";
    for (0..20000) |_| {
        var b: [48]u8 = undefined;
        for (&b) |*c| c.* = alphabet[prng.random().uintLessThan(usize, alphabet.len)];
        var out: [48]u8 = undefined;
        var k: KmsgFile = .{ .rest = &b };
        while (k.next()) |r| _ = decode(&out, r.text);
        var l: Syslog = .{ .rest = &b };
        while (l.next()) |_| {}
    }
}
