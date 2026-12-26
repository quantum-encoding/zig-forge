//! Writing single values as JSON, by what the schema says they mean.

const std = @import("std");
const Writer = std.Io.Writer;
const Schema = @import("Schema.zig");
const Values = @import("Column.zig").Values;

pub const Error = Writer.Error || error{
    /// A decimal of more than `decimal_max` bytes.
    ValueTooLong,
};

pub const decimal_max = 256;

/// What writing one row may take. A few bytes of a file can show the same values to a row any
/// number of times. Each value counts, those in others and names of fields as well, and 64
/// bytes of a string count as one more.
pub const Effort = struct {
    left: usize,

    pub const Error = error{
        /// A row has more than its limit.
        RowTooLarge,
    };

    /// 2 GiB of strings.
    pub const default = 1 << 25;

    pub fn spend(e: *Effort, bytes: usize) Effort.Error!void {
        const n = 1 + bytes / 64;
        if (n > e.left) return error.RowTooLarge;
        e.left -= n;
    }
};

/// Value `i` of `values`.
///
/// Numbers are numbers, except what JSON has none for: "NaN", "Infinity" and "-Infinity".
/// Decimals are strings with all their digits. Dates and times are strings of ISO 8601,
/// binary data is base64.
pub fn write(w: *Writer, node: *const Schema.Node, values: Values, i: usize) Error!void {
    switch (values) {
        .boolean => |v| try w.writeAll(if (v[i]) "true" else "false"),
        .int32 => |v| try writeInt(w, node, v[i]),
        .int64 => |v| try writeInt(w, node, v[i]),
        .int96 => |v| {
            // Nanoseconds of the day, and the Julian day.
            const nanos = std.mem.readInt(i64, v[i][0..8], .little);
            const day = std.mem.readInt(i32, v[i][8..12], .little);
            try w.writeByte('"');
            try writeTimestamp(w, (@as(i128, day) - 2440588) * 86400 * std.time.ns_per_s + nanos, .nanos, false);
            try w.writeByte('"');
        },
        .float => |v| try writeFloat(w, v[i]),
        .double => |v| try writeFloat(w, v[i]),
        .byte_array, .fixed_len_byte_array => |v| try writeBytes(w, node, v[i]),
    }
}

/// A value as `Bounds` has it. Bounds of bytes can be shorter than the values: one of UUIDs is
/// then written as base64.
pub fn writePlain(w: *Writer, node: *const Schema.Node, v: []const u8) Error!void {
    switch (node.type.?) {
        .boolean => try write(w, node, .{ .boolean = &.{v[0] != 0} }, 0),
        inline .int32, .int64, .int96, .float, .double => |t| {
            var x: std.meta.Elem(@FieldType(Values, @tagName(t))) = undefined;
            @memcpy(std.mem.asBytes(&x), v);
            try write(w, node, @unionInit(Values, @tagName(t), &.{x}), 0);
        },
        else => try writeBytes(w, node, v),
    }
}

fn writeInt(w: *Writer, node: *const Schema.Node, v: anytype) Error!void {
    switch (node.logical) {
        .int => |t| if (t.signed) try w.print("{d}", .{v}) else {
            const U = if (@TypeOf(v) == i32) u32 else u64;
            try w.print("{d}", .{@as(U, @bitCast(v))});
        },
        .date => {
            try w.writeByte('"');
            try writeDate(w, v);
            try w.writeByte('"');
        },
        .time => |t| {
            const second = perSecond(t.unit);
            // Not a time of the day.
            if (v < 0 or v >= 86400 * second) return w.print("{d}", .{v});
            try w.writeByte('"');
            try writeClock(w, @intCast(v), t.unit);
            try w.writeByte('"');
        },
        .timestamp => |t| {
            try w.writeByte('"');
            try writeTimestamp(w, v, t.unit, t.utc);
            try w.writeByte('"');
        },
        .decimal => |d| {
            var b: [8]u8 = undefined;
            std.mem.writeInt(i64, &b, v, .big);
            try writeDecimal(w, &b, d.scale);
        },
        else => try w.print("{d}", .{v}),
    }
}

fn writeBytes(w: *Writer, node: *const Schema.Node, v: []const u8) Error!void {
    switch (node.logical) {
        .string, .@"enum", .json => try writeString(w, v),
        .uuid => if (v.len == 16) try writeUuid(w, v[0..16]) else try writeBinary(w, v),
        .float16 => try writeFloat(w, @as(f16, @bitCast(std.mem.readInt(u16, v[0..2], .little)))),
        .interval => try w.print("{{\"months\":{d},\"days\":{d},\"milliseconds\":{d}}}", .{
            std.mem.readInt(u32, v[0..4], .little),
            std.mem.readInt(u32, v[4..8], .little),
            std.mem.readInt(u32, v[8..12], .little),
        }),
        .timestamp => |t| {
            try w.writeByte('"');
            try writeTimestamp(w, std.mem.readInt(i96, v[0..12], .little), t.unit, t.utc);
            try w.writeByte('"');
        },
        .decimal => |d| try writeDecimal(w, v, d.scale),
        else => try writeBinary(w, v),
    }
}

