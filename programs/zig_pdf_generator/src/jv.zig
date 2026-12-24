//! Checked reads of a parsed JSON value.
//!
//! `std.json.Value` is a tagged union: reading `v.string` when the document
//! held a number is undefined behaviour in the release builds the apps and
//! WASM hosts load. A template reads its input through these instead. JSON
//! null reads as absent (an empty value); any other wrong type is
//! `error.WrongJsonType`, so the caller hears about it and no document is
//! made from a misread field.

const std = @import("std");
const Value = std.json.Value;

pub const Error = error{ WrongJsonType, UnreadableAmount };

/// What the last `UnreadableAmount` on this thread was about.
threadlocal var note_buf: [200]u8 = undefined;
threadlocal var note_len: usize = 0;

fn setNote(where: []const u8, index: ?usize, key: []const u8, v: Value) void {
    var w: std.Io.Writer = .fixed(&note_buf);
    writeNote(&w, where, index, key, v) catch {}; // a note cut short still names the field
    note_len = w.end;
}

fn writeNote(w: *std.Io.Writer, where: []const u8, index: ?usize, key: []const u8, v: Value) !void {
    try w.writeAll(where);
    if (index) |i| try w.print("[{d}]", .{i});
    if (where.len > 0 and key.len > 0) try w.writeAll(".");
    try w.writeAll(if (where.len + key.len == 0) "an amount" else key);
    switch (v) {
        .string, .number_string => |s| {
            // The start of the text, whole characters only and on one line.
            var end = @min(s.len, 24);
            while (end > 0 and end < s.len and s[end] & 0xC0 == 0x80) end -= 1;
            try w.writeAll(" is \"");
            for (s[0..end]) |c| try w.writeByte(if (c < 0x20 or c == 0x7F) ' ' else c);
            try w.writeAll(if (end < s.len) "...\"" else "\"");
        },
        .integer, .float => try w.writeAll(" is too large"),
        else => try w.print(" is {s}", .{switch (v) {
            .bool => "true or false",
            .array => "a list",
            else => "an object",
        }}),
    }
    try w.writeAll("; send a plain number, like 12.5 or \"12.50\"");
}

/// An error as text for the caller: the field and value for an unreadable
/// amount, otherwise a fixed text or the error's name.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnreadableAmount => note_buf[0..note_len],
        error.LocalFileRefused => "an image is not base64 or a data: URL, and this process refuses local files",
        error.LogoUnreadable => "the company logo could not be read, and \"logo_required\" is true",
        error.LogoMissing => "no company logo was given, and \"logo_required\" is true",
        error.LogoNotDrawn => "the company name leaves no room for the logo, and \"logo_required\" is true",
        else => @errorName(err),
    };
}

/// "logo_required" of a document: false when absent. The text "true" is refused
/// rather than read as false, which would drop the caller's safeguard.
pub fn logoRequired(root: std.json.ObjectMap) Error!bool {
    const v = root.get("logo_required") orelse return false;
    return try boolean(v) orelse false;
}

/// Largest amount or quantity accepted; past it a double no longer holds whole
/// pence.
pub const MAX_AMOUNT: f64 = 1e13;

/// The amount under `key`. Readable is a finite JSON number, or text holding
/// one and nothing else ("12.50", " -3 ", "1e3"). Null when the key is absent,
/// JSON null or blank text: the amount is not given. Anything else is
/// `UnreadableAmount`: a currency sign, a percent sign, a word, a template
/// placeholder left in, and any comma, since "1,234" is a thousand or a
/// fraction depending on the country.
pub fn amount(obj_: std.json.ObjectMap, where: []const u8, index: ?usize, key: []const u8) error{UnreadableAmount}!?f64 {
    const v = obj_.get(key) orelse return null;
    if (number(v)) |n| {
        if (n == null or @abs(n.?) <= MAX_AMOUNT) return n;
    } else |_| {}
    setNote(where, index, key, v);
    return error.UnreadableAmount;
}

/// `UnreadableAmount` for a figure in the list `where`.
pub fn refuseValue(where: []const u8, v: Value) error{UnreadableAmount} {
    setNote(where, null, "", v);
    return error.UnreadableAmount;
}

/// Check every amount in `keys` of one object before anything is drawn.
pub fn checkAmounts(obj_: std.json.ObjectMap, where: []const u8, index: ?usize, keys: []const []const u8) error{UnreadableAmount}!void {
    for (keys) |key| _ = try amount(obj_, where, index, key);
}

/// The same for each object in the list under `list_key`.
pub fn checkListAmounts(obj_: std.json.ObjectMap, list_key: []const u8, keys: []const []const u8) error{UnreadableAmount}!void {
    const list = obj_.get(list_key) orelse return;
    if (list != .array) return;
    for (list.array.items, 0..) |item, i| {
        if (item == .object) try checkAmounts(item.object, list_key, i, keys);
    }
}

