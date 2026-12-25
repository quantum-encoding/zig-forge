//! Content-Transfer-Encodings, RFC 2045 section 6. Decoding takes whatever comes: damaged
//! input gives the bytes that can be read and `damaged`, never an error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const Writer = std.Io.Writer;

pub const Decoded = struct {
    bytes: []const u8,
    /// Something in the input does not follow the encoding's rules.
    damaged: bool = false,
};

const reverse: [256]u8 = table: {
    var t: [256]u8 = @splat(0xff);
    for (std.base64.standard_alphabet_chars, 0..) |c, i| t[c] = i;
    break :table t;
};

/// Section 6.8. Characters outside the alphabet are skipped, as it says. Data after padding
/// is taken for another base64 text put behind the first.
pub fn decodeBase64(a: Allocator, s: []const u8) Allocator.Error!Decoded {
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len / 4 * 3 + 3);
    errdefer out.deinit(a);
    var acc: u24 = 0;
    var have: u3 = 0; // sextets in `acc`
    var damaged = false;
    for (s) |c| {
        const v = reverse[c];
        if (v != 0xff) {
            acc = acc << 6 | v;
            have += 1;
            if (have == 4) {
                try out.appendSlice(a, &.{ @intCast(acc >> 16), @truncate(acc >> 8), @truncate(acc) });
                have = 0;
                acc = 0;
            }
        } else if (c == '=') {
            if (have >= 2) try flushBase64(a, &out, acc, have) else if (have == 1) damaged = true;
            have = 0;
            acc = 0;
        } else if (c != '\r' and c != '\n' and c != ' ' and c != '\t') damaged = true;
    }
    if (have != 0) damaged = true;
    if (have >= 2) try flushBase64(a, &out, acc, have);
    return .{ .bytes = try out.toOwnedSlice(a), .damaged = damaged };
}

fn flushBase64(a: Allocator, out: *std.ArrayList(u8), acc: u24, have: u3) Allocator.Error!void {
    if (have == 2) return out.append(a, @truncate(acc >> 4));
    try out.appendSlice(a, &.{ @truncate(acc >> 10), @truncate(acc >> 2) });
}

/// Section 6.7. Line ends come out as they went in; white space at the end of a line is dropped.
/// "=" without two hex digits stays as it is.
pub fn decodeQuotedPrintable(a: Allocator, s: []const u8) Allocator.Error!Decoded {
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    errdefer out.deinit(a);
    var damaged = false;
    var at: usize = 0;
    while (at < s.len) {
        const line = text.lineAt(s, at);
        const body = std.mem.trimEnd(u8, line.text, " \t");
        const end = s[at + line.text.len .. line.next];
        at = line.next;
        var i: usize = 0;
        var soft = false;
        while (i < body.len) {
            if (body[i] != '=') {
                try out.append(a, body[i]);
                i += 1;
            } else if (i + 1 == body.len) {
                soft = true;
                i += 1;
            } else {
                const pair: ?u8 = if (i + 2 < body.len) hexPair(body[i + 1], body[i + 2]) else null;
                if (pair) |b| {
                    try out.append(a, b);
                    i += 3;
                } else {
                    damaged = true;
                    try out.append(a, '=');
                    i += 1;
                }
            }
        }
        if (!soft) try out.appendSlice(a, end);
    }
    return .{ .bytes = try out.toOwnedSlice(a), .damaged = damaged };
}

pub fn hexPair(high: u8, low: u8) ?u8 {
    return (text.hexValue(high) orelse return null) << 4 | (text.hexValue(low) orelse return null);
}

/// Lines of 76 characters, each ended by CRLF.
pub fn writeBase64(w: *Writer, bytes: []const u8) Writer.Error!void {
    var i: usize = 0;
    while (i < bytes.len) {
        const n = @min(57, bytes.len - i);
        try w.printBase64(bytes[i..][0..n]);
        try w.writeAll("\r\n");
        i += n;
    }
}

const upper = "0123456789ABCDEF";

pub fn writeHex(w: *Writer, c: u8) Writer.Error!void {
    try w.writeAll(&.{ upper[c >> 4], upper[c & 15] });
}