fn writeBinary(w: *Writer, v: []const u8) Writer.Error!void {
    try w.writeByte('"');
    try std.base64.standard.Encoder.encodeWriter(w, v);
    try w.writeByte('"');
}

pub fn writeUuid(w: *Writer, v: *const [16]u8) Writer.Error!void {
    try w.writeByte('"');
    for (v, 0..) |c, k| {
        if (k == 4 or k == 6 or k == 8 or k == 10) try w.writeByte('-');
        try w.print("{x:0>2}", .{c});
    }
    try w.writeByte('"');
}

/// What is not UTF-8 becomes U+FFFD: one for each sequence that breaks off, as Unicode
/// recommends (chapter 3.9, U+FFFD Substitution of Maximal Subparts).
pub fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var plain: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x20 and c < 0x7f and c != '"' and c != '\\') {
            i += 1;
            continue;
        }
        var size: usize = 1;
        if (c >= 0x80) {
            size, const whole = sequence(s[i..]);
            if (whole) {
                i += size;
                continue;
            }
        }
        try w.writeAll(s[plain..i]);
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => if (c >= 0x80) try w.writeAll("\u{fffd}") else try w.print("\\u{x:0>4}", .{c}),
        }
        i += size;
        plain = i;
    }
    try w.writeAll(s[plain..]);
    try w.writeByte('"');
}

/// How many bytes of `s`, which begins with one above 0x7f, are the beginning of a character
/// in UTF-8, and at least one; and whether they are all of it.
fn sequence(s: []const u8) struct { usize, bool } {
    const len: usize, const low: u8, const high: u8 = switch (s[0]) {
        0xc2...0xdf => .{ 2, 0x80, 0xbf },
        0xe0 => .{ 3, 0xa0, 0xbf },
        0xed => .{ 3, 0x80, 0x9f },
        0xe1...0xec, 0xee, 0xef => .{ 3, 0x80, 0xbf },
        0xf0 => .{ 4, 0x90, 0xbf },
        0xf1...0xf3 => .{ 4, 0x80, 0xbf },
        0xf4 => .{ 4, 0x80, 0x8f },
        else => return .{ 1, false },
    };
    if (s.len < 2 or s[1] < low or s[1] > high) return .{ 1, false };
    for (2..len) |k| if (k == s.len or s[k] & 0xc0 != 0x80) return .{ k, false };
    return .{ len, true };
}

pub fn writeFloat(w: *Writer, v: anytype) Writer.Error!void {
    if (std.math.isNan(v)) return w.writeAll("\"NaN\"");
    if (std.math.isInf(v)) return w.writeAll(if (v > 0) "\"Infinity\"" else "\"-Infinity\"");
    // Without a point, readers of JSON would make it the integer 0.
    if (v == 0 and std.math.signbit(v)) return w.writeAll("-0.0");
    const a = @abs(v);
    if (a == 0 or a >= 1e-4 and @as(f64, a) < 1e16) try w.print("{d}", .{v}) else try w.print("{e}", .{v});
}

pub fn perSecond(unit: Schema.Unit) u64 {
    return switch (unit) {
        .seconds => 1,
        .millis => 1000,
        .micros => 1_000_000,
        .nanos => 1_000_000_000,
    };
}

/// Days since 1970, in the Gregorian calendar also before there was one.
pub fn writeDate(w: *Writer, days: i128) Writer.Error!void {
    // Counted from the first of March of the year 0, in cycles of 400 years.
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u32 = @intCast(z - era * 146097);
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const day = doy - (153 * mp + 2) / 5 + 1;
    const month = if (mp < 10) mp + 3 else mp - 9;
    const year = era * 400 + yoe + @intFromBool(month <= 2);
    if (year < 0 or year > 9999) {
        // ISO 8601 wants a sign on years that need more than four digits.
        try w.print("{c}{d:0>4}", .{ @as(u8, if (year < 0) '-' else '+'), @abs(year) });
    } else try w.print("{d:0>4}", .{@as(u32, @intCast(year))});
    try w.print("-{d:0>2}-{d:0>2}", .{ month, day });
}

pub fn writeClock(w: *Writer, v: u64, unit: Schema.Unit) Writer.Error!void {
    const per = perSecond(unit);
    const s = v / per;
    try w.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ s / 3600, s / 60 % 60, s % 60 });
    if (unit == .seconds) return;
    const part = v % per;
    try w.writeByte('.');
    switch (unit) {
        .seconds => unreachable,
        .millis => try w.print("{d:0>3}", .{part}),
        .micros => try w.print("{d:0>6}", .{part}),
        .nanos => try w.print("{d:0>9}", .{part}),
    }
}

pub fn writeTimestamp(w: *Writer, v: i128, unit: Schema.Unit, utc: bool) Writer.Error!void {
    const day = @as(i128, perSecond(unit)) * 86400;
    try writeDate(w, @divFloor(v, day));
    try w.writeByte('T');
    try writeClock(w, @intCast(@mod(v, day)), unit);
    if (utc) try w.writeByte('Z');
}