/// `crypto_payment.amount` is printed and put in a payment link as written, so
/// as text it must be digits with at most one point.
pub fn checkCryptoAmount(root: std.json.ObjectMap) error{UnreadableAmount}!void {
    const cp = root.get("crypto_payment") orelse return;
    if (cp != .object) return;
    const v = cp.object.get("amount") orelse return;
    switch (v) {
        .null => return,
        .string => |s| {
            var points: usize = 0;
            const plain = for (s) |c| {
                if (c == '.') points += 1 else if (!std.ascii.isDigit(c)) break false;
            } else points <= 1 and !std.mem.eql(u8, s, ".");
            if (plain) return;
        },
        .integer, .float => if ((number(v) catch null) orelse -1 >= 0) return,
        else => {},
    }
    setNote("crypto_payment", null, "amount", v);
    return error.UnreadableAmount;
}

pub fn str(v: Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .null => "",
        else => error.WrongJsonType,
    };
}

pub fn items(v: Value) Error![]const Value {
    return switch (v) {
        .array => |a| a.items,
        .null => &.{},
        else => error.WrongJsonType,
    };
}

pub fn obj(v: Value) Error!std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        .null => .empty,
        else => error.WrongJsonType,
    };
}

/// A finite number, or a string holding one (form builders often send amounts
/// as "12.50"); null for JSON null and for an empty string.
pub fn number(v: Value) Error!?f64 {
    const f: f64 = switch (v) {
        .float => |x| x,
        .integer => |i| @floatFromInt(i),
        .number_string, .string => |raw| blk: {
            const s = std.mem.trim(u8, raw, " \t\r\n");
            if (s.len == 0) return null;
            // parseFloat also takes "inf", "nan", hex and digit separators.
            const plain = for (s) |c| {
                if (!std.ascii.isDigit(c) and std.mem.indexOfScalar(u8, "+-.eE", c) == null) break false;
            } else true;
            const parsed = if (plain) std.fmt.parseFloat(f64, s) catch null else null;
            if (parsed) |n| if (std.math.isFinite(n)) break :blk n;
            setNote("", null, "", v);
            return error.UnreadableAmount;
        },
        .null => return null,
        else => return error.WrongJsonType,
    };
    return if (std.math.isFinite(f)) f else error.WrongJsonType;
}

/// null when the value is JSON null: the caller keeps its default.
pub fn boolean(v: Value) Error!?bool {
    return switch (v) {
        .bool => |b| b,
        .null => null,
        else => error.WrongJsonType,
    };
}

/// A whole number that fits `T`; null for JSON null.
pub fn int(comptime T: type, v: Value) Error!?T {
    return switch (v) {
        .integer => |i| std.math.cast(T, i) orelse error.WrongJsonType,
        .float => |f| {
            // Bounds first: converting a float outside i64 is undefined.
            if (!(f >= -9e18 and f <= 9e18) or f != @trunc(f)) return error.WrongJsonType;
            return std.math.cast(T, @as(i64, @intFromFloat(f))) orelse error.WrongJsonType;
        },
        .null => null,
        else => error.WrongJsonType,
    };
}

test "wrong types are errors, null is absent, numbers are range-checked" {
    const t = std.testing;
    try t.expectEqualStrings("x", try str(.{ .string = "x" }));
    try t.expectEqualStrings("", try str(.null));
    try t.expectError(error.WrongJsonType, str(.{ .integer = 5 }));
    try t.expectEqual(@as(usize, 0), (try items(.null)).len);
    try t.expectError(error.WrongJsonType, items(.{ .string = "x" }));
    try t.expectEqual(@as(usize, 0), (try obj(.null)).count());
    try t.expectError(error.WrongJsonType, obj(.{ .bool = true }));
    try t.expectEqual(@as(?bool, null), try boolean(.null));
    try t.expectError(error.WrongJsonType, boolean(.{ .string = "true" }));
    try t.expectEqual(@as(?u32, 7), try int(u32, .{ .float = 7.0 }));
    try t.expectEqual(@as(?f64, 12.5), try number(.{ .string = " 12.50 " }));
    try t.expectEqual(@as(?f64, 1e20), try number(.{ .number_string = "100000000000000000000" }));
    try t.expectEqual(@as(?f64, null), try number(.{ .string = "" }));
    for ([_][]const u8{ "1,234.50", "£5", "nan", "inf", "0x10", "1_0", "1e999", "5 5" }) |bad| {
        try t.expectError(error.UnreadableAmount, number(.{ .string = bad }));
    }
    for ([_]Value{ .{ .integer = -1 }, .{ .integer = 1 << 40 }, .{ .float = 1e300 }, .{ .float = 1.5 }, .{ .float = std.math.nan(f64) }, .{ .string = "7" } }) |bad| {
        try t.expectError(error.WrongJsonType, int(u32, bad));
    }
}