/// Text whose lines end with LF or CRLF; they are written as CRLF. No line is longer than 76
/// characters, none starts with "." or "From " (which transports and mailbox files change), and
/// no trailing space is left bare.
pub fn writeQuotedPrintable(w: *Writer, s: []const u8) Writer.Error!void {
    var at: usize = 0;
    while (at < s.len) {
        const line = text.lineAt(s, at);
        at = line.next;
        var col: usize = 0;
        for (line.text, 0..) |c, i| {
            const last = i + 1 == line.text.len;
            const plain = switch (c) {
                '=' => false,
                ' ', '\t' => !last,
                '.' => col != 0,
                'F' => col != 0 or !std.mem.startsWith(u8, line.text[i..], "From "),
                else => c > ' ' and c < 0x7f,
            };
            const need: usize = if (plain) 1 else 3;
            if (col + need > (if (last) @as(usize, 76) else 75)) {
                try w.writeAll("=\r\n");
                col = 0;
                // At the start of an output line the rules above are different.
                if (c == '.' or c == 'F') {
                    try w.writeByte('=');
                    try writeHex(w, c);
                    col = 3;
                    continue;
                }
            }
            if (plain) try w.writeByte(c) else {
                try w.writeByte('=');
                try writeHex(w, c);
            }
            col += need;
        }
        if (line.ended) try w.writeAll("\r\n");
    }
}

test "base64, RFC 4648 section 10, and damage" {
    const t = std.testing;
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "", "", false },               .{ "Zg==", "f", false },        .{ "Zm8=", "fo", false },
        .{ "Zm9v", "foo", false },        .{ "Zm9vYg==", "foob", false }, .{ "Zm9vYmE=", "fooba", false },
        .{ "Zm9vYmFy", "foobar", false }, .{ "Zm\r\n9v", "foo", false },  .{ "Zm!9v", "foo", true },
        .{ "Zg", "f", true },             .{ "Zm8", "fo", true },         .{ "Z", "", true },
        .{ "Zg==Zm8=", "ffo", false },    .{ "====", "", false },         .{ "Z===", "", true },
    };
    for (cases) |c| {
        const d = try decodeBase64(t.allocator, c[0]);
        defer t.allocator.free(d.bytes);
        try t.expectEqualStrings(c[1], d.bytes);
        try t.expectEqual(c[2], d.damaged);
    }
}

test "quoted-printable" {
    const t = std.testing;
    const cases = [_]struct { []const u8, []const u8, bool }{
        // RFC 2045 section 6.7, the example of rule 5.
        .{ "Now's the time =\r\nfor all folk to come=\r\n to the aid of their country.", "Now's the time for all folk to come to the aid of their country.", false },
        .{ "a=3Db=0D=0A", "a=b\r\n", false },
        .{ "a  \t\r\nb", "a\r\nb", false },
        .{ "a= \t\nb", "ab", false },
        .{ "=e9=XX=", "\xe9=XX", true },
        .{ "=4", "=4", true },
        .{ "", "", false },
    };
    for (cases) |c| {
        const d = try decodeQuotedPrintable(t.allocator, c[0]);
        defer t.allocator.free(d.bytes);
        try t.expectEqualStrings(c[1], d.bytes);
        try t.expectEqual(c[2], d.damaged);
    }
}

test "written quoted-printable keeps its promises" {
    const t = std.testing;
    var exact: Writer.Allocating = .init(t.allocator);
    defer exact.deinit();
    try writeQuotedPrintable(&exact.writer, "From me\n.\nFrom\nFar \n=\u{e9}");
    try t.expectEqualStrings("=46rom me\r\n=2E\r\nFrom\r\nFar=20\r\n=3D=C3=A9", exact.written());
    var prng = std.Random.DefaultPrng.init(1);
    const r = prng.random();
    for (0..400) |_| {
        var buf: [400]u8 = undefined;
        const s = buf[0..r.uintLessThan(usize, buf.len)];
        for (s) |*c| c.* = "From . =\t\nab\xff"[r.uintLessThan(usize, 13)];
        var out: Writer.Allocating = .init(t.allocator);
        defer out.deinit();
        try writeQuotedPrintable(&out.writer, s);
        var it = std.mem.splitSequence(u8, out.written(), "\r\n");
        while (it.next()) |l| {
            try t.expect(l.len <= 76);
            try t.expect(!std.mem.startsWith(u8, l, ".") and !std.mem.startsWith(u8, l, "From "));
            try t.expect(l.len == 0 or !text.isWsp(l[l.len - 1]));
            for (l) |c| try t.expect(c == '\t' or c >= ' ' and c < 0x7f);
        }
        const d = try decodeQuotedPrintable(t.allocator, out.written());
        defer t.allocator.free(d.bytes);
        const crlf = try std.mem.replaceOwned(u8, t.allocator, s, "\n", "\r\n");
        defer t.allocator.free(crlf);
        try t.expectEqualStrings(crlf, d.bytes);
        try t.expect(!d.damaged);
    }
}