/// `b` is a two's complement number, its highest byte first.
pub fn writeDecimal(w: *Writer, b: []const u8, scale: i32) Error!void {
    if (b.len > decimal_max) return error.ValueTooLong;
    const negative = b.len > 0 and b[0] >= 0x80;
    var limbs: [decimal_max / 4]u32 = @splat(0);
    const n = (b.len + 3) / 4;
    for (0..b.len) |k| {
        const c = b[b.len - 1 - k];
        limbs[k / 4] |= @as(u32, if (negative) ~c else c) << @intCast(k % 4 * 8);
    }
    if (negative) for (limbs[0..n]) |*l| {
        l.*, const carry = @addWithOverflow(l.*, 1);
        if (carry == 0) break;
        // The carry out of the last limb is impossible: the highest bit was clear.
    };
    // A byte has fewer than three digits.
    var digits: [3 * decimal_max + 9]u8 = undefined;
    var at = digits.len;
    var top = n;
    while (true) {
        while (top > 0 and limbs[top - 1] == 0) top -= 1;
        if (top == 0) break;
        var rest: u64 = 0;
        var k = top;
        while (k > 0) {
            k -= 1;
            rest = rest << 32 | limbs[k];
            limbs[k] = @intCast(rest / 1_000_000_000);
            rest %= 1_000_000_000;
        }
        for (0..9) |_| {
            at -= 1;
            digits[at] = '0' + @as(u8, @intCast(rest % 10));
            rest /= 10;
        }
    }
    while (at < digits.len and digits[at] == '0') at += 1;
    if (at == digits.len) {
        at -= 1;
        digits[at] = '0';
    }
    const d = digits[at..];
    try w.writeByte('"');
    if (negative) try w.writeByte('-');
    const after = std.math.cast(usize, scale) orelse 0;
    if (scale == 0) {
        try w.writeAll(d);
    } else if (scale < 0 or scale > 4 * decimal_max) {
        try w.print("{s}E{d}", .{ d, -@as(i64, scale) });
    } else if (d.len > after) {
        try w.print("{s}.{s}", .{ d[0 .. d.len - after], d[d.len - after ..] });
    } else {
        try w.writeAll("0.");
        try w.splatByteAll('0', after - d.len);
        try w.writeAll(d);
    }
    try w.writeByte('"');
}

fn expectWritten(want: []const u8, comptime f: anytype, args: anytype) !void {
    var buffer: [200]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try @call(.auto, f, .{&w} ++ args);
    try std.testing.expectEqualStrings(want, w.buffered());
}

test "decimals that are too long" {
    var buffer: [1024]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    const zeros: [decimal_max + 1]u8 = @splat(0);
    try writeDecimal(&w, zeros[1..], 0);
    try std.testing.expectEqualStrings("\"0\"", w.buffered());
    try std.testing.expectError(error.ValueTooLong, writeDecimal(&w, &zeros, 0));
}

test "decimals, dates and strings" {
    try expectWritten("\"0.00\"", writeDecimal, .{ @as([]const u8, ""), 2 });
    try expectWritten("\"-0.01\"", writeDecimal, .{ @as([]const u8, &.{0xff}), 2 });
    try expectWritten("\"-1.28\"", writeDecimal, .{ @as([]const u8, &.{0x80}), 2 });
    // -2^127
    try expectWritten("\"-170141183460469231731687303715884105728\"", writeDecimal, .{ @as([]const u8, &.{ 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }), 0 });
    // Of data/flba12_timestamp.md.
    try expectWritten("9999-12-31T23:59:59.000Z", writeTimestamp, .{ 253402300799000, .millis, true });
    try expectWritten("0001-01-01T00:00:00.000Z", writeTimestamp, .{ -62135596800000, .millis, true });
    try expectWritten("1969-12-31T23:59:59.000000", writeTimestamp, .{ -1000000, .micros, false });
    // The Unicode Standard, table 3-8: 61 F1 80 80 E1 80 C2 62 80 63 80 BF 64.
    try expectWritten("\"a\u{fffd}\u{fffd}\u{fffd}b\u{fffd}c\u{fffd}\u{fffd}d\"", writeString, .{"a\xf1\x80\x80\xe1\x80\xc2b\x80c\x80\xbfd"});
    try expectWritten("\"a\\\"\\u0001\u{fffd}\u{e9}\"", writeString, .{"a\"\x01\xff\u{e9}"});
}

test "a bound that is shorter than a UUID" {
    const node: Schema.Node = .{ .name = "x", .repetition = .required, .type = .fixed_len_byte_array, .length = 16, .logical = .uuid, .field_id = null, .parent = 0, .end = 2, .first_leaf = 0, .end_leaf = 1, .def = 0, .rep = 0 };
    try expectWritten("\"30313233-3435-3637-3839-616263646566\"", writePlain, .{ &node, @as([]const u8, "0123456789abcdef") });
    try expectWritten("\"\"", writePlain, .{ &node, @as([]const u8, "") });
    // RFC 4648, 10.
    try expectWritten("\"Zm9v\"", writePlain, .{ &node, @as([]const u8, "foo") });
}
