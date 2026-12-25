//! CBOR as text: the diagnostic notation of RFC 8949 section 8, spelled as its appendix A does.
//! The output is ASCII; other characters are escaped, so it is safe to show in a terminal.

const std = @import("std");
const cbor = @import("cbor.zig");
const Writer = std.Io.Writer;

pub fn write(w: *Writer, item: cbor.Item) Writer.Error!void {
    switch (item.kind()) {
        .unsigned => try w.print("{d}", .{item.unsigned().?}),
        .negative => try w.print("{d}", .{-1 - @as(i65, negativeArgument(item))}),
        .bytes, .text => try string(w, item),
        .array => {
            var a = item.array().?;
            try w.writeAll(if (a.indefinite) "[_ " else "[");
            var first = true;
            while (a.next()) |v| : (first = false) {
                if (!first) try w.writeAll(", ");
                try write(w, v);
            }
            try w.writeByte(']');
        },
        .map => {
            var m = item.map().?;
            try w.writeAll(if (m.items.indefinite) "{_ " else "{");
            var first = true;
            while (m.next()) |p| : (first = false) {
                if (!first) try w.writeAll(", ");
                try write(w, p.key);
                try w.writeAll(": ");
                try write(w, p.value);
            }
            try w.writeByte('}');
        },
        .tag => {
            const t = item.tag().?;
            if (t.number == 2 or t.number == 3) if (t.content.bytes()) |b| if (b.len <= max_bignum) return bignum(w, b, t.number == 3);
            try w.print("{d}(", .{t.number});
            try write(w, t.content);
            try w.writeByte(')');
        },
        .simple => switch (item.simple().?) {
            20 => try w.writeAll("false"),
            21 => try w.writeAll("true"),
            22 => try w.writeAll("null"),
            23 => try w.writeAll("undefined"),
            else => |v| try w.print("simple({d})", .{v}),
        },
        .float => try float(w, item.float().?),
    }
}

fn negativeArgument(item: cbor.Item) u64 {
    // The argument sits in the same place as an unsigned integer's.
    var copy: [9]u8 = @splat(0);
    const n = @min(item.raw.len, copy.len);
    @memcpy(copy[0..n], item.raw[0..n]);
    copy[0] &= 0x1f;
    return (cbor.Item{ .raw = copy[0..n] }).unsigned() orelse 0;
}

fn string(w: *Writer, item: cbor.Item) Writer.Error!void {
    const is_text = item.kind() == .text;
    if (is_text) {
        if (item.text()) |t| return quoted(w, t);
    } else if (item.bytes()) |b| return w.print("h'{x}'", .{b});
    var pieces = item.pieces().?;
    try w.writeAll("(_ ");
    var first = true;
    while (pieces.next()) |p| : (first = false) {
        if (!first) try w.writeAll(", ");
        if (is_text) try quoted(w, p) else try w.print("h'{x}'", .{p});
    }
    try w.writeByte(')');
}

fn quoted(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var it: std.unicode.Utf8Iterator = .{ .bytes = text, .i = 0 };
    while (it.nextCodepoint()) |c| switch (c) {
        '"', '\\' => try w.print("\\{c}", .{@as(u8, @intCast(c))}),
        ' ', '!', '#'...'[', ']'...'~' => try w.writeByte(@intCast(c)),
        0x1_0000...0x10_ffff => {
            const v = c - 0x1_0000;
            try w.print("\\u{x:0>4}\\u{x:0>4}", .{ 0xd800 + (v >> 10), 0xdc00 + (v & 0x3ff) });
        },
        else => try w.print("\\u{x:0>4}", .{c}),
    };
    try w.writeByte('"');
}

/// Longer ones are shown as tagged byte strings.
const max_bignum = 64;

/// Tag 3 stands for -1 - n.
fn bignum(w: *Writer, magnitude: []const u8, negative: bool) Writer.Error!void {
    var n: [max_bignum + 1]u8 = @splat(0);
    @memcpy(n[n.len - magnitude.len ..], magnitude);
    if (negative) {
        var i = n.len;
        while (i > 0) {
            i -= 1;
            n[i] +%= 1;
            if (n[i] != 0) break;
        }
        try w.writeByte('-');
    }
    var digits: [160]u8 = undefined;
    var at = digits.len;
    while (true) {
        var rem: u16 = 0;
        var zero = true;
        for (&n) |*b| {
            const v = rem << 8 | b.*;
            b.* = @intCast(v / 10);
            rem = v % 10;
            if (b.* != 0) zero = false;
        }
        at -= 1;
        digits[at] = '0' + @as(u8, @intCast(rem));
        if (zero) break;
    }
    try w.writeAll(digits[at..]);
}

/// The digits JavaScript would print, always with a point.
fn float(w: *Writer, v: f64) Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("NaN");
    if (std.math.isInf(v)) return w.writeAll(if (v < 0) "-Infinity" else "Infinity");
    if (std.math.signbit(v)) try w.writeByte('-');
    const m = @abs(v);
    var buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
    if (m == 0 or (m >= 1e-6 and m < 1e21)) {
        const s = std.fmt.float.render(&buf, m, .{ .mode = .decimal }) catch return error.WriteFailed;
        try w.writeAll(s);
        if (std.mem.findScalar(u8, s, '.') == null) try w.writeAll(".0");
        return;
    }
    const s = std.fmt.float.render(&buf, m, .{ .mode = .scientific }) catch return error.WriteFailed;
    const e = std.mem.findScalar(u8, s, 'e') orelse return w.writeAll(s);
    try w.writeAll(s[0..e]);
    if (std.mem.findScalar(u8, s[0..e], '.') == null) try w.writeAll(".0");
    try w.writeAll(if (s[e + 1] == '-') "e" else "e+");
    try w.writeAll(s[e + 1 ..]);
}
