//! Helpers shared by the text utilities (cut, paste, tr, head, tail, split, ...).

const std = @import("std");
const core = @import("core.zig");
const sys = @import("sys.zig");

/// Open an operand for reading; "-" is standard input. A failure is reported.
pub fn open(name: []const u8) ?sys.fd_t {
    if (std.mem.eql(u8, name, "-")) return 0;
    return sys.open(name, .{}) catch |e| {
        core.fail(e, "{f}", .{core.qf(name)});
        return null;
    };
}

pub fn close(fd: sys.fd_t) void {
    if (fd != 0) sys.close(fd);
}

/// The operands, or standard input when there are none.
pub fn files(operands: []const []const u8) []const []const u8 {
    return if (operands.len > 0) operands else &.{"-"};
}

/// Read the next block. Output made so far is shown first, because the read may
/// wait. Says the input has ended when output can no longer be written.
pub fn read(fd: sys.fd_t, buf: []u8) sys.Error!usize {
    core.out.flush();
    if (core.out.failed()) return 0;
    return sys.read(fd, buf);
}

/// Finds each place where one of two bytes occurs, 64 bytes at a time.
pub const Marks = struct {
    s: []const u8,
    a: u8,
    b: u8,
    /// Start of the block after the one `bits` describes.
    at: usize = 0,
    bits: u64 = 0,

    const width = 64;

    pub fn init(s: []const u8, a: u8, b: u8) Marks {
        return .{ .s = s, .a = a, .b = b };
    }

    pub inline fn next(m: *Marks) ?usize {
        while (m.bits == 0) if (!m.load()) return null;
        const i = m.at - width + @ctz(m.bits);
        m.bits &= m.bits - 1;
        return i;
    }

    /// Continue the search at `i`, which is not before the last mark found.
    pub fn skipTo(m: *Marks, i: usize) void {
        if (i >= m.at) {
            m.at = i;
            m.bits = 0;
        } else m.bits &= @as(u64, std.math.maxInt(u64)) << @intCast(i - (m.at - width));
    }

    fn load(m: *Marks) bool {
        if (m.at >= m.s.len) return false;
        const V = @Vector(width, u8);
        const left = m.s.len - m.at;
        var v: V = undefined;
        if (left >= width) {
            v = m.s[m.at..][0..width].*;
        } else {
            var last: [width]u8 = @splat(0);
            @memcpy(last[0..left], m.s[m.at..]);
            v = last;
        }
        const hit_a: u64 = @bitCast(v == @as(V, @splat(m.a)));
        const hit_b: u64 = @bitCast(v == @as(V, @splat(m.b)));
        m.bits = hit_a | hit_b;
        if (left < width) m.bits &= (@as(u64, 1) << @intCast(left)) - 1;
        m.at += width;
        return true;
    }
};

test "marks are found in order, across blocks, at the end and after a skip" {
    var s: [200]u8 = @splat('x');
    const want = [_]usize{ 0, 5, 63, 64, 130, 199 };
    for (want, 0..) |i, k| s[i] = if (k % 2 == 0) ',' else 0;
    var m: Marks = .init(&s, ',', 0);
    for (want) |i| try std.testing.expectEqual(i, m.next().?);
    try std.testing.expectEqual(null, m.next());
    m = .init(&s, ',', 0);
    _ = m.next();
    m.skipTo(6);
    try std.testing.expectEqual(63, m.next().?);
    m.skipTo(131);
    try std.testing.expectEqual(199, m.next().?);
    m.skipTo(200);
    try std.testing.expectEqual(null, m.next());
    m = .init("", 1, 2);
    try std.testing.expectEqual(null, m.next());
}

pub const Number = union(enum) {
    value: u64,
    /// A number too large for 64 bits.
    huge,
    invalid,
};

/// A whole decimal number as strtoumax reads it: blanks and '+' may come first.
pub fn number(s: []const u8) Number {
    var t = std.mem.trimStart(u8, s, " \t\n\r\x0b\x0c");
    if (t.len > 0 and t[0] == '+') t = t[1..];
    if (t.len == 0) return .invalid;
    var v: u64 = 0;
    var huge = false;
    for (t) |c| {
        if (!std.ascii.isDigit(c)) return .invalid;
        const wide = @as(u128, v) * 10 + (c - '0');
        huge = huge or wide > std.math.maxInt(u64);
        v = @truncate(wide);
    }
    return if (huge) .huge else .{ .value = v };
}

test "numbers" {
    try std.testing.expectEqual(Number{ .value = 18446744073709551615 }, number(" +18446744073709551615"));
    try std.testing.expectEqual(Number.huge, number("18446744073709551616"));
    try std.testing.expectEqual(Number.huge, number("99999999999999999999999999999999999999999999999"));
    for ([_][]const u8{ "", "-1", "+", "1x", "+-1", "1 " }) |s| try std.testing.expectEqual(Number.invalid, number(s));
}

/// Bytes of the character at the start of `s`, which is not empty. A byte that
/// starts no valid UTF-8 counts as a character of its own, and so does every byte
/// outside a UTF-8 locale.
pub inline fn charLen(s: []const u8) usize {
    if (s[0] < 0x80 or !core.utf8) return 1;
    return if (decode(s)) |c| c.len else 1;
}

pub const Char = struct { cp: u21, len: usize };

/// The valid UTF-8 character at the start of `s`.
pub fn decode(s: []const u8) ?Char {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return null;
    if (n > s.len) return null;
    return .{ .cp = std.unicode.utf8Decode(s[0..n]) catch return null, .len = n };
}

/// Bytes of the blank at the start of `s`, or 0 if there is none.
pub inline fn blankLen(s: []const u8) usize {
    if (s[0] < 0x80) return @intFromBool(s[0] == ' ' or s[0] == '\t');
    if (!core.utf8) return 0;
    const c = decode(s) orelse return 0;
    return switch (c.cp) {
        0x1680, 0x2000...0x2006, 0x2008...0x200a, 0x205f, 0x3000 => c.len,
        else => 0,
    };
}

test "characters and blanks" {
    const was = core.utf8;
    defer core.utf8 = was;
    core.utf8 = true;
    try std.testing.expectEqual(2, charLen("\xc3\xa9x"));
    for ([_][]const u8{ "x", "\xc3", "\xc0\x80", "\xed\xa0\x80", "\xff" }) |s| try std.testing.expectEqual(1, charLen(s));
    try std.testing.expectEqual(3, blankLen("\u{3000}"));
    for ([_][]const u8{ "\n", "\u{a0}", "\u{2007}", "\xe3\x80" }) |s| try std.testing.expectEqual(0, blankLen(s));
    core.utf8 = false;
    try std.testing.expectEqual(1, charLen("\xc3\xa9"));
    try std.testing.expectEqual(0, blankLen("\u{3000}"));
}
